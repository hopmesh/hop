#!/usr/bin/env bash
# Install the published SDKs into isolated consumers and load their native dependency.
set -euo pipefail
version="${1:-}"
[ -n "$version" ] || { echo 'usage: verify-registries.sh VERSION [--dry-run]' >&2; exit 2; }
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo 'invalid version' >&2; exit 2; }
if [ "${2:-}" = --dry-run ] && [ "$#" -eq 2 ]; then
  echo "would install npm, PyPI, RubyGems, Hex, pub.dev and crates.io packages at $version"
  exit 0
fi
[ "$#" -eq 1 ] || { echo 'usage: verify-registries.sh VERSION [--dry-run]' >&2; exit 2; }
: "${HOP_LIBDIR:?set HOP_LIBDIR to the verified native library directory}"
export LD_LIBRARY_PATH="$HOP_LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/hop-registry-verify-XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/node"
npm install --prefix "$tmp/node" "@hop-mesh/endpoint@$version"
(cd "$tmp/node" && node --input-type=module -e 'import {HopEndpoint} from "@hop-mesh/endpoint"; if (!HopEndpoint) throw Error("missing endpoint")')
echo 'PASS npm'

python3 -m pip install --target "$tmp/python" "hop-endpoint==$version"
PYTHONPATH="$tmp/python" python3 -c 'from hop_endpoint import HopEndpoint; assert HopEndpoint'
echo 'PASS PyPI'

GEM_HOME="$tmp/gems" GEM_PATH="$tmp/gems" gem install --no-document --version "$version" hop-endpoint
GEM_HOME="$tmp/gems" GEM_PATH="$tmp/gems" ruby -e 'require "hop"; abort unless defined?(Hop::Endpoint)'
echo 'PASS RubyGems'

mkdir "$tmp/hex"
cat > "$tmp/hex/mix.exs" <<EOF
defmodule Verify.MixProject do
  use Mix.Project
  def project, do: [app: :verify_hop, version: "0.0.0", deps: [{:hop_endpoint, "== $version"}]]
end
EOF
(cd "$tmp/hex" && mix local.hex 2.2.1 --force && mix deps.get && mix compile)
echo 'PASS Hex'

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
printf 'fn main() {}\n' > "$tmp/crates/src/main.rs"
(cd "$tmp/crates" && cargo check)
echo 'PASS crates.io'
