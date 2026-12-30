#!/usr/bin/env bash
# Install the published SDKs into isolated consumers and load their native dependency.
set -euo pipefail
version="${1:-}"
[ -n "$version" ] || { echo 'usage: verify-registries.sh VERSION [--dry-run]' >&2; exit 2; }
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo 'invalid version' >&2; exit 2; }
if [ "${2:-}" = --dry-run ] && [ "$#" -eq 2 ]; then
  echo "would install npm, React Native, PyPI, RubyGems, Hex, pub.dev, crates.io, Crystal and iyi packages at $version"
  exit 0
fi
[ "$#" -eq 1 ] || { echo 'usage: verify-registries.sh VERSION [--dry-run]' >&2; exit 2; }
: "${HOP_LIBDIR:?set HOP_LIBDIR to the verified native library directory}"
export LD_LIBRARY_PATH="$HOP_LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/hop-registry-verify-XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
root="$(cd "$(dirname "$0")/../.." && pwd)"
wait_registry() {
  python3 "$root/tools/release/registry.py" "$1" --version "$version" --directory "$tmp" --wait
}

wait_registry npm
mkdir "$tmp/node"
npm install --prefix "$tmp/node" "@hop-mesh/endpoint@$version"
(cd "$tmp/node" && node --input-type=module -e 'import {HopEndpoint} from "@hop-mesh/endpoint"; if (!HopEndpoint) throw Error("missing endpoint")')
echo 'PASS npm'

[ -n "${HOP_REACT_NATIVE_ARCHIVE:-}" ] && [ -f "$HOP_REACT_NATIVE_ARCHIVE" ] && [ -r "$HOP_REACT_NATIVE_ARCHIVE" ] || {
  echo 'HOP_REACT_NATIVE_ARCHIVE must name a readable attested React Native package' >&2
  exit 1
}
mkdir "$tmp/react-native"
(cd "$tmp/react-native" && npm pack "https://github.com/hopmesh/hop/releases/download/v$version/hop-mesh-react-native-$version.tgz" --silent)
cmp -s "$tmp/react-native/hop-mesh-react-native-$version.tgz" "$HOP_REACT_NATIVE_ARCHIVE" || {
  echo 'the public address served bytes that differ from the attested React Native package' >&2
  exit 1
}
node "$root/sdk/react-native/scripts/stage-native.mjs" --check-archive "$tmp/react-native/hop-mesh-react-native-$version.tgz"
npm install --prefix "$tmp/react-native" --legacy-peer-deps "$tmp/react-native/hop-mesh-react-native-$version.tgz"
node "$root/sdk/react-native/scripts/stage-native.mjs" --check "$tmp/react-native/node_modules/@hop-mesh/react-native" --release
echo 'PASS React Native'

wait_registry pypi
python3 -m pip install --target "$tmp/python" "hop-endpoint==$version"
PYTHONPATH="$tmp/python" python3 -c 'from hop_endpoint import HopEndpoint; assert HopEndpoint'
echo 'PASS PyPI'

wait_registry rubygems
GEM_HOME="$tmp/gems" GEM_PATH="$tmp/gems" gem install --no-document --version "$version" hop-endpoint
GEM_HOME="$tmp/gems" GEM_PATH="$tmp/gems" ruby -e 'require "hop"; abort unless defined?(Hop::Endpoint)'
echo 'PASS RubyGems'

wait_registry hex
mkdir "$tmp/hex"
cat > "$tmp/hex/mix.exs" <<EOF
defmodule Verify.MixProject do
  use Mix.Project
  def project, do: [app: :verify_hop, version: "0.0.0", deps: [{:hop_endpoint, "== $version"}]]
end
EOF
(cd "$tmp/hex" && mix local.hex 2.2.1 --force && mix deps.get && mix compile &&
  mix run -e 'node = Hop.Native.open_ephemeral(); unless byte_size(Hop.Native.address(node)) == 32, do: raise("invalid NIF address")')
echo 'PASS Hex'

wait_registry pubdev
mkdir -p "$tmp/dart/bin"
cat > "$tmp/dart/pubspec.yaml" <<EOF
name: verify_hop
environment:
  sdk: ^3.1.0
dependencies:
  hop_endpoint: $version
EOF
cat > "$tmp/dart/bin/main.dart" <<'EOF'
import 'package:hop_endpoint/hop_endpoint.dart';
void main() { final endpoint = HopEndpoint(); print(endpoint.address); }
EOF
(cd "$tmp/dart" && dart pub get && dart run bin/main.dart)
echo 'PASS pub.dev'

wait_registry crates
mkdir -p "$tmp/crates/src"
cat > "$tmp/crates/Cargo.toml" <<EOF
[package]
name = "verify_hop_registry"
version = "0.0.0"
edition = "2021"
[dependencies]
hop-mesh-core = "=$version"
hop-mesh-store-sqlite = "=$version"
hop-mesh-store-firestore = "=$version"
EOF
cat > "$tmp/crates/src/main.rs" <<'EOF'
fn main() {
    assert_eq!(hop_mesh_core::app_id("registry-check").len(), 16);
    let _store = hop_mesh_store_sqlite::SqliteStore::open(":memory:").expect("open SQLite store");
    assert!(hop_mesh_store_firestore::is_billing_ledger_key("usage/registry-check"));
}
EOF
(cd "$tmp/crates" && cargo run --quiet)
echo 'PASS crates.io'

mkdir -p "$tmp/crystal/src"
cat > "$tmp/crystal/shard.yml" <<EOF
name: verify_hop
version: 0.0.0
dependencies:
  hop-endpoint:
    github: hopmesh/hop-sdk-crystal
    version: $version
EOF
cat > "$tmp/crystal/src/main.cr" <<'EOF'
require "hop"
endpoint = Hop::Endpoint.new
raise "missing endpoint address" if endpoint.address.empty?
puts endpoint.address
EOF
(cd "$tmp/crystal" && shards install && CRYSTAL_LIBRARY_PATH="$HOP_LIBDIR${CRYSTAL_LIBRARY_PATH:+:$CRYSTAL_LIBRARY_PATH}" crystal run src/main.cr)
echo 'PASS Crystal'

# `iyi get` resolves the mirror's release tag; the program delivers one request between two endpoints.
mkdir "$tmp/iyi"
(cd "$tmp/iyi" && iyi init example.test/verify && iyi get "github.com/hopmesh/hop-sdk-iyi@v$version" --as hop)
cat > "$tmp/iyi/verify.iyi" <<'EOF'
module verify

import hop/endpoint::{Endpoint, Response, HopError}
import hop/ws::{WsBearer}
import std/slice::{Bytes}

def run : String | HopError
  Endpoint.open do |server|
    server.on("acme/orders") { |request| Response.new(201, Bytes.of("ok " + request.text)) }
    port = WsBearer.listen(server, "127.0.0.1", 0)
    code = server.contact_code
    Endpoint.open do |client|
      WsBearer.dial(client, "ws://127.0.0.1:#{port}/_hop")!
      answer = client.request(client.learn(code)!, "acme/orders", "create", Bytes.of("widget"))!
      "#{answer.status} #{answer.text}"
    end
  end
end

puts run.or_panic
EOF
answer="$(cd "$tmp/iyi" && IYI_LIBRARY_PATH="$HOP_LIBDIR${IYI_LIBRARY_PATH:+:$IYI_LIBRARY_PATH}" iyi run verify.iyi)"
[ "$answer" = '201 ok widget' ] || { echo "iyi consumer got: $answer" >&2; exit 1; }
echo 'PASS iyi'
