#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import re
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
    # The Apple manifest follows the version, and its checksum line is not a version literal.
    apple_before = before["sdk/apple/Package.swift"].decode()
    apple_after = (fixture / "sdk/apple/Package.swift").read_text()
    assert "releases/download/v0.0.4/libhop.xcframework.zip" in apple_after
    assert len(re.findall(r"releases/download/v[0-9.]+/libhop\.xcframework\.zip", apple_after)) == 1
    checksum = re.search(r'checksum: "[0-9a-f]{64}"', apple_before)
    assert checksum and checksum.group(0) in apple_after, "set-version rewrote the Apple checksum"
    apple_readme = (fixture / "sdk/apple/README.md").read_text()
    assert 'hop-sdk-apple.git", from: "0.0.4")' in apple_readme
    assert "`v0.0.4/libhop.xcframework.zip`" in apple_readme
    assert "install-local-xcframework.py --version v0.0.4`" in apple_readme
    assert 'default="v0.0.4"' in (fixture / "sdk/apple/install-local-xcframework.py").read_text()
    assert 'hop-mesh-core = "0.0.4"' in (fixture / "apps/web/site/src/pages/docs/quickstart.astro").read_text()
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
