#!/usr/bin/env bash
# Self-test for tools/codegen/verify-abi-signatures.py (ABI-016).
# Proves that:
# 1. An unsigned binding for hop_hps_rekey is rejected.
# 2. A void-returning service request sink is rejected.
# 3. A wrong-width integer is rejected.
# 4. Callback parameter count mismatch is rejected.
# 5. Callback argument pointer shape mismatch is rejected.
# 6. Multi-line declarations (Node koffi, Dart FFI) are correctly parsed and verified.
# 7. A deleted or missing declaration fails closed with an error.
# 8. A Kotlin Boolean on a JNA surface (argument, return value, callback) is rejected: JNA passes
#    it as a 32-bit int whose true is -1, which is not a C bool.
# 9. All 10 wrappers in the repository pass verification.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# Run internal unit tests on mock wrappers
python3 "$HERE/verify-abi-signatures.py" --self-test "$ROOT/tools/codegen/abi-manifest.json"

# Run end-to-end verification on all 10 wrapper surfaces
SURFACES=(
  "sdk/apple/Sources"
  "sdk/android/src/main"
  "sdk/embedded/src"
  "sdk/go"
  "sdk/node/lib"
  "sdk/python/hop_endpoint"
  "sdk/ruby/lib"
  "sdk/crystal/src"
  "sdk/iyi"
  "sdk/flutter/lib"
)

MANIFEST="$ROOT/tools/codegen/abi-manifest.json"

for surface in "${SURFACES[@]}"; do
  python3 "$HERE/verify-abi-signatures.py" "$MANIFEST" "$ROOT/$surface" >/dev/null
done
# End-to-end fail-closed test: verify that deleting a declaration fails
TMP_DIR="$(mktemp -d /tmp/verify-abi-fail-closed.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Copy sdk/node/lib to temp dir and delete a declaration
mkdir -p "$TMP_DIR/sdk/node/lib"
cp "$ROOT/sdk/node/lib/ffi.mjs" "$TMP_DIR/sdk/node/lib/ffi.mjs"
# Delete hop_abi_version declaration
sed -i.bak '/hop_abi_version/d' "$TMP_DIR/sdk/node/lib/ffi.mjs"
rm -f "$TMP_DIR/sdk/node/lib/ffi.mjs.bak"

if python3 "$HERE/verify-abi-signatures.py" "$MANIFEST" "$TMP_DIR/sdk/node/lib" >/dev/null 2>&1; then
  echo "::error:: verify-abi-signatures should have failed on deleted declaration"
  exit 1
fi

# End-to-end Kotlin Boolean test: the real Android surface with one C bool argument declared the
# way it shipped through 0.0.5 must fail, and must name the function and the argument.
mkdir -p "$TMP_DIR/sdk/android/src"
cp -R "$ROOT/sdk/android/src/main" "$TMP_DIR/sdk/android/src/main"
KT="$TMP_DIR/sdk/android/src/main/kotlin/sh/hopme/Hop.kt"
sed -i.bak 's/fun hop_relay_add(node: Pointer?, url: String, configured: Byte): Byte/fun hop_relay_add(node: Pointer?, url: String, configured: Boolean): Byte/' "$KT"
rm -f "$KT.bak"
if cmp -s "$KT" "$ROOT/sdk/android/src/main/kotlin/sh/hopme/Hop.kt"; then
  echo "::error:: the Kotlin Boolean control did not change Hop.kt; update the sed in this test"
  exit 1
fi
if out="$(python3 "$HERE/verify-abi-signatures.py" "$MANIFEST" "$TMP_DIR/sdk/android/src/main" 2>&1)"; then
  echo "::error:: verify-abi-signatures should have failed on a Kotlin Boolean argument"
  exit 1
fi
case "$out" in
  *"hop_relay_add declares a Kotlin Boolean for param #3 (configured)"*) ;;
  *)
    echo "::error:: verify-abi-signatures failed on the Kotlin Boolean control for another reason:"
    echo "$out"
    exit 1
    ;;
esac

echo "verify-abi-signatures.test.sh: OK (all rejection cases, multi-line, fail-closed, Kotlin JNA Boolean, and 10 wrapper surfaces pass)"
