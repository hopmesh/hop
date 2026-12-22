#!/usr/bin/env python3
"""Set the coordinated release version in the repository's package manifests."""
import argparse
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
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
}
LOCKS = (
    "Cargo.lock", "core/hop-core/Cargo.lock", "core/hop-wasm/Cargo.lock",
    "core/stores/hop-store-firestore/Cargo.lock", "core/stores/hop-store-sqlite/Cargo.lock",
    "fuzz/Cargo.lock", "sdk/elixir/native/hop_endpoint/Cargo.lock",
    "tools/copybara/elixir-native-Cargo.lock",
)


def replacements(root, version):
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
        def update_package(match):
            block = match.group(0)
            name = re.search(r'(?m)^name = "([^"]+)"$', block)
            if name and (name.group(1) == "hop" or name.group(1).startswith("hop-")
                         or name.group(1) == "hop_endpoint") and not re.search(r"(?m)^source =", block):
                block, count = re.subn(rf'(?m)^(version = ")({VERSION})(")$',
                                       lambda m: m.group(1) + version + m.group(3), block)
                if count != 1:
                    raise ValueError(f"{filename}: malformed local package version")
            return block
        pending[path] = re.sub(r'(?ms)^\[\[package\]\]\n.*?(?=^\[\[package\]\]|\Z)',
                               update_package, content)

    for filename in ("sdk/node/package-lock.json", "sdk/react-native/package-lock.json"):
        path = root / filename
        content = path.read_text(encoding="utf-8")
        content, count = re.subn(rf'(?m)^(\s*"version": ")({VERSION})(")',
                                 lambda m: m.group(1) + version + m.group(3), content, count=2)
        if count != 2:
            raise ValueError(f"{filename}: expected two root version literals")
        pending[path] = content
    return pending


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not re.fullmatch(VERSION, args.version):
        parser.error("version must be a bare X.Y.Z")
    pending = replacements(ROOT, args.version)
    for path, content in pending.items():
        if path.read_text(encoding="utf-8") != content:
            print(path.relative_to(ROOT))
            if not args.dry_run:
                path.write_text(content, encoding="utf-8")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"set-version: {error}") from error
