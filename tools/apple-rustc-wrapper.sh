#!/usr/bin/env bash
# Cargo's host proc macros must not inherit the macOS target deployment setting.
set -euo pipefail
previous=
for arg in "$@"; do
  if [ "$previous" = "--target" ]; then
    case "$arg" in
      aarch64-apple-darwin|x86_64-apple-darwin) export MACOSX_DEPLOYMENT_TARGET=13.0 ;;
    esac
    break
  fi
  previous="$arg"
done
exec "$@"
