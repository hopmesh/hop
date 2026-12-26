#!/usr/bin/env bash
# Self-test for PR auto-merge review-intent safety check (PROC-002).
# Asserts that PRs with review-intent, WIP, RFC, hold, or do-not-merge markers
# in title or body are refused from auto-merging, specifically reproducing
# the PR #71 incident and hostile bypass attempts.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$root/.github/scripts/check-pr-automerge-safety.py"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
cat <<'SH' > "$tmp/bin/gh"
#!/usr/bin/env bash
if [ -n "${MOCK_GH_FAIL:-}" ]; then
  echo "gh: network timeout or API failure" >&2
  exit 1
fi
if [ -n "${MOCK_GH_EMPTY:-}" ]; then
  exit 0
fi
if [ -n "${MOCK_GH_INVALID_JSON:-}" ]; then
  echo "not json"
  exit 0
fi
# Every answer below stands for one read of the pull request. A read that does not ask for the
# count of changed files and the head commit cannot be checked for a cut list or bound to a head.
if [ -n "${MOCK_GH_JSON:-}${MOCK_GH_EMPTY_FILES:-}${MOCK_GH_SENSITIVE_NO_REVIEW:-}${MOCK_GH_SENSITIVE_APPROVED:-}${MOCK_GH_CLEAN:-}" ]; then
  case "$*" in
    *changedFiles*) ;;
    *) echo "gh stand-in: the read does not ask for changedFiles: $*" >&2; exit 1 ;;
  esac
  case "$*" in
    *headRefOid*) ;;
    *) echo "gh stand-in: the read does not ask for headRefOid: $*" >&2; exit 1 ;;
  esac
  # Without the author the script cannot tell a pull request Dependabot opened from anyone
  # else's (#523). gh returns only the fields it is asked for, so the field has to be asked for
  # by its exact name: `authorAssociation` is another field.
  fields=""
  previous=""
  for argument in "$@"; do
    [ "$previous" = "--json" ] && fields="$argument"
    previous="$argument"
  done
  case ",$fields," in
    *,author,*) ;;
    *) echo "gh stand-in: the read does not ask for the author field: $*" >&2; exit 1 ;;
  esac
fi
# The read carries the pull request's own title, body and update time: the script decides on those.
live='"title":"fix: clean title","body":"Clean body","updatedAt":"2026-09-05T10:00:00Z","headRefOid":"1111111111111111111111111111111111111111"'
if [ -n "${MOCK_GH_JSON:-}" ]; then
  printf '%s\n' "$MOCK_GH_JSON"
  exit 0
fi
if [ -n "${MOCK_GH_EMPTY_FILES:-}" ]; then
  echo "{$live,"'"changedFiles":0,"files":[],"reviews":[],"commits":[]}'
  exit 0
fi
if [ -n "${MOCK_GH_SENSITIVE_NO_REVIEW:-}" ]; then
  echo "{$live,"'"changedFiles":1,"files":[{"path":".github/workflows/release.yml"}],"reviews":[],"commits":[]}'
  exit 0
fi
if [ -n "${MOCK_GH_SENSITIVE_APPROVED:-}" ]; then
  echo "{$live,"'"changedFiles":1,"files":[{"path":".github/workflows/release.yml"}],"reviews":[{"state":"APPROVED"}],"commits":[]}'
  exit 0
fi
if [ -n "${MOCK_GH_CLEAN:-}" ]; then
  echo "{$live,"'"changedFiles":1,"files":[{"path":"core/hop/src/lib.rs"}],"reviews":[],"commits":[]}'
  exit 0
fi
exec /opt/homebrew/bin/gh "$@" 2>/dev/null || exec gh "$@"
SH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

test_case() {
  label="$1"
  title="$2"
  body="$3"
  expected_arm="$4"

  output_file="$tmp/output"
  rm -f "$output_file"
  touch "$output_file"

  GITHUB_OUTPUT="$output_file" TITLE="$title" BODY="$body" python3 "$script" >/dev/null 2>&1

  actual_arm="$(grep '^arm_automerge=' "$output_file" | cut -d= -f2)"
  if [ "$actual_arm" != "$expected_arm" ]; then
    echo "FAIL [$label]: expected arm_automerge=$expected_arm, got $actual_arm" >&2
    exit 1
  fi
}
test_case_env() {
  label="$1"
  title="$2"
  body="$3"
  expected_arm="$4"
  shift 4

  output_file="$tmp/output"
  rm -f "$output_file"
  touch "$output_file"

  env GITHUB_OUTPUT="$output_file" TITLE="$title" BODY="$body" "$@" python3 "$script" >/dev/null 2>&1

  actual_arm="$(grep '^arm_automerge=' "$output_file" | cut -d= -f2)"
  if [ "$actual_arm" != "$expected_arm" ]; then
    echo "FAIL [$label]: expected arm_automerge=$expected_arm, got $actual_arm" >&2
    exit 1
  fi
}


# 1. Historical PR #71 scenario: research doc with 'do not merge' in title
test_case "pr_71_reconstruction" \
  "docs: does Grit Chat LLC need its own Cloud Billing account (research, do not merge)" \
  "Investigation into billing account separation." \
  "false"

# 2. Routine non-draft PR: must be allowed
test_case "routine_pr" \
  "fix(core): update connection timeout" \
  "Fixes a flaky timeout during peer handshake." \
  "true"

# 3. WIP marker in title
test_case "wip_title" \
  "WIP: refactor storage layer" \
  "Still in progress." \
  "false"

# 4. RFC marker in title
test_case "rfc_title" \
  "[RFC] proposal for multi-transport routing" \
  "Needs team discussion." \
  "false"

# 5. Hold marker in body
test_case "hold_body" \
  "feat(cli): add new inspection flag" \
  "Please hold this until backend lands." \
  "false"

# 6. Do not merge in body
test_case "do_not_merge_body" \
  "chore: bump dependencies" \
  "Testing only, do not merge." \
  "false"

# 7. Review-only marker
test_case "review_only" \
  "docs: review-only draft guidelines" \
  "" \
  "false"

# 8. Hyphenated do-not-merge bypass attempt
test_case "hyphenated_do_not_merge" \
  "feat(core): experimental transport (do-not-merge)" \
  "Early draft." \
  "false"

# 9. Contraction dont-merge bypass attempt
test_case "dont_merge" \
  "docs(readme): draft proposal, please dont merge yet" \
  "Work in progress." \
  "false"

test_case "dont_merge_apostrophe" \
  "docs(readme): draft proposal, please don't merge yet" \
  "Work in progress." \
  "false"

# 10. Needs review marker
test_case "needs_review" \
  "feat(api): preliminary endpoint implementation" \
  "Ready for feedback, needs review." \
  "false"

# 11. Not ready marker
test_case "not_ready" \
  "test(sim): cluster stress test" \
  "WIP: not ready for main." \
  "false"

# 12. Blocked marker
test_case "blocked_marker" \
  "fix(deps): bump dependency version" \
  "Blocked on upstream security release." \
  "false"

# 13. Zero-width space obfuscation bypass attempt (w\u200bip)
test_case "zero_width_space_wip" \
  "w"$'\u200B'"ip: refactor link manager" \
  "Exploring alternative link management." \
  "false"

# 14. RFC with digits bypass attempt (RFC001, rfc123)
test_case "rfc_with_digits_title" \
  "[RFC001] mesh addressing specification" \
  "Initial draft." \
  "false"

test_case "rfc_with_digits_body" \
  "docs(mesh): addressing notes" \
  "Refers to rfc123 for details." \
  "false"

# 15. Please review / for review / under review
test_case "under_review" \
  "feat(crypto): add post-quantum hybrid prototype" \
  "This PR is under review by team." \
  "false"

test_case "for_review" \
  "docs: updated architecture diagrams" \
  "Submitted for review only." \
  "false"

# 16. Experiment marker
test_case "experiment_marker" \
  "experiment: alternate wire encoding" \
  "Testing benchmarks." \
  "false"

# 17. Zero-width characters BETWEEN the marker's words (deleting them would fuse do+not+merge into
# one token and hide the word boundary; the checker must match the space-mapped form too).
test_case "zero_width_between_words" \
  "feat: do"$'\u200B'"not"$'\u200B'"merge yet" \
  "Landing later." \
  "false"

test_case "zero_width_joiner_inside_dnm" \
  "chore: d"$'\u2060'"n"$'\u2060'"m" \
  "Hold this." \
  "false"

# 18. A clean title with an unrelated zero-width character must still be allowed to auto-merge.
test_case "zero_width_in_clean_title" \
  "feat(core): tighten"$'\u200B'" bundle parsing" \
  "Adds the size ceiling." \
  "true"

# 19. Bidi override character in title (INFRA-018)
test_case "bidi_override_title" \
  "do"$'\u202E'"not merge" \
  "Clean description" \
  "false"

# 20. Bidi override character in body (INFRA-018)
test_case "bidi_override_body" \
  "feat(core): update timeout" \
  "do"$'\u202E'"not merge" \
  "false"

# 21. Cyrillic homoglyphs in title (INFRA-018)
test_case "cyrillic_homoglyph_wip" \
  "Fix issue [W"$'\u0456'"P]" \
  "Fixing bug" \
  "false"

test_case "cyrillic_homoglyph_do_not_merge" \
  "d"$'\u043E'" not merge" \
  "Experimental" \
  "false"

# 22. Review phrases: review required and awaiting review (INFRA-018)
test_case "review_required" \
  "docs: update API reference" \
  "review required before landing" \
  "false"

test_case "awaiting_review" \
  "feat: add capability" \
  "awaiting review from lead" \
  "false"

# 23. PR modifying workflow file without approved review (PROC-012)
test_case_env "workflow_file_no_review" \
  "feat: update release workflow" \
  "Routine update" \
  "false" \
  CHANGED_FILES=".github/workflows/release.yml"

# 24. PR modifying workflow file WITH approved review (PROC-012)
test_case_env "workflow_file_with_review" \
  "feat: update release workflow" \
  "Approved by lead" \
  "true" \
  CHANGED_FILES=".github/workflows/release.yml" \
  PR_REVIEWS='[{"state":"APPROVED"}]'

# 25. PR modifying export tooling without approved review (PROC-012)
test_case_env "export_tooling_no_review" \
  "fix(copybara): update export spec" \
  "Fixes export" \
  "false" \
  CHANGED_FILES="tools/copybara/copy.bara.sky"

# 26. PR modifying security-sensitive path without approved review (PROC-012)
test_case_env "workflow_secrets_no_review" \
  "chore: add secret" \
  "New secret" \
  "false" \
  CHANGED_FILES="tools/workflow-secrets.json"

# 27. Stale approval date in PR body (PROC-012)
test_case_env "stale_approval_date" \
  "fix(core): connection fix" \
  "Owner approval of 2026-09-04 covers this follow-up; auto-merge arms on the maintainer path" \
  "false" \
  CURRENT_DATE="2026-09-05"

# 28. Fresh approval date on non-sensitive PR
test_case_env "fresh_approval_date" \
  "fix(core): connection fix" \
  "Owner approval of 2026-09-05 covers this follow-up" \
  "true" \
  CURRENT_DATE="2026-09-05"

# 29. Blanket verbal approval claim in PR body (PROC-012)
test_case "blanket_approval_claim" \
  "fix: quick fix" \
  "move forward anyway, you have my approval" \
  "false"

# 30. Commit message with WIP or hold (PROC-012)
test_case_env "commit_message_wip" \
  "fix(core): clean title" \
  "Clean body" \
  "false" \
  COMMIT_MESSAGES="WIP: storage refactor"

test_case_env "commit_message_dnm" \
  "fix(core): clean title" \
  "Clean body" \
  "false" \
  COMMIT_MESSAGES="feat: experimental (do not merge)"

# 31. Clean commit messages allowed
test_case_env "clean_commit_messages" \
  "fix(core): clean title" \
  "Clean body" \
  "true" \
  COMMIT_MESSAGES="feat: real feature"$'\n'"fix: real fix"

# 32. Verify pr-automerge.yml configures 'edited' trigger and disarms auto-merge on failure (INFRA-018)
workflow="$root/.github/workflows/pr-automerge.yml"
if ! grep -q "edited" "$workflow"; then
  echo "FAIL: pr-automerge.yml does not configure 'edited' event trigger (INFRA-018)" >&2
  exit 1
fi
if ! grep -q "gh pr merge --disable-auto" "$workflow"; then
  echo "FAIL: pr-automerge.yml does not disarm auto-merge on safety check failure (INFRA-018)" >&2
  exit 1
fi

# Exercise the workflow's refusal against queued and unqueued PRs, including a dequeue failure.
python3 - "$workflow" <<'PY'
import os, pathlib, re, subprocess, sys, tempfile

text = pathlib.Path(sys.argv[1]).read_text()
match = re.search(r"(?m)^      - name: Disable auto-merge on hold[^\n]*\n(?:[^\n]*\n)*?        run: \|\n((?:          [^\n]*\n|[ \t]*\n)+)", text)
if not match:
    raise SystemExit("refusal step missing")
script = "\n".join(line[10:] for line in match.group(1).splitlines())
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    gh = root / "gh"
    gh.write_text("""#!/usr/bin/env bash
set -eu
printf '%s\\n' "$*" >> "$CALLS"
case "$*" in
  *'query($id:'*) printf '%s\\n' "$QUEUED" ;;
  *dequeuePullRequest*)
    # GitHub's DequeuePullRequestInput takes the pull request as `id`. `pullRequestId` is the
    # enqueue input's field: the step shipped with it and never dequeued anything (#497).
    case "$*" in
      *'dequeuePullRequest(input: {id: $id})'*) ;;
      *) echo "InputObject 'DequeuePullRequestInput' takes 'id'" >&2; exit 1 ;;
    esac
    [ "$FAIL_DEQUEUE" != 1 ] ;;
esac
""")
    gh.chmod(0o755)
    for queued, failure in (("true", "0"), ("false", "0"), ("true", "1")):
        calls = root / f"calls-{queued}-{failure}"
        env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                   CALLS=str(calls), QUEUED=queued, FAIL_DEQUEUE=failure,
                   PR_ID="PR_test", PR_URL="https://example.invalid/pull/1")
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        commands = calls.read_text()
        if queued == "true" and "dequeuePullRequest" not in commands:
            raise SystemExit("queued PR was not dequeued")
        if queued == "false" and "dequeuePullRequest" in commands:
            raise SystemExit("unqueued PR was dequeued")
        if failure == "1":
            if result.returncode == 0 or "--disable-auto" in commands:
                raise SystemExit("dequeue failure did not stop the step")
        elif result.returncode != 0 or "--disable-auto" not in commands:
            raise SystemExit(f"refusal did not disable auto-merge: {result.stderr!r} {commands!r}")
print("ok: refusal dequeues queued PRs and fails closed on dequeue failure")
PY

# 33. _fetch_pr_data fail-closed on gh CLI error (PROC-012)
test_case_env "fetch_pr_data_cli_error" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_FAIL="1"

# 34. _fetch_pr_data fail-closed on gh empty stdout (PROC-012)
test_case_env "fetch_pr_data_empty_stdout" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_EMPTY="1"

# 35. _fetch_pr_data fail-closed on gh invalid JSON (PROC-012)
test_case_env "fetch_pr_data_invalid_json" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_INVALID_JSON="1"

# 36. _fetch_pr_data fail-closed on empty changed files list (PROC-012)
test_case_env "fetch_pr_data_empty_files" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_EMPTY_FILES="1"

# 37. _fetch_pr_data sensitive file without approved review (PROC-012)
test_case_env "fetch_pr_data_sensitive_no_review" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_SENSITIVE_NO_REVIEW="1"

# 38. _fetch_pr_data sensitive file WITH approved review (PROC-012)
test_case_env "fetch_pr_data_sensitive_approved" \
  "fix: clean title" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  MOCK_GH_SENSITIVE_APPROVED="1"

# 39. _fetch_pr_data clean files allowed (PROC-012)
test_case_env "fetch_pr_data_clean_allowed" \
  "fix: clean title" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  MOCK_GH_CLEAN="1"

# 40a. The decision is made on the pull request as it is NOW, not on the event's copy of its title
# and body. Runs are not ordered: one started by an earlier event can execute after a later one.
clean_rest='"headRefOid":"1111111111111111111111111111111111111111","changedFiles":1,"files":[{"path":"core/hop/src/lib.rs"}],"reviews":[],"commits":[]'

# A marker added after the event refuses, although the event's own title and body were clean.
test_case_env "live_title_marker_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"WIP: fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "live_body_marker_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Do not merge before Friday.","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# A delayed run for a marker that has since been removed must not refuse the pull request (a
# refusal would take a validly queued pull request back out of the merge queue).
test_case_env "superseded_event_marker_allowed" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# The event's marker is dropped ONLY when the read is provably newer than the event. GitHub's times
# have one second resolution, so equal times prove nothing: the edit that added a marker and the
# clean state before it can share a second. A tie, a read that is older than the event (a lagging
# API), an event without a time, a read without a time and a time without a zone all keep it.
test_case_env "same_second_read_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:05:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "zoneless_read_time_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00",'"$clean_rest"'}'

test_case_env "zoneless_event_time_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# Two clean copies that differ are still clean, whichever is newer.
test_case_env "older_read_both_clean_allowed" \
  "fix(core): storage engine" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# A stale approval claim in the body as it is now refuses, although the event's body was clean.
test_case_env "live_body_stale_approval_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  CURRENT_DATE="2026-09-05" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Owner approval of 2026-09-01 covers this","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'
test_case_env "older_read_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "undated_event_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "undated_read_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body",'"$clean_rest"'}'

test_case_env "unparseable_read_time_keeps_event_marker" \
  "WIP: fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:00:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"yesterday",'"$clean_rest"'}'

# The event's stale approval claim is kept the same way.
test_case_env "older_read_keeps_event_stale_approval" \
  "fix(core): storage" \
  "Owner approval of 2026-09-01 covers this" \
  "false" \
  PR_NUMBER="999" \
  CURRENT_DATE="2026-09-05" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# A read without a title or without a body is a failed read (PROC-012).
test_case_env "fetch_pr_data_missing_title" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON='{"body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "fetch_pr_data_empty_title" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON='{"title":"  ","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

test_case_env "fetch_pr_data_missing_body" \
  "fix: clean title" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON='{"title":"fix: clean title","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}'

# The notice says which copy of the text refused it.
event_notice="$(env TITLE="WIP: fix(core): storage" BODY="Clean body" PR_NUMBER="999" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON='{"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z",'"$clean_rest"'}' \
  python3 "$script" 2>&1 || true)"
if [[ "$event_notice" != *"event payload title matched 'wip'"* ]]; then
  echo "FAIL: expected the notice to name the event payload's marker, got: $event_notice" >&2
  exit 1
fi

# The workflow has to hand the event's update time to the script, or every differing event would
# keep its text forever and a corrected pull request would still be refused.
if ! grep -qF 'EVENT_UPDATED_AT: ${{ github.event.pull_request.updated_at }}' "$workflow"; then
  echo "FAIL: pr-automerge.yml does not pass the event's update time to the safety script" >&2
  exit 1
fi

# Runs for one pull request are serialized and never cancelled mid-decision, so the run that acts
# last is also the one that read the pull request last.
if ! grep -qF 'group: pr-automerge-${{ github.event.pull_request.number }}' "$workflow" \
  || ! grep -qF 'cancel-in-progress: false' "$workflow"; then
  echo "FAIL: pr-automerge.yml does not serialize its runs per pull request" >&2
  exit 1
fi

# 40b. gh returns one page of files and one page of commits (100 each). A list that is cut is a
# failed read: a sensitive path or a commit message beyond the page would never be seen (#500).
live_head='"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z","headRefOid":"1111111111111111111111111111111111111111"'
files_json() {
  python3 -c 'import json, sys; print(json.dumps([{"path": "core/hop/src/file%d.rs" % i} for i in range(int(sys.argv[1]))]))' "$1"
}
one_file='"files":[{"path":"core/hop/src/lib.rs"}],"reviews":[]'
commits_json() {
  python3 -c 'import json, sys; print(json.dumps([{"messageHeadline": "fix(core): step %d" % i, "messageBody": ""} for i in range(int(sys.argv[1]))]))' "$1"
}

test_case_env "fewer_files_than_changed_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":162,$one_file,\"commits\":[]}"

test_case_env "missing_changed_files_count_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,$one_file,\"commits\":[]}"

test_case_env "full_page_of_commits_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":1,$one_file,\"commits\":$(commits_json 100)}"

test_case_env "one_commit_short_of_a_page_allowed" \
  "fix(core): storage" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":1,$one_file,\"commits\":$(commits_json 99)}"

test_case_env "missing_commits_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":1,$one_file}"

# The count has to be a number, and the list has to match it exactly, in both directions.
test_case_env "boolean_changed_files_count_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":true,$one_file,\"commits\":[]}"

test_case_env "text_changed_files_count_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":\"1\",$one_file,\"commits\":[]}"

test_case_env "more_files_than_changed_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":1,\"files\":$(files_json 2),\"reviews\":[],\"commits\":[]}"

# A full page of files that IS the whole pull request is not a cut list.
test_case_env "exactly_a_page_of_files_allowed" \
  "fix(core): storage" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":100,\"files\":$(files_json 100),\"reviews\":[],\"commits\":[]}"

# 40c. The run arms auto-merge for the head it inspected and for no other. A read without a head
# commit is a failed read, and an allowed pull request hands its head to the workflow.
no_head='"title":"fix(core): storage","body":"Clean body","updatedAt":"2026-09-05T10:05:00Z"'
test_case_env "missing_head_commit_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$no_head,\"changedFiles\":1,$one_file,\"commits\":[]}"

test_case_env "malformed_head_commit_refuses" \
  "fix(core): storage" \
  "Clean body" \
  "false" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$no_head,\"headRefOid\":\"main\",\"changedFiles\":1,$one_file,\"commits\":[]}"

test_case_env "clean_pull_request_reports_its_head" \
  "fix(core): storage" \
  "Clean body" \
  "true" \
  PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":1,$one_file,\"commits\":[]}"
if ! grep -qx 'head_sha=1111111111111111111111111111111111111111' "$tmp/output"; then
  echo "FAIL: an allowed pull request did not hand its inspected head to the workflow" >&2
  exit 1
fi

cut_notice="$(env TITLE="fix(core): storage" BODY="Clean body" PR_NUMBER="999" \
  MOCK_GH_JSON="{$live_head,\"changedFiles\":162,$one_file,\"commits\":[]}" \
  python3 "$script" 2>&1 || true)"
if [[ "$cut_notice" != *"returned 1 of 162 changed files; the list is incomplete"* ]]; then
  echo "FAIL: expected the notice to say the file list is incomplete, got: $cut_notice" >&2
  exit 1
fi

# Every push to the branch is inspected, not only the head that existed at the last edit (#499),
# and arming is bound to the inspected head and never done for a push. Read from the workflow's
# own text: the trigger list of the `pull_request_target` stanza, and the arming step run against
# a stand-in for `gh`.
python3 - "$workflow" <<'PY'
import os, pathlib, re, subprocess, sys, tempfile

text = pathlib.Path(sys.argv[1]).read_text()
stanza = re.search(r"(?m)^  pull_request_target:\n((?:    [^\n]*\n)+)", text)
if not stanza:
    raise SystemExit("FAIL: pr-automerge.yml has no pull_request_target stanza")
types = None
for line in stanza.group(1).splitlines():
    entry = line.strip()
    if entry.startswith("#"):
        continue
    found = re.fullmatch(r"types:\s*\[([^\]#]*)\]", entry)
    if found:
        types = [name.strip() for name in found.group(1).split(",")]
wanted = ["opened", "reopened", "ready_for_review", "edited", "synchronize"]
if types is None or sorted(types) != sorted(wanted):
    raise SystemExit(f"FAIL: pull_request_target types are {types}, expected {wanted}: "
                     "a pushed commit is inspected only when synchronize is among them")

step = re.search(r"(?m)^      - name: Enable merge-commit auto-merge\n((?:        [^\n]*\n|          [^\n]*\n|[ \t]*\n)+)", text)
if not step:
    raise SystemExit("FAIL: arming step missing")
block = step.group(1)
condition = re.search(r"(?m)^        if: (.*)$", block)
if not condition or "steps.review-intent.outputs.arm_automerge == 'true'" not in condition.group(1) \
        or "github.event.action != 'synchronize'" not in condition.group(1):
    raise SystemExit("FAIL: the arming step is not limited to allowed pull requests on events other than a push")
if "HEAD_SHA: ${{ steps.review-intent.outputs.head_sha }}" not in block:
    raise SystemExit("FAIL: the arming step does not take the inspected head from the safety script")
run = re.search(r"(?m)^        run: \|\n((?:          [^\n]*\n)+)", block)
if not run:
    raise SystemExit("FAIL: arming step has no run block")
script = "\n".join(line[10:] for line in run.group(1).splitlines())
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    gh = root / "gh"
    gh.write_text("#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> \"$CALLS\"\nexit \"$GH_EXIT\"\n")
    gh.chmod(0o755)
    inspected = "2222222222222222222222222222222222222222"
    wanted_call = f"pr merge --auto --merge --match-head-commit {inspected} https://example.invalid/pull/1"
    # (name, the head the script handed over, how the stand-in for gh answers)
    for name, head, gh_exit in (("armed", inspected, "0"), ("no-head", "", "0"), ("refused", inspected, "1")):
        calls = root / f"calls-{name}"
        calls.write_text("")
        env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"], CALLS=str(calls),
                   GH_EXIT=gh_exit, HEAD_SHA=head, PR_URL="https://example.invalid/pull/1")
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        commands = calls.read_text()
        if name == "armed":
            if result.returncode != 0 or commands.strip() != wanted_call:
                raise SystemExit(f"FAIL: arming is not bound to the inspected head: {commands!r} {result.stderr!r}")
        elif name == "no-head":
            if result.returncode == 0 or commands:
                raise SystemExit("FAIL: the arming step ran without an inspected head")
        # GitHub refuses the call when the head moved after the read. The step has to fail, and
        # say that nothing arms the new head.
        elif result.returncode == 0 or commands.strip() != wanted_call \
                or "::error::Auto-merge was not armed for " + inspected not in result.stdout:
            raise SystemExit(f"FAIL: a refused arming call did not fail the step with its message: "
                             f"{result.returncode} {result.stdout!r}")
print("ok: pushes are inspected, and arming is bound to the inspected head and never done for a push")
PY

# 41. A pull request opened by Dependabot carries upstream release notes as its body, so the body
# is not inspected (#523). On 25 December 2026 Astro's notes ("... blocked it") took #339 out of
# auto-merge. The title, the commit messages and the changed files are inspected like anyone's.
notes="A Content-Security-Policy without data: in script-src blocked it"
bump="chore(deps): bump the web-dependencies group across 1 directory with 5 updates"

test_case_env "dependabot_release_notes_do_not_refuse" \
  "$bump" "$notes" "true" \
  AUTHOR="dependabot[bot]"

test_case_env "the_same_body_from_a_person_refuses" \
  "$bump" "$notes" "false" \
  AUTHOR="jwaldrip"

test_case "the_same_body_with_no_author_refuses" \
  "$bump" "$notes" "false"

# Only the exact login counts.
for lookalike in "dependabot" "Dependabot[bot]" "dependabot[bot] " "dependabot-preview[bot]" "app/dependabot"; do
  test_case_env "lookalike_author_refuses ($lookalike)" \
    "$bump" "$notes" "false" \
    AUTHOR="$lookalike"
done

test_case_env "dependabot_title_marker_still_refuses" \
  "WIP: $bump" "Clean body" "false" \
  AUTHOR="dependabot[bot]"

test_case_env "dependabot_commit_marker_still_refuses" \
  "$bump" "Clean body" "false" \
  AUTHOR="dependabot[bot]" \
  COMMIT_MESSAGES="chore(deps): bump astro"$'\n\n'"do not merge"

test_case_env "dependabot_sensitive_path_still_needs_an_approval" \
  "$bump" "$notes" "false" \
  AUTHOR="dependabot[bot]" \
  CHANGED_FILES=".github/workflows/ci.yml"

# The other check that reads the body: release notes can say "owner approval of <date>" too.
test_case_env "dependabot_approval_words_in_release_notes_do_not_refuse" \
  "$bump" "Owner approval of 2026-09-01 covers this" "true" \
  AUTHOR="dependabot[bot]" \
  CURRENT_DATE="2026-09-05"

test_case_env "the_same_approval_words_from_a_person_refuse" \
  "$bump" "Owner approval of 2026-09-01 covers this" "false" \
  AUTHOR="jwaldrip" \
  CURRENT_DATE="2026-09-05"

# With a read of the pull request, the event and the read both have to name Dependabot.
json_string() {
  python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"
}
dependabot_read='"author":{"is_bot":true,"login":"app/dependabot"}'
# $1 = the body, $2 = the author member (or nothing for a read that names nobody).
read_of_bump() {
  printf '{"title":%s,"body":%s,%s"updatedAt":"2026-09-05T10:05:00Z","headRefOid":"1111111111111111111111111111111111111111","changedFiles":1,%s,"commits":[]}' \
    "$(json_string "$bump")" "$(json_string "$1")" "${2:+$2,}" "$one_file"
}

test_case_env "dependabot_named_by_the_event_and_the_read" \
  "$bump" "$notes" "true" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  MOCK_GH_JSON="$(read_of_bump "$notes" "$dependabot_read")"

test_case_env "event_names_dependabot_but_the_read_names_a_person" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  MOCK_GH_JSON="$(read_of_bump "$notes" '"author":{"is_bot":false,"login":"mallory"}')"

test_case_env "read_names_dependabot_but_the_event_names_a_person" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="mallory" \
  MOCK_GH_JSON="$(read_of_bump "$notes" "$dependabot_read")"

test_case_env "a_read_that_names_nobody_keeps_the_body_inspected" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  MOCK_GH_JSON="$(read_of_bump "$notes" "")"

test_case_env "the_bots_read_login_on_an_account_that_is_not_a_bot" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  MOCK_GH_JSON="$(read_of_bump "$notes" '"author":{"is_bot":false,"login":"app/dependabot"}')"

# Another GitHub App is a bot too. Only Dependabot's own login counts.
test_case_env "event_names_dependabot_but_the_read_names_another_app" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  MOCK_GH_JSON="$(read_of_bump "$notes" '"author":{"is_bot":true,"login":"app/renovate"}')"

# The event's copy of the body counts when the read is not provably newer. It is Dependabot's
# too, so it is not inspected either; a person's still is.
test_case_env "dependabot_event_body_is_not_inspected_either" \
  "$bump" "$notes" "true" \
  PR_NUMBER="999" AUTHOR="dependabot[bot]" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON="$(read_of_bump "Clean body" "$dependabot_read")"

test_case_env "a_persons_event_body_is_still_inspected" \
  "$bump" "$notes" "false" \
  PR_NUMBER="999" AUTHOR="jwaldrip" \
  EVENT_UPDATED_AT="2026-09-05T10:10:00Z" \
  MOCK_GH_JSON="$(read_of_bump "Clean body" '"author":{"is_bot":false,"login":"jwaldrip"}')"

# A run that left the body out says so, where a reader of the run looks.
skip_notice="$(env TITLE="$bump" BODY="$notes" AUTHOR="dependabot[bot]" python3 "$script" 2>&1 || true)"
if [[ "$skip_notice" != *"::notice title=Auto-merge::The body was not inspected"* ]]; then
  echo "FAIL: expected a notice that Dependabot's body was not inspected, got: $skip_notice" >&2
  exit 1
fi
person_notice="$(env TITLE="$bump" BODY="Clean body" AUTHOR="jwaldrip" python3 "$script" 2>&1 || true)"
if [[ "$person_notice" == *"The body was not inspected"* ]]; then
  echo "FAIL: a person's pull request was reported as not inspected: $person_notice" >&2
  exit 1
fi

# The workflow has to hand the event's author to the script, or no body is ever left out. It has
# to be a live env entry of the step that runs the script: the same text in a comment, or on
# another step, hands the script nothing.
python3 - "$workflow" <<'PY'
import pathlib, re, sys

text = pathlib.Path(sys.argv[1]).read_text()
step = re.search(r"(?m)^      - name: [^\n]*\n        id: review-intent\n((?:        [^\n]*\n|          [^\n]*\n)+)", text)
if not step:
    raise SystemExit("FAIL: pr-automerge.yml has no step with id review-intent")
block = step.group(1)
if "run: python3 .github/scripts/check-pr-automerge-safety.py" not in block:
    raise SystemExit("FAIL: the review-intent step does not run the safety script")
env = re.search(r"(?m)^        env:\n((?:          [^\n]*\n)+)", block)
entries = [line.strip() for line in env.group(1).splitlines()] if env else []
if "AUTHOR: ${{ github.event.pull_request.user.login }}" not in entries:
    raise SystemExit("FAIL: the step that runs the safety script does not pass it the event's author")
print("ok: the inspection step hands the event's author to the safety script")
PY

# 40. Verify notice output on fail-closed CLI error
notice_out="$(env TITLE="clean" BODY="clean" PR_NUMBER="999" MOCK_GH_FAIL="1" python3 "$script" 2>&1 || true)"
if [[ "$notice_out" != *"::notice title=Auto-merge refused::"* ]]; then
  echo "FAIL: expected ::notice title=Auto-merge refused:: on gh CLI failure" >&2
  exit 1
fi
if [[ "$notice_out" != *"GitHub CLI metadata query failed or returned empty data"* ]]; then
  echo "FAIL: expected notice to mention GitHub CLI query failure" >&2
  exit 1
fi
echo "PR auto-merge safety tests passed"
