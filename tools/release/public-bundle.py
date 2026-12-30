#!/usr/bin/env python3
"""Download and verify the public canonical release bundle for an authorized tag."""
import argparse
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHA = re.compile(r"^[0-9a-f]{40}$")
TAG = re.compile(r"^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")


class PublicBundleError(RuntimeError):
    pass


def command(*args):
    result = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if result.returncode:
        raise PublicBundleError(f"{args[0]} failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout


def release_metadata(tag, attempts=12, delay=5):
    path = f"/repos/hopmesh/hop/releases/tags/{tag}"
    for index in range(attempts):
        result = subprocess.run(["gh", "api", path], cwd=ROOT, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, check=False)
        if result.returncode == 0:
            value = json.loads(result.stdout)
            if value.get("tag_name") != tag or value.get("draft") is not False or value.get("prerelease") is not False:
                raise PublicBundleError("canonical release identity is wrong or not public")
            return value
        error = result.stderr.decode("utf-8", "replace")
        if "HTTP 404" not in error:
            raise PublicBundleError(f"canonical release lookup failed: {error.strip()}")
        if index + 1 < attempts:
            print(f"canonical release {tag} is not public yet", file=sys.stderr)
            time.sleep(delay)
    raise PublicBundleError(f"canonical release {tag} is not public after {attempts} checks")


def signed_name_sets(tag):
    """The signed file names this tag's release may carry, one set per native target table."""
    spec = importlib.util.spec_from_file_location("native_artifacts", ROOT / "tools/native-artifacts.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    signed = {"native-artifacts.json", "native-artifacts.json.sig", "native-artifacts.provenance.sigstore.json"}
    return [set(table.values()) | signed for table in module.release_inventories(tag[1:])]


def react_native_name(tag):
    return f"hop-mesh-react-native-{tag[1:]}.tgz"


def validate_assets(release):
    """Check the public asset list and return the signed file names in it."""
    assets = release.get("assets")
    if not isinstance(assets, list):
        raise PublicBundleError("canonical release asset list is malformed")
    names = [asset.get("name") for asset in assets if isinstance(asset, dict)]
    package = react_native_name(release["tag_name"])
    signed = set(names) - {package}
    if (len(names) != len(assets) or len(set(names)) != len(names) or package not in names
            or signed not in signed_name_sets(release["tag_name"])):
        raise PublicBundleError("canonical release assets differ from the signed bundle plus the React Native package")
    if any(asset.get("state") != "uploaded" for asset in assets):
        raise PublicBundleError("canonical release contains an incomplete asset")
    return sorted(signed)


def verify_react_native(tag, source, destination=None):
    """Require a build attestation from this tag's release workflow for the public React Native file."""
    name = react_native_name(tag)
    with tempfile.TemporaryDirectory(prefix="hop-react-native-") as temp:
        command("gh", "release", "download", tag, "--repo", "hopmesh/hop", "--dir", temp, "--pattern", name)
        command("gh", "attestation", "verify", str(Path(temp) / name), "--repo", "hopmesh/hop",
                "--cert-identity", f"https://github.com/hopmesh/hop/.github/workflows/release.yml@refs/tags/{tag}",
                "--source-ref", f"refs/tags/{tag}", "--source-digest", source, "--deny-self-hosted-runners")
        print(f"React Native provenance verified: {name} source={source}")
        if destination is not None:
            # Exclusive creation prevents replacing a path that appeared during verification.
            created = False
            try:
                with destination.open("xb") as target:
                    created = True
                    with (Path(temp) / name).open("rb") as source_file:
                        shutil.copyfileobj(source_file, target)
                (Path(temp) / name).unlink()
            except BaseException:
                if created:
                    destination.unlink(missing_ok=True)
                raise


def download(tag, source, output, react_native_output=None):
    if react_native_output is not None:
        if react_native_output.exists() or react_native_output.is_symlink():
            raise PublicBundleError("React Native output path already exists")
        if react_native_output.resolve().is_relative_to(output.resolve()):
            raise PublicBundleError("React Native output path is inside the signed bundle")
    release = release_metadata(tag)
    signed = validate_assets(release)
    if output.exists():
        raise PublicBundleError("output path already exists")
    output.mkdir(parents=True)
    success = False
    react_native_created = False
    try:
        # Only the signed files: verify-provenance rejects a directory holding anything else.
        patterns = [part for name in signed for part in ("--pattern", name)]
        command("gh", "release", "download", tag, "--repo", "hopmesh/hop", "--dir", str(output), *patterns)
        manifest = json.loads((output / "native-artifacts.json").read_text(encoding="utf-8"))
        run_id = manifest["builder"]["run_id"]
        attempt = manifest["builder"]["run_attempt"]
        if type(run_id) is not int or run_id < 1 or type(attempt) is not int or attempt < 1:
            raise PublicBundleError("signed manifest run identity is invalid")
        command(sys.executable, str(ROOT / "tools/native-artifacts.py"), "verify-provenance",
                "--manifest", str(output / "native-artifacts.json"),
                "--signature", str(output / "native-artifacts.json.sig"),
                "--public-key", str(ROOT / "tools/native-artifacts-public.pem"),
                "--directory", str(output), "--provenance-bundle",
                str(output / "native-artifacts.provenance.sigstore.json"), "--source-sha", source,
                "--tag", tag, "--run-id", str(run_id), "--run-attempt", str(attempt))
        verify_react_native(tag, source, react_native_output)
        react_native_created = react_native_output is not None
        print(f"public release verified: {tag} source={source} run={run_id}/{attempt}")
        success = True
    finally:
        if not success:
            try:
                shutil.rmtree(output)
            finally:
                if react_native_created:
                    react_native_output.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--react-native-output", type=Path)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not TAG.fullmatch(args.tag) or not SHA.fullmatch(args.source_sha):
        parser.error("tag or source SHA is invalid")
    if args.dry_run:
        print(f"would verify public release {args.tag} for {args.source_sha}")
        return
    download(args.tag, args.source_sha, args.output, args.react_native_output)


if __name__ == "__main__":
    try:
        main()
    except (PublicBundleError, OSError, ValueError, KeyError) as error:
        raise SystemExit(f"public bundle rejected: {error}") from error
