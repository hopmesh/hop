#!/usr/bin/env python3
"""Set the coordinated release version in the repository's package manifests."""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
# pub.dev's validator warns when the changelog does not name the version being published, and
# `dart pub publish --dry-run` exits non-zero on a warning. That stopped the v0.0.4 release build.
DART_CHANGELOG = "sdk/flutter/CHANGELOG.md"
STRICT_VERSION = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
# Each entry names a release-owned literal, not incidental example versions in prose.
TARGETS = {
    "Cargo.toml": [(rf'(?m)^(version = ")({VERSION})(")', 1),
                   (rf'(?m)^(hop-(?:core|endpoint-core|store-sqlite|store-firestore) = \{{[^\n]*?version = ")({VERSION})(")', 4)],
    "sdk/node/package.json": [(rf'(?m)^(\s*"version": ")({VERSION})(")', 1)],
    "sdk/react-native/package.json": [(rf'(?m)^(\s*"version": ")({VERSION})(")', 1)],
    "sdk/python/pyproject.toml": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "sdk/ruby/hop-endpoint.gemspec": [(rf'(?m)^(\s*spec\.version\s*=\s*")({VERSION})(")', 1)],
    "sdk/crystal/shard.yml": [(rf'(?m)^(version:\s*)({VERSION})(\s*)$', 1)],
    "sdk/elixir/mix.exs": [(rf'(?m)^(\s*version:\s*")({VERSION})(")', 1)],
    "sdk/flutter/pubspec.yaml": [(rf'(?m)^(version:\s*)({VERSION})(\s*)$', 1)],
    "sdk/embedded/library.json": [(rf'(?m)^(\s*"version": ")({VERSION})(")', 1)],
    "sdk/android/build.gradle.kts": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "sdk/compose/build.gradle.kts": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "bearers/android/build.gradle.kts": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "bearers/android/gradle.properties": [(rf'(?m)^(hopSdkVersion=)({VERSION})(\s*)$', 1)],
    "sdk/elixir/native/hop_endpoint/Cargo.toml": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "tools/copybara/elixir-native-Cargo.toml": [(rf'(?m)^(version\s*=\s*")({VERSION})(")', 1)],
    "services/hop-endpoint/Cargo.toml": [(rf'(?m)^(hop-gateway\s*=\s*\{{[^\n]*version\s*=\s*")({VERSION})(")', 1)],
    "tools/copybara/copy.bara.sky": [(rf'(?m)^(version = ")({VERSION})(")', 1),
                                    (rf'(?m)^(hop-(?:core|endpoint-core|store-sqlite|store-firestore) = \{{ version = ")({VERSION})(")', 4)],
    # The SwiftPM binary target, the Apple README and the local installer name the release whose
    # archive they fetch, and tools/package-export-smoke.py refuses an export whose manifest names
    # another version. Only the version moves here. The checksum beside the URL belongs to a
    # published archive: the release rail writes the tagged manifest from the signed bundle
    # (tools/release/publish.py), and the value in this file is measured again after the release.
    "sdk/apple/Package.swift": [(rf'(releases/download/v)({VERSION})(/libhop\.xcframework\.zip")', 1)],
    "sdk/apple/README.md": [(rf'(hop-sdk-apple\.git", from: ")({VERSION})(")', 1),
                            (rf'(`v)({VERSION})(/libhop\.xcframework\.zip`)', 1),
                            (rf'(install-local-xcframework\.py --version v)({VERSION})(`)', 1)],
    "sdk/apple/install-local-xcframework.py": [
        (rf'(?m)^(\s*parser\.add_argument\("--version", default="v)({VERSION})("\))', 1)],
    # The quickstart on the site tells a new user which crate version to depend on.
    "apps/web/site/src/pages/docs/quickstart.astro": [(rf'(?m)^(hop-mesh-core = ")({VERSION})(")', 1)],
}
LOCK_REQUIRED = {
    "Cargo.lock": {"hop", "hop-core", "hop-endpoint", "hop-endpoint-core", "hop-example-origin",
                   "hop-gateway", "hop-relayd", "hop-sim", "hop-store-firestore", "hop-store-sqlite",
                   "hop-telemetryd", "hop-wasm"},
    "core/hop-core/Cargo.lock": {"hop-mesh-core"},
    "core/hop-wasm/Cargo.lock": {"hop-wasm"},
    "core/stores/hop-store-firestore/Cargo.lock": {"hop-mesh-store-firestore"},
    "core/stores/hop-store-sqlite/Cargo.lock": {"hop-mesh-store-sqlite"},
    "fuzz/Cargo.lock": {"hop", "hop-core", "hop-endpoint-core", "hop-store-sqlite"},
    "sdk/elixir/native/hop_endpoint/Cargo.lock": {"hop", "hop-core", "hop-endpoint-core", "hop-store-sqlite", "hop_endpoint"},
    "tools/copybara/elixir-native-Cargo.lock": {"hop", "hop-core", "hop-endpoint-core", "hop-store-sqlite", "hop_endpoint"},
}
LOCKS = tuple(LOCK_REQUIRED)


def replacements(root, version):
    if not STRICT_VERSION.fullmatch(version):
        raise ValueError("version must be a bare X.Y.Z without leading zeroes")
    pending = {}
    for filename, rules in TARGETS.items():
        path = root / filename
        content = path.read_text(encoding="utf-8")
        for pattern, expected in rules:
            content, count = re.subn(pattern, lambda m: m.group(1) + version + m.group(3), content)
            if count != expected:
                raise ValueError(f"{filename}: expected {expected} version literal(s), found {count}")
        pending[path] = content
    # Older installer versions contain a default literal. Newer builds derive it from Go module
    # metadata, in which case there is no literal to update.
    installer = root / "sdk/go/cmd/hop-install/main.go"
    content = installer.read_text(encoding="utf-8")
    content, count = re.subn(rf'(?m)^(\s*currentVersion\s*=\s*"v)({VERSION})(")',
                             lambda m: m.group(1) + version + m.group(3), content)
    if count > 1:
        raise ValueError("installer: multiple currentVersion declarations")
    pending[installer] = content

    for filename in LOCKS:
        path = root / filename
        content = path.read_text(encoding="utf-8")
        seen = set()
        def update_package(match):
            block = match.group(0)
            name = re.search(r'(?m)^name = "([^"]+)"$', block)
            local = name and (name.group(1) == "hop" or name.group(1).startswith("hop-")
                              or name.group(1) == "hop_endpoint") and name.group(1) != "hop-fuzz"
            if local and not re.search(r"(?m)^source =", block):
                if name.group(1) in seen:
                    raise ValueError(f"{filename}: duplicate local package {name.group(1)}")
                seen.add(name.group(1))
                block, count = re.subn(rf'(?m)^(version = ")({VERSION})(")$',
                                       lambda m: m.group(1) + version + m.group(3), block)
                if count != 1:
                    raise ValueError(f"{filename}: malformed local package version")
            return block
        pending[path] = re.sub(r'(?ms)^\[\[package\]\]\n.*?(?=^\[\[package\]\]|\Z)',
                               update_package, content)
        if missing := LOCK_REQUIRED[filename] - seen:
            raise ValueError(f"{filename}: missing local packages {sorted(missing)}")

    for filename in ("sdk/node/package-lock.json", "sdk/react-native/package-lock.json"):
        path = root / filename
        content = path.read_text(encoding="utf-8")
        content, count = re.subn(rf'(?m)^(\s*"version": ")({VERSION})(")',
                                 lambda m: m.group(1) + version + m.group(3), content, count=2)
        if count != 2:
            raise ValueError(f"{filename}: expected two root version literals")
        pending[path] = content

    # A version change and its Dart changelog entry cannot be separated: the new section goes above
    # the newest existing one, and a version that already has a section is left alone.
    path = root / DART_CHANGELOG
    content = path.read_text(encoding="utf-8")
    if not re.search(rf"(?m)^## {re.escape(version)}$", content):
        newest = re.search(r"(?m)^## ", content)
        if newest is None:
            raise ValueError(f"{DART_CHANGELOG}: no release section to insert before")
        entry = (f"## {version}\n\n"
                 f"Release notes: https://github.com/hopmesh/hop/releases/tag/v{version}\n\n")
        content = content[:newest.start()] + entry + content[newest.start():]
    pending[path] = content
    return pending


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not STRICT_VERSION.fullmatch(args.version):
        parser.error("version must be a bare X.Y.Z without leading zeroes")
    pending = replacements(ROOT, args.version)
    changed = False
    for path, content in pending.items():
        if path.read_text(encoding="utf-8") != content:
            changed = True
            print(path.relative_to(ROOT))
            if not args.dry_run:
                path.write_text(content, encoding="utf-8")
    if changed:
        # The generated wasm glue in sim/pkg is named after the crate version, so it is stale after
        # every version change. It is build output, not a literal this script can rewrite.
        print("set-version: next, run sim/build-wasm.sh and commit sim/pkg "
              "(sim/check-pkg-fresh.sh fails in CI until you do)", file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"set-version: {error}") from error
