#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for tool in gh npm node python3 gem ruby mix dart cargo; do
  cat > "$tmp/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >> "$WRITE_LOG"
if [ "$(basename "$0")" = cargo ] && [ "${1:-}" = run ]; then
  cat src/main.rs > "$CRATE_SOURCE"
fi
if [ "${FAIL_NPM:-false}" = true ] && [ "$(basename "$0")" = npm ]; then exit 1; fi
exit 0
SH
  chmod +x "$tmp/$tool"
done
WRITE_LOG="$tmp/dry-writes" PATH="$tmp:$PATH" bash "$root/tools/release/verify-registries.sh" 1.2.3 --dry-run > "$tmp/dry-output"
[ ! -e "$tmp/dry-writes" ] || { echo 'dry-run invoked an external command' >&2; exit 1; }
grep -q 'npm, PyPI, RubyGems, Hex, pub.dev and crates.io' "$tmp/dry-output"
WRITE_LOG="$tmp/calls" CRATE_SOURCE="$tmp/crate-source" HOP_LIBDIR="$tmp/lib" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/output"
[ "$(grep -c -- 'registry.py .* --wait' "$tmp/calls")" -eq 6 ]
grep -q '/mix run -e .*Hop.Native.open_ephemeral' "$tmp/calls"
grep -q '/cargo run --quiet' "$tmp/calls"
grep -q 'hop_mesh_core::app_id' "$tmp/crate-source"
grep -q 'hop_mesh_store_sqlite::SqliteStore::open' "$tmp/crate-source"
grep -q 'hop_mesh_store_firestore::is_billing_ledger_key' "$tmp/crate-source"
for registry in npm PyPI RubyGems Hex pub.dev crates.io; do grep -q "PASS $registry" "$tmp/output"; done
if FAIL_NPM=true WRITE_LOG="$tmp/failed-calls" HOP_LIBDIR="$tmp/lib" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/failed-output"; then
  echo 'failed installation was accepted' >&2; exit 1
fi
[ "$(grep -c '/npm install' "$tmp/failed-calls")" -eq 1 ] || { echo 'failed installer was retried' >&2; exit 1; }
! grep -q 'PASS npm' "$tmp/failed-output"
echo 'registry verification tests passed'
