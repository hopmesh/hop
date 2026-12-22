#!/usr/bin/env python3
"""Check registry versions and publish verified artifacts using workload identity."""
import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

VERSION = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
CRATES = ("hop-mesh-core", "hop-mesh-store-sqlite", "hop-mesh-store-firestore")
WRITES_ALLOWED = False
URLS = {
    "npm": "https://registry.npmjs.org/@hop-mesh%2Fendpoint/{version}",
    "pypi": "https://pypi.org/pypi/hop-endpoint/{version}/json",
    "rubygems": "https://rubygems.org/api/v2/rubygems/hop-endpoint/versions/{version}.json",
    "hex": "https://hex.pm/api/packages/hop_endpoint/releases/{version}",
    "pubdev": "https://pub.dev/api/packages/hop_endpoint/versions/{version}",
}


class RegistryError(RuntimeError):
    pass


def require_write():
    if not WRITES_ALLOWED:
        raise RegistryError("registry writes are disabled")


def request(url, *, data=None, headers=None, missing_ok=False):
    if data is not None:
        require_write()
    req = urllib.request.Request(url, data=data, headers={"User-Agent": "hop-release/1", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        if missing_ok and error.code == 404:
            return None
        raise RegistryError(f"registry request failed: HTTP {error.code}") from error
    except urllib.error.URLError as error:
        raise RegistryError("registry request failed") from error


def exists(registry, version, crate=None):
    if registry == "crates":
        if crate not in CRATES:
            raise RegistryError("unknown crate")
        url = f"https://crates.io/api/v1/crates/{crate}/{version}"
    else:
        url = URLS[registry].format(version=version)
    body = request(url, missing_ok=True)
    if body is None:
        return False
    try:
        value = json.loads(body)
        actual = value["info"]["version"] if registry == "pypi" else (
            value["version"]["num"] if registry == "crates" else value["version"])
    except (ValueError, KeyError, TypeError) as error:
        raise RegistryError(f"{registry} returned a malformed version record") from error
    if actual != version:
        raise RegistryError(f"{registry} returned a different version")
    return True


def oidc(audience):
    url = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_URL", "")
    token = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")
    parsed = urllib.parse.urlsplit(url)
    if (parsed.scheme != "https" or not parsed.hostname
        or not parsed.hostname.endswith(".actions.githubusercontent.com") or not token):
        raise RegistryError("GitHub OIDC request endpoint is unavailable")
    separator = "&" if parsed.query else "?"
    body = request(url + separator + urllib.parse.urlencode({"audience": audience}),
                   headers={"Authorization": "Bearer " + token})
    value = json.loads(body).get("value")
    if not isinstance(value, str) or not value:
        raise RegistryError("GitHub returned no OIDC token")
    return value


def exchange(registry):
    audience, url, field = {
        "pypi": ("pypi", "https://pypi.org/_/oidc/mint-token", "token"),
        "rubygems": ("rubygems.org", "https://rubygems.org/api/v1/oidc/trusted_publisher/exchange_token", "rubygems_api_key"),
        "crates": ("crates.io", "https://crates.io/api/v1/trusted_publishing/tokens", "token"),
        "hex": ("hexpm", "https://hex.pm/api/oauth/token", "access_token"),
    }[registry]
    jwt = oidc(audience)
    if registry == "hex":
        data = urllib.parse.urlencode({"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
                                      "assertion": jwt, "scope": "package:hexpm/hop_endpoint"}).encode()
        content_type = "application/x-www-form-urlencoded"
    else:
        data = json.dumps({"token" if registry == "pypi" else "jwt": jwt}).encode()
        content_type = "application/json"
    if registry == "crates":
        require_write()
        response = subprocess.run(
            ["curl", "--fail", "--silent", "--show-error", "--header", "Content-Type: application/json",
             "--header", "User-Agent: hop-release/1", "--data-binary", "@-", url],
            input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        if response.returncode:
            raise RegistryError(f"crates token exchange failed with exit {response.returncode}")
        result = json.loads(response.stdout)
    else:
        result = json.loads(request(url, data=data, headers={"Content-Type": content_type, "Accept": "application/json"}))
    token = result.get(field)
    if not isinstance(token, str) or not token or "\n" in token or "\r" in token:
        raise RegistryError(f"{registry} returned no valid short-lived token")
    print(f"::add-mask::{token}", flush=True)
    return token


def check_context(version):
    if (os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REPOSITORY") != "hopmesh/hop"
        or os.environ.get("GITHUB_EVENT_NAME") != "push" or os.environ.get("GITHUB_REF_PROTECTED") != "true"
        or os.environ.get("GITHUB_REF") != f"refs/tags/v{version}"):
        raise RegistryError("publication requires a protected canonical release tag")


def invoke(command, environment=None, cwd=None):
    require_write()
    process = subprocess.run(command, env=environment, cwd=cwd, check=False)
    if process.returncode:
        raise RegistryError(f"{command[0]} failed with exit {process.returncode}")


def publish(registry, version, directory, dry_run=False):
    pending = [name for name in CRATES if not exists("crates", version, name)] if registry == "crates" else (
        [] if exists(registry, version) else [registry])
    if not pending:
        print(f"{registry}: {version} is already published")
        return
    if dry_run:
        print(f"{registry}: would publish {version} ({', '.join(pending)})")
        return
    check_context(version)
    global WRITES_ALLOWED
    WRITES_ALLOWED = True
    try:
        publish_pending(registry, version, directory, pending)
    finally:
        WRITES_ALLOWED = False


def publish_pending(registry, version, directory, pending):
    directory = Path(directory).resolve()
    env = os.environ.copy()
    if registry == "npm":
        invoke(["npm", "publish", str(directory / f"hop-mesh-endpoint-{version}.tgz"), "--access", "public", "--provenance"], env)
    elif registry == "pypi":
        env["TWINE_USERNAME"] = "__token__"
        env["TWINE_PASSWORD"] = exchange("pypi")
        artifacts = sorted(directory.glob("*.whl")) + sorted(directory.glob("*.tar.gz"))
        if len(artifacts) != 2:
            raise RegistryError("expected one Python wheel and one source archive")
        invoke(["python3", "-m", "twine", "upload", *map(str, artifacts)], env)
    elif registry == "rubygems":
        env["GEM_HOST_API_KEY"] = exchange("rubygems")
        invoke(["gem", "push", str(directory / f"hop-endpoint-{version}.gem")], env)
    elif registry == "hex":
        token = exchange("hex")
        archive = directory / f"hop_endpoint-{version}.tar"
        request("https://hex.pm/api/packages/hop_endpoint/releases?replace=false", data=archive.read_bytes(),
                headers={"Authorization": "Bearer " + token, "Content-Type": "application/octet-stream"})
    elif registry == "pubdev":
        invoke(["dart", "pub", "get"], env, cwd=directory)
        env["PUB_TOKEN"] = oidc("https://pub.dev")
        print(f"::add-mask::{env['PUB_TOKEN']}", flush=True)
        invoke(["dart", "pub", "token", "add", "https://pub.dev", "--env-var", "PUB_TOKEN"], env)
        invoke(["dart", "pub", "publish", "--force"], env, cwd=directory)
    else:
        env["CARGO_REGISTRY_TOKEN"] = exchange("crates")
        for name in pending:
            invoke(["python3", "tools/crates-publish.py", "publish", "--crate", str(directory / f"{name}-{version}.crate"),
                    "--metadata", str(directory / f"{name}-{version}.metadata.json")], env)
    print(f"{registry}: published {version}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("registry", choices=(*URLS, "crates"))
    parser.add_argument("--version", required=True)
    parser.add_argument("--directory", required=True)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not VERSION.fullmatch(args.version):
        parser.error("version must be a bare X.Y.Z")
    publish(args.registry, args.version, args.directory, args.dry_run)


if __name__ == "__main__":
    try:
        main()
    except (RegistryError, OSError, ValueError, KeyError) as error:
        raise SystemExit(f"registry publication rejected: {error}") from error
