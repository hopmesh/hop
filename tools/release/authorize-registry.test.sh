#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("authorize_registry", root / "tools/release/authorize-registry.py")
auth = importlib.util.module_from_spec(spec)
spec.loader.exec_module(auth)
sha = "a" * 40
ref = "refs/tags/v0.0.3"
env = {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop", "GITHUB_EVENT_NAME": "push",
       "GITHUB_REF_PROTECTED": "true", "GITHUB_REF": ref, "GITHUB_SHA": sha}
event = {"repository": {"full_name": "hopmesh/hop"}, "ref": ref, "before": "0" * 40,
         "after": sha, "created": True, "deleted": False, "forced": False}
assert auth.validate_event(env, event) == ("v0.0.3", sha)
for field, bad in (("created", False), ("deleted", True), ("forced", True), ("before", "b" * 40), ("after", "b" * 40)):
    changed = dict(event, **{field: bad})
    try:
        auth.validate_event(env, changed)
    except auth.AuthorizationError:
        pass
    else:
        raise AssertionError(f"accepted invalid {field}")
for field, bad in (("GITHUB_REF_PROTECTED", "false"), ("GITHUB_EVENT_NAME", "workflow_dispatch"),
                   ("GITHUB_REPOSITORY", "someone/else"), ("GITHUB_REF", "refs/heads/main")):
    try:
        auth.validate_event(dict(env, **{field: bad}), event)
    except auth.AuthorizationError:
        pass
    else:
        raise AssertionError(f"accepted invalid {field}")
environment = {"name": "registry", "deployment_branch_policy": {"custom_branch_policies": True, "protected_branches": False}}
policies = {"total_count": 1, "branch_policies": [{"name": "v*", "type": "tag"}]}
auth.validate_environment(environment, policies)
for bad in ({"total_count": 0, "branch_policies": []},
            {"total_count": 1, "branch_policies": [{"name": "v*", "type": "branch"}]},
            {"total_count": 2, "branch_policies": [{"name": "v*", "type": "tag"}]}):
    try:
        auth.validate_environment(environment, bad)
    except auth.AuthorizationError:
        pass
    else:
        raise AssertionError("accepted unprotected environment")
run = {"id": 1, "run_attempt": 1, "head_sha": sha, "head_branch": "main", "event": "push",
       "path": ".github/workflows/native-artifacts.yml", "display_title": f"Native artifacts for {sha}",
       "status": "completed", "conclusion": "success"}
assert auth.select_native({"total_count": 1, "workflow_runs": [run]}, sha) == run
for bad in (dict(run, conclusion="failure"), dict(run, event="workflow_dispatch"), dict(run, head_sha="b" * 40)):
    try:
        auth.select_native({"total_count": 1, "workflow_runs": [bad]}, sha)
    except auth.AuthorizationError:
        pass
    else:
        raise AssertionError("accepted wrong native run")
with tempfile.TemporaryDirectory() as temp:
    fixture = Path(temp)
    (fixture / "Cargo.toml").write_text('[workspace.package]\nversion = "0.0.3"\n')
    event_path = fixture / "event.json"
    event_path.write_text(json.dumps(event))
    output = fixture / "output"
    output.write_text("unchanged")
    gh = fixture / "gh"
    gh.write_text("""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$GH_LOG"
case "$*" in
  *" -X "*|*" --method "*|*" -f "*|*" -F "*|*" --input "*)
    echo "$*" >> "$GH_WRITES"; exit 1 ;;
  *deployment-branch-policies*) echo '{"total_count":1,"branch_policies":[{"name":"v*","type":"tag"}]}' ;;
  *environments/registry*) echo '{"name":"registry","deployment_branch_policy":{"custom_branch_policies":true,"protected_branches":false}}' ;;
  *compare/*) printf '{"status":"identical","merge_base_commit":{"sha":"%s"}}\\n' "$TEST_SHA" ;;
  *native-artifacts.yml*) printf '{"total_count":1,"workflow_runs":[{"id":1,"run_attempt":1,"head_sha":"%s","head_branch":"main","event":"push","path":".github/workflows/native-artifacts.yml","display_title":"Native artifacts for %s","status":"completed","conclusion":"success"}]}\\n' "$TEST_SHA" "$TEST_SHA" ;;
  *) exit 1 ;;
esac
""")
    gh.chmod(0o755)
    git = fixture / "git"
    git.write_text('#!/usr/bin/env bash\nprintf \"%s\\\\n\" \"$TEST_SHA\"\n')
    git.chmod(0o755)
    auth.ROOT = fixture
    os.environ.update(env)
    os.environ.update({"GITHUB_EVENT_PATH": str(event_path), "GITHUB_OUTPUT": str(output),
                       "GH_LOG": str(fixture / "calls"), "GH_WRITES": str(fixture / "writes"),
                       "TEST_SHA": sha, "PATH": str(fixture) + os.pathsep + os.environ["PATH"]})
    sys.argv = ["authorize-registry.py", "--dry-run"]
    auth.main()
    assert output.read_text() == "unchanged", "dry run wrote GITHUB_OUTPUT"
    assert (fixture / "calls").is_file(), "GitHub read stub was not exercised"
    assert not (fixture / "writes").exists(), "dry run attempted a GitHub write"
print("registry authorization tests passed")
PY
