#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("set_version", root / "tools/release/set-version.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
with tempfile.TemporaryDirectory() as temp:
    fixture = Path(temp)
    files = list(module.TARGETS) + list(module.LOCKS) + [
        "sdk/go/cmd/hop-install/main.go", "sdk/node/package-lock.json", "sdk/react-native/package-lock.json",
        "tools/release/set-version.py"
    ]
    for name in files:
        dest = fixture / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, dest)
    before = {name: (fixture / name).read_bytes() for name in files}
    for invalid in ("0.0.04", "00.0.4", "0.01.4"):
        result = subprocess.run([sys.executable, str(fixture / "tools/release/set-version.py"), invalid],
                                capture_output=True)
        assert result.returncode != 0, f"accepted invalid version {invalid}"
        assert all((fixture / name).read_bytes() == before[name] for name in files), "invalid version wrote files"
    changes = module.replacements(fixture, "0.0.4")
    assert all((fixture / name).read_bytes() == before[name] for name in files), "planning wrote files"
    for path, data in changes.items():
        path.write_text(data)
    assert 'version = "0.0.4"' in (fixture / "tools/copybara/copy.bara.sky").read_text()
    assert (fixture / "tools/copybara/copy.bara.sky").read_text().count('version = "0.0.4"') == 5
    assert 'version = "0.0.4"' in (fixture / "Cargo.toml").read_text()
    assert 'hopSdkVersion=0.0.4' in (fixture / "bearers/android/gradle.properties").read_text()
    assert all(path.read_text() == value for path, value in module.replacements(fixture, "0.0.4").items())
    bad = fixture / "sdk/node/package.json"
    bad.write_text('{}')
    try:
        module.replacements(fixture, "0.0.4")
    except ValueError:
        pass
    else:
        raise AssertionError("missing release version accepted")
print("set-version tests passed")
PY
