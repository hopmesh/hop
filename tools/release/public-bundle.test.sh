#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import json
import sys
import tempfile
from pathlib import Path
root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("public_bundle", root / "tools/release/public-bundle.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sha = "a" * 40
tag = "v0.0.4"
signed = sorted(mod.signed_name_sets(tag)[0])
package = "hop-mesh-react-native-0.0.4.tgz"
assets = [{"name": name, "state": "uploaded"} for name in (*signed, package)]
release = {"tag_name": tag, "draft": False, "prerelease": False, "assets": assets}
mod.validate_assets(release)
for bad in (assets[:-1], assets[1:], assets + [assets[0]], [dict(assets[0], state="starter"), *assets[1:]],
            assets + [{"name": "extra.tgz", "state": "uploaded"}],
            [*assets[:-1], {"name": "hop-mesh-react-native-0.0.3.tgz", "state": "uploaded"}]):
    try:
        mod.validate_assets(dict(release, assets=bad))
    except mod.PublicBundleError:
        pass
    else:
        raise AssertionError("invalid public inventory accepted")

# v0.1.0 was published before the wasm32 target existed; a later release without it is incomplete.
for version, accepted in (("0.1.0", True), ("0.2.0", False)):
    names = [name for name in signed if "wasm32" not in name] + [f"hop-mesh-react-native-{version}.tgz"]
    older = {"tag_name": f"v{version}", "assets": [{"name": name, "state": "uploaded"} for name in names]}
    try:
        mod.validate_assets(older)
    except mod.PublicBundleError:
        assert not accepted, f"v{version} without wasm32 was refused"
    else:
        assert accepted, f"v{version} without wasm32 was accepted"

class Response:
    def __init__(self, code, stdout=b"", stderr=b""):
        self.returncode, self.stdout, self.stderr = code, stdout, stderr
calls = []
def fake_run(command, **kwargs):
    calls.append(command)
    if len(calls) == 1:
        return Response(1, stderr=b"HTTP 404")
    return Response(0, stdout=json.dumps(release).encode())
saved_run, saved_sleep = mod.subprocess.run, mod.time.sleep
mod.subprocess.run = fake_run
mod.time.sleep = lambda delay: None
try:
    assert mod.release_metadata(tag, attempts=2, delay=0) == release
    assert len(calls) == 2
    calls.clear()
    mod.subprocess.run = lambda command, **kwargs: calls.append(command) or Response(1, stderr=b"HTTP 403")
    try:
        mod.release_metadata(tag, attempts=2, delay=0)
    except mod.PublicBundleError as error:
        assert "lookup failed" in str(error)
    else:
        raise AssertionError("lookup error accepted")
    assert len(calls) == 1
finally:
    mod.subprocess.run, mod.time.sleep = saved_run, saved_sleep

with tempfile.TemporaryDirectory() as temp:
    output = Path(temp) / "bundle"
    saved_metadata, saved_command = mod.release_metadata, mod.command
    mod.release_metadata = lambda value: release
    issued = []
    def fetch(args):
        patterns = [value for flag, value in zip(args, args[1:]) if flag == "--pattern"]
        target = Path(args[args.index("--dir") + 1])
        assert patterns == (signed if target == output else [package]), patterns
        if target == output:
            (output / "native-artifacts.json").write_text(json.dumps({"builder": {"run_id": 42, "run_attempt": 2}}))
        else:
            (target / package).write_bytes(b"downloaded package")
    def fake_command(*args):
        issued.append(args)
        if args[:3] == ("gh", "release", "download"):
            fetch(args)
        elif args[:3] == ("gh", "attestation", "verify"):
            assert not (Path(temp) / package).exists(), "package was exposed before attestation"
            assert Path(args[3]).name == package
            assert args[args.index("--cert-identity") + 1] == (
                "https://github.com/hopmesh/hop/.github/workflows/release.yml@refs/tags/v0.0.4")
            assert args[args.index("--source-ref") + 1] == "refs/tags/v0.0.4"
            assert args[args.index("--source-digest") + 1] == sha
            assert "--deny-self-hosted-runners" in args
        else:
            assert "verify-provenance" in args
            assert args[args.index("--source-sha") + 1] == sha
            assert args[args.index("--tag") + 1] == tag
            assert args[args.index("--run-id") + 1] == "42"
            assert args[args.index("--run-attempt") + 1] == "2"
        return b""
    mod.command = fake_command
    try:
        kept = Path(temp) / package
        mod.download(tag, sha, output, kept)
        assert kept.read_bytes() == b"downloaded package"
        assert len(issued) == 4
        import shutil
        shutil.rmtree(output)
        for destination in (kept, output / package):
            issued.clear()
            try:
                mod.download(tag, sha, output, destination)
            except mod.PublicBundleError:
                pass
            else:
                raise AssertionError("unsafe React Native output accepted")
            assert not issued, "unsafe output was refused after download"
        kept.unlink()
        for broken in ("verify-provenance", "attestation"):
            def failed_verifier(*args):
                if args[:3] == ("gh", "release", "download"):
                    fetch(args)
                elif broken in args:
                    raise mod.PublicBundleError("bad signature")
                return b""
            mod.command = failed_verifier
            try:
                mod.download(tag, sha, output, kept)
            except mod.PublicBundleError:
                pass
            else:
                raise AssertionError(f"failed {broken} accepted")
            assert not output.exists(), "failed verification left output"
            assert not kept.exists(), "failed verification left React Native output"
        mod.command = fake_command
        saved_copy = mod.shutil.copyfileobj
        def failed_copy(source, target):
            target.write(b"partial")
            raise OSError("copy failed")
        mod.shutil.copyfileobj = failed_copy
        try:
            try:
                mod.download(tag, sha, output, kept)
            except OSError as error:
                assert str(error) == "copy failed"
            else:
                raise AssertionError("failed package copy accepted")
            assert not output.exists() and not kept.exists(), "failed copy left output"
        finally:
            mod.shutil.copyfileobj = saved_copy
        sys.argv = ["public-bundle.py", "--tag", tag, "--source-sha", sha, "--output", str(output), "--dry-run"]
        mod.command = lambda *args: (_ for _ in ()).throw(AssertionError("dry run invoked a command"))
        mod.main()
        assert not output.exists(), "dry run wrote output"
    finally:
        mod.release_metadata, mod.command = saved_metadata, saved_command
print("public bundle tests passed")
PY
