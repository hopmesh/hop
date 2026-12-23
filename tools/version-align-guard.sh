#!/usr/bin/env bash
# version-align-guard.sh: every published package tracks the SAME major.minor as the protocol version.
# The Rust workspace version in the root Cargo.toml ([workspace.package]) is the single ANCHOR. PATCH may
# differ per package (a binding-only or docs-only fix ships for one SDK without rev'ing the rest), but a
# MAJOR or MINOR bump is a coordinated, all-packages event, so a wire/protocol change never leaves an SDK
# advertising an older contract. This guard fails CI if any SDK's DECLARED version drifts in major or
# minor from the anchor.
#
# Packages with no in-tree version, such as SwiftPM and Go, are versioned by the release tag.
# Use --exact to require all declared versions to match the complete workspace version.
set -uo pipefail
exact=false
case "${1:-}" in
  "") ;;
  --exact) exact=true ;;
  --dry-run) ;;
  *) echo "usage: $0 [--exact|--dry-run]" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then
  echo "usage: $0 [--exact|--dry-run]" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

# ver_in FILE REGEX -> the first x.y.z on the first line matching REGEX (empty if the file or match is
# absent, which the caller treats as "tag-versioned, skip").
ver_in() {
  local file="$1" pat="$2"
  [ -f "$file" ] || { echo ""; return; }
  grep -m1 -E "$pat" "$file" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

anchor="$(ver_in Cargo.toml '^version = ')"
if [ -z "$anchor" ]; then
  echo "version-align-guard: MISSING could not read the anchor version from Cargo.toml [workspace.package]" >&2
  exit 1
fi
anchor_mm="${anchor%.*}"

# Exact mode uses the writer's own inventory, including every dependency pin and lock record. A
# missing or malformed declaration is an error, not a tag-versioned package.
if $exact; then
  python3 - "$ROOT" "$anchor" <<'PY' || exit 1
import importlib.util
import sys
from pathlib import Path
root, version = Path(sys.argv[1]), sys.argv[2]
spec = importlib.util.spec_from_file_location("set_version", root / "tools/release/set-version.py")
writer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(writer)
try:
    desired = writer.replacements(root, version)
    drift = [str(path.relative_to(root)) for path, value in desired.items()
             if path.read_text(encoding="utf-8") != value]
    if drift:
        raise ValueError("version drift: " + ", ".join(drift))
except (OSError, ValueError) as error:
    raise SystemExit(f"version-align-guard: FAIL {error}") from error
PY
fi

fail=0
check() {  # LABEL VERSION
  local label="$1" v="$2"
  [ -z "$v" ] && return 0   # no in-tree version -> tag-versioned, checked by the release workflow
  local mm="${v%.*}"
  if $exact && [ "$v" != "$anchor" ]; then
    echo "version-align-guard: DRIFT $label is $v (anchor is $anchor)" >&2
    fail=1
  elif [ "$mm" != "$anchor_mm" ]; then
    echo "version-align-guard: DRIFT $label is $v (major.minor $mm, anchor is $anchor_mm) - a major/minor bump must move every package together" >&2
    fail=1
  fi
}

check "sdk/node (package.json)"     "$(ver_in sdk/node/package.json '"version"')"
check "sdk/react-native (package.json)" "$(ver_in sdk/react-native/package.json '"version"')"
check "sdk/python (pyproject.toml)" "$(ver_in sdk/python/pyproject.toml '^version *=')"
check "sdk/ruby (gemspec)"          "$(ver_in sdk/ruby/hop-endpoint.gemspec 'spec\.version')"
check "sdk/crystal (shard.yml)"     "$(ver_in sdk/crystal/shard.yml '^version:')"
check "sdk/elixir (mix.exs)"        "$(ver_in sdk/elixir/mix.exs 'version:')"
check "sdk/flutter (pubspec.yaml)"  "$(ver_in sdk/flutter/pubspec.yaml '^version:')"
# Both silently stayed on 0.0.1 through the 0.0.2 bump and were the last two components unable to
# publish. Note what this guard can and cannot do about that: it compares MAJOR.MINOR only and
# deliberately allows patch drift, so it would NOT have caught 0.0.1 against a 0.0.2 anchor. The fix
# for that case is in tools/release/plan.py, which now resolves these two from the same files their
# release workflows assert against instead of from the anchor. They are listed here for the drift the
# guard does catch: a major or minor that wanders off the anchor.
check "sdk/embedded (library.json)" "$(ver_in sdk/embedded/library.json '"version"')"
check "sdk/android (build.gradle.kts)" "$(ver_in sdk/android/build.gradle.kts '^version *=')"
check "sdk/compose (build.gradle.kts)" "$(ver_in sdk/compose/build.gradle.kts '^version *=')"
# The release-consumable Go installer carries a default tag because `go run ...@VERSION` must select
# the exact matching native manifest and artifact. Keep its embedded default on the protocol line.
check "sdk/go installer (cmd/hop-install)" \
  "$(ver_in sdk/go/cmd/hop-install/main.go 'currentVersion *=')"
# The Copybara Rust-mirror preamble bakes the anchor version into each standalone mirror's [workspace.
# package] (tools/copybara/copy.bara.sky WORKSPACE_PREAMBLE), so the crate mirrors publish at that
# version. Guard it against the anchor so a bump can't silently leave the mirrors a version behind.
check "copybara mirror preamble (copy.bara.sky)" "$(ver_in tools/copybara/copy.bara.sky '^version = ')"
# The Elixir mirror builds its vendored Rustler crates in a package-local workspace. Keep that
# workspace version on the same protocol line as the package and Rust mirrors.
check "copybara Elixir native workspace (elixir-native-Cargo.toml)" \
  "$(ver_in tools/copybara/elixir-native-Cargo.toml '^version = ')"
check "sdk/elixir native package (Cargo.toml)" \
  "$(ver_in sdk/elixir/native/hop_endpoint/Cargo.toml '^version = ')"

check "bearers/android (build.gradle.kts)" "$(ver_in bearers/android/build.gradle.kts '^version *=')"

# pub.dev's validator warns when the Dart changelog does not name the version in pubspec.yaml, and
# `dart pub publish --dry-run` exits non-zero on a warning, which stopped the v0.0.4 release build.
# tools/release/set-version.py writes the section; this catches a hand edit of either file.
# The writer reads the changelog with universal newlines, so a file saved with CRLF endings names the
# version for it. Read the file the same way here, or the two disagree about the same heading.
flutter_version="$(ver_in sdk/flutter/pubspec.yaml '^version:')"
flutter_changelog="$(tr -d '\r' 2>/dev/null < sdk/flutter/CHANGELOG.md)"
if [ -n "$flutter_version" ] && ! grep -qxF "## $flutter_version" <<<"$flutter_changelog"; then
  echo "version-align-guard: MISSING sdk/flutter/CHANGELOG.md has no '## $flutter_version' section, so pub.dev's validator would stop the release build (run tools/release/set-version.py $flutter_version)" >&2
  fail=1
fi

# EXACT-MATCH check, not an anchor check. The Android bearers publish POMs that name `sh.hop:hop` as a
# runtime dependency, and the coordinate they name has to be a version that actually exists on Maven
# Central. Because the mirror build cannot read sdk/android (it is outside the exported subtree), that
# version is declared separately in bearers/android/gradle.properties, which is exactly the kind of
# second copy that drifts. Patch drift is FINE between components here but FATAL between these two: the
# bearers are 0.0.2 while the SDK is 0.0.4, so an anchor-style major.minor check would happily pass a
# POM pointing at a version nobody ever published.
sdk_android="$(ver_in sdk/android/build.gradle.kts '^version *=')"
bearer_sdk_dep="$(ver_in bearers/android/gradle.properties '^hopSdkVersion *=')"
if [ -n "$sdk_android" ] && [ -n "$bearer_sdk_dep" ] && [ "$sdk_android" != "$bearer_sdk_dep" ]; then
  echo "version-align-guard: DRIFT bearers/android hopSdkVersion is $bearer_sdk_dep but sdk/android declares $sdk_android - every published bearer POM would depend on sh.hop:hop:$bearer_sdk_dep" >&2
  fail=1
fi
if [ -n "$sdk_android" ] && [ -z "$bearer_sdk_dep" ]; then
  echo "version-align-guard: MISSING bearers/android/gradle.properties declares no hopSdkVersion, so the published bearer POMs would name no SDK version" >&2
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo "version-align-guard: FAIL (a declared version drifted from the anchor $anchor)" >&2
  exit 1
fi
if $exact; then
  echo "version-align-guard: OK (every declared version matches $anchor)"
else
  echo "version-align-guard: OK (every declared SDK version tracks the anchor major.minor $anchor_mm; patch may differ)"
fi
