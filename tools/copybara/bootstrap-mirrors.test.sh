#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_TEST_CALLS"
if [ "${1:-}" = repo ] && [ "${2:-}" = view ] && [ "${3:-}" = "${GH_MISSING_REPO:-}" ]; then
  exit 1
fi
write=false
case "${1:-} ${2:-}" in
  "repo view"|"api "*|"api ") ;;
  *) write=true ;;
esac
previous=""
for arg in "$@"; do
  case "$previous" in
    -X|--method) [ "$arg" = GET ] || write=true ;;
  esac
  case "$arg" in
    -f|-F|--input|-f*|-F*|--input=*) write=true ;;
    -XGET|--method=GET) ;;
    -X?*|--method=*) write=true ;;
  esac
  previous="$arg"
done
if "$write"; then
  printf '%s\n' "$*" >> "$GH_TEST_WRITES"
  exit 1
fi
exit 0
SH
chmod +x "$tmp/gh"
GH_TEST_CALLS="$tmp/calls" GH_TEST_WRITES="$tmp/writes" PATH="$tmp:$PATH" \
  bash "$root/tools/copybara/bootstrap-mirrors.sh" --dry-run > "$tmp/output"
[ ! -s "$tmp/writes" ] || { echo 'dry run attempted a GitHub write' >&2; exit 1; }
grep -q 'would create or update' "$tmp/output"
grep -q 'would configure security features' "$tmp/output"
GH_MISSING_REPO=hopmesh/hop-sdk-go GH_TEST_CALLS="$tmp/calls-absent" GH_TEST_WRITES="$tmp/writes-absent" PATH="$tmp:$PATH" \
  bash "$root/tools/copybara/bootstrap-mirrors.sh" --dry-run > "$tmp/output-absent"
grep -q 'repo view hopmesh/hop-sdk-go' "$tmp/calls-absent"
[ ! -s "$tmp/writes-absent" ] || { echo 'missing-mirror dry run attempted a write' >&2; exit 1; }
if GH_MISSING_REPO=hopmesh/hop-sdk-go GH_TEST_CALLS="$tmp/calls-create" GH_TEST_WRITES="$tmp/writes-create" PATH="$tmp:$PATH" \
  bash "$root/tools/copybara/bootstrap-mirrors.sh" > "$tmp/output-create"; then
  echo 'write-blocking stub unexpectedly allowed repository creation' >&2; exit 1
fi
grep -q 'repo create hopmesh/hop-sdk-go' "$tmp/writes-create"
GH_TEST_CALLS="$tmp/calls-normal" GH_TEST_WRITES="$tmp/writes-normal" PATH="$tmp:$PATH" \
  bash "$root/tools/copybara/bootstrap-mirrors.sh" > "$tmp/output-normal"
[ -s "$tmp/writes-normal" ] || { echo 'normal mode did not attempt any writes' >&2; exit 1; }
grep -q 'repo edit' "$tmp/writes-normal"
grep -q 'api -X PUT' "$tmp/writes-normal"
grep -q 'api -X PATCH' "$tmp/writes-normal"
echo 'bootstrap mirrors dry-run and write-boundary tests passed'
