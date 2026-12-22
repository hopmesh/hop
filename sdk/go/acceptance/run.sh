#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../../.." && pwd)
in_tree=false
version=${HOP_VERSION:-}
relay_bin=${HOP_RELAYD:-"$root/target/debug/hop-relayd"}
while (($#)); do
  case "$1" in
    --in-tree) in_tree=true; shift ;;
    --version) version=${2:?missing version}; shift 2 ;;
    --relay-bin) relay_bin=${2:?missing relay binary}; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ ! -x "$relay_bin" ]]; then
  echo "hop-relayd not found at $relay_bin; build it from the same commit or pass --relay-bin" >&2
  exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/hop-go-acceptance.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$here/main.go" "$here/go.mod" "$work/"
export GOWORK=off
cd "$work"
if $in_tree; then
  echo "in-tree mode: checking the local native ABI, not a signed release install" >&2
  go mod edit -replace "github.com/hopmesh/hop-sdk-go=$root/sdk/go"
else
  if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "pass an exact release tag with --version or HOP_VERSION" >&2
    exit 2
  fi
  go run "github.com/hopmesh/hop-sdk-go/cmd/hop-install@$version" -prefix "$work/install"
  export PKG_CONFIG_PATH="$work/install/$version/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  export LD_LIBRARY_PATH="$work/install/$version/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export DYLD_LIBRARY_PATH="$work/install/$version/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
  go mod edit -require "github.com/hopmesh/hop-sdk-go@$version"
fi
go mod tidy
go build -o "$work/acceptance" .
"$work/acceptance" -work "$work" -relay-bin "$relay_bin"
