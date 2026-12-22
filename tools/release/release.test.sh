#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1])
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, root / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

plan = load("plan", "tools/release/plan.py")
publish = load("publish", "tools/release/publish.py")
components = json.loads((root / "tools/copybara/components.json").read_text())
assert [entry["component"] for entry in plan.plan(root)] == sorted(components)
with tempfile.TemporaryDirectory() as temp:
    output = Path(temp) / "output"
    output.write_text("unchanged")
    prior_argv = sys.argv
    saved = {key: os.environ.pop(key, None) for key in ("GITHUB_OUTPUT", "GITHUB_TOKEN", "GITHUB_WORKSPACE")}
    os.environ["GITHUB_OUTPUT"] = str(output)
    os.environ["GITHUB_WORKSPACE"] = str(root)
    sys.argv = ["plan.py", "--dry-run"]
    try:
        plan.main()
    finally:
        sys.argv = prior_argv
        for key in saved:
            os.environ.pop(key, None)
            if saved[key] is not None:
                os.environ[key] = saved[key]
    assert output.read_text() == "unchanged", "dry-run wrote GITHUB_OUTPUT"
with tempfile.TemporaryDirectory() as temp:
    bundle = Path(temp)
    for name in publish.GO_RELEASE_ASSETS:
        (bundle / name).write_bytes(b"fixture")
    assert [path.name for path in publish.go_release_assets(bundle)] == list(publish.GO_RELEASE_ASSETS)
    (bundle / publish.GO_RELEASE_ASSETS[0]).unlink()
    try:
        publish.go_release_assets(bundle)
    except publish.ReleaseError:
        pass
    else:
        raise AssertionError("missing Go release asset was accepted")

# An in-progress newest native run must not fall back to an older successful source.
saved_git, saved_github, saved_version = publish.git, publish.github, publish.source_version
newest, older = "a" * 40, "b" * 40
publish.git = lambda *args: newest if args[0] == "rev-parse" else newest + "\n" + older
def native_run(sha, run_id, status, conclusion):
    return {"id": run_id, "head_sha": sha, "head_branch": "main", "event": "push",
            "path": ".github/workflows/native-artifacts.yml", "display_title": f"Native artifacts for {sha}",
            "status": status, "conclusion": conclusion}
runs = [native_run(newest, 2, "in_progress", None), native_run(older, 1, "completed", "success")]
publish.github = lambda path, token: ({"object": {"sha": newest}} if "git/ref/" in path else {"workflow_runs": runs})
publish.source_version = lambda sha: "0.0.4"
try:
    assert publish.choose_source("0.0.4", None, None) is None
    runs[0] = native_run(newest, 2, "completed", "success")
    assert publish.choose_source("0.0.4", None, None)["head_sha"] == newest
finally:
    publish.git, publish.github, publish.source_version = saved_git, saved_github, saved_version

# Old versions stop before any lookup or write, while dry-run remains available for historical audit.
saved_event, saved_choice = publish.require_release_event, publish.choose_source
publish.require_release_event = lambda: None
publish.choose_source = lambda *args: (_ for _ in ()).throw(AssertionError("old version reached lookup"))
saved_argv = sys.argv
sys.argv = ["publish.py", "--version", "0.0.3"]
try:
    publish.main()
finally:
    sys.argv = saved_argv
    publish.require_release_event, publish.choose_source = saved_event, saved_choice

assert publish.tree_id({}) == "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
with tempfile.TemporaryDirectory() as temp:
    subprocess.run(["git", "init", "-q", temp], check=True)
    def git(*args, input=None):
        return subprocess.run(["git", "-C", temp, *args], input=input, stdout=subprocess.PIPE, check=True).stdout.strip().decode()
    blob = git("hash-object", "-w", "--stdin", input=b"content\n")
    child = git("mktree", input=f"100644 blob {blob}\tchild\n".encode())
    expected = git("mktree", input=f"040000 tree {child}\tdir\n100644 blob {blob}\tz\n".encode())
    assert publish.tree_id({"dir/child": ("100644", b"content\n"), "z": ("100644", b"content\n")}) == expected

# A wrong ref is never replaced and an existing published tag cannot omit its asset.
publish.lookup = lambda path, token: {"object": {"type": "commit", "sha": "a" * 40}}
publish.lookup_release = lambda *args: None
publish.mutate = lambda *args: (_ for _ in ()).throw(AssertionError("unexpected write"))
try:
    publish.publish_release("hopmesh/hop-sdk-go", "v0.0.4", "b" * 40, [], "token")
except publish.ReleaseError:
    pass
else:
    raise AssertionError("replaced an existing tag")

publish.lookup = lambda path, token: {"object": {"type": "commit", "sha": "a" * 40}}
publish.lookup_release = lambda *args: {"draft": False, "assets": [], "id": 1}
with tempfile.TemporaryDirectory() as temp:
    asset = Path(temp) / "artifact.zip"
    asset.write_bytes(b"asset")
    try:
        publish.publish_release("hopmesh/hop-sdk-go", "v0.0.4", "a" * 40, [asset], "token")
    except publish.ReleaseError:
        pass
    else:
        raise AssertionError("accepted a published release missing its asset")

# A new release creates the draft before its tag and only publishes after that tag exists.
calls = []
def fake_lookup(path, token):
    return None
def fake_mutate(path, method, body, token):
    calls.append((path, method, body))
    return {"id": 42, "draft": True, "assets": []}
publish.lookup = fake_lookup
publish.lookup_release = lambda *args: None
publish.mutate = fake_mutate
publish.publish_release("hopmesh/hop-sdk-go", "v0.0.4", "a" * 40, [], "token")
assert [entry[1] for entry in calls] == ["POST", "POST", "PATCH"]
assert calls[0][2]["draft"] is True
assert calls[1][2] == {"ref": "refs/tags/v0.0.4", "sha": "a" * 40}
assert calls[2][2] == {"draft": False}

# Exercise the actual dry-run branch with a gh stub that rejects any attempted write.
with tempfile.TemporaryDirectory() as temp:
    tempdir = Path(temp)
    stub = tempdir / "gh"
    stub.write_text("""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$GH_TEST_CALLS"
write=false
case "${1:-} ${2:-}" in
  "api "*|"api ") ;;
  *) write=true ;;
esac
previous=""
for arg in "$@"; do
  case "$previous" in -X|--method) [ "$arg" = GET ] || write=true ;; esac
  case "$arg" in
    -f|-F|--input|-f*|-F*|--input=*) write=true ;;
    -XGET|--method=GET) ;;
    -X?*|--method=*) write=true ;;
  esac
  previous="$arg"
done
if "$write"; then echo "$*" >> "$GH_TEST_WRITES"; exit 1; fi
echo '{}'
""")
    stub.chmod(0o755)
    os.environ["PATH"] = str(tempdir) + os.pathsep + os.environ["PATH"]
    os.environ["GH_TEST_CALLS"] = str(tempdir / "calls")
    os.environ["GH_TEST_WRITES"] = str(tempdir / "writes")
    def source_stub(*args):
        publish.github("/repos/hopmesh/hop")
        return {"head_sha": "a" * 40}
    def bundle_stub(info, version, directory, token):
        publish.github("/repos/hopmesh/hop")
        for name in publish.GO_RELEASE_ASSETS:
            (directory / name).write_bytes(b"fixture")
        return directory
    def export_stub(source, token):
        publish.github("/repos/hopmesh/hop-sdk-go")
        return {"hop-sdk-go": "b" * 40}
    publish.choose_source = source_stub
    publish.prepare_bundle = bundle_stub
    publish.prepare_source = lambda sha, directory: directory
    publish.exports = export_stub
    old_argv = sys.argv
    sys.argv = ["publish.py", "--dry-run", "--version", "0.0.4"]
    try:
        publish.main()
    finally:
        sys.argv = old_argv
    assert (tempdir / "calls").read_text().count("api ") == 3
    try:
        publish.github_write(["api", "--method", "POST", "/repos/hopmesh/hop/releases"], "token")
    except publish.ReleaseError as error:
        assert "writes are disabled" in str(error)
    else:
        raise AssertionError("dry-run write guard allowed a GitHub write")
    assert not (tempdir / "writes").exists(), "dry-run attempted a GitHub write"
    publish.WRITES_ALLOWED = True
    try:
        publish.github_write(["api", "--method", "POST", "/repos/hopmesh/hop/releases"], "token")
    except publish.ReleaseError:
        pass
    else:
        raise AssertionError("GitHub stub accepted a write")
    finally:
        publish.WRITES_ALLOWED = False
    assert (tempdir / "writes").read_text(), "write-enabled control did not reach the stub"

# The mutating path only runs for a successful canonical main push completion.
with tempfile.TemporaryDirectory() as temp:
    event_file = Path(temp) / "event.json"
    event = {"action": "completed", "repository": {"full_name": "hopmesh/hop"},
             "workflow_run": {"name": "Native artifacts", "conclusion": "success", "event": "push",
                              "head_branch": "main", "head_repository": {"full_name": "hopmesh/hop"}}}
    event_file.write_text(json.dumps(event))
    values = {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop", "GITHUB_REF": "refs/heads/main",
              "GITHUB_EVENT_NAME": "workflow_run", "GITHUB_EVENT_PATH": str(event_file)}
    os.environ.update(values)
    publish.require_release_event()
    for key, bad in (("conclusion", "failure"), ("event", "workflow_dispatch"), ("head_branch", "feature")):
        original = event["workflow_run"][key]
        event["workflow_run"][key] = bad
        event_file.write_text(json.dumps(event))
        try:
            publish.require_release_event()
        except publish.ReleaseError:
            pass
        else:
            raise AssertionError(f"accepted wrong {key}")
        event["workflow_run"][key] = original
print("release tests passed")
PY
bash "$root/tools/release/set-version.test.sh"
bash "$root/tools/copybara/bootstrap-mirrors.test.sh"
bash "$root/tools/release/authorize-registry.test.sh"
bash "$root/tools/release/registry.test.sh"
bash "$root/tools/release/registry-workflow.test.sh"
bash "$root/tools/release/verify-registries.test.sh"
