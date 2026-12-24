#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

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
    def run(*args, env=None):
        return subprocess.run([sys.executable, str(root / "tools/runtime-rollout.py"), *args], cwd=root,
                              env=env, text=True, capture_output=True)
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
    dockerfile.write_text(original.replace("cargo build --release", "cargo build --release --locked"))
    check(False, "different Dockerfile cargo command rejected")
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
print("runtime rollout tests passed")
PY
