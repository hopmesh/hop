/// [HopEndpoint]: receive Hop messages in Dart/Flutter with a Flask/Express-shaped
/// surface, over the `libhop` C ABI. Sibling to the Node/Python/Go/Ruby/Crystal
/// endpoint SDKs; same C-ABI contract, idiomatic Dart surface.
///
/// ```dart
/// import 'package:hop_endpoint/hop_endpoint.dart';
///
/// final hop = HopEndpoint();
/// // req.from is a cryptographically VERIFIED identity, not a spoofable header
/// hop.on('acme/orders', (req) => HopResponse.json(201, {'ok': true}));
/// await listen(hop, 9944); // reachable by any device
/// ```
///
/// SEMANTICS: this is not synchronous HTTP. Inbound is a durable
/// store-and-forward consume; a reply is a new addressed message that may
/// arrive later, even across a restart. The DX is HTTP-shaped; delivery is
/// delay-tolerant. core is poll-model, so the endpoint runs a periodic pump on
/// the isolate's event loop (single-threaded, so no locking: unlike the
/// thread-per-pump SDKs, a Dart bearer's socket I/O is async on the same loop).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'ffi.dart';

/// A handler for an inbound `hops://` service request. What it returns is the
/// reply:
///
/// - a [HopResponse] sets the status and body;
/// - a body on its own ([String], bytes, or anything [jsonEncode] takes) is a
///   200;
/// - `null` (or no return value) is a 204 with an empty body.
///
/// It may be `async`; it runs once per request while in progress, and may call
/// [HopEndpoint.request]. A handler that throws gets 3 attempts (at once, on
/// the next tick, then 1 s later), after which the caller gets a 500. A return
/// value that cannot be encoded is a 500 at once.
typedef HopHandler = dynamic Function(HopRequest req);

/// A request matching no handler for this long is answered 404.
const _unknownServiceAfterMs = 2000;
const _handlerAttempts = 3;

int _nowMs() => DateTime.now().millisecondsSinceEpoch;

String _hex(Uint8List b) {
  final sb = StringBuffer();
  for (final x in b) {
    sb.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// A body on the wire: bytes as they are, a [String] as UTF-8, `null` as empty,
/// anything else as JSON.
Uint8List _encode(Object? v) {
  if (v == null) return Uint8List(0);
  if (v is Uint8List) return v;
  if (v is List<int>) return Uint8List.fromList(v);
  return Uint8List.fromList(utf8.encode(v is String ? v : jsonEncode(v)));
}

/// A verified inbound request. [from] is the ratchet-verified sender identity
/// (base58), not a spoofable header.
class HopRequest {
  HopRequest({
    required this.from,
    required this.fromBytes,
    required this.service,
    required this.method,
    required this.args,
    this.requestId,
  });

  /// The verified sender address, base58 encoded.
  final String from;

  /// The verified sender address, raw 32 bytes.
  final Uint8List fromBytes;
  final String service;
  final String method;
  final Uint8List args;

  /// The 32-byte request id.
  final Uint8List? requestId;

  /// The request body decoded as UTF-8 text.
  String get text => utf8.decode(args);

  /// The request body decoded as JSON.
  dynamic get json => jsonDecode(text);
}

/// A status and a body: what a handler returns, and what
/// [HopEndpoint.request] completes with. The endpoint durably accepts a
/// response on delivery, so a redelivery of the same one is ignored.
class HopResponse {
  /// [body] may be a [String], bytes (`Uint8List` or `List<int>`), `null`, or
  /// anything [jsonEncode] takes.
  HopResponse(this.status, [Object? body]) : body = _encode(body);

  /// [value] as a JSON body. Use this for a JSON string or a JSON array of
  /// integers, which the default constructor sends as text and as raw bytes.
  HopResponse.json(this.status, Object? value)
      : body = Uint8List.fromList(utf8.encode(jsonEncode(value)));

  /// The `uint16` status.
  final int status;

  /// The response body bytes.
  final Uint8List body;

  /// The response body decoded as UTF-8 text.
  String get text => utf8.decode(body);

  /// The response body decoded as JSON.
  dynamic get json => jsonDecode(text);
}

/// No reply to a [HopEndpoint.request] arrived in time. The request is not
/// cancelled: it may still be delivered and handled.
class HopTimeoutException extends TimeoutException {
  HopTimeoutException(this.requestId, super.message, [super.duration]);

  /// The 32-byte id of the unanswered request.
  final Uint8List requestId;
}

/// Where one polled, not yet answered request stands.
class _Inbound {
  final int firstSeenMs = _nowMs();

  /// The handler is running, or has finished for good: do not dispatch again.
  bool running = false;
  int failures = 0;
  int retryAtMs = 0;
}

/// An embeddable Hop endpoint. Construct one, register handlers with [on], make
/// it reachable with a bearer (`listen`, `dial`, `attach`, `dialByName`), and
/// call [request] to reach other endpoints.
class HopEndpoint {
  /// Open an endpoint. Pass a 32-byte [key] to restore a saved identity (else a
  /// fresh identity is generated). [tick] is the pump interval. [cluster] joins
  /// a sibling-replica cluster (a 32-byte secret or a passphrase [String]);
  /// [quorum] sets the failover visibility threshold.
  HopEndpoint({
    Uint8List? key,
    String? dbPath,
    Uint8List? dbKey,
    Uint8List? appSecret,
    Duration tick = const Duration(milliseconds: 50),
    Object? cluster,
    int? quorum,
    void Function(Object error, StackTrace stack)? onError,
    HopFfi? ffi,
  })  : _ffi = ffi ?? _sharedFfi(),
        _onError = onError {
    if (key != null && key.length != 32) {
      throw ArgumentError(
          'identity key must be exactly 32 bytes, got ${key.length}');
    }
    if (dbPath != null) {
      _node = dbKey != null
          ? _ffi.nodeOpenKeyed(dbPath,
              secret: key, appSecret: appSecret, key: dbKey)
          : _ffi.nodeOpen(dbPath, secret: key, appSecret: appSecret);
    } else {
      _node = key != null ? _ffi.nodeWithSecret(key) : _ffi.nodeNew();
    }
    if (cluster != null) this.cluster(cluster);
    if (quorum != null) clusterQuorum(quorum);
    _ffi.tick(_node, _nowMs());
    _ffi.publishPrekey(_node);
    _pump = Timer.periodic(tick, (_) => _runPump());
  }

  static HopFfi? _shared;
  static HopFfi _sharedFfi() => _shared ??= HopFfi.open();

  final HopFfi _ffi;
  final void Function(Object error, StackTrace stack)? _onError;
  late Pointer<Void> _node;
  bool _closed = false;
  Timer? _pump;
  final _handlers = <String, HopHandler>{};
  final _links = <int, void Function(Uint8List)>{};
  final _pending = <String, Completer<HopResponse>>{};

  /// Requests this process gave up waiting for: their late replies are dropped.
  final _timedOut = <String>{};
  final _inbound = <String, _Inbound>{};
  final _closers = <void Function()>[];
  void _ensureOpen() {
    if (_closed) throw StateError('endpoint is closed');
  }

  /// Whether the underlying node is backed by persistent storage.
  bool get isPersistent {
    _ensureOpen();
    return _ffi.nodeIsPersistent(_node);
  }

  /// Whether the underlying node storage is encrypted at rest.
  bool get isEncrypted {
    _ensureOpen();
    return _ffi.nodeIsEncrypted(_node);
  }

  /// Durably accept a service request after application processing completes.
  bool acceptServiceRequest(Uint8List requestId) {
    _ensureOpen();
    _inbound.remove(_hex(requestId));
    return _ffi.acceptServiceRequest(_node, requestId);
  }

  /// Reject a service request without ACK so it remains queued for redelivery.
  bool rejectServiceRequest(Uint8List requestId) {
    _ensureOpen();
    _inbound.remove(_hex(requestId));
    return _ffi.rejectServiceRequest(_node, requestId);
  }

  /// Mark a request handled in the replica cluster.
  void clusterMarkDone(Uint8List from, Uint8List requestId) {
    _ensureOpen();
    _ffi.clusterMarkDone(_node, from, requestId);
  }

  /// Whether a request would be dropped as already handled by a cluster replica.
  bool clusterWouldDrop(Uint8List from, Uint8List requestId) {
    _ensureOpen();
    return _ffi.clusterWouldDrop(_node, from, requestId);
  }

  /// The endpoint's address, base58 encoded. Publish this (or a name that maps
  /// to it); senders reach the endpoint by it.
  String get address {
    _ensureOpen();
    return _ffi.toBase58(_ffi.address(_node));
  }

  /// The endpoint's address as raw 32 bytes.
  Uint8List get addressBytes {
    _ensureOpen();
    return _ffi.address(_node);
  }

  Uint8List get legacyAddressBytes {
    _ensureOpen();
    return _ffi.legacyAddress(_node);
  }

  String get contactCode {
    _ensureOpen();
    return _ffi.contactCode(_node);
  }

  Uint8List learnContactCode(String code) {
    _ensureOpen();
    return _ffi.learnContactCode(_node, code);
  }

  Uint8List resolveAddress(Uint8List address) {
    _ensureOpen();
    return _ffi.resolveAddress(_node, address);
  }

  List<IdentityEvent> pollIdentityEvents() {
    _ensureOpen();
    return _ffi.pollIdentityEvents(_node);
  }

  bool acceptIdentityEvent(Uint8List id) {
    _ensureOpen();
    return _ffi.acceptIdentityEvent(_node, id);
  }

  /// Register a receiver for a `hops://` service. Replaces any prior handler for
  /// the same service.
  HopEndpoint on(String service, HopHandler handler) {
    _ensureOpen();
    _ffi.subscribe(_node, service);
    _handlers[service] = handler;
    return this;
  }

  /// Join a sibling-replica cluster (same identity, no shared datastore) so a
  /// given request is handled once across replicas. Pass a passphrase [String]
  /// (interops with the standalone service's `HOP_CLUSTER_SECRET`) or 32 raw
  /// bytes. Returns this.
  HopEndpoint cluster(Object secretOrPassphrase) {
    _ensureOpen();
    if (secretOrPassphrase is String) {
      _ffi.clusterJoinPassphrase(
          _node, Uint8List.fromList(utf8.encode(secretOrPassphrase)));
    } else if (secretOrPassphrase is Uint8List) {
      if (secretOrPassphrase.length != 32) {
        throw ArgumentError(
            'cluster secret must be 32 bytes or a passphrase String');
      }
      _ffi.clusterJoin(_node, secretOrPassphrase);
    } else {
      throw ArgumentError(
          'cluster secret must be 32 bytes or a passphrase String');
    }
    return this;
  }

  /// Live replica count (self + peers within the membership TTL); 1 if not clustered.
  int get clusterMembers {
    _ensureOpen();
    return _ffi.clusterMembers(_node);
  }

  /// Require at least [minLiveMembers] live cluster members visible before this
  /// replica processes a request (a conservative failover heuristic, not
  /// consensus). 0 or 1 disables the hold. Returns this.
  HopEndpoint clusterQuorum(int minLiveMembers) {
    _ensureOpen();
    _ffi.clusterSetQuorum(_node, minLiveMembers);
    return this;
  }

  /// Call a service on a remote endpoint. Completes with whatever status the
  /// handler replied (a 404 or 500 is a normal response), or with a
  /// [HopTimeoutException] after [timeout].
  ///
  /// [dst] is the endpoint's contact code, its base58 address, or 32 raw bytes.
  /// [args] may be a [String], bytes, or anything [jsonEncode] takes. An
  /// address that cannot be sent to, or a closed endpoint, throws at once.
  Future<HopResponse> request(
    Object dst,
    String service,
    String method, {
    Object? args,
    Duration timeout = const Duration(seconds: 15),
  }) {
    _ensureOpen();
    final id = _ffi.sendServiceRequest(
        _node, _asAddress(dst), service, method, _encode(args));
    return _awaitResponse(id, 'hops://$service/$method', timeout);
  }

  Future<HopResponse> _awaitResponse(
      Uint8List requestId, String what, Duration timeout) {
    final key = _hex(requestId);
    final completer = Completer<HopResponse>();
    _pending[key] = completer;
    return completer.future.timeout(timeout, onTimeout: () {
      _pending.remove(key);
      _timedOut.add(key);
      throw HopTimeoutException(requestId, '$what timed out', timeout);
    });
  }

  /// Every polled response comes through here.
  void _onResponse(Uint8List forId, int status, Uint8List body) {
    final key = _hex(forId);
    final completer = _pending.remove(key);
    // An id we neither await nor gave up on is not ours to discard (say, a
    // request sent before a restart): leave it queued.
    if (completer == null && !_timedOut.remove(key)) return;
    // Durably accept, so a redelivery of this response is dropped.
    _ffi.acceptServiceResponse(_node, forId);
    completer?.complete(HopResponse(status, body));
  }

  Uint8List _asAddress(Object dst) {
    if (dst is Uint8List && dst.length == 32) return dst;
    if (dst is String) {
      // A contact code has a colon ("hop2:..."); base58 has none.
      return dst.contains(':')
          ? _ffi.learnContactCode(_node, dst)
          : _ffi.fromBase58(dst);
    }
    if (dst is List<int> && dst.length == 32) return Uint8List.fromList(dst);
    throw ArgumentError(
        'destination must be a contact code, a base58 address, or 32 bytes');
  }

  /// Sign a self-certifying reachability record for this endpoint's address
  /// bound to [endpoint] (e.g. `wss://myaddress.com/_hop`) for [ttlSecs].
  String addressBase58(Uint8List bytes) => _ffi.toBase58(bytes);

  Uint8List signTlsReach(String endpoint, {int ttlSecs = 3600}) {
    _ensureOpen();
    return _ffi.signReach(_node, endpoint, ttlSecs, tls: true);
  }

  String? tlsReachContactCode(
          Uint8List record, Uint8List address, int nowSecs) =>
      _ffi.tlsReachContactCode(record, address, nowSecs);

  Uint8List signReach(String endpoint, {int ttlSecs = 3600}) {
    _ensureOpen();
    return _ffi.signReach(_node, endpoint, ttlSecs);
  }

  /// Verify a reachability record (self-certifying; checked against the address
  /// it names). Returns the record's fields, or null if the signature is bad or
  /// it has expired. [nowSecs] defaults to the current Unix time; pass 0 to skip
  /// the expiry check. Needs no node state, only the loaded library.
  ReachInfo? verifyReach(Uint8List record, {int? nowSecs}) {
    _ensureOpen();
    return _ffi.verifyReach(
        record, nowSecs ?? DateTime.now().millisecondsSinceEpoch ~/ 1000);
  }

  void _dispatch(Uint8List from, Uint8List requestId, String service,
      String method, Uint8List args, _Inbound state) {
    final now = _nowMs();
    if (state.running || now < state.retryAtMs) return;
    final handler = _handlers[service];
    if (handler == null) {
      // The delay covers handlers registered just after a restart.
      if (_handlers.isNotEmpty &&
          now - state.firstSeenMs >= _unknownServiceAfterMs) {
        _answer(from, requestId, state, HopResponse(404, 'no such service'));
      }
      return;
    }
    state.running = true;
    final request = HopRequest(
      from: _ffi.toBase58(from),
      fromBytes: from,
      service: service,
      method: method,
      args: args,
      requestId: requestId,
    );
    unawaited(_run(handler, request, state));
  }

  Future<void> _run(
      HopHandler handler, HopRequest request, _Inbound state) async {
    HopResponse reply;
    try {
      final result = await handler(request);
      reply = result is HopResponse
          ? result
          : HopResponse(result == null ? 204 : 200, result);
    } on JsonUnsupportedObjectError catch (error, stack) {
      // Running it again would not make the value encodable.
      _reportError(error, stack);
      reply = HopResponse(500, 'the handler failed');
    } catch (error, stack) {
      _reportError(error, stack);
      if (++state.failures < _handlerAttempts) {
        // The request stays queued: the first retry is the next tick.
        if (state.failures > 1) state.retryAtMs = _nowMs() + 1000;
        state.running = false;
        return;
      }
      // Never the exception text: it stays on this side.
      reply = HopResponse(500, 'the handler failed');
    }
    _answer(request.fromBytes, request.requestId!, state, reply);
  }

  /// Send the one reply a request gets; sending it also accepts the request.
  void _answer(
      Uint8List to, Uint8List requestId, _Inbound state, HopResponse reply) {
    if (_closed) return;
    state.running = true;
    var done = _ffi.sendServiceResponse(
        _node, to, requestId, reply.status, reply.body);
    if (!done) {
      // Refused (too large, say). Drop the request: rerunning would not help.
      _reportError(
          StateError('libhop refused the ${reply.status} reply to a request'),
          StackTrace.current);
      done = _ffi.acceptServiceRequest(_node, requestId);
    }
    if (done) _inbound.remove(_hex(requestId));
  }

  // ---- bearer seam (internal; used by tcp_bearer / wss_bearer / connectInProcess) ----

  /// Bearer seam. Register an up link with a send function. Not a stable API.
  void registerLink(int link, String role, void Function(Uint8List) send) {
    if (_closed) return;
    _links[link] = send;
    _ffi.connected(_node, link, role == 'dialer');
  }

  /// Bearer seam. Feed an inbound frame. Not a stable API.
  void deliver(int link, Uint8List data) {
    if (_closed) return;
    _ffi.received(_node, link, data);
  }

  /// Bearer seam. A link dropped. Not a stable API.
  void linkDown(int link) {
    if (_closed) return;
    _links.remove(link);
    _ffi.disconnected(_node, link);
  }

  /// Bearer seam. Record a teardown hook (e.g. a listening socket); [close] runs
  /// it before freeing the node. Fires immediately if already closed.
  void registerCloser(void Function() closer) {
    if (_closed) {
      closer();
      return;
    }
    _closers.add(closer);
  }

  void _reportError(Object error, StackTrace stack) {
    final handler = _onError;
    if (handler != null) {
      try {
        handler(error, stack);
      } catch (_) {}
      return;
    }
    // Default: report and keep running (the pump must not die), like the other
    // SDKs' pumps. Pass an `onError` callback to route this elsewhere.
    stderr.writeln('HopEndpoint error: $error\n$stack');
  }

  void _runPump() {
    // Never let a throwing handler (or a transient native error) kill the pump
    // timer; the endpoint must keep draining. Mirrors the other SDKs' pumps.
    try {
      _pumpOnce();
    } catch (error, stack) {
      _reportError(error, stack);
    }
  }

  void _pumpOnce() {
    if (_closed) return;
    _ffi.tick(_node, _nowMs());
    for (final (link, data) in _ffi.drainOutgoing(_node)) {
      _links[link]?.call(data);
      if (_closed) return;
    }
    final queued = <String>{};
    for (final (from, rid, service, method, args)
        in _ffi.takeServiceRequests(_node)) {
      final key = _hex(rid);
      queued.add(key);
      final state = _inbound.putIfAbsent(key, _Inbound.new);
      _dispatch(from, rid, service, method, args, state);
      if (_closed) return;
    }
    // Forget requests that left the queue some other way (a sibling replica
    // handled it, it expired). A running handler keeps its entry.
    _inbound
        .removeWhere((key, state) => !state.running && !queued.contains(key));
    for (final (_, forId, status, body) in _ffi.takeServiceResponses(_node)) {
      _onResponse(forId, status, body);
      if (_closed) return;
    }
  }

  /// Tear the endpoint down: stop the pump, close bearer sockets, fail any
  /// in-flight [request] callers, and free the node. Idempotent.
  void close() {
    if (_closed) return;
    _closed = true;
    _pump?.cancel();
    _pump = null;
    final closers = List<void Function()>.of(_closers);
    _inbound.clear();
    _timedOut.clear();
    _closers.clear();
    for (final c in closers) {
      try {
        c();
      } catch (_) {}
    }
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('endpoint is closed'));
      }
    }
    _pending.clear();
    _ffi.nodeFree(_node);
    _node = nullptr;
  }
}

/// Wire two endpoints directly (in-process bearer). Proves the ergonomics end
/// to end without sockets; use `listen`/`dial` for a real, reachable endpoint.
void connectInProcess(HopEndpoint a, HopEndpoint b,
    {int la = 11, int lb = 22}) {
  a.registerLink(la, 'dialer', (buf) => b.deliver(lb, buf));
  b.registerLink(lb, 'acceptor', (buf) => a.deliver(la, buf));
}
