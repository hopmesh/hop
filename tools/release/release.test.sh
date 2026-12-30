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
for invalid in ("0.0.04", "00.0.4", "0.01.4"):
    assert not publish.VERSION.fullmatch(invalid), f"tag rail accepted {invalid}"
# Eligibility returns before mirror discovery or App issuance on old or pending sources.
saved_lookup, saved_release = publish.lookup, publish.lookup_release
saved_choose, saved_ready, saved_pending = publish.choose_source, publish.registry_ready, publish.pending_versions
saved_gate = publish.patch_wire_gate
events = []
try:
    publish.lookup = lambda *args: events.append("canonical-tag") or None
    publish.choose_source = lambda *args: events.append("native") or None
    publish.registry_ready = lambda *args: events.append("registry")
    publish.patch_wire_gate = lambda version, sha: events.append(f"wire {version} {sha}")
    publish.pending_versions = lambda *args: []
    assert not publish.decide("0.0.3", "reader")
    assert events == []
    assert not publish.decide("0.0.4", "reader")
    assert events == ["canonical-tag", "native"]
    events.clear()
    publish.choose_source = lambda *args: events.append("native") or {"id": 1, "head_sha": "c" * 40}
    assert publish.decide("0.0.4", "reader")
    assert events == ["canonical-tag", "native", "wire 0.0.4 " + "c" * 40, "registry"]
    publish.lookup = lambda *args: {"object": {"sha": "a" * 40}}
    publish.lookup_release = lambda *args: None
    assert publish.decide("0.0.4", "reader"), "an unfinished canonical draft was skipped"
    # A refused wire check stops the decision before the registry environment is read.
    events.clear()
    publish.lookup = lambda *args: events.append("canonical-tag") or None
    def refuse(version, sha):
        raise publish.ReleaseError("wire refused")
    publish.patch_wire_gate = refuse
    try:
        publish.decide("0.0.5", "reader")
    except publish.ReleaseError as error:
        assert str(error) == "wire refused"
    else:
        raise AssertionError("a refused wire check still produced a release decision")
    assert events == ["canonical-tag", "native"]
    # It defers the current version, like an unready native run, while an older release is pending.
    events.clear()
    publish.pending_versions = lambda *args: ["0.0.4"]
    assert publish.decide("0.0.5", "reader") == ["0.0.4"]
    assert events == ["canonical-tag", "native"]
finally:
    publish.lookup, publish.lookup_release = saved_lookup, saved_release
    publish.choose_source, publish.registry_ready, publish.pending_versions = saved_choose, saved_ready, saved_pending
    publish.patch_wire_gate = saved_gate

# A patch release keeps the wire versions its own source records for the stable baseline.
saved_run = publish.run
def wire_source(bundle, advert, baseline):
    files = {
        "core/hop-core/src/bundle.rs": f"//! header\npub const BUNDLE_VERSION: u8 = {bundle};\n",
        "core/hop-core/src/discover.rs": f"pub const OTHER: u8 = 9;\npub const ADVERT_VERSION: u8 = {advert};\n",
        "core/hop-core/vectors/stable-wire.json": baseline if isinstance(baseline, str) else json.dumps(baseline),
    }
    def fake_run(*args, **kwargs):
        assert args[:2] == ("git", "show") and args[2].startswith("d" * 40 + ":"), args
        return files[args[2].split(":", 1)[1]].encode()
    return fake_run
def wire_refusal(version, bundle, advert, baseline):
    publish.run = wire_source(bundle, advert, baseline)
    try:
        publish.patch_wire_gate(version, "d" * 40)
    except publish.ReleaseError as error:
        return str(error)
    return None
stable = {"release": "v0.0.4", "bundle_version": 16, "advert_version": 3}
try:
    assert wire_refusal("0.0.5", 16, 3, stable) is None, "an unchanged patch release was refused"
    refusal = wire_refusal("0.0.5", 17, 3, stable)
    assert refusal and "bundle wire version" in refusal and "declares 17" in refusal and "v0.0.4 records 16" in refusal, refusal
    refusal = wire_refusal("0.0.5", 16, 4, stable)
    assert refusal and "advert wire version" in refusal and "declares 4" in refusal and "records 3" in refusal, refusal
    assert wire_refusal("0.1.0", 17, 4, stable) is None, "a minor release may change the wire"
    assert wire_refusal("1.0.0", 17, 4, stable) is None, "a major release may change the wire"
    for broken in ({**stable, "bundle_version": "16"}, {**stable, "advert_version": True},
                   {"bundle_version": 16, "advert_version": 3}, [stable], "not json"):
        assert wire_refusal("0.0.5", 16, 3, broken), f"malformed stable baseline accepted: {broken!r}"
    publish.run = lambda *args, **kwargs: b"pub const BUNDLE_VERSION: u16 = 16;\n" if args[2].endswith("bundle.rs") else json.dumps(stable).encode()
    try:
        publish.patch_wire_gate("0.0.5", "d" * 40)
    except publish.ReleaseError as error:
        assert "exactly one BUNDLE_VERSION declaration" in str(error), error
    else:
        raise AssertionError("an unreadable wire declaration was accepted")
finally:
    publish.run = saved_run

# An older public mirror tag with no canonical release is included before the current version.
saved_github, saved_lookup, saved_release = publish.github, publish.lookup, publish.lookup_release
try:
    publish.github = lambda path, token: [{"name": "v0.0.4"}, {"name": "v0.0.3"}]
    publish.lookup = lambda path, token: None
    assert publish.pending_versions("0.0.5", "reader") == ["0.0.4"]
finally:
    publish.github, publish.lookup, publish.lookup_release = saved_github, saved_lookup, saved_release

# The read back of a new journal waits for a release list that trails the create, and gives up after
# the last delay. The v0.0.4 cut stopped here because the first read came back empty.
saved_release, saved_sleep = publish.lookup_release, publish.time.sleep
try:
    slept = []
    publish.time.sleep = slept.append
    answers = [None, None, {"id": 7}]
    publish.lookup_release = lambda repo, tag, token: answers.pop(0)
    assert publish.await_release("hopmesh/hop", "v0.0.4", "token") == {"id": 7}
    assert slept == list(publish.JOURNAL_READBACK_DELAYS[:2]), slept
    slept.clear()
    publish.lookup_release = lambda repo, tag, token: {"id": 8}
    assert publish.await_release("hopmesh/hop", "v0.0.4", "token") == {"id": 8} and slept == []
    reads = []
    publish.lookup_release = lambda repo, tag, token: reads.append(tag)
    assert publish.await_release("hopmesh/hop", "v0.0.4", "token") is None
    assert slept == list(publish.JOURNAL_READBACK_DELAYS) and len(reads) == len(slept) + 1, (slept, reads)
finally:
    publish.lookup_release, publish.time.sleep = saved_release, saved_sleep

workflow = (root / ".github/workflows/release-tags.yml").read_text()
assert "\nconcurrency:\n" not in workflow
decide_job = workflow.split("\n  decide:\n", 1)[1].split("\n  release:\n", 1)[0]
release_job = workflow.split("\n  release:\n", 1)[1]
assert "publish.py --decide" in decide_job
assert "plan.py" not in decide_job and "create-github-app-token@" not in decide_job
assert "needs: decide" in release_job and "needs.decide.outputs.eligible == 'true'" in release_job
assert "    concurrency:\n" in release_job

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

# The release source is the oldest update of main that declares the version: the commit that brought
# the version to main when it merged by itself. A later update never replaces it.
saved_git, saved_github, saved_version = publish.git, publish.github, publish.source_version
later, bump, before = "a" * 40, "b" * 40, "c" * 40
def history(*commits):
    """Newest first: (sha, version) pairs become the fake first-parent history."""
    publish.git = lambda *args: commits[0][0] if args[0] == "rev-parse" else "\n".join(sha for sha, _ in commits)
    publish.source_version = dict(commits).__getitem__
history((later, "0.0.5"), (bump, "0.0.5"), (before, "0.0.4"))
def native_run(sha, run_id, status, conclusion):
    return {"id": run_id, "head_sha": sha, "head_branch": "main", "event": "push",
            "path": ".github/workflows/native-artifacts.yml", "display_title": f"Native artifacts for {sha}",
            "status": status, "conclusion": conclusion}
runs, queries = [], []
def native_runs(path, token):
    if "git/ref/" in path:
        return {"object": {"sha": publish.git("rev-parse")}}
    queries.append(path)
    # Every run comes back whatever the query asked for, so the choice rests on the code's own check.
    return {"workflow_runs": list(runs)}
publish.github = native_runs
def refused(version, kind):
    try:
        publish.choose_source(version, None, None)
    except kind as error:
        return str(error)
    raise AssertionError(f"v{version} found a release source")
try:
    runs[:] = [native_run(later, 3, "completed", "success"), native_run(bump, 2, "in_progress", None)]
    assert publish.choose_source("0.0.5", None, None) is None, "a later commit's native run replaced the version commit's"
    runs[1] = native_run(bump, 2, "completed", "success")
    assert publish.choose_source("0.0.5", None, None)["head_sha"] == bump
    # A rerun keeps its id; a second push run for the same commit has a higher one and is the one read.
    runs.append(native_run(bump, 5, "in_progress", None))
    assert publish.choose_source("0.0.5", None, None) is None
    runs.pop()
    # The source's run is asked for by its own commit and before any later one, so a long list of
    # newer runs cannot hide a failed run and hand the release to a later commit.
    asked = len(queries)
    runs[1] = native_run(bump, 2, "completed", "failure")
    assert bump in refused("0.0.5", publish.NativeRunFailure)
    assert [path.split("head_sha=")[1].split("&")[0] for path in queries[asked:]] == [bump], queries[asked:]
    # The merge queue can land the version pull request inside one update with later ones. Nothing
    # builds its commit then, and the tip of that update is the oldest update with the version.
    runs[:] = [native_run(later, 3, "completed", "success")]
    assert publish.choose_source("0.0.5", None, None)["head_sha"] == later
    # A run that is not a push to main by this workflow, or belongs to a commit with another version, is no source.
    for wrong in ({"event": "workflow_dispatch"}, {"head_branch": "fork"}, {"path": ".github/workflows/ci.yml"},
                  {"display_title": "Native artifacts"}):
        runs[:] = [{**native_run(bump, 2, "completed", "success"), **wrong}, native_run(before, 1, "completed", "success")]
        refused("0.0.5", publish.NativeRunUnavailable)
    # A version main never declared is refused before any run is looked up.
    asked = len(queries)
    refused("0.0.6", publish.NativeRunUnavailable)
    assert len(queries) == asked, "an unknown version reached the native run lookup"
    # An older version resolves below the newer commits.
    runs[:] = [native_run(later, 3, "completed", "success"), native_run(before, 1, "completed", "success")]
    assert publish.choose_source("0.0.4", None, None)["head_sha"] == before
    # A version that left main and came back is cut from the commit that brought it back.
    again = "d" * 40
    history((again, "0.0.5"), (later, "0.0.4"), (bump, "0.0.5"), (before, "0.0.4"))
    runs[:] = [native_run(again, 4, "completed", "success"), native_run(bump, 2, "completed", "success")]
    assert publish.choose_source("0.0.5", None, None)["head_sha"] == again
    # Newer, rolled back and prerelease declarations above the version neither match nor end the search.
    history((again, "0.0.6"), (later, "0.0.4"), ("e" * 40, "0.0.5-rc.1"), (bump, "0.0.5"), (before, "0.0.4"))
    runs[:] = [native_run(again, 4, "completed", "success"), native_run(bump, 2, "completed", "success")]
    assert publish.choose_source("0.0.5", None, None)["head_sha"] == bump
    # More than one page of runs is read to the end.
    runs[:] = [native_run(again, 100 + index, "completed", "success") for index in range(100)]
    pages = iter(({"workflow_runs": list(runs)}, {"workflow_runs": [native_run(bump, 2, "completed", "success")]}))
    publish.github = lambda path, token: {"object": {"sha": again}} if "git/ref/" in path else next(pages)
    assert publish.choose_source("0.0.5", None, None)["head_sha"] == bump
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

# The draft journal is unambiguous, App-owned and contains only the expected safe bundle names.
record = {"schema": 1, "version": "0.0.4", "source_sha": "a" * 40, "native_run_id": 1,
          "native_run_attempt": 1, "mirrors": {"hop-sdk-go": {"commit": "b" * 40, "tree": "c" * 40}},
          "assets": {name: "0" * 64 for name in publish.bundle_name_sets("0.0.4")[0]}}
release = {"body": publish.record_body(record), "target_commitish": "a" * 40,
           "author": {"login": "hop-component-sync[bot]"}}
assert publish.read_record(release, "0.0.4", "hop-component-sync[bot]") == record

# The public path accepts the one additional uploaded React Native file, not arbitrary extras.
saved_lookup, saved_release, saved_source = publish.lookup, publish.lookup_release, publish.source_on_main
saved_prepare, saved_helper, saved_started = publish.prepare_source, publish.export_helper, publish.mirrors_started
pub_assets = [{"name": name, "state": "uploaded", "digest": "sha256:" + digest}
              for name, digest in record["assets"].items()]
rn = {"name": "hop-mesh-react-native-0.0.4.tgz", "state": "uploaded"}
publish.lookup = lambda *args: {"object": {"type": "commit", "sha": record["source_sha"]}}
publish.source_on_main = lambda *args: None
try:
    with tempfile.TemporaryDirectory() as temp:
        def test_public(extra, accepted):
            publish.lookup_release = lambda *args: {**release, "draft": False, "assets": [*pub_assets, *extra]}
            try:
                publish.execute_publication("0.0.4", None, None, "hop-component-sync[bot]", Path(temp))
            except publish.ReleaseError as error:
                assert not accepted and "incomplete or mismatched" in str(error), error
            else:
                assert accepted, "public release accepted an unexpected asset"
        test_public([], True)
        test_public([rn], True)
        test_public([{"name": "other.tgz", "state": "uploaded"}], False)
        test_public([{**rn, "state": "starter"}], False)
        publish.lookup_release = lambda *args: {**release, "draft": True, "assets": [*pub_assets, rn]}
        publish.prepare_source = lambda *args: root
        publish.export_helper = lambda: type("Helper", (), {"load_components": lambda self, path: {}})()
        try:
            publish.execute_publication("0.0.4", None, None, "hop-component-sync[bot]", Path(temp))
        except publish.ReleaseError as error:
            assert "incomplete canonical journal bundle" in str(error), error
        else:
            raise AssertionError("draft release accepted the extra file")
finally:
    publish.lookup, publish.lookup_release, publish.source_on_main = saved_lookup, saved_release, saved_source
    publish.prepare_source, publish.export_helper, publish.mirrors_started = saved_prepare, saved_helper, saved_started

bad_records = [
    {**record, "schema": True},
    {**record, "native_run_attempt": True},
    {**record, "unexpected": "field"},
    {**record, "assets": {**record["assets"], "../escape": "0" * 64}},
]
for bad in bad_records:
    try:
        publish.read_record({**release, "body": publish.record_body(bad)}, "0.0.4", "hop-component-sync[bot]")
    except publish.ReleaseError:
        pass
    else:
        raise AssertionError(f"invalid journal accepted: {bad}")
duplicate = release["body"].replace('"schema":1', '"schema":1,"schema":1')
try:
    publish.read_record({**release, "body": duplicate}, "0.0.4", "hop-component-sync[bot]")
except publish.ReleaseError:
    pass
else:
    raise AssertionError("duplicate journal key was accepted")
try:
    publish.read_record({**release, "author": {"login": "other"}}, "0.0.4", "hop-component-sync[bot]")
except publish.ReleaseError:
    pass
else:
    raise AssertionError("foreign journal author was accepted")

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
    return {"id": 42, "draft": True, "assets": [], "target_commitish": "a" * 40}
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
    # The shape GitHub sends for run 51279563306: native-artifacts.yml sets `run-name`, so the run is
    # named after its commit and only `path` says which workflow it is.
    native = ".github/workflows/native-artifacts.yml"
    event = {"action": "completed", "repository": {"full_name": "hopmesh/hop"},
             "workflow": {"name": "Native artifacts", "path": native},
             "workflow_run": {"name": "Native artifacts for 3f9f47ca43efef829f627fc7df9e713e5080a80b",
                              "path": native, "conclusion": "success", "event": "push",
                              "head_branch": "main", "head_repository": {"full_name": "hopmesh/hop"}}}
    event_file.write_text(json.dumps(event))
    values = {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop", "GITHUB_REF": "refs/heads/main",
              "GITHUB_EVENT_NAME": "workflow_run", "GITHUB_EVENT_PATH": str(event_file)}
    os.environ.update(values)
    publish.require_release_event()
    def rejected(candidate):
        event_file.write_text(json.dumps(candidate))
        try:
            publish.require_release_event()
        except publish.ReleaseError:
            return True
        return False
    for key, bad in (("conclusion", "failure"), ("event", "workflow_dispatch"), ("head_branch", "feature"),
                     ("path", ".github/workflows/ci.yml")):
        assert rejected({**event, "workflow_run": {**event["workflow_run"], key: bad}}), f"accepted wrong {key}"
    sync = ".github/workflows/sync-components.yml"
    by_sync = {**event, "workflow": {"name": "Sync component", "path": sync},
               "workflow_run": {**event["workflow_run"], "name": "Sync component", "path": sync}}
    assert not rejected(by_sync), "the sync workflow's completion was refused"
    # One report of the path is enough; either report alone decides.
    assert not rejected({key: value for key, value in event.items() if key != "workflow"})
    without_run_path = {**event, "workflow_run": {k: v for k, v in event["workflow_run"].items() if k != "path"}}
    assert not rejected(without_run_path)
    # A trusted name does not stand in for the file, and two reports must agree.
    named_only = {key: value for key, value in without_run_path.items() if key != "workflow"}
    named_only["workflow_run"] = {**named_only["workflow_run"], "name": "Native artifacts"}
    assert rejected(named_only), "a run was authorized by its name alone"
    assert rejected({**event, "workflow": {"name": "Native artifacts", "path": ".github/workflows/ci.yml"}})
    assert rejected({**event, "workflow": "Native artifacts"} | {"workflow_run": without_run_path["workflow_run"]})
print("release tests passed")
PY
bash "$root/tools/release/set-version.test.sh"
bash "$root/tools/copybara/bootstrap-mirrors.test.sh"
bash "$root/tools/release/authorize-registry.test.sh"
bash "$root/tools/release/registry.test.sh"
bash "$root/tools/release/registry-workflow.test.sh"
bash "$root/tools/release/verify-registries.test.sh"
bash "$root/tools/release/public-bundle.test.sh"
bash "$root/tools/release/publish-recovery.test.sh"
