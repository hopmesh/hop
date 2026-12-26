#!/usr/bin/env bash
# Self-test for the workflow secret-scope guard. It has to redden on the exact historical shape: a
# workflow reading a secret name provisioned in no scope, and a job reading an environment-scoped name
# without declaring that environment. Names only appear here; no secret value is used anywhere.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import json
import shutil
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("guard", root / "tools/workflow-secrets-guard.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

# The real tree must pass, and must actually be checking something.
declared = guard.check_static(root)
assert declared, "the secret manifest is empty, so this guard would be vacuously green"

# Job environment parsing, both YAML shapes plus the absent case.
assert guard.job_environment("    environment: release\n") == "release"
assert guard.job_environment("    environment:\n      name: component-sync\n") == "component-sync"
assert guard.job_environment("    runs-on: ubuntu-latest\n") is None


def sandbox():
    work = Path(tempfile.mkdtemp())
    (work / ".github/workflows").mkdir(parents=True)
    (work / "tools").mkdir()
    shutil.copy(root / "tools/workflow-secrets.json", work / "tools/workflow-secrets.json")
    return work

# The App private key is usable only from the reviewed workflow set.
work = sandbox()
try:
    for workflow in (root / ".github/workflows").glob("*.yml"):
        shutil.copy(workflow, work / ".github/workflows" / workflow.name)
    manifest_path = work / "tools/workflow-secrets.json"
    manifest = json.loads(manifest_path.read_text())
    manifest["secrets"]["HOP_SYNC_APP_PRIVATE_KEY"]["workflows"].remove("billing-catalog.yml")
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    try:
        guard.check_static(work)
    except guard.WorkflowSecretsError as error:
        assert "workflow consumers drifted" in str(error)
    else:
        raise AssertionError("App private key consumer allowlist did not gate billing-catalog.yml")
finally:
    shutil.rmtree(work)

# Write-capable changelog and automerge tokens must never expand to every App installation repository.
for target_name in ("changelog.yml", "pr-automerge.yml"):
    work = sandbox()
    try:
        for workflow in (root / ".github/workflows").glob("*.yml"):
            shutil.copy(workflow, work / ".github/workflows" / workflow.name)
        target = work / ".github/workflows" / target_name
        text = target.read_text(encoding="utf-8")
        assert text.count("          repositories: hop\n") == 1
        target.write_text(text.replace("          repositories: hop\n", "", 1), encoding="utf-8")
        try:
            guard.check_static(work)
        except guard.WorkflowSecretsError as error:
            assert "App token repository or permission scope drifted" in str(error)
        else:
            raise AssertionError(f"{target_name} App token expanded to every installation repository")
    finally:
        shutil.rmtree(work)


def rejects(label, workflow_text, manifest_edit, fragment):
    work = sandbox()
    try:
        (work / ".github/workflows/example.yml").write_text(workflow_text, encoding="utf-8")
        manifest = json.loads((work / "tools/workflow-secrets.json").read_text())
        manifest["secrets"] = manifest_edit(manifest["secrets"])
        for entry in manifest["secrets"].values():
            entry.pop("workflows", None)
        (work / "tools/workflow-secrets.json").write_text(json.dumps(manifest), encoding="utf-8")
        try:
            guard.check_static(work)
        except guard.WorkflowSecretsError as error:
            assert fragment in str(error), f"{label}: wrong rejection: {error}"
            return
        raise AssertionError(f"{label}: guard accepted it")
    finally:
        shutil.rmtree(work)


ONLY_KNOWN = """\
name: example
jobs:
  publish:
    environment:
      name: component-sync
    steps:
      - uses: actions/create-github-app-token@v3
        with:
          app-id: ${{ secrets.HOP_SYNC_APP_ID }}
          private-key: ${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}
"""

# A workflow reading names that appear in NO scope and in no inventory. This is the ESP32 release
# path's historical shape: HOP_RELEASE_APP_ID and HOP_RELEASE_APP_PRIVATE_KEY were referenced by a
# workflow, set in no scope, and recorded nowhere, so the path silently could not run.
rejects(
    "undeclared secret names",
    ONLY_KNOWN.replace("HOP_SYNC_APP_ID", "HOP_GHOST_APP_ID").replace(
        "HOP_SYNC_APP_PRIVATE_KEY", "HOP_GHOST_APP_PRIVATE_KEY"
    ),
    lambda secrets: {},
    "no scope is declared for",
)

# The same names, provisioned only in an environment the reading job does not declare. This is the
# other half of the same defect: present somewhere, unreadable here.
rejects(
    "environment-scoped secret read from the wrong environment",
    ONLY_KNOWN.replace("      name: component-sync", "      name: release"),
    lambda secrets: {
        name: entry
        for name, entry in secrets.items()
        if name in ("HOP_SYNC_APP_ID", "HOP_SYNC_APP_PRIVATE_KEY")
    },
    "but the job declares environment release",
)

rejects(
    "environment-scoped secret read from a job with no environment",
    ONLY_KNOWN.replace("    environment:\n      name: component-sync\n", ""),
    lambda secrets: {
        name: entry
        for name, entry in secrets.items()
        if name in ("HOP_SYNC_APP_ID", "HOP_SYNC_APP_PRIVATE_KEY")
    },
    "but the job declares no environment",
)
# A workflow_dispatch workflow reading an organization or repository secret from a job with no environment (INFRA-008).
DISPATCH_WORKFLOW = """\\
name: example-dispatch
on:
  workflow_dispatch:
jobs:
  run:
    runs-on: ubuntu-latest
    steps:
      - run: echo "syncing"
        env:
          TOKEN: ${{ secrets.HOP_SYNC_TOKEN }}
"""

rejects(
    "workflow_dispatch job reading secret with no environment (INFRA-008)",
    DISPATCH_WORKFLOW,
    lambda secrets: {
        "HOP_SYNC_TOKEN": {
            "scope": "organization",
            "purpose": "sync",
            "blocked_on": "owner PAT",
        }
    },
    "reads declared organization secret `HOP_SYNC_TOKEN` in a workflow with workflow_dispatch, but declares no environment binding (INFRA-008)",
)


# A manifest entry no workflow reads is stale and must be reported, so the file stays a real inventory.
rejects(
    "stale manifest entry",
    ONLY_KNOWN,
    lambda secrets: {
        **{
            name: entry
            for name, entry in secrets.items()
            if name in ("HOP_SYNC_APP_ID", "HOP_SYNC_APP_PRIVATE_KEY")
        },
        "RETIRED_TOKEN": {"scope": "repository", "purpose": "nothing reads this"},
    },
    "declares unused secret names",
)

# secrets.GITHUB_TOKEN is runner-issued, provisioned by nobody, and must not need a manifest entry.
work = sandbox()
try:
    (work / ".github/workflows/example.yml").write_text(
        "name: example\njobs:\n  x:\n    steps:\n      - env:\n          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}\n",
        encoding="utf-8",
    )
    manifest = json.loads((work / "tools/workflow-secrets.json").read_text())
    manifest["secrets"] = {}
    (work / "tools/workflow-secrets.json").write_text(json.dumps(manifest), encoding="utf-8")
    guard.check_static(work)
finally:
    shutil.rmtree(work)

# A bare "secrets.json" in a comment is prose, not a read, and must not be mistaken for a secret name.
assert guard.secret_names("# tools/workflow-secrets.json records it\n") == set()
assert guard.secret_names("app-id: ${{ secrets.HOP_SYNC_APP_ID }}\n") == {"HOP_SYNC_APP_ID"}

# provisioned:false is a declared to-do, not an exemption. It must carry a reason...
rejects(
    "provisioned:false with no reason",
    ONLY_KNOWN,
    lambda secrets: {
        name: (
            {"scope": entry["scope"], "purpose": entry["purpose"], "provisioned": False}
            if name == "HOP_SYNC_APP_ID"
            else entry
        )
        for name, entry in secrets.items()
        if name in ("HOP_SYNC_APP_ID", "HOP_SYNC_APP_PRIVATE_KEY")
    },
    "provisioned:false with no blocked_on reason",
)

# ...and the workflow reading it must fail fast NAMING it, so the unwired path is never discovered by
# watching an expensive job die at an opaque downstream error. That is the ESP32 defect exactly.
rejects(
    "provisioned:false with no fail-fast step naming it",
    ONLY_KNOWN,
    lambda secrets: {
        name: (
            {**entry, "provisioned": False, "blocked_on": "the App does not exist yet"}
            if name == "HOP_SYNC_APP_ID"
            else entry
        )
        for name, entry in secrets.items()
        if name in ("HOP_SYNC_APP_ID", "HOP_SYNC_APP_PRIVATE_KEY")
    },
    "without a fail-fast step that names it",
)

# The ESP32 App credentials are GONE from the manifest, because the workflow that read them was deleted
# rather than left declaring a credential nobody could provision. A stale entry would now be caught by
# the unused-name check above, but assert it directly so the resolution cannot quietly regress.
assert "HOP_RELEASE_APP_ID" not in declared and "HOP_RELEASE_APP_PRIVATE_KEY" not in declared
assert not (root / ".github/workflows/libhop-esp-release.yml").exists()

# The drift-detector's own credential has to be inventoried, or INFRA-007's failure mode has no name.
assert "BRANCH_PROTECTION_TOKEN" in declared, "the branch-protection audit token is not inventoried"

# Every declared name must be asserted set/unset by the scheduled audit, in a job that can read it.
# Without this, the manifest is only self-consistent and a DELETED secret still reads as provisioned.
guard.check_presence_coverage(root, declared)


def rejects_coverage(label, mutate, fragment):
    work = sandbox()
    try:
        (work / ".github/workflows").mkdir(parents=True, exist_ok=True)
        source = root / ".github/workflows/branch-protection-audit.yml"
        (work / ".github/workflows/branch-protection-audit.yml").write_text(
            mutate(source.read_text(encoding="utf-8")), encoding="utf-8"
        )
        try:
            guard.check_presence_coverage(work, declared)
        except guard.WorkflowSecretsError as error:
            assert fragment in str(error), f"{label}: wrong rejection: {error}"
            return
        raise AssertionError(f"{label}: guard accepted it")
    finally:
        shutil.rmtree(work)


# A declared name with no presence assertion at all: nothing would ever notice its deletion.
rejects_coverage(
    "declared secret with no presence assertion",
    lambda text: text.replace("          BRANCH_PROTECTION_TOKEN: ${{ secrets.BRANCH_PROTECTION_TOKEN != '' }}\n", ""),
    "does not pass BRANCH_PROTECTION_TOKEN",
)

# A whole scope with no presence job.
rejects_coverage(
    "scope with no presence job",
    lambda text: text.replace("--assert-present environment:component-sync", "--assert-present nothing"),
    "runs `--assert-present environment:component-sync`",
)

# A presence job for an environment scope that does not declare the environment cannot read those
# secrets at all, so it would report every one of them unset (or, worse, be tuned to accept that).
rejects_coverage(
    "environment presence job without the environment",
    lambda text: text.replace("    environment:\n      name: component-sync\n", ""),
    "cannot read HOP_SYNC_APP_ID",
)

# And the report itself: names and set/unset only, failing when the live answer contradicts the file.
def presence(label, environ, scopes, expect_error, manifest=None):
    try:
        guard.assert_present(manifest or declared, scopes, environ)
    except guard.WorkflowSecretsError as error:
        assert expect_error and expect_error in str(error), f"{label}: wrong rejection: {error}"
        return
    assert not expect_error, f"{label}: guard accepted it"


live = {
    "ALERT_EMAIL": "true",
    "BRANCH_PROTECTION_TOKEN": "true",
}
presence("repository and organization inventory", live, ["organization", "repository"], None)
presence(
    "deleted branch protection token",
    {**live, "BRANCH_PROTECTION_TOKEN": "false"},
    ["organization", "repository"],
    "BRANCH_PROTECTION_TOKEN is declared provisioned in repository but is NOT set there",
)
# A provisioned:false to-do may be unset, and one that has since been satisfied must force the
# manifest to be updated. No name is in that state today, so these two cases declare one.
todo = {
    **declared,
    "BRANCH_PROTECTION_TOKEN": {
        **declared["BRANCH_PROTECTION_TOKEN"], "provisioned": False, "blocked_on": "test case",
    },
}
presence(
    "provisioned:false name that is unset",
    {**live, "BRANCH_PROTECTION_TOKEN": "false"},
    ["organization", "repository"],
    None,
    todo,
)
presence(
    "provisioned:false name that is now set",
    live,
    ["organization", "repository"],
    "clear provisioned:false",
    todo,
)

presence(
    "deleted alert address",
    {**live, "ALERT_EMAIL": "false"},
    ["organization", "repository"],
    "ALERT_EMAIL is declared provisioned in repository but is NOT set there",
)

component = {
    "HOP_SYNC_APP_ID": "true",
    "HOP_SYNC_APP_PRIVATE_KEY": "true",
}
presence("component-sync inventory", component, ["environment:component-sync"], None)
presence(
    "deleted App private key",
    {**component, "HOP_SYNC_APP_PRIVATE_KEY": "false"},
    ["environment:component-sync"],
    "HOP_SYNC_APP_PRIVATE_KEY is declared provisioned in environment:component-sync but is NOT set there",
)
# A name the workflow forgot to pass is UNKNOWN, never assumed present.
presence(
    "unmapped App id",
    {name: value for name, value in component.items() if name != "HOP_SYNC_APP_ID"},
    ["environment:component-sync"],
    "HOP_SYNC_APP_ID was not passed",
)
# A secret value must never be passed here: only the boolean form is accepted.
presence(
    "an App id value instead of a boolean",
    {**component, "HOP_SYNC_APP_ID": "123456"},
    ["environment:component-sync"],
    "HOP_SYNC_APP_ID was not passed",
)

# Verify canonical repository constant.
assert guard.REPOSITORY == "hopmesh/hop", f"expected hopmesh/hop, got {guard.REPOSITORY}"

# Verify repository identity check rejects archived or non-canonical repositories.
orig_run = guard.subprocess.run
try:
    # Test 1: archived repository is rejected
    class FakeResult:
        def __init__(self, returncode, stdout):
            self.returncode = returncode
            self.stdout = stdout
    guard.subprocess.run = lambda *a, **k: FakeResult(0, '{"full_name": "hopmesh/monorepo", "id": 100, "archived": true}')
    try:
        guard.verify_repo_identity("hopmesh/monorepo")
        assert False, "expected failure for archived repository"
    except guard.WorkflowSecretsError as err:
        assert "not canonical hopmesh/hop or is archived" in str(err)

    # Test 2: wrong repository name with identical secret names is rejected
    guard.subprocess.run = lambda *a, **k: FakeResult(0, '{"full_name": "attacker/hop", "id": 100, "archived": false}')
    try:
        guard.verify_repo_identity("attacker/hop")
        assert False, "expected failure for wrong repo"
    except guard.WorkflowSecretsError as err:
        assert "not canonical hopmesh/hop or is archived" in str(err)

    # Test 3: canonical repository succeeds
    guard.subprocess.run = lambda *a, **k: FakeResult(0, '{"full_name": "hopmesh/hop", "id": 100, "archived": false}')
    guard.verify_repo_identity("hopmesh/hop")
finally:
    guard.subprocess.run = orig_run

print("workflow secrets guard tests passed")
PY
