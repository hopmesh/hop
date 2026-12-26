#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
guard="$root/tools/check-branch-protection.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# The guard makes calls to: the protection endpoint, the repo endpoint for allow_auto_merge (and
# GraphQL when that body hides the setting), and the environment endpoints for
# deployment_branch_policy.
# The stub dispatches on URL instead of returning one body for everything. It exits 97 on an
# unrecognized URL, proving the guard talks to the intended endpoints.
cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env sh
protection="https://api.github.com/repos/hopmesh/hop/branches/main/protection"
repo="https://api.github.com/repos/hopmesh/hop"
pages="https://api.github.com/repos/hopmesh/hop/pages"
graphql="https://api.github.com/graphql"
target=""
for argument in "$@"; do
  case "$argument" in
    "$protection") target=protection ;;
    "$graphql") target=graphql ;;
    "$repo") target=repo ;;
    "$pages") target=pages ;;
    https://api.github.com/repos/hopmesh/hop/rules/branches/main?*) target=rules ;;
    https://api.github.com/repos/hopmesh/hop/rulesets/*) target=ruleset ;;
    https://api.github.com/repos/hopmesh/hop/environments/*) target=env ;;
  esac
done
repo_body="${FAKE_REPO_BODY:-}"
[ -n "$repo_body" ] || repo_body='{"allow_auto_merge": true}'
pages_body="${FAKE_PAGES_BODY:-}"
[ -n "$pages_body" ] || pages_body='{"cname":"hopme.sh","protected_domain_state":"verified"}'
env_body="${FAKE_ENV_BODY:-}"
[ -n "$env_body" ] || env_body='{"protection_rules":[{"type":"branch_policy"}],"deployment_branch_policy":{"protected_branches":true,"custom_branch_policies":false}}'
case "$target" in
  protection) printf '%s\n%s\n' "$FAKE_BODY" "${FAKE_CODE:-200}" ;;
  repo) printf '%s\n%s\n' "$repo_body" "${FAKE_REPO_CODE:-200}" ;;
  pages) printf '%s\n%s\n' "$pages_body" "${FAKE_PAGES_CODE:-200}" ;;
  graphql)
    # A request that dies before any HTTP answer, as curl does on a DNS or TLS failure.
    if [ -n "${FAKE_GRAPHQL_EXIT:-}" ]; then
      echo "curl: (6) Could not resolve host: api.github.com" >&2
      exit "$FAKE_GRAPHQL_EXIT"
    fi
    # No default answer: a case that reaches GraphQL without saying what it returns is a mistake.
    # The guard reports a failed request as unknown, so the marker is what makes the mistake show.
    if [ -z "${FAKE_GRAPHQL_BODY:-}" ]; then
      echo "STUB-UNDECLARED-GRAPHQL" >&2
      exit 96
    fi
    printf '%s\n%s\n' "$FAKE_GRAPHQL_BODY" "${FAKE_GRAPHQL_CODE:-200}" ;;
  rules) printf '%s\n%s\n' "${FAKE_RULES_BODY:-[]}" "${FAKE_RULES_CODE:-200}" ;;
  ruleset) printf '%s\n%s\n' "${FAKE_RULESET_BODY:-{\"id\":123,\"enforcement\":\"active\",\"bypass_actors\":[]}}" "${FAKE_RULESET_CODE:-200}" ;;
  env) printf '%s\n%s\n' "$env_body" "${FAKE_ENV_CODE:-200}" ;;
  *) exit 97 ;;
esac
SH
chmod +x "$tmp/bin/curl"

run_case() {
  label="$1"
  expected="$2"
  body="$3"
  if output="$(PATH="$tmp/bin:$PATH" GH_TOKEN=test FAKE_BODY="$body" \
      FAKE_REPO_BODY="${CASE_REPO_BODY:-}" FAKE_REPO_CODE="${CASE_REPO_CODE:-}" \
      FAKE_PAGES_BODY="${CASE_PAGES_BODY:-}" FAKE_PAGES_CODE="${CASE_PAGES_CODE:-}" \
      FAKE_GRAPHQL_BODY="${CASE_GRAPHQL_BODY:-}" FAKE_GRAPHQL_CODE="${CASE_GRAPHQL_CODE:-}" \
      FAKE_GRAPHQL_EXIT="${CASE_GRAPHQL_EXIT:-}" \
      FAKE_ENV_BODY="${CASE_ENV_BODY:-}" FAKE_ENV_CODE="${CASE_ENV_CODE:-}" \
      FAKE_RULES_BODY="${CASE_RULES_BODY:-}" FAKE_RULES_CODE="${CASE_RULES_CODE:-}" \
      FAKE_RULESET_BODY="${CASE_RULESET_BODY:-}" FAKE_RULESET_CODE="${CASE_RULESET_CODE:-}" bash "$guard" 2>&1)"; then
    actual=pass
  else
    actual=fail
  fi
  if [ "$actual" != "$expected" ]; then
    printf 'branch-protection case %s: expected %s, got %s\n%s\n' \
      "$label" "$expected" "$actual" "$output" >&2
    exit 1
  fi
  if [[ "$output" == *"STUB-UNDECLARED-GRAPHQL"* ]]; then
    printf 'branch-protection case %s: reached GraphQL without declaring its answer\n%s\n' "$label" "$output" >&2
    exit 1
  fi
  # A failure has to say the right thing. CASE_SAYS must be in the output and CASE_NOT_SAYS must not.
  if [ -n "${CASE_SAYS:-}" ] && [[ "$output" != *"$CASE_SAYS"* ]]; then
    printf 'branch-protection case %s: output lacks "%s"\n%s\n' "$label" "$CASE_SAYS" "$output" >&2
    exit 1
  fi
  if [ -n "${CASE_NOT_SAYS:-}" ] && [[ "$output" == *"$CASE_NOT_SAYS"* ]]; then
    printf 'branch-protection case %s: output must not say "%s"\n%s\n' "$label" "$CASE_NOT_SAYS" "$output" >&2
    exit 1
  fi
}

good='{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true},"required_pull_request_reviews":{"required_approving_review_count":0}}'

run_case exact pass "$good"
run_case stale-extra fail '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"},{"context":"Stale check"}]},"enforce_admins":{"enabled":true}}'
run_case missing-gate fail '{"required_status_checks":{"strict":true,"checks":[{"context":"Other check"}]},"enforce_admins":{"enabled":true}}'
queued='{"required_status_checks":{"strict":false,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true},"required_pull_request_reviews":{"required_approving_review_count":0}}'
run_case strict-false-no-queue fail "$queued"
valid_queue='[{"type":"merge_queue","ruleset_id":123,"parameters":{"grouping_strategy":"ALLGREEN","merge_method":"MERGE"}}]'
CASE_RULES_BODY="$valid_queue" run_case active-queue pass "$queued"
CASE_RULES_BODY="$valid_queue" CASE_RULESET_BODY='{"id":123,"enforcement":"active","bypass_actors":[{"actor_type":"RepositoryRole"}]}' run_case bypass-actor fail "$queued"
CASE_RULES_BODY='[{"type":"merge_queue","ruleset_id":123,"parameters":{"grouping_strategy":"HEADGREEN","merge_method":"MERGE"}}]' run_case headgreen fail "$queued"
CASE_RULES_BODY='[{"type":"merge_queue","ruleset_id":123,"parameters":{"grouping_strategy":"ALLGREEN","merge_method":"SQUASH"}}]' run_case squash fail "$queued"
CASE_RULES_BODY='[{"type":"required_status_checks"}]' run_case unrelated-rule fail "$queued"
CASE_RULES_CODE=500 run_case queue-api-error fail "$queued"
CASE_RULES_BODY='{}' run_case invalid-rules-response fail "$queued"
run_case strict-missing fail '{"required_status_checks":{"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true}}'
run_case strict-non-boolean fail '{"required_status_checks":{"strict":"yes","checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true}}'
run_case enforce-admins-false fail '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":false}}'
run_case enforce-admins-missing fail '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]}}'
# INFRA-022: main branch protection must require pull request reviews or lock the branch against direct pushes.
run_case no-pr-reviews fail '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true}}'
run_case pr-reviews-null fail '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true},"required_pull_request_reviews":null}'
run_case lock-branch-pass pass '{"required_status_checks":{"strict":true,"checks":[{"context":"CI gate"}]},"enforce_admins":{"enabled":true},"lock_branch":{"enabled":true}}'

# allow_auto_merge is live repo config that no repo file can hold, exactly like the protection rule.
# hopmesh/hop shipped with it OFF and every pr-automerge run failed with "Auto merge is not allowed for
# this repository" while the required CI gate stayed green. Protection being correct must NOT be enough
# to pass, or the guard would have kept reporting green through that.
CASE_REPO_BODY='{"allow_auto_merge": false}' CASE_SAYS="is DISABLED" run_case auto-merge-disabled fail "$good"
CASE_REPO_BODY='{"allow_auto_merge": true}'  run_case auto-merge-enabled  pass "$good"
# The REST body hides allow_auto_merge from a token without push access, and a fine-grained token with
# Administration read is such a token. The first armed audit (run 51902416346) got that body and
# reported a setting that was ON as DISABLED. A hidden setting is asked for through GraphQL, and when
# that cannot answer either the guard says it does not know. It never says DISABLED for a hidden one.
hidden='{"has_pages": false}'
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":true}}}' \
  run_case auto-merge-hidden-graphql-on pass "$good"
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":false}}}' \
  CASE_SAYS="is DISABLED" run_case auto-merge-hidden-graphql-off fail "$good"
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":null},"errors":[{"type":"FORBIDDEN"}]}' \
  CASE_SAYS="could not be read" CASE_NOT_SAYS="DISABLED" run_case auto-merge-hidden-graphql-refused fail "$good"
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"message":"Bad credentials"}' CASE_GRAPHQL_CODE=401 \
  CASE_SAYS="could not be read" CASE_NOT_SAYS="DISABLED" run_case auto-merge-hidden-graphql-401 fail "$good"
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":"true"}}}' \
  CASE_SAYS="could not be read" CASE_NOT_SAYS="DISABLED" run_case auto-merge-hidden-graphql-not-boolean fail "$good"
# A body that looks like an answer under a status that is not 200 is not an answer.
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":true}}}' CASE_GRAPHQL_CODE=502 \
  CASE_SAYS="could not be read" run_case auto-merge-hidden-graphql-bad-status fail "$good"
# Nor is one that carries errors next to a value, in either direction.
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":true}},"errors":[{"message":"partial"}]}' \
  CASE_SAYS="could not be read" run_case auto-merge-hidden-graphql-errors-with-on fail "$good"
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_BODY='{"data":{"repository":{"autoMergeAllowed":false}},"errors":[{"message":"partial"}]}' \
  CASE_SAYS="could not be read" CASE_NOT_SAYS="DISABLED" run_case auto-merge-hidden-graphql-errors-with-off fail "$good"
# A request that never gets an HTTP answer still ends in the guard's own sentence.
CASE_REPO_BODY="$hidden" CASE_GRAPHQL_EXIT=6 \
  CASE_SAYS="could not be read" CASE_NOT_SAYS="DISABLED" run_case auto-merge-hidden-graphql-no-answer fail "$good"
# Unable to READ the setting is an unknown, never a pass, matching the protection branches above.
CASE_REPO_CODE=500 CASE_REPO_BODY='{}'       run_case auto-merge-api-error fail "$good"


# Environment deployment branch policy tests.
# Environments (component-sync, release, github-pages) must have deployment_branch_policy with
# protected_branches: true. Test that the prior unconfigured live state fails.
CASE_ENV_BODY='{"protection_rules":[],"deployment_branch_policy":null}' run_case env-unprotected fail "$good"
CASE_ENV_BODY='{"protection_rules":[],"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":false}}' run_case env-branches-unprotected fail "$good"
CASE_ENV_CODE=404 run_case env-missing fail "$good"
CASE_ENV_CODE=500 run_case env-api-error fail "$good"

# INFRA-021: Pages custom domain must have protected_domain_state == "verified" to prevent domain takeover.
CASE_PAGES_BODY='{"cname":"hopme.sh","protected_domain_state":"unverified"}' run_case pages-unverified fail "$good"
CASE_PAGES_BODY='{"cname":"hopme.sh","protected_domain_state":"verified"}'   run_case pages-verified   pass "$good"
# A 404 says "no site" only together with has_pages false. The default repository body here does not
# say either way, and a text "false" is not a boolean.
CASE_PAGES_CODE=404 CASE_PAGES_BODY='{}' CASE_SAYS="does not say whether a site exists" \
  run_case pages-404-site-unknown fail "$good"
CASE_REPO_BODY='{"allow_auto_merge": true, "has_pages": "false"}' CASE_PAGES_CODE=404 CASE_PAGES_BODY='{}' \
  CASE_SAYS="does not say whether a site exists" run_case pages-404-has-pages-not-boolean fail "$good"
# 404 is also what a token without Pages read gets for a site that exists. hopmesh/hop has a site
# (has_pages is true in the public body), so there a 404 means the verification was not read.
CASE_REPO_BODY='{"allow_auto_merge": true, "has_pages": true}' CASE_PAGES_CODE=404 CASE_PAGES_BODY='{"message":"Not Found"}' \
  CASE_SAYS="Pages: read" run_case pages-hidden-from-token fail "$good"
CASE_REPO_BODY='{"allow_auto_merge": true, "has_pages": false}' CASE_PAGES_CODE=404 CASE_PAGES_BODY='{"message":"Not Found"}' \
  run_case pages-no-site pass "$good"
CASE_REPO_BODY='{"allow_auto_merge": true, "has_pages": true}' CASE_PAGES_BODY='{"cname":"hopme.sh","protected_domain_state":"verified"}' \
  run_case pages-site-verified pass "$good"
CASE_REPO_BODY='{"allow_auto_merge": true, "has_pages": true}' CASE_PAGES_BODY='{"cname":"hopme.sh","protected_domain_state":"unverified"}' \
  CASE_SAYS="INFRA-021" run_case pages-site-unverified fail "$good"
CASE_PAGES_CODE=500 CASE_PAGES_BODY='{}'                                     run_case pages-api-error  fail "$good"
# The workflow WRAPPER, not just the script. INFRA-020 declared-disarmed pattern:
# When BRANCH_PROTECTION_TOKEN is unprovisioned (declared provisioned: false in tools/workflow-secrets.json),
# the step warns that it is running in degraded mode and exits 0.
# When declared provisioned: true but the token is absent/empty, the step fails closed with exit 1.
workflow="$root/.github/workflows/branch-protection-audit.yml"
step="$(python3 - "$workflow" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
match = re.search(
    r"(?ms)^      - name: Assert main branch protection requires the CI checks\n.*?^        run: \|\n(.*?)(?=^      - |\Z)",
    text,
)
if match is None:
    raise SystemExit("branch-protection audit step not found")
print("\n".join(line[10:] for line in match.group(1).splitlines()))
PY
)"

# Both cases run the step against a copy of the manifest with the flag set for the case, so neither
# depends on what tools/workflow-secrets.json declares today.
python3 - "$root" "$step" <<'PY'
import sys, os, json, tempfile, subprocess

root = sys.argv[1]
step = sys.argv[2]
assert "tools/workflow-secrets.json" in step, "the audit step no longer reads the manifest by this path"
step_case = step.replace("tools/workflow-secrets.json", "$CASE_MANIFEST")


def run_step(provisioned):
    with tempfile.NamedTemporaryFile("w", suffix=".json") as tf:
        manifest = json.loads(open(os.path.join(root, "tools/workflow-secrets.json"), encoding="utf-8").read())
        entry = manifest["secrets"]["BRANCH_PROTECTION_TOKEN"]
        entry["provisioned"] = provisioned
        if not provisioned:
            entry["blocked_on"] = "test case"
        json.dump(manifest, tf)
        tf.flush()
        return subprocess.run(
            ["bash", "-c", f"CASE_MANIFEST={tf.name} BP_TOKEN='' {step_case}"],
            cwd=root,
            capture_output=True,
            text=True,
        )


# Case 1: declared unprovisioned and no token -> warns as declared-disarmed, exits 0
res = run_step(False)
assert res.returncode == 0, f"branch-protection audit step failed when declared disarmed: {res.stdout}{res.stderr}"
assert "branch-protection audit declared-disarmed" in res.stdout + res.stderr, "no declared-disarmed warning"

# Case 2: declared provisioned but the token is empty -> fails closed with exit 1
res = run_step(True)
assert res.returncode != 0, f"branch-protection audit must fail when armed but unseeded, got {res.returncode}"
assert "branch-protection audit is armed but unseeded" in res.stdout + res.stderr
PY

echo "branch protection guard tests passed"
