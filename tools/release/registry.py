#!/usr/bin/env python3
"""Check registry versions and publish verified artifacts using workload identity."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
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
# React Native ships as a file on the public GitHub release, not through a registry: npm will not
# create a package name for a workflow identity.
RELEASE = "https://api.github.com/repos/hopmesh/hop/releases/tags/v{version}"


class RegistryError(RuntimeError):
    pass


def require_write():
    if not WRITES_ALLOWED:
        raise RegistryError("registry writes are disabled")


COMPACT_JWT = re.compile(r"[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}")
UNBROKEN_RUN = re.compile(r"[A-Za-z0-9_+/=-]{20,}")


def _opaque(match):
    """Redact a run when any part between slashes looks like a credential and not like a word or a path."""
    for piece in match.group(0).split("/"):
        mixed = any(ch.isdigit() for ch in piece) and any(ch.isalpha() for ch in piece)
        if len(piece) >= 32 or (len(piece) >= 20 and mixed):
            return "[redacted]"
    return match.group(0)


def clean(text, limit):
    """One printable line of somebody else's text, safe for a public log.

    Registries and their tools answer a refusal in free-form text, and this log is public. Anything
    shaped like a credential is removed: a compact JWT, any unbroken run of 32 characters or more, and
    any run of 20 or more that mixes letters and digits. A line can never begin with a runner command.
    Words, sentences, package names and file paths survive, which is what makes a refusal readable.
    """
    text = text.decode("utf-8", "replace") if isinstance(text, bytes) else str(text)
    text = " ".join("".join(ch if " " <= ch <= "~" else " " for ch in text).split())
    text = UNBROKEN_RUN.sub(_opaque, COMPACT_JWT.sub("[redacted]", text))[:limit]
    return "| " + text if text.startswith(("::", "##[")) else text


def refusal(body):
    """A registry's own words for a refusal, as one printable line with anything token-like removed.

    v0.0.4 failed on four registries with nothing but a status code in the log, so nobody could tell a
    missing publisher setting from a wrong one. An error response should carry no credential. The
    assertion this tool sends is masked where it is fetched, and `clean` removes whatever else is
    shaped like one.
    """
    return clean(body, 300)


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
        target = urllib.parse.urlsplit(url)
        try:
            detail = refusal(error.read(4096))
        except OSError:
            detail = ""
        message = f"registry request failed: HTTP {error.code} from {target.hostname}{target.path}"
        raise RegistryError(message + (f": {detail}" if detail else "")) from error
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


def pypi_pending(version, directory):
    directory = Path(directory)
    wheels = sorted(directory.glob("*.whl"))
    sources = sorted(directory.glob("*.tar.gz"))
    if len(wheels) != 1 or len(sources) != 1:
        raise RegistryError("expected one Python wheel and one source archive")
    artifacts = wheels + sources
    body = request(URLS["pypi"].format(version=version), missing_ok=True)
    if body is None:
        return artifacts
    try:
        value = json.loads(body)
        if value["info"]["version"] != version or not isinstance(value["urls"], list):
            raise ValueError("wrong version or missing files")
        published = {}
        for item in value["urls"]:
            name = item["filename"]
            digest = item["digests"]["sha256"]
            if name in published or not re.fullmatch(r"[0-9a-f]{64}", digest):
                raise ValueError("duplicate file or invalid digest")
            published[name] = digest
    except (ValueError, KeyError, TypeError) as error:
        raise RegistryError("PyPI returned a malformed version or file record") from error
    pending = []
    for artifact in artifacts:
        with artifact.open("rb") as handle:
            digest = hashlib.file_digest(handle, "sha256").hexdigest()
        if artifact.name not in published:
            pending.append(artifact)
        elif published[artifact.name] != digest:
            raise RegistryError(f"PyPI digest differs for {artifact.name}")
    return pending


def react_native_asset(version):
    """Return the React Native entry on the public release, or None when it is not attached."""
    token = os.environ.get("GH_TOKEN")
    body = request(RELEASE.format(version=version), missing_ok=True,
                   headers={"Authorization": "Bearer " + token} if token else None)
    if body is None:
        raise RegistryError(f"release v{version} is not public")
    try:
        release = json.loads(body)
        if release["tag_name"] != f"v{version}" or release["draft"] is not False:
            raise ValueError("wrong tag or draft")
        found = [item for item in release["assets"] if item["name"] == artifact_names("react-native", version)[0]]
    except (ValueError, KeyError, TypeError) as error:
        raise RegistryError("GitHub returned a malformed or unpublished release record") from error
    return found[0] if found else None


def react_native_pending(version, directory):
    archive = Path(directory) / artifact_names("react-native", version)[0]
    with archive.open("rb") as handle:
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
    item = react_native_asset(version)
    # A starter entry is an upload GitHub never finished, so nobody can have downloaded it.
    if item is None or item.get("state") == "starter":
        return [archive]
    if item.get("state") != "uploaded" or item.get("digest") != "sha256:" + digest:
        raise RegistryError(f"release file digest differs for {archive.name}")
    return []


def wait_visible(registry, version, attempts=12, delay=5):
    for attempt in range(attempts):
        visible = all(exists("crates", version, name) for name in CRATES) if registry == "crates" else exists(registry, version)
        if visible:
            print(f"{registry}: exact version {version} is visible")
            return
        if attempt + 1 < attempts:
            print(f"{registry}: version {version} is not indexed yet", file=sys.stderr)
            time.sleep(delay)
    raise RegistryError(f"{registry}: exact version {version} is not visible after {attempts} checks")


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
    if not isinstance(value, str) or not value or "\n" in value or "\r" in value:
        raise RegistryError("GitHub returned no OIDC token")
    # Mask the assertion before anything can print it: a registry that echoed it in a refusal, or a
    # tool that logged it, would otherwise put a live credential in a public log.
    print(f"::add-mask::{value}", flush=True)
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
            ["curl", "--fail-with-body", "--silent", "--show-error", "--header", "Content-Type: application/json",
             "--header", "User-Agent: hop-release/1", "--data-binary", "@-", url],
            input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )
        if response.returncode:
            detail = refusal(response.stdout or b"")
            raise RegistryError(f"crates token exchange failed with exit {response.returncode}"
                                + (f": {detail}" if detail else ""))
        result = json.loads(response.stdout)
    else:
        result = json.loads(request(url, data=data, headers={"Content-Type": content_type, "Accept": "application/json"}))
    token = result.get(field)
    if not isinstance(token, str) or not token or "\n" in token or "\r" in token:
        raise RegistryError(f"{registry} returned no valid short-lived token")
    print(f"::add-mask::{token}", flush=True)
    return token


def check_context(version):
    if tuple(map(int, version.split("."))) < (0, 0, 4):
        raise RegistryError("version predates the canonical release rail")
    if (os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REPOSITORY") != "hopmesh/hop"
        or os.environ.get("GITHUB_EVENT_NAME") != "push" or os.environ.get("GITHUB_REF_PROTECTED") != "true"
        or os.environ.get("GITHUB_REF") != f"refs/tags/v{version}"):
        raise RegistryError("publication requires a protected canonical release tag")
    source = os.environ.get("GITHUB_SHA", "")
    if not re.fullmatch(r"[0-9a-f]{40}", source):
        raise RegistryError("release source SHA is invalid")
    root = Path(__file__).resolve().parents[2]
    for command in (
        [sys.executable, str(root / "tools/release/authorize-registry.py"), "--dry-run"],
        [sys.executable, str(root / "tools/native-artifacts.py"), "authorize-ci", "--source-sha", source],
    ):
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        if result.returncode:
            raise RegistryError(f"release source reauthorization failed: {result.stderr.decode('utf-8', 'replace').strip()}")


def invoke(command, environment=None, cwd=None):
    """Run a publishing tool and pass its output through `clean`, line by line as it arrives.

    These tools print what the registry answered, and npm at verbose level prints a refused exchange
    word for word. Nothing a registry says reaches the public log without the redaction.
    """
    require_write()
    process = subprocess.Popen(command, env=environment, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    for raw in process.stdout:
        line = clean(raw, 500)
        if line:
            print(line, flush=True)
    if process.wait():
        raise RegistryError(f"{command[0]} failed with exit {process.returncode}")


def artifact_names(registry, version):
    """The files one registry's build must leave in the release directory. Publishing opens these names."""
    if registry == "pypi":
        return [f"hop_endpoint-{version}-*.whl", f"hop_endpoint-{version}.tar.gz"]
    return {
        "npm": [f"hop-mesh-endpoint-{version}.tgz"],
        "react-native": [f"hop-mesh-react-native-{version}.tgz"],
        "rubygems": [f"hop-endpoint-{version}.gem"],
        "hex": [f"hop_endpoint-{version}.tar"],
        "pubdev": [f"hop_endpoint-{version}.tar.gz"],
        "crates": [f"{name}-{version}{suffix}" for name in CRATES for suffix in (".crate", ".metadata.json")],
    }[registry]


def check_files(registry, version, directory):
    """Fail unless the release directory holds exactly this registry's package files, each with content.

    A build command can succeed and write nothing, and a manifest of an empty directory is still a
    valid manifest. Without this check the first step to notice would be the publish job at the tag.
    """
    directory = Path(directory)
    if not directory.is_dir():
        raise RegistryError(f"{registry}: release directory is missing")
    present = sorted(item.name for item in directory.iterdir())
    expected = []
    for pattern in artifact_names(registry, version):
        found = sorted(item.name for item in directory.glob(pattern))
        if len(found) != 1:
            raise RegistryError(f"{registry}: expected exactly one {pattern}, found {len(found)} (directory holds: {', '.join(present) or 'nothing'})")
        path = directory / found[0]
        if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
            raise RegistryError(f"{registry}: {found[0]} is empty or not a regular file")
        expected.append(found[0])
    extra = sorted(set(present) - set(expected))
    if extra:
        raise RegistryError(f"{registry}: unexpected files beside the package: {', '.join(extra)}")
    print(f"{registry}: {len(expected)} package file(s) ready: {', '.join(expected)}")


def publish(registry, version, directory, dry_run=False):
    if registry == "crates":
        pending = [name for name in CRATES if not exists("crates", version, name)]
    elif registry == "pypi":
        pending = pypi_pending(version, directory)
    elif registry == "react-native":
        pending = react_native_pending(version, directory)
    else:
        pending = [] if exists(registry, version) else [registry]
    if not pending:
        print(f"{registry}: {version} is already published")
        return
    if dry_run:
        print(f"{registry}: would publish {version} ({', '.join(str(item) for item in pending)})")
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
        # Verbose, because npm reports a refused trusted publisher only at that level: without it a
        # publisher that does not match reads as a bare 404 on the upload.
        invoke(["npm", "publish", str(directory / artifact_names("npm", version)[0]), "--access", "public",
                "--provenance", "--loglevel", "verbose"], env)
    elif registry == "react-native":
        item = react_native_asset(version)
        if item is not None and item.get("state") == "starter":
            invoke(["gh", "api", "--method", "DELETE", f"/repos/hopmesh/hop/releases/assets/{item['id']}"], env)
        # Never --clobber: a finished file is a published version.
        invoke(["gh", "release", "upload", f"v{version}", str(pending[0]), "--repo", "hopmesh/hop"], env)
        if react_native_pending(version, directory):
            raise RegistryError("the release does not show the uploaded React Native package")
    elif registry == "pypi":
        env["TWINE_USERNAME"] = "__token__"
        env["TWINE_PASSWORD"] = exchange("pypi")
        invoke(["python3", "-m", "twine", "upload", *map(str, pending)], env)
    elif registry == "rubygems":
        env["GEM_HOST_API_KEY"] = exchange("rubygems")
        invoke(["gem", "push", str(directory / artifact_names("rubygems", version)[0])], env)
    elif registry == "hex":
        token = exchange("hex")
        archive = directory / artifact_names("hex", version)[0]
        body = request("https://hex.pm/api/packages/hop_endpoint/releases?replace=false", data=archive.read_bytes(),
                       headers={"Authorization": "Bearer " + token, "Content-Type": "application/octet-stream"})
        try:
            response = json.loads(body)
        except (ValueError, TypeError) as error:
            raise RegistryError("Hex returned a malformed publication response") from error
        if not isinstance(response, dict):
            raise RegistryError("Hex returned a malformed publication response")
        if response.get("status") == "staged":
            raise RegistryError("Hex staged the release for approval; it is not published")
        if response.get("version") != version:
            raise RegistryError("Hex did not confirm publication of the exact version")
    elif registry == "pubdev":
        invoke(["dart", "pub", "get"], env, cwd=directory)
        env["PUB_TOKEN"] = oidc("https://pub.dev")
        invoke(["dart", "pub", "token", "add", "https://pub.dev", "--env-var", "PUB_TOKEN"], env)
        invoke(["dart", "pub", "publish", "--force"], env, cwd=directory)
    else:
        env["CARGO_REGISTRY_TOKEN"] = exchange("crates")
        names = artifact_names("crates", version)
        for name in pending:
            crate, metadata = (item for item in names if item.startswith(f"{name}-{version}."))
            invoke(["python3", "tools/crates-publish.py", "publish", "--crate", str(directory / crate),
                    "--metadata", str(directory / metadata)], env)
    print(f"{registry}: published {version}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("registry", choices=(*URLS, "react-native", "crates"))
    parser.add_argument("--version", required=True)
    parser.add_argument("--directory", required=True)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--wait", action="store_true", help="wait for the exact version to appear")
    parser.add_argument("--check-files", action="store_true",
                        help="check the directory holds exactly this registry's package files; no network")
    args = parser.parse_args()
    if not VERSION.fullmatch(args.version):
        parser.error("version must be a bare X.Y.Z")
    if args.wait and args.registry == "react-native":
        parser.error("react-native has no wait mode; the release file is read back after upload")
    if sum((args.wait, args.check_files, args.dry_run)) > 1:
        parser.error("--wait, --check-files and --dry-run are separate modes")
    if args.check_files:
        check_files(args.registry, args.version, args.directory)
    elif args.wait:
        wait_visible(args.registry, args.version)
    else:
        publish(args.registry, args.version, args.directory, args.dry_run)


if __name__ == "__main__":
    try:
        main()
    except (RegistryError, OSError, ValueError, KeyError) as error:
        raise SystemExit(f"registry publication rejected: {error}") from error
