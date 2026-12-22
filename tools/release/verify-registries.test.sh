#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for tool in gh npm python3 gem ruby mix dart cargo; do
  cat > "$tmp/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >> "$WRITE_LOG"
exit 1
SH
  chmod +x "$tmp/$tool"
done
WRITE_LOG="$tmp/writes" PATH="$tmp:$PATH" bash "$root/tools/release/verify-registries.sh" 1.2.3 --dry-run > "$tmp/output"
[ ! -e "$tmp/writes" ] || { echo 'dry-run invoked an external command' >&2; exit 1; }
grep -q 'npm, PyPI, RubyGems, Hex, pub.dev and crates.io' "$tmp/output"
echo 'registry verification preview passed'
