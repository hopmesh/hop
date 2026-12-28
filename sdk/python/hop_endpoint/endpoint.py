"""HopEndpoint: receive Hop messages in Python with a Flask/FastAPI-shaped surface, over the libhop
C ABI.

    hop = HopEndpoint()
    @hop.on("acme/orders")
    def handle(req, reply):
        # req.from_addr is a cryptographically VERIFIED identity, not a spoofable header
        reply(201, json.dumps({"ok": True}).encode())
    listen(hop, 9944)   # reachable by any device

SEMANTICS: this is not synchronous HTTP. Inbound is a durable store-and-forward consume; a reply is a
new addressed message that may arrive later. The DX is HTTP-shaped; delivery is delay-tolerant. core
is poll-model, so the endpoint runs a pump thread.
"""
from __future__ import annotations

import threading
import time
from dataclasses import dataclass
from typing import Callable, Optional

from . import _ffi as ffi


def _now_ms() -> int:
    return int(time.time() * 1000)


def _to_bytes(v) -> bytes:
    if isinstance(v, bytes):
        return v
    if isinstance(v, str):
        return v.encode()
    raise TypeError("body/args must be bytes or str")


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


@dataclass
class HopResponse:
    status: int
    body: bytes
    request_id: bytes
    _accept: Callable[[], bool]

    def __iter__(self):
        # Keep the established ``status, body = request(...)`` surface while making acceptance explicit.
        yield self.status
        yield self.body
        self.accept()

    def accept(self) -> bool:
        return self._accept()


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
    ):
        ffi.assert_abi()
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
        self._handlers: dict[str, Callable] = {}
        self._links: dict[int, Callable[[bytes], None]] = {}
        self._pending: dict[bytes, tuple[threading.Event, dict]] = {}
        self._closers: list[Callable[[], None]] = []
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
        """Register a receiver for a hops:// service. Usable as a decorator: @hop.on("svc")."""
        if handler is None:
            def deco(fn):
                self.on(service, fn)
                return fn
            return deco
        self._with_node(lambda n: ffi.subscribe(n, service))
        self._handlers[service] = handler
        return self

    def request(self, dst, service: str, method: str, args=b"", timeout: float = 15.0):
        """Call a service on a remote endpoint. Blocks until the response returns (delay-tolerant)."""
        dst_bytes = dst if isinstance(dst, bytes) and len(dst) == 32 else ffi.from_b58(dst)
        ev, holder = threading.Event(), {}
        # Send + register the waiter atomically so the pump can't deliver the response before _pending
        # knows to route it, and so a concurrent close() cannot free the node mid-send.
        def send_and_register(node):
            req_id = ffi.send_service_request(node, dst_bytes, service, method, _to_bytes(args))
            self._pending[req_id] = (ev, holder)
            return req_id

        req_id = self._with_node(send_and_register)
        if not ev.wait(timeout):
            with self._lock:
                self._pending.pop(req_id, None)
            raise TimeoutError(f"hops://{service}/{method} timed out after {timeout}s")
        if holder.get("closed"):
            # close() woke us instead of a response: fail fast rather than KeyError on holder["status"].
            raise RuntimeError("endpoint is closed")
        return HopResponse(
            holder["status"],
            holder["body"],
            req_id,
            lambda: self.accept_service_response(req_id),
        )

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
        # Collect under the lock (fast native calls); run bearer sends + handlers OUTSIDE it, so a slow
        # handler never blocks close() or another link, and a reply re-enters via its own _with_node.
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
        reqs = self._try_with_node(ffi.take_service_requests)
        if reqs is None:
            return
        for frm, rid, service, method, args in reqs:
            handler = self._handlers.get(service)
            if handler:
                req = HopRequest(ffi.to_b58(frm), frm, service, method, args, rid)
                reply = _Reply(self, frm, rid)
                try:
                    handler(req, reply)
                    self._try_with_node(lambda n: ffi.accept_service_request(n, rid))
                except Exception:
                    # handler threw: leave request queued for redelivery
                    pass
        resps = self._try_with_node(ffi.take_service_responses)
        if resps is None:
            return
        for _frm, for_id, status, body in resps:
            with self._lock:
                p = self._pending.pop(for_id, None)
            if p:
                ev, holder = p
                holder["status"], holder["body"] = status, body
                ev.set()

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            reentrant = self._native_calls > 0
            closers, self._closers = self._closers, []
            # Wake in-flight request() waiters so they fail fast instead of blocking their full timeout.
            for ev, holder in self._pending.values():
                holder["closed"] = True
                ev.set()
            self._pending.clear()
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
    def __init__(self, endpoint, to: bytes, for_request_id: bytes):
        self._ep, self._to, self._for = endpoint, to, for_request_id
        self._sent = False

    def __call__(self, status: int, body=b"") -> bool:
        if self._sent:
            raise RuntimeError("reply already sent")
        sent = self._ep._with_node(
            lambda n: ffi.send_service_response(n, self._to, self._for, status, _to_bytes(body))
        )
        self._sent = True
        return bool(sent)

# Alias Endpoint to HopEndpoint for standard convention
Endpoint = HopEndpoint
