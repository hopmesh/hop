#!/usr/bin/env python3
"""Resolve an authorized native release and exact component export commits."""
import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REPOSITORY = "hopmesh/hop"
SHA = re.compile(r"^[0-9a-f]{40}$")
VERSION = re.compile(r"^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
# Older versions were published before the canonical release rail existed.
FIRST_RAIL_VERSION = (0, 0, 4)
# GitHub's release list can trail a release it has just created. On the v0.0.4 cut the journal was
# created, the list did not show it yet, and the run stopped until a person re-ran it. The read back
# waits this many seconds between tries before it calls the journal lost.
JOURNAL_READBACK_DELAYS = (1, 2, 4, 8, 15)
RECORD_MARKER = "hop-release-record"
RECORD_RE = re.compile(r"<!-- hop-release-record\r?\n([^\r\n]+)\r?\n-->")
GO_RELEASE_ASSETS = (
    "native-artifacts.json",
    "native-artifacts.json.sig",
    "native-artifacts.provenance.sigstore.json",
    "libhop-x86_64-unknown-linux-gnu.tar.gz",
    "libhop-aarch64-unknown-linux-gnu.tar.gz",
    "libhop-x86_64-apple-darwin.tar.gz",
    "libhop-aarch64-apple-darwin.tar.gz",
)
WRITES_ALLOWED = False


class ReleaseError(RuntimeError):
    pass


class NativeRunFailure(ReleaseError):
    pass


class NativeRunUnavailable(ReleaseError):
    pass


def run(*args, env=None, cwd=ROOT):
    result = subprocess.run(args, cwd=cwd, env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, check=False)
    if result.returncode:
        raise ReleaseError(f"{args[0]} failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout


def github(path, token=None):
    env = os.environ.copy()
    if token:
        env["GH_TOKEN"] = token
    return json.loads(run("gh", "api", path, env=env))


def git(*args):
    return run("git", *args).decode().strip()


def is_ancestor(sha, main):
    return subprocess.run(["git", "merge-base", "--is-ancestor", sha, main], cwd=ROOT,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def source_version(sha):
    import tomllib
    value = tomllib.loads(run("git", "show", f"{sha}:Cargo.toml").decode())
    return value["workspace"]["package"]["version"]


STABLE_WIRE = "core/hop-core/vectors/stable-wire.json"
WIRE_DECLARATIONS = (
    ("bundle", "core/hop-core/src/bundle.rs", "BUNDLE_VERSION", "bundle_version"),
    ("advert", "core/hop-core/src/discover.rs", "ADVERT_VERSION", "advert_version"),
)


def patch_wire_gate(version, sha):
    """A patch release keeps the wire versions of the stable baseline recorded in its own source."""
    if version.split(".")[2] == "0":
        return
    try:
        baseline = json.loads(run("git", "show", f"{sha}:{STABLE_WIRE}").decode())
    except ValueError as error:
        raise ReleaseError(f"{STABLE_WIRE} is not valid JSON") from error
    if not isinstance(baseline, dict) or not isinstance(baseline.get("release"), str):
        raise ReleaseError(f"{STABLE_WIRE} names no stable release")
    for label, path, constant, key in WIRE_DECLARATIONS:
        recorded = baseline.get(key)
        if type(recorded) is not int:
            raise ReleaseError(f"{STABLE_WIRE} has no integer {key}")
        text = run("git", "show", f"{sha}:{path}").decode()
        declared = re.findall(rf"^pub const {constant}: u8 = ([0-9]+);$", text, re.MULTILINE)
        if len(declared) != 1:
            raise ReleaseError(f"expected exactly one {constant} declaration in {path}")
        if int(declared[0]) != recorded:
            raise ReleaseError(
                f"patch release v{version} changes the {label} wire version: the source declares "
                f"{declared[0]} and the stable baseline {baseline['release']} records {recorded} ({STABLE_WIRE})")


def version_commits(version, order):
    """The newest unbroken run of first-parent commits that declare `version`, newest first.

    Its last entry is the commit that brought the version to main. A version that left main and
    came back is read from the commits that brought it back.
    """
    found = []
    for commit in order:
        if source_version(commit) == version:
            found.append(commit)
        elif found:
            break
    return found


def native_run(commit, token):
    """The newest canonical native artifacts run for a push of `commit` to main, or None."""
    newest = None
    page = 1
    while True:
        response = github(
            f"/repos/{REPOSITORY}/actions/workflows/native-artifacts.yml/runs"
            f"?branch=main&event=push&head_sha={commit}&per_page=100&page={page}", token)
        runs = response.get("workflow_runs")
        if not isinstance(runs, list):
            raise ReleaseError("native workflow run list is malformed")
        for item in runs:
            if (item.get("head_sha") == commit and item.get("event") == "push"
                    and item.get("head_branch") == "main"
                    and item.get("path") == ".github/workflows/native-artifacts.yml"
                    and item.get("display_title") == f"Native artifacts for {commit}"
                    and (newest is None or item["id"] > newest["id"])):
                newest = item
        if len(runs) < 100:
            return newest
        page += 1


def choose_source(version, source, token):
    """Pick the release source and its native run.

    The source is the oldest update of main that declares the version: the version pull request's
    merge commit, or the tip of the update that carried it when the merge queue landed it together
    with other pull requests, because only the tip of an update is built and signed. A later update
    never replaces it, whatever became of the source's own native run.
    """
    main = git("rev-parse", "origin/main^{commit}")
    remote = github(f"/repos/{REPOSITORY}/git/ref/heads/main", token).get("object", {}).get("sha")
    if remote != main:
        raise ReleaseError("checkout origin/main is not the current canonical main")
    order = git("rev-list", "--first-parent", main).splitlines()
    if source is not None:
        if not SHA.fullmatch(source) or source not in order or not is_ancestor(source, main):
            raise ReleaseError("source must be a full first-parent commit on canonical main")
        if source_version(source) != version:
            raise ReleaseError("source workspace version does not match requested version")
        commits = [source]
    else:
        commits = version_commits(version, order)
        if not commits:
            raise NativeRunUnavailable("no canonical main commit declares the requested version")
    for commit in reversed(commits):
        candidate = native_run(commit, token)
        if candidate is None:
            # No update of main ended on this commit, so nothing built it.
            continue
        if candidate.get("status") != "completed":
            print(f"native artifacts for {commit} are still in progress; waiting for completion")
            return None
        if candidate.get("conclusion") != "success":
            raise NativeRunFailure(
                f"native artifact run {candidate['id']} for release source {commit} concluded {candidate.get('conclusion')}")
        return candidate
    raise NativeRunUnavailable(f"no canonical native artifact run exists for a commit that declares v{version}")


def object_id(kind, data):
    header = f"{kind} {len(data)}\0".encode()
    return hashlib.sha1(header + data).digest()


def tree_id(files):
    """Compute Git's tree identity from mode and contents, including directory ordering."""
    root = {}
    for name, (mode, data) in files.items():
        parts = name.split("/")
        if any(part in ("", ".", "..") for part in parts):
            raise ReleaseError(f"invalid export path: {name}")
        node = root
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        if parts[-1] in node:
            raise ReleaseError(f"duplicate export path: {name}")
        node[parts[-1]] = (mode, data)

    def digest(node):
        entries = []
        for name, value in node.items():
            if isinstance(value, dict):
                mode, oid, suffix = b"40000", digest(value), b"/"
            else:
                mode, data = value
                oid, mode, suffix = object_id("blob", data), mode.encode(), b""
            encoded = name.encode("utf-8")
            entries.append((encoded + suffix, mode + b" " + encoded + b"\0" + oid))
        return object_id("tree", b"".join(item for _, item in sorted(entries)))
    return digest(root).hex()


def find_mirror_commit(component, expected_tree, token):
    page = 1
    while True:
        commits = github(f"/repos/hopmesh/{component}/commits?sha=main&per_page=100&page={page}", token)
        if not isinstance(commits, list):
            raise ReleaseError(f"{component}: malformed mirror history")
        for item in commits:
            if item.get("commit", {}).get("tree", {}).get("sha") == expected_tree:
                sha = item.get("sha", "")
                if not SHA.fullmatch(sha):
                    raise ReleaseError(f"{component}: invalid mirror commit")
                return sha
        if len(commits) < 100:
            raise ReleaseError(f"{component}: no commit matches the expected exported tree")
        page += 1


def prepare_source(sha, directory):
    source = directory / "source"
    source.mkdir()
    archive = run("git", "archive", "--format=tar", sha)
    import io
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(source, filter="data")
    return source


def prepare_bundle(run_info, version, directory, token):
    sha = run_info["head_sha"]
    run_id = str(run_info["id"])
    attempt = str(run_info["run_attempt"])
    env = os.environ.copy()
    if token:
        env["GH_TOKEN"] = token
    tool = str(ROOT / "tools/native-artifacts.py")
    bundle = directory / "bundle"
    run("python3", tool, "authorize-ci", "--source-sha", sha, env=env)
    run("python3", tool, "download-github", "--run-id", run_id, "--run-attempt", attempt,
        "--source-sha", sha, "--output", str(bundle), env=env)
    run("python3", tool, "verify-provenance", "--manifest", str(bundle / "native-artifacts.json"),
        "--signature", str(bundle / "native-artifacts.json.sig"),
        "--public-key", str(ROOT / "tools/native-artifacts-public.pem"), "--directory", str(bundle),
        "--provenance-bundle", str(bundle / "native-artifacts.provenance.sigstore.json"),
        "--source-sha", sha, "--tag", "v" + version, "--run-id", run_id,
        "--run-attempt", attempt, env=env)
    print(f"signed native bundle verified: {sha} run {run_id}/{attempt}")
    return bundle


def go_release_assets(bundle):
    assets = [bundle / name for name in GO_RELEASE_ASSETS]
    for asset in assets:
        if not asset.is_file() or asset.is_symlink():
            raise ReleaseError(f"Go release asset is missing or unsafe: {asset.name}")
    return assets


def registry_ready(token):
    spec = importlib.util.spec_from_file_location(
        "authorize_registry", ROOT / "tools/release/authorize-registry.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        module.require_registry_ready(lambda path: github(path, token))
    except module.AuthorizationError as error:
        raise ReleaseError(str(error)) from error


def pending_versions(version, token):
    """Find older public mirror tags whose canonical release has not completed."""
    components = json.loads((ROOT / "tools/copybara/components.json").read_text(encoding="utf-8"))
    candidates = set()
    for component in sorted(components):
        page = 1
        while True:
            tags = github(f"/repos/hopmesh/{component}/tags?per_page=100&page={page}", token)
            if not isinstance(tags, list):
                raise ReleaseError(f"{component}: malformed mirror tag list")
            for tag in tags:
                if not isinstance(tag, dict):
                    raise ReleaseError(f"{component}: malformed mirror tag")
                name = tag.get("name", "")
                if not isinstance(name, str) or not name.startswith("v") or not VERSION.fullmatch(name[1:]):
                    continue
                value = tuple(map(int, name[1:].split(".")))
                if FIRST_RAIL_VERSION <= value < tuple(map(int, version.split("."))):
                    candidates.add(name[1:])
            if len(tags) < 100:
                break
            page += 1
    pending = []
    for item in sorted(candidates, key=lambda value: tuple(map(int, value.split(".")))):
        tag = "v" + item
        ref = lookup(f"/repos/{REPOSITORY}/git/ref/tags/{tag}", token)
        release = lookup_release(REPOSITORY, tag, token) if ref is not None else None
        if ref is None or release is None or release.get("draft") is not False:
            pending.append(item)
    return pending


def decide(version, token):
    """Read-only eligibility, before mirror discovery and before minting an App token."""
    if tuple(map(int, version.split("."))) < FIRST_RAIL_VERSION:
        print(f"v{version} predates the canonical release rail; skipping")
        return []
    versions = pending_versions(version, token)
    tag = "v" + version
    ref = lookup(f"/repos/{REPOSITORY}/git/ref/tags/{tag}", token)
    current = True
    if ref is not None:
        release = lookup_release(REPOSITORY, tag, token)
        if release is not None and release.get("draft") is False:
            print(f"{REPOSITORY}: {tag} is already public")
            current = False
    else:
        try:
            chosen = choose_source(version, None, token)
            current = chosen is not None
        except (NativeRunFailure, NativeRunUnavailable) as error:
            if not versions:
                raise
            print(f"current version v{version} deferred: {error}", file=sys.stderr)
            current = False
        if current:
            try:
                patch_wire_gate(version, chosen["head_sha"])
            except ReleaseError as error:
                if not versions:
                    raise
                print(f"current version v{version} deferred: {error}", file=sys.stderr)
                current = False
        if current:
            registry_ready(token)
    if current:
        versions.append(version)
    return versions


def exports(source, token):
    helper_path = ROOT / "tools/release-provenance.py"
    spec = importlib.util.spec_from_file_location("release_provenance", helper_path)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    components = helper.load_components(source / "tools/copybara/components.json")
    found = {}
    for component in sorted(components):
        expected = helper.expected_export_tree(source, component, components)
        found[component] = find_mirror_commit(component, tree_id(expected), token)
        print(f"{component}: {found[component]}")
    return found


def export_helper():
    spec = importlib.util.spec_from_file_location("release_provenance", ROOT / "tools/release-provenance.py")
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    return helper


def sha256_file(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def bundle_name_sets(version):
    """The file names a signed bundle of this version may consist of, one set per target table."""
    spec = importlib.util.spec_from_file_location("native_artifacts", ROOT / "tools/native-artifacts.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    signed = {"native-artifacts.json", "native-artifacts.json.sig", "native-artifacts.provenance.sigstore.json"}
    return [set(table.values()) | signed for table in module.release_inventories(version)]


def bundle_inventory(bundle, version):
    actual = list(bundle.iterdir())
    if {path.name for path in actual} not in bundle_name_sets(version) or any(not path.is_file() or path.is_symlink() for path in actual):
        raise ReleaseError("signed bundle inventory is incomplete or unsafe")
    return {path.name: sha256_file(path) for path in sorted(actual)}


def make_record(version, chosen, source, mirrors, bundle, apple_text):
    helper = export_helper()
    components = helper.load_components(source / "tools/copybara/components.json")
    if set(mirrors) != set(components):
        raise ReleaseError("mirror targets do not match the component map")
    targets = {}
    for component in sorted(components):
        tree = helper.expected_export_tree(source, component, components)
        if component == "hop-sdk-apple":
            tree["Package.swift"] = ("100644", apple_text.encode())
        targets[component] = {"commit": mirrors[component], "tree": tree_id(tree)}
    return {"schema": 1, "version": version, "source_sha": chosen["head_sha"],
            "native_run_id": chosen["id"], "native_run_attempt": chosen["run_attempt"],
            "mirrors": targets, "assets": bundle_inventory(bundle, version)}


def record_body(record):
    return f"<!-- {RECORD_MARKER}\n" + json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n-->"


def read_record(release, version, bot):
    body = release.get("body") or ""
    matches = RECORD_RE.findall(body)
    if len(matches) != 1 or body.count(RECORD_MARKER) != 1:
        raise ReleaseError("canonical release has no unique release record")
    def unique_pairs(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ReleaseError(f"release record duplicates {key}")
            result[key] = value
        return result
    try:
        record = json.loads(matches[0], object_pairs_hook=unique_pairs)
    except (ValueError, TypeError) as error:
        raise ReleaseError("canonical release record is malformed") from error
    if (not isinstance(record, dict)
        or set(record) != {"schema", "version", "source_sha", "native_run_id", "native_run_attempt", "mirrors", "assets"}
        or type(record["schema"]) is not int or record["schema"] != 1
        or record["version"] != version or not isinstance(record.get("source_sha"), str)
        or not SHA.fullmatch(record["source_sha"])
        or type(record["native_run_id"]) is not int or record["native_run_id"] < 1
        or type(record["native_run_attempt"]) is not int or record["native_run_attempt"] < 1
        or release.get("target_commitish") != record["source_sha"]
        or not bot or release.get("author", {}).get("login") != bot):
        raise ReleaseError("canonical release record identity is invalid")
    targets = record["mirrors"]
    if not isinstance(targets, dict) or not targets:
        raise ReleaseError("release record mirror targets are invalid")
    for target in targets.values():
        if (not isinstance(target, dict) or set(target) != {"commit", "tree"}
            or not isinstance(target.get("commit"), str) or not isinstance(target.get("tree"), str)
            or not SHA.fullmatch(target["commit"]) or not SHA.fullmatch(target["tree"])):
            raise ReleaseError("release record mirror target is invalid")
    assets = record["assets"]
    if (not isinstance(assets, dict) or set(assets) not in bundle_name_sets(version)
        or any(not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name)
               or not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)
               for name, digest in assets.items())):
        raise ReleaseError("release record asset inventory is invalid")
    return record


def asset_map(release):
    assets = release.get("assets")
    if not isinstance(assets, list):
        raise ReleaseError("release asset listing is malformed")
    result = {}
    for item in assets:
        if not isinstance(item, dict) or not isinstance(item.get("name"), str) or item["name"] in result:
            raise ReleaseError("release asset listing contains invalid or duplicate names")
        result[item["name"]] = item
    return result


def verified_journal_assets(release, record):
    assets = asset_map(release)
    if set(assets) != set(record["assets"]):
        return False
    return all(item.get("state") == "uploaded" and item.get("digest") == "sha256:" + record["assets"][name]
               for name, item in assets.items())


def validate_record_contents(record, source, bundle, apple_text):
    chosen = {"head_sha": record["source_sha"], "id": record["native_run_id"],
              "run_attempt": record["native_run_attempt"]}
    mirrors = {name: value["commit"] for name, value in record["mirrors"].items()}
    expected = make_record(record["version"], chosen, source, mirrors, bundle, apple_text)
    if expected != record:
        raise ReleaseError("release record differs from the authenticated source or bundle")


def verify_recorded_bundle(bundle, record, token):
    if bundle_inventory(bundle, record["version"]) != record["assets"]:
        raise ReleaseError("recovered bundle differs from its release record")
    source, version = record["source_sha"], record["version"]
    env = os.environ.copy()
    env["GH_TOKEN"] = token
    tool = str(ROOT / "tools/native-artifacts.py")
    run("python3", tool, "authorize-ci", "--source-sha", source, env=env)
    run("python3", tool, "verify-provenance", "--manifest", str(bundle / "native-artifacts.json"),
        "--signature", str(bundle / "native-artifacts.json.sig"), "--public-key", str(ROOT / "tools/native-artifacts-public.pem"),
        "--directory", str(bundle), "--provenance-bundle", str(bundle / "native-artifacts.provenance.sigstore.json"),
        "--source-sha", source, "--tag", "v" + version, "--run-id", str(record["native_run_id"]),
        "--run-attempt", str(record["native_run_attempt"]), env=env)


def recover_original_bundle(record, directory, token):
    """Fetch the recorded successful attempt even if the workflow has since been rerun."""
    run_id, attempt = record["native_run_id"], record["native_run_attempt"]
    run_info = github(f"/repos/{REPOSITORY}/actions/runs/{run_id}/attempts/{attempt}", token)
    if (run_info.get("id") != run_id or run_info.get("run_attempt") != attempt
        or run_info.get("head_sha") != record["source_sha"] or run_info.get("head_branch") != "main"
        or run_info.get("event") != "push" or run_info.get("path") != ".github/workflows/native-artifacts.yml"
        or run_info.get("display_title") != f"Native artifacts for {record['source_sha']}"
        or run_info.get("status") != "completed" or run_info.get("conclusion") != "success"):
        raise ReleaseError("recorded native attempt is not a successful canonical source run")
    listing = github(f"/repos/{REPOSITORY}/actions/runs/{run_id}/artifacts?per_page=100", token)
    artifacts = listing.get("artifacts")
    if not isinstance(artifacts, list) or listing.get("total_count") != len(artifacts):
        raise ReleaseError("recorded native artifact listing is incomplete")
    matches = [item for item in artifacts if item.get("name") == f"native-release-bundle-{attempt}"]
    if (len(matches) != 1 or matches[0].get("expired") is not False
        or type(matches[0].get("id")) is not int or matches[0]["id"] < 1):
        raise ReleaseError("recorded native bundle is missing or expired")
    archive = directory / "recorded-native.zip"
    env = os.environ.copy()
    env["GH_TOKEN"] = token
    with archive.open("wb") as output:
        result = subprocess.run(["gh", "api", f"/repos/{REPOSITORY}/actions/artifacts/{matches[0]['id']}/zip"],
                                cwd=ROOT, env=env, stdout=output, stderr=subprocess.PIPE, check=False)
    if result.returncode:
        raise ReleaseError("recorded native artifact download failed")
    spec = importlib.util.spec_from_file_location("native_artifacts", ROOT / "tools/native-artifacts.py")
    native = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(native)
    bundle = directory / "bundle"
    try:
        native.safe_extract_zip(archive, bundle)
    except (native.ArtifactError, OSError, ValueError, zipfile.BadZipFile) as error:
        raise ReleaseError(f"recorded native artifact extraction failed: {error}") from error
    verify_recorded_bundle(bundle, record, token)
    return bundle


def download_journal_bundle(release, record, directory, token):
    if not verified_journal_assets(release, record):
        raise ReleaseError("canonical draft does not contain the complete recorded bundle")
    bundle = directory / "bundle"
    bundle.mkdir()
    env = os.environ.copy()
    env["GH_TOKEN"] = token
    for name, item in asset_map(release).items():
        asset_id = item.get("id")
        if type(asset_id) is not int or asset_id < 1:
            raise ReleaseError("canonical draft asset id is invalid")
        with (bundle / name).open("wb") as output:
            result = subprocess.run(
                ["gh", "api", f"/repos/{REPOSITORY}/releases/assets/{asset_id}",
                 "-H", "Accept: application/octet-stream"], cwd=ROOT, env=env,
                stdout=output, stderr=subprocess.PIPE, check=False,
            )
        if result.returncode:
            raise ReleaseError(f"canonical draft asset download failed: {name}")
    verify_recorded_bundle(bundle, record, os.environ.get("SOURCE_TOKEN", token))
    return bundle


def source_on_main(source, version, token):
    comparison = github(f"/repos/{REPOSITORY}/compare/{source}...main", token)
    if (comparison.get("status") not in ("ahead", "identical")
        or comparison.get("merge_base_commit", {}).get("sha") != source):
        raise ReleaseError("recorded source is not reachable from canonical main")
    if source_version(source) != version:
        raise ReleaseError("recorded source version differs from the release")


def mirrors_started(version, components, token):
    tag = "v" + version
    for component in sorted(components):
        repo = f"hopmesh/{component}"
        if lookup(f"/repos/{repo}/git/ref/tags/{tag}", token) is not None:
            return True
        if lookup_release(repo, tag, token) is not None:
            return True
    return False


def sync_journal_assets(release, record, bundle, token, bot):
    release = lookup_release(REPOSITORY, "v" + record["version"], token)
    if release is None or release.get("draft") is not True or read_record(release, record["version"], bot) != record:
        raise ReleaseError("canonical release journal changed before staging")
    assets = asset_map(release)
    if set(assets) - set(record["assets"]):
        raise ReleaseError("canonical draft has unexpected assets")
    for name, item in assets.items():
        if item.get("state") == "uploaded" and item.get("digest") == "sha256:" + record["assets"][name]:
            continue
        if item.get("state") == "starter" and type(item.get("id")) is int and item["id"] > 0:
            continue
        raise ReleaseError(f"canonical draft asset differs from release record: {name}")
    for name, digest in record["assets"].items():
        item = assets.get(name)
        if item is not None:
            if item.get("state") == "starter":
                asset_id = item.get("id")
                if type(asset_id) is not int or asset_id < 1:
                    raise ReleaseError("incomplete draft asset has no valid id")
                github_write(["api", "--method", "DELETE", f"/repos/{REPOSITORY}/releases/assets/{asset_id}"], token)
            elif item.get("state") == "uploaded" and item.get("digest") == "sha256:" + digest:
                continue
            else:
                raise ReleaseError(f"canonical draft asset differs from release record: {name}")
        github_write(["release", "upload", "v" + record["version"], str(bundle / name),
                      "--repo", REPOSITORY], token)
    current = lookup_release(REPOSITORY, "v" + record["version"], token)
    if current is None or read_record(current, record["version"], bot) != record:
        raise ReleaseError("canonical draft record changed while assets were staged")
    if not verified_journal_assets(current, record):
        raise ReleaseError("canonical draft bundle failed inventory verification")
    return current


def validate_apple_target(commit, target, token):
    if not isinstance(commit, str) or not SHA.fullmatch(commit):
        raise ReleaseError("Apple release target SHA is invalid")
    stamped = github(f"/repos/hopmesh/hop-sdk-apple/git/commits/{commit}", token)
    if ([parent.get("sha") for parent in stamped.get("parents", [])] != [target["commit"]]
        or stamped.get("tree", {}).get("sha") != target["tree"]):
        raise ReleaseError("Apple release target is not the recorded stamped export")
    return commit


def verify_recorded_mirrors(record, source, apple_text, token):
    helper = export_helper()
    components = helper.load_components(source / "tools/copybara/components.json")
    if set(record["mirrors"]) != set(components):
        raise ReleaseError("release record does not contain the exact component set")
    for component, target in record["mirrors"].items():
        base = helper.expected_export_tree(source, component, components)
        commit = github(f"/repos/hopmesh/{component}/git/commits/{target['commit']}", token)
        if commit.get("tree", {}).get("sha") != tree_id(base):
            raise ReleaseError(f"{component}: recorded commit does not match the exported source")
        comparison = github(f"/repos/hopmesh/{component}/compare/{target['commit']}...main", token)
        if (comparison.get("status") not in ("ahead", "identical")
            or comparison.get("merge_base_commit", {}).get("sha") != target["commit"]):
            raise ReleaseError(f"{component}: recorded commit is not reachable from mirror main")
        if component == "hop-sdk-apple":
            base["Package.swift"] = ("100644", apple_text.encode())
        if tree_id(base) != target["tree"]:
            raise ReleaseError(f"{component}: recorded release tree differs from the source")
        ref = lookup(f"/repos/hopmesh/{component}/git/ref/tags/v{record['version']}", token)
        if ref is None:
            continue
        actual = ref.get("object", {})
        if actual.get("type") != "commit":
            raise ReleaseError(f"{component}: existing tag is not a direct commit")
        tagged = actual.get("sha", "")
        if not isinstance(tagged, str) or not SHA.fullmatch(tagged):
            raise ReleaseError(f"{component}: existing tag SHA is invalid")
        if component == "hop-sdk-apple":
            validate_apple_target(tagged, target, token)
        elif tagged != target["commit"]:
            raise ReleaseError(f"{component}: existing tag differs from recorded target")


def github_write(arguments, token, input_data=None):
    """The only GitHub write path, closed throughout dry runs and preparation."""
    if not WRITES_ALLOWED:
        raise ReleaseError("GitHub writes are disabled")
    if not token:
        raise ReleaseError("a release App token is required")
    env = os.environ.copy()
    env["GH_TOKEN"] = token
    result = subprocess.run(["gh", *arguments], input=input_data, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, cwd=ROOT, env=env, check=False)
    if result.returncode:
        raise ReleaseError(f"GitHub write failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout


def mutate(path, method, body, token):
    response = github_write(["api", "--method", method, path, "--input", "-"], token,
                            json.dumps(body).encode())
    return json.loads(response) if response else {}


def lookup(path, token):
    env = os.environ.copy()
    if token:
        env["GH_TOKEN"] = token
    result = subprocess.run(["gh", "api", path], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, cwd=ROOT, env=env, check=False)
    if result.returncode:
        message = result.stderr.decode("utf-8", "replace")
        if "HTTP 404" in message:
            return None
        raise ReleaseError(f"GitHub lookup failed: {message.strip()}")
    return json.loads(result.stdout)


# The two workflows whose completion may start a release, by file. A run's `name` cannot identify
# them: native-artifacts.yml sets `run-name`, so its runs are named "Native artifacts for <sha>".
RELEASE_TRIGGER_WORKFLOWS = (
    ".github/workflows/native-artifacts.yml",
    ".github/workflows/sync-components.yml",
)


def require_release_event():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
        or os.environ.get("GITHUB_REPOSITORY") != REPOSITORY
        or os.environ.get("GITHUB_REF") != "refs/heads/main"
        or os.environ.get("GITHUB_EVENT_NAME") != "workflow_run"):
        raise ReleaseError("publication requires a canonical main workflow_run")
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    workflow = event.get("workflow_run", {})
    definition = event.get("workflow")
    # Every path the event reports must name an authorized workflow, and it must report at least one.
    paths = [workflow.get("path")] + ([definition.get("path")] if isinstance(definition, dict) else [])
    paths = [path for path in paths if path is not None]
    if (event.get("action") != "completed" or workflow.get("conclusion") != "success"
        or workflow.get("event") != "push" or workflow.get("head_branch") != "main"
        or not paths or any(path not in RELEASE_TRIGGER_WORKFLOWS for path in paths)
        or event.get("repository", {}).get("full_name") != REPOSITORY
        or workflow.get("head_repository", {}).get("full_name") != REPOSITORY):
        raise ReleaseError("workflow completion is not an authorized canonical main push")


def apple_package(source, bundle, version):
    path = source / "sdk/apple/Package.swift"
    text = path.read_text(encoding="utf-8")
    asset = bundle / "libhop.xcframework.zip"
    checksum = hashlib.sha256(asset.read_bytes()).hexdigest()
    url = f"https://github.com/hopmesh/hop-sdk-apple/releases/download/v{version}/{asset.name}"
    pattern = re.compile(r'(\.binaryTarget\(\s*name:\s*"CHop"\s*,\s*url:\s*")[^"]+("\s*,\s*checksum:\s*")[0-9a-f]{64}(")', re.S)
    text, count = pattern.subn(lambda m: m.group(1) + url + m.group(2) + checksum + m.group(3), text)
    if count != 1:
        raise ReleaseError("Apple binary target is missing or ambiguous")
    package = source.parent / "Package.swift"
    package.write_text(text, encoding="utf-8")
    run("python3", str(ROOT / "tools/apple-pin-guard.py"), "--package", str(package),
        "--sources", str(source / "sdk/apple/Sources/Hop"), "--asset", str(asset))
    return text


def apple_commit(parent, text, version, token):
    blob = mutate("/repos/hopmesh/hop-sdk-apple/git/blobs", "POST",
                  {"content": text, "encoding": "utf-8"}, token)["sha"]
    commit = github(f"/repos/hopmesh/hop-sdk-apple/git/commits/{parent}", token)
    tree = mutate("/repos/hopmesh/hop-sdk-apple/git/trees", "POST",
                  {"base_tree": commit["tree"]["sha"], "tree": [
                      {"path": "Package.swift", "mode": "100644", "type": "blob", "sha": blob}]}, token)["sha"]
    result = mutate("/repos/hopmesh/hop-sdk-apple/git/commits", "POST",
                    {"message": f"release(apple): pin v{version} binary", "tree": tree,
                     "parents": [parent]}, token)["sha"]
    return result


def lookup_release(repo, tag, token):
    page = 1
    found = []
    while True:
        releases = github(f"/repos/{repo}/releases?per_page=100&page={page}", token)
        if not isinstance(releases, list):
            raise ReleaseError(f"{repo}: malformed release list")
        found.extend(release for release in releases if release.get("tag_name") == tag)
        if len(releases) < 100:
            break
        page += 1
    if len(found) > 1:
        raise ReleaseError(f"{repo}: duplicate release for {tag}")
    return found[0] if found else None


def await_release(repo, tag, token, delays=JOURNAL_READBACK_DELAYS):
    """Find a release that was just created, allowing the release list a bounded time to show it."""
    for delay in (0, *delays):
        if delay:
            time.sleep(delay)
        release = lookup_release(repo, tag, token)
        if release is not None:
            return release
    return None


def publish_release(repo, tag, target, assets, token, require_existing=False, bot=None):
    ref_path = f"/repos/{repo}/git/ref/tags/{tag}"
    ref = lookup(ref_path, token)
    if ref is not None and (ref.get("object", {}).get("type") != "commit"
                            or ref["object"].get("sha") != target):
        raise ReleaseError(f"{repo}: existing tag does not point directly to the authorized commit")
    release = lookup_release(repo, tag, token)
    if release is None and require_existing:
        raise ReleaseError(f"{repo}: required release draft disappeared")
    if release is None:
        release = mutate(f"/repos/{repo}/releases", "POST",
                         {"tag_name": tag, "target_commitish": target, "name": tag,
                          "draft": True, "prerelease": False}, token)
    if bot and release.get("author", {}).get("login") != bot:
        raise ReleaseError(f"{repo}: release is not owned by the release App")
    if release.get("draft") and release.get("target_commitish") != target:
        raise ReleaseError(f"{repo}: release draft targets a different commit")
    existing = asset_map(release)
    if set(existing) - {asset.name for asset in assets}:
        raise ReleaseError(f"{repo}: release contains unexpected assets")
    if not release.get("draft") and ref is None:
        raise ReleaseError(f"{repo}: published release has no tag")
    by_name = {asset.name: asset for asset in assets}
    for name, item in existing.items():
        if item.get("state") == "uploaded" and item.get("digest") == "sha256:" + sha256_file(by_name[name]):
            continue
        if release.get("draft") and item.get("state") == "starter" and type(item.get("id")) is int and item["id"] > 0:
            continue
        raise ReleaseError(f"{repo}: existing release asset has wrong or unknown digest: {name}")
    for asset in assets:
        if asset.name in existing:
            expected = "sha256:" + sha256_file(asset)
            item = existing[asset.name]
            if item.get("state") == "starter" and release.get("draft"):
                asset_id = item.get("id")
                if type(asset_id) is not int or asset_id < 1:
                    raise ReleaseError(f"{repo}: incomplete release asset has no valid id")
                github_write(["api", "--method", "DELETE", f"/repos/{repo}/releases/assets/{asset_id}"], token)
                github_write(["release", "upload", tag, str(asset), "--repo", repo], token)
                continue
            if item.get("state") != "uploaded" or item.get("digest") != expected:
                raise ReleaseError(f"{repo}: existing release asset has wrong or unknown digest: {asset.name}")
        else:
            if not release.get("draft"):
                raise ReleaseError(f"{repo}: published release is missing {asset.name}")
            github_write(["release", "upload", tag, str(asset), "--repo", repo], token)
    if not release.get("draft"):
        return
    ref = lookup(ref_path, token)
    if ref is None:
        mutate(f"/repos/{repo}/git/refs", "POST",
               {"ref": f"refs/tags/{tag}", "sha": target}, token)
    elif ref.get("object", {}).get("type") != "commit" or ref["object"].get("sha") != target:
        raise ReleaseError(f"{repo}: release tag changed during publication")
    mutate(f"/repos/{repo}/releases/{release['id']}", "PATCH", {"draft": False}, token)
    print(f"{repo}: published {tag} at {target}")


def execute_publication(version, token, app_token, bot, directory):
    """Stage a durable source-bound draft before any mirror becomes public."""
    global WRITES_ALLOWED
    tag = "v" + version
    ref = lookup(f"/repos/{REPOSITORY}/git/ref/tags/{tag}", app_token)
    draft = lookup_release(REPOSITORY, tag, app_token)
    if draft is not None:
        record = read_record(draft, version, bot)
        if ref is not None and (ref.get("object", {}).get("type") != "commit"
                                or ref["object"].get("sha") != record["source_sha"]):
            raise ReleaseError("canonical tag differs from its recorded source")
        if draft.get("draft") is False:
            assets = asset_map(draft)
            extra = assets.pop(f"hop-mesh-react-native-{version}.tgz", None)
            signed_release = {**draft, "assets": list(assets.values())}
            if (ref is None or (extra is not None and extra.get("state") != "uploaded")
                    or not verified_journal_assets(signed_release, record)):
                raise ReleaseError("published canonical release is incomplete or mismatched")
            print(f"{REPOSITORY}: {tag} is already public and complete")
            return
        if draft.get("draft") is not True:
            raise ReleaseError("canonical release has an invalid draft state")
        source_on_main(record["source_sha"], version, token)
        source = prepare_source(record["source_sha"], directory)
        components = export_helper().load_components(source / "tools/copybara/components.json")
        if verified_journal_assets(draft, record):
            bundle = download_journal_bundle(draft, record, directory, app_token)
        else:
            if ref is not None or mirrors_started(version, components, app_token):
                raise ReleaseError("started release has an incomplete canonical journal bundle")
            bundle = recover_original_bundle(record, directory, token)
    else:
        if ref is not None:
            raise ReleaseError("canonical tag exists without its release journal")
        chosen = choose_source(version, None, token)
        if chosen is None:
            return
        bundle = prepare_bundle(chosen, version, directory, token)
        source = prepare_source(chosen["head_sha"], directory)
        mirrors = exports(source, token)
        components = export_helper().load_components(source / "tools/copybara/components.json")
        if mirrors_started(version, components, app_token):
            raise ReleaseError("mirror release exists without its canonical release journal")
        apple_text = apple_package(source, bundle, version)
        record = make_record(version, chosen, source, mirrors, bundle, apple_text)
        source_on_main(record["source_sha"], version, token)
        registry_ready(token)
        verify_recorded_mirrors(record, source, apple_text, app_token)
        current = github(f"/repos/{REPOSITORY}/git/ref/heads/main", token)["object"]["sha"]
        if current != git("rev-parse", "origin/main^{commit}"):
            raise ReleaseError("canonical main moved while the release was prepared")
        WRITES_ALLOWED = True
        draft = mutate(f"/repos/{REPOSITORY}/releases", "POST",
                       {"tag_name": tag, "target_commitish": record["source_sha"], "name": tag,
                        "draft": True, "prerelease": False, "body": record_body(record)}, app_token)
        if read_record(draft, version, bot) != record:
            raise ReleaseError("new canonical release journal did not preserve its record")
        if await_release(REPOSITORY, tag, app_token) is None:
            raise ReleaseError("new canonical release journal cannot be read back")

    apple_text = apple_package(source, bundle, version)
    validate_record_contents(record, source, bundle, apple_text)
    verify_recorded_mirrors(record, source, apple_text, app_token)
    if ref is None:
        registry_ready(token)
    WRITES_ALLOWED = True
    draft = sync_journal_assets(draft, record, bundle, app_token, bot)
    go_assets = go_release_assets(bundle)
    for component, target in sorted(record["mirrors"].items()):
        commit = target["commit"]
        assets = go_assets if component == "hop-sdk-go" else []
        if component == "hop-sdk-apple":
            apple_ref = lookup(f"/repos/hopmesh/{component}/git/ref/tags/{tag}", app_token)
            if apple_ref is not None:
                obj = apple_ref.get("object", {})
                if obj.get("type") != "commit":
                    raise ReleaseError("Apple tag is not a direct commit")
                commit = obj.get("sha")
            else:
                apple_release = lookup_release(f"hopmesh/{component}", tag, app_token)
                if apple_release is not None:
                    if (apple_release.get("draft") is not True
                        or apple_release.get("author", {}).get("login") != bot):
                        raise ReleaseError("Apple release is not an App-owned unpublished release")
                    commit = apple_release.get("target_commitish")
                else:
                    commit = apple_commit(commit, apple_text, version, app_token)
            commit = validate_apple_target(commit, target, app_token)
            assets = [bundle / "libhop.xcframework.zip"]
        publish_release(f"hopmesh/{component}", tag, commit, assets, app_token, bot=bot)
    current = lookup_release(REPOSITORY, tag, app_token)
    if current is None or read_record(current, version, bot) != record or not verified_journal_assets(current, record):
        raise ReleaseError("canonical release journal changed before publication")
    publish_release(REPOSITORY, tag, record["source_sha"], sorted(bundle.iterdir()), app_token, require_existing=True, bot=bot)


def main():
    global WRITES_ALLOWED
    WRITES_ALLOWED = False
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--source")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--decide", action="store_true", help="read-only release eligibility")
    args = parser.parse_args()
    if not VERSION.fullmatch(args.version):
        parser.error("version must be a bare X.Y.Z")
    token = os.environ.get("SOURCE_TOKEN")
    app_token = os.environ.get("GH_TOKEN")
    if args.decide:
        if args.source or args.dry_run:
            parser.error("--decide cannot be combined with --source or --dry-run")
        require_release_event()
        versions = decide(args.version, token)
        output = os.environ.get("GITHUB_OUTPUT")
        if not output:
            raise ReleaseError("GITHUB_OUTPUT is required for eligibility")
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"eligible={'true' if versions else 'false'}\nversions={' '.join(versions)}\n")
        return
    if not args.dry_run:
        if tuple(map(int, args.version.split("."))) < FIRST_RAIL_VERSION:
            print(f"v{args.version} predates the canonical release rail; skipping")
            return
        require_release_event()
        if args.source:
            raise ReleaseError("--source is permitted only for a dry run")
        if not app_token or not token:
            raise ReleaseError("release App and source tokens are required")
        bot = os.environ.get("RELEASE_BOT", "")
        if not re.fullmatch(r"[A-Za-z0-9-]+\[bot\]", bot):
            raise ReleaseError("release App bot identity is required")
    with tempfile.TemporaryDirectory(prefix="hop-release-", dir=os.environ.get("RUNNER_TEMP")) as temp:
        directory = Path(temp)
        if args.dry_run:
            chosen = choose_source(args.version, args.source, token)
            if chosen is None:
                return
            bundle = prepare_bundle(chosen, args.version, directory, token)
            go_assets = go_release_assets(bundle)
            print("hop-sdk-go release assets: " + ", ".join(asset.name for asset in go_assets))
            source = prepare_source(chosen["head_sha"], directory)
            exports(source, token)
        else:
            try:
                execute_publication(args.version, token, app_token, bot, directory)
            finally:
                WRITES_ALLOWED = False


if __name__ == "__main__":
    try:
        main()
    except (ReleaseError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        raise SystemExit(f"release rejected: {error}") from error
