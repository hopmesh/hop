#!/usr/bin/env bash
# Negative fixtures for tools/sdk-orders-example.sh: it must fail on wrong output and on a server
# that never starts, and it must stop what it started while leaving everything else running.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
harness="$root/tools/sdk-orders-example.sh"
tmp="$(mktemp -d)"
bystander=""
cleanup() {
  [ -z "$bystander" ] || kill "$bystander" 2>/dev/null || true
  # A harness that leaks is a failed test, not a reason to leave the leaked processes running.
  for record in "$tmp"/*.pid; do
    [ -f "$record" ] && kill "$(cat "$record")" 2>/dev/null || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

die() {
  echo "sdk-orders-example.test: FAIL: $1" >&2
  [ ! -f "$tmp/output" ] || cat "$tmp/output" >&2
  exit 1
}

# A server that leaves a grandchild behind, as `dart run` and `mix run` do.
cat >"$tmp/server.sh" <<'SH'
#!/usr/bin/env bash
dir="$(dirname "$0")"
echo "$PORT" >"$dir/server.port"
sleep 300 &
echo $! >"$dir/grandchild.pid"
echo "contact code: hop2:fixture"
wait
SH

cat >"$tmp/client.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >"$(dirname "$0")/client.args"
echo '201 reserved 2 x belt-a42, 3 left'
echo '409 only 3 left'
SH

run() { # <server command> <client command> [timeout]
  bash "$harness" --server "$1" --client "$2" --timeout "${3:-30}" >"$tmp/output" 2>&1
}

gone() { # <pid file>: the recorded process has ended (a zombie waiting to be reaped counts)
  local pid tries=0 state
  pid="$(cat "$1")"
  while [ "$tries" -lt 50 ]; do
    state="$(ps -o stat= -p "$pid" 2>/dev/null || true)"
    case "$state" in '' | Z*) return 0 ;; esac
    tries=$((tries + 1))
    sleep 0.1
  done
  return 1
}

expect_fail() { # <name> <message> <server command> <client command> [timeout]
  local name="$1" message="$2"
  shift 2
  if run "$@"; then die "$name was accepted"; fi
  grep -q -- "$message" "$tmp/output" || die "$name failed for another reason"
}

server="bash '$tmp/server.sh'"
client="bash '$tmp/client.sh'"

# Same shape of command as the server's grandchild, started by someone else.
sleep 300 &
bystander=$!

run "$server" "$client" || die "a correct pair was rejected"
[ "$(cat "$tmp/client.args")" = "hop2:fixture 127.0.0.1 $(cat "$tmp/server.port")" ] ||
  die "the client did not get the contact code, host and the server's port"
gone "$tmp/grandchild.pid" || die "a process the server started outlived a passing run"
kill -0 "$bystander" 2>/dev/null || die "a process the harness did not start was stopped"
rm "$tmp/grandchild.pid"

expect_fail 'a wrong line' 'two expected lines' "$server" \
  "printf '%s\n' '201 reserved 2 x belt-a42, 3 left' '201 reserved 4 x belt-a42, 0 left' #"
gone "$tmp/grandchild.pid" || die "a process the server started outlived a failing run"
rm "$tmp/grandchild.pid"

expect_fail 'a missing line' 'two expected lines' "$server" "echo '201 reserved 2 x belt-a42, 3 left' #"
expect_fail 'an extra line' 'two expected lines' "$server" "$client; echo done #"
expect_fail 'a failing client' 'the client exited 3' "$server" "$client; exit 3 #"
expect_fail 'a server that exits without a code' 'exited before printing its contact code' "true" "$client"

expect_fail 'a server that never prints a code' 'printed no contact code within 2s' \
  "echo \$\$ >'$tmp/silent.pid'; exec sleep 300" "$client" 2
gone "$tmp/silent.pid" || die "the silent server was left running"

expect_fail 'a half-written contact code' 'printed no contact code within 2s' \
  "printf 'contact code: hop2:trunc'; exec sleep 300" "$client" 2

expect_fail 'a client that never finishes' 'did not finish within 2s' "$server" \
  "echo \$\$ >'$tmp/client.pid'; exec sleep 300 #" 2
gone "$tmp/client.pid" || die "the hung client was left running"

kill -0 "$bystander" 2>/dev/null || die "a process the harness did not start was stopped"
echo 'sdk-orders-example tests passed'
