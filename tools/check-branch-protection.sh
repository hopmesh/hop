#!/usr/bin/env bash
# quality-net-r2-03: assert the LIVE GitHub branch-protection rule on `main` requires exactly the single
# aggregate `CI gate` check, so the deploy gate's intent half can't silently drift (protection turned
# off, or the required check swapped away from the gate).
#
# In the aggregate-gate model the ONE required context is `CI gate` (its Actions check-run context is
# the job name verbatim, NOT "<workflow> / <job>"). The per-job integrity (the gate `needs:` every job,
# _REQUIRED_CHECKS == [CI gate]) is enforced separately by check-required-checks.sh in the PR gate; here
# we only assert the live rule requires the gate and nothing else. Fails on any mismatch, on protection
# being absent, or on an API error (so a missing/insufficient token surfaces as a red audit, not a false
# green).
#
# Env:
#   GH_TOKEN  a token that can read branch protection and the Pages settings of the repo. For a
#             fine-grained token that is two repository permissions: Administration read and Pages read.
#   GH_REPO   owner/name (defaults to hopmesh/hop).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI="$ROOT/.github/workflows/ci.yml"
REPO="${GH_REPO:-hopmesh/hop}"

if [ -z "${GH_TOKEN:-}" ]; then
  echo "::error:: GH_TOKEN not set; cannot read branch protection for $REPO"; exit 1
fi

# Expected context: exactly the single `CI gate` check. Confirm ci.yml actually defines that job (skip
# comment lines; ":(\s|$)" so an anchor/inline job is still a boundary, matching check-required-checks.sh)
# so a rename of the gate here surfaces as a config error rather than a silently-empty expectation.
expected="$(python3 - "$CI" <<'PY'
import sys, re
ci = sys.argv[1]
in_jobs = False
pending = False
found = False
for line in open(ci):
    if re.match(r'^jobs:\s*$', line):
        in_jobs = True; continue
    if not in_jobs:
        continue
    if line.lstrip().startswith('#'):
        continue
    if re.match(r'^  (\S[^:]*):(\s|$)', line):
        pending = True; continue
    m = re.match(r'^    name:\s*(.+?)\s*$', line)
    if m and pending:
        if m.group(1) == "CI gate":
            found = True
        pending = False
if found:
    print("CI gate")
PY
)"
if [ -z "$expected" ]; then
  echo "::error:: ci.yml defines no 'CI gate' job; the aggregate-gate branch-protection model expects one"; exit 1
fi

api="https://api.github.com/repos/${REPO}/branches/main/protection"
# -L follows the 301 GitHub returns when the repo has been renamed (repos/<owner>/<oldname> ->
# repositories/<id>); without it a renamed repo reads as an "unexpected HTTP 301" and reddens the audit.
resp="$(curl -sSL -w '\n%{http_code}' \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "$api")"
code="$(printf '%s' "$resp" | tail -n1)"
body="$(printf '%s' "$resp" | sed '$d')"

if [ "$code" = "404" ]; then
  echo "::error:: branch 'main' has NO protection rule (or it is not visible to this token)."
  echo "  Set protection so 'Require status checks to pass' includes the 'CI gate' check."
  exit 1
fi
if [ "$code" = "403" ] || [ "$code" = "401" ]; then
  echo "::error:: HTTP $code reading branch protection for $REPO."
  echo "  The token lacks 'administration:read'. Set the BRANCH_PROTECTION_TOKEN secret (PAT/app token)."
  exit 1
fi
if [ "$code" != "200" ]; then
  echo "::error:: unexpected HTTP $code from $api"; echo "$body" | head -5; exit 1
fi

# The branch rules endpoint returns only active rules effective on main, including organization rules.
# Query it only when strict is explicitly false, and fail closed if any page cannot be read.
strict="$(printf '%s' "$body" | python3 -c 'import json,sys; v=(json.load(sys.stdin).get("required_status_checks") or {}).get("strict"); print(str(v) if type(v) is bool else "invalid")')"
if [ "$strict" = "False" ]; then
  page=1
  queue_found=false
  queue_ids=""
  while :; do
    rules_api="https://api.github.com/repos/${REPO}/rules/branches/main?per_page=100&page=${page}"
    rules_resp="$(curl -sSL -w '\n%{http_code}' \
      -H "Authorization: Bearer $GH_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" "$rules_api")"
    rules_code="$(printf '%s' "$rules_resp" | tail -n1)"
    rules_body="$(printf '%s' "$rules_resp" | sed '$d')"
    if [ "$rules_code" != "200" ]; then
      echo "::error:: HTTP $rules_code reading active rules for main"; exit 1
    fi
    rule_summary="$(printf '%s' "$rules_body" | python3 -c '
import json, sys
rules = json.load(sys.stdin)
if not isinstance(rules, list) or any(not isinstance(rule, dict) for rule in rules):
    raise SystemExit("invalid active rules response")
queues = [rule for rule in rules if rule.get("type") == "merge_queue"]
for queue in queues:
    p = queue.get("parameters") or {}
    if p.get("grouping_strategy") != "ALLGREEN" or p.get("merge_method") != "MERGE":
        raise SystemExit("merge queue must use ALLGREEN and MERGE")
    if type(queue.get("ruleset_id")) is not int or queue["ruleset_id"] <= 0:
        raise SystemExit("merge queue must identify its ruleset")
print(len(rules), ",".join(str(q["ruleset_id"]) for q in queues) or "-")
')"
    read -r rule_count page_ids <<< "$rule_summary"
    if [ "$page_ids" != "-" ]; then
      queue_found=true
      queue_ids="${queue_ids}${page_ids},"
    fi
    [ "$rule_count" -lt 100 ] && break
    page=$((page + 1))
  done
  if [ "$queue_found" != true ]; then
    echo "::error:: strict is false and main has no active merge_queue rule"; exit 1
  fi
  IFS=',' read -r -a ruleset_ids <<< "$queue_ids"
  for ruleset_id in "${ruleset_ids[@]}"; do
    [ -n "$ruleset_id" ] || continue
    ruleset_api="https://api.github.com/repos/${REPO}/rulesets/${ruleset_id}"
    ruleset_resp="$(curl -sSL -w '\n%{http_code}' \
      -H "Authorization: Bearer $GH_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" "$ruleset_api")"
    ruleset_code="$(printf '%s' "$ruleset_resp" | tail -n1)"
    ruleset_body="$(printf '%s' "$ruleset_resp" | sed '$d')"
    [ "$ruleset_code" = "200" ] || { echo "::error:: HTTP $ruleset_code reading queue ruleset"; exit 1; }
    printf '%s' "$ruleset_body" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("id") != int(sys.argv[1]) or d.get("enforcement") != "active" or d.get("bypass_actors") != []:
    raise SystemExit("queue ruleset must be active and explicitly forbid bypass actors")
' "$ruleset_id"
  done
elif [ "$strict" != "True" ]; then
  echo "::error:: required_status_checks.strict must be a boolean"; exit 1
fi

# Live required contexts (support both the modern checks[].context and legacy contexts[]).
actual="$(printf '%s' "$body" | python3 -c '
import sys, json
d = json.load(sys.stdin)
rsc = d.get("required_status_checks") or {}
enforce_admins = d.get("enforce_admins", {}).get("enabled")
if enforce_admins is not True:
    print(f"::error:: enforce_admins must be enabled (got {enforce_admins!r})", file=sys.stderr)
    sys.exit(1)
pr_reviews = d.get("required_pull_request_reviews")
lock_branch = d.get("lock_branch", {}).get("enabled")
if pr_reviews is None and not lock_branch:
    print("::error:: main branch protection must configure required_pull_request_reviews or lock_branch to prevent direct pushes bypassing PR gates (INFRA-022)", file=sys.stderr)
    sys.exit(1)
ctx = set()
for c in rsc.get("checks", []) or []:
    if c.get("context"): ctx.add(c["context"])
for c in rsc.get("contexts", []) or []:
    ctx.add(c)
for c in sorted(ctx):
    print(c)
')"

if [ -z "$actual" ]; then
  echo "::error:: main protection exists but requires NO status checks. A red commit can land."
  echo "  Add the 'CI gate' check to 'Require status checks to pass'."
  exit 1
fi

exp_sorted="$(printf '%s\n' "$expected" | sort)"
act_sorted="$(printf '%s\n' "$actual" | sort)"

missing="$(comm -23 <(printf '%s\n' "$exp_sorted") <(printf '%s\n' "$act_sorted") || true)"
extra="$(comm -13 <(printf '%s\n' "$exp_sorted") <(printf '%s\n' "$act_sorted") || true)"

fail=0
if [ -n "$missing" ]; then
  echo "::error:: main is NOT requiring these CI checks (a failing one could land):"
  while IFS= read -r check; do
    printf '  - %s\n' "$check"
  done <<< "$missing"
  fail=1
fi
if [ -n "$extra" ]; then
  echo "::error:: main requires status checks not produced by ci.yml (stale name?):"
  while IFS= read -r check; do
    printf '  - %s\n' "$check"
  done <<< "$extra"
  fail=1
fi
if [ "$fail" -ne 0 ]; then
  exit 1
fi

# Same class of defect, one setting over: pr-automerge.yml calls `gh pr merge --auto`, which GitHub
# REFUSES unless the repository has "Allow auto-merge" turned on. That is repo settings, not a repo
# file, so nothing in the tree could hold it and nothing was asserting it. hopmesh/hop shipped with it
# off, and every pr-automerge run failed with "Auto merge is not allowed for this repository
# (enablePullRequestAutoMerge)" while the required CI gate stayed green, so PRs simply stopped merging
# themselves and the only signal was a red check on a non-required job.
#
# Read it from the repo endpoint first, and from GraphQL when that body hides it (see below). An API
# error is a failure, not a pass, matching the rest of this script: being unable to read the setting
# is an unknown.
repo_api="https://api.github.com/repos/${REPO}"
repo_resp="$(curl -sSL -w '\n%{http_code}' \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "$repo_api")"
repo_code="$(printf '%s' "$repo_resp" | tail -n1)"
repo_body="$(printf '%s' "$repo_resp" | sed '$d')"
if [ "$repo_code" != "200" ]; then
  echo "::error:: unexpected HTTP $repo_code reading repository settings from $repo_api"
  printf '%s\n' "$repo_body" | head -5
  exit 1
fi
auto_merge="$(printf '%s' "$repo_body" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("allow_auto_merge"))')"
if [ "$auto_merge" = "None" ]; then
  # The REST repository body carries the merge settings only for a caller with push access. A
  # fine-grained token that holds Administration read gets the public body, which has no
  # allow_auto_merge key at all. The first armed audit (run 51902416346) read that as off and
  # reported a setting that was on as DISABLED. GraphQL answers the same question for any caller that
  # can read the repository. An answer that still cannot be read is an unknown and is reported as one.
  # The request body is built as JSON with the names as variables, so no repository name can change
  # the query. A request that fails before any HTTP answer counts as status 000.
  gql_query="$(python3 -c '
import json, sys
owner, _, name = sys.argv[1].partition("/")
print(json.dumps({
    "query": "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { autoMergeAllowed } }",
    "variables": {"owner": owner, "name": name},
}))
' "$REPO")"
  gql_resp="$(curl -sSL -w '\n%{http_code}' -X POST \
    -H "Authorization: Bearer $GH_TOKEN" \
    -H "Content-Type: application/json" \
    -d "$gql_query" \
    "https://api.github.com/graphql")" || gql_resp=$'\n000'
  gql_code="$(printf '%s' "$gql_resp" | tail -n1)"
  gql_body="$(printf '%s' "$gql_resp" | sed '$d')"
  # An answer that carries errors is not an answer, whatever else is in it.
  auto_merge="$(printf '%s' "$gql_body" | python3 -c '
import sys, json
try:
    answer = json.load(sys.stdin)
    value = None if answer.get("errors") else answer["data"]["repository"]["autoMergeAllowed"]
except Exception:
    value = None
print(value if isinstance(value, bool) else "unreadable")
')"
  if [ "$gql_code" != "200" ] || [ "$auto_merge" = "unreadable" ]; then
    echo "::error:: the 'Allow auto-merge' setting of $REPO could not be read. The REST body has no allow_auto_merge for this token, and GraphQL gave no usable answer for autoMergeAllowed (HTTP $gql_code). That is an unknown, not a pass."
    exit 1
  fi
fi
if [ "$auto_merge" != "True" ]; then
  echo "::error:: 'Allow auto-merge' is DISABLED on $REPO, so pr-automerge.yml cannot arm a merge."
  echo "  Every pr-automerge run fails with 'Auto merge is not allowed for this repository' while the"
  echo "  CI gate stays green, so PRs stop merging themselves with no required check to show it."
  echo "  Fix: gh api -X PATCH /repos/$REPO -F allow_auto_merge=true"
  exit 1
fi

for env_name in component-sync release github-pages; do
  env_api="https://api.github.com/repos/${REPO}/environments/${env_name}"
  env_resp="$(curl -sSL -w '\n%{http_code}' \
    -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$env_api")"
  env_code="$(printf '%s' "$env_resp" | tail -n1)"
  env_body="$(printf '%s' "$env_resp" | sed '$d')"
  if [ "$env_code" != "200" ]; then
    echo "::error:: unexpected HTTP $env_code reading environment $env_name from $env_api"
    printf '%s\n' "$env_body" | head -5
    exit 1
  fi
  env_check="$(printf '%s' "$env_body" | python3 -c '
import sys, json
d = json.load(sys.stdin)
policy = d.get("deployment_branch_policy") or {}
rules = d.get("protection_rules") or []
has_rule = any(r.get("type") == "branch_policy" for r in rules)
if policy.get("protected_branches") is True and policy.get("custom_branch_policies") is False and has_rule:
    print("OK")
else:
    pb = policy.get("protected_branches")
    cb = policy.get("custom_branch_policies")
    print(f"INVALID: protected_branches={pb}, custom={cb}, has_rule={has_rule}")
')"
  if [ "$env_check" != "OK" ]; then
    echo "::error:: environment $env_name must enforce deployment_branch_policy with protected_branches: true (got $env_check)"
    exit 1
  fi
done

pages_api="https://api.github.com/repos/${REPO}/pages"
pages_resp="$(curl -sSL -w '\n%{http_code}' \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "$pages_api")"
pages_code="$(printf '%s' "$pages_resp" | tail -n1)"
pages_body="$(printf '%s' "$pages_resp" | sed '$d')"
if [ "$pages_code" = "200" ]; then
  pages_check="$(printf '%s' "$pages_body" | python3 -c '
import sys, json
d = json.load(sys.stdin)
cname = d.get("cname")
domain_state = d.get("protected_domain_state")
if cname and domain_state != "verified":
    print(f"INVALID: cname {cname} has protected_domain_state={domain_state}")
else:
    print("OK")
')"
  if [ "$pages_check" != "OK" ]; then
    echo "::error:: GitHub Pages custom domain must be verified to prevent domain takeover (INFRA-021): $pages_check"
    exit 1
  fi
elif [ "$pages_code" = "404" ]; then
  # 404 is also what a token without the Pages read permission gets for a site that exists, so it is
  # "no site" only when the repository body says so with has_pages false. has_pages is in the public
  # body. A body that does not say either way leaves the question open.
  has_pages="$(printf '%s' "$repo_body" | python3 -c '
import sys, json
value = json.load(sys.stdin).get("has_pages")
print(value if isinstance(value, bool) else "unreadable")
')"
  if [ "$has_pages" = "True" ]; then
    echo "::error:: $REPO publishes a GitHub Pages site (has_pages is true), but its Pages settings answered 404 to this token, so the custom domain's verification could not be read (INFRA-021). Give the token the 'Pages: read' repository permission. That is an unknown, not a pass."
    exit 1
  elif [ "$has_pages" != "False" ]; then
    echo "::error:: the Pages settings of $REPO answered 404, and the repository body does not say whether a site exists (has_pages is not a boolean), so the custom domain's verification could not be read (INFRA-021). That is an unknown, not a pass."
    exit 1
  fi
else
  echo "::error:: unexpected HTTP $pages_code reading GitHub Pages settings from $pages_api"
  printf '%s\n' "$pages_body" | head -5
  exit 1
fi

echo "branch protection on main requires CI gate and strict or an active merge queue; auto-merge is enabled, direct pushes are prevented, environments are protected, and Pages custom domain is verified"
