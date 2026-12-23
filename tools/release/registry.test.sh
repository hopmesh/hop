#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import hashlib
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
import subprocess
wait = subprocess.run([sys.executable, str(root / "tools/release/registry.py"), "react-native",
                       "--version", version, "--directory", "/unused", "--wait"],
                      capture_output=True, text=True)
assert wait.returncode == 2, (wait.returncode, wait.stderr)
assert "react-native has no wait mode; the release file is read back after upload" in wait.stderr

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
assert not any("react-native" in url for url in reg.URLS.values()), "React Native is not a registry package"

original_invoke = reg.invoke
published = []
reg.invoke = lambda command, environment=None, cwd=None: published.append(command)
try:
    reg.publish_pending("npm", version, "/release", ["npm"])
finally:
    reg.invoke = original_invoke
assert published == [["npm", "publish", "/release/hop-mesh-endpoint-1.2.3.tgz", "--access", "public", "--provenance",
                      "--loglevel", "verbose"]]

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

# A refusal names the registry endpoint and carries the registry's own words, so a missing publisher
# setting can be told from a wrong one. The query string and anything token-like stay out of the log.
assertion = "eyJ" + "a" * 30 + "." + "b" * 30 + "." + "c" * 30
def refused(req, timeout):
    body = ('{"errors": [{"detail": "No matching Trusted Publishing config found"}]}\n'
            + "echo " + assertion + "\x00\x1b[31m key " + "k" * 48).encode()
    raise urllib.error.HTTPError(req.full_url, 400, "bad request", {}, io.BytesIO(body))
reg.urllib.request.urlopen = refused
try:
    reg.request("https://crates.example/api/v1/trusted_publishing/tokens?audience=private-query")
except reg.RegistryError as error:
    text = str(error)
    assert text.startswith("registry request failed: HTTP 400 from crates.example/api/v1/trusted_publishing/tokens: "), text
    assert "No matching Trusted Publishing config found" in text, text
    assert "private-query" not in text and assertion not in text and "k" * 48 not in text, text
    assert text.count("[redacted]") == 2 and not any(ch in text for ch in "\n\x00\x1b"), text
    assert len(text) < 420, len(text)
else:
    raise AssertionError("a refused registry request did not raise")
def refused_silently(req, timeout):
    raise urllib.error.HTTPError(req.full_url, 404, "not found", {}, io.BytesIO())
reg.urllib.request.urlopen = refused_silently
try:
    reg.request("https://rubygems.example/api/v1/oidc/trusted_publisher/exchange_token")
except reg.RegistryError as error:
    assert str(error) == "registry request failed: HTTP 404 from rubygems.example/api/v1/oidc/trusted_publisher/exchange_token", error
else:
    raise AssertionError("a refused registry request did not raise")

# Redaction is by shape. A credential shorter than the old 40 character rule goes too; words, package
# names and file paths stay, because they are what makes a refusal readable.
opaque32 = "0123456789abcdef0123456789abcdef"
mixed24 = "tok3nvalue9x8y7z6w5v4u3t"
base64ish = "A1b2C3d4E5f6G7h8I9j0K1/l2M3n4O5p6Q7r8S9t0"
kept = "No matching config for hop-mesh-store-firestore at /workspace/build/output/_temp/release/hop-mesh-core-1.2.3.crate"
line = reg.clean(f"{kept} key {opaque32} and {mixed24} and {base64ish}", 500)
assert kept in line, line
assert opaque32 not in line and mixed24 not in line and base64ish not in line, line
assert line.count("[redacted]") == 3, line
assert len(reg.refusal(("x " * 400).encode())) == 300, "a refusal is cut to 300 characters"
# Somebody else's text can never start a line with a runner command.
assert reg.clean("::add-mask::value", 100) == "| ::add-mask::value"
assert reg.clean("  ##[error]x", 100) == "| ##[error]x"
assert reg.clean("npm verbose ::x", 100) == "npm verbose ::x"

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

# PyPI resumes only missing files and rejects a conflicting digest.
with tempfile.TemporaryDirectory() as temp:
    wheel, sdist = Path(temp) / "hop_endpoint-1.2.3-py3-none-any.whl", Path(temp) / "hop_endpoint-1.2.3.tar.gz"
    wheel.write_bytes(b"wheel")
    sdist.write_bytes(b"source")
    saved_request = reg.request
    def listing(files):
        return json.dumps({"info": {"version": version}, "urls": files}).encode()
    wheel_record = {"filename": wheel.name, "digests": {"sha256": hashlib.sha256(b"wheel").hexdigest()}}
    source_record = {"filename": sdist.name, "digests": {"sha256": hashlib.sha256(b"source").hexdigest()}}
    try:
        reg.request = lambda *args, **kwargs: None
        assert reg.pypi_pending(version, temp) == [wheel, sdist]
        reg.request = lambda *args, **kwargs: listing([wheel_record])
        assert reg.pypi_pending(version, temp) == [sdist]
        saved_context, saved_exchange, saved_invoke = reg.check_context, reg.exchange, reg.invoke
        uploads = []
        reg.check_context = lambda value: None
        reg.exchange = lambda value: "synthetic-token"
        reg.invoke = lambda command, environment=None, cwd=None: uploads.append(command)
        try:
            reg.publish("pypi", version, temp)
        finally:
            reg.check_context, reg.exchange, reg.invoke = saved_context, saved_exchange, saved_invoke
        assert len(uploads) == 1 and str(sdist) in uploads[0] and str(wheel) not in uploads[0], uploads
        reg.request = lambda *args, **kwargs: listing([wheel_record, source_record])
        assert reg.pypi_pending(version, temp) == []
        bad = {"filename": wheel.name, "digests": {"sha256": "0" * 64}}
        reg.request = lambda *args, **kwargs: listing([bad])
        try:
            reg.pypi_pending(version, temp)
        except reg.RegistryError as error:
            assert "digest differs" in str(error)
        else:
            raise AssertionError("conflicting PyPI file was accepted")
    finally:
        reg.request = saved_request

# React Native is one file on the public release: attach it once, finish an interrupted upload, never
# replace a finished file.
with tempfile.TemporaryDirectory() as temp:
    archive = Path(temp) / "hop-mesh-react-native-1.2.3.tgz"
    archive.write_bytes(b"package")
    good = "sha256:" + hashlib.sha256(b"package").hexdigest()
    other = "sha256:" + "0" * 64
    native = {"id": 1, "name": "native-artifacts.json", "state": "uploaded", "digest": other}
    upload = ["gh", "release", "upload", "v1.2.3", str(archive), "--repo", "hopmesh/hop"]
    public, commands = {}, []

    def entry(state, digest):
        return {"id": 7, "name": archive.name, "state": state, "digest": digest}

    def lookup(url, *, headers=None, missing_ok=False):
        assert url == "https://api.github.com/repos/hopmesh/hop/releases/tags/v1.2.3" and missing_ok
        return json.dumps(public["release"]).encode() if public["release"] else None

    def run_command(command, environment=None, cwd=None):
        commands.append(command)
        assets = public["release"]["assets"]
        if command[:2] == ["gh", "api"]:
            assets.remove(next(item for item in assets if item["id"] == 7))
        elif public["lands"]:
            assets.append(entry("uploaded", good))

    def attempt(*files, lands=True, **fields):
        commands.clear()
        public.update(lands=lands, release={"tag_name": "v1.2.3", "draft": False, "assets": [native, *files], **fields})
        reg.publish("react-native", version, temp)
        return list(commands)

    def refused(message, *files, **options):
        try:
            attempt(*files, **options)
        except reg.RegistryError as error:
            assert message in str(error), error
        else:
            raise AssertionError(f"React Native release accepted: {message}")

    saved_request, saved_context, saved_invoke = reg.request, reg.check_context, reg.invoke
    reg.request, reg.check_context, reg.invoke = lookup, lambda value: None, run_command
    try:
        assert attempt() == [upload]
        assert attempt(entry("uploaded", good)) == [], "rerun touched a finished file"
        assert attempt(entry("starter", None)) == [
            ["gh", "api", "--method", "DELETE", "/repos/hopmesh/hop/releases/assets/7"], upload]
        refused("digest differs", entry("uploaded", other))
        assert commands == [], "a finished file was replaced"
        refused("does not show", lands=False)
        refused("malformed or unpublished", draft=True)
        public["release"] = None
        try:
            reg.publish("react-native", version, temp)
        except reg.RegistryError as error:
            assert "is not public" in str(error)
        else:
            raise AssertionError("React Native attached without a public release")
    finally:
        reg.request, reg.check_context, reg.invoke = saved_request, saved_context, saved_invoke

# Only an exact published Hex response succeeds; staged releases must not report success.
with tempfile.TemporaryDirectory() as temp:
    (Path(temp) / f"hop_endpoint-{version}.tar").write_bytes(b"fixture")
    saved_request, saved_exchange = reg.request, reg.exchange
    reg.exchange = lambda registry: "synthetic-token"
    try:
        for response in ({"status": "staged"}, {"version": "9.9.9"}):
            reg.request = lambda *args, **kwargs: json.dumps(response).encode()
            try:
                reg.publish_pending("hex", version, temp, ["hex"])
            except reg.RegistryError as error:
                if response.get("status") == "staged":
                    assert "staged" in str(error)
            else:
                raise AssertionError("unpublished Hex response was accepted")
        reg.request = lambda *args, **kwargs: json.dumps({"version": version}).encode()
        reg.publish_pending("hex", version, temp, ["hex"])
    finally:
        reg.request, reg.exchange = saved_request, saved_exchange

# The build must leave exactly the files publishing opens. An empty directory, an empty file, a stray
# file and another version are all refused, and the check never touches the network.
package_files = {
    "npm": ["hop-mesh-endpoint-1.2.3.tgz"],
    "pypi": ["hop_endpoint-1.2.3-py3-none-any.whl", "hop_endpoint-1.2.3.tar.gz"],
    "rubygems": ["hop-endpoint-1.2.3.gem"],
    "hex": ["hop_endpoint-1.2.3.tar"],
    "pubdev": ["hop_endpoint-1.2.3.tar.gz"],
    "crates": [f"{crate}-1.2.3{suffix}" for crate in reg.CRATES for suffix in (".crate", ".metadata.json")],
}
def files_refused(registry, directory, message):
    try:
        reg.check_files(registry, version, directory)
    except reg.RegistryError as error:
        assert message in str(error), error
    else:
        raise AssertionError(f"{registry}: package file check accepted a directory it must refuse ({message})")
saved_request = reg.request
def no_network(*args, **kwargs):
    raise AssertionError("the package file check used the network")
reg.request = no_network
try:
    for registry, files in package_files.items():
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            files_refused(registry, directory / "absent", "release directory is missing")
            files_refused(registry, directory, "found 0")
            for name in files:
                (directory / name).write_bytes(b"package")
            reg.check_files(registry, version, directory)
            (directory / files[-1]).write_bytes(b"")
            files_refused(registry, directory, "is empty or not a regular file")
            (directory / files[-1]).write_bytes(b"package")
            (directory / "stray.txt").write_bytes(b"stray")
            files_refused(registry, directory, "unexpected files beside the package: stray.txt")
            (directory / "stray.txt").unlink()
            (directory / files[0]).rename(directory / files[0].replace("1.2.3", "1.2.4"))
            files_refused(registry, directory, "found 0")
finally:
    reg.request = saved_request
with tempfile.TemporaryDirectory() as temp:
    checked = subprocess.run([sys.executable, str(root / "tools/release/registry.py"), "npm", "--version", version,
                              "--directory", temp, "--check-files"], capture_output=True, text=True)
    assert checked.returncode != 0 and "registry publication rejected: npm: expected exactly one" in checked.stderr, checked
    (Path(temp) / "hop-mesh-endpoint-1.2.3.tgz").write_bytes(b"package")
    checked = subprocess.run([sys.executable, str(root / "tools/release/registry.py"), "npm", "--version", version,
                              "--directory", temp, "--check-files"], capture_output=True, text=True)
    assert checked.returncode == 0 and "npm: 1 package file(s) ready: hop-mesh-endpoint-1.2.3.tgz" in checked.stdout, checked
    both = subprocess.run([sys.executable, str(root / "tools/release/registry.py"), "npm", "--version", version,
                           "--directory", temp, "--check-files", "--dry-run"], capture_output=True, text=True)
    assert both.returncode == 2 and "separate modes" in both.stderr, both

# Waiting retries only version absence; lookup failures stop immediately.
saved_exists, saved_sleep = reg.exists, reg.time.sleep
attempts = []
reg.exists = lambda *args: attempts.append(args) or len(attempts) == 2
reg.time.sleep = lambda delay: None
try:
    reg.wait_visible("npm", version, attempts=3, delay=0)
    assert len(attempts) == 2
    reg.exists = lambda *args: (_ for _ in ()).throw(reg.RegistryError("lookup failed"))
    try:
        reg.wait_visible("npm", version, attempts=3, delay=0)
    except reg.RegistryError as error:
        assert "lookup failed" in str(error)
    else:
        raise AssertionError("registry lookup failure was retried or ignored")
finally:
    reg.exists, reg.time.sleep = saved_exists, saved_sleep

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
# A refused crates exchange reports what crates.io said, which curl only keeps with --fail-with-body.
assert "--fail-with-body" in observed[0][0] and "--fail" not in observed[0][0], observed[0][0]
class Refused:
    returncode = 22
    stdout = b'{"errors":[{"detail":"No matching Trusted Publishing config found"}]}'
    stderr = b'curl: (22) The requested URL returned error: 400'
reg.subprocess.run = lambda command, **kwargs: Refused()
reg.oidc = lambda audience: "synthetic-assertion"
reg.WRITES_ALLOWED = True
try:
    reg.exchange("crates")
except reg.RegistryError as error:
    assert "exit 22" in str(error) and "No matching Trusted Publishing config found" in str(error), error
else:
    raise AssertionError("a refused crates exchange did not raise")
finally:
    reg.WRITES_ALLOWED = False
    reg.subprocess.run = original_run
    reg.oidc = original_oidc

# Every assertion is masked where it is fetched, before any registry or tool can print it.
import contextlib
saved_request = reg.request
saved_url, saved_token = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_URL"), os.environ.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
os.environ["ACTIONS_ID_TOKEN_REQUEST_URL"] = "https://run.actions.githubusercontent.com/token?api=1"
os.environ["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] = "request-token"
try:
    reg.request = lambda url, **kwargs: json.dumps({"value": "synthetic.assertion.value"}).encode()
    captured = io.StringIO()
    with contextlib.redirect_stdout(captured):
        assert reg.oidc("crates.io") == "synthetic.assertion.value"
    assert captured.getvalue() == "::add-mask::synthetic.assertion.value\n", captured.getvalue()
    reg.request = lambda url, **kwargs: json.dumps({"value": "two\nlines"}).encode()
    try:
        reg.oidc("crates.io")
    except reg.RegistryError as error:
        assert "no OIDC token" in str(error)
    else:
        raise AssertionError("a multi-line assertion was accepted and would have broken the mask command")
finally:
    reg.request = saved_request
    for key, value in (("ACTIONS_ID_TOKEN_REQUEST_URL", saved_url), ("ACTIONS_ID_TOKEN_REQUEST_TOKEN", saved_token)):
        if value is None:
            os.environ.pop(key, None)
        else:
            os.environ[key] = value

# A publishing tool's output reaches the log only through the redaction, from both of its streams,
# and a failed tool still fails the publish.
with tempfile.TemporaryDirectory() as temp:
    tool = Path(temp) / "tool"
    tool.write_text("#!/usr/bin/env bash\n"
                    'echo "npm verbose oidc Failed token exchange request with body message: ' + assertion + '"\n'
                    'echo "key ' + opaque32 + '" >&2\n'
                    'echo "::add-mask::not-a-command"\n'
                    'echo "package not found for hopmesh/hop"\n'
                    'exit "$1"\n')
    tool.chmod(0o755)
    reg.WRITES_ALLOWED = True
    try:
        captured = io.StringIO()
        with contextlib.redirect_stdout(captured):
            reg.invoke([str(tool), "0"])
        shown = captured.getvalue()
        assert assertion not in shown and opaque32 not in shown, shown
        assert "Failed token exchange request with body message: [redacted]" in shown, shown
        assert "key [redacted]" in shown and "package not found for hopmesh/hop" in shown, shown
        assert "| ::add-mask::not-a-command" in shown and "\n::add-mask" not in "\n" + shown, shown
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                reg.invoke([str(tool), "3"])
        except reg.RegistryError as error:
            assert "failed with exit 3" in str(error), error
        else:
            raise AssertionError("a failed publishing tool was accepted")
    finally:
        reg.WRITES_ALLOWED = False

with tempfile.TemporaryDirectory() as temp:
    stub = Path(temp) / "npm"
    stub.write_text('#!/usr/bin/env bash\necho "$*" >> "$WRITE_LOG"\nexit 1\n')
    stub.chmod(0o755)
    os.environ.update({"PATH": temp + os.pathsep + os.environ["PATH"], "WRITE_LOG": str(Path(temp) / "writes"),
                       "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "hopmesh/hop", "GITHUB_EVENT_NAME": "push",
                       "GITHUB_REF_PROTECTED": "true", "GITHUB_REF": "refs/tags/v1.2.3",
                       "GITHUB_SHA": "a" * 40})
    reg.urllib.request.urlopen = absent
    reg.publish("npm", version, temp, dry_run=True)
    assert not Path(os.environ["WRITE_LOG"]).exists(), "dry-run invoked npm"
    actual_run = reg.subprocess.run
    authorized = []
    blocked = {"value": True}
    def fake_authorization(command, **kwargs):
        if command[0] == sys.executable:
            authorized.append(command)
            return type("Result", (), {"returncode": 1 if blocked["value"] else 0,
                                      "stderr": b"CI failed" if blocked["value"] else b""})()
        return actual_run(command, **kwargs)
    reg.subprocess.run = fake_authorization
    try:
        try:
            reg.publish("npm", version, temp)
        except reg.RegistryError as error:
            assert "reauthorization failed" in str(error)
        else:
            raise AssertionError("failed CI reauthorization was accepted")
        assert not Path(os.environ["WRITE_LOG"]).exists(), "publish happened after failed reauthorization"
        blocked["value"] = False
        authorized.clear()
        try:
            reg.publish("npm", version, temp)
        except reg.RegistryError:
            pass
        else:
            raise AssertionError("npm stub should fail")
        assert len(authorized) == 2 and authorized[0][-1] == "--dry-run"
        assert authorized[1][-2:] == ["--source-sha", "a" * 40]
        assert "publish" in Path(os.environ["WRITE_LOG"]).read_text(), "write control did not reach npm stub"
        assert not reg.WRITES_ALLOWED
    finally:
        reg.subprocess.run = actual_run
print("registry publication tests passed")
PY
