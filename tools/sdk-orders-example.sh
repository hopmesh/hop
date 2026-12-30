#!/usr/bin/env bash
# Run one SDK's parts desk pair over loopback and check what the client prints.
#
#   tools/sdk-orders-example.sh --server '<command>' --client '<command>' [--timeout <seconds>]
#
# The server command runs with PORT set to a free port and must print `contact code: <code>`. The
# client command gets `<code> 127.0.0.1 <port>` appended and must print exactly the two lines below on
# stdout and exit 0. Both commands run under `bash -c`, so `env NAME=value program` and paths with
# arguments work. Either one may come from a different SDK, which is how the cross-language pairs run.
#
# Only the two process groups started here are ever signalled: each command gets its own group, so a
# server left running by `dart run` or `mix run` goes too, and nothing else on the machine is touched.
set -uo pipefail

usage() {
  echo "usage: $0 --server '<command>' --client '<command>' [--timeout <seconds>]" >&2
  exit 2
}

server=""
client=""
# Long enough for a first run that compiles the program (dart run, mix run, crystal run).
limit=180
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] || usage
  case "$1" in
    --server) server="$2" ;;
    --client) client="$2" ;;
    --timeout) limit="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[ -n "$server" ] && [ -n "$client" ] || usage
case "$limit" in '' | *[!0-9]*) usage ;; esac

work="$(mktemp -d "${TMPDIR:-/tmp}/sdk-orders-example.XXXXXX")"
server_group=""
client_group=""

# Stop the process group this script created, giving it two seconds to leave on its own.
stop_group() {
  local group="$1" tries=0
  [ -n "$group" ] || return 0
  kill -TERM -- "-$group" 2>/dev/null || return 0
  while kill -0 -- "-$group" 2>/dev/null; do
    if [ "$tries" -ge 20 ]; then
      kill -KILL -- "-$group" 2>/dev/null
      break
    fi
    tries=$((tries + 1))
    sleep 0.1
  done
  wait "$group" 2>/dev/null
}

cleanup() {
  stop_group "$client_group"
  stop_group "$server_group"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "sdk-orders-example: FAIL: $1" >&2
  local log
  for log in server.out server.err client.out client.err; do
    [ -s "$work/$log" ] || continue
    echo "--- $log" >&2
    tail -n 40 "$work/$log" >&2
  done
  exit 1
}

# Only complete lines count: a half-written one would hand the client a truncated code.
read_code() {
  local line
  while IFS= read -r line; do
    case "$line" in
      'contact code: '*)
        code="${line#contact code: }"
        return 0
        ;;
    esac
  done <"$work/server.out"
  return 1
}

port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')" ||
  fail "could not pick a free port"

: >"$work/server.out"
# Job control puts each background command in its own process group, led by the pid in $!.
set -m
PORT="$port" bash -c "$server" </dev/null >"$work/server.out" 2>"$work/server.err" &
server_group=$!
set +m

code=""
deadline=$((SECONDS + limit))
until read_code; do
  if ! kill -0 "$server_group" 2>/dev/null; then
    read_code && break
    fail "the server exited before printing its contact code"
  fi
  [ "$SECONDS" -lt "$deadline" ] || fail "the server printed no contact code within ${limit}s"
  sleep 0.1
done

set -m
bash -c "$client \"\$@\"" client "$code" 127.0.0.1 "$port" </dev/null >"$work/client.out" 2>"$work/client.err" &
client_group=$!
set +m

deadline=$((SECONDS + limit))
while kill -0 "$client_group" 2>/dev/null; do
  [ "$SECONDS" -lt "$deadline" ] || fail "the client did not finish within ${limit}s"
  sleep 0.1
done
wait "$client_group"
status=$?
[ "$status" -eq 0 ] || fail "the client exited $status"

printf '%s\n' '201 reserved 2 x belt-a42, 3 left' '409 only 3 left' >"$work/expected"
diff -u "$work/expected" "$work/client.out" >&2 || fail "the client did not print the two expected lines"
cat "$work/client.out"
