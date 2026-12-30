#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for tool in gh npm node python3 gem ruby mix dart cargo shards crystal iyi; do
  cat > "$tmp/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >> "$WRITE_LOG"
if [ "$(basename "$0")" = cargo ] && [ "${1:-}" = run ]; then
  cat src/main.rs > "$CRATE_SOURCE"
fi
if [ "$(basename "$0")" = shards ]; then
  cat shard.yml > "$SHARD_SOURCE"
fi
if [ "$(basename "$0")" = crystal ]; then
  cat src/main.cr > "$CRYSTAL_SOURCE"
  printf '%s\n' "${CRYSTAL_LIBRARY_PATH:-}" > "$CRYSTAL_LIBRARY"
fi
if [ "$(basename "$0")" = iyi ] && [ "${1:-}" = run ]; then
  cat verify.iyi > "$IYI_SOURCE"
  printf '%s\n' "${IYI_LIBRARY_PATH:-}" > "$IYI_LIBRARY"
  echo "${IYI_ANSWER:-201 ok widget}"
fi
if [ "${FAIL_NPM:-false}" = true ] && [ "$(basename "$0")" = npm ]; then exit 1; fi
if [ "$(basename "$0")" = npm ] && [ "${1:-}" = pack ]; then
  printf '%s' "${PACK_BYTES:-package}" > hop-mesh-react-native-1.2.3.tgz
fi
exit 0
SH
  chmod +x "$tmp/$tool"
done
WRITE_LOG="$tmp/dry-writes" PATH="$tmp:$PATH" bash "$root/tools/release/verify-registries.sh" 1.2.3 --dry-run > "$tmp/dry-output"
[ ! -e "$tmp/dry-writes" ] || { echo 'dry-run invoked an external command' >&2; exit 1; }
grep -q 'npm, React Native, PyPI, RubyGems, Hex, pub.dev, crates.io, Crystal and iyi' "$tmp/dry-output"
printf '%s' package > "$tmp/attested.tgz"
export IYI_SOURCE="$tmp/iyi-source" IYI_LIBRARY="$tmp/iyi-library"
WRITE_LOG="$tmp/calls" CRATE_SOURCE="$tmp/crate-source" SHARD_SOURCE="$tmp/shard-source" CRYSTAL_SOURCE="$tmp/crystal-source" CRYSTAL_LIBRARY="$tmp/crystal-library" HOP_LIBDIR="$tmp/lib" HOP_REACT_NATIVE_ARCHIVE="$tmp/attested.tgz" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/output"
[ "$(grep -c -- 'registry.py .* --wait' "$tmp/calls")" -eq 6 ]
package='https://github.com/hopmesh/hop/releases/download/v1.2.3/hop-mesh-react-native-1.2.3.tgz'
grep -q "/npm pack $package --silent" "$tmp/calls"
grep -q '/npm install --prefix .*/react-native --legacy-peer-deps .*/react-native/hop-mesh-react-native-1.2.3.tgz$' "$tmp/calls"
grep -q 'stage-native.mjs --check-archive .*hop-mesh-react-native-1.2.3.tgz' "$tmp/calls"
grep -q 'stage-native.mjs --check .*/node_modules/@hop-mesh/react-native --release' "$tmp/calls"
grep -q 'github: hopmesh/hop-sdk-crystal' "$tmp/shard-source"
grep -q 'version: 1.2.3' "$tmp/shard-source"
grep -q 'Hop::Endpoint.new' "$tmp/crystal-source"
grep -q "$tmp/lib" "$tmp/crystal-library"
grep -q '^require "hop-endpoint"$' "$tmp/crystal-source"
grep -q '/iyi get github.com/hopmesh/hop-sdk-iyi@v1.2.3 --as hop$' "$tmp/calls"
grep -q '^import hop/ws$' "$tmp/iyi-source"
grep -q 'client.dial_ws' "$tmp/iyi-source"
grep -q "$tmp/lib" "$tmp/iyi-library"
grep -q '/mix run -e .*Hop.Native.open_ephemeral' "$tmp/calls"
grep -q '/cargo run --quiet' "$tmp/calls"
grep -q 'hop_mesh_core::app_id' "$tmp/crate-source"
grep -q 'hop_mesh_store_sqlite::SqliteStore::open' "$tmp/crate-source"
grep -q 'hop_mesh_store_firestore::is_billing_ledger_key' "$tmp/crate-source"
for registry in npm 'React Native' PyPI RubyGems Hex pub.dev crates.io Crystal iyi; do grep -q "PASS $registry" "$tmp/output"; done
if IYI_ANSWER='404 ' WRITE_LOG="$tmp/wrong-answer-calls" CRATE_SOURCE="$tmp/crate-source" SHARD_SOURCE="$tmp/shard-source" CRYSTAL_SOURCE="$tmp/crystal-source" CRYSTAL_LIBRARY="$tmp/crystal-library" HOP_LIBDIR="$tmp/lib" HOP_REACT_NATIVE_ARCHIVE="$tmp/attested.tgz" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/wrong-answer-output" 2>&1; then
  echo 'a wrong iyi answer was accepted' >&2; exit 1
fi
grep -q 'iyi consumer got: 404' "$tmp/wrong-answer-output"
! grep -q 'PASS iyi' "$tmp/wrong-answer-output"
if FAIL_NPM=true WRITE_LOG="$tmp/failed-calls" HOP_LIBDIR="$tmp/lib" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/failed-output"; then
  echo 'failed installation was accepted' >&2; exit 1
fi
[ "$(grep -c '/npm install' "$tmp/failed-calls")" -eq 1 ] || { echo 'failed installer was retried' >&2; exit 1; }
! grep -q 'PASS npm' "$tmp/failed-output"
if WRITE_LOG="$tmp/missing-calls" HOP_LIBDIR="$tmp/lib" PATH="$tmp:$PATH" env -u HOP_REACT_NATIVE_ARCHIVE \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/missing-output" 2>&1; then
  echo 'missing attested archive was accepted' >&2; exit 1
fi
grep -q 'HOP_REACT_NATIVE_ARCHIVE must name a readable' "$tmp/missing-output"
if PACK_BYTES=different WRITE_LOG="$tmp/different-calls" HOP_LIBDIR="$tmp/lib" HOP_REACT_NATIVE_ARCHIVE="$tmp/attested.tgz" PATH="$tmp:$PATH" \
  bash "$root/tools/release/verify-registries.sh" 1.2.3 > "$tmp/different-output" 2>&1; then
  echo 'different public package bytes were accepted' >&2; exit 1
fi
grep -q 'the public address served bytes that differ from the attested React Native package' "$tmp/different-output"
echo 'registry verification tests passed'
