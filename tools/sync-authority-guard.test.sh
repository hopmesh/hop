#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("sync_guard", root / "tools/sync-authority-guard.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
workflow = (root / ".github/workflows/sync-components.yml").read_text()
components = json.loads((root / "tools/copybara/components.json").read_text())
guard.check_text(workflow, components)


def rejected(name, changed):
    try:
        guard.check_text(changed, components)
    except guard.SyncAuthorityError:
        return
    raise AssertionError(f"sync authority guard accepted: {name}")


rejected("missing environment", workflow.replace("      name: component-sync\n", "", 1))
rejected("wrong repository", workflow.replace('expected = "hopmesh/hop"', 'expected = "fork/hop"'))
rejected("missing main ref", workflow.replace('os.environ["REF"] == "refs/heads/main"', "True"))
rejected("unprotected ref", workflow.replace('os.environ["REF_PROTECTED"] == "true"', "True"))
rejected("actor replay", workflow.replace('os.environ["ACTOR"] == os.environ["TRIGGERING_ACTOR"]', "True"))
rejected("mutable image", workflow.replace("@sha256:87e2e9089344e64693faebb2ee0ed33b8797358c0420b0fa98325ca611e98679", "", 1))
rejected("broad token", workflow.replace("repositories: ${{ needs.select.outputs.repository }}", "repositories: hop", 1))
rejected("raw input", workflow.replace("SOURCE_TOKEN: ${{ github.token }}", "SOURCE_TOKEN: ${{ inputs.component }}", 1))
rejected("mapping drift", workflow.replace("          - hop-sdk-go\n", "", 1))
# import must pass the sanitized mirror PR ref to copybara; dropping COPYBARA_SOURCEREF trips the check.
rejected(
    "import missing PR ref",
    workflow.replace("COPYBARA_SOURCEREF: ${{ needs.select.outputs.source_ref }}", "", 1),
)
# The human-actor gate may be relaxed ONLY for import. Widening the carve-out to another direction (so a
# bot could trigger a write direction) must be rejected.
rejected(
    "human-actor carve-out widened",
    workflow.replace('if os.environ["DIRECTION"] != "import":', 'if os.environ["DIRECTION"] != "export":'),
)

# auto_export (push path) must stay push-gated and export-only.
rejected("auto_export not push-gated", workflow.replace("if: ${{ github.event_name == 'push' }}", "if: true", 1))
rejected("auto_export write direction", workflow.replace("SYNC_DIRECTION=export ", "SYNC_DIRECTION=import ", 1))
rejected("auto_export skips preflight", workflow.replace("python3 tools/copybara/auto-export-plan.py", "true", 1))
rejected("auto_export broad token", workflow.replace("repositories: ${{ steps.plan.outputs.repos }}", "repositories: hop", 1))

# Mirror-side pull_request_target sync-back is retired. The canonical dispatch path remains guarded
# by the import assertions above.
for name, entry in components.items():
    assert not (root / entry["prefix"] / ".github/workflows/sync-back.yml").exists(), name

# Reintroducing the retired privileged trigger must be rejected.
import tempfile
with tempfile.TemporaryDirectory() as temporary:
    fixture = Path(temporary)
    for relative in (".github/workflows/sync-components.yml", "tools/copybara/components.json",
                     "tools/copybara/auto-export-plan.py"):
        target = fixture / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((root / relative).read_bytes())
    guard.check(fixture)
    retired = fixture / components["hop-sdk-go"]["prefix"] / ".github/workflows/sync-back.yml"
    retired.parent.mkdir(parents=True)
    retired.write_text("on: pull_request_target\n")
    try:
        guard.check(fixture)
    except guard.SyncAuthorityError as error:
        assert "retired sync-back workflow returned" in str(error)
    else:
        raise AssertionError("guard accepted a restored sync-back workflow")

print("sync authority guard tests passed")
PY
