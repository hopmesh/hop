#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import base64
import hashlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

root = Path(sys.argv[1])
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, root / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
publish_path = Path(os.environ.get("PUBLISH_SOURCE", str(root / "tools/release/publish.py")))
pub = load("publish", publish_path)
helper = load("provenance", "tools/release-provenance.py")
sha, newer = "a" * 40, "b" * 40
version, bot = "0.0.4", "hop-component-sync[bot]"
expected_go = {
    "native-artifacts.json", "native-artifacts.json.sig", "native-artifacts.provenance.sigstore.json",
    "libhop-x86_64-unknown-linux-gnu.tar.gz", "libhop-aarch64-unknown-linux-gnu.tar.gz",
    "libhop-x86_64-apple-darwin.tar.gz", "libhop-aarch64-apple-darwin.tar.gz",
}
assert set(pub.GO_RELEASE_ASSETS) == expected_go

# The v0.1.0 journal records a bundle from before the wasm32 target. Later versions must list it.
for recorded, accepted in (("0.1.0", True), ("0.2.0", False)):
    assets = {name: "0" * 64 for name in pub.bundle_name_sets(recorded)[0] if "wasm32" not in name}
    record = {"schema": 1, "version": recorded, "source_sha": sha, "native_run_id": 1, "native_run_attempt": 1,
              "mirrors": {"hop-sdk-go": {"commit": sha, "tree": sha}}, "assets": assets}
    release = {"body": pub.record_body(record), "target_commitish": sha, "author": {"login": bot}}
    try:
        pub.read_record(release, recorded, bot)
    except pub.ReleaseError:
        assert not accepted, f"the v{recorded} release record without wasm32 was refused"
    else:
        assert accepted, f"the v{recorded} release record without wasm32 was accepted"
with tempfile.TemporaryDirectory() as temp:
    t = Path(temp)
    paths = ["sdk/apple", "sdk/go", "sdk/crystal", "sdk/iyi", "sdk/hop.h", "THIRD-PARTY-NOTICES.md",
             "tools/release-provenance.py", "tools/release-artifact.py", "tools/package-export-smoke.py",
             "tools/copybara/components.json", "tools/copybara/copy.bara.sky", "tools/native-artifacts.py",
             "tools/native-artifacts.schema.json", "tools/native-artifacts-public.pem"]
    archive = subprocess.run(["git", "archive", "HEAD", "--", *paths], cwd=root,
                             stdout=subprocess.PIPE, check=True).stdout
    tar_path = t / "source.tar"
    tar_path.write_bytes(archive)
    source = t / "source-fixture"
    source.mkdir()
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(source, filter="data")
    components = helper.load_components(source / "tools/copybara/components.json")
    commits = {name: str(index) * 40 for index, name in enumerate(sorted(components), 1)}
    trees = {name: pub.tree_id(helper.expected_export_tree(source, name, components)) for name in components}
    bundle = t / "fake-bundle"
    bundle.mkdir()
    for name in pub.bundle_name_sets(version)[0]:
        (bundle / name).write_bytes(("fixture:" + name).encode())
    saved_run = pub.run
    pub.run = lambda *args, **kwargs: b""
    try:
        apple_text = pub.apple_package(source, bundle, version)
    finally:
        pub.run = saved_run
    apple_export = helper.expected_export_tree(source, "hop-sdk-apple", components)
    apple_export["Package.swift"] = ("100644", apple_text.encode())
    apple_tree = pub.tree_id(apple_export)
    native_archive = io.BytesIO()
    with zipfile.ZipFile(native_archive, "w") as artifact_zip:
        for name in sorted(pub.bundle_name_sets(version)[0]):
            payload = json.dumps({"source_sha": sha, "tag": "v0.0.4"}).encode() if name == "native-artifacts.json" else ("fixture:" + name).encode()
            artifact_zip.writestr(name, payload)
    state = {"main": sha, "source": sha, "version": version, "commits": commits, "trees": trees,
             "apple_tree": apple_tree, "apple_commit": "d" * 40, "releases": {}, "refs": {},
             "next_id": 1, "fail_canonical_patch": False, "fail_mirror_patch": False,
             "missing_registry_policy": False, "native_pending": False, "native_current_attempt": 1,
             "current_version": version, "fail_upload_once": False,
             "native_archive": base64.b64encode(native_archive.getvalue()).decode(), "assets": {}}
    state_path, log = t / "state.json", t / "gh.log"
    state_path.write_text(json.dumps(state))
    event = t / "event.json"
    event.write_text(json.dumps({"action": "completed", "repository": {"full_name": "hopmesh/hop"},
        "workflow": {"name": "Native artifacts", "path": ".github/workflows/native-artifacts.yml"},
        "workflow_run": {"name": "Native artifacts for " + "a" * 40,
                         "path": ".github/workflows/native-artifacts.yml",
                         "conclusion": "success", "event": "push",
                         "head_branch": "main", "head_repository": {"full_name": "hopmesh/hop"}}}))
    gh = t / "gh"
    gh.write_text(f'''#!{sys.executable}
import base64, hashlib, json, os, re, sys
from pathlib import Path
from urllib.parse import urlsplit
state_path = Path(os.environ["GH_STATE"])
s = json.loads(state_path.read_text())
a = sys.argv[1:]
log = Path(os.environ["GH_LOG"])
def save(): state_path.write_text(json.dumps(s))
def emit(value): print(json.dumps(value))
def missing(): print("HTTP 404", file=sys.stderr); sys.exit(1)
def repo_from(path):
    match = re.match(r"/repos/([^/]+/[^/]+)(/.*)", path)
    if not match: raise RuntimeError(path)
    return match.group(1), match.group(2)
with log.open("a") as f: f.write(json.dumps(a) + "\\n")
if a[:2] == ["release", "upload"]:
    tag, filename = a[2], Path(a[3]); repo = a[a.index("--repo") + 1]
    release = s["releases"][repo][tag]
    data = filename.read_bytes(); asset_id = s["next_id"]; s["next_id"] += 1
    if (repo == "hopmesh/hop" and s["fail_upload_once"]) or (repo == "hopmesh/hop-sdk-apple" and s.get("fail_apple_upload")) or (repo == "hopmesh/hop-sdk-go" and s.get("fail_go_upload")):
        s["fail_upload_once"] = False
        s["fail_apple_upload"] = False
        s["fail_go_upload"] = False
        release["assets"].append({{"id":asset_id,"name":filename.name,"state":"starter","digest":None}})
        save(); print("injected upload failure", file=sys.stderr); sys.exit(1)
    release["assets"].append({{"id":asset_id,"name":filename.name,"state":"uploaded","digest":"sha256:"+hashlib.sha256(data).hexdigest()}})
    s["assets"][str(asset_id)] = base64.b64encode(data).decode(); save(); sys.exit(0)
if not a or a[0] != "api": raise RuntimeError(a)
method = a[a.index("--method") + 1] if "--method" in a else "GET"
path = next((x for x in a if x.startswith("/repos/")), None)
if not path: raise RuntimeError(a)
repo, resource = repo_from(urlsplit(path).path)
if method == "GET":
    if repo == "hopmesh/hop" and resource == "/git/ref/heads/main": emit({{"object":{{"sha":s["main"]}}}})
    elif repo == "hopmesh/hop" and resource.startswith("/actions/workflows/native-artifacts.yml/runs"):
        source = s["source"]; emit({{"workflow_runs":[{{"id":12,"run_attempt":s["native_current_attempt"],"head_sha":source,"head_branch":"main","event":"push","path":".github/workflows/native-artifacts.yml","display_title":"Native artifacts for "+source,"status":"in_progress" if s["native_pending"] else "completed","conclusion":None if s["native_pending"] else ("failure" if s.get("native_failed") else "success")}}]}})
    elif repo == "hopmesh/hop" and resource == "/actions/runs/12/attempts/1":
        emit({{"id":12,"run_attempt":1,"head_sha":s["source"],"head_branch":"main","event":"push","path":".github/workflows/native-artifacts.yml","display_title":"Native artifacts for "+s["source"],"status":"completed","conclusion":"success"}})
    elif repo == "hopmesh/hop" and resource == "/actions/runs/12/artifacts":
        emit({{"total_count":1,"artifacts":[{{"id":88,"name":"native-release-bundle-1","expired":False}}]}})
    elif repo == "hopmesh/hop" and resource == "/actions/artifacts/88/zip":
        sys.stdout.buffer.write(base64.b64decode(s["native_archive"]))
    elif repo == "hopmesh/hop" and resource == "/environments/registry": emit({{"name":"registry","deployment_branch_policy":{{"custom_branch_policies":True,"protected_branches":False}},"protection_rules":[]}})
    elif repo == "hopmesh/hop" and resource.endswith("/deployment-branch-policies"):
        emit({{"total_count":0,"branch_policies":[]}} if s["missing_registry_policy"] else {{"total_count":1,"branch_policies":[{{"name":"v*","type":"tag"}}]}})
    elif resource.startswith("/git/ref/tags/"):
        tag = resource.rsplit("/",1)[-1]; value = s["refs"].get(repo,{{}}).get(tag)
        if repo == "hopmesh/hop-sdk-apple" and s.get("inject_apple_ref_at"):
            s["apple_ref_reads"] = s.get("apple_ref_reads", 0) + 1
            if s["apple_ref_reads"] == s["inject_apple_ref_at"]:
                value = s["commits"]["hop-sdk-apple"]
                s["refs"].setdefault(repo, {{}})[tag] = value
            save()
        if not value: missing()
        emit({{"object":{{"type":"commit","sha":value}}}})
    elif resource == "/releases":
        listed = list(s["releases"].get(repo,{{}}).values())
        # A release list that trails a create: the new journal is missing from the next reads.
        if repo == "hopmesh/hop" and s.get("hidden_reads"):
            s["hidden_reads"] -= 1; save()
            listed = [item for item in listed if item["tag_name"] != s["hidden_release"]]
        emit(listed)
    elif resource == "/tags": emit([{{"name": tag}} for tag in s["refs"].get(repo,{{}})])
    elif repo == "hopmesh/hop" and resource.startswith("/releases/assets/"):
        sys.stdout.buffer.write(base64.b64decode(s["assets"][resource.rsplit("/",1)[-1]]))
    elif resource == "/commits":
        name=repo.split("/")[-1]; emit([{{"sha":s["commits"][name],"commit":{{"tree":{{"sha":s["trees"][name]}}}}}}])
    elif resource.startswith("/git/commits/"):
        name=repo.split("/")[-1]; commit=resource.rsplit("/",1)[-1]
        if commit == s["apple_commit"] or commit in s.get("apple_old_commits", []): emit({{"tree":{{"sha":s["apple_tree"]}},"parents":[{{"sha":s["commits"][name]}}]}})
        else: emit({{"tree":{{"sha":s["trees"][name]}},"parents":[]}})
    elif resource.startswith("/compare/"):
        value=resource.split("/",2)[2].split("...",1)[0]; emit({{"status":"ahead","merge_base_commit":{{"sha":value}}}})
    else: raise RuntimeError((repo, resource, a))
    sys.exit(0)
body = json.load(sys.stdin) if "--input" in a else {{}}
if method == "POST" and resource == "/releases":
    rid=s["next_id"]; s["next_id"] += 1
    body.update({{"id":rid,"author":{{"login":os.environ["RELEASE_BOT"]}},"assets":[]}})
    if repo == "hopmesh/hop" and s.get("lag_release_list"):
        s["hidden_release"] = body["tag_name"]; s["hidden_reads"] = s.pop("lag_release_list")
    s["releases"].setdefault(repo,{{}})[body["tag_name"]]=body; save(); emit(body)
elif method == "POST" and resource == "/git/blobs": emit({{"sha":"e"*40}})
elif method == "POST" and resource == "/git/trees": emit({{"sha":s["apple_tree"]}})
elif method == "POST" and resource == "/git/commits": emit({{"sha":s["apple_commit"]}})
elif method == "POST" and resource == "/git/refs":
    tag=body["ref"].rsplit("/",1)[-1]; assert tag not in s["refs"].get(repo,{{}})
    s["refs"].setdefault(repo,{{}})[tag]=body["sha"]; save(); emit({{}})
elif method == "DELETE" and resource.startswith("/releases/assets/"):
    asset_id=int(resource.rsplit("/",1)[-1])
    for release in s["releases"].get(repo,{{}}).values():
        release["assets"]=[item for item in release["assets"] if item["id"] != asset_id]
    s["assets"].pop(str(asset_id), None); save()
elif method == "PATCH" and resource.startswith("/releases/"):
    release=next(item for item in s["releases"][repo].values() if item["id"] == int(resource.rsplit("/",1)[-1]))
    if repo == "hopmesh/hop" and s["fail_canonical_patch"]:
        s["fail_canonical_patch"]=False; save(); print("injected failure", file=sys.stderr); sys.exit(1)
    if repo == "hopmesh/hop-sdk-crystal" and s["fail_mirror_patch"]:
        s["fail_mirror_patch"]=False; save(); print("injected mirror failure", file=sys.stderr); sys.exit(1)
    release.update(body); save(); emit(release)
else: raise RuntimeError((method, repo, resource))
''')
    gh.chmod(0o755)
    git = t / "git"
    git.write_text(f'''#!{sys.executable}
import json, os, sys
from pathlib import Path
s=json.loads(Path(os.environ["GH_STATE"]).read_text())
a=sys.argv[1:]
if a[0] == "archive": sys.stdout.buffer.write(Path(os.environ["SOURCE_TAR"]).read_bytes())
elif a[0] == "show":
    target, path = a[1].split(":",1)
    if path == "Cargo.toml":
        value=s["current_version"] if target == s["main"] else "0.0.4"
        print('[workspace.package]\\nversion = "' + value + '"')
    elif path == "core/hop-core/vectors/stable-wire.json":
        print(json.dumps(dict(release="v0.0.4", bundle_version=16, advert_version=3)))
    elif path == "core/hop-core/src/bundle.rs":
        print("pub const BUNDLE_VERSION: u8 = " + str(s.get("wire_bundle", 16)) + ";")
    elif path == "core/hop-core/src/discover.rs": print("pub const ADVERT_VERSION: u8 = 3;")
    else: raise RuntimeError(a)
elif a[0] == "rev-parse": print(s["main"])
elif a[0] == "rev-list": print(s["main"] + ("\\n" + s["source"] if s["main"] != s["source"] else ""))
elif a[0] == "merge-base": pass
else: raise RuntimeError(a)
''')
    git.chmod(0o755)
    fake_python = t / "python3"
    names = sorted(pub.bundle_name_sets(version)[0])
    fake_python.write_text(f'''#!{sys.executable}
import os, sys
from pathlib import Path
a=sys.argv[1:]
if a[0].endswith("native-artifacts.py"):
    cmd=a[1]
    if cmd == "authorize-ci" and os.environ.get("FAIL_CI") == "1": sys.exit(1)
    if cmd == "verify-provenance":
        if os.environ.get("FAIL_PROVENANCE") == "1": sys.exit(1)
        import json
        manifest=json.loads(Path(a[a.index("--manifest")+1]).read_text())
        if manifest["source_sha"] != a[a.index("--source-sha")+1] or manifest["tag"] != a[a.index("--tag")+1]: sys.exit(1)
    if cmd == "download-github":
        import json
        out=Path(a[a.index("--output")+1]); out.mkdir()
        for name in {names!r}: (out/name).write_bytes(("fixture:"+name).encode())
        source=a[a.index("--source-sha")+1]
        (out/"native-artifacts.json").write_text(json.dumps({{"source_sha":source,"tag":"v0.0.4"}}))
elif a[0].endswith("apple-pin-guard.py"): pass
elif a[0] == "-c":
    import json
    print(json.loads(Path(os.environ["GH_STATE"]).read_text())["current_version"])
elif a[0].endswith("publish.py"): os.execv("{sys.executable}", ["{sys.executable}", *a])
else: raise RuntimeError(a)
''')
    fake_python.chmod(0o755)
    env = os.environ.copy()
    env.update({"PATH": str(t) + os.pathsep + env["PATH"], "GH_STATE": str(state_path), "GH_LOG": str(log),
        "SOURCE_TAR": str(tar_path), "GH_TOKEN": "fixture-app", "SOURCE_TOKEN": "fixture-read",
        "RELEASE_BOT": bot, "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop",
        "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "workflow_run", "GITHUB_EVENT_PATH": str(event)})
    decision_output = t / "decision-output"
    decision_env = dict(env)
    decision_env.pop("GH_TOKEN", None)
    decision_env.pop("RELEASE_BOT", None)
    decision_env["GITHUB_OUTPUT"] = str(decision_output)
    old_decision = subprocess.run([sys.executable, str(publish_path), "--decide",
                                   "--version", "0.0.3"], cwd=root, env=decision_env, capture_output=True)
    assert old_decision.returncode == 0 and "eligible=false" in decision_output.read_text()
    assert not log.exists(), "old-version decision made any GitHub request"
    pending = dict(state)
    pending["native_pending"] = True
    state_path.write_text(json.dumps(pending))
    decision_output.write_text("")
    pending_decision = subprocess.run([sys.executable, str(publish_path), "--decide",
                                       "--version", version], cwd=root, env=decision_env, capture_output=True)
    assert pending_decision.returncode == 0 and "eligible=false" in decision_output.read_text()
    requests = [json.loads(line) for line in log.read_text().splitlines()]
    assert all("--method" not in call for call in requests), requests
    state_path.write_text(json.dumps(state))
    command = [sys.executable, str(publish_path), "--version", version]
    def run(**extra):
        return subprocess.run(command, cwd=root, env={**env, **extra}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    case = os.environ.get("RECOVERY_CASE")
    if case == "apple-retry":
        initial = dict(state, fail_apple_upload=True)
        state_path.write_text(json.dumps(initial))
        first = run()
        assert first.returncode != 0 and "injected upload failure" in first.stderr, first.stderr
        partial = json.loads(state_path.read_text())
        assert partial["releases"]["hopmesh/hop-sdk-apple"]["v0.0.4"]["draft"]
        assert "v0.0.4" not in partial["refs"].get("hopmesh/hop-sdk-apple", {})
        partial["apple_old_commits"] = [partial["apple_commit"]]
        partial["apple_commit"] = "c" * 40
        state_path.write_text(json.dumps(partial))
        before = len(log.read_text().splitlines())
        retry = run()
        assert retry.returncode == 0, "CR1 retry did not converge on the recorded Apple target"
        settled = json.loads(state_path.read_text())
        assert settled["refs"]["hopmesh/hop-sdk-apple"]["v0.0.4"] == "d" * 40
        retry_calls = [json.loads(line) for line in log.read_text().splitlines()[before:]]
        assert not any("--method" in call and "POST" in call and
                       "/repos/hopmesh/hop-sdk-apple/git/commits" in call for call in retry_calls)
        print("CR1 Apple retry passed")
        sys.exit(0)
    if case == "older-current-unready":
        for status in (os.environ.get("RECOVERY_STATUS", "pending"),):
            initial = dict(state, main=newer, source=newer, current_version="0.0.5",
                           native_pending=status == "pending", native_failed=status == "failed",
                           refs={"hopmesh/hop-sdk-apple": {"v0.0.4": "d" * 40}})
            state_path.write_text(json.dumps(initial))
            decision_output.write_text("")
            result = subprocess.run([sys.executable, str(publish_path), "--decide",
                                     "--version", "0.0.5"], cwd=root, env=decision_env, capture_output=True, text=True)
            assert result.returncode == 0 and "versions=0.0.4\n" in decision_output.read_text(), f"CR3 {status}: {result.stdout} {result.stderr}"
        print("CR3 older recovery with unready current run passed")
        sys.exit(0)
    if case == "queued-refresh":
        workflow = (root / ".github/workflows/release-tags.yml").read_text()
        marker = "      - name: Refresh release eligibility after acquiring concurrency"
        assert marker in workflow, "CR5 queued refresh step missing"
        step = workflow.split(marker, 1)[1].split("      - name:", 1)[0]
        script = step.split("        run: |\n", 1)[1]
        script = "\n".join(line[10:] for line in script.splitlines() if line.startswith("          "))
        assert workflow.index(marker) < workflow.index("      - name: Mint canonical and mirror release token")
        for name in ("Resolve component repositories", "Require every component mirror",
                     "Mint canonical and mirror release token", "Verify and publish signed release"):
            block = workflow.split("      - name: " + name, 1)[1].split("      - name:", 1)[0]
            assert "if: ${{ steps.refresh.outputs.eligible == 'true' }}" in block, name
        assert "VERSIONS: ${{ steps.refresh.outputs.versions }}" in workflow
        initial = dict(state, main=newer, source=newer, current_version="0.0.5",
                       refs={"hopmesh/hop-sdk-apple": {"v0.0.4": "d" * 40}})
        state_path.write_text(json.dumps(initial))
        decision_output.write_text("")
        result = subprocess.run(["bash", "-c", script], cwd=root, env=decision_env, capture_output=True, text=True)
        assert result.returncode == 0 and "versions=0.0.4 0.0.5" in decision_output.read_text(), f"CR5 refreshed decision: {result.stdout} {result.stderr}"
        initial["current_version"] = "0.0.3"
        state_path.write_text(json.dumps(initial))
        decision_output.write_text("")
        before = log.read_text()
        result = subprocess.run(["bash", "-c", script], cwd=root, env=decision_env, capture_output=True, text=True)
        assert result.returncode == 0 and "eligible=false" in decision_output.read_text()
        assert log.read_text() == before, "below-floor refresh made a GitHub request"
        print("CR5 queued decision refresh passed")
        sys.exit(0)
    if case == "older-private-interruption":
        state_path.write_text(json.dumps(dict(state, fail_go_upload=True)))
        first = run()
        assert first.returncode != 0 and "injected upload failure" in first.stderr, first.stderr
        partial = json.loads(state_path.read_text())
        assert "v0.0.4" in partial["refs"]["hopmesh/hop-sdk-apple"]
        assert partial["releases"]["hopmesh/hop-sdk-go"]["v0.0.4"]["draft"]
        partial.update(main=newer, source=newer, current_version="0.0.5", native_pending=True)
        state_path.write_text(json.dumps(partial))
        decision_output.write_text("")
        result = subprocess.run([sys.executable, str(publish_path), "--decide",
                                 "--version", "0.0.5"], cwd=root, env=decision_env, capture_output=True, text=True)
        assert result.returncode == 0 and "versions=0.0.4\n" in decision_output.read_text(), f"CR3 interrupted private upload discovery: {result.stdout} {result.stderr}"
        resumed = run()
        assert resumed.returncode == 0, resumed.stderr
        settled = json.loads(state_path.read_text())
        assert settled["releases"]["hopmesh/hop"]["v0.0.4"]["draft"] is False
        print("CR3 discovered interrupted private upload resumed")
        sys.exit(0)
    if case == "apple-ref-race":
        initial = dict(state, inject_apple_ref_at=4)
        state_path.write_text(json.dumps(initial))
        result = run()
        settled = json.loads(state_path.read_text())
        assert result.returncode != 0 and "v0.0.4" not in settled["refs"].get("hopmesh/hop", {}), f"CR6 unvalidated Apple ref accepted: {result.stdout} {result.stderr}"
        print("CR6 Apple ref race rejected")
        sys.exit(0)
    for key in ("FAIL_CI", "FAIL_PROVENANCE"):
        before = json.loads(state_path.read_text())
        result = run(**{key: "1"})
        assert result.returncode != 0, (key, result.stdout, result.stderr)
        assert json.loads(state_path.read_text()) == before, f"{key} caused a release write"
    missing_policy = dict(state)
    missing_policy["missing_registry_policy"] = True
    state_path.write_text(json.dumps(missing_policy))
    rejected = run()
    assert rejected.returncode != 0 and "registry environment" in rejected.stderr
    untouched = json.loads(state_path.read_text())
    assert not untouched["releases"] and not untouched["refs"], "missing registry policy caused release writes"
    state_path.write_text(json.dumps(state))

    # The release list trails the new journal by one read here, as it did on the v0.0.4 cut. The run
    # has to wait for it and carry on to the injected failure, not stop at the read back.
    s = json.loads(state_path.read_text()); s["fail_canonical_patch"] = True; s["lag_release_list"] = 1
    state_path.write_text(json.dumps(s))
    log.write_text("")
    first = run()
    assert first.returncode != 0 and "injected failure" in first.stderr, (first.stdout, first.stderr)
    s = json.loads(state_path.read_text())
    assert s["hidden_reads"] == 0, "the lagging release list was never read"
    journals = [line for line in map(json.loads, log.read_text().splitlines())
                if line[:4] == ["api", "--method", "POST", "/repos/hopmesh/hop/releases"]]
    assert len(journals) == 1, "the read back retry created a second journal"
    assert s["refs"]["hopmesh/hop"]["v" + version] == sha
    draft = s["releases"]["hopmesh/hop"]["v" + version]
    assert draft["draft"] is True and sha in draft["body"]
    go = s["releases"]["hopmesh/hop-sdk-go"]["v" + version]
    assert {asset["name"] for asset in go["assets"]} == expected_go
    assert all(not s["releases"]["hopmesh/" + name]["v" + version]["draft"] for name in components)
    for name, expected in commits.items():
        actual = s["refs"]["hopmesh/" + name]["v" + version]
        assert actual == (s["apple_commit"] if name == "hop-sdk-apple" else expected), name
    decision_output.write_text("")
    retry_decision = subprocess.run([sys.executable, str(publish_path), "--decide",
                                     "--version", version], cwd=root, env=decision_env, capture_output=True)
    assert retry_decision.returncode == 0 and "eligible=true" in decision_output.read_text(), (
        retry_decision.stdout, retry_decision.stderr
    )
    s["main"] = newer
    state_path.write_text(json.dumps(s))
    second = run()
    assert second.returncode == 0, (second.stdout, second.stderr)
    s = json.loads(state_path.read_text())
    assert s["releases"]["hopmesh/hop"]["v" + version]["draft"] is False
    assert s["refs"]["hopmesh/hop"]["v" + version] == sha, "retry changed source"
    writes = [json.loads(line) for line in log.read_text().splitlines()]
    write_calls = [line for line in writes if line[:2] == ["release", "upload"] or "--method" in line]
    assert write_calls[0][:4] == ["api", "--method", "POST", "/repos/hopmesh/hop/releases"], write_calls[0]
    first_mirror = next(index for index, call in enumerate(write_calls) if any("hop-sdk-" in part for part in call))
    assert first_mirror > 0, "mirror write preceded the source-bound journal"
    ref_writes = [line for line in write_calls if len(line) > 3 and line[:3] == ["api", "--method", "POST"] and line[3].endswith("/git/refs")]
    assert ref_writes[-1][3] == "/repos/hopmesh/hop/git/refs", ref_writes
    go_uploads = [line for line in writes if line[:2] == ["release", "upload"] and line[-1] == "hopmesh/hop-sdk-go"]
    assert {Path(line[3]).name for line in go_uploads} == expected_go

    # A retry after Apple is public must reuse source A even after main gains source B.
    fresh = dict(state)
    fresh["fail_mirror_patch"] = True
    state_path.write_text(json.dumps(fresh))
    interrupted = run()
    assert interrupted.returncode != 0 and "injected mirror failure" in interrupted.stderr
    partial = json.loads(state_path.read_text())
    assert partial["releases"]["hopmesh/hop-sdk-apple"]["v" + version]["draft"] is False
    assert "hopmesh/hop" not in partial["refs"]
    # A tampered journal cannot pivot the already-started version to source B.
    tampered = json.loads(json.dumps(partial))
    journal = tampered["releases"]["hopmesh/hop"]["v" + version]
    record = json.loads(journal["body"].split("\n")[1])
    record["source_sha"] = newer
    journal["body"] = pub.record_body(record)
    journal["target_commitish"] = newer
    tampered["main"] = newer
    state_path.write_text(json.dumps(tampered))
    log_before = len(log.read_text().splitlines())
    refused = run()
    assert refused.returncode != 0, "tampered release record was accepted"
    assert json.loads(state_path.read_text()) == tampered, "tampered record caused a release write"
    recent = [json.loads(line) for line in log.read_text().splitlines()[log_before:]]
    assert all("--method" not in call and call[:2] != ["release", "upload"] for call in recent), recent
    partial["main"] = newer
    partial["source"] = newer
    partial["current_version"] = "0.0.5"
    # A patch release that changes the wire version is deferred; the pending recovery still runs.
    partial["wire_bundle"] = 17
    state_path.write_text(json.dumps(partial))
    decision_output.write_text("")
    wire_refused = subprocess.run([sys.executable, str(publish_path), "--decide",
                                   "--version", "0.0.5"], cwd=root, env=decision_env,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    assert wire_refused.returncode == 0, (wire_refused.stdout, wire_refused.stderr)
    assert "patch release v0.0.5 changes the bundle wire version" in wire_refused.stderr, wire_refused.stderr
    assert "versions=0.0.4\n" in decision_output.read_text(), decision_output.read_text()
    del partial["wire_bundle"]
    state_path.write_text(json.dumps(partial))
    decision_output.write_text("")
    discovery = subprocess.run([sys.executable, str(publish_path), "--decide",
                                "--version", "0.0.5"], cwd=root, env=decision_env,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    assert discovery.returncode == 0, (discovery.stdout, discovery.stderr)
    assert "versions=0.0.4 0.0.5" in decision_output.read_text(), decision_output.read_text()
    resumed = run()
    assert resumed.returncode == 0, (resumed.stdout, resumed.stderr)
    settled = json.loads(state_path.read_text())
    assert settled["refs"]["hopmesh/hop"]["v" + version] == sha
    assert settled["releases"]["hopmesh/hop"]["v" + version]["draft"] is False
    # An interrupted private journal upload can repair its starter asset without changing source.
    fresh = dict(state)
    fresh["fail_upload_once"] = True
    state_path.write_text(json.dumps(fresh))
    interrupted = run()
    assert interrupted.returncode != 0 and "injected upload failure" in interrupted.stderr
    partial = json.loads(state_path.read_text())
    assert not partial["refs"] and "hopmesh/hop-sdk-apple" not in partial["releases"]
    assert partial["releases"]["hopmesh/hop"]["v" + version]["assets"][0]["state"] == "starter"
    partial["native_current_attempt"] = 2
    partial["main"] = newer
    state_path.write_text(json.dumps(partial))
    resumed = run()
    assert resumed.returncode == 0, (resumed.stdout, resumed.stderr)
    settled = json.loads(state_path.read_text())
    assert settled["refs"]["hopmesh/hop"]["v" + version] == sha
    assert settled["releases"]["hopmesh/hop"]["v" + version]["draft"] is False
    print("release orchestration tests passed: bad CI, bad provenance, exact Go assets, mirror and canonical retry")
PY

if [[ -z "${RECOVERY_CASE:-}" ]]; then
  for case in apple-retry older-current-unready apple-ref-race queued-refresh older-private-interruption; do
    RECOVERY_CASE="$case" bash "$0"
  done
  RECOVERY_CASE=older-current-unready RECOVERY_STATUS=failed bash "$0"
fi
