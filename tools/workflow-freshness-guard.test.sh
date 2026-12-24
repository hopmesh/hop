#!/usr/bin/env bash
# Self-test for tools/workflow-freshness-guard.py.
#
# The point of a guard's self-test in this repo is to prove the guard can FAIL, because a check that
# cannot detect its own defect is worse than no check: it manufactures confidence. So every case below
# pins a state the guard must REJECT, and only the last two pin what it must accept.
#
# The cases are the three real failure modes observed in 2026-08, plus the one that would make the guard
# itself dishonest:
#   1. the job only ever skipped              (bootstrap-apply: twelve pull_request runs, apply skipped)
#   2. the job ran, but too long ago          (runtime-deploy: nine days dead)
#   3. the API cannot be reached              (must FAIL, never pass, or the guard is decorative)
#   4. a run whose conclusion is success but whose job is null/cancelled (the green-tick illusion)
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
guard="$here/tools/workflow-freshness-guard.py"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fails=0
NOW="2026-08-16T12:00:00+00:00"

# The manifest names three workflows (runtime-deploy, sync-components and native-artifacts). Fixtures
# must answer for all of them, so the builder emits a complete set and the case under test overrides
# just one.

build_fixture() {
  # $1 = path, $2 = python dict body overriding specific URL fragments
  python3 - "$1" "$2" <<'PY'
import json, sys
path, override = sys.argv[1], sys.argv[2]
base = {}
# every manifest workflow answers with one recent run whose job really succeeded. These pairs must
# match tools/workflow-freshness.json exactly: the guard reads the real manifest, so a fixture keyed
# to a workflow the manifest does not list proves nothing, and a listed workflow with no fixture
# errors out (fails closed) for the wrong reason.
# The deploy entry reads only runs that CI started. Its fixture is keyed to the filtered request, so a
# guard that asked for every run would find no answer and fail every case that expects a pass.
for wf, job, rid, key, event in (
        ("native-artifacts.yml", "Sign and attest native release bundle", 1, "workflows/native-artifacts.yml/runs", "push"),
        ("sync-components.yml", "Auto-export changed components", 3, "workflows/sync-components.yml/runs", "push"),
        ("runtime-deploy.yml", "Deploy runtime from canonical hop main", 5,
         "workflows/runtime-deploy.yml/runs?event=workflow_run&", "workflow_run")):
    base[key] = {"workflow_runs": [{"id": rid, "event": event, "updated_at": "2026-08-15T12:00:00Z"}]}
    base[f"runs/{rid}/jobs"] = {"jobs": [{"name": job, "conclusion": "success",
                                          "completed_at": "2026-08-15T12:00:00Z"}]}
base.update(json.loads(override))
json.dump(base, open(path, "w"))
PY
}

expect() { # $1 = label, $2 = expected rc (0 pass / 1 fail), $3 = fixture path
  out="$("$guard" --fixture "$3" --now "$NOW" 2>&1)"; rc=$?
  if [ "$rc" -eq "$2" ]; then
    printf '  ok    %-46s rc=%s\n' "$1" "$rc"
  else
    printf '  FAIL  %-46s rc=%s want=%s\n' "$1" "$rc" "$2"; printf '%s\n' "$out" | sed 's/^/          /' | head -6
    fails=$((fails+1))
  fi
}

# --- 1. the job only ever skipped: bootstrap-apply's real history -------------------------------------
# The shape is bootstrap-apply's real history: the meaningful job skipped while a cheap validate job
# succeeded, so the RUN was green. Asserted against a listed workflow because that history is exactly
# what a listed job can also do.
build_fixture "$tmp/only-skipped.json" '{
  "runs/1/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "skipped", "completed_at": "2026-08-15T12:00:00Z"},
                            {"name": "validate", "conclusion": "success", "completed_at": "2026-08-15T12:00:00Z"}]}
}'
expect "job only ever skipped is REJECTED" 1 "$tmp/only-skipped.json"

# --- 2. ran, but outside the window: runtime-deploy's nine days ---------------------------------------
build_fixture "$tmp/stale.json" '{
  "runs/3/jobs": {"jobs": [{"name": "Auto-export changed components", "conclusion": "success",
                             "completed_at": "2026-07-01T12:00:00Z"}]}
}'
expect "last real run outside window is REJECTED" 1 "$tmp/stale.json"

build_fixture "$tmp/path-filtered-old-success.json" '{
  "runs/1/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "success",
                             "completed_at": "2026-07-01T12:00:00Z"}]}
}'
expect "old path-filtered success is ACCEPTED" 0 "$tmp/path-filtered-old-success.json"

build_fixture "$tmp/path-filtered-old-failure.json" '{
  "runs/1/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "failure",
                             "completed_at": "2026-07-01T12:00:00Z"}]}
}'
expect "old path-filtered failure is REJECTED" 1 "$tmp/path-filtered-old-failure.json"

# --- 3. the API is unreachable: must FAIL, not pass -------------------------------------------------
build_fixture "$tmp/api-down.json" '{"workflows/native-artifacts.yml/runs": "__ERROR__"}'
expect "unreachable API is REJECTED (fails closed)" 1 "$tmp/api-down.json"

# --- 4. green run, null job conclusion: the illusion itself ------------------------------------------
build_fixture "$tmp/null-job.json" '{
  "runs/3/jobs": {"jobs": [{"name": "Auto-export changed components", "conclusion": null,
                             "completed_at": null}]}
}'
expect "null job conclusion is REJECTED" 1 "$tmp/null-job.json"

# --- 5. a malformed response must not read as fresh --------------------------------------------------
build_fixture "$tmp/malformed.json" '{"workflows/sync-components.yml/runs": {"unexpected": true}}'
expect "response missing workflow_runs is REJECTED" 1 "$tmp/malformed.json"

# --- 6. a real run inside the window passes, so the guard is not merely always-red ------------------
build_fixture "$tmp/fresh.json" '{}'
expect "all jobs fresh is ACCEPTED" 0 "$tmp/fresh.json"

# --- 7. skipped runs in FRONT of a real one still pass ----------------------------------------------
# bootstrap-apply's history is a wall of skips; the guard must look past them rather than stop at the
# first run and call it never-ran. This is the case a shallower scan would get wrong.
build_fixture "$tmp/skips-then-real.json" '{
  "workflows/sync-components.yml/runs": {"workflow_runs": [{"id": 20, "updated_at": "2026-08-15T12:00:00Z"},
                                                            {"id": 21, "updated_at": "2026-08-14T12:00:00Z"},
                                                            {"id": 3,  "updated_at": "2026-08-15T12:00:00Z"}]},
  "runs/20/jobs": {"jobs": [{"name": "Auto-export changed components", "conclusion": "skipped", "completed_at": "2026-08-15T12:00:00Z"}]},
  "runs/21/jobs": {"jobs": [{"name": "Auto-export changed components", "conclusion": "skipped", "completed_at": "2026-08-14T12:00:00Z"}]}
}'
expect "skips ahead of a real run still ACCEPTED" 0 "$tmp/skips-then-real.json"

# --- 8. latest real run failure: PROC-018 ------------------------------------------------------------
# Chronic job failure must not be accepted as fresh. A failing run inside the age window must fail closed.
build_fixture "$tmp/latest-failed.json" '{
  "runs/1/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "failure",
                             "completed_at": "2026-08-15T12:00:00Z"}]}
}'
expect "latest real run failure is REJECTED" 1 "$tmp/latest-failed.json"

# Failure after a prior success must also fail: the most recent execution was broken.
build_fixture "$tmp/failure-after-success.json" '{
  "workflows/native-artifacts.yml/runs": {"workflow_runs": [{"id": 10, "updated_at": "2026-08-15T12:00:00Z"},
                                                            {"id": 1,  "updated_at": "2026-08-14T12:00:00Z"}]},
  "runs/10/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "failure",
                              "completed_at": "2026-08-15T12:00:00Z"}]},
  "runs/1/jobs": {"jobs": [{"name": "Sign and attest native release bundle", "conclusion": "success",
                             "completed_at": "2026-08-14T12:00:00Z"}]}
}'
expect "failure after success is REJECTED" 1 "$tmp/failure-after-success.json"

# --- 9. the runtime deploy ---------------------------------------------------------------------------
# A run that CI started for a commit whose CI did not succeed validates and skips the deploy job. Such
# a run reports success when its validation passes. With nothing real behind it that is the nine dead
# days of 2026-08.
deploy_runs='"workflows/runtime-deploy.yml/runs?event=workflow_run&"'
deploy_skipped='{"name": "Runtime deployment authority validation", "conclusion": "success", "completed_at": "2026-08-15T12:00:00Z"},
                {"name": "Deploy runtime from canonical hop main", "conclusion": "skipped", "completed_at": "2026-08-15T12:00:00Z"}'
deploy_ran='{"name": "Deploy runtime from canonical hop main", "conclusion": "success", "completed_at": "2026-08-15T12:00:00Z"}'
build_fixture "$tmp/deploy-only-skipped.json" '{
  '"$deploy_runs"': {"workflow_runs": [{"id": 30, "event": "workflow_run", "updated_at": "2026-08-15T12:00:00Z"},
                                       {"id": 31, "event": "workflow_run", "updated_at": "2026-08-15T11:00:00Z"}]},
  "runs/30/jobs": {"jobs": ['"$deploy_skipped"']},
  "runs/31/jobs": {"jobs": ['"$deploy_skipped"']}
}'
expect "deploy job only ever skipped is REJECTED" 1 "$tmp/deploy-only-skipped.json"

build_fixture "$tmp/deploy-stale.json" '{
  "runs/5/jobs": {"jobs": [{"name": "Deploy runtime from canonical hop main", "conclusion": "success",
                             "completed_at": "2026-08-07T12:00:00Z"}]}
}'
expect "deploy nine days old is REJECTED" 1 "$tmp/deploy-stale.json"

# 2026-12-23: every deploy failed for twelve hours. The newest real run is what counts.
build_fixture "$tmp/deploy-failed.json" '{
  '"$deploy_runs"': {"workflow_runs": [{"id": 32, "event": "workflow_run", "updated_at": "2026-08-16T08:13:00Z"},
                                       {"id": 5,  "event": "workflow_run", "updated_at": "2026-08-15T12:00:00Z"}]},
  "runs/32/jobs": {"jobs": [{"name": "Deploy runtime from canonical hop main", "conclusion": "failure",
                              "completed_at": "2026-08-16T08:13:00Z"}]}
}'
expect "latest deploy failure is REJECTED" 1 "$tmp/deploy-failed.json"

build_fixture "$tmp/deploy-behind-skips.json" '{
  '"$deploy_runs"': {"workflow_runs": [{"id": 30, "event": "workflow_run", "updated_at": "2026-08-15T12:00:00Z"},
                                       {"id": 31, "event": "workflow_run", "updated_at": "2026-08-15T11:00:00Z"},
                                       {"id": 5,  "event": "workflow_run", "updated_at": "2026-08-15T10:00:00Z"}]},
  "runs/30/jobs": {"jobs": ['"$deploy_skipped"']},
  "runs/31/jobs": {"jobs": ['"$deploy_skipped"']}
}'
expect "a deploy behind skipped runs is ACCEPTED" 0 "$tmp/deploy-behind-skips.json"

# A dispatch with the plan operation runs the same job to success and applies nothing. It is newer
# than the failed deploy here, and it must not be read as a deploy. The list is what a request that
# lost its filter would return, so this pins the check made on each run as well.
build_fixture "$tmp/deploy-plan-ahead-of-failure.json" '{
  '"$deploy_runs"': {"workflow_runs": [{"id": 33, "event": "workflow_dispatch", "updated_at": "2026-08-16T09:00:00Z"},
                                       {"id": 32, "event": "workflow_run", "updated_at": "2026-08-16T08:13:00Z"}]},
  "runs/33/jobs": {"jobs": ['"$deploy_ran"']},
  "runs/32/jobs": {"jobs": [{"name": "Deploy runtime from canonical hop main", "conclusion": "failure",
                              "completed_at": "2026-08-16T08:13:00Z"}]}
}'
expect "a plan dispatch ahead of a failed deploy is REJECTED" 1 "$tmp/deploy-plan-ahead-of-failure.json"

# The same for the other way a plan could hide a dead deploy: nothing but plans and pull request runs.
build_fixture "$tmp/deploy-only-other-events.json" '{
  '"$deploy_runs"': {"workflow_runs": [{"id": 33, "event": "workflow_dispatch", "updated_at": "2026-08-16T09:00:00Z"},
                                       {"id": 34, "event": "pull_request", "updated_at": "2026-08-16T08:00:00Z"},
                                       {"id": 35, "updated_at": "2026-08-16T07:00:00Z"}]},
  "runs/33/jobs": {"jobs": ['"$deploy_ran"']},
  "runs/34/jobs": {"jobs": ['"$deploy_ran"']},
  "runs/35/jobs": {"jobs": ['"$deploy_ran"']}
}'
expect "runs of other events never count as a deploy" 1 "$tmp/deploy-only-other-events.json"

# --- 8. the manifest itself must be non-empty and complete ------------------------------------------
python3 - <<'PY'
import json, pathlib, sys
import yaml
p = pathlib.Path("tools/workflow-freshness.json")
d = json.loads(p.read_text())
assert d.get("workflows"), "manifest declares no workflows"
# The production deploy is the first thing this file exists for. It was once left out on the belief
# that another repository covered it.
assert "runtime-deploy.yml" in [e.get("file") for e in d["workflows"]], "runtime-deploy.yml is not listed"
for e in d["workflows"]:
    for k in ("file", "job", "max_age_days", "why"):
        assert k in e, f"{e} missing {k}"
    assert pathlib.Path(".github/workflows", e["file"]).is_file(), f"{e['file']} does not exist"
    # The guard finds the job by its name in a run. A job renamed in the workflow would read as a
    # job that never ran, a day later and for the wrong reason. A matrix job's run names carry the
    # matrix values, so it could never be found.
    doc = yaml.load(pathlib.Path(".github/workflows", e["file"]).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    named = [job for job in doc.get("jobs", {}).values() if isinstance(job, dict) and job.get("name") == e["job"]]
    assert len(named) == 1, f"{e['file']}: {len(named)} jobs are named {e['job']!r}"
    assert "matrix" not in (named[0].get("strategy") or {}), f"{e['file']}: {e['job']!r} is a matrix job"
    # An event narrows the runs to the ones that can do the work. The deploy must have it: its job
    # also succeeds for a plan only dispatch.
    if e["file"] == "runtime-deploy.yml":
        assert e.get("event") == "workflow_run", "runtime-deploy.yml must read only runs that CI started"
    assert len(e["why"]) > 40, f"{e['file']}: 'why' must say why, not just restate the name"
    # The first version of this manifest carried windows wider than the outages they were written for
    # (14d for a 9d outage, 120d for a 25d drift), which would have stayed green throughout. Every job
    # with a window fires on every merge to main, so a window above a few missed merges cannot
    # detect anything. Path-filtered workflows have no fixed cadence and use null.
    assert e["max_age_days"] is None or e["max_age_days"] <= 7, (
        f"{e['file']}: max_age_days={e['max_age_days']} is wider than the cadence it claims to police; "
        "a window bigger than the outage is decoration"
    )
print("  ok    manifest is complete, files exist, windows are tight enough to catch something")
PY
[ $? -eq 0 ] || fails=$((fails+1))

if [ "$fails" -ne 0 ]; then
  echo "workflow-freshness-guard.test: $fails case(s) FAILED"
  exit 1
fi
echo "workflow-freshness-guard.test: all cases passed"
