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
guard_spec = importlib.util.spec_from_file_location("execution_guard", root / "tools/executable-reference-guard.py")
execution_guard = importlib.util.module_from_spec(guard_spec)
guard_spec.loader.exec_module(execution_guard)
text = (root / ".github/workflows/release.yml").read_text()

def check(workflow):
    errors = []
    execution_guard.scan_release_authority(Path(".github/workflows/release.yml"), workflow, errors)
    assert not errors, errors
    jobs = dict(authority.jobs(workflow))
    assert "authorize-ci" in jobs
    assert "tools/native-artifacts.py authorize-ci --source-sha" in jobs["authorize-ci"]
    assert "tools/release/authorize-registry.py" in jobs["authorize-ci"]
    for registry in ("npm", "react-native", "pypi", "rubygems", "hex", "pubdev", "crates"):
        job = jobs[registry]
        assert "authorize-ci" in authority.needs_of(job)
        assert f"build-{registry}" in authority.needs_of(job)
        assert "environment: registry" in job
        assert "actions/download-artifact@" in job
        assert "tools/release-artifact.py verify" in job
        assert f"tools/release/registry.py {registry} " in job
    assert set(("npm", "react-native", "pypi", "rubygems", "hex", "pubdev", "crates")) <= authority.needs_of(jobs["verify"])
    # One job can write to the repository, and it attests the file before anyone can download it.
    assert re.search(r"(?m)^permissions:\n  contents: read$", workflow), "workflow default can write"
    writers = {name for name, body in jobs.items() if re.search(r"(?m)^ *contents: *write", body)}
    assert writers == {"react-native"}, f"jobs that can write to the repository: {sorted(writers)}"
    attach = jobs["react-native"]
    assert 0 < attach.find("uses: actions/attest-build-provenance@") < attach.find("tools/release/registry.py react-native ")
    assert "tools/release/public-bundle.py" in jobs["verify"]
    assert "tools/native-artifacts.py download-github" not in jobs["verify"]
    commands = [line.strip() for line in jobs["verify"].splitlines()
                if line.strip().startswith("bash sdk/go/acceptance/run.sh")]
    assert commands == [
        'bash sdk/go/acceptance/run.sh --version "v$VERSION" --relay-bin "$PWD/target/debug/hop-relayd"'
    ], f"unexpected Go acceptance command: {commands}"

check(text)
for original, broken in (
    ("needs: [authorize-ci, build-npm]", "needs: [build-npm]"),
    ("needs: [authorize-ci, build-react-native]", "needs: [build-react-native]"),
    ("permissions:\n  contents: read\n", "permissions:\n  contents: write\n"),
    ("  build-react-native:\n", "  build-react-native:\n    permissions:\n      contents: write\n"),
    ("uses: actions/attest-build-provenance@", "uses: actions/missing@"),
    ("environment: registry", "environment: release"),
    ("tools/release-artifact.py verify", "tools/release-artifact.py missing"),
    ('run: python3 tools/native-artifacts.py authorize-ci --source-sha "$SOURCE_SHA"',
     '# run: python3 tools/native-artifacts.py authorize-ci --source-sha "$SOURCE_SHA"'),
    ("  npm:\n    needs: [authorize-ci, build-npm]\n    if: ${{ needs.authorize-ci.outputs.eligible == 'true' }}",
     "  npm:\n    needs: [authorize-ci, build-npm]\n    if: ${{ always() }}"),
    ('--relay-bin "$PWD/target/debug/hop-relayd"', '--relay-bin "$PWD/target/debug/hop-relayd" --source-sha "$SOURCE_SHA"'),
    ('--relay-bin "$PWD/target/debug/hop-relayd"', '--relay-bin "$PWD/target/debug/hop-relayd" --in-tree'),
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
