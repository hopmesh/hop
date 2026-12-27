#!/usr/bin/env bash
# Validate the generated Apple FFI against the checked-out Rust inputs.
set -euo pipefail
cd "$(dirname "$0")/.."

stamp=drivers/apple/HopDriver/Frameworks/HopFFI.xcframework/.source-stamp
bindings=drivers/apple/HopDriver/Sources/HopFFIBindings/hop.swift
fingerprint() {
  git ls-files -z --cached --others --exclude-standard -- Cargo.toml Cargo.lock .cargo core tools/build-xcframework.sh tools/apple-rustc-wrapper.sh |
    xargs -0 shasum -a 256 | shasum -a 256 | cut -d ' ' -f 1
}

if [ "${1:-}" = "--write" ]; then
  fingerprint > "$stamp"
elif [ ! -f "$stamp" ] || [ ! -f "$bindings" ] || [ "$(cat "$stamp")" != "$(fingerprint)" ]; then
  echo 'error: HopFFI artifacts are missing or stale. Run tools/build-xcframework.sh.' >&2
  exit 1
fi
