#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${TMPDIR:-/tmp}/hop-embedded-host-test"
CXX="${CXX:-clang++}"

trap 'rm -f "$OUT"' EXIT

"$CXX" \
  -std=c++11 \
  -Wall \
  -Wextra \
  -Wpedantic \
  -Werror \
  -I "$HERE/../src" \
  "$HERE/../src/Hop.cpp" \
  "$HERE/fixed_width_test.cpp" \
  -o "$OUT"

"$OUT"

# Type-check every example against a stub Arduino core, in the ESP32 toolchain's language mode.
for sketch in "$HERE"/../examples/*/*.ino; do
  "$CXX" -std=c++11 -Wall -Wextra -Wpedantic -Werror -fsyntax-only \
    -I "$HERE/stub" -I "$HERE/../src" -x c++ "$sketch"
  echo "compiled ${sketch##*/}"
done
