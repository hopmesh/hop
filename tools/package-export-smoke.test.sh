#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$root" <<'PY'
import argparse
import copy
import importlib.util
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import types
import sys
import zipfile

root = pathlib.Path(sys.argv[1])


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


exports = load("package_exports", root / "tools/package-export-smoke.py")
native = load("native_artifacts", root / "tools/native-artifacts.py")


def rejected(call, label):
    try:
        call()
    except (exports.ExportError, native.ArtifactError, OSError, ValueError):
        return
    raise AssertionError(f"expected rejection: {label}")


components = exports.load_components(root)
# The live mirror set: the three SDK mirrors that survived the 2026-08 retirement, plus hop-sdk-iyi.
# Asserted by NAME, not by count: a bare integer said nothing about WHICH components,
# so swapping one for another would have passed. These three exist because their package
# manager cannot resolve a library from a subdirectory (SwiftPM needs Package.swift at a
# repo root; shards has no subdirectory resolver at all) or because the import path is
# materially worse without one (Go subdirectory modules force sdk/go/v1.2.3 tags).
assert sorted(components) == [
    "hop-sdk-apple",
    "hop-sdk-crystal",
    "hop-sdk-go",
    "hop-sdk-iyi",
], sorted(components)
exports.check_copybara_contract(root, components)
with tempfile.TemporaryDirectory(prefix="hop-package-export-test-") as temporary:
    temporary = pathlib.Path(temporary)
    output = temporary / "exports"
    output.mkdir()
    for component in components:
        tree = exports.expected_export_tree(root, component, components)
        destination = output / component
        exports.write_export(tree, destination)
        assert "CLAUDE.md" not in tree
        assert (destination / ".github/release-provenance.py").is_file()
        assert (destination / ".github/package-export-smoke.py").is_file()
        if component in exports.RUST_MIRRORS and ".github/workflows/release.yml" in tree:
            assert (destination / "Cargo.lock").is_file()

    go = output / "hop-sdk-go"
    assert not (go / "install-libhop.py").exists()
    assert (go / "hop.h").read_bytes() == (root / "sdk/hop.h").read_bytes()
    assert (go / "go.mod").read_text().startswith("module github.com/hopmesh/hop-sdk-go\n")
    assert (go / "cmd/hop-install/main.go").is_file()
    assert (go / "cmd/hop-install/native-artifacts-public.pem").read_bytes() == (root / "tools/native-artifacts-public.pem").read_bytes()
    go_source = (go / "hop.go").read_text()
    assert "#cgo pkg-config: hop\n" in go_source
    assert "${SRCDIR}/.." not in go_source
    assert "${SRCDIR}/native/lib" not in go_source

    go_checkout = temporary / "go-checkout"
    (go_checkout / ".git/objects").mkdir(parents=True)
    (go_checkout / ".hg/store").mkdir(parents=True)
    (go_checkout / ".svn").mkdir()
    (go_checkout / ".build").mkdir()
    (go_checkout / "target/release").mkdir(parents=True)
    (go_checkout / "native/lib").mkdir(parents=True)
    (go_checkout / "go.mod").write_text("module example.invalid/checkout\n")
    (go_checkout / "hop.go").write_text("package hop\n")
    for metadata in (
        ".git/config",
        ".git/objects/fixture",
        ".hg/store/fixture",
        ".svn/entries",
        ".build/cache",
        "target/release/libhop.a",
        "native/lib/libhop.dylib",
    ):
        (go_checkout / metadata).write_text("excluded\n")
    _, checkout_zip, checkout_prefix = exports.build_go_proxy(go_checkout, temporary / "go-work", "v0.0.1")
    with zipfile.ZipFile(checkout_zip) as source:
        checkout_names = set(source.namelist())
    assert checkout_prefix + "go.mod" in checkout_names
    assert checkout_prefix + "hop.go" in checkout_names
    assert not any(
        marker in name
        for name in checkout_names
        for marker in ("/.git/", "/.hg/", "/.svn/", "/.build/", "/target/", "/native/lib/")
    )
    outside_go_file = temporary / "outside.go"
    outside_go_file.write_text("package outside\n")
    (go_checkout / "escape.go").symlink_to(outside_go_file)
    rejected(
        lambda: exports.build_go_proxy(go_checkout, temporary / "go-forbidden-work", "v0.0.1"),
        "Go module symlink",
    )

    # The assertions that ran against the REAL hop-sdk-elixir export are gone with that mirror
    # (2026-08 retirement). The synthetic fixtures below are KEPT deliberately: they pin
    # elixir_declared_cargo_manifests' rejection of traversing, absolute and symlinked Cargo paths,
    # which is a path-safety property of the parser itself and does not need a live export to hold.

    def cargo_path_fixture(name, raw, create_crate=True):
        fixture = temporary / name
        native = fixture / "native"
        crate = native / "vendor/dep"
        if create_crate:
            crate.mkdir(parents=True)
            (crate / "Cargo.toml").write_text('[package]\nname = "dep"\nversion = "0.0.1"\n')
        else:
            native.mkdir(parents=True)
        (native / "Cargo.toml").write_text(
            '[workspace]\nresolver = "2"\nmembers = []\n\n[workspace.dependencies]\n'
            f"dep = {{ path = {json.dumps(raw)} }}\n"
        )
        return fixture

    valid_cargo = cargo_path_fixture("valid-cargo-path", "vendor/dep")
    assert (valid_cargo / "native/vendor/dep/Cargo.toml").resolve() in exports.elixir_declared_cargo_manifests(valid_cargo)

    outside_crate = temporary / "outside-crate"
    outside_crate.mkdir()
    (outside_crate / "Cargo.toml").write_text('[package]\nname = "outside"\nversion = "0.0.1"\n')
    rejected(
        lambda: exports.elixir_declared_cargo_manifests(cargo_path_fixture("parent-cargo-path", "../outside")),
        "Elixir parent path",
    )
    rejected(
        lambda: exports.elixir_declared_cargo_manifests(cargo_path_fixture("absolute-cargo-path", str(outside_crate))),
        "Elixir absolute path",
    )
    rejected(
        lambda: exports.elixir_declared_cargo_manifests(cargo_path_fixture("windows-cargo-path", "C:/outside")),
        "Elixir Windows absolute path",
    )
    for index, raw in enumerate(("./vendor/dep", "vendor//dep", "vendor/../vendor/dep", "vendor\\dep")):
        rejected(
            lambda raw=raw, index=index: exports.elixir_declared_cargo_manifests(
                cargo_path_fixture(f"nonnormal-cargo-path-{index}", raw)
            ),
            f"Elixir non-normalized path {raw}",
        )
    rejected(
        lambda: exports.elixir_declared_cargo_manifests(
            cargo_path_fixture("missing-cargo-path", "vendor/missing", create_crate=False)
        ),
        "Elixir missing vendor crate",
    )
    symlink_cargo = cargo_path_fixture("symlink-cargo-path", "vendor/dep", create_crate=False)
    (symlink_cargo / "native/vendor").mkdir()
    (symlink_cargo / "native/vendor/dep").symlink_to(outside_crate, target_is_directory=True)
    rejected(
        lambda: exports.elixir_declared_cargo_manifests(symlink_cargo),
        "Elixir symlink escape",
    )

    apple = output / "hop-sdk-apple"
    assert os.access(apple / "install-local-xcframework.py", os.X_OK)
    assert os.access(apple / "with-local-framework.sh", os.X_OK)
    apple_manifest = (apple / "Package.swift").read_text()
    # Pin the URL to the ANCHOR version rather than a literal. Hardcoding v0.0.1 here meant a version
    # bump left the published manifest pointing at the previous release's asset and the test still
    # passed, which is half of why the Apple release stayed broken across two wire versions.
    _anchor_version = exports.workspace_version(root)
    assert (
        f"releases/download/v{_anchor_version}/libhop.xcframework.zip" in apple_manifest
    ), f"Apple manifest does not point at the v{_anchor_version} asset"
    assert '.binaryTarget(name: "CHop", path:' not in apple_manifest
    assert (apple / "Package.local.swift").is_file()

    # REL-008: validate_apple must parse release tag dynamically and succeed on Package.swift containing v0.0.3
    v003_url = "https://github.com/hopmesh/hop-sdk-apple/releases/download/v0.0.3/libhop.xcframework.zip"
    assert exports.apple_release_tag(v003_url) == "v0.0.3"
    rejected(
        lambda: exports.apple_release_tag("https://github.com/hopmesh/hop-sdk-apple/releases/latest/libhop.xcframework.zip"),
        "invalid release url",
    )
    rejected(
        lambda: exports.apple_release_tag("https://example.com/libhop.xcframework.zip"),
        "non-github release url",
    )

    apple_work = temporary / "apple-validate-work"
    apple_work.mkdir()
    apple_export = temporary / "apple-export-v003"
    apple_export.mkdir()
    (apple_export / "Package.swift").write_text(
        '// swift-tools-version:5.9\nimport PackageDescription\n'
        'let package = Package(name: "Hop", targets: [.binaryTarget(name: "CHop", url: "'
        + v003_url
        + '", checksum: "79f63ccb805b6bb407beaa98d35488e58c0245479aa58d41827309e836311571")])\n'
    )
    (apple_export / "Package.local.swift").write_text("// local swift\n")
    (apple_export / "Sources/Hop").mkdir(parents=True)
    # The fixture pins whatever level sdk/hop.h declares, read at test time, so this file never carries
    # a literal ABI declaration for tools/codegen/check-abi-version.sh to classify.
    abi_level = re.search(r"#define HOP_ABI_VERSION (\d+)", (root / "sdk/hop.h").read_text()).group(1)
    (apple_export / "Sources/Hop/Hop.swift").write_text(f"let expectedABIVersion: UInt32 = {abi_level}\n")
    (apple_export / "native").mkdir()
    (apple_export / "native/native-artifacts.py").write_text("#!/usr/bin/env python3\n")
    (apple_export / "native/native-artifacts-public.pem").write_text("PEM\n")
    (apple_export / "Frameworks/libhop.xcframework").mkdir(parents=True)

    fake_archive = apple_work / "libhop.xcframework.zip"
    apple_slices = ("ios-arm64", "ios-arm64_x86_64-simulator", "macos-arm64_x86_64")
    with zipfile.ZipFile(fake_archive, "w") as zf:
        zf.writestr("libhop.xcframework/Info.plist", "plist")
        zf.writestr("libhop.xcframework/architecture-manifest.json", "manifest")
        zf.writestr("libhop.xcframework/THIRD-PARTY-NOTICES.md", "notices")
        zf.writestr("libhop.xcframework/LICENSE.md", "license")
        for sl in apple_slices:
            zf.writestr(f"libhop.xcframework/{sl}/Headers/hop.h", f"#define HOP_ABI_VERSION {abi_level}\n")
            zf.writestr(f"libhop.xcframework/{sl}/Headers/module.modulemap", "module CHop { header \"hop.h\" }\n")
            zf.writestr(f"libhop.xcframework/{sl}/libhop.a", "archive")

    fake_checksum = "0123456789abcdef" * 4
    commands_run = []
    original_run = exports.run
    def mock_run_with_checksum(cmd, *args, **kwargs):
        commands_run.append(list(cmd))
        if cmd[:3] == ["swift", "package", "compute-checksum"]:
            return fake_checksum
        if cmd[:3] == ["swift", "package", "dump-package"]:
            return json.dumps({
                "targets": [
                    {
                        "name": "CHop",
                        "url": v003_url,
                        "checksum": fake_checksum,
                    }
                ]
            })
        return ""

    class FakeAppleHelper:
        @staticmethod
        def verify_release(manifest_path, signature, pem, directory, artifact_type):
            return {"release": "v0.0.3"}
        @staticmethod
        def select_artifact(manifest_value, artifact_type):
            return {
                "filename": fake_archive.name,
                "archive": {
                    "files": [
                        {"path": "libhop.xcframework/Info.plist"},
                        {"path": "libhop.xcframework/architecture-manifest.json"},
                        {"path": "libhop.xcframework/THIRD-PARTY-NOTICES.md"},
                        {"path": "libhop.xcframework/LICENSE.md"},
                    ] + [
                        {"path": f"libhop.xcframework/{sl}/Headers/hop.h"} for sl in apple_slices
                    ] + [
                        {"path": f"libhop.xcframework/{sl}/Headers/module.modulemap"} for sl in apple_slices
                    ] + [
                        {"path": f"libhop.xcframework/{sl}/libhop.a"} for sl in apple_slices
                    ]
                }
            }
        @staticmethod
        def pack_archive(frameworks, items, repacked, format):
            repacked.write_bytes(fake_archive.read_bytes())

    fake_bundle = apple_work / "bundle"
    fake_bundle.mkdir()
    (fake_bundle / "native-artifacts.json").write_text("{}")
    (fake_bundle / "native-artifacts.json.sig").write_text("sig")
    (fake_bundle / fake_archive.name).write_bytes(fake_archive.read_bytes())

    exports.run = mock_run_with_checksum
    original_spec = importlib.util.spec_from_file_location
    try:
        import importlib.machinery
        class FakeLoader:
            def create_module(self, spec):
                return FakeAppleHelper
            def exec_module(self, module):
                pass
        importlib.util.spec_from_file_location = lambda name, loc: importlib.machinery.ModuleSpec(name, FakeLoader())
        import sys
        sys.modules["apple_native_artifacts"] = FakeAppleHelper
        exports.validate_apple(apple_export, apple_work, fake_bundle)
        install_cmds = [c for c in commands_run if len(c) > 1 and "install-local-xcframework.py" in str(c[1])]
        assert len(install_cmds) == 1, f"expected install-local-xcframework call, got: {commands_run}"
        assert install_cmds[0] == ["python3", "install-local-xcframework.py", "--version", "v0.0.3", "--bundle", fake_bundle]
    finally:
        exports.run = original_run
        importlib.util.spec_from_file_location = original_spec
        import sys
        sys.modules.pop("apple_native_artifacts", None)

    # The hop-sdk-android and hop-embedded export-shape checks lived here and are gone with those
    # mirrors (2026-08 retirement). What they pinned was per-export packaging (AAR layout, the
    # PlatformIO installer, the AGP symbol-stripping consumer), which has no subject once the export
    # does not exist. The native-artifacts workflow assertions below are NOT component-scoped and stay.

    native_workflow = (root / ".github/workflows/native-artifacts.yml").read_text()
    android_setup = native_workflow.split(
        "- name: Install exact NDK and Rust builders", 1
    )[1].split("- name: Invoke the canonical Android native builder", 1)[0]
    assert "rustup target add" in android_setup
    for target in (
        "aarch64-linux-android",
        "armv7-linux-androideabi",
        "i686-linux-android",
        "x86_64-linux-android",
    ):
        assert target in android_setup, f"Android setup omitted Rust target: {target}"

    for target in (
        "xtensa-esp32-espidf",
        "xtensa-esp32s2-espidf",
        "xtensa-esp32s3-espidf",
        "riscv32imc-esp-espidf",
        "riscv32imac-esp-espidf",
    ):
        assert target in native_workflow
    assert native_workflow.count("-Zbuild-std=std,panic_abort") == 1
    assert "workflow_run" not in native_workflow
    assert "run-name: Native artifacts for ${{ github.sha }}" in native_workflow
    assert "native-artifacts.py authorize-ci" in native_workflow
    assert "needs: [authorize, host-linux, apple, android, embedded, wasm, authorize-ci]" in native_workflow
    native_schema = json.loads((root / "tools/native-artifacts.schema.json").read_text())
    # One fewer is a bundle signed before the wasm32 target (native-artifacts.py release_inventories).
    assert native_schema["properties"]["artifacts"]["minItems"] == len(native.NATIVE_TARGET_FILENAMES) - 1
    assert native_schema["properties"]["artifacts"]["maxItems"] == len(native.NATIVE_TARGET_FILENAMES)

    source_sha = "1" * 40
    ci_run = {
        "id": 42,
        "head_sha": source_sha,
        "head_branch": "main",
        "event": "push",
        "path": native.CI_WORKFLOW,
        "status": "completed",
        "conclusion": "success",
        "run_attempt": 2,
        "repository": {"full_name": native.CANONICAL_GITHUB_REPOSITORY},
        "head_repository": {"full_name": native.CANONICAL_GITHUB_REPOSITORY},
    }
    ci_runs = {"total_count": 1, "workflow_runs": [ci_run]}
    ci_jobs = {
        "total_count": 2,
        "jobs": [
            {
                "name": name,
                "head_sha": source_sha,
                "run_attempt": 2,
                "status": "completed",
                "conclusion": "success",
            }
            for name in sorted(native.CI_AUTHORIZATION_JOBS)
        ],
    }
    assert native.validate_ci_authorization(ci_runs, ci_jobs, source_sha)["id"] == 42
    wrong_ci = copy.deepcopy(ci_runs)
    wrong_ci["workflow_runs"][0]["head_sha"] = "2" * 40
    rejected(lambda: native.validate_ci_authorization(wrong_ci, ci_jobs, source_sha), "wrong CI source")
    duplicate_ci = copy.deepcopy(ci_runs)
    duplicate_ci["workflow_runs"].append(copy.deepcopy(ci_run))
    duplicate_ci["total_count"] = 2
    rejected(lambda: native.validate_ci_authorization(duplicate_ci, ci_jobs, source_sha), "duplicate CI run")
    failed_jobs = copy.deepcopy(ci_jobs)
    failed_jobs["jobs"][0]["conclusion"] = "failure"
    rejected(lambda: native.validate_ci_authorization(ci_runs, failed_jobs, source_sha), "failed CI gate")
    stale_jobs = copy.deepcopy(ci_jobs)
    stale_jobs["jobs"][0]["run_attempt"] = 1
    rejected(lambda: native.validate_ci_authorization(ci_runs, stale_jobs, source_sha), "stale CI gate")
    original_gh_json = native.gh_json
    original_subprocess_run = native.subprocess.run
    watched_ci = []
    responses = iter((ci_runs, ci_runs, ci_jobs))
    try:
        native.gh_json = lambda _path: next(responses)

        def fake_watch(command, **_kwargs):
            watched_ci.extend(command)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        native.subprocess.run = fake_watch
        native.authorize_ci(types.SimpleNamespace(source_sha=source_sha))
    finally:
        native.gh_json = original_gh_json
        native.subprocess.run = original_subprocess_run
    assert watched_ci[:3] == ["gh", "run", "watch"]
    assert "--exit-status" in watched_ci

    partials = []
    artifact_id = 100
    for base in native.PARTIAL_ARTIFACT_TARGETS:
        partials.append({
            "id": artifact_id,
            "name": f"{base}-{source_sha}-1",
            "expired": False,
        })
        artifact_id += 1
    partials.append({
        "id": artifact_id,
        "name": f"native-apple-{source_sha}-2",
        "expired": False,
    })
    partial_listing = {"total_count": len(partials), "artifacts": partials}
    selected_partials = native.select_partial_artifacts(partial_listing, source_sha, 2)
    selected_attempts = {base: attempt for base, attempt, _artifact, _files in selected_partials}
    assert selected_attempts["native-apple"] == 2
    assert all(
        attempt == 1 for base, attempt in selected_attempts.items() if base != "native-apple"
    )
    missing_partial = copy.deepcopy(partial_listing)
    missing_partial["artifacts"] = [
        artifact for artifact in missing_partial["artifacts"]
        if not artifact["name"].startswith("native-embedded-")
    ]
    missing_partial["total_count"] = len(missing_partial["artifacts"])
    rejected(lambda: native.select_partial_artifacts(missing_partial, source_sha, 2), "missing partial producer")
    duplicate_partial = copy.deepcopy(partial_listing)
    duplicate_partial["artifacts"].append(copy.deepcopy(duplicate_partial["artifacts"][-1]))
    duplicate_partial["artifacts"][-1]["id"] += 1
    duplicate_partial["total_count"] += 1
    rejected(lambda: native.select_partial_artifacts(duplicate_partial, source_sha, 2), "duplicate partial attempt")
    future_partial = copy.deepcopy(partial_listing)
    future_partial["artifacts"].append({
        "id": 999,
        "name": f"native-android-{source_sha}-3",
        "expired": False,
    })
    future_partial["total_count"] += 1
    rejected(lambda: native.select_partial_artifacts(future_partial, source_sha, 2), "future partial attempt")
    partial_zip_payloads = {}
    for _base, _attempt, artifact, expected_files in selected_partials:
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive_zip:
            for filename in expected_files:
                archive_zip.writestr(filename, b"producer artifact")
        partial_zip_payloads[artifact["id"]] = buffer.getvalue()
    partial_run = {
        "id": 77,
        "run_attempt": 2,
        "head_sha": source_sha,
        "head_branch": "main",
        "event": "push",
        "path": native.NATIVE_WORKFLOW,
        "repository": {"full_name": native.CANONICAL_GITHUB_REPOSITORY},
    }
    original_gh_json = native.gh_json
    original_subprocess_run = native.subprocess.run
    try:
        native.gh_json = lambda path: partial_run if path.endswith("/actions/runs/77") else partial_listing

        def fake_partial_download(command, **kwargs):
            artifact_id = int(command[-1].split("/")[-2])
            kwargs["stdout"].write(partial_zip_payloads[artifact_id])
            return types.SimpleNamespace(returncode=0, stderr=b"")

        native.subprocess.run = fake_partial_download
        partial_output = temporary / "producer-bound-partials"
        native.download_partials(types.SimpleNamespace(
            repository=native.CANONICAL_GITHUB_REPOSITORY,
            run_id=77,
            run_attempt=2,
            source_sha=source_sha,
            output=str(partial_output),
        ))
    finally:
        native.gh_json = original_gh_json
        native.subprocess.run = original_subprocess_run
    assert {path.name for path in partial_output.iterdir()} == set(native.NATIVE_TARGET_FILENAMES.values())

    # The ESP targets have no prebuilt core or std, so every ESP build of libhop must pass
    # -Zbuild-std. libhop-esp-release.yml used to be the other place this had to hold; it was deleted
    # (unprovisionable credentials, superseded by this signed path), so native-artifacts.yml is now the
    # only workflow that builds them and the check follows it there rather than being dropped.
    esp_release = (root / ".github/workflows/native-artifacts.yml").read_text()
    assert esp_release.count("-Zbuild-std=std,panic_abort") == 1
    assert "xtensa-esp32-espidf" in esp_release and "riscv32imc-esp-espidf" in esp_release
    esp_builder = (root / "apps/esp32/hop-sensor/build-libhop-esp.sh").read_text()
    assert "cargo +esp build" in esp_builder
    assert esp_builder.count("-Zbuild-std=std,panic_abort") == 1

    fixture = temporary / "fixture"
    fixture.mkdir()
    stage = temporary / "stage"
    (stage / "lib").mkdir(parents=True)
    (stage / "include").mkdir()
    (stage / "lib/libhop.so").write_bytes(b"fixture-libhop")
    # PLAT-004: this fixture used to hard-code a retired ABI level, the same stale literal the Apple
    # validator asserted, so the two drifted together and could never disagree. Derive it from the Rust
    # const so the fixture tracks the real ABI instead of freezing an old one.
    abi = re.search(r"HOP_ABI_VERSION:\s*u32\s*=\s*(\d+)", (root / "core/hop/src/cabi.rs").read_text()).group(1)
    (stage / "include/hop.h").write_bytes(f"#define HOP_ABI_VERSION {abi}\n".encode())
    archives = {}
    for target, filename in native.NATIVE_TARGET_FILENAMES.items():
        archive_path = fixture / filename
        archive_format = "zip" if filename.endswith(".zip") else "tar.gz"
        native.pack_archive(stage, [], archive_path, archive_format)
        archives[target] = archive_path
    archive = archives["x86_64-unknown-linux-gnu"]
    key = temporary / "key.pem"
    public = temporary / "public.pem"
    subprocess.run(["openssl", "genpkey", "-quiet", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key], check=True)
    subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", public], check=True, stdout=subprocess.DEVNULL)
    manifest = fixture / "native-artifacts.json"
    args = types.SimpleNamespace(
        output=str(manifest),
        version="0.0.1",
        tag="v0.0.1",
        repository=native.CANONICAL_REPOSITORY,
        source_sha="1" * 40,
        builder_repository=native.CANONICAL_GITHUB_REPOSITORY,
        workflow=native.NATIVE_WORKFLOW,
        run_id=7,
        run_attempt=1,
        artifact=[f"{target}={archives[target]}" for target in native.NATIVE_TARGET_FILENAMES],
    )
    native.create_manifest(args)
    incomplete = types.SimpleNamespace(**vars(args))
    incomplete.output = str(temporary / "incomplete-native-artifacts.json")
    incomplete.artifact = [f"x86_64-unknown-linux-gnu={archive}"]
    rejected(lambda: native.create_manifest(incomplete), "incomplete native target inventory")
    signature = fixture / "native-artifacts.json.sig"
    subprocess.run(["openssl", "dgst", "-sha256", "-sign", key, "-out", signature, manifest], check=True)
    native.verify_release(
        manifest,
        signature,
        public,
        fixture,
        strict=True,
        expected_run_id=7,
        expected_run_attempt=1,
    )
    provenance = fixture / native.PROVENANCE_FILENAME
    provenance.write_text('{"fixture":"sigstore"}\n')
    native.verify_release(
        manifest,
        signature,
        public,
        fixture,
        strict=True,
        expected_run_id=7,
        expected_run_attempt=1,
        provenance_bundle=provenance,
    )
    subjects = native.attestation_subjects(native.load_manifest(manifest), manifest, signature, fixture)
    assert native.expected_attestation_subjects(native.load_manifest(manifest), manifest, signature) == subjects
    verification = [{
        "verificationResult": {
            "signature": {
                "certificate": {
                    "subjectAlternativeName": native.NATIVE_CERT_IDENTITY,
                    "buildSignerURI": native.NATIVE_CERT_IDENTITY,
                    "buildSignerDigest": "1" * 40,
                    "runnerEnvironment": "github-hosted",
                    "sourceRepositoryURI": native.CANONICAL_REPOSITORY,
                    "sourceRepositoryDigest": "1" * 40,
                    "sourceRepositoryRef": "refs/heads/main",
                    "buildConfigURI": native.NATIVE_CERT_IDENTITY,
                    "buildConfigDigest": "1" * 40,
                    "buildTrigger": "push",
                    "runInvocationURI": "https://github.com/hopmesh/hop/actions/runs/7/attempts/1",
                }
            },
            "statement": {
                "subject": subjects,
                "predicateType": native.SLSA_PROVENANCE_TYPE,
                "predicate": {
                    "buildDefinition": {
                        "buildType": native.GITHUB_WORKFLOW_BUILD_TYPE,
                        "externalParameters": {
                            "workflow": {
                                "ref": "refs/heads/main",
                                "repository": native.CANONICAL_REPOSITORY,
                                "path": native.NATIVE_WORKFLOW,
                            }
                        },
                        "internalParameters": {
                            "github": {
                                "event_name": "push",
                                "runner_environment": "github-hosted",
                            }
                        },
                        "resolvedDependencies": [{
                            "uri": f"git+{native.CANONICAL_REPOSITORY}@refs/heads/main",
                            "digest": {"gitCommit": "1" * 40},
                        }],
                    },
                    "runDetails": {
                        "builder": {"id": native.NATIVE_CERT_IDENTITY},
                        "metadata": {
                            "invocationId": "https://github.com/hopmesh/hop/actions/runs/7/attempts/1"
                        },
                    },
                },
            }
        }
    }]
    native.validate_provenance_result(native.load_manifest(manifest), subjects, verification)
    original_run = native.subprocess.run
    captured_command = []
    try:
        def fake_run(command, **_kwargs):
            captured_command.extend(command)
            return types.SimpleNamespace(returncode=0, stdout=json.dumps(verification), stderr="")

        native.subprocess.run = fake_run
        native.verify_sigstore_provenance(
            native.load_manifest(manifest),
            manifest,
            signature,
            provenance,
        )
    finally:
        native.subprocess.run = original_run
    assert captured_command[:3] == ["gh", "attestation", "verify"]
    assert "--bundle" in captured_command and "--deny-self-hosted-runners" in captured_command
    wrong_certificate = json.loads(json.dumps(verification))
    wrong_certificate[0]["verificationResult"]["signature"]["certificate"]["runInvocationURI"] = (
        "https://github.com/hopmesh/hop/actions/runs/7/attempts/2"
    )
    rejected(
        lambda: native.validate_provenance_result(
            native.load_manifest(manifest), subjects, wrong_certificate
        ),
        "wrong certificate run attempt",
    )
    wrong_provenance = json.loads(json.dumps(verification))
    wrong_provenance[0]["verificationResult"]["statement"]["predicate"]["buildDefinition"]["resolvedDependencies"][0]["digest"]["gitCommit"] = "2" * 40
    rejected(
        lambda: native.validate_provenance_result(native.load_manifest(manifest), subjects, wrong_provenance),
        "wrong provenance source",
    )
    missing_provenance = temporary / "missing-provenance"
    shutil.copytree(fixture, missing_provenance)
    (missing_provenance / provenance.name).unlink()
    rejected(
        lambda: native.verify_release(
            missing_provenance / manifest.name,
            missing_provenance / signature.name,
            public,
            missing_provenance,
            strict=True,
            provenance_bundle=missing_provenance / provenance.name,
        ),
        "missing provenance bundle",
    )
    linked_provenance = temporary / "linked-provenance"
    shutil.copytree(fixture, linked_provenance)
    (linked_provenance / provenance.name).unlink()
    (linked_provenance / provenance.name).symlink_to(linked_provenance / manifest.name)
    rejected(
        lambda: native.verify_release(
            linked_provenance / manifest.name,
            linked_provenance / signature.name,
            public,
            linked_provenance,
            strict=True,
            provenance_bundle=linked_provenance / provenance.name,
        ),
        "symlinked provenance bundle",
    )
    extracted = temporary / "extracted"
    selected = native.select_artifact(native.load_manifest(manifest), "x86_64-unknown-linux-gnu")
    native.safe_extract(native.verify_artifact(selected, fixture), extracted)
    assert (extracted / "lib/libhop.so").read_bytes() == b"fixture-libhop"

    rejected(lambda: native.select_artifact(native.load_manifest(manifest), "wrong-target"), "wrong target")
    missing = temporary / "missing"
    shutil.copytree(fixture, missing)
    (missing / archive.name).unlink()
    rejected(lambda: native.verify_release(missing / manifest.name, missing / signature.name, public, missing), "missing asset")
    rejected(lambda: native.verify_release(manifest, temporary / "absent.sig", public, fixture), "unsigned asset")
    rejected(
        lambda: native.verify_release(manifest, signature, public, fixture, expected_run_attempt=2),
        "wrong run attempt",
    )
    unexpected = temporary / "unexpected"
    shutil.copytree(fixture, unexpected)
    (unexpected / "extra.bin").write_bytes(b"extra")
    rejected(
        lambda: native.verify_release(
            unexpected / manifest.name,
            unexpected / signature.name,
            public,
            unexpected,
            strict=True,
            provenance_bundle=unexpected / provenance.name,
        ),
        "unexpected asset",
    )
    wrong_digest = temporary / "wrong-digest"
    shutil.copytree(fixture, wrong_digest)
    with (wrong_digest / archive.name).open("ab") as output_file:
        output_file.write(b"tamper")
    rejected(lambda: native.verify_release(wrong_digest / manifest.name, wrong_digest / signature.name, public, wrong_digest), "wrong SHA")

    duplicate = json.loads(manifest.read_text())
    duplicate["artifacts"].append(dict(duplicate["artifacts"][0]))
    rejected(lambda: native.validate_manifest(duplicate), "duplicate target")

    traversal = temporary / "traversal.tar.gz"
    with tarfile.open(traversal, "w:gz") as archive_file:
        info = tarfile.TarInfo("../escape")
        info.size = 1
        archive_file.addfile(info, io.BytesIO(b"x"))
    rejected(lambda: native.archive_entries(traversal), "path traversal")

    duplicate_archive = temporary / "duplicate.tar.gz"
    with tarfile.open(duplicate_archive, "w:gz") as archive_file:
        for payload in (b"a", b"b"):
            info = tarfile.TarInfo("lib/libhop.so")
            info.size = 1
            archive_file.addfile(info, io.BytesIO(payload))
    rejected(lambda: native.archive_entries(duplicate_archive), "duplicate archive path")

    oversized_zip = temporary / "oversized.zip"
    with zipfile.ZipFile(oversized_zip, "w") as archive_file:
        archive_file.writestr("payload", b"xx")
    original_expanded_limit = native.MAX_EXPANDED_BYTES
    native.MAX_EXPANDED_BYTES = 1
    try:
        rejected(lambda: native.safe_extract_zip(oversized_zip, temporary / "oversized-out"), "oversized GitHub artifact")
    finally:
        native.MAX_EXPANDED_BYTES = original_expanded_limit
    # --- PACKAGING CONSUMER CONTRACT GUARDS -------------------------------------
    # The live tree is the healthy case, and the broken case is synthesised from it. This block was
    # written the other way round, asserting rejection against a real defect in HopDemo's repository
    # filter, which passed while that defect was on main and inverted the moment it was fixed. A
    # fail-closed proof has to own its fixture: pin the shape, not the tree's current state.
    broken_consumer = temporary / "broken-consumer-tree"
    for sub in ("Cargo.toml", "tools", "sdk", "bearers", "apps", "core", "services", "drivers"):
        src = root / sub
        dest = broken_consumer / sub
        dest.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dest)
        else:
            shutil.copy2(src, dest)
    demo_gradle = broken_consumer / "apps/react-native/HopDemo/android/build.gradle"
    # Introduce the defective filter explicitly: the React Native consumer no longer needs a local
    # Hop Maven repository, but the generic consumer guard must still reject this shape.
    demo_gradle.write_text(demo_gradle.read_text() + '\nallprojects { repositories { maven { content { includeGroup "sh.hopme" } } } }\n')
    rejected(
        lambda: exports.validate_gradle_consumers(broken_consumer),
        "validate_gradle_consumers fails closed on an exact parent group filter",
    )
    rejected(
        lambda: exports.validate_all_surfaces(broken_consumer),
        "validate_all_surfaces fails closed on a consumer that excludes a published subgroup",
    )

    # The tree as it stands must pass, which is what makes the rejection above meaningful.
    fixed_tree = root

    # Prove validate_all_surfaces passes against the fixed tree
    all_surfaces = exports.validate_all_surfaces(fixed_tree)
    assert all_surfaces["npm"]["status"] == "ok"
    assert all_surfaces["python"]["status"] == "ok"
    assert all_surfaces["ruby"]["status"] == "ok"
    assert all_surfaces["rust"]["status"] == "ok"
    # The apple surface can only be consumed where the xcframework has been built, so it degrades to
    # skipped on a Linux runner. Assert the status the tree actually justifies rather than accepting
    # either value: a bare `in ("ok", "skipped")` would pass on a macOS run that silently stopped
    # verifying slices, which is the environment-dependent hole this case exists to close.
    apple_built = (root / "sdk/apple/Frameworks/libhop.xcframework").is_dir()
    assert all_surfaces["apple"]["status"] == ("ok" if apple_built else "skipped"), (
        f"apple surface reported {all_surfaces['apple']['status']} with "
        f"xcframework present={apple_built}"
    )
    assert all_surfaces["android"]["status"] == "ok"
    assert all_surfaces["crystal"]["status"] == "ok"
    assert all_surfaces["iyi"]["status"] == "ok"
    assert all_surfaces["dart"]["status"] == "ok"
    assert all_surfaces["elixir"]["status"] == "ok"
    assert all_surfaces["mirrors"]["status"] == "ok"

    # Prove allowlist enforcement: unallowlisted finding must fail closed.
    # The fixture owns its own broken state rather than asserting against a defect in the tree.
    saved_exceptions = exports.KNOWN_PACKAGING_EXCEPTIONS
    orig_validate_elixir = exports.validate_elixir_hex_surface
    try:
        exports.validate_elixir_hex_surface = lambda r: {"status": "finding", "reason": "synthetic test finding"}
        exports.KNOWN_PACKAGING_EXCEPTIONS = {}
        rejected(
            lambda: exports.validate_all_surfaces(fixed_tree),
            "unallowlisted finding fails validate_all_surfaces",
        )
        exports.KNOWN_PACKAGING_EXCEPTIONS = {
            "elixir": {"status": "finding", "owner": "test", "reason": "synthetic"}
        }
        res = exports.validate_all_surfaces(fixed_tree)
        assert res["elixir"]["status"] == "finding"
    finally:
        exports.validate_elixir_hex_surface = orig_validate_elixir
        exports.KNOWN_PACKAGING_EXCEPTIONS = saved_exceptions
    # 1. NPM surface fail-closed checks
    npm_bad_export = temporary / "npm-bad-export"
    shutil.copytree(root / "sdk/node", npm_bad_export / "sdk/node")
    shutil.copytree(root / "sdk/react-native", npm_bad_export / "sdk/react-native")
    shutil.copy2(root / "Cargo.toml", npm_bad_export / "Cargo.toml")
    bad_node_pkg = json.loads((npm_bad_export / "sdk/node/package.json").read_text())
    del bad_node_pkg["exports"]["./discovery"]
    (npm_bad_export / "sdk/node/package.json").write_text(json.dumps(bad_node_pkg))
    rejected(lambda: exports.validate_npm_surface(npm_bad_export), "npm missing export")

    npm_bad_file = temporary / "npm-bad-file"
    shutil.copytree(root / "sdk/node", npm_bad_file / "sdk/node")
    shutil.copytree(root / "sdk/react-native", npm_bad_file / "sdk/react-native")
    shutil.copy2(root / "Cargo.toml", npm_bad_file / "Cargo.toml")
    (npm_bad_file / "sdk/node/THIRD-PARTY-NOTICES.md").unlink()
    rejected(lambda: exports.validate_npm_surface(npm_bad_file), "npm missing required file")

    npm_bad_dep = temporary / "npm-bad-dep"
    shutil.copytree(root / "sdk/node", npm_bad_dep / "sdk/node")
    shutil.copytree(root / "sdk/react-native", npm_bad_dep / "sdk/react-native")
    shutil.copy2(root / "Cargo.toml", npm_bad_dep / "Cargo.toml")
    bad_dep_pkg = json.loads((npm_bad_dep / "sdk/node/package.json").read_text())
    bad_dep_pkg["dependencies"]["local-shim"] = "file:../shim"
    (npm_bad_dep / "sdk/node/package.json").write_text(json.dumps(bad_dep_pkg))
    rejected(lambda: exports.validate_npm_surface(npm_bad_dep), "npm local file dependency")

    rn_on_npm = temporary / "rn-on-npm"
    shutil.copytree(root / "sdk/node", rn_on_npm / "sdk/node")
    shutil.copytree(root / "sdk/react-native", rn_on_npm / "sdk/react-native")
    shutil.copy2(root / "Cargo.toml", rn_on_npm / "Cargo.toml")
    bad_rn_pkg = json.loads((rn_on_npm / "sdk/react-native/package.json").read_text())
    bad_rn_pkg["publishConfig"] = {"access": "public"}
    (rn_on_npm / "sdk/react-native/package.json").write_text(json.dumps(bad_rn_pkg))
    rejected(lambda: exports.validate_npm_surface(rn_on_npm), "react-native declares npm publish settings")

    # 2. Python surface fail-closed checks
    py_bad_name = temporary / "py-bad-name"
    shutil.copytree(root / "sdk/python", py_bad_name / "sdk/python")
    shutil.copy2(root / "Cargo.toml", py_bad_name / "Cargo.toml")
    py_text = (py_bad_name / "sdk/python/pyproject.toml").read_text()
    (py_bad_name / "sdk/python/pyproject.toml").write_text(py_text.replace('name = "hop-endpoint"', 'name = "other-endpoint"'))
    rejected(lambda: exports.validate_python_surface(py_bad_name), "python wrong project name")

    py_has_dep = temporary / "py-has-dep"
    shutil.copytree(root / "sdk/python", py_has_dep / "sdk/python")
    shutil.copy2(root / "Cargo.toml", py_has_dep / "Cargo.toml")
    (py_has_dep / "sdk/python/pyproject.toml").write_text(py_text.replace('dependencies = []', 'dependencies = ["requests>=2.0"]'))
    rejected(lambda: exports.validate_python_surface(py_has_dep), "python non-zero runtime dependencies")

    py_missing_mod = temporary / "py-missing-mod"
    shutil.copytree(root / "sdk/python", py_missing_mod / "sdk/python")
    shutil.copy2(root / "Cargo.toml", py_missing_mod / "Cargo.toml")
    (py_missing_mod / "sdk/python/hop_endpoint/_ffi.py").unlink()
    rejected(lambda: exports.validate_python_surface(py_missing_mod), "python missing module file")

    # 3. Ruby surface fail-closed checks
    rb_bad_dep = temporary / "rb-bad-dep"
    shutil.copytree(root / "sdk/ruby", rb_bad_dep / "sdk/ruby")
    shutil.copy2(root / "Cargo.toml", rb_bad_dep / "Cargo.toml")
    rb_text = (rb_bad_dep / "sdk/ruby/hop-endpoint.gemspec").read_text()
    (rb_bad_dep / "sdk/ruby/hop-endpoint.gemspec").write_text(rb_text + '\nspec.add_dependency "ffi"\n')
    rejected(lambda: exports.validate_ruby_surface(rb_bad_dep), "ruby gemspec runtime dependency")

    rb_missing_file = temporary / "rb-missing-file"
    shutil.copytree(root / "sdk/ruby", rb_missing_file / "sdk/ruby")
    shutil.copy2(root / "Cargo.toml", rb_missing_file / "Cargo.toml")
    (rb_missing_file / "sdk/ruby/lib/hop/ffi.rb").unlink()
    rejected(lambda: exports.validate_ruby_surface(rb_missing_file), "ruby missing source file")

    # 4. Rust crates surface fail-closed checks
    rust_bad_lic = temporary / "rust-bad-lic"
    for crate_rel, _, _ in exports.PUBLISHED_CRATES:
        shutil.copytree(root / crate_rel, rust_bad_lic / crate_rel)
    shutil.copy2(root / "Cargo.toml", rust_bad_lic / "Cargo.toml")
    core_cargo = (rust_bad_lic / "core/hop-core/Cargo.toml").read_text()
    (rust_bad_lic / "core/hop-core/Cargo.toml").write_text(core_cargo.replace('license = "Apache-2.0"', 'license = "GPL-3.0"'))
    rejected(lambda: exports.validate_rust_crates_surface(rust_bad_lic), "rust crate wrong license")
    rust_bad_ver = temporary / "rust-bad-ver"
    for crate_rel, _, _ in exports.PUBLISHED_CRATES:
        shutil.copytree(root / crate_rel, rust_bad_ver / crate_rel)
    shutil.copy2(root / "Cargo.toml", rust_bad_ver / "Cargo.toml")
    (rust_bad_ver / "core/hop-core/Cargo.toml").write_text(core_cargo.replace('version.workspace = true', 'version = "9.9.9"'))
    rejected(lambda: exports.validate_rust_crates_surface(rust_bad_ver), "rust crate version mismatch")

    # 5. Apple surface fail-closed checks
    apple_bad_url = temporary / "apple-bad-url"
    shutil.copytree(root / "sdk/apple", apple_bad_url / "sdk/apple")
    shutil.copy2(root / "Cargo.toml", apple_bad_url / "Cargo.toml")
    pkg_swift = (apple_bad_url / "sdk/apple/Package.swift").read_text()
    # Built from the anchor, not from a literal: a literal stops matching at the next version, the
    # fixture stays valid, and this case then fails for a reason that has nothing to do with the URL.
    bad_pkg_swift = pkg_swift.replace(f'releases/download/v{_anchor_version}/', 'releases/download/v9.9.9/')
    assert bad_pkg_swift != pkg_swift, "the wrong release url fixture left Package.swift unchanged"
    (apple_bad_url / "sdk/apple/Package.swift").write_text(bad_pkg_swift)
    rejected(lambda: exports.validate_apple_surface(apple_bad_url), "apple Package.swift wrong release url")

    # These two fixtures mutate the built xcframework, so they can only run where it exists. On a
    # Linux runner it does not, and the fixture setup itself was raising FileNotFoundError before
    # the guard below, which is a test that fails for a reason unrelated to what it checks.
    if apple_built:
        apple_missing_slice = temporary / "apple-missing-slice"
        shutil.copytree(root / "sdk/apple", apple_missing_slice / "sdk/apple")
        shutil.copy2(root / "Cargo.toml", apple_missing_slice / "Cargo.toml")
        shutil.rmtree(apple_missing_slice / "sdk/apple/Frameworks/libhop.xcframework/ios-arm64")
        rejected(lambda: exports.validate_apple_surface(apple_missing_slice), "apple xcframework missing slice")

        apple_abi_drift = temporary / "apple-abi-drift"
        shutil.copytree(root / "sdk/apple", apple_abi_drift / "sdk/apple")
        shutil.copy2(root / "Cargo.toml", apple_abi_drift / "Cargo.toml")
        drift_header = apple_abi_drift / "sdk/apple/Frameworks/libhop.xcframework/macos-arm64_x86_64/Headers/hop.h"
        abi_const = "HOP_" + "ABI_VERSION"
        drift_header.write_text(re.sub(r"#define\s+" + abi_const + r"\s+\d+", f"#define {abi_const} 999", drift_header.read_text()))
        # This fixture was built and then never asserted on, so an ABI drift inside the shipped
        # framework headers would have gone unnoticed by the very case named after it.
        rejected(lambda: exports.validate_apple_surface(apple_abi_drift), "apple xcframework ABI drift")
    else:
        print("apple slice and ABI drift fixtures skipped: libhop.xcframework is not built here")

    # 6. Android surface fail-closed checks
    android_no_jna = temporary / "android-no-jna"
    shutil.copytree(root / "sdk/android", android_no_jna / "sdk/android")
    shutil.copytree(root / "bearers/android", android_no_jna / "bearers/android")
    shutil.copy2(root / "Cargo.toml", android_no_jna / "Cargo.toml")
    android_gradle = (android_no_jna / "sdk/android/build.gradle.kts").read_text()
    (android_no_jna / "sdk/android/build.gradle.kts").write_text(android_gradle.replace('net.java.dev.jna:jna', 'net.invalid:jna'))
    rejected(lambda: exports.validate_android_surface(android_no_jna), "android missing JNA dependency")

    android_no_prefab = temporary / "android-no-prefab"
    shutil.copytree(root / "sdk/android", android_no_prefab / "sdk/android")
    shutil.copytree(root / "bearers/android", android_no_prefab / "bearers/android")
    shutil.copy2(root / "Cargo.toml", android_no_prefab / "Cargo.toml")
    (android_no_prefab / "sdk/android/build.gradle.kts").write_text(android_gradle.replace('from(aarMetadataDir) { into("prefab") }', ''))
    rejected(lambda: exports.validate_android_surface(android_no_prefab), "android missing prefab staging")
    android_bad_coord = temporary / "android-bad-coord"
    shutil.copytree(root / "sdk/android", android_bad_coord / "sdk/android")
    shutil.copytree(root / "bearers/android", android_bad_coord / "bearers/android")
    shutil.copy2(root / "Cargo.toml", android_bad_coord / "Cargo.toml")
    dev_script = (android_bad_coord / "sdk/android/build-aar-dev.sh")
    dev_script.write_text(dev_script.read_text().replace("sh.hopme.bearers", "sh.hopme.bearerz"))
    rejected(lambda: exports.validate_android_surface(android_bad_coord), "android coordinate drift in build-aar-dev.sh")

    # 7. Crystal surface fail-closed checks
    crystal_has_dep = temporary / "crystal-has-dep"
    shutil.copytree(root / "sdk/crystal", crystal_has_dep / "sdk/crystal")
    shutil.copy2(root / "Cargo.toml", crystal_has_dep / "Cargo.toml")
    shard_txt = (crystal_has_dep / "sdk/crystal/shard.yml").read_text()
    (crystal_has_dep / "sdk/crystal/shard.yml").write_text(shard_txt + "\ndependencies:\n  extra:\n    github: foo/bar\n")
    rejected(lambda: exports.validate_crystal_surface(crystal_has_dep), "crystal shard has dependencies")

    crystal_missing_src = temporary / "crystal-missing-src"
    shutil.copytree(root / "sdk/crystal", crystal_missing_src / "sdk/crystal")
    shutil.copy2(root / "Cargo.toml", crystal_missing_src / "Cargo.toml")
    (crystal_missing_src / "sdk/crystal/src/hop/ffi.cr").unlink()
    rejected(lambda: exports.validate_crystal_surface(crystal_missing_src), "crystal missing source file")

    # The mirror's root iyi.mod is what `iyi get` resolves; a wrong module path or a missing module
    # file must not export.
    iyi_wrong_module = temporary / "iyi-wrong-module"
    shutil.copytree(root / "sdk/iyi", iyi_wrong_module / "sdk/iyi")
    (iyi_wrong_module / "sdk/iyi/iyi.mod").write_text("module github.com/hopmesh/hop\n")
    rejected(lambda: exports.validate_iyi_surface(iyi_wrong_module), "iyi wrong module path")

    iyi_has_dep = temporary / "iyi-has-dep"
    shutil.copytree(root / "sdk/iyi", iyi_has_dep / "sdk/iyi")
    iyi_mod = iyi_has_dep / "sdk/iyi/iyi.mod"
    iyi_mod.write_text(iyi_mod.read_text() + "require example.test/extra v1.0.0\n")
    rejected(lambda: exports.validate_iyi_surface(iyi_has_dep), "iyi package has dependencies")

    iyi_missing_src = temporary / "iyi-missing-src"
    shutil.copytree(root / "sdk/iyi", iyi_missing_src / "sdk/iyi")
    (iyi_missing_src / "sdk/iyi/abi.iyi").unlink()
    rejected(lambda: exports.validate_iyi_surface(iyi_missing_src), "iyi missing source file")

    # 8. Dart surface fail-closed checks
    dart_no_ffi = temporary / "dart-no-ffi"
    shutil.copytree(root / "sdk/flutter", dart_no_ffi / "sdk/flutter")
    shutil.copy2(root / "Cargo.toml", dart_no_ffi / "Cargo.toml")
    pubspec_txt = (dart_no_ffi / "sdk/flutter/pubspec.yaml").read_text()
    (dart_no_ffi / "sdk/flutter/pubspec.yaml").write_text(pubspec_txt.replace("ffi:", "other_dep:"))
    rejected(lambda: exports.validate_dart_surface(dart_no_ffi), "dart missing ffi dependency")

    dart_missing_file = temporary / "dart-missing-file"
    shutil.copytree(root / "sdk/flutter", dart_missing_file / "sdk/flutter")
    shutil.copy2(root / "Cargo.toml", dart_missing_file / "Cargo.toml")
    (dart_missing_file / "sdk/flutter/lib/src/ffi.dart").unlink()
    rejected(lambda: exports.validate_dart_surface(dart_missing_file), "dart missing library file")

    # 9. Elixir surface fail-closed checks
    elixir_wrong_app = temporary / "elixir-wrong-app"
    shutil.copytree(root / "sdk/elixir", elixir_wrong_app / "sdk/elixir")
    (elixir_wrong_app / "tools/copybara").mkdir(parents=True)
    shutil.copy2(root / "tools/copybara/components.json", elixir_wrong_app / "tools/copybara/components.json")
    shutil.copy2(root / "tools/copybara/elixir-native-Cargo.toml", elixir_wrong_app / "tools/copybara/elixir-native-Cargo.toml")
    shutil.copy2(root / "tools/copybara/elixir-native-Cargo.lock", elixir_wrong_app / "tools/copybara/elixir-native-Cargo.lock")
    shutil.copy2(root / "Cargo.toml", elixir_wrong_app / "Cargo.toml")
    mix_txt = (elixir_wrong_app / "sdk/elixir/mix.exs").read_text()
    (elixir_wrong_app / "sdk/elixir/mix.exs").write_text(mix_txt.replace("app: :hop_endpoint", "app: :wrong_app"))
    rejected(lambda: exports.validate_elixir_hex_surface(elixir_wrong_app), "elixir wrong app name")

    elixir_missing_script = temporary / "elixir-missing-script"
    shutil.copytree(root / "sdk/elixir", elixir_missing_script / "sdk/elixir")
    (elixir_missing_script / "tools/copybara").mkdir(parents=True)
    shutil.copy2(root / "tools/copybara/components.json", elixir_missing_script / "tools/copybara/components.json")
    shutil.copy2(root / "tools/copybara/elixir-native-Cargo.toml", elixir_missing_script / "tools/copybara/elixir-native-Cargo.toml")
    shutil.copy2(root / "tools/copybara/elixir-native-Cargo.lock", elixir_missing_script / "tools/copybara/elixir-native-Cargo.lock")
    shutil.copy2(root / "Cargo.toml", elixir_missing_script / "Cargo.toml")
    (elixir_missing_script / "sdk/elixir/build-hex-package.sh").unlink()
    rejected(lambda: exports.validate_elixir_hex_surface(elixir_missing_script), "elixir missing build script")
    # 10. Mirrors surface fail-closed checks
    mirrors_bad = temporary / "mirrors-bad"
    (mirrors_bad / "tools/copybara").mkdir(parents=True)
    shutil.copy2(root / "tools/copybara/components.json", mirrors_bad / "tools/copybara/components.json")
    comps = json.loads((mirrors_bad / "tools/copybara/components.json").read_text())
    comps["hop-unexpected"] = {"prefix": "unexpected"}
    (mirrors_bad / "tools/copybara/components.json").write_text(json.dumps(comps))
    rejected(lambda: exports.validate_mirrors_and_owner_held(mirrors_bad), "unexpected mirror component")
    # 11. Consumer-side Gradle filter fail-closed checks
    consumer_bad_tree = temporary / "consumer-bad-tree"
    (consumer_bad_tree / "app").mkdir(parents=True)
    (consumer_bad_tree / "app/build.gradle").write_text('repositories { maven { content { includeGroup "sh.hopme" } } }')
    rejected(
        lambda: exports.validate_gradle_consumers(consumer_bad_tree),
        "consumer exact match silently excluding subgroups",
    )
    (consumer_bad_tree / "app/build.gradle").write_text('repositories { maven { content { includeGroupByRegex "sh\\\\.hop(?:\\\\..*)?" } } }')
    exports.validate_gradle_consumers(consumer_bad_tree)
    (consumer_bad_tree / "app/build.gradle").write_text('repositories { maven { content { includeGroup "sh.hopme"; includeGroup "sh.hopme.bearers" } } }')
    exports.validate_gradle_consumers(consumer_bad_tree)

# --- RETIRED WITH THE RUST CRATE MIRRORS (2026-08) ---------------------------------------------
# A ~120-line suite lived here pinning verify_standalone_lock's mid-release tolerance: the carve-out
# that lets a coordinated version bump pass CI while a first-party sibling is briefly absent from
# crates.io. It pinned everything that carve-out must still REJECT, because a check that quietly
# accepts a broken lock is worse than the deadlock it replaced.
#
# It is removed rather than adapted because it is now unreachable: verify_standalone_lock is only
# invoked for RUST_MIRRORS, which is empty, and the suite keyed off CRATE_RENAMES, which is also
# empty. Faking both to keep the test running would assert against a configuration the repo does not
# have. If a Rust crate is ever mirrored again, restore this suite in the same change: the tolerance
# is a deliberate hole in a safety check and must not go back unpinned.

print("package export and native artifact tests passed")
PY
