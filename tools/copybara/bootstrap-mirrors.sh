#!/usr/bin/env bash
# bootstrap-mirrors.sh: create or update the standalone component repositories.
# Covers five components: hop-sdk-go, hop-sdk-crystal, hop-sdk-apple (the three that survived the
# 2026-08 mirror retirement) and hop-sdk-iyi, which are registered to mirror, plus hop-bearers-apple,
# which is WIRED but whose repository has never been created. Running section 1 below is what creates
# it; until someone does, the Apple bearers have no standalone package and nothing exports to that name.
# All five are Apache-2.0 and all five publish by pushing a git tag (SwiftPM, shards, iyi and the Go
# proxy all resolve from a repo root, so the repo IS the package), so none of them needs a registry
# account or token. RUN THIS YOURSELF: creating public repositories is a human action, not something CI
# or an agent does for you. Idempotent and safe to re-run.
#
# Requires: `gh` authenticated with repo + admin rights on the hopmesh org.
#
# The twenty other components were retired and their repos deleted. They live on in the monorepo and
# are not separately published, so do not add one back here without recreating its repo first. See
# docs/repo-catalog.md for the full retired list and the registry fallout.
#
# Every mirror is public. Creating an empty public repo publishes nothing yet; the source only appears
# once you SEED it (the last section), which you do after the Copybara configs for each component land.
# See tools/copybara/README.md.
set -euo pipefail
dry_run=false
case "${1:-}" in
  "") ;;
  --dry-run) dry_run=true ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo "usage: $0 [--dry-run]" >&2; exit 2; }

ORG="hopmesh"

# All GitHub writes pass through this function. Preview must never invoke gh for a write.
gh_write() {
  if "$dry_run"; then
    return 0
  fi
  command gh "$@"
}

# "repo|description|topics" per public repo: the mirrors plus hop-bearers-apple, which this script
# creates and which does not exist until it is run. All are Apache-2.0. Topics are optional and
# comma-separated; iyi's package catalog reads them (`iyi` lists the repo, the rest set its category).
# hop-bearers-apple rides the same tag-only SwiftPM channel as the SDKs: the repo IS the package.
# Descriptions say what each thing IS with no reference to any private source of truth. Kept bash-3.2
# safe (no associative arrays) so it runs on stock macOS.
MIRRORS="
hop-sdk-go|Receive Hop mesh messages in Go with a net/http-shaped surface over the libhop C ABI (cgo). A Go module.
hop-sdk-crystal|Receive Hop mesh messages in Crystal with a Sinatra/Rails-shaped surface over the libhop C ABI. On shards.
hop-sdk-iyi|Send and receive Hop mesh messages in iyi: a hops:// endpoint over the libhop C ABI. An iyi package.|iyi,web,mesh,networking
hop-sdk-apple|The Hop client SDK for Apple platforms: run a node on iOS/macOS. SwiftPM + xcframework.
hop-bearers-apple|The Hop Apple bearers: BLE, LAN, Multipeer, Relay and Meshtastic transports for a Hop node on iOS/macOS. SwiftPM.
"

echo "== 1. create / publish the mirror repos =="
printf '%s\n' "$MIRRORS" | while IFS='|' read -r repo desc topics; do
  [ -z "$repo" ] && continue
  full="$ORG/$repo"
  if "$dry_run"; then
    echo "  would create or update: $full"
  fi
  if gh repo view "$full" >/dev/null 2>&1; then
    if ! "$dry_run"; then echo "  exists: $full  (ensuring public + description)"; fi
    gh_write repo edit "$full" --visibility public --accept-visibility-change-consequences >/dev/null || true
    gh_write repo edit "$full" --description "$desc" >/dev/null || true
  else
    if ! "$dry_run"; then echo "  creating (public): $full"; fi
    gh_write repo create "$full" --public --description "$desc" >/dev/null
  fi
  if [ -n "$topics" ]; then
    if "$dry_run"; then echo "    would add topics: $topics"; fi
    gh_write repo edit "$full" --add-topic "$topics" >/dev/null || echo "    topics: skipped"
  fi
done

echo
echo "== 2. configure the GitHub Apps =="
echo "  Sync App: install on $ORG/hop and every mirror; Actions read/write, Contents read/write, Pull requests read."
echo "  Store HOP_SYNC_APP_ID and HOP_SYNC_APP_PRIVATE_KEY only in protected component-sync environments."
echo "  Canonical release workflows verify source and native artifacts with their workflow token."
echo "  Do not create COPYBARA_TOKEN or HOP_SYNC_TOKEN PAT secrets."

echo
echo "== 3. protect authority environments =="
echo "  Create component-sync on $ORG/hop and restrict it to main."
echo "  Mirror releases are created by the canonical release rail."

echo
echo "== 4. seed each mirror (one-time, per component) =="
echo "  The FIRST export of a component passes init_history=true:"
echo "      gh workflow run sync-components.yml -f component=hop-sdk-go -f direction=export -f init_history=true"
echo "  Repeat for hop-sdk-crystal, hop-sdk-iyi, hop-sdk-apple, and hop-bearers-apple; later exports omit init_history."

echo
echo "== 5. enable security features on every repo =="
# All free on public repos, idempotent, and tolerant: a repo whose only language CodeQL does not support
# (Crystal, Elixir) simply skips the code-scanning step. Run this after the repos exist.
printf '%s\n' "$MIRRORS" | while IFS='|' read -r repo _ _; do
  [ -z "$repo" ] && continue
  full="$ORG/$repo"
  echo "  $full:"
  if "$dry_run"; then echo "    would configure security features"; fi
  gh_write api -X PUT "repos/$full/vulnerability-alerts" >/dev/null 2>&1 && { "$dry_run" || echo "    dependabot alerts: on"; } || echo "    dependabot alerts: skipped"
  gh_write api -X PUT "repos/$full/automated-security-fixes" >/dev/null 2>&1 && { "$dry_run" || echo "    dependabot security updates: on"; } || true
  gh_write api -X PUT "repos/$full/private-vulnerability-reporting" >/dev/null 2>&1 && { "$dry_run" || echo "    private vulnerability reporting: on"; } || echo "    private vulnerability reporting: skipped"
  gh_write api -X PATCH "repos/$full" \
    -f 'security_and_analysis[secret_scanning][status]=enabled' \
    -f 'security_and_analysis[secret_scanning_push_protection][status]=enabled' >/dev/null 2>&1 \
    && { "$dry_run" || echo "    secret scanning + push protection: on"; } || echo "    secret scanning: skipped"
  gh_write api -X PATCH "repos/$full/code-scanning/default-setup" -f state=configured >/dev/null 2>&1 \
    && { "$dry_run" || echo "    codeql default setup: configured"; } || echo "    codeql: skipped (e.g. crystal/elixir/iyi have no CodeQL support)"
done

echo
echo "Done."
