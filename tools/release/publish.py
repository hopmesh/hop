#!/usr/bin/env python3
"""Resolve an authorized native release and exact component export commits."""
import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REPOSITORY = "hopmesh/hop"
SHA = re.compile(r"^[0-9a-f]{40}$")
VERSION = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
# Older versions were published before the canonical release rail existed.
FIRST_RAIL_VERSION = (0, 0, 4)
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


def choose_source(version, source, token):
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
    positions = {commit: index for index, commit in enumerate(order)}
    candidates = []
    page = 1
    while True:
        query = f"/repos/{REPOSITORY}/actions/workflows/native-artifacts.yml/runs?branch=main&event=push&per_page=100&page={page}"
        if source is not None:
            query += f"&head_sha={source}"
        response = github(query, token)
        runs = response.get("workflow_runs")
        if not isinstance(runs, list):
            raise ReleaseError("native workflow run list is malformed")
        for item in runs:
            sha = item.get("head_sha", "")
            if (sha in positions and (source is None or source == sha)
                and item.get("event") == "push" and item.get("head_branch") == "main"
                and item.get("path") == ".github/workflows/native-artifacts.yml"
                and item.get("display_title") == f"Native artifacts for {sha}"):
                candidates.append(item)
        if len(runs) < 100:
            break
        page += 1
    candidates.sort(key=lambda item: (positions[item["head_sha"]], -item["id"]))
    for candidate in candidates:
        if source_version(candidate["head_sha"]) != version:
            continue
        if candidate.get("status") != "completed":
            print(f"native artifacts for {candidate['head_sha']} are still in progress; waiting for completion")
            return None
        if candidate.get("conclusion") != "success":
            raise ReleaseError(f"newest canonical native artifact run concluded {candidate.get('conclusion')}")
        return candidate
    raise ReleaseError("no canonical native artifact run declares the requested version")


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


def require_release_event():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
        or os.environ.get("GITHUB_REPOSITORY") != REPOSITORY
        or os.environ.get("GITHUB_REF") != "refs/heads/main"
        or os.environ.get("GITHUB_EVENT_NAME") != "workflow_run"):
        raise ReleaseError("publication requires a canonical main workflow_run")
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    workflow = event.get("workflow_run", {})
    if (event.get("action") != "completed" or workflow.get("conclusion") != "success"
        or workflow.get("event") != "push" or workflow.get("head_branch") != "main"
        or workflow.get("name") not in ("Native artifacts", "Sync component")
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


def publish_release(repo, tag, target, assets, token):
    ref_path = f"/repos/{repo}/git/ref/tags/{tag}"
    ref = lookup(ref_path, token)
    if ref is not None and (ref.get("object", {}).get("type") != "commit"
                            or ref["object"].get("sha") != target):
        raise ReleaseError(f"{repo}: existing tag does not point directly to the authorized commit")
    release = lookup_release(repo, tag, token)
    if release is None:
        release = mutate(f"/repos/{repo}/releases", "POST",
                         {"tag_name": tag, "target_commitish": target, "name": tag,
                          "draft": True, "prerelease": False}, token)
    existing = {item["name"]: item for item in release.get("assets", [])}
    if set(existing) - {asset.name for asset in assets}:
        raise ReleaseError(f"{repo}: release contains unexpected assets")
    if not release.get("draft") and ref is None:
        raise ReleaseError(f"{repo}: published release has no tag")
    for asset in assets:
        if asset.name in existing:
            expected = "sha256:" + hashlib.sha256(asset.read_bytes()).hexdigest()
            if existing[asset.name].get("digest") != expected:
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


def main():
    global WRITES_ALLOWED
    WRITES_ALLOWED = False
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--source")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not VERSION.fullmatch(args.version):
        parser.error("version must be a bare X.Y.Z")
    token = os.environ.get("SOURCE_TOKEN")
    app_token = os.environ.get("GH_TOKEN")
    if not args.dry_run:
        require_release_event()
        if tuple(map(int, args.version.split("."))) < FIRST_RAIL_VERSION:
            print(f"v{args.version} predates the canonical release rail; skipping")
            return
        if args.source:
            raise ReleaseError("--source is permitted only for a dry run")
        if not app_token or not token:
            raise ReleaseError("release App and source tokens are required")
        if lookup(f"/repos/{REPOSITORY}/git/ref/tags/v{args.version}", token) is not None:
            print(f"{REPOSITORY}: v{args.version} already exists")
            return
    chosen = choose_source(args.version, args.source, token)
    if chosen is None:
        return
    with tempfile.TemporaryDirectory(prefix="hop-release-", dir=os.environ.get("RUNNER_TEMP")) as temp:
        directory = Path(temp)
        bundle = prepare_bundle(chosen, args.version, directory, token)
        go_assets = go_release_assets(bundle)
        print("hop-sdk-go release assets: " + ", ".join(asset.name for asset in go_assets))
        source = prepare_source(chosen["head_sha"], directory)
        mirrors = exports(source, token)
        if not args.dry_run:
            current = github(f"/repos/{REPOSITORY}/git/ref/heads/main", token)["object"]["sha"]
            if current != git("rev-parse", "origin/main^{commit}"):
                raise ReleaseError("canonical main moved while the release was prepared")
            WRITES_ALLOWED = True
            tag = "v" + args.version
            for component, commit in mirrors.items():
                assets = go_assets if component == "hop-sdk-go" else []
                if component == "hop-sdk-apple":
                    text = apple_package(source, bundle, args.version)
                    ref = lookup(f"/repos/hopmesh/{component}/git/ref/tags/{tag}", app_token)
                    if ref is None:
                        commit = apple_commit(commit, text, args.version, app_token)
                    else:
                        stamped = ref.get("object", {}).get("sha", "")
                        info = github(f"/repos/hopmesh/{component}/git/commits/{stamped}", app_token)
                        helper_path = ROOT / "tools/release-provenance.py"
                        spec = importlib.util.spec_from_file_location("release_provenance", helper_path)
                        helper = importlib.util.module_from_spec(spec)
                        spec.loader.exec_module(helper)
                        expected = helper.expected_export_tree(source, component)
                        expected["Package.swift"] = ("100644", text.encode())
                        if ([parent.get("sha") for parent in info.get("parents", [])] != [commit]
                            or info.get("tree", {}).get("sha") != tree_id(expected)):
                            raise ReleaseError("existing Apple tag is not the authorized stamped export")
                        commit = stamped
                    assets = [bundle / "libhop.xcframework.zip"]
                publish_release(f"hopmesh/{component}", tag, commit, assets, app_token)
            publish_release(REPOSITORY, tag, chosen["head_sha"], sorted(bundle.iterdir()), app_token)


if __name__ == "__main__":
    try:
        main()
    except (ReleaseError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        raise SystemExit(f"release rejected: {error}") from error
