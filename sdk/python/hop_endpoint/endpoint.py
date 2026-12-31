"""HopEndpoint: receive Hop messages in Python with a Flask/FastAPI-shaped surface, over the libhop
C ABI.

    from hop_endpoint import HopEndpoint, listen

    hop = HopEndpoint()

    @hop.on("acme/orders")
    def handle(req):
        # req.from_addr is a cryptographically VERIFIED identity, not a spoofable header
        return {"ok": True}

    listen(hop, 9944)   # reachable by any device

SEMANTICS: this is not synchronous HTTP. Inbound is a durable store-and-forward consume; a reply is a
new addressed message that may arrive later. The DX is HTTP-shaped; delivery is delay-tolerant. core
is poll-model, so the endpoint runs a pump thread, and handlers run on worker threads.
"""
from __future__ import annotations

import asyncio
import inspect
import json
import logging
import queue
import threading
import time
from dataclasses import dataclass
from typing import Callable, Optional

from . import _ffi as ffi

_log = logging.getLogger("hop_endpoint")

_ATTEMPTS = 3  # a failing handler runs at once, on the next tick, and 1 s later
_LAST_ATTEMPT_DELAY = 1.0
_UNKNOWN_SERVICE_AFTER = 2.0  # covers a handler registered just after a restart
# How long a reply can still arrive: core may hold a request 24 h for the peer's key, then 24 h on the wire.
_REQUEST_LIFETIME_MS = 48 * 60 * 60 * 1000
_FAILED = b"the handler failed"  # a 500 body never carries the exception text
_NO_SERVICE = b"no such service"


def _now_ms() -> int:
    return int(time.time() * 1000)


def _encode(v) -> bytes:
    """Bytes as given, text as UTF-8, None as empty, anything else as JSON."""
    if v is None:
        return b""
    if isinstance(v, str):
        return v.encode()
    if isinstance(v, (bytes, bytearray, memoryview)):
        return bytes(v)
    return json.dumps(v, allow_nan=False).encode()


def _takes_reply(handler: Callable) -> bool:
    """Two positional parameters (or *args) means the handler answers through its second one."""
    try:
        params = inspect.signature(handler).parameters.values()
    except (TypeError, ValueError):
        return True  # no signature to read: call it (req, reply)
    positional = 0
    for p in params:
        if p.kind is p.VAR_POSITIONAL:
            return True
        if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD):
            positional += 1
    return positional >= 2


class HopTimeoutError(TimeoutError):
    """No reply within the timeout. The request is NOT cancelled; ``request_id`` names it."""

    def __init__(self, message: str, request_id: bytes):
        super().__init__(message)
        self.request_id = request_id


@dataclass
class HopRequest:
    from_addr: str  # base58, the verified sender identity
    from_bytes: bytes
    service: str
    method: str
    args: bytes
    request_id: bytes = b""

    @property
    def text(self) -> str:
        return self.args.decode()

    def json(self):
        return json.loads(self.args)


@dataclass
class HopResponse:
    status: int
    body: bytes
    request_id: bytes

    def __iter__(self):
        # ``status, body = request(...)``
        yield self.status
        yield self.body

    @property
    def text(self) -> str:
        return self.body.decode()

    def json(self):
        return json.loads(self.body)

    def accept(self) -> bool:
        """Does nothing: ``request`` already accepted the reply. Kept for existing callers."""
        return True


class _Waiter:
    def __init__(self):
        self.done = threading.Event()
        self.response: Optional[HopResponse] = None
        self.expires_ms = _now_ms() + _REQUEST_LIFETIME_MS


class HopEndpoint:
    def __init__(
        self,
        key: Optional[bytes] = None,
        db_path: Optional[str] = None,
        db_key: Optional[bytes] = None,
        app_secret: Optional[bytes] = None,
        tick_ms: int = 50,
        cluster=None,
        quorum=None,
        workers: int = 1,
    ):
        """``workers`` is how many handlers may run at once. The default of 1 keeps them serial."""
        ffi.assert_abi()
        if workers < 1:
            raise ValueError(f"workers must be at least 1, got {workers}")
        if key is not None and len(key) != 32:
            raise ValueError(f"identity key must be exactly 32 bytes, got {len(key)}")
        if app_secret is not None and len(app_secret) != 32:
            raise ValueError(f"app_secret must be exactly 32 bytes, got {len(app_secret)}")
        # Reentrant because a synchronous ctypes sink can call back into the endpoint. _native_calls
        # keeps a callback-reentrant close from freeing the node until the outer native call returns.
        self._lock = threading.RLock()
        self._closed = False
        self._native_calls = 0
        self._node_freed = False
        if db_path is not None:
            if db_key is not None:
                self._node = ffi.node_open_keyed(db_path, key, app_secret, db_key)
            else:
                self._node = ffi.node_open(db_path, key, app_secret)
        elif key:
            self._node = ffi.node_with_secret(key)
        else:
            self._node = ffi.node_new()
        self._handlers: dict[str, tuple[Callable, bool]] = {}  # service -> (handler, takes reply)
        self._links: dict[int, Callable[[bytes], None]] = {}
        self._pending: dict[bytes, _Waiter] = {}
        # request id -> expiry. A queued reply to one of these is accepted and dropped: the call timed
        # out, or its reply was handed over but the accept did not stick.
        self._discard: dict[bytes, int] = {}
        self._closers: list[Callable[[], None]] = []
        # A request stays queued in the node until it is accepted, so the pump sees it every tick.
        self._running: set[bytes] = set()  # handed to a worker, not settled yet
        # request id -> (attempts, not before, reply). Every attempt gets the same reply.
        self._failures: dict[bytes, tuple[int, float, _Reply]] = {}
        self._unmatched: dict[bytes, float] = {}  # request id -> when first seen without a handler
        self._jobs: queue.SimpleQueue = queue.SimpleQueue()
        self._worker_count = workers
        self._workers_started = False
        # Cluster with sibling replicas (same identity, no shared datastore) if configured: dedup then
        # applies transparently to inbound requests. See cluster() below.
        if cluster is not None:
            self.cluster(cluster)
        if quorum is not None:
            self.cluster_quorum(quorum)
        self._with_node(lambda n: (ffi.tick(n, _now_ms()), ffi.publish_prekey(n)))
        self._thread = threading.Thread(target=self._pump_loop, args=(tick_ms / 1000.0,), daemon=True)
        self._thread.start()

    def cluster(self, secret_or_passphrase) -> "HopEndpoint":
        """Join the endpoint cluster so sibling replicas (same identity, no shared datastore) each
        handle a given request once. Pass a ``str`` passphrase (interops with the standalone service's
        ``HOP_CLUSTER_SECRET``) or 32 raw bytes. Dedup then applies transparently. Returns self."""
        if isinstance(secret_or_passphrase, str):
            self._with_node(
                lambda n: ffi.cluster_join_passphrase(n, secret_or_passphrase.encode("utf-8"))
            )
        else:
            b = bytes(secret_or_passphrase)
            if len(b) != 32:
                raise ValueError("cluster secret must be 32 bytes or a passphrase string")
            self._with_node(lambda n: ffi.cluster_join(n, b))
        return self

    @property
    def cluster_members(self) -> int:
        """Live replica count (self + peers within the membership TTL); 1 if not clustered."""
        return self._with_node(ffi.cluster_members)

    def cluster_quorum(self, min_live_members: int) -> "HopEndpoint":
        """Require at least ``min_live_members`` live cluster members visible before this replica will
        process a request. This is a TTL-based visibility threshold and conservative failover
        heuristic, not consensus or an at-most-once guarantee. 0 or 1 disables the hold (the default). Also settable via the ``quorum``
        constructor argument. Returns self."""
        self._with_node(lambda n: ffi.cluster_set_quorum(n, int(min_live_members)))
        return self

    # ---- §19 relay pool ------------------------------------------------------------------------
    #
    # PLAT-003: the four calls the v4 -> v5 ABI bump this SDK pins was taken for. No C-ABI wrapper
    # bound them, so a host built on the published SDKs had no way to reach the pool and retried one
    # fixed relay URL forever, the exact failure §19 exists to remove.

    def relay_add(self, url: str, configured: bool = True) -> bool:
        """Offer a relay endpoint to the pool. ``configured`` marks an operator/user choice, which a
        gossiped endpoint can never demote. Returns True if the endpoint is now pooled."""
        return self._with_node(lambda n: ffi.relay_add(n, url, configured))

    def relay_next(self) -> Optional[str]:
        """The relay to dial right now, or None when there is nothing dialable. None with a non-zero
        ``relay_pool()`` total is the degraded "every candidate is backed off" state (wait and retry,
        this endpoint is not offline); None with a zero total is an empty pool."""
        return self._with_node(ffi.relay_next)

    def relay_report(self, url: str, ok: bool) -> "HopEndpoint":
        """Feed a dial outcome back to the pool. A success clears that endpoint's failure history;
        failures back it off exponentially and always eventually recover. Returns self."""
        self._with_node(lambda n: ffi.relay_report(n, url, ok))
        return self

    def relay_pool(self) -> tuple:
        """(total pooled endpoints, how many are dialable right now)."""
        return self._with_node(ffi.relay_pool)

    def _call_node_locked(self, fn):
        self._native_calls += 1
        try:
            return fn(self._node)
        finally:
            self._native_calls -= 1
            if self._closed and self._native_calls == 0:
                self._free_node_locked()

    def _free_node_locked(self) -> None:
        if self._node_freed:
            return
        ffi.node_free(self._node)
        self._node_freed = True
        self._node = None

    def _with_node(self, fn):
        """Own the node for one complete native call. Public calls after close fail consistently."""
        with self._lock:
            if self._closed:
                raise RuntimeError("endpoint is closed")
            return self._call_node_locked(fn)

    def _try_with_node(self, fn):
        """Internal bearer/pump variant: late teardown callbacks become no-ops after close."""
        with self._lock:
            if self._closed:
                return None
            return self._call_node_locked(fn)

    def _ensure_open(self) -> None:
        with self._lock:
            if self._closed:
                raise RuntimeError("endpoint is closed")

    def _register_closer(self, fn: Callable[[], None]) -> None:
        """Record a bearer teardown hook (e.g. a listening socket); close() runs it before freeing the
        node. If already closed, it fires immediately."""
        with self._lock:
            if not self._closed:
                self._closers.append(fn)
                return
        fn()

    @property
    def address(self) -> str:
        return ffi.to_b58(self._with_node(ffi.address))

    @property
    def address_bytes(self) -> bytes:
        return self._with_node(ffi.address)

    @property
    def contact_code(self) -> str:
        return self._with_node(ffi.contact_code)

    @property
    def legacy_address_bytes(self) -> bytes:
        return self._with_node(ffi.legacy_address)

    def learn_contact_code(self, code: str) -> bytes:
        return self._with_node(lambda node: ffi.learn_contact_code(node, code))

    def resolve_address(self, address: bytes) -> bytes:
        return self._with_node(lambda node: ffi.resolve_address(node, address))

    def poll_identity_events(self) -> list[dict]:
        return self._with_node(ffi.poll_identity_events)

    def accept_identity_event(self, event_id: bytes) -> bool:
        return self._with_node(lambda node: ffi.accept_identity_event(node, event_id))

    def on(self, service: str, handler: Optional[Callable] = None):
        """Register a receiver for a hops:// service. Usable as a decorator: @hop.on("svc").

        ``handler(req)`` returns the reply: str, bytes or a JSON value is a 200, None is an empty 204.
        ``handler(req, reply)`` calls ``reply(status, body)``, now or later; its return is ignored.
        Either may be ``async def``. A handler that raises runs 3 times, then the caller gets 500.
        """
        if handler is None:
            def deco(fn):
                self.on(service, fn)
                return fn
            return deco
        entry = (handler, _takes_reply(handler))

        def register(node):
            ffi.subscribe(node, service)
            self._handlers[service] = entry
            if not self._workers_started:
                self._workers_started = True
                for _ in range(self._worker_count):
                    threading.Thread(target=self._work, daemon=True).start()

        self._with_node(register)
        return self

    def request(self, dst, service: str, method: str, args=b"", timeout: float = 15.0) -> HopResponse:
        """Call a service and block for the reply. ``dst`` is a contact code, a base58 address or the
        32 raw bytes. ``args`` is bytes, str or a JSON value.

        Every reply is a ``HopResponse``, whatever its status. No reply in time raises
        ``HopTimeoutError``; an unknown address or a closed endpoint raises before anything is sent.
        """
        request_id = self._send_request(dst, service, method, args)
        return self._await_response(request_id, timeout, f"hops://{service}/{method}")

    def _send_request(self, dst, service: str, method: str, args) -> bytes:
        payload = _encode(args)
        if isinstance(dst, str) and ":" in dst:  # a contact code; base58 has no colon
            address = self.learn_contact_code(dst)
        elif isinstance(dst, bytes) and len(dst) == 32:
            address = dst
        else:
            address = ffi.from_b58(dst)

        # Send + register the waiter atomically so the pump can't deliver the response before _pending
        # knows to route it, and so a concurrent close() cannot free the node mid-send.
        def send_and_register(node):
            request_id = ffi.send_service_request(node, address, service, method, payload)
            self._pending[request_id] = _Waiter()
            return request_id

        return self._with_node(send_and_register)

    def _await_response(self, request_id: bytes, timeout: float, what: str) -> HopResponse:
        with self._lock:
            waiter = self._pending[request_id]
        waiter.done.wait(timeout)
        with self._lock:
            del self._pending[request_id]
            if waiter.response is not None:
                return waiter.response
            if self._closed:
                raise RuntimeError("endpoint is closed")
            self._discard_reply(request_id, waiter.expires_ms)
        raise HopTimeoutError(f"{what} timed out after {timeout}s", request_id)

    def _discard_reply(self, request_id: bytes, expires_ms: int) -> None:
        """Note an id whose queued reply is to be dropped, forgetting those core has given up on.
        The caller holds ``_lock``."""
        now = _now_ms()
        for stale in [r for r, at in self._discard.items() if at <= now]:
            del self._discard[stale]
        self._discard[request_id] = expires_ms

    def _route_response(self, request_id: bytes, status: int, body: bytes) -> None:
        """Every response passes through here. A waiter gets it, or it is one to drop (see
        ``_discard``), forgotten only once the node has accepted it. Any other id stays queued."""

        def accept() -> bool:
            return bool(self._try_with_node(lambda n: ffi.accept_service_response(n, request_id)))

        with self._lock:
            waiter = self._pending.get(request_id)
            if waiter is not None:
                if not waiter.done.is_set():
                    waiter.response = HopResponse(status, body, request_id)
                    if not accept():
                        self._discard_reply(request_id, waiter.expires_ms)  # still queued
                    waiter.done.set()
            elif request_id in self._discard and accept():
                del self._discard[request_id]

    def accept_service_response(self, request_id: bytes) -> bool:
        """Durably accept a response after local processing has completed."""
        return bool(self._with_node(lambda n: ffi.accept_service_response(n, request_id)))

    def sign_reach(self, endpoint: str, ttl_secs: int = 3600) -> bytes:
        """Sign a self-certifying reachability record for this endpoint's address bound to `endpoint`."""
        return self._with_node(lambda n: ffi.sign_reach(n, endpoint, ttl_secs))

    def attach(self, host, port, ssl_context, public_url, ttl_secs=3600):
        """Wire this endpoint into a threaded HTTPS server IN ONE CALL: the WSS bearer at /_hop and the
        /.well-known/hop discovery responder. Returns the listen socket. `public_url` is where senders
        reach it, e.g. "wss://myaddress.com/_hop". (Python has no standard existing-server object, so
        attach starts the server; run it on 443 or behind a reverse proxy.)"""
        self._ensure_open()
        from .wss_bearer import serve

        return serve(self, host, port, ssl_context, public_url, ttl_secs)

    def dial_by_name(self, base_url, insecure_tls: bool = False):
        """Resolve a base HTTPS URL to a verified endpoint, dial its WSS, and return the reachable
        address (then use request()). Set insecure_tls only for a dev/self-signed cert."""
        self._ensure_open()
        from .discovery import _ssl_context, resolve
        from .wss_bearer import dial

        info = resolve(base_url, insecure_tls=insecure_tls)
        address = ffi.to_b58(self.learn_contact_code(info["contact_code"])) if info["contact_code"] else info["address"]
        dial(self, info["wss_url"], _ssl_context(insecure_tls))
        return address

    def accept_service_request(self, request_id: bytes) -> bool:
        """Durably accept a service request by its 32-byte request id."""
        return bool(self._with_node(lambda n: ffi.accept_service_request(n, request_id)))

    def reject_service_request(self, request_id: bytes) -> bool:
        """Reject a service request without ACK so it can be retried."""
        return bool(self._with_node(lambda n: ffi.reject_service_request(n, request_id)))

    @property
    def is_persistent(self) -> bool:
        """True if this endpoint is backed by persistent storage."""
        return bool(self._with_node(ffi.node_is_persistent))

    @property
    def is_encrypted(self) -> bool:
        """True if this endpoint's persistent store is encrypted at rest (SQLCipher)."""
        return bool(self._with_node(ffi.node_is_encrypted))

    def cluster_mark_done(self, from_addr: bytes, request_id: bytes) -> None:
        """Mark a request as done in the cluster dedup table."""
        self._with_node(lambda n: ffi.cluster_mark_done(n, from_addr, request_id))

    def cluster_would_drop(self, from_addr: bytes, request_id: bytes) -> bool:
        """Check if a request would be dropped by the cluster dedup table."""
        return bool(self._with_node(lambda n: ffi.cluster_would_drop(n, from_addr, request_id)))

    # ---- bearer seam (used by tcp_bearer) ----
    def _register_link(self, link: int, role: str, send_fn: Callable[[bytes], None]) -> None:
        def register(node):
            self._links[link] = send_fn
            ffi.connected(node, link, role == "dialer")

        self._try_with_node(register)

    def _deliver(self, link: int, data: bytes) -> None:
        self._try_with_node(lambda n: ffi.received(n, link, data))

    def _link_down(self, link: int) -> None:
        def disconnect(node):
            self._links.pop(link, None)
            ffi.disconnected(node, link)

        self._try_with_node(disconnect)

    def _pump_loop(self, dt: float) -> None:
        while not self._closed:
            try:
                self._pump()
            except Exception:  # never let the pump thread die silently
                import traceback

                traceback.print_exc()
            time.sleep(dt)

    def _pump(self) -> None:
        # Collect under the lock (fast native calls); run bearer sends OUTSIDE it, and handlers on the
        # worker threads, so a slow handler never blocks the pump, close() or another link.
        def tick_and_drain(node):
            ffi.tick(node, _now_ms())
            return ffi.drain_outgoing(node)

        outgoing = self._try_with_node(tick_and_drain)
        if outgoing is None:
            return
        for link, data in outgoing:
            fn = self._links.get(link)
            if fn:
                fn(data)
        # One lock over the poll and the dispatch: a worker settles under the same lock, so a request
        # it just finished cannot be handed out again from a stale snapshot.
        with self._lock:
            reqs = self._try_with_node(ffi.take_service_requests)
            if reqs is None:
                return
            self._dispatch(reqs)
        resps = self._try_with_node(ffi.take_service_responses)
        if resps is None:
            return
        for _frm, for_id, status, body in resps:
            self._route_response(for_id, status, body)

    def _dispatch(self, reqs) -> None:
        now = time.monotonic()
        for frm, rid, service, method, args in reqs:
            if rid in self._running:
                continue
            entry = self._handlers.get(service)
            if entry is None:
                if self._handlers and now - self._unmatched.setdefault(rid, now) >= _UNKNOWN_SERVICE_AFTER:
                    del self._unmatched[rid]
                    self._answer(frm, rid, 404, _NO_SERVICE)
                continue
            self._unmatched.pop(rid, None)
            failure = self._failures.get(rid)
            if failure and now < failure[1]:
                continue
            self._running.add(rid)
            req = HopRequest(ffi.to_b58(frm), frm, service, method, args, rid)
            # One reply per request, so a callback kept from a failed attempt cannot send a second.
            reply = failure[2] if failure else _Reply(self, frm, rid)
            self._jobs.put((entry, req, reply))
        if self._unmatched or self._failures:  # forget requests the node no longer holds
            queued = {r[1] for r in reqs}
            for seen in (self._unmatched, self._failures):
                for rid in [r for r in seen if r not in queued]:
                    del seen[rid]

    def _answer(self, frm: bytes, request_id: bytes, status: int, body: bytes) -> None:
        """Reply on the endpoint's own behalf, then drop the request whether or not the send worked."""
        try:
            self._try_with_node(lambda n: ffi.send_service_response(n, frm, request_id, status, body))
        except Exception:
            _log.exception("hop: could not send the %d reply", status)
        self._try_with_node(lambda n: ffi.accept_service_request(n, request_id))

    def _work(self) -> None:
        while (job := self._jobs.get()) is not None:
            if not self._closed:
                self._run(*job)

    def _run(self, entry: tuple[Callable, bool], req: HopRequest, reply: "_Reply") -> None:
        handler, takes_reply = entry
        failed = False
        try:
            result = handler(req, reply) if takes_reply else handler(req)
            if inspect.iscoroutine(result):
                result = asyncio.run(result)
            if not takes_reply:
                reply(204 if result is None else 200, result)
        except BaseException:  # a SystemExit must not kill the worker and strand every later request
            failed = True
            if not self._closed:
                _log.exception("hop: the handler for %s/%s failed", req.service, req.method)

        rid = req.request_id
        with self._lock:
            if failed and not reply.sent:
                attempts = (self._failures[rid][0] if rid in self._failures else 0) + 1
                if attempts < _ATTEMPTS:
                    delay = _LAST_ATTEMPT_DELAY if attempts == _ATTEMPTS - 1 else 0.0
                    self._failures[rid] = (attempts, time.monotonic() + delay, reply)
                else:
                    self._failures.pop(rid, None)
                    reply.sent = True
                    self._answer(req.from_bytes, rid, 500, _FAILED)
            else:
                self._failures.pop(rid, None)
                self._try_with_node(lambda n: ffi.accept_service_request(n, rid))
            self._running.discard(rid)

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            reentrant = self._native_calls > 0
            closers, self._closers = self._closers, []
            # Wake in-flight request() waiters so they fail fast instead of blocking their full timeout.
            for waiter in self._pending.values():
                waiter.done.set()
        # One sentinel per worker. A handler still running finishes on its own: its reply raises
        # "endpoint is closed" and never touches the freed node.
        if self._workers_started:
            for _ in range(self._worker_count):
                self._jobs.put(None)
        for c in closers:  # unblock bearer accept/recv threads so they exit
            try:
                c()
            except Exception:
                pass
        if not reentrant and threading.current_thread() is not self._thread:
            self._thread.join(timeout=1.0)
        # An ordinary close acquired the ownership lock after all in-flight calls. A close invoked by a
        # synchronous native callback cannot wait for itself, so _call_node_locked frees on unwind.
        with self._lock:
            if self._native_calls == 0:
                self._free_node_locked()


class _Reply:
    """The handler's ``reply``. The first call wins; a second raises and sends nothing."""

    def __init__(self, endpoint, to: bytes, for_request_id: bytes):
        self._ep, self._to, self._for = endpoint, to, for_request_id
        self.sent = False

    def __call__(self, status: int, body=b"") -> bool:
        """``body`` is bytes, str or a JSON value. False means libhop refused it and sent 500."""
        try:
            data = _encode(body)
        except Exception:
            self._send(500, _FAILED)  # no retry can encode it
            raise
        return self._send(status, data)

    def _send(self, status: int, data: bytes) -> bool:
        ep = self._ep
        with ep._lock:
            if self.sent:
                raise RuntimeError("reply already sent")
            ok = bool(ep._with_node(lambda n: ffi.send_service_response(n, self._to, self._for, status, data)))
            self.sent = True
            if not ok:
                _log.error("hop: libhop refused a reply of %d bytes; sending 500", len(data))
                ep._answer(self._to, self._for, 500, _FAILED)
        return ok

# Alias Endpoint to HopEndpoint for standard convention
Endpoint = HopEndpoint
