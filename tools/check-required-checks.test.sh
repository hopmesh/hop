#!/usr/bin/env bash
# Self-test the branch-protection required-check contract with isolated CI fixtures.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
GUARD="$HERE/check-required-checks.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0

DEFAULT_CONFIG='{"required_checks":["Detect changed areas","Rust checks","Web build","Automation authority guards","CI gate"]}'

run_case() {
  local label="$1" want="$2" ci_body="$3" config="${4:-$DEFAULT_CONFIG}" got output
  local dir
  dir="$(mktemp -d "$TMP/case.XXXXXX")"

  {
    printf 'name: CI\n'
    printf "on:\n  push:\n  merge_group:\n    types: [checks_requested]\n"
    printf 'jobs:\n'
    printf '%s' "$ci_body"
  } > "$dir/ci.yml"
  printf '%s\n' "$config" > "$dir/required-checks.json"

  if output="$(CI_FILE="$dir/ci.yml" REQUIRED_CHECKS_FILE="$dir/required-checks.json" bash "$GUARD" 2>&1)"; then
    got=pass
  else
    got=fail
  fi
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
    printf 'ok   [%s]: guard %s as expected\n' "$label" "$got"
  else
    fail=$((fail + 1))
    printf 'FAIL [%s]: expected %s, guard %s\n%s\n' "$label" "$want" "$got" "$output"
  fi
}

CHANGES=$'  changes:\n    name: Detect changed areas\n    steps:\n      - run: echo changes\n'
RUST=$'  rust:\n    name: Rust checks\n    needs: changes\n    steps:\n      - run: echo rust\n'
WEB=$'  web:\n    name: Web build\n    needs: changes\n    steps:\n      - run: echo web\n'
# PROC-016: the automation job is the one place commit-message-guard runs, unconditionally.
AUTOMATION=$'  automation:\n    name: Automation authority guards\n    steps:\n      - run: bash tools/commit-message-guard.sh --github-event\n'

gate() {
  printf '%s' $'  gate:\n    name: CI gate\n    runs-on: ubuntu-latest\n    if: always()\n    needs:\n'
  printf '%s' "$1"
  printf '%s' $'    steps:\n      - name: Fail closed\n        if: contains(needs.*.result, '\''failure'\'') || contains(needs.*.result, '\''cancelled'\'') || needs.changes.result != '\''success'\'' || needs.automation.result != '\''success'\''\n        run: exit 1\n'
}

GATE_OK="$(gate $'      - rust\n      - web\n      - automation\n      - changes\n')"

run_case "gate_and_automation_ok" pass "$CHANGES$RUST$WEB$AUTOMATION$GATE_OK"

# An absent trigger must not leave the queue waiting for an unreported required check.
sed '/  merge_group:/,+1d' "$TMP"/case.*/ci.yml > "$TMP/no-merge-group.yml"
if CI_FILE="$TMP/no-merge-group.yml" REQUIRED_CHECKS_FILE="$TMP"/case.*/required-checks.json bash "$GUARD" >/dev/null 2>&1; then
  fail=$((fail + 1))
  echo "FAIL [missing_merge_group]: guard passed"
else
  pass=$((pass + 1))
  echo "ok   [missing_merge_group]: guard fails as expected"
fi

GATE_NO_WEB="$(gate $'      - rust\n      - automation\n      - changes\n')"
run_case "internal_job_missing_from_gate" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_NO_WEB"

GATE_NO_CHANGES="$(gate $'      - rust\n      - web\n      - automation\n')"
run_case "change_detector_missing_from_gate" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_NO_CHANGES"

GATE_NO_ALWAYS="${GATE_OK/    if: always()$'\n'/}"
run_case "gate_without_always" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_NO_ALWAYS"

GATE_NO_VERDICT="${GATE_OK/failure/success}"
run_case "gate_without_failure_verdict" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_NO_VERDICT"

GATE_ALLOWS_SKIPPED_AUTOMATION="${GATE_OK/needs.automation.result/needs.automation.outcome}"
run_case "gate_allows_skipped_automation" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_ALLOWS_SKIPPED_AUTOMATION"

AUTOMATION_IF="${AUTOMATION/    steps:/    if: false$'\n'    steps:}"
run_case "automation_has_condition" fail "$CHANGES$RUST$WEB$AUTOMATION_IF$GATE_OK"

AUTOMATION_NEEDS="${AUTOMATION/    steps:/    needs: changes$'\n'    steps:}"
run_case "automation_has_dependency" fail "$CHANGES$RUST$WEB$AUTOMATION_NEEDS$GATE_OK"

AUTOMATION_NO_COMMIT_GUARD="${AUTOMATION/bash tools\/commit-message-guard.sh --github-event/echo automation}"
run_case "automation_without_commit_message_guard" fail "$CHANGES$RUST$WEB$AUTOMATION_NO_COMMIT_GUARD$GATE_OK"

RUST_RUNS_COMMIT_GUARD="${RUST/echo rust/bash tools\/commit-message-guard.sh --github-event}"
run_case "commit_message_guard_in_filtered_job" fail "$CHANGES$RUST_RUNS_COMMIT_GUARD$WEB$AUTOMATION$GATE_OK"

NONAME=$'  sneaky:\n    needs: changes\n    steps:\n      - run: echo hidden\n'
GATE_SNEAKY="$(gate $'      - rust\n      - web\n      - automation\n      - sneaky\n      - changes\n')"
run_case "job_without_name" fail "$CHANGES$RUST$WEB$AUTOMATION$NONAME$GATE_SNEAKY"

MATRIX=$'  matrixed:\n    name: Test (${{ matrix.os }})\n    needs: changes\n    steps:\n      - run: echo matrix\n'
GATE_MATRIX="$(gate $'      - rust\n      - web\n      - automation\n      - matrixed\n      - changes\n')"
run_case "templated_job_name" fail "$CHANGES$RUST$WEB$AUTOMATION$MATRIX$GATE_MATRIX"

run_case "no_gate_job" fail "$CHANGES$RUST$WEB$AUTOMATION"

ANCHOR_WEB="${WEB/  web:/  web: &web_anchor}"
run_case "anchored_job_visible" pass "$CHANGES$RUST$ANCHOR_WEB$AUTOMATION$GATE_OK"

COMMENT=$'  # CI gate: live branch protection requires this aggregate.\n'
run_case "job_level_comment_ignored" pass "$COMMENT$CHANGES$RUST$WEB$AUTOMATION$GATE_OK"

# The canonical required-checks.json must match ci.yml job names in order.
run_case "required_checks_config_drift" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_OK" \
  '{"required_checks":["Detect changed areas","Rust checks","Automation authority guards","CI gate"]}'
run_case "required_checks_config_reordered" fail "$CHANGES$RUST$WEB$AUTOMATION$GATE_OK" \
  '{"required_checks":["Rust checks","Detect changed areas","Web build","Automation authority guards","CI gate"]}'

# Exercise the workflow's actual cleanup script against paginated API fixtures.
if python3 - "$HERE/../.github/workflows/changelog.yml" "$TMP" <<'PY'
import json, os, pathlib, re, subprocess, sys

workflow = pathlib.Path(sys.argv[1]).read_text()
match = re.search(r"(?ms)^      - name: Close superseded changelog PRs\n.*?^        run: \|\n((?:          .*\n| *\n)+)", workflow)
if not match:
    raise SystemExit("cleanup step not found")
script = "\n".join(line[10:] for line in match.group(1).splitlines())
tmp = pathlib.Path(sys.argv[2])
bindir = tmp / "mock-bin"
bindir.mkdir()
gh = bindir / "gh"
gh.write_text("""#!/usr/bin/env bash
set -eu
if [ "$1" = api ] && [ "$2" = --paginate ]; then
  cat "$FIXTURE"
else
  printf '%s\\n' "$*" >> "$CALLS"
fi
""")
gh.chmod(0o755)
def pr(number, author, branch, repo="hopmesh/hop"):
    return {"number": number, "user": {"login": author},
            "head": {"ref": branch, "repo": {"full_name": repo}}}
fixture = tmp / "pulls.json"
fixture.write_text(json.dumps([
    [pr(1, "hop-component-sync[bot]", "chore/changelog-old"),
     pr(2, "somebody", "chore/changelog-human"),
     pr(3, "hop-component-sync[bot]", "feature/other"),
     pr(4, "hop-component-sync[bot]", "chore/changelog-new")],
    [pr(5, "hop-component-sync[bot]", "chore/changelog-fork", "other/fork"),
     pr(6, "hop-component-sync[bot]", "chore/changelog-shared"),
     pr(7, "somebody", "chore/changelog-shared")]
]))
calls = tmp / "calls"
env = dict(os.environ, PATH=str(bindir) + os.pathsep + os.environ["PATH"],
           FIXTURE=str(fixture), CALLS=str(calls), GITHUB_REPOSITORY="hopmesh/hop",
           KEEP_NUMBER="4", KEEP_BRANCH="chore/changelog-new")
subprocess.run(["bash", "-c", script], env=env, check=True)
actual = calls.read_text().splitlines()
expected = ["pr close 1 --repo hopmesh/hop",
            "api --method DELETE repos/hopmesh/hop/git/refs/heads/chore/changelog-old"]
if actual != expected:
    raise SystemExit(f"unsafe cleanup calls: {actual!r}")
print("ok   [changelog_cleanup]: only the superseded App PR and its branch were touched")
PY
then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
fi

printf '\n'
if [ "$fail" -eq 0 ]; then
  printf 'check-required-checks.test: all %s cases passed\n' "$pass"
else
  printf 'check-required-checks.test: %s case(s) FAILED\n' "$fail"
  exit 1
fi
