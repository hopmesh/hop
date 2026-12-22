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
assets = [{"name": name, "state": "uploaded"} for name in sorted(mod.expected_names())]
release = {"tag_name": tag, "draft": False, "prerelease": False, "assets": assets}
mod.validate_assets(release)
for bad in (assets[:-1], assets + [assets[0]], [dict(assets[0], state="starter"), *assets[1:]]):
    try:
        mod.validate_assets(dict(release, assets=bad))
    except mod.PublicBundleError:
        pass
    else:
        raise AssertionError("invalid public inventory accepted")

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
    def fake_command(*args):
        issued.append(args)
        if args[:3] == ("gh", "release", "download"):
            (output / "native-artifacts.json").write_text(json.dumps({"builder": {"run_id": 42, "run_attempt": 2}}))
        else:
            assert "verify-provenance" in args
            assert args[args.index("--source-sha") + 1] == sha
            assert args[args.index("--tag") + 1] == tag
            assert args[args.index("--run-id") + 1] == "42"
            assert args[args.index("--run-attempt") + 1] == "2"
        return b""
    mod.command = fake_command
    try:
        mod.download(tag, sha, output)
        assert len(issued) == 2
        import shutil
        shutil.rmtree(output)
        def failed_verifier(*args):
            if args[:3] == ("gh", "release", "download"):
                (output / "native-artifacts.json").write_text(json.dumps({"builder": {"run_id": 42, "run_attempt": 2}}))
                return b""
            raise mod.PublicBundleError("bad signature")
        mod.command = failed_verifier
        try:
            mod.download(tag, sha, output)
        except mod.PublicBundleError:
            pass
        else:
            raise AssertionError("failed provenance accepted")
        assert not output.exists(), "failed verification left output"
        sys.argv = ["public-bundle.py", "--tag", tag, "--source-sha", sha, "--output", str(output), "--dry-run"]
        mod.command = lambda *args: (_ for _ in ()).throw(AssertionError("dry run invoked a command"))
        mod.main()
        assert not output.exists(), "dry run wrote output"
    finally:
        mod.release_metadata, mod.command = saved_metadata, saved_command
print("public bundle tests passed")
PY
