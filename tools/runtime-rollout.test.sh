#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import socket
import tempfile
import threading
import time

source = Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix="runtime-rollout-test-") as temp:
    root = Path(temp)
    (root / "tools").mkdir()
    for name in ("runtime-rollout.py", "runtime-images.json"):
        shutil.copyfile(source / "tools" / name, root / "tools" / name)
    manifest = json.loads((root / "tools/runtime-images.json").read_text())
    images = manifest["images"]
    for image in images.values():
        for file in (image["dockerfile"], *image["files"]):
            dest = root / file
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source / file, dest)
        for crate in image["crates"]:
            for file in (f"{crate}/Cargo.toml", f"{crate}/src/lib.rs"):
                path = root / file
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('[package]\nname = "fixture"\n' if file.endswith("Cargo.toml") else "initial\n")
    for file in ("Cargo.toml", "Cargo.lock"):
        (root / file).write_text("initial\n")
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root, text=True, stderr=subprocess.PIPE).strip()
    git("init", "-q")
    git("config", "user.name", "Runtime Test")
    git("config", "user.email", "runtime@example.invalid")
    def commit():
        git("add", ".")
        git("commit", "-qm", "fixture")
        return git("rev-parse", "HEAD")
    tip = commit()
    registry = "us-central1-docker.pkg.dev/hop-mesh/hop"
    ref = lambda name: f"{registry}/{name}@sha256:" + "1" * 64
    def outputs(sha, name="hop-relayd"):
        return {"drift_inputs": {"value": {"deployment_source_sha": sha, images[name]["recorded_as"]: ref(name)}}}
    # The slowest of these runs took 1.1 s when measured (97 runs, 2026-12-27). One that is still
    # going after LIMIT seconds is stopped and the test fails at that call. Without the limit the
    # test waits on it for as long as the job may run, and a `drained` that never gives up is one
    # of the faults this file is here to catch.
    LIMIT = 30
    def run(*args, env=None):
        return subprocess.run([sys.executable, str(root / "tools/runtime-rollout.py"), *args], cwd=root,
                              env=env, text=True, capture_output=True, timeout=LIMIT)
    def image(name, recorded, at, expected, code=0):
        record = root / "record.json"
        record.write_text(json.dumps(recorded))
        result = run("image", name, "--outputs", str(record), "--at", at, "--registry", registry)
        assert result.returncode == code and result.stdout.strip() == expected, (name, result)
        return result
    def change(path):
        target = root / path
        target.write_text(target.read_text() + "\n")
        return commit()
    for label, path in (
        ("workspace manifest", "Cargo.toml"), ("lockfile", "Cargo.lock"),
        ("image manifest", "tools/runtime-images.json"), ("Dockerfile", images["hop-relayd"]["dockerfile"]),
        ("crate manifest", "core/hop-core/Cargo.toml"), ("crate source", "core/hop-core/src/lib.rs"),
    ):
        old = tip
        tip = change(path)
        image("hop-relayd", outputs(old), tip, "")
        print(f"ok   [image input {label} builds]")
    asset = root / "core/hop-core/assets/x.txt"
    asset.parent.mkdir(parents=True)
    asset.write_text("release-only asset\n")
    old, tip = tip, commit()
    image("hop-relayd", outputs(old), tip, "")
    print("ok   [crate file outside src builds]")
    for path in (".dockerignore", images["hop-relayd"]["dockerfile"] + ".dockerignore"):
        (root / path).write_text("target\n")
        old, tip = tip, commit()
        image("hop-relayd", outputs(old), tip, "")
        print(f"ok   [image input {path} builds]")
    old = tip
    tip = change(images["hop-example"]["files"][0])
    image("hop-example", outputs(old, "hop-example"), tip, "")
    image("hop-relayd", outputs(old), tip, ref("hop-relayd"))
    print("ok   [example file builds example and keeps relay]")
    before = tip
    path = root / "core/hop-core/src/lib.rs"
    original = path.read_text()
    tip = change("core/hop-core/src/lib.rs")
    path.write_text(original)
    tip = commit()
    image("hop-relayd", outputs(before), tip, ref("hop-relayd"))
    print("ok   [revert to identical content keeps image]")
    image("hop-relayd", {}, tip, "")
    image("hop-relayd", {"drift_inputs": {"value": {"deployment_source_sha": "bad"}}}, tip, "", 1)
    image("hop-relayd", outputs("0" * 40), tip, "")
    malformed = outputs(tip)
    malformed["drift_inputs"]["value"]["relay_image"] = "not-an-image"
    image("hop-relayd", malformed, tip, "", 1)
    for label, bad_ref in (
        ("another repository", ref("hop-relayd").replace("/hop/", "/other/")),
        ("doubled slash", ref("hop-relayd").replace("/hop/", "/hop//")),
    ):
        malformed = outputs(tip)
        malformed["drift_inputs"]["value"]["relay_image"] = bad_ref
        image("hop-relayd", malformed, tip, "", 1)
        print(f"ok   [recorded ref from {label} rejected]")
    print("ok   [empty and missing records build; malformed records fail]")

    target = root / "target/debug"
    target.mkdir(parents=True)
    bindir = root / "bin"
    bindir.mkdir()
    cargo = bindir / "cargo"
    cargo.write_text("#!/bin/sh\nexit 0\n")
    cargo.chmod(0o755)
    env = os.environ.copy()
    env["PATH"] = str(bindir) + os.pathsep + env.get("PATH", "")
    env["CARGO_TARGET_DIR"] = str(root / "target")
    def depfiles():
        for img in images.values():
            deps = " ".join(str(root / crate / "src/lib.rs") for crate in img["crates"])
            for binary in img["binaries"]:
                (target / f"{binary}.d").write_text(f"{binary}: {deps}\n")
    def check(ok, label):
        result = run("check", env=env)
        assert (result.returncode == 0) == ok, (label, result.stdout, result.stderr)
        print(f"ok   [{label}]")
        return result
    depfiles()
    check(True, "both real Dockerfiles and covered fixture pass")
    d = target / "hop-relayd.d"
    original = d.read_text()
    d.write_text(original.rstrip() + " " + str(asset) + "\n")
    check(True, "compiled file inside crate outside src accepted")
    d.write_text(original.rstrip() + " " + str(root / "outside.rs") + "\n")
    check(False, "compiled file outside inputs rejected")
    d.write_text(original.rstrip() + " /outside-repository.rs\n")
    check(False, "compiled file outside repository rejected")
    d.write_text(original.replace(str(root / images["hop-relayd"]["crates"][0] / "src/lib.rs"), ""))
    check(False, "uncompiled listed crate rejected")
    depfiles()
    build = root / images["hop-relayd"]["crates"][0] / "build.rs"
    build.write_text("")
    check(False, "listed build.rs rejected")
    build.unlink()
    manifest_path = root / images["hop-relayd"]["crates"][0] / "Cargo.toml"
    manifest_original = manifest_path.read_text()
    manifest_path.write_text(manifest_original + 'build = "custom.rs"\n')
    check(False, "custom build script rejected")
    manifest_path.write_text(manifest_original + "build = false\n")
    check(True, "disabled build script accepted")
    manifest_path.write_text(manifest_original)
    dockerfile = root / images["hop-relayd"]["dockerfile"]
    original = dockerfile.read_text()
    for label, line in (
        ("ARG", "ARG UNTRACKED=1"),
        ("ENV", "ENV UNTRACKED=1"),
        ("second RUN", "RUN touch /src/extra"),
        ("ADD", "ADD core ./core"),
        ("COPY flag", "COPY --chown=1:1 core ./core"),
        ("COPY different destination", "COPY core ./other"),
        ("COPY non-root destination", "COPY core x/core"),
        ("COPY parent directory", "COPY .. ./.."),
    ):
        dockerfile.write_text(original.replace("WORKDIR /src", f"WORKDIR /src\n{line}", 1))
        result = check(False, f"builder {label} rejected")
        assert repr(line) in result.stderr, result.stderr
    for label, line in (("ADD", "ADD other /other"), ("mount", "RUN --mount=type=cache,target=/tmp true")):
        dockerfile.write_text(original + f"\n{line}\n")
        result = check(False, f"final stage {label} rejected")
        assert repr(line) in result.stderr, result.stderr
    dockerfile.write_text(original + "\nCOPY other /other\n")
    check(False, "uncovered final-stage COPY rejected")
    # The relay image builds with the lock file and installs nothing: an apt layer was the one
    # input of that image that no commit pinned.
    assert "RUN cargo build --release --locked " in original, "the relay image must build with --locked"
    assert "apt-get" not in original, "the relay image must not install packages"
    dockerfile.write_text(original.replace("cargo build --release --locked", "cargo build --release"))
    check(True, "Dockerfile cargo command without --locked accepted")
    for label, old, new in (
        ("another feature", "--features firestore", "--features other"),
        ("another package", "-p hop-relayd", "-p hop-endpoint"),
        ("--locked in another place", "cargo build --release --locked", "cargo build --locked --release"),
        ("a second --locked", "cargo build --release --locked", "cargo build --release --locked --locked"),
    ):
        changed = original.replace(old, new)
        assert changed != original, label
        dockerfile.write_text(changed)
        check(False, f"Dockerfile cargo command with {label} rejected")
    dockerfile.write_text(original)
    check(True, "restored fixture passes")

    address = 'google_cloud_run_v2_service.relay["us-central1"]'
    def resource(revision, template=None):
        if template is None:
            template = [{"containers": [{"image": "ref"}], "computed": "retained"}]
        return {"address": address, "mode": "managed", "type": "google_cloud_run_v2_service",
                "values": {"template": template, "latest_created_revision": revision}}
    old = resource("rev-1")
    plan = {"prior_state": {"values": {"root_module": {"resources": [old]}}},
            "resource_changes": [{"address": address, "mode": "managed", "type": old["type"],
                                  "change": {"after": old["values"], "after_unknown": {}}}]}
    def kept(revision, ok, template=None):
        (root / "plan.json").write_text(json.dumps(plan))
        (root / "state.json").write_text(json.dumps({"values": {"root_module": {"resources": [resource(revision, template)]}}}))
        result = run("kept", "--plan", str(root / "plan.json"), "--state", str(root / "state.json"))
        assert (result.returncode == 0) == ok, (result.stdout, result.stderr)
        return result
    kept("rev-1", True)
    kept("rev-2", False)
    plan["resource_changes"][0]["change"]["after_unknown"] = {"template": [{"other": True}]}
    kept("rev-2", False)
    plan["resource_changes"][0]["change"]["after_unknown"] = {}
    print("ok   [unchanged template rejects new revision]")
    plan["resource_changes"][0]["change"]["after"] = {
        **old["values"], "template": [{"containers": [{"image": "ref"}]}]}
    kept("rev-2", False)
    print("ok   [applied unchanged template rejects new revision despite omitted planned field]")
    changed_template = [{"containers": [{"image": "new-ref"}], "computed": "retained"}]
    result = kept("rev-2", True, changed_template)
    assert "replaced rev-2" in result.stdout, result.stdout
    print("ok   [applied changed template reports replaced]")
    saved_changes = plan["resource_changes"]
    plan["resource_changes"] = []
    kept("rev-1", False)
    print("ok   [missing service change rejected]")
    plan["resource_changes"] = saved_changes
    plan["prior_state"] = None
    kept("rev-1", True)
    print("ok   [first deployment accepts a created service]")
    plan["prior_state"] = {"values": {"root_module": {"resources": [old]}}}
    plan["resource_changes"] = [{"address": address, "mode": "managed", "type": old["type"],
                                 "change": {"actions": ["delete"], "after": None}}]
    (root / "plan.json").write_text(json.dumps(plan))
    (root / "state.json").write_text(json.dumps({"values": {"root_module": {"resources": []}}}))
    result = run("kept", "--plan", str(root / "plan.json"), "--state", str(root / "state.json"))
    assert result.returncode == 0 and "removed" in result.stdout, (result.stdout, result.stderr)
    kept("rev-1", False)
    print("ok   [planned removal accepted; a service still present is rejected]")

    # `drained` reads Cloud Run and connects to each relay's own address. Servers on this machine
    # stand in for both. Each path has a list of answers, served in order; the last one repeats.
    class CloudRun(http.server.BaseHTTPRequestHandler):
        answers = {}
        calls = []  # [port, path, Authorization header] of every read
        dials = []  # [port, Authorization header, seconds the connection was kept] of every upgrade
        hang_up = False  # answer an upgrade and close at once

        def do_GET(self):
            port = self.server.server_address[1]
            if self.headers.get("Upgrade") == "websocket":
                record = [port, self.headers.get("Authorization"), None]
                CloudRun.dials.append(record)
                opened = time.monotonic()
                self.send_response(101)
                self.send_header("Connection", "Upgrade")
                self.send_header("Upgrade", "websocket")
                self.end_headers()
                self.wfile.flush()
                if not CloudRun.hang_up:
                    self.rfile.read(1)  # returns when the caller closes the connection
                record[2] = time.monotonic() - opened
                self.close_connection = True
                return
            CloudRun.calls.append([port, self.path, self.headers.get("Authorization")])
            queue = CloudRun.answers.get(self.path)
            headers, delay = {}, 0
            if self.headers.get("Authorization") != "Bearer test-token":
                status, body = 401, {"error": "unauthorized"}
            elif not queue:
                status, body = 404, {"error": "not found"}
            else:
                status, body, *more = queue[0] if len(queue) == 1 else queue.pop(0)
                headers = more[0] if more else {}
                delay = more[1] if len(more) > 1 else 0
            time.sleep(delay)
            payload = json.dumps(body).encode()
            try:
                self.send_response(status)
                for key, value in headers.items():
                    self.send_header(key, value)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            except OSError:
                pass  # the caller gave up on a delayed answer

        def log_message(self, *args):
            pass

    class CloudRun11(CloudRun):
        protocol_version = "HTTP/1.1"  # what the real relay answers an upgrade with

    # The first server answers upgrades with HTTP/1.0 and the second with HTTP/1.1. The two leave
    # the socket in different hands inside Python, and the connection has to stay open with both.
    servers = [http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) for handler in (CloudRun, CloudRun11)]
    for item in servers:
        threading.Thread(target=item.serve_forever, daemon=True).start()
    port, west_port = (item.server_address[1] for item in servers)
    api = f"http://127.0.0.1:{port}"
    central = ("us-central1", "hop-relay-us-central1")
    west = ("europe-west1", "hop-relay-europe-west1")
    own = {central: f"ws://127.0.0.1:{port}/", west: f"ws://127.0.0.1:{west_port}/"}

    def revisions_path(service):
        return f"/v2/projects/hop-mesh/locations/{service[0]}/services/{service[1]}/revisions"

    def revision(service, number, ready, active):
        return {"name": f"projects/hop-mesh/locations/{service[0]}/services/{service[1]}/revisions/{service[1]}-{number:05d}-abc",
                "conditions": [{"type": "ResourcesAvailable", "state": "CONDITION_SUCCEEDED"},
                               *([{"type": "Ready", **ready}] if ready is not None else []),
                               *([{"type": "Active", **active}] if active is not None else [])]}
    # The three shapes read from the live relay service on 2026-12-24.
    retired = ({"state": "CONDITION_SUCCEEDED", "revisionReason": "RETIRED"},
               {"state": "CONDITION_FAILED", "revisionReason": "RETIRED"})
    serving = ({"state": "CONDITION_SUCCEEDED"}, {"state": "CONDITION_SUCCEEDED"})
    # Revision 00015 on 2026-12-23: out of the traffic split since 23:31:57Z, its instance still
    # serving a peer at 23:57Z. `Active` already said RETIRED; `Ready` carried no reason yet.
    holding = ({"state": "CONDITION_SUCCEEDED"}, {"state": "CONDITION_FAILED", "revisionReason": "RETIRED"})
    old = revision(central, 14, *retired)
    held = revision(central, 15, *holding)
    gone = revision(central, 15, *retired)
    new = revision(central, 16, *serving)

    def drained(services, answers, ok, applied=16, within=0.6, token="test-token", extra=(), environment=None,
                advertise=None, args=None, project="hop-mesh", twice=False, template=None):
        CloudRun.answers = {path: list(queue) for path, queue in answers.items()}
        CloudRun.calls, CloudRun.dials = [], []

        def record(location, name, number):
            return {"mode": "managed", "type": "google_cloud_run_v2_service",
                    "values": {"name": name, "location": location,
                               "latest_created_revision":
                                   f"projects/hop-mesh/locations/{location}/services/{name}/revisions/{name}-{number:05d}-abc",
                               "template": template if template is not None else [{"containers": [{
                                   "args": args if args is not None else [
                                       "--ws", "0.0.0.0:8080", "--region", location,
                                       "--advertise", advertise or own[(location, name)]]}]}]}}
        state_file = root / "relay-state.json"
        state_file.write_text(json.dumps({"values": {"root_module": {
            "resources": [{"mode": "managed", "type": "google_cloud_run_v2_service",
                           "values": {"name": "hop-example", "location": "us-central1"}},
                          *([record(*services[0], applied - 1)] if twice else [])],
            "child_modules": [{"resources": [record(location, name, applied) for location, name in services]}]}}}))
        env = {key: value for key, value in os.environ.items() if key != "ACCESS_TOKEN"}
        env.update(environment or {})
        if token is not None:
            env["ACCESS_TOKEN"] = token
        started = time.monotonic()
        result = run("drained", "--state", str(state_file), "--project", project, "--api", api,
                     "--within", str(within), "--every", "0.1", "--keep", "0.2", *extra, env=env)
        result.seconds = time.monotonic() - started
        assert (result.returncode == 0) == ok, (result.returncode, result.stdout, result.stderr)
        assert all(header == f"Bearer {token}" for _, _, header in CloudRun.calls), CloudRun.calls
        # A connection is recorded when it opens; how long it was kept is known once its thread ends.
        limit = time.monotonic() + 5
        while any(kept is None for _, _, kept in CloudRun.dials) and time.monotonic() < limit:
            time.sleep(0.01)
        assert all(header is None and kept is not None for _, header, kept in CloudRun.dials), CloudRun.dials
        return result

    page = lambda *items, **more: [(200, {"revisions": list(items), **more})]
    path = revisions_path(central)
    for label, listing in (("listed last", (old, gone, new)), ("listed first", (new, gone, old))):
        result = drained([central], {path: page(*listing)}, True)
        assert "hop-relay-us-central1-00016-abc serves; 2 older revisions have stopped" in result.stdout, result.stdout
        assert len(CloudRun.calls) == 1 and not CloudRun.dials, (CloudRun.calls, CloudRun.dials)
        print(f"ok   [drained passes at the first read when every other revision is retired, applied one {label}]")
    result = drained([central], {path: page(old, held, new)}, False)
    assert "hop-relay-us-central1-00015-abc (Ready: CONDITION_SUCCEEDED; Active: CONDITION_FAILED RETIRED)" in result.stderr, result.stderr
    assert "did not stop within 0.6 s" in result.stderr and "hop-relay-us-central1-00014-abc" not in result.stderr, result.stderr
    assert len(CloudRun.calls) >= 2 and result.seconds < 5, (CloudRun.calls, result.seconds)
    print("ok   [a revision out of the traffic split whose instance still runs fails drained when the time is up]")
    assert CloudRun.dials and all(dialed == port and kept >= 0.15 for dialed, _, kept in CloudRun.dials), CloudRun.dials
    print("ok   [a region that still shows a replaced revision gets a connection, kept open, without the token]")
    result = drained([central], {path: page(old, held, new) + page(old, gone, new)}, True, within=5)
    assert len(CloudRun.calls) == 2 and len(CloudRun.dials) == 1 and "2 older revisions have stopped" in result.stdout, (result.stdout, result.stderr)
    print("ok   [drained waits and passes once the replaced revision retires]")
    # A relay that answers and hangs up at once may never have counted the connection. The next
    # round opens another one: three rounds see the old revision, so three connections are opened.
    CloudRun.hang_up = True
    try:
        drained([central], {path: page(old, held, new) * 3 + page(old, gone, new)}, True, within=5)
    finally:
        CloudRun.hang_up = False
    assert len(CloudRun.calls) == 4 and len(CloudRun.dials) == 3, (CloudRun.calls, CloudRun.dials)
    print("ok   [every round opens a connection while a replaced revision runs, also after one that was cut short]")
    never_up = revision(central, 15, {"state": "CONDITION_FAILED", "revisionReason": "HEALTH_CHECK_CONTAINER_ERROR"}, None)
    drained([central], {path: page(old, never_up, new)}, True)
    assert not CloudRun.dials, CloudRun.dials
    print("ok   [a revision that never came up does not count as running]")
    for label, ready in (("no Ready condition", None), ("a Ready condition still reconciling", {"state": "CONDITION_RECONCILING"}),
                         ("a Ready condition that says RETIRING", {"state": "CONDITION_SUCCEEDED", "revisionReason": "RETIRING"})):
        drained([central], {path: page(old, revision(central, 15, ready, retired[1]), new)}, False)
        print(f"ok   [another revision with {label} counts as running]")
    both = {"name": held["name"], "conditions": [{"type": "Ready", "state": "CONDITION_FAILED"},
                                                 {"type": "Ready", "state": "CONDITION_SUCCEEDED"}]}
    result = drained([central], {path: page(old, both, new)}, False)
    assert "more than one Ready condition" in result.stderr, result.stderr
    print("ok   [a revision with two Ready conditions is not taken as stopped]")
    result = drained([central], {path: page(old, held, new)}, False, applied=15)
    assert "hop-relay-us-central1-00016-abc" in result.stderr and "00015-abc (" not in result.stderr, result.stderr
    print("ok   [a serving revision that is not the applied one fails drained]")
    result = drained([central], {path: page(old, gone)}, False)
    assert "the applied revision hop-relay-us-central1-00016-abc is not in the list" in result.stderr, result.stderr
    print("ok   [a list without the applied revision fails]")
    # The applied name under another region's path is not the applied revision of this service.
    elsewhere_row = {**new, "name": new["name"].replace("locations/us-central1/", "locations/europe-west1/")}
    for label, listing, said in (("a row from another region under the applied name", (old, gone, elsewhere_row), "does not belong to this service"),
                                 ("the applied revision listed twice", (old, gone, new, new), "hop-relay-us-central1-00016-abc is listed twice"),
                                 ("an empty row", (old, None, new), "does not belong to this service")):
        result = drained([central], {path: page(*listing)}, False)
        assert said in result.stderr, (label, result.stderr)
        print(f"ok   [a list with {label} fails]")
    # The token of the next page has to arrive as one encoded value.
    result = drained([central], {path: page(old, new, nextPageToken="n&x=1 y/z"), path + "?pageToken=n%26x%3D1+y%2Fz": page(held)}, False)
    assert "hop-relay-us-central1-00015-abc" in result.stderr, result.stderr
    print("ok   [a revision on the second page is read]")
    result = drained([central], {path: page(old, new, nextPageToken="next"), path + "?pageToken=next": page(gone, nextPageToken="next")}, False)
    assert "invalid page token" in result.stderr, result.stderr
    print("ok   [a page token that repeats fails]")
    result = drained([central], {path: [(500, {"error": "backend"})] + page(old, gone, new)}, True, within=5)
    assert "could not be read: HTTP Error 500" in result.stderr and len(CloudRun.calls) == 2, result.stderr
    print("ok   [a failed read is tried again]")
    for status in (401, 403):
        result = drained([central], {path: [(status, {"error": "denied"})]}, False, within=5)
        assert f"Cloud Run answered HTTP {status}" in result.stderr and len(CloudRun.calls) == 1, (result.stderr, CloudRun.calls)
        print(f"ok   [a refused token (HTTP {status}) fails at once]")
    # A redirect is not followed. The place it points to has a good answer waiting, so a command
    # that followed it would pass, and would have sent the token there.
    for status in (301, 302, 303, 307, 308):
        result = drained([central], {path: [(status, {}, {"Location": f"{api}/elsewhere{path}"})],
                                     "/elsewhere" + path: page(old, gone, new)}, False, within=5)
        assert f"Cloud Run answered HTTP {status}" in result.stderr and len(CloudRun.calls) == 1, (result.stderr, CloudRun.calls)
        print(f"ok   [a redirect (HTTP {status}) is not followed and fails at once]")
    # A proxy named in the environment is not used: through one, the request line would carry the
    # whole address and no answer would match.
    proxied = {name: api for name in ("http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY")} | {"no_proxy": "", "NO_PROXY": ""}
    drained([central], {path: page(old, gone, new)}, True, environment=proxied)
    assert [called for _, called, _ in CloudRun.calls] == [path], CloudRun.calls
    print("ok   [a proxy in the environment is not used]")
    # A read that gets no answer ends with the time that is left, not with the answer: this one
    # would come after 6 seconds.
    result = drained([central], {path: [(200, {"revisions": [old, gone, new]}, {}, 6)]}, False, within=0.5)
    assert "revisions could not be read" in result.stderr and result.seconds < 5, (result.stderr, result.seconds)
    print("ok   [a read without an answer ends when the time is up]")
    drained([central], {path: page()}, False)
    print("ok   [a relay service without revisions fails]")
    west_path = revisions_path(west)
    result = drained([central, west], {path: page(old, gone, new),
                                       west_path: page(revision(west, 15, *holding), revision(west, 16, *serving))}, False)
    assert "hop-relay-europe-west1-00015-abc" in result.stderr and "us-central1" not in result.stderr, result.stderr
    assert CloudRun.dials and all(dialed == west_port and kept >= 0.15 for dialed, _, kept in CloudRun.dials), CloudRun.dials
    print("ok   [each region is read; only the one still running is named and connected to, and an HTTP/1.1 answer keeps the connection too]")
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    refused = f"ws://127.0.0.1:{closed.getsockname()[1]}/"
    closed.close()
    result = drained([central], {path: page(old, held, new) * 3 + page(old, gone, new)}, True, within=5, advertise=refused)
    assert result.stderr.count(f"could not connect to {refused}") >= 2 and not CloudRun.dials, result.stderr
    print("ok   [a connection that fails is tried again and does not decide the result]")
    result = drained([], {}, True)
    assert "no relay service in the applied state" in result.stdout and not CloudRun.calls, (result.stdout, CloudRun.calls)
    print("ok   [a state without relay services passes without a read]")
    drained([central], {"/v2/projects/hop%20mesh%2Fx/locations/us-central1/services/hop-relay-us-central1/revisions": page(old, gone, new)},
            True, project="hop mesh/x")
    print("ok   [a project name is sent as one encoded path part]")
    # The other host is this same stand-in under another name, with a good answer waiting: if the
    # command sent the token anywhere but Cloud Run or 127.0.0.1, the call would arrive and pass.
    elsewhere = f"http://localhost:{port}"
    for label, kwargs in (("no token", {"token": None}), ("an empty token", {"token": ""}),
                          ("no time", {"within": 0}),
                          ("a time that is not a number", {"extra": ("--within", "nan")}),
                          ("a time without end", {"extra": ("--within", "inf")}),
                          ("an api address on another host", {"extra": ("--api", elsewhere)}),
                          ("an api address with a path", {"extra": ("--api", api + "/elsewhere")}),
                          ("an advertised address that is not a WebSocket address", {"advertise": "https://example.invalid/"}),
                          ("an advertised address with a path", {"advertise": "wss://relay.example.invalid/elsewhere"}),
                          ("no advertised address", {"args": ["--ws", "0.0.0.0:8080"]}),
                          ("a relay without a container in the state", {"template": []}),
                          ("a relay listed twice in the state", {"twice": True})):
        result = drained([central], {path: page(old, gone, new), "/elsewhere" + path: page(old, gone, new)}, False, **kwargs)
        assert not CloudRun.calls and not CloudRun.dials, (label, CloudRun.calls, CloudRun.dials)
        assert result.stderr.startswith("runtime rollout: ") and "Traceback" not in result.stderr, (label, result.stderr)
        print(f"ok   [drained refuses {label} before any read]")
    drained([("us-central1", "hop-relay-UPPER")], {}, False, advertise=own[central])
    assert not CloudRun.calls, CloudRun.calls
    print("ok   [a relay service name outside the expected form is refused]")
    for item in servers:
        item.shutdown()
print("runtime rollout tests passed")
PY
