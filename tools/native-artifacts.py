#!/usr/bin/env python3
"""Create, verify, download, and safely extract Hop native release artifacts."""

import argparse
import gzip
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import zipfile
from pathlib import Path, PurePosixPath


SCHEMA = "https://hopme.sh/schemas/native-artifacts-v1.json"
# The builder moved to hopmesh/hop when hopmesh/monorepo was archived. This module only ever
# PRODUCES and verifies artifacts from the run it is executing in, so a single current value is
# right here. The CONSUMER (sdk/go/cmd/hop-install) must additionally keep verifying the already
# published v0.0.1 and v0.0.2, which are immutable and signed by the archived repo: see builderFor.
CANONICAL_REPOSITORY = "https://github.com/hopmesh/hop"
CANONICAL_GITHUB_REPOSITORY = "hopmesh/hop"
NATIVE_WORKFLOW = ".github/workflows/native-artifacts.yml"
PROVENANCE_FILENAME = "native-artifacts.provenance.sigstore.json"
SLSA_PROVENANCE_TYPE = "https://slsa.dev/provenance/v1"
GITHUB_WORKFLOW_BUILD_TYPE = "https://actions.github.io/buildtypes/workflow/v1"
NATIVE_CERT_IDENTITY = f"https://github.com/{CANONICAL_GITHUB_REPOSITORY}/{NATIVE_WORKFLOW}@refs/heads/main"
CI_WORKFLOW = ".github/workflows/ci.yml"
CI_AUTHORIZATION_JOBS = {"Automation authority guards", "CI gate"}
NATIVE_TARGET_FILENAMES = {
    "x86_64-unknown-linux-gnu": "libhop-x86_64-unknown-linux-gnu.tar.gz",
    "aarch64-unknown-linux-gnu": "libhop-aarch64-unknown-linux-gnu.tar.gz",
    "apple-xcframework": "libhop.xcframework.zip",
    "aarch64-apple-darwin": "libhop-aarch64-apple-darwin.tar.gz",
    "x86_64-apple-darwin": "libhop-x86_64-apple-darwin.tar.gz",
    "aarch64-linux-android": "libhop-aarch64-linux-android.tar.gz",
    "armv7-linux-androideabi": "libhop-armv7-linux-androideabi.tar.gz",
    "i686-linux-android": "libhop-i686-linux-android.tar.gz",
    "x86_64-linux-android": "libhop-x86_64-linux-android.tar.gz",
    "xtensa-esp32-espidf": "libhop-xtensa-esp32-espidf.tar.gz",
    "xtensa-esp32s2-espidf": "libhop-xtensa-esp32s2-espidf.tar.gz",
    "xtensa-esp32s3-espidf": "libhop-xtensa-esp32s3-espidf.tar.gz",
    "riscv32imc-esp-espidf": "libhop-riscv32imc-esp-espidf.tar.gz",
    "riscv32imac-esp-espidf": "libhop-riscv32imac-esp-espidf.tar.gz",
    "wasm32-unknown-unknown": "libhop-wasm32-unknown-unknown.tar.gz",
}
# Releases up to this version were signed before libhop shipped for wasm32, so their bundles may lack
# that one target and must still verify. `create` always requires the full table.
LAST_VERSION_WITHOUT_WASM = (0, 1, 0)
PARTIAL_ARTIFACT_TARGETS = {
    "native-linux-x86_64-unknown-linux-gnu": ("x86_64-unknown-linux-gnu",),
    "native-linux-aarch64-unknown-linux-gnu": ("aarch64-unknown-linux-gnu",),
    "native-apple": ("apple-xcframework", "aarch64-apple-darwin", "x86_64-apple-darwin"),
    "native-android": (
        "aarch64-linux-android",
        "armv7-linux-androideabi",
        "i686-linux-android",
        "x86_64-linux-android",
    ),
    "native-embedded": (
        "xtensa-esp32-espidf",
        "xtensa-esp32s2-espidf",
        "xtensa-esp32s3-espidf",
        "riscv32imc-esp-espidf",
        "riscv32imac-esp-espidf",
    ),
    "native-wasm": ("wasm32-unknown-unknown",),
}
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
TAG_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+$")
TARGET_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:+-]*$")
FILENAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*\.(?:tar\.gz|zip)$")
MAX_FILES = 20_000
MAX_EXPANDED_BYTES = 4 * 1024 * 1024 * 1024


class ArtifactError(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise ArtifactError(message)


def exact_keys(value, expected, label):
    require(isinstance(value, dict), f"{label} must be an object")
    actual = set(value)
    expected = set(expected)
    require(actual == expected, f"{label} fields differ: missing={sorted(expected - actual)} extra={sorted(actual - expected)}")


def digest_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def safe_relative(raw, label="archive path"):
    require(isinstance(raw, str) and raw, f"{label} is empty")
    require("\\" not in raw and "\x00" not in raw, f"{label} is malformed: {raw!r}")
    path = PurePosixPath(raw)
    require(not path.is_absolute(), f"{label} is absolute: {raw!r}")
    require(all(part not in ("", ".", "..") for part in path.parts), f"{label} traverses its root: {raw!r}")
    require(path.as_posix() == raw, f"{label} is not normalized: {raw!r}")
    return path


def file_mode(mode):
    return "0755" if mode & 0o111 else "0644"


def archive_entries(path, expected_format=None):
    path = Path(path)
    archive_format = "tar.gz" if path.name.endswith(".tar.gz") else "zip" if path.suffix == ".zip" else None
    require(archive_format is not None, f"unsupported archive extension: {path.name}")
    if expected_format:
        require(archive_format == expected_format, f"archive format mismatch for {path.name}")
    entries = []
    seen = set()
    expanded = 0
    if archive_format == "tar.gz":
        try:
            source = tarfile.open(path, "r:gz")
        except (tarfile.TarError, OSError) as error:
            raise ArtifactError(f"invalid tar archive {path.name}: {error}") from error
        with source:
            members = source.getmembers()
            require(len(members) <= MAX_FILES, f"archive has too many entries: {path.name}")
            for member in members:
                require(member.isfile(), f"archive contains a non-file entry: {member.name!r}")
                relative = safe_relative(member.name)
                require(relative.as_posix() not in seen, f"archive contains a duplicate path: {member.name!r}")
                seen.add(relative.as_posix())
                expanded += member.size
                require(expanded <= MAX_EXPANDED_BYTES, f"archive expands beyond the size limit: {path.name}")
                extracted = source.extractfile(member)
                require(extracted is not None, f"archive member cannot be read: {member.name!r}")
                payload = extracted.read()
                require(len(payload) == member.size, f"archive member size changed while reading: {member.name!r}")
                entries.append(
                    {
                        "path": relative.as_posix(),
                        "sha256": hashlib.sha256(payload).hexdigest(),
                        "size": len(payload),
                        "mode": file_mode(member.mode),
                    }
                )
    else:
        try:
            source = zipfile.ZipFile(path)
        except (zipfile.BadZipFile, OSError) as error:
            raise ArtifactError(f"invalid zip archive {path.name}: {error}") from error
        with source:
            infos = source.infolist()
            require(len(infos) <= MAX_FILES, f"archive has too many entries: {path.name}")
            for info in infos:
                require(not info.is_dir(), f"archive contains a directory entry: {info.filename!r}")
                mode = (info.external_attr >> 16) & 0o777777
                require(not stat.S_ISLNK(mode), f"archive contains a symlink: {info.filename!r}")
                relative = safe_relative(info.filename)
                require(relative.as_posix() not in seen, f"archive contains a duplicate path: {info.filename!r}")
                seen.add(relative.as_posix())
                expanded += info.file_size
                require(expanded <= MAX_EXPANDED_BYTES, f"archive expands beyond the size limit: {path.name}")
                payload = source.read(info)
                require(len(payload) == info.file_size, f"archive member size changed while reading: {info.filename!r}")
                entries.append(
                    {
                        "path": relative.as_posix(),
                        "sha256": hashlib.sha256(payload).hexdigest(),
                        "size": len(payload),
                        "mode": file_mode(mode),
                    }
                )
    entries.sort(key=lambda item: item["path"])
    require(entries, f"archive is empty: {path.name}")
    return archive_format, entries


def release_inventories(version):
    """The {target: filename} tables a signed bundle of this version may carry."""
    if tuple(map(int, version.split("."))) > LAST_VERSION_WITHOUT_WASM:
        return (NATIVE_TARGET_FILENAMES,)
    without_wasm = dict(NATIVE_TARGET_FILENAMES)
    del without_wasm["wasm32-unknown-unknown"]
    return (NATIVE_TARGET_FILENAMES, without_wasm)


def validate_manifest(value):
    exact_keys(value, ("schema", "version", "tag", "repository", "source_sha", "builder", "artifacts"), "manifest")
    require(value["schema"] == SCHEMA, "manifest schema is unsupported")
    require(isinstance(value["version"], str) and VERSION_RE.fullmatch(value["version"]), "manifest version is invalid")
    require(value["tag"] == "v" + value["version"] and TAG_RE.fullmatch(value["tag"]), "manifest tag does not match version")
    require(value["repository"] == CANONICAL_REPOSITORY, "manifest repository is not canonical")
    require(isinstance(value["source_sha"], str) and SHA_RE.fullmatch(value["source_sha"]), "manifest source SHA is invalid")
    builder = value["builder"]
    exact_keys(builder, ("repository", "workflow", "run_id", "run_attempt", "identity"), "builder")
    require(builder["repository"] == CANONICAL_GITHUB_REPOSITORY, "builder repository is not canonical")
    require(builder["workflow"] == NATIVE_WORKFLOW, "builder workflow is not canonical")
    require(isinstance(builder["run_id"], int) and builder["run_id"] > 0, "builder run ID is invalid")
    require(isinstance(builder["run_attempt"], int) and builder["run_attempt"] > 0, "builder run attempt is invalid")
    expected_identity = f"https://github.com/{CANONICAL_GITHUB_REPOSITORY}/actions/runs/{builder['run_id']}"
    require(builder["identity"] == expected_identity, "builder identity does not match run ID")
    artifacts = value["artifacts"]
    require(isinstance(artifacts, list) and artifacts, "manifest artifacts are empty")
    targets = set()
    filenames = set()
    for index, artifact in enumerate(artifacts):
        label = f"artifact[{index}]"
        exact_keys(artifact, ("target", "filename", "sha256", "size", "archive"), label)
        require(isinstance(artifact["target"], str) and TARGET_RE.fullmatch(artifact["target"]), f"{label} target is invalid")
        require(artifact["target"] not in targets, f"duplicate artifact target: {artifact['target']}")
        targets.add(artifact["target"])
        require(isinstance(artifact["filename"], str) and FILENAME_RE.fullmatch(artifact["filename"]), f"{label} filename is invalid")
        require(artifact["filename"] not in filenames, f"duplicate artifact filename: {artifact['filename']}")
        filenames.add(artifact["filename"])
        require(isinstance(artifact["sha256"], str) and SHA256_RE.fullmatch(artifact["sha256"]), f"{label} SHA-256 is invalid")
        require(isinstance(artifact["size"], int) and artifact["size"] > 0, f"{label} size is invalid")
        archive = artifact["archive"]
        exact_keys(archive, ("format", "files"), f"{label}.archive")
        require(archive["format"] in ("tar.gz", "zip"), f"{label} archive format is invalid")
        require(artifact["filename"].endswith("." + archive["format"]), f"{label} extension does not match archive format")
        require(isinstance(archive["files"], list) and archive["files"], f"{label} archive file list is empty")
        paths = set()
        for file_index, entry in enumerate(archive["files"]):
            entry_label = f"{label}.archive.files[{file_index}]"
            exact_keys(entry, ("path", "sha256", "size", "mode"), entry_label)
            relative = safe_relative(entry["path"], entry_label + ".path").as_posix()
            require(relative not in paths, f"duplicate archive member in manifest: {relative}")
            paths.add(relative)
            require(isinstance(entry["sha256"], str) and SHA256_RE.fullmatch(entry["sha256"]), f"{entry_label} SHA-256 is invalid")
            require(isinstance(entry["size"], int) and entry["size"] >= 0, f"{entry_label} size is invalid")
            require(entry["mode"] in ("0644", "0755"), f"{entry_label} mode is invalid")
    actual_inventory = {artifact["target"]: artifact["filename"] for artifact in artifacts}
    require(
        actual_inventory in release_inventories(value["version"]),
        "manifest does not contain the canonical native target inventory",
    )
    return value


def load_manifest(path):
    try:
        value = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ArtifactError(f"manifest cannot be loaded: {error}") from error
    return validate_manifest(value)


def verify_signature(manifest, signature, public_key):
    manifest = Path(manifest)
    signature = Path(signature)
    public_key = Path(public_key)
    require(signature.is_file() and signature.stat().st_size > 0, "detached manifest signature is missing")
    require(public_key.is_file() and public_key.stat().st_size > 0, "trusted manifest public key is missing")
    result = subprocess.run(
        ["openssl", "dgst", "-sha256", "-verify", str(public_key), "-signature", str(signature), str(manifest)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        text=True,
    )
    require(result.returncode == 0, "manifest signature is invalid")


def select_artifact(manifest, target):
    matches = [artifact for artifact in manifest["artifacts"] if artifact["target"] == target]
    require(len(matches) == 1, f"target must resolve to exactly one artifact: {target!r}")
    return matches[0]


def verify_artifact(artifact, directory):
    path = Path(directory) / artifact["filename"]
    require(path.is_file() and not path.is_symlink(), f"artifact is missing: {artifact['filename']}")
    require(path.stat().st_size == artifact["size"], f"artifact size mismatch: {artifact['filename']}")
    require(digest_file(path) == artifact["sha256"], f"artifact SHA-256 mismatch: {artifact['filename']}")
    archive_format, entries = archive_entries(path, artifact["archive"]["format"])
    require(archive_format == artifact["archive"]["format"], f"artifact archive format mismatch: {artifact['filename']}")
    require(entries == artifact["archive"]["files"], f"artifact archive contents mismatch: {artifact['filename']}")
    return path


def verify_release(
    manifest_path,
    signature,
    public_key,
    directory,
    target=None,
    strict=False,
    expected_source_sha=None,
    expected_tag=None,
    expected_run_id=None,
    expected_run_attempt=None,
    provenance_bundle=None,
):
    verify_signature(manifest_path, signature, public_key)
    manifest = load_manifest(manifest_path)
    if expected_source_sha is not None:
        require(manifest["source_sha"] == expected_source_sha, "manifest source SHA is not the authorized source")
    if expected_tag is not None:
        require(manifest["tag"] == expected_tag, "manifest tag is not the requested release")
    if expected_run_id is not None:
        require(manifest["builder"]["run_id"] == expected_run_id, "manifest builder run ID is not the downloaded run")
    if expected_run_attempt is not None:
        require(
            manifest["builder"]["run_attempt"] == expected_run_attempt,
            "manifest builder run attempt is not the downloaded attempt",
        )
    artifacts = [select_artifact(manifest, target)] if target else manifest["artifacts"]
    for artifact in artifacts:
        verify_artifact(artifact, directory)
    if provenance_bundle is not None:
        provenance_bundle = Path(provenance_bundle)
        require(provenance_bundle.name == PROVENANCE_FILENAME, "provenance bundle filename is not canonical")
        require(
            provenance_bundle.parent.resolve() == Path(directory).resolve(),
            "provenance bundle is outside the release directory",
        )
        require(
            provenance_bundle.is_file() and not provenance_bundle.is_symlink() and provenance_bundle.stat().st_size > 0,
            "provenance bundle is missing",
        )
    if strict:
        expected = {artifact["filename"] for artifact in manifest["artifacts"]}
        expected.update({Path(manifest_path).name, Path(signature).name})
        if provenance_bundle is not None:
            expected.add(provenance_bundle.name)
        actual = {path.name for path in Path(directory).iterdir() if path.is_file()}
        require(actual == expected, f"release bundle files differ: missing={sorted(expected - actual)} extra={sorted(actual - expected)}")
    return manifest


def attestation_subjects(manifest, manifest_path, signature, directory):
    directory = Path(directory).resolve()
    paths = [Path(manifest_path), Path(signature)]
    paths.extend(directory / artifact["filename"] for artifact in manifest["artifacts"])
    subjects = []
    names = set()
    for path in paths:
        require(path.parent.resolve() == directory, f"attestation subject is outside the release directory: {path}")
        require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0, f"attestation subject is missing: {path.name}")
        require(path.name not in names, f"duplicate attestation subject: {path.name}")
        names.add(path.name)
        subjects.append({"name": path.name, "digest": {"sha256": digest_file(path)}})
    return sorted(subjects, key=lambda subject: subject["name"])


def expected_attestation_subjects(manifest, manifest_path, signature):
    subjects = []
    names = set()
    for path in (Path(manifest_path), Path(signature)):
        require(path.is_file() and not path.is_symlink() and path.stat().st_size > 0, f"attestation subject is missing: {path.name}")
        require(path.name not in names, f"duplicate attestation subject: {path.name}")
        names.add(path.name)
        subjects.append({"name": path.name, "digest": {"sha256": digest_file(path)}})
    for artifact in manifest["artifacts"]:
        require(artifact["filename"] not in names, f"duplicate attestation subject: {artifact['filename']}")
        names.add(artifact["filename"])
        subjects.append({"name": artifact["filename"], "digest": {"sha256": artifact["sha256"]}})
    return sorted(subjects, key=lambda subject: subject["name"])


def validate_provenance_result(manifest, expected_subjects, value):
    require(isinstance(value, list) and len(value) == 1, "provenance verification result must contain one attestation")
    result = value[0].get("verificationResult") if isinstance(value[0], dict) else None
    require(isinstance(result, dict), "provenance verification result is malformed")
    signature = result.get("signature")
    certificate = signature.get("certificate") if isinstance(signature, dict) else None
    require(isinstance(certificate, dict), "provenance signing certificate is missing")
    expected_invocation = (
        f"https://github.com/{CANONICAL_GITHUB_REPOSITORY}/actions/runs/"
        f"{manifest['builder']['run_id']}/attempts/{manifest['builder']['run_attempt']}"
    )
    expected_certificate = {
        "subjectAlternativeName": NATIVE_CERT_IDENTITY,
        "buildSignerURI": NATIVE_CERT_IDENTITY,
        "buildSignerDigest": manifest["source_sha"],
        "runnerEnvironment": "github-hosted",
        "sourceRepositoryURI": CANONICAL_REPOSITORY,
        "sourceRepositoryDigest": manifest["source_sha"],
        "sourceRepositoryRef": "refs/heads/main",
        "buildConfigURI": NATIVE_CERT_IDENTITY,
        "buildConfigDigest": manifest["source_sha"],
        "buildTrigger": "push",
        "runInvocationURI": expected_invocation,
    }
    for field, expected in expected_certificate.items():
        require(certificate.get(field) == expected, f"provenance certificate {field} is wrong")
    statement = result.get("statement")
    require(isinstance(statement, dict), "provenance statement is missing")
    require(statement.get("predicateType") == SLSA_PROVENANCE_TYPE, "provenance predicate type is wrong")
    subjects = statement.get("subject")
    require(isinstance(subjects, list), "provenance subjects are missing")
    actual_subjects = []
    for index, subject in enumerate(subjects):
        exact_keys(subject, ("name", "digest"), f"provenance subject[{index}]")
        require(isinstance(subject["name"], str) and subject["name"], f"provenance subject[{index}] name is invalid")
        exact_keys(subject["digest"], ("sha256",), f"provenance subject[{index}].digest")
        require(SHA256_RE.fullmatch(subject["digest"]["sha256"]), f"provenance subject[{index}] digest is invalid")
        actual_subjects.append(subject)
    require(
        sorted(actual_subjects, key=lambda subject: subject["name"]) == expected_subjects,
        "provenance subjects differ from the signed release inventory",
    )

    predicate = statement.get("predicate")
    require(isinstance(predicate, dict), "provenance predicate is missing")
    build = predicate.get("buildDefinition")
    require(isinstance(build, dict), "provenance build definition is missing")
    require(build.get("buildType") == GITHUB_WORKFLOW_BUILD_TYPE, "provenance build type is wrong")
    external = build.get("externalParameters")
    workflow = external.get("workflow") if isinstance(external, dict) else None
    require(
        workflow == {"ref": "refs/heads/main", "repository": CANONICAL_REPOSITORY, "path": NATIVE_WORKFLOW},
        "provenance workflow identity is wrong",
    )
    internal = build.get("internalParameters")
    github = internal.get("github") if isinstance(internal, dict) else None
    require(isinstance(github, dict), "provenance GitHub parameters are missing")
    require(github.get("event_name") == "push", "provenance event is not push")
    require(github.get("runner_environment") == "github-hosted", "provenance runner is not GitHub-hosted")
    require(
        build.get("resolvedDependencies")
        == [{"uri": f"git+{CANONICAL_REPOSITORY}@refs/heads/main", "digest": {"gitCommit": manifest["source_sha"]}}],
        "provenance source dependency is wrong",
    )
    details = predicate.get("runDetails")
    require(isinstance(details, dict), "provenance run details are missing")
    require(details.get("builder") == {"id": NATIVE_CERT_IDENTITY}, "provenance builder identity is wrong")
    require(
        details.get("metadata") == {"invocationId": expected_invocation},
        "provenance invocation identity is wrong",
    )


def verify_sigstore_provenance(manifest, manifest_path, signature, provenance_bundle, expected_subjects=None):
    provenance_bundle = Path(provenance_bundle)
    require(provenance_bundle.name == PROVENANCE_FILENAME, "provenance bundle filename is not canonical")
    require(
        provenance_bundle.parent.resolve() == Path(manifest_path).resolve().parent,
        "provenance bundle is outside the release directory",
    )
    require(
        provenance_bundle.is_file() and not provenance_bundle.is_symlink() and provenance_bundle.stat().st_size > 0,
        "provenance bundle is missing",
    )
    if expected_subjects is None:
        expected_subjects = expected_attestation_subjects(manifest, manifest_path, signature)
    command = [
        "gh",
        "attestation",
        "verify",
        str(Path(manifest_path).resolve()),
        "--bundle",
        str(provenance_bundle.resolve()),
        "--repo",
        CANONICAL_GITHUB_REPOSITORY,
        "--predicate-type",
        SLSA_PROVENANCE_TYPE,
        "--cert-identity",
        NATIVE_CERT_IDENTITY,
        "--source-digest",
        manifest["source_sha"],
        "--source-ref",
        "refs/heads/main",
        "--deny-self-hosted-runners",
        "--format",
        "json",
    ]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, text=True)
    require(result.returncode == 0, f"Sigstore provenance verification failed: {result.stderr.strip()}")
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ArtifactError("Sigstore provenance verification returned invalid JSON") from error
    validate_provenance_result(manifest, expected_subjects, value)


def verify_provenance(args):
    manifest = verify_release(
        args.manifest,
        args.signature,
        args.public_key,
        args.directory,
        strict=True,
        expected_source_sha=args.source_sha,
        expected_tag=args.tag,
        expected_run_id=args.run_id,
        expected_run_attempt=args.run_attempt,
        provenance_bundle=args.provenance_bundle,
    )
    expected_subjects = attestation_subjects(manifest, args.manifest, args.signature, args.directory)
    verify_sigstore_provenance(
        manifest,
        args.manifest,
        args.signature,
        args.provenance_bundle,
        expected_subjects,
    )


def safe_extract(archive, destination):
    archive = Path(archive)
    destination = Path(destination)
    require(not destination.exists() or (destination.is_dir() and not any(destination.iterdir())), "extraction destination must be absent or empty")
    destination.mkdir(parents=True, exist_ok=True)
    archive_format, expected = archive_entries(archive)
    if archive_format == "tar.gz":
        with tarfile.open(archive, "r:gz") as source:
            members = {member.name: member for member in source.getmembers()}
            for entry in expected:
                target = destination.joinpath(*PurePosixPath(entry["path"]).parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                payload = source.extractfile(members[entry["path"]]).read()
                target.write_bytes(payload)
                target.chmod(int(entry["mode"], 8))
    else:
        with zipfile.ZipFile(archive) as source:
            for entry in expected:
                target = destination.joinpath(*PurePosixPath(entry["path"]).parts)
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(source.read(entry["path"]))
                target.chmod(int(entry["mode"], 8))
    return expected


def deterministic_files(root, requested):
    root = Path(root).resolve()
    require(root.is_dir(), f"archive root is not a directory: {root}")
    selected = []
    for raw in requested or ["."]:
        relative = safe_relative(raw, "requested archive path") if raw != "." else PurePosixPath()
        path = root.joinpath(*relative.parts)
        require(path.exists(), f"requested archive path is missing: {raw}")
        if path.is_symlink():
            raise ArtifactError(f"archive input contains a symlink: {raw}")
        if path.is_file():
            selected.append(path)
        else:
            selected.extend(candidate for candidate in path.rglob("*") if candidate.is_file())
    unique = {}
    for path in selected:
        require(not path.is_symlink(), f"archive input contains a symlink: {path}")
        relative = path.relative_to(root).as_posix()
        safe_relative(relative)
        unique[relative] = path
    require(unique, "archive input contains no files")
    return [(relative, unique[relative]) for relative in sorted(unique)]


def pack_archive(root, requested, output, archive_format):
    output = Path(output)
    require(not output.exists(), f"archive output already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    files = deterministic_files(root, requested)
    if archive_format == "tar.gz":
        with output.open("wb") as raw:
            with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as compressed:
                with tarfile.open(fileobj=compressed, mode="w", format=tarfile.PAX_FORMAT) as archive:
                    for relative, path in files:
                        payload = path.read_bytes()
                        info = tarfile.TarInfo(relative)
                        info.size = len(payload)
                        info.mode = int(file_mode(path.stat().st_mode), 8)
                        info.uid = 0
                        info.gid = 0
                        info.uname = ""
                        info.gname = ""
                        info.mtime = 0
                        archive.addfile(info, fileobj=__import__("io").BytesIO(payload))
    elif archive_format == "zip":
        with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for relative, path in files:
                info = zipfile.ZipInfo(relative, (1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.create_system = 3
                info.external_attr = int(file_mode(path.stat().st_mode), 8) << 16
                archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    else:
        raise ArtifactError(f"unsupported archive format: {archive_format}")
    archive_entries(output, archive_format)


def create_manifest(args):
    require(args.tag == "v" + args.version, "tag does not match version")
    require(args.repository == CANONICAL_REPOSITORY, "repository must be canonical")
    require(args.builder_repository == CANONICAL_GITHUB_REPOSITORY, "builder repository must be canonical")
    require(args.workflow == NATIVE_WORKFLOW, "builder workflow must be canonical")
    artifacts = []
    for specification in args.artifact:
        require("=" in specification, f"artifact must be TARGET=PATH: {specification!r}")
        target, raw_path = specification.split("=", 1)
        require(TARGET_RE.fullmatch(target), f"artifact target is invalid: {target!r}")
        path = Path(raw_path).resolve()
        require(path.is_file(), f"artifact file is missing: {path}")
        archive_format, entries = archive_entries(path)
        artifacts.append(
            {
                "target": target,
                "filename": path.name,
                "sha256": digest_file(path),
                "size": path.stat().st_size,
                "archive": {"format": archive_format, "files": entries},
            }
        )
    artifacts.sort(key=lambda artifact: artifact["target"])
    value = {
        "schema": SCHEMA,
        "version": args.version,
        "tag": args.tag,
        "repository": args.repository,
        "source_sha": args.source_sha,
        "builder": {
            "repository": args.builder_repository,
            "workflow": args.workflow,
            "run_id": args.run_id,
            "run_attempt": args.run_attempt,
            "identity": f"https://github.com/{args.builder_repository}/actions/runs/{args.run_id}",
        },
        "artifacts": artifacts,
    }
    validate_manifest(value)
    require(len(artifacts) == len(NATIVE_TARGET_FILENAMES), "a new bundle must carry every canonical native target")
    output = Path(args.output)
    require(not output.exists(), f"manifest output already exists: {output}")
    output.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def safe_extract_zip(archive, destination):
    destination = Path(destination)
    require(not destination.exists(), f"download destination already exists: {destination}")
    destination.mkdir(parents=True)
    with zipfile.ZipFile(archive) as source:
        infos = source.infolist()
        require(infos and len(infos) <= MAX_FILES, "GitHub artifact zip is empty or oversized")
        seen = set()
        expanded = 0
        for info in infos:
            require(not info.is_dir(), f"GitHub artifact contains a directory entry: {info.filename!r}")
            mode = (info.external_attr >> 16) & 0o777777
            require(not stat.S_ISLNK(mode), f"GitHub artifact contains a symlink: {info.filename!r}")
            relative = safe_relative(info.filename)
            require(relative.as_posix() not in seen, f"GitHub artifact contains a duplicate path: {info.filename!r}")
            seen.add(relative.as_posix())
            expanded += info.file_size
            require(expanded <= MAX_EXPANDED_BYTES, "GitHub artifact zip expands beyond the size limit")
            target = destination.joinpath(*relative.parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            payload = source.read(info)
            require(len(payload) == info.file_size, f"GitHub artifact member size changed while reading: {info.filename!r}")
            target.write_bytes(payload)


def gh_json(path):
    result = subprocess.run(["gh", "api", path], check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    require(result.returncode == 0, f"GitHub API request failed for {path}: {result.stderr.strip()}")
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ArtifactError(f"GitHub API returned invalid JSON for {path}") from error


def select_partial_artifacts(listing, source_sha, run_attempt):
    require(SHA_RE.fullmatch(source_sha or ""), "partial artifact source SHA is invalid")
    require(isinstance(run_attempt, int) and run_attempt > 0, "partial artifact run attempt is invalid")
    require(isinstance(listing, dict), "partial artifact listing is malformed")
    artifacts = listing.get("artifacts")
    require(isinstance(artifacts, list), "partial artifact list is missing")
    require(listing.get("total_count") == len(artifacts) and len(artifacts) <= 100, "partial artifact listing is incomplete")
    selected = []
    selected_ids = set()
    for base, targets in PARTIAL_ARTIFACT_TARGETS.items():
        pattern = re.compile(rf"^{re.escape(base)}-{source_sha}-([1-9][0-9]*)$")
        matching = []
        for artifact in artifacts:
            if not isinstance(artifact, dict) or not isinstance(artifact.get("name"), str):
                continue
            match = pattern.fullmatch(artifact["name"])
            if match:
                matching.append((int(match.group(1)), artifact))
        require(matching, f"partial artifact is missing: {base}")
        require(all(attempt <= run_attempt for attempt, _artifact in matching), f"partial artifact has a future attempt: {base}")
        newest_attempt = max(attempt for attempt, _artifact in matching)
        newest = [artifact for attempt, artifact in matching if attempt == newest_attempt]
        require(len(newest) == 1, f"partial artifact attempt is ambiguous: {base}")
        artifact = newest[0]
        require(not artifact.get("expired"), f"partial artifact has expired: {base}")
        artifact_id = artifact.get("id")
        require(isinstance(artifact_id, int) and artifact_id > 0, f"partial artifact ID is invalid: {base}")
        require(artifact_id not in selected_ids, f"partial artifact ID is duplicated: {base}")
        selected_ids.add(artifact_id)
        expected_files = {NATIVE_TARGET_FILENAMES[target] for target in targets}
        selected.append((base, newest_attempt, artifact, expected_files))
    return selected


def download_partials(args):
    require(args.repository == CANONICAL_GITHUB_REPOSITORY, "partial artifact repository must be canonical")
    require(args.run_id > 0, "partial artifact workflow run ID is invalid")
    run = gh_json(f"/repos/{args.repository}/actions/runs/{args.run_id}")
    require(run.get("id") == args.run_id, "partial artifact workflow run ID changed")
    require(run.get("run_attempt") == args.run_attempt, "partial artifact workflow run attempt changed")
    require(run.get("head_sha") == args.source_sha, "partial artifact workflow source SHA is wrong")
    require(run.get("head_branch") == "main", "partial artifact workflow branch is wrong")
    require(run.get("event") == "push", "partial artifact workflow event is wrong")
    require(run.get("path") == NATIVE_WORKFLOW, "partial artifact workflow path is wrong")
    repository = run.get("repository")
    require(
        isinstance(repository, dict) and repository.get("full_name") == CANONICAL_GITHUB_REPOSITORY,
        "partial artifact workflow repository is wrong",
    )
    listing = gh_json(f"/repos/{args.repository}/actions/runs/{args.run_id}/artifacts?per_page=100")
    selected = select_partial_artifacts(listing, args.source_sha, args.run_attempt)
    output = Path(args.output).resolve()
    require(not output.exists(), "partial artifact output already exists")
    with tempfile.TemporaryDirectory(prefix="hop-native-partials-") as temporary:
        temporary = Path(temporary)
        combined = temporary / "combined"
        combined.mkdir()
        for base, attempt, artifact, expected_files in selected:
            archive = temporary / f"{artifact['id']}.zip"
            with archive.open("wb") as destination:
                result = subprocess.run(
                    ["gh", "api", f"/repos/{args.repository}/actions/artifacts/{artifact['id']}/zip"],
                    check=False,
                    stdout=destination,
                    stderr=subprocess.PIPE,
                )
            require(
                result.returncode == 0,
                f"partial artifact download failed for {base}: {result.stderr.decode('utf-8', 'replace').strip()}",
            )
            extracted = temporary / f"extracted-{artifact['id']}"
            safe_extract_zip(archive, extracted)
            files = [path for path in extracted.rglob("*") if path.is_file()]
            require(all(path.parent == extracted for path in files), f"partial artifact contains a nested path: {base}")
            actual_files = {path.name for path in files}
            require(actual_files == expected_files, f"partial artifact files differ for {base}")
            for path in files:
                destination = combined / path.name
                require(not destination.exists(), f"partial artifact file is duplicated: {path.name}")
                shutil.copy2(path, destination)
            print(f"selected native partial: group={base} attempt={attempt} artifact_id={artifact['id']}")
        require(
            {path.name for path in combined.iterdir()} == set(NATIVE_TARGET_FILENAMES.values()),
            "combined partial artifact inventory is incomplete",
        )
        shutil.copytree(combined, output)


def select_ci_run(runs_response, source_sha):
    require(isinstance(runs_response, dict), "CI workflow run response is malformed")
    runs = runs_response.get("workflow_runs")
    require(isinstance(runs, list), "CI workflow run list is missing")
    require(runs_response.get("total_count") == len(runs) and len(runs) <= 100, "CI workflow run list is incomplete")
    matches = [
        run
        for run in runs
        if isinstance(run, dict)
        and run.get("head_sha") == source_sha
        and run.get("head_branch") == "main"
        and run.get("event") == "push"
        and run.get("path") == CI_WORKFLOW
    ]
    require(len(matches) == 1, f"source must have exactly one canonical CI run, found {len(matches)}")
    run = matches[0]
    require(isinstance(run.get("id"), int) and run["id"] > 0, "source CI run ID is invalid")
    require(isinstance(run.get("run_attempt"), int) and run["run_attempt"] > 0, "source CI run attempt is invalid")
    for label in ("repository", "head_repository"):
        repository = run.get(label)
        require(
            isinstance(repository, dict) and repository.get("full_name") == CANONICAL_GITHUB_REPOSITORY,
            f"source CI {label} is not canonical",
        )
    return run


def validate_ci_authorization(runs_response, jobs_response, source_sha):
    run = select_ci_run(runs_response, source_sha)
    require(run.get("status") == "completed" and run.get("conclusion") == "success", "source CI run is not successful")

    require(isinstance(jobs_response, dict), "CI workflow jobs response is malformed")
    jobs = jobs_response.get("jobs")
    require(isinstance(jobs, list), "CI workflow jobs are missing")
    require(jobs_response.get("total_count") == len(jobs) and len(jobs) <= 100, "CI workflow jobs list is incomplete")
    for name in CI_AUTHORIZATION_JOBS:
        matching = [job for job in jobs if isinstance(job, dict) and job.get("name") == name]
        require(len(matching) == 1, f"CI authorization job must appear once: {name}")
        job = matching[0]
        require(job.get("status") == "completed" and job.get("conclusion") == "success", f"CI authorization job failed: {name}")
        require(job.get("head_sha") == source_sha, f"CI authorization job has the wrong source SHA: {name}")
        require(job.get("run_attempt") == run["run_attempt"], f"CI authorization job has a stale run attempt: {name}")
    return run


def authorize_ci(args):
    require(SHA_RE.fullmatch(args.source_sha or ""), "source SHA is invalid")
    query = (
        f"/repos/{CANONICAL_GITHUB_REPOSITORY}/actions/workflows/ci.yml/runs"
        f"?head_sha={args.source_sha}&branch=main&event=push&per_page=100"
    )
    runs = gh_json(query)
    selected = select_ci_run(runs, args.source_sha)
    watched = subprocess.run(
        ["gh", "run", "watch", str(selected["id"]), "--repo", CANONICAL_GITHUB_REPOSITORY, "--exit-status"],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    require(watched.returncode == 0, f"source CI run did not succeed: {watched.stderr.strip()}")
    runs = gh_json(query)
    selected = select_ci_run(runs, args.source_sha)
    jobs = gh_json(
        f"/repos/{CANONICAL_GITHUB_REPOSITORY}/actions/runs/{selected['id']}/jobs?filter=latest&per_page=100"
    )
    run = validate_ci_authorization(runs, jobs, args.source_sha)
    print(f"authorized native source from CI run {run['id']} attempt {run['run_attempt']}")


def download_github(args):
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repository), "GitHub repository is invalid")
    require(args.run_id > 0, "native artifact run ID is invalid")
    require(args.run_attempt > 0, "native artifact run attempt is invalid")
    require(SHA_RE.fullmatch(args.source_sha), "expected source SHA is invalid")
    run = gh_json(f"/repos/{args.repository}/actions/runs/{args.run_id}")
    require(run.get("id") == args.run_id, "GitHub workflow run ID changed")
    require(run.get("run_attempt") == args.run_attempt, "GitHub workflow run attempt changed")
    require(run.get("display_title") == f"Native artifacts for {args.source_sha}", "GitHub workflow run source identity is wrong")
    require(run.get("head_branch") == "main", "GitHub workflow run branch is wrong")
    require(run.get("path") == NATIVE_WORKFLOW, "GitHub workflow run path is wrong")
    require(run.get("event") == "push", "GitHub workflow run event is wrong")
    require(run.get("status") == "completed" and run.get("conclusion") == "success", "GitHub workflow run is not successful")
    listing = gh_json(f"/repos/{args.repository}/actions/runs/{args.run_id}/artifacts?per_page=100")
    artifacts = listing.get("artifacts", [])
    require(
        isinstance(artifacts, list) and listing.get("total_count") == len(artifacts),
        "GitHub artifact listing is incomplete or malformed",
    )
    artifact_name = args.artifact_name or f"native-release-bundle-{args.run_attempt}"
    matches = [item for item in artifacts if item.get("name") == artifact_name]
    require(len(matches) == 1, f"native workflow must contain exactly one {artifact_name!r} artifact")
    artifact = matches[0]
    require(not artifact.get("expired"), "native workflow artifact has expired")
    artifact_id = artifact.get("id")
    require(isinstance(artifact_id, int) and artifact_id > 0, "native workflow artifact ID is invalid")
    with tempfile.TemporaryDirectory(prefix="hop-native-download-") as temporary:
        archive = Path(temporary) / "artifact.zip"
        with archive.open("wb") as output:
            result = subprocess.run(
                ["gh", "api", f"/repos/{args.repository}/actions/artifacts/{artifact_id}/zip"],
                check=False,
                stdout=output,
                stderr=subprocess.PIPE,
            )
        require(result.returncode == 0, f"GitHub artifact download failed: {result.stderr.decode('utf-8', 'replace').strip()}")
        safe_extract_zip(archive, args.output)
    print(f"downloaded native workflow artifact: run_id={args.run_id} artifact_id={artifact_id}")


def apple_architecture_value(xcframework):
    xcframework = Path(xcframework).resolve()
    info_path = xcframework / "Info.plist"
    require(info_path.is_file(), "xcframework Info.plist is missing")
    try:
        info = plistlib.loads(info_path.read_bytes())
    except (OSError, plistlib.InvalidFileException) as error:
        raise ArtifactError(f"xcframework Info.plist is invalid: {error}") from error
    libraries = info.get("AvailableLibraries")
    require(isinstance(libraries, list) and libraries, "xcframework has no library slices")
    slices = []
    identifiers = set()
    for library in libraries:
        require(isinstance(library, dict), "xcframework library entry is malformed")
        identifier = library.get("LibraryIdentifier")
        library_path = library.get("LibraryPath")
        architectures = library.get("SupportedArchitectures")
        platform = library.get("SupportedPlatform")
        variant = library.get("SupportedPlatformVariant", "")
        require(isinstance(identifier, str) and identifier not in identifiers, "xcframework library identifier is invalid or duplicated")
        identifiers.add(identifier)
        require(isinstance(library_path, str) and library_path, f"xcframework library path is missing for {identifier}")
        require(isinstance(architectures, list) and architectures and all(isinstance(item, str) for item in architectures), f"xcframework architectures are invalid for {identifier}")
        require(isinstance(platform, str) and platform, f"xcframework platform is invalid for {identifier}")
        binary = xcframework / identifier / library_path
        require(binary.is_file() and not binary.is_symlink(), f"xcframework binary is missing for {identifier}")
        inspected = subprocess.run(
            ["lipo", "-archs", str(binary)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            text=True,
        )
        require(inspected.returncode == 0, f"xcframework binary architectures cannot be inspected for {identifier}")
        binary_architectures = sorted(inspected.stdout.split())
        require(
            binary_architectures == sorted(architectures),
            f"xcframework binary architectures do not match Info.plist for {identifier}",
        )
        slices.append(
            {
                "identifier": identifier,
                "platform": platform,
                "variant": variant,
                "architectures": binary_architectures,
                "binary": f"{identifier}/{library_path}",
                "sha256": digest_file(binary),
                "size": binary.stat().st_size,
            }
        )
    slices.sort(key=lambda item: item["identifier"])
    return {"schema": 1, "xcframework": xcframework.name, "slices": slices}


def write_apple_manifest(args):
    value = apple_architecture_value(args.xcframework)
    output = Path(args.output)
    require(not output.exists(), f"architecture manifest output already exists: {output}")
    output.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def verify_apple_manifest(args):
    expected = apple_architecture_value(args.xcframework)
    try:
        actual = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ArtifactError(f"architecture manifest cannot be loaded: {error}") from error
    require(actual == expected, "xcframework architecture manifest does not match its binaries")
    actual_targets = {
        (item["platform"], item["variant"], tuple(item["architectures"])) for item in actual["slices"]
    }
    required_targets = {
        ("ios", "", ("arm64",)),
        ("ios", "simulator", ("arm64", "x86_64")),
        ("macos", "", ("arm64", "x86_64")),
    }
    require(actual_targets == required_targets, f"xcframework architectures differ: {sorted(actual_targets)}")


def main():
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    pack = subparsers.add_parser("pack")
    pack.add_argument("--root", required=True)
    pack.add_argument("--path", action="append", default=[])
    pack.add_argument("--output", required=True)
    pack.add_argument("--format", choices=("tar.gz", "zip"), required=True)

    create = subparsers.add_parser("create")
    create.add_argument("--output", required=True)
    create.add_argument("--version", required=True)
    create.add_argument("--tag", required=True)
    create.add_argument("--repository", default=CANONICAL_REPOSITORY)
    create.add_argument("--source-sha", required=True)
    create.add_argument("--builder-repository", default=CANONICAL_GITHUB_REPOSITORY)
    create.add_argument("--workflow", default=NATIVE_WORKFLOW)
    create.add_argument("--run-id", type=int, required=True)
    create.add_argument("--run-attempt", type=int, required=True)
    create.add_argument("--artifact", action="append", required=True)

    verify = subparsers.add_parser("verify")
    verify.add_argument("--manifest", required=True)
    verify.add_argument("--signature", required=True)
    verify.add_argument("--public-key", required=True)
    verify.add_argument("--directory", required=True)
    verify.add_argument("--target")
    verify.add_argument("--strict", action="store_true")
    verify.add_argument("--source-sha")
    verify.add_argument("--tag")
    verify.add_argument("--run-id", type=int)
    verify.add_argument("--run-attempt", type=int)
    verify.add_argument("--provenance-bundle")

    provenance = subparsers.add_parser("verify-provenance")
    provenance.add_argument("--manifest", required=True)
    provenance.add_argument("--signature", required=True)
    provenance.add_argument("--public-key", required=True)
    provenance.add_argument("--directory", required=True)
    provenance.add_argument("--provenance-bundle", required=True)
    provenance.add_argument("--source-sha", required=True)
    provenance.add_argument("--tag", required=True)
    provenance.add_argument("--run-id", type=int, required=True)
    provenance.add_argument("--run-attempt", type=int, required=True)

    ci_authorization = subparsers.add_parser("authorize-ci")
    ci_authorization.add_argument("--source-sha", required=True)

    partials = subparsers.add_parser("download-partials")
    partials.add_argument("--repository", default=CANONICAL_GITHUB_REPOSITORY)
    partials.add_argument("--run-id", type=int, required=True)
    partials.add_argument("--run-attempt", type=int, required=True)
    partials.add_argument("--source-sha", required=True)
    partials.add_argument("--output", required=True)

    extract = subparsers.add_parser("extract")
    extract.add_argument("--manifest", required=True)
    extract.add_argument("--signature", required=True)
    extract.add_argument("--public-key", required=True)
    extract.add_argument("--directory", required=True)
    extract.add_argument("--target", required=True)
    extract.add_argument("--destination", required=True)

    download = subparsers.add_parser("download-github")
    download.add_argument("--repository", default=CANONICAL_GITHUB_REPOSITORY)
    download.add_argument("--run-id", type=int, required=True)
    download.add_argument("--run-attempt", type=int, required=True)
    download.add_argument("--source-sha", required=True)
    download.add_argument("--artifact-name")
    download.add_argument("--output", required=True)

    apple_manifest = subparsers.add_parser("apple-manifest")
    apple_manifest.add_argument("--xcframework", required=True)
    apple_manifest.add_argument("--output", required=True)

    apple_verify = subparsers.add_parser("apple-verify")
    apple_verify.add_argument("--xcframework", required=True)
    apple_verify.add_argument("--manifest", required=True)

    args = parser.parse_args()
    try:
        if args.command == "pack":
            pack_archive(args.root, args.path, args.output, args.format)
        elif args.command == "create":
            create_manifest(args)
        elif args.command == "verify":
            verify_release(
                args.manifest,
                args.signature,
                args.public_key,
                args.directory,
                args.target,
                args.strict,
                args.source_sha,
                args.tag,
                args.run_id,
                args.run_attempt,
                args.provenance_bundle,
            )
        elif args.command == "verify-provenance":
            verify_provenance(args)
        elif args.command == "authorize-ci":
            authorize_ci(args)
        elif args.command == "download-partials":
            download_partials(args)
        elif args.command == "extract":
            manifest = verify_release(args.manifest, args.signature, args.public_key, args.directory, args.target)
            artifact = select_artifact(manifest, args.target)
            safe_extract(Path(args.directory) / artifact["filename"], args.destination)
        elif args.command == "download-github":
            download_github(args)
        elif args.command == "apple-manifest":
            write_apple_manifest(args)
        elif args.command == "apple-verify":
            verify_apple_manifest(args)
    except (ArtifactError, OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f"native artifact rejected: {error}") from error


if __name__ == "__main__":
    main()
