#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import io
import json
import os
import sys
import tempfile
import urllib.error
from pathlib import Path

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("registry", root / "tools/release/registry.py")
reg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reg)
version = "1.2.3"

class Response:
    def __init__(self, data): self.data = data
    def __enter__(self): return self
    def __exit__(self, *args): pass
    def read(self): return json.dumps(self.data).encode()

calls = []
def fake_open(req, timeout):
    calls.append((req.get_method(), req.full_url))
    if req.get_method() != "GET":
        raise AssertionError("unexpected registry write")
    if "crates.io" in req.full_url: return Response({"version": {"num": version}})
    if "pypi.org" in req.full_url: return Response({"info": {"version": version}})
    return Response({"version": version})
reg.urllib.request.urlopen = fake_open
for name in reg.URLS:
    assert reg.exists(name, version)
for crate in reg.CRATES:
    assert reg.exists("crates", version, crate)
reg.publish("npm", version, "/unused", dry_run=True)
assert all(method == "GET" for method, _ in calls)

def absent(req, timeout):
    raise urllib.error.HTTPError(req.full_url, 404, "not found", {}, io.BytesIO())
reg.urllib.request.urlopen = absent
assert not reg.exists("npm", version)
reg.publish("npm", version, "/unused", dry_run=True)
try:
    reg.request("https://example.invalid", data=b"write")
except reg.RegistryError as error:
    assert "writes are disabled" in str(error)
else:
    raise AssertionError("dry-run write boundary did not reject POST")

def unavailable(req, timeout):
    raise urllib.error.HTTPError(req.full_url, 503, "unavailable", {}, io.BytesIO())
reg.urllib.request.urlopen = unavailable
try:
    reg.exists("npm", version)
except reg.RegistryError:
    pass
else:
    raise AssertionError("failed lookup treated as an absent version")

# A partially published crates release resumes with only missing crates, in dependency order.
old_exists, old_context, old_pending = reg.exists, reg.check_context, reg.publish_pending
picked = []
reg.exists = lambda registry, value, crate=None: crate == "hop-mesh-core"
reg.check_context = lambda value: None
reg.publish_pending = lambda registry, value, directory, pending: picked.extend(pending)
try:
    reg.publish("crates", version, "/unused")
finally:
    reg.exists, reg.check_context, reg.publish_pending = old_exists, old_context, old_pending
assert picked == ["hop-mesh-store-sqlite", "hop-mesh-store-firestore"], picked

# The crates exchange sends its OIDC assertion on stdin, never in argv.
original_run = reg.subprocess.run
original_oidc = reg.oidc
observed = []
class Result:
    returncode = 0
    stdout = b'{"token":"synthetic-token"}'
    stderr = b''
def fake_run(command, **kwargs):
    observed.append((command, kwargs.get("input")))
    return Result()
reg.subprocess.run = fake_run
reg.oidc = lambda audience: "synthetic-assertion"
reg.WRITES_ALLOWED = True
try:
    assert reg.exchange("crates") == "synthetic-token"
finally:
    reg.WRITES_ALLOWED = False
    reg.subprocess.run = original_run
    reg.oidc = original_oidc
assert observed[0][0][0] == "curl"
assert b"synthetic-assertion" in observed[0][1]
assert all("synthetic-assertion" not in part for part in observed[0][0])

with tempfile.TemporaryDirectory() as temp:
    stub = Path(temp) / "npm"
    stub.write_text('#!/usr/bin/env bash\necho "$*" >> "$WRITE_LOG"\nexit 1\n')
    stub.chmod(0o755)
    os.environ.update({"PATH": temp + os.pathsep + os.environ["PATH"], "WRITE_LOG": str(Path(temp) / "writes"),
                       "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop", "GITHUB_EVENT_NAME": "push",
                       "GITHUB_REF_PROTECTED": "true", "GITHUB_REF": "refs/tags/v1.2.3"})
    reg.urllib.request.urlopen = absent
    reg.publish("npm", version, temp, dry_run=True)
    assert not Path(os.environ["WRITE_LOG"]).exists(), "dry-run invoked npm"
    try:
        reg.publish("npm", version, temp)
    except reg.RegistryError:
        pass
    else:
        raise AssertionError("npm stub should fail")
    assert "publish" in Path(os.environ["WRITE_LOG"]).read_text(), "write control did not reach npm stub"
    assert not reg.WRITES_ALLOWED
print("registry publication tests passed")
PY
