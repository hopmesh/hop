#!/usr/bin/env python3
"""Keep public runtime images only when their complete build inputs match."""
import argparse
import datetime
import http.client
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import tomllib
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = "tools/runtime-images.json"
SHA = re.compile(r"[0-9a-f]{40}\Z")
CLOUD_RUN = "https://run.googleapis.com"
LOCATION = re.compile(r"[a-z]+-[a-z]+[0-9]+\Z")
RELAY_SERVICE = re.compile(r"hop-relay-[a-z0-9-]{1,40}\Z")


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


def relay_services(plan):
    """(location, name) of every relay service the saved plan leaves in place."""
    found = set()
    for resource in resources((plan.get("planned_values") or {}).get("root_module") or {}):
        if resource.get("mode") != "managed" or resource.get("type") != "google_cloud_run_v2_service":
            continue
        name, location = resource["values"]["name"], resource["values"]["location"]
        if not isinstance(name, str) or not name.startswith("hop-relay-"):
            continue
        if not RELAY_SERVICE.fullmatch(name) or not isinstance(location, str) or not LOCATION.fullmatch(location):
            raise ValueError("invalid planned relay service")
        found.add((location, name))
    return sorted(found)


def list_revisions(api, project, location, service, token):
    base = (f"{api}/v2/projects/{urllib.parse.quote(project, safe='')}"
            f"/locations/{location}/services/{service}/revisions")
    revisions, page, seen = [], None, set()
    while True:
        url = base if page is None else base + "?" + urllib.parse.urlencode({"pageToken": page})
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(request, timeout=30) as response:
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
    for item in revision.get("conditions", []):
        if isinstance(item, dict) and item.get("type") == kind:
            return item
    return {}


def still_running(revisions):
    """The newest revision, how many are older, and which of the older ones Cloud Run has not retired.

    `Ready` is the condition that follows the instances: it gains the reason RETIRED once the last
    instance of a replaced revision is gone. `Active` gains it as soon as traffic moves, while the
    old instance can go on holding the peers that were connected to it.
    """
    rows = []
    for revision in revisions:
        name, created = revision.get("name"), revision.get("createTime")
        if not isinstance(name, str) or not isinstance(created, str):
            raise ValueError("invalid revision")
        rows.append((datetime.datetime.fromisoformat(created), name.rsplit("/", 1)[-1], revision))
    if not rows:
        raise ValueError("no revisions")
    rows.sort(key=lambda row: row[:2])
    running = []
    for _, name, revision in rows[:-1]:
        ready, active = condition(revision, "Ready"), condition(revision, "Active")
        if ready.get("revisionReason") != "RETIRED":
            states = [" ".join(str(item[key]) for key in ("state", "revisionReason") if key in item) or "absent"
                      for item in (ready, active)]
            running.append(f"{name} (Ready: {states[0]}; Active: {states[1]})")
    return rows[-1][1], len(rows) - 1, running


def drained_command(args):
    token = os.environ.get("ACCESS_TOKEN", "")
    if not token:
        raise ValueError("access token is empty")
    # The token goes to Cloud Run, or to this machine for the self-test, and nowhere else.
    if args.api != CLOUD_RUN and not re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}", args.api):
        raise ValueError("invalid api address")
    if args.tries < 1:
        raise ValueError("invalid tries")
    services = relay_services(load(args.plan))
    if not services:
        print("no relay service in the plan")
        return
    for attempt in range(1, args.tries + 1):
        stopped, waiting = [], []
        for location, service in services:
            identity = f"locations/{location}/services/{service}"
            try:
                newest, older, running = still_running(list_revisions(args.api, args.project, location, service, token))
            except (OSError, ValueError, http.client.HTTPException) as error:
                waiting.append(f"{identity}: revisions could not be read: {error}")
                continue
            if running:
                waiting.append(f"{identity}: still running: {', '.join(running)}")
            else:
                stopped.append(f"{identity}: {newest} serves; {older} older revisions have stopped")
        if not waiting:
            print("\n".join(stopped))
            return
        for line in waiting:
            print(f"try {attempt} of {args.tries}: {line}", file=sys.stderr)
        if attempt < args.tries:
            time.sleep(args.interval)
    raise ValueError("replaced relay revisions did not stop: " + "; ".join(waiting))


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
    drained.add_argument("--plan", required=True)
    drained.add_argument("--project", required=True)
    drained.add_argument("--api", default=CLOUD_RUN)
    drained.add_argument("--tries", type=int, default=18)
    drained.add_argument("--interval", type=float, default=10)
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
