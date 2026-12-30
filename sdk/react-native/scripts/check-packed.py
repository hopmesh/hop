#!/usr/bin/env python3
"""Check the contents of a packed React Native npm artifact."""

import hashlib
import json
import re
import sys
import tarfile
from pathlib import Path, PurePosixPath

LIMIT = 80_000_000
MAX_EXPANDED = 2_000_000_000
MAX_METADATA = 8_000_000
ABIS = ("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
SLICES = ("ios-arm64", "ios-arm64_x86_64-simulator")
NATIVE_FILES = {
    "android/build.gradle", "android/consumer-rules.pro", "android/src/main/AndroidManifest.xml",
    "android/src/main/java/sh/hopme/reactnative/HopMeshModule.kt",
    "android/src/main/java/sh/hopme/reactnative/HopMeshPackage.kt", "ios/HopMesh.swift", "ios/HopMesh.m",
}
ROOT_FILES = {"package.json", "vendor.json", "README.md", "LICENSE.md", "THIRD-PARTY-NOTICES.md", "HopMesh.podspec", "react-native.config.js"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(archive, member):
    result = hashlib.sha256()
    with archive.extractfile(member) as source:
        while chunk := source.read(1024 * 1024):
            result.update(chunk)
    return result.hexdigest()


def metadata(archive, members, name):
    require(name in members, f"missing {name}")
    item = members[name]
    require(item.size <= MAX_METADATA, f"metadata too large: {name}")
    return json.load(archive.extractfile(item))


def check(path):
    path = Path(path)
    require(path.is_file() and not path.is_symlink(), "archive must be a regular file")
    require(path.stat().st_size < LIMIT, f"archive must be smaller than {LIMIT} bytes")
    with tarfile.open(path, "r:gz") as archive:
        members = {}
        expanded = 0
        for item in archive:
            name = item.name.rstrip("/")
            pure = PurePosixPath(name)
            require(name and not pure.is_absolute() and str(pure) == name and ".." not in pure.parts, f"unsafe archive path: {name}")
            require(pure.parts[0] == "package", f"unexpected archive root: {name}")
            require(item.isdir() or item.isfile(), f"archive links and special files are not allowed: {name}")
            if item.isdir():
                continue
            require(len(pure.parts) > 1, f"invalid archive member: {name}")
            relative = "/".join(pure.parts[1:])
            require(relative not in members, f"duplicate archive member: {relative}")
            expanded += item.size
            require(expanded <= MAX_EXPANDED, "archive expanded size exceeds limit")
            members[relative] = item

        package = metadata(archive, members, "package.json")
        record = metadata(archive, members, "vendor.json")
        require(record.get("schema") == 1 and record.get("version") == package.get("version"), "vendor record schema or version differs")
        expected = {}
        for platform in ("ios", "android"):
            entry = record.get("platforms", {}).get(platform)
            require(isinstance(entry, dict) and entry.get("mode") in ("tree", "bundle"), f"invalid {platform} staging mode")
            files = entry.get("files")
            require(isinstance(files, dict) and files, f"missing {platform} vendor inventory")
            for name, value in files.items():
                pure = PurePosixPath(name)
                require(str(pure) == name and ".." not in pure.parts and name.startswith(platform + "/vendor/"), f"invalid vendor path: {name}")
                if platform == "ios":
                    allowed = (
                        re.fullmatch(r"ios/vendor/Sources/.+\.swift", name)
                        or re.fullmatch(r"ios/vendor/libhop\.xcframework/(?:Info\.plist|LICENSE\.md|THIRD-PARTY-NOTICES\.md|(?:ios-arm64|ios-arm64_x86_64-simulator)/(?:libhop\.a|Headers/(?:hop\.h|module\.modulemap)))", name)
                        or entry["mode"] == "bundle" and re.fullmatch(r"ios/vendor/signed-native/(?:native-artifacts\.json(?:\.sig)?|Info\.plist)", name)
                    )
                else:
                    allowed = (
                        re.fullmatch(r"android/vendor/kotlin/.+\.kt", name)
                        or re.fullmatch(r"android/vendor/jniLibs/(?:arm64-v8a|armeabi-v7a|x86|x86_64)/libhop\.so", name)
                        or entry["mode"] == "bundle" and re.fullmatch(r"android/vendor/signed-native/native-artifacts\.json(?:\.sig)?", name)
                    )
                require(allowed, f"disallowed vendor file: {name}")
                require(name not in expected and isinstance(value, str) and re.fullmatch(r"[a-f0-9]{64}", value), f"invalid vendor hash: {name}")
                expected[name] = value
        actual = {name for name in members if name.startswith(("ios/vendor/", "android/vendor/"))}
        require(actual == set(expected), f"vendor inventory differs: missing={sorted(set(expected) - actual)} extra={sorted(actual - set(expected))}")
        for name, value in expected.items():
            require(digest(archive, members[name]) == value, f"vendor hash differs: {name}")
        notice = "THIRD-PARTY-NOTICES.md"
        require(notice in members and digest(archive, members[notice]) == record.get("noticesSha256"), "root notices hash differs")

        mandatory = {
            *(f"ios/vendor/Sources/{source}" for source in ("Hop/Hop.swift", "Hop/Runtime.swift", "Hop/Services.swift", "HopContract/Bearers.swift", "HopBearerBle/BleBearer.swift", "HopBearerLan/LanBearer.swift", "HopBearerMeshtastic/MeshtasticBearer.swift")),
            *(f"android/vendor/kotlin/sh/hopme/{source}" for source in ("Hop.kt", "Bearers.kt", "Requests.kt", "Transport.kt", "bearers/ble/BleBearer.kt", "bearers/lan/LanBearer.kt", "bearers/meshtastic/MeshtasticBearer.kt")),
            *(f"android/vendor/jniLibs/{abi}/libhop.so" for abi in ABIS),
            *(f"ios/vendor/libhop.xcframework/{slice_id}/{file}" for slice_id in SLICES for file in ("libhop.a", "Headers/hop.h", "Headers/module.modulemap")),
            *(f"ios/vendor/libhop.xcframework/{file}" for file in ("Info.plist", "LICENSE.md", "THIRD-PARTY-NOTICES.md")),
        }
        require(mandatory <= actual, f"required native files missing: {sorted(mandatory - actual)}")
        for name in mandatory:
            require(members[name].size > 0, f"empty native file: {name}")
        for name in members:
            if name in expected or name in ROOT_FILES or name in NATIVE_FILES:
                continue
            if name.startswith("src/") and name.endswith((".ts", ".tsx")):
                continue
            if name.startswith("lib/") and name.endswith((".js", ".d.ts", ".js.map", ".d.ts.map")):
                continue
            raise ValueError(f"unlisted package file: {name}")
        require(NATIVE_FILES <= members.keys(), f"native bridge files missing: {sorted(NATIVE_FILES - members.keys())}")
    print(f"packed native inventory verified: {path.stat().st_size} bytes")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: check-packed.py <package.tgz>")
    try:
        check(sys.argv[1])
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError, json.JSONDecodeError) as error:
        raise SystemExit(f"packed native package rejected: {error}") from error
