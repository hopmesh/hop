#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import re
import sys
from pathlib import Path
root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("authority", root / "tools/artifact-publication-guard.py")
authority = importlib.util.module_from_spec(spec)
spec.loader.exec_module(authority)
text = (root / ".github/workflows/release.yml").read_text()

def check(workflow):
    jobs = dict(authority.jobs(workflow))
    assert "authorize-ci" in jobs
    assert "tools/native-artifacts.py authorize-ci --source-sha" in jobs["authorize-ci"]
    assert "tools/release/authorize-registry.py" in jobs["authorize-ci"]
    for registry in ("npm", "pypi", "rubygems", "hex", "pubdev", "crates"):
        job = jobs[registry]
        assert "authorize-ci" in authority.needs_of(job)
        assert f"build-{registry}" in authority.needs_of(job)
        assert "environment: registry" in job
        assert "actions/download-artifact@" in job
        assert "tools/release-artifact.py verify" in job
        assert f"tools/release/registry.py {registry} " in job
    assert set(("npm", "pypi", "rubygems", "hex", "pubdev", "crates")) <= authority.needs_of(jobs["verify"])
    assert "tools/native-artifacts.py verify-provenance" in jobs["verify"]
    assert "sdk/go/acceptance/run.sh" in jobs["verify"]
    assert '--relay-bin "$PWD/target/debug/hop-relayd"' in jobs["verify"]
    assert '--bundle "$RUNNER_TEMP/native-bundle"' not in jobs["verify"]

check(text)
for original, broken in (
    ("needs: [authorize-ci, build-npm]", "needs: [build-npm]"),
    ("environment: registry", "environment: release"),
    ("tools/release-artifact.py verify", "tools/release-artifact.py missing"),
):
    changed = text.replace(original, broken, 1)
    assert changed != text
    try:
        check(changed)
    except AssertionError:
        pass
    else:
        raise AssertionError(f"workflow check failed to reject {original}")
print("registry workflow authority tests passed")
PY
