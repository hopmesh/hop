#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"
python3 - "$HERE" "$ROOT" <<'PY'
import hashlib
import json
import os
import platform
import socket
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

here, root = map(Path, sys.argv[1:])
config = json.loads((here / "interop-previous.json").read_text())
arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64", "amd64": "x86_64"}.get(platform.machine().lower())
system = {"Darwin": "apple-darwin", "Linux": "unknown-linux-gnu"}.get(platform.system())
target = f"{arch}-{system}"
asset = config["assets"].get(target)
if not asset:
    print(f"SKIP: no previous native artifact for {target}")
    sys.exit(0)

with tempfile.TemporaryDirectory(prefix="hop-interop-") as temp:
    work = Path(temp)
    print(f"Downloading pinned {config['tag']} artifact for {target}", flush=True)
    subprocess.run(["gh", "release", "download", config["tag"], "--repo", config["repository"],
                    "--pattern", asset["name"], "--dir", str(work)], check=True)
    archive = work / asset["name"]
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if digest != asset["sha256"]:
        raise SystemExit("previous artifact SHA-256 mismatch")
    libname = "libhop.dylib" if system == "apple-darwin" else "libhop.so"
    with tarfile.open(archive, "r:gz") as tar:
        for name in ("include/hop.h", "lib/" + libname):
            member = tar.getmember(name)
            if not member.isfile():
                raise SystemExit("previous artifact contains a non-file entry")
            output = work / name
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(tar.extractfile(member).read())
    if system == "apple-darwin":
        # Match hop-install: release dylibs carry their build machine's install name.
        subprocess.run(["install_name_tool", "-id", "@rpath/libhop.dylib", str(work / "lib" / libname)], check=True)
    print("Building tree libhop", flush=True)
    # The release profile is what ships, and what the previous artifact was built with.
    subprocess.run(["cargo", "build", "-p", "hop", "--release", "--locked"], cwd=root, check=True, timeout=600)
    # Ask cargo where it built: CARGO_TARGET_DIR or a config file can move the output out of ./target,
    # and a fixed path then fails at link with `library 'hop' not found`.
    metadata = subprocess.run(["cargo", "metadata", "--no-deps", "--format-version", "1"], cwd=root,
                              check=True, stdout=subprocess.PIPE, timeout=120)
    built = Path(json.loads(metadata.stdout)["target_directory"]) / "release"
    cc = os.environ.get("CC", "cc")
    for label, include, libdir in (("previous", work / "include", work / "lib"),
                                   ("head", root / "core/hop/include", built)):
        subprocess.run([cc, "-std=c11", "-Wall", "-Wextra", "-Werror", str(here / "interop_peer.c"),
                        "-I", str(include), "-L", str(libdir), "-lhop", f"-Wl,-rpath,{libdir}",
                        "-o", str(work / label)], check=True)
    enabled = config["legs"]
    for leg, available in enabled.items():
        if not available:
            print(f"SKIP {leg}: {config.get(leg + '_skip_reason', 'not supported by previous ABI')}", flush=True)
    for direction, sender, receiver in (("previous_to_head", "previous", "head"),
                                        ("head_to_previous", "head", "previous"),
                                        ("head_to_head", "head", "head")):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        port = listener.getsockname()[1]
        channel = str(int(enabled["channel"]))
        recv = subprocess.Popen([str(work / receiver), "0", str(listener.fileno()), str(port), channel],
                                pass_fds=(listener.fileno(),), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        send = subprocess.Popen([str(work / sender), "1", "-1", str(port), channel],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        listener.close()
        try:
            send_out, send_err = send.communicate(timeout=90)
            recv_out, recv_err = recv.communicate(timeout=90)
        except subprocess.TimeoutExpired:
            send.kill(); recv.kill()
            send_out, send_err = send.communicate()
            recv_out, recv_err = recv.communicate()
            raise SystemExit(f"FAIL {direction}: peer timeout\nsender:\n{send_err}{send_out}\nreceiver:\n{recv_err}{recv_out}")
        if send.returncode or recv.returncode:
            raise SystemExit(f"FAIL {direction}: peer error sender={send.returncode} receiver={recv.returncode}\n{send_err}{recv_err}\n{send_out}{recv_out}")
        try:
            sent = json.loads(send_out.strip().splitlines()[-1])
            got = json.loads(recv_out.strip().splitlines()[-1])
        except (ValueError, IndexError) as exc:
            raise SystemExit(f"FAIL {direction}: invalid peer output: {exc}")
        if enabled["message"] and not sent["sent"]:
            raise SystemExit(f"FAIL {direction}: message submission failed; delivery was not tested")
        if enabled["service"] and not sent["service_sent"]:
            raise SystemExit(f"FAIL {direction}: service submission failed; delivery was not tested")
        if enabled["channel"] and not (sent["hosted"] and sent["published"] and got["subscribed"]):
            raise SystemExit(f"FAIL {direction}: channel host, publish or subscription submission failed")
        observed = {"message": bool(got["message"]), "ack": bool(sent["ack"]),
                    "service": bool(sent["service"]), "channel": bool(got["channel"])}
        for leg, value in observed.items():
            if not enabled[leg]:
                continue
            expected = config["expect"][direction][leg]
            print(f"{direction} {leg}: {'delivered' if value else 'not delivered'} (expected {'delivered' if expected else 'not delivered'})", flush=True)
            if value != expected:
                raise SystemExit(f"FAIL {direction} {leg}: unexpected result")
print("Interop expectations met", flush=True)
PY
