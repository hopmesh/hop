#!/usr/bin/env python3
"""Keep public runtime images only when their complete build inputs match."""
import argparse
import base64
import http.client
import json
import math
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = "tools/runtime-images.json"
SHA = re.compile(r"[0-9a-f]{40}\Z")
CLOUD_RUN = "https://run.googleapis.com"
LOCATION = re.compile(r"[a-z]+-[a-z]+[0-9]+\Z")
ADVERTISE = re.compile(r"wss://[a-z0-9]([a-z0-9.-]*[a-z0-9])?/\Z")
LOOPBACK_WS = re.compile(r"ws://127\.0\.0\.1:[0-9]{1,5}/\Z")
RELAY_SERVICE = re.compile(r"hop-relay-[a-z0-9-]{1,40}\Z")
DIAL_TIMEOUT = 10  # seconds a relay gets, at most, to answer the connection `drained` opens


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def inputs(image):
    return ["Cargo.toml", "Cargo.lock", MANIFEST, ".dockerignore",
            image["dockerfile"], f'{image["dockerfile"]}.dockerignore', *image["files"], *image["crates"]]


def git(*args, check=True):
    return subprocess.run(["git", *args], cwd=ROOT, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=check)


def image_command(args, images):
    image = images[args.name]
    if not SHA.fullmatch(args.at):
        raise ValueError("invalid deploy commit")
    git("rev-parse", "--verify", f"{args.at}^{{commit}}")
    record = load(args.outputs)
    if not isinstance(record, dict):
        raise ValueError("invalid outputs")
    if "drift_inputs" not in record:
        print("build: no applied record", file=sys.stderr)
        return
    value = record["drift_inputs"]
    if not isinstance(value, dict) or not isinstance(value.get("value"), dict):
        raise ValueError("invalid applied record")
    value = value["value"]
    commit = value.get("deployment_source_sha")
    ref = value.get(image["recorded_as"])
    if not isinstance(commit, str) or not SHA.fullmatch(commit):
        raise ValueError("invalid recorded commit")
    if (not args.registry or args.registry.endswith("/") or "//" in args.registry
            or any(char.isspace() for char in args.registry)):
        raise ValueError("invalid registry prefix")
    if not isinstance(ref, str) or not re.fullmatch(re.escape(f"{args.registry}/{args.name}@sha256:") + r"[0-9a-f]{64}", ref):
        raise ValueError("invalid recorded image ref")
    exists = subprocess.run(["git", "cat-file", "--batch-check=%(objectname) %(objecttype)"],
                            input=f"{commit}\n", cwd=ROOT, text=True, capture_output=True, check=True)
    if exists.stdout.strip() == f"{commit} missing":
        print("build: recorded commit unavailable", file=sys.stderr)
        return
    if exists.stdout.strip() != f"{commit} commit":
        raise ValueError("recorded object is not a commit")
    changed = git("diff", "--name-only", "--no-renames", commit, args.at, "--", *inputs(image)).stdout
    if changed:
        print("build: inputs changed", file=sys.stderr)
        return
    print("keep: inputs unchanged", file=sys.stderr)
    print(ref)


def cargo_builds(image):
    """The build lines a Dockerfile may carry: the manifest's packages, with or without --locked.

    --locked changes whether the build may rewrite Cargo.lock, not which files it compiles, so the
    manifest does not record it. (The manifest is an input of every image: a field there would
    rebuild them all.)
    """
    return [["RUN", "cargo", "build", "--release", *locked, *image["cargo"]] for locked in ([], ["--locked"])]


def check_docker(image):
    text = (ROOT / image["dockerfile"]).read_text(encoding="utf-8")
    lines = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]
    builds = [shlex.split(line) for line in lines if line.startswith("RUN cargo build ")]
    if len(builds) != 1 or builds[0] not in cargo_builds(image):
        raise ValueError(f"{image['dockerfile']}: cargo command differs from manifest")
    final = False
    builder = False
    builder_count = 0
    copies = []
    for line in lines:
        if line.upper().startswith("FROM "):
            builder = bool(re.fullmatch(r"FROM \S+ AS build", line))
            if builder:
                builder_count += 1
            final = " AS " not in line.upper()
            continue
        if builder:
            top_copy = re.fullmatch(r"COPY ([A-Za-z0-9_.-]+) \./\1", line)
            allowed = (line in ("WORKDIR /src", "COPY Cargo.toml Cargo.lock ./")
                       or bool(top_copy and top_copy.group(1) not in (".", ".."))
                       or shlex.split(line) in cargo_builds(image))
            if not allowed:
                raise ValueError(f"{image['dockerfile']}: unsupported builder line: {line!r}")
        elif final:
            if line.upper().startswith("ADD ") or "--mount" in line:
                raise ValueError(f"{image['dockerfile']}: unsupported final-stage line: {line!r}")
            if line.upper().startswith("COPY "):
                parts = shlex.split(line)
                copies.append(parts[1:])
    if builder_count != 1:
        raise ValueError(f"{image['dockerfile']}: expected one build stage")
    expected = [["--from=build", f"/src/target/release/{binary}", f"/usr/local/bin/{binary}"] for binary in image["binaries"]]
    # Non-binary sources must be explicitly covered by files, not just present in the build stage.
    for source in image["files"]:
        if not any(len(parts) == 2 and parts[0] == source for parts in copies):
            raise ValueError(f"{image['dockerfile']}: file is not copied in final stage: {source}")
    for parts in copies:
        if parts not in expected and not (len(parts) == 2 and parts[0] in image["files"]):
            raise ValueError(f"{image['dockerfile']}: uncovered final-stage COPY: {parts}")
    if any(parts not in copies for parts in expected):
        raise ValueError(f"{image['dockerfile']}: missing binary COPY")


def check_command(images):
    target = Path(os.environ.get("CARGO_TARGET_DIR", str(ROOT / "target"))).resolve()
    for name, image in images.items():
        check_docker(image)
        for crate in image["crates"]:
            manifest = ROOT / crate / "Cargo.toml"
            with manifest.open("rb") as source:
                package = tomllib.load(source).get("package", {})
            build = package.get("build")
            if isinstance(build, str):
                raise ValueError(f"{name}: {crate}: build script {build} is not a tracked input")
            if (ROOT / crate / "build.rs").exists():
                raise ValueError(f"{name}: {crate}: build script build.rs is not a tracked input")
        subprocess.run(["cargo", "build", "--locked", *image["cargo"]], cwd=ROOT, check=True)
        compiled = set()
        for binary in image["binaries"]:
            depfile = (target / "debug" / f"{binary}.d").read_text(encoding="utf-8")
            _, sep, dependencies = depfile.partition(": ")
            if not sep:
                raise ValueError(f"{binary}: malformed dependency file")
            for dep in shlex.split(dependencies.replace("\\\n", " ")):
                path = Path(dep).resolve()
                try:
                    rel = path.relative_to(ROOT).as_posix()
                except ValueError:
                    raise ValueError(f"{name}: compiled file outside inputs: {path}") from None
                matching = [crate for crate in image["crates"] if rel.startswith(f"{crate}/")]
                if not matching:
                    raise ValueError(f"{name}: compiled file outside inputs: {rel}")
                compiled.update(matching)
        missing = set(image["crates"]) - compiled
        if missing:
            raise ValueError(f"{name}: listed crate not compiled: {', '.join(sorted(missing))}")
        print(f"{name}: image inputs cover compiled files")


def resources(module):
    yield from module.get("resources", [])
    for child in module.get("child_modules", []):
        yield from resources(child)


def kept_command(args):
    plan, state = load(args.plan), load(args.state)
    prior_root = (plan.get("prior_state") or {}).get("values", {}).get("root_module", {})
    prior = {r["address"]: r["values"] for r in resources(prior_root)
             if r.get("mode") == "managed" and r.get("type") == "google_cloud_run_v2_service"}
    current = {r["address"]: r["values"] for r in resources(state["values"]["root_module"])
               if r.get("mode") == "managed" and r.get("type") == "google_cloud_run_v2_service"}
    changes = {r["address"]: r["change"] for r in plan["resource_changes"]
               if r.get("mode") == "managed" and r.get("type") == "google_cloud_run_v2_service"}
    if set(prior) - set(changes):
        raise ValueError("planned service changes omit prior services")
    for address, change in sorted(changes.items()):
        after = change.get("after")
        if after is None and change.get("actions") == ["delete"]:
            # A planned removal (relays turned off, a region dropped) has no revision to compare.
            if address in current:
                raise ValueError(f"{address}: service still present after a planned removal")
            print(f"{address}: removed")
            continue
        if not isinstance(after, dict) or address not in current:
            raise ValueError(f"{address}: service missing after apply")
        new = current[address]["latest_created_revision"]
        if not isinstance(new, str) or not new:
            raise ValueError(f"{address}: missing revision")
        before = prior.get(address)
        if before is None:
            print(f"{address}: created {new}")
            continue
        unchanged = before["template"] == current[address]["template"]
        old = before["latest_created_revision"]
        if not isinstance(old, str) or not old:
            raise ValueError(f"{address}: missing revision")
        if unchanged and old != new:
            raise ValueError(f"{address}: unchanged template created a new revision: {old} -> {new}")
        print(f"{address}: {'kept' if old == new else 'replaced'} {new}")


def relay_services(state):
    """Every relay service in the applied state: (location, name, applied revision, own address).

    The applied revision is the one the apply left serving. The address is the one the region
    advertises (`--advertise`), which reaches that region and no other.
    """
    found = {}
    for resource in resources(state["values"]["root_module"]):
        if resource.get("mode") != "managed" or resource.get("type") != "google_cloud_run_v2_service":
            continue
        values = resource["values"]
        name, location = values["name"], values["location"]
        if not isinstance(name, str) or not name.startswith("hop-relay-"):
            continue
        if not RELAY_SERVICE.fullmatch(name) or not isinstance(location, str) or not LOCATION.fullmatch(location):
            raise ValueError("invalid relay service in the applied state")
        applied = values["latest_created_revision"]
        revision = isinstance(applied, str) and re.fullmatch(
            rf"projects/[^/]+/locations/{location}/services/{name}/revisions/({name}-[a-z0-9-]+)", applied)
        if not revision:
            raise ValueError(f"{name}: no applied revision in the state")
        try:
            args = values["template"][0]["containers"][0]["args"]
        except (KeyError, IndexError, TypeError):
            args = None
        if not isinstance(args, list) or args.count("--advertise") != 1 or args[-1] == "--advertise":
            raise ValueError(f"{name}: no advertised address in the state")
        advertise = args[args.index("--advertise") + 1]
        if not isinstance(advertise, str) or not (ADVERTISE.fullmatch(advertise) or LOOPBACK_WS.fullmatch(advertise)):
            raise ValueError(f"{name}: invalid advertised address")
        if (location, name) in found:
            raise ValueError(f"{name}: listed twice in the state")
        found[(location, name)] = (revision.group(1), advertise)
    return [(location, name, *found[(location, name)]) for location, name in sorted(found)]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


# The deployer's token travels with these requests. No redirect is followed and no proxy from the
# environment is used, so the token reaches the address this command was given and nothing else.
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def list_revisions(api, project, location, service, token, deadline):
    base = (f"{api}/v2/projects/{urllib.parse.quote(project, safe='')}"
            f"/locations/{location}/services/{service}/revisions")
    revisions, page, seen = [], None, set()
    while True:
        url = base if page is None else base + "?" + urllib.parse.urlencode({"pageToken": page})
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        # No page may wait longer than the time that is left; one second is the least it gets.
        with DIRECT.open(request, timeout=min(30, max(1, deadline - time.monotonic()))) as response:
            data = json.load(response)
        if not isinstance(data, dict) or not isinstance(data.get("revisions", []), list):
            raise ValueError("invalid revision list")
        revisions.extend(data.get("revisions", []))
        page = data.get("nextPageToken")
        if page is None or page == "":
            return revisions
        if not isinstance(page, str) or page in seen:
            raise ValueError("invalid page token")
        seen.add(page)


def condition(revision, kind):
    found = [item for item in revision.get("conditions") or [] if isinstance(item, dict) and item.get("type") == kind]
    if len(found) > 1:
        raise ValueError(f"more than one {kind} condition on a revision")
    return found[0] if found else {}


def still_running(revisions, applied, location, service):
    """How many revisions are listed besides the applied one, and which of them still have an instance.

    `Ready` is the condition that follows the instances: it gains the reason RETIRED once the last
    instance of a replaced revision is gone. A revision whose `Ready` condition failed never came
    up. Any other shape counts as running. `Active` is no use here: it says RETIRED as soon as
    traffic moves, while the old instance can go on holding the peers that were connected to it.
    """
    own = re.compile(rf"projects/[^/]+/locations/{location}/services/{service}/revisions/([a-z0-9-]+)\Z")
    names, running = [], []
    for revision in revisions:
        name = revision.get("name") if isinstance(revision, dict) else None
        name = isinstance(name, str) and own.match(name)
        if not name:
            raise ValueError("a listed revision does not belong to this service")
        name = name.group(1)
        if name in names:
            raise ValueError(f"{name} is listed twice")
        names.append(name)
        ready, active = condition(revision, "Ready"), condition(revision, "Active")
        if name != applied and ready.get("revisionReason") != "RETIRED" and ready.get("state") != "CONDITION_FAILED":
            states = [" ".join(str(item[key]) for key in ("state", "revisionReason") if key in item) or "absent"
                      for item in (ready, active)]
            running.append(f"{name} (Ready: {states[0]}; Active: {states[1]})")
    if applied not in names:
        raise ValueError(f"the applied revision {applied} is not in the list")
    return len(names) - 1, running


def dial(url, keep, timeout):
    """Open a WebSocket to a relay's own address and keep it for `keep` seconds.

    A new relay process takes over its region only once it serves a connection, and the process it
    replaced exits when it sees that. The deploy's probe uses the shared address, which reaches one
    region. So every region that still shows a replaced revision gets a connection of its own.
    Nothing but the upgrade request is sent, and no token.
    """
    target = urllib.parse.urlsplit(url)
    if target.scheme == "wss":
        connection = http.client.HTTPSConnection(target.hostname, target.port or 443, timeout=timeout)
    else:
        connection = http.client.HTTPConnection(target.hostname, target.port, timeout=timeout)
    response = None
    try:
        connection.request("GET", "/", headers={
            "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13",
            "Sec-WebSocket-Key": base64.b64encode(os.urandom(16)).decode()})
        # The answer is kept until the end: for an HTTP/1.0 answer it is what holds the socket open.
        response = connection.getresponse()
        if response.status != 101:
            raise ValueError(f"the upgrade was answered with {response.status}")
        time.sleep(keep)
    finally:
        if response is not None:
            response.close()
        connection.close()


def drained_command(args):
    token = os.environ.get("ACCESS_TOKEN", "")
    if not token:
        raise ValueError("access token is empty")
    # The token goes to Cloud Run, or to this machine for the self-test, and nowhere else.
    if args.api != CLOUD_RUN and not re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}", args.api):
        raise ValueError("invalid api address")
    if (not all(math.isfinite(value) for value in (args.within, args.every, args.keep))
            or args.within <= 0 or args.every <= 0 or args.keep < 0):
        raise ValueError("invalid time")
    services = relay_services(load(args.state))
    if not services:
        print("no relay service in the applied state")
        return
    started = time.monotonic()
    deadline = started + args.within
    told, said = set(), None
    while True:
        stopped, waiting = [], []
        for location, service, applied, advertise in services:
            identity = f"locations/{location}/services/{service}"
            try:
                older, running = still_running(
                    list_revisions(args.api, args.project, location, service, token, deadline), applied, location, service)
            except urllib.error.HTTPError as error:
                # A refused token or a redirect will not get better within this step.
                if error.code in (401, 403) or 300 <= error.code < 400:
                    raise ValueError(f"{identity}: Cloud Run answered HTTP {error.code}") from None
                waiting.append(f"{identity}: revisions could not be read: {error}")
                continue
            except (OSError, ValueError, http.client.HTTPException) as error:
                waiting.append(f"{identity}: revisions could not be read: {error}")
                continue
            if not running:
                stopped.append(f"{identity}: {applied} serves; {older} older revisions have stopped")
                continue
            waiting.append(f"{identity}: still running: {', '.join(running)}")
            # Every round gives the region a connection, so one that failed or was cut short is
            # made up for by the next. None is started that the time left could not finish.
            left = deadline - time.monotonic() - args.keep
            if left <= 0:
                continue
            try:
                dial(advertise, args.keep, min(DIAL_TIMEOUT, left))
                if identity not in told:
                    print(f"{identity}: kept a connection to {advertise} for {args.keep:g} s; one more each round", file=sys.stderr)
                    told.add(identity)
            except (OSError, ValueError, http.client.HTTPException) as error:
                print(f"{identity}: could not connect to {advertise}: {error}", file=sys.stderr)
        if not waiting:
            print("\n".join(stopped))
            return
        elapsed = time.monotonic() - started
        if waiting != said:
            for line in waiting:
                print(f"after {elapsed:.0f} s: {line}", file=sys.stderr)
            said = waiting
        if elapsed + args.every > args.within:
            break
        time.sleep(args.every)
    raise ValueError(f"replaced relay revisions did not stop within {args.within:g} s: " + "; ".join(waiting))


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    image = commands.add_parser("image")
    image.add_argument("name")
    image.add_argument("--outputs", required=True)
    image.add_argument("--at", required=True)
    image.add_argument("--registry", required=True)
    commands.add_parser("check")
    kept = commands.add_parser("kept")
    kept.add_argument("--plan", required=True)
    kept.add_argument("--state", required=True)
    drained = commands.add_parser("drained")
    drained.add_argument("--state", required=True)
    drained.add_argument("--project", required=True)
    drained.add_argument("--api", default=CLOUD_RUN)
    # Seconds. A replaced relay that had clients is gone about a minute after the new one serves a
    # connection. One that had none cannot see that it was replaced (it has no CPU without a
    # request), and Cloud Run keeps an idle instance for up to 15 minutes.
    drained.add_argument("--within", type=float, default=1020)
    drained.add_argument("--every", type=float, default=10)
    drained.add_argument("--keep", type=float, default=6)
    args = parser.parse_args()
    try:
        images = load(ROOT / MANIFEST)["images"]
        if args.command == "image":
            image_command(args, images)
        elif args.command == "check":
            check_command(images)
        elif args.command == "kept":
            kept_command(args)
        else:
            drained_command(args)
    except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError, subprocess.CalledProcessError) as error:
        print(f"runtime rollout: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
