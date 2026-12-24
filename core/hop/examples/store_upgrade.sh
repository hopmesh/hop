#!/usr/bin/env bash
# Store upgrade check. The previous release (the archive named in interop-previous.json) writes two
# databases: nodes A and B establish a session, the link drops, and each submits one more message.
# The current build then opens A's database with the same host-saved identity secret and exchanges
# packets with B, which stays on the previous release. It passes only when A keeps its address, A's
# saved session decrypts B's message, A's stored outbound bundle reaches B exactly once, and the open
# reports no dropped records.
#
# The identity is not in the database: the host supplies the secret on every open, so the address
# check covers the saved secret together with the database. The queued message exercised here is a
# persisted encrypted bundle. A message kept back until the peer's prekey arrives (the
# pending_content record) is not covered.
#
# An optional argument breaks one thing so the check can be seen to fail (each exits 1):
#   address  open A with a different secret
#   session  delete A's saved session
#   queue    delete A's stored bundles
#   dropped  corrupt A's saved session so the open drops it
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
cd "$ROOT"
python3 - "$HERE" "$ROOT" "${1:-}" <<'PY'
import contextlib
import hashlib
import json
import os
import platform
import socket
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

here, root = map(Path, sys.argv[1:3])
control = sys.argv[3]
if control not in ("", "address", "session", "queue", "dropped"):
    raise SystemExit("usage: store_upgrade.sh [address|session|queue|dropped]")
config = json.loads((here / "interop-previous.json").read_text())
arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64", "amd64": "x86_64"}.get(platform.machine().lower())
system = {"Darwin": "apple-darwin", "Linux": "unknown-linux-gnu"}.get(platform.system())
target = f"{arch}-{system}"
asset = config["assets"].get(target)
if not asset:
    raise SystemExit(f"FAIL: no previous native artifact for {target}")

with tempfile.TemporaryDirectory(prefix="hop-store-upgrade-") as temp:
    work = Path(temp)
    print(f"Downloading pinned {config['tag']} artifact for {target}", flush=True)
    subprocess.run(["gh", "release", "download", config["tag"], "--repo", config["repository"],
                    "--pattern", asset["name"], "--dir", str(work)], check=True)
    archive = work / asset["name"]
    if hashlib.sha256(archive.read_bytes()).hexdigest() != asset["sha256"]:
        raise SystemExit("FAIL: previous artifact SHA-256 mismatch")
    libname = "libhop.dylib" if system == "apple-darwin" else "libhop.so"
    with tarfile.open(archive, "r:gz") as tar:
        for name in ("include/hop.h", "lib/" + libname):
            member = tar.getmember(name)
            if not member.isfile():
                raise SystemExit("FAIL: previous artifact contains a non-file entry")
            output = work / name
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(tar.extractfile(member).read())
    if system == "apple-darwin":
        subprocess.run(["install_name_tool", "-id", "@rpath/libhop.dylib", str(work / "lib" / libname)], check=True)
    print("Building tree libhop", flush=True)
    subprocess.run(["cargo", "build", "-p", "hop", "--release", "--locked"], cwd=root, check=True, timeout=600)
    metadata = subprocess.run(["cargo", "metadata", "--no-deps", "--format-version", "1"], cwd=root,
                              check=True, stdout=subprocess.PIPE, timeout=120)
    built = Path(json.loads(metadata.stdout)["target_directory"]) / "release"
    for label, include, libdir in (("previous", work / "include", work / "lib"),
                                   ("head", root / "core/hop/include", built)):
        subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                        str(here / "store_upgrade_peer.c"), "-I", str(include), "-L", str(libdir),
                        "-lhop", f"-Wl,-rpath,{libdir}", "-o", str(work / label)], check=True)
    a, b, address = work / "a.db", work / "b.db", work / "address"
    subprocess.run([str(work / "previous"), "prepare", str(a), str(b), str(address)], check=True, timeout=90)
    with contextlib.closing(sqlite3.connect(a)) as db, db:
        sessions = db.execute("SELECT count(*) FROM kv WHERE key LIKE 'session/%'").fetchone()[0]
        bundles = db.execute("SELECT count(*) FROM bundles").fetchone()[0]
        pending = db.execute("SELECT count(*) FROM kv WHERE key = 'pending_content'").fetchone()[0]
        print(f"previous database: sessions={sessions} bundles={bundles} pending_content={pending}", flush=True)
        if sessions < 1 or not (bundles or pending):
            raise SystemExit("FAIL: previous database lacks a session or queued message")
        if control == "session":
            db.execute("DELETE FROM kv WHERE key LIKE 'session/%'")
        elif control == "dropped":
            db.execute("UPDATE kv SET value = x'ff' WHERE key LIKE 'session/%'")
        elif control == "queue":
            db.execute("DELETE FROM bundles")
            db.execute("DELETE FROM kv WHERE key = 'pending_content'")
    left, right = socket.socketpair()
    # Each peer writes a whole step before it reads, so one step from each side has to fit in the
    # socket buffers. The macOS default for this socket type is 8 KB.
    for sock in (left, right):
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
    processes = []
    try:
        for label, path, sock, is_a in (("head", a, left, 1), ("previous", b, right, 0)):
            processes.append(subprocess.Popen([str(work / label), "replay", str(path), str(sock.fileno()),
                                               str(is_a), str(address), str(int(control == "address"))],
                                              pass_fds=(sock.fileno(),), stdout=subprocess.PIPE,
                                              stderr=subprocess.PIPE, text=True))
        left.close(); right.close()
        results = []
        for proc in processes:
            out, err = proc.communicate(timeout=90)
            if err:
                print(err, end="", file=sys.stderr, flush=True)
            if proc.returncode:
                raise SystemExit(f"FAIL: peer exited {proc.returncode}: {out}")
            results.append(json.loads(out.strip().splitlines()[-1]))
    finally:
        left.close(); right.close()
        for proc in processes:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    head, old = results
    checks = (("address preserved with saved host secret", head["address"] == 1),
              ("previous session decrypts peer message", head["sealed"] == 1),
              ("queued message delivered exactly once", old["queued"] == 1),
              ("no records dropped on open", head["dropped"] == 0))
    for name, passed in checks:
        print(f"{'PASS' if passed else 'FAIL'} {name}", flush=True)
    print(f"observed: head={head} previous={old}", flush=True)
    if not all(passed for _, passed in checks):
        raise SystemExit(1)
    print("Store upgrade expectations met", flush=True)
PY
