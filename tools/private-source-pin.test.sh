#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/tools/private-source-pin.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
expect() {
  local want="$1" label="$2"
  shift 2
  local rc=0 out
  out="$("$@" 2>&1)" || rc=$?
  if { [ "$want" = pass ] && [ "$rc" -eq 0 ]; } || { [ "$want" = fail ] && [ "$rc" -ne 0 ]; }; then
    pass=$((pass + 1))
  else
    echo "FAIL $label: expected $want, exit=$rc" >&2
    echo "$out" >&2
    fail=$((fail + 1))
  fi
}

valid="$TMP/valid.lock"
printf '%s\n' '{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}' > "$valid"
expect pass valid_lock python3 "$CHECK" verify-lock --lock "$valid"
[ "$(python3 "$CHECK" get --lock "$valid" repository)" = "hopmesh/platform" ] || { echo "FAIL repository get" >&2; exit 1; }
[ "$(python3 "$CHECK" get --lock "$valid" commit)" = "0123456789abcdef0123456789abcdef01234567" ] || { echo "FAIL commit get" >&2; exit 1; }

bad() {
  local name="$1" body="$2"
  printf '%s\n' "$body" > "$TMP/$name.lock"
  expect fail "$name" python3 "$CHECK" verify-lock --lock "$TMP/$name.lock"
}
bad short '{"repository":"hopmesh/platform","commit":"0123456"}'
bad branch '{"repository":"hopmesh/platform","commit":"main"}'
bad uppercase '{"repository":"hopmesh/platform","commit":"0123456789ABCDEF0123456789ABCDEF01234567"}'
bad wrong_repo '{"repository":"hopmesh/legacy","commit":"0123456789abcdef0123456789abcdef01234567"}'
bad extra_field '{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567","ref":"main"}'
bad whitespace_value '{"repository":" hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}'
ln -s "$valid" "$TMP/link.lock"
expect fail lock_symlink python3 "$CHECK" verify-lock --lock "$TMP/link.lock"
bad duplicate_repository '{"repository":"hopmesh/platform","repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}'
bad duplicate_commit '{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567","commit":"0123456789abcdef0123456789abcdef01234567"}'
bad reversed_keys '{"commit":"0123456789abcdef0123456789abcdef01234567","repository":"hopmesh/platform"}'
bad pretty_json '{ "repository": "hopmesh/platform", "commit": "0123456789abcdef0123456789abcdef01234567" }'
printf ' {"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}\n' > "$TMP/leading-space.lock"
expect fail leading_space python3 "$CHECK" verify-lock --lock "$TMP/leading-space.lock"
printf '{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}\n\n' > "$TMP/trailing-blank.lock"
expect fail trailing_blank python3 "$CHECK" verify-lock --lock "$TMP/trailing-blank.lock"
printf '{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}\r\n' > "$TMP/crlf.lock"
expect fail crlf python3 "$CHECK" verify-lock --lock "$TMP/crlf.lock"

checkout="$TMP/platform"
git init -q "$checkout"
# Detached auto-maintenance races the EXIT-trap rm -rf.
git -C "$checkout" config maintenance.auto false
git -C "$checkout" config gc.auto 0
git -C "$checkout" config user.name test
git -C "$checkout" config user.email test@example.invalid
git -C "$checkout" config commit.gpgsign false
mkdir -p "$checkout/tools"
printf 'pass\n' > "$checkout/tools/stage-commercial-source.py"
printf 'services/hop-accountd/Cargo.toml\n' > "$checkout/tools/commercial-source-manifest.txt"
git -C "$checkout" add .
git -C "$checkout" commit -q -m fixture
git -C "$checkout" remote add origin https://github.com/hopmesh/platform.git
head="$(git -C "$checkout" rev-parse HEAD)"
printf '%s\n' "{\"repository\":\"hopmesh/platform\",\"commit\":\"$head\"}" > "$TMP/checkout.lock"
expect pass exact_checkout python3 "$CHECK" verify-checkout --lock "$TMP/checkout.lock" --checkout "$checkout"

printf 'dirty\n' > "$checkout/untracked"
expect fail dirty_checkout python3 "$CHECK" verify-checkout --lock "$TMP/checkout.lock" --checkout "$checkout"
rm "$checkout/untracked"
git -C "$checkout" remote set-url origin https://github.com/hopmesh/legacy.git
expect fail wrong_remote python3 "$CHECK" verify-checkout --lock "$TMP/checkout.lock" --checkout "$checkout"
git -C "$checkout" remote set-url origin https://github.com/hopmesh/platform.git
rm "$checkout/tools/commercial-source-manifest.txt"
ln -s /etc/hosts "$checkout/tools/commercial-source-manifest.txt"
expect fail contract_symlink python3 "$CHECK" verify-checkout --lock "$TMP/checkout.lock" --checkout "$checkout"

# current-on-main: the offline price id publish may run from a commit main has left behind only
# while main still carries the same lock and the same named input files.
identity() {
  git -C "$1" config user.name test
  git -C "$1" config user.email test@example.invalid
  git -C "$1" config commit.gpgsign false
}
pin_a='{"repository":"hopmesh/platform","commit":"0123456789abcdef0123456789abcdef01234567"}'
pin_b='{"repository":"hopmesh/platform","commit":"89abcdef0123456789abcdef0123456789abcdef"}'
remote="$TMP/hop.git"
git init -q --bare --initial-branch=main "$remote"
git -C "$remote" config maintenance.auto false
git -C "$remote" config gc.auto 0
work="$TMP/work"
git init -q --initial-branch=main "$work"
git -C "$work" config maintenance.auto false
git -C "$work" config gc.auto 0
identity "$work"
mkdir -p "$work/infra" "$work/tools"
printf '%s\n' "$pin_a" > "$work/infra/private-source.lock"
printf 'one\n' > "$work/tools/input.txt"
git -C "$work" add .
git -C "$work" commit -q -m pin
git -C "$work" remote add origin "$remote"
git -C "$work" push -q origin main
dispatched="$(git -C "$work" rev-parse HEAD)"
current_bare() { python3 "$CHECK" current-on-main --lock "$work/infra/private-source.lock" --expected "$1" --remote origin; }
current() { python3 "$CHECK" current-on-main --lock "$work/infra/private-source.lock" --expected "$1" --remote origin --unchanged tools/input.txt; }
expect pass main_at_dispatched_commit current "$dispatched"
expect fail unknown_input_path python3 "$CHECK" current-on-main --lock "$work/infra/private-source.lock" --expected "$dispatched" --remote origin --unchanged tools/absent.txt

other="$TMP/other"
git clone -q "$remote" "$other"
git -C "$other" config maintenance.auto false
git -C "$other" config gc.auto 0
identity "$other"
printf 'unrelated\n' > "$other/unrelated.txt"
git -C "$other" add .
git -C "$other" commit -q -m unrelated
git -C "$other" push -q origin main
expect pass main_moved_same_lock current "$dispatched"
case "$(current "$dispatched")" in
  *'with the same private source lock'*) ;;
  *) echo "FAIL moved main is not reported" >&2; exit 1 ;;
esac

expect fail expected_is_not_head current "$(git -C "$other" rev-parse HEAD)"
expect fail short_expected current "${dispatched:0:12}"
expect fail uppercase_expected current "$(printf '%s' "$dispatched" | tr 'a-f' 'A-F')"
expect fail unreachable_remote python3 "$CHECK" current-on-main --lock "$work/infra/private-source.lock" --expected "$dispatched" --remote "$TMP/absent.git"

printf '%s\n' "$pin_b" > "$work/infra/private-source.lock"
expect fail working_lock_edited current "$dispatched"
printf '%s\n' "$pin_a" > "$work/infra/private-source.lock"
expect pass working_lock_restored current "$dispatched"

offmain="$TMP/offmain"
git clone -q "$remote" "$offmain"
git -C "$offmain" config maintenance.auto false
git -C "$offmain" config gc.auto 0
identity "$offmain"
printf 'local\n' > "$offmain/local.txt"
git -C "$offmain" add .
git -C "$offmain" commit -q -m local-only
expect fail commit_not_on_main python3 "$CHECK" current-on-main --lock "$offmain/infra/private-source.lock" --expected "$(git -C "$offmain" rev-parse HEAD)" --remote origin

printf 'two\n' > "$other/tools/input.txt"
git -C "$other" commit -q -am input
git -C "$other" push -q origin main
expect fail main_changed_named_input current "$dispatched"
expect pass main_changed_unnamed_file current_bare "$dispatched"

printf '%s\n' "$pin_b" > "$other/infra/private-source.lock"
git -C "$other" commit -q -am repin
git -C "$other" push -q origin main
expect fail main_moved_other_pin current_bare "$dispatched"

git -C "$other" rm -q infra/private-source.lock
git -C "$other" commit -q -m unpin
git -C "$other" push -q origin main
expect fail main_dropped_lock current_bare "$dispatched"

if [ "$fail" -ne 0 ]; then
  echo "private-source-pin.test.sh: $fail failed, $pass passed" >&2
  exit 1
fi
echo "private-source-pin.test.sh: $pass passed, 0 failed"
