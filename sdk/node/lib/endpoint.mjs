// HopEndpoint: receive Hop messages in your Node app with an Express/Fastify-shaped surface, over
// the libhop C ABI. `hop.on(service, handler)` registers a receiver; the handler returns the reply,
// or takes (req, reply) and calls reply(status, body), which seals a hops:// response back to the
// authenticated sender.
//
// SEMANTICS (read this): this is NOT synchronous HTTP. Inbound is a durable, store-and-forward
// consume; a reply is a new addressed message that may arrive later. The DX looks like HTTP; the
// delivery is delay-tolerant and offline-safe. core is poll-model, so the endpoint runs a pump loop.
import { EventEmitter } from 'node:events'
import https from 'node:https'
import { hop, addr, bytes, b58, fromB58, signReach, signTlsReach, assertAbi, require32 } from './ffi.mjs'
import { serveWss, dialWss } from './wss-bearer.mjs'
import { wellKnownBody, resolve as resolveWellKnown, WELL_KNOWN_PATH } from './discovery.mjs'

// A minimal fetch-shaped GET that accepts a self-signed cert, for dev only (dialByName insecureTLS).
// Production uses the global fetch with real WebPKI validation.
function insecureFetch(url) {
  return new Promise((resolve, reject) => {
    https
      .get(url, { rejectUnauthorized: false }, (res) => {
        let data = ''
        res.on('data', (c) => (data += c))
        res.on('end', () =>
          resolve({
            ok: res.statusCode >= 200 && res.statusCode < 300,
            status: res.statusCode,
            json: async () => JSON.parse(data),
          }),
        )
      })
      .on('error', reject)
  })
}

const DIALER = 0
const ACCEPTOR = 1

// `on` registers these as event listeners; every other string names a service.
const EVENTS = new Set(['error', 'message', 'unhandled'])
const EMPTY = Buffer.alloc(0)
const MAX_ATTEMPTS = 3 // at once, next tick, then RETRY_DELAY_MS later
const RETRY_DELAY_MS = 1000
const NOT_FOUND_AFTER_MS = 2000 // covers handlers registered just after a restart
// A response can only arrive while core holds the request: up to 24 h waiting for the peer's key,
// then 24 h on the wire.
const RESPONSE_POSSIBLE_MS = 48 * 60 * 60 * 1000
const FAILED = Buffer.from('the handler failed')
const NOT_FOUND = Buffer.from('no such service')

// Bytes and strings go as they are; anything else goes as JSON, and throws if it has no JSON form.
function toBuf(v) {
  if (Buffer.isBuffer(v)) return v
  if (typeof v === 'string') return Buffer.from(v)
  if (v instanceof Uint8Array) return Buffer.from(v.buffer, v.byteOffset, v.byteLength)
  const json = JSON.stringify(v)
  if (json === undefined) throw new TypeError(`cannot encode a ${typeof v} as a body`)
  return Buffer.from(json)
}

// No response arrived in time. The request is not cancelled: `requestId` (32 bytes) still names it.
export class HopTimeoutError extends Error {
  constructor(message, requestId) {
    super(message)
    this.name = 'HopTimeoutError'
    this.requestId = requestId
  }
}

function addrToBytes(a) {
  if (Buffer.isBuffer(a) || a instanceof Uint8Array) return require32(a, 'address')
  if (typeof a === 'string') return fromB58(a) // a base58 address (e.g. resolved from HNS)
  if (a && a._raw) return require32(a._raw, 'address') // a req.from
  throw new TypeError('address must be a base58 string, a 32-byte Buffer, or a req.from')
}

export class HopEndpoint extends EventEmitter {
  #node
  #handlers = new Map() // service -> handler(req, reply)
  #links = new Map() // linkId -> sendFn(buf)
  #pending = new Map() // reqId(hex) -> {resolve, reject, timer}
  #finished = new Map() // reqId(hex) delivered or timed out -> until when its response is accepted and dropped
  #requests = new Map() // reqId(hex) -> what this process has done with a still-queued inbound request
  #announced = new Set() // inbox id(hex) already emitted as 'message' and not yet accepted
  #timer = null
  #closed = false
  #activeNative = 0
  #closers = [] // bearer teardown hooks (server/sockets), run by close() before freeing the node

  // opts: { key?: 32-byte Buffer secret, dbPath?, dbKey?, appSecret?, name?, tickMs=50,
  //         cluster?: string passphrase | 32-byte Buffer secret, quorum?: min live members (CP) }
  constructor(opts = {}) {
    super({ captureRejections: true }) // an async listener that rejects is reported, not fatal
    assertAbi()
    const { key, dbPath, dbKey, appSecret, name, tickMs = 50, cluster, quorum } = opts
    if (key != null) require32(key, 'identity key')
    if (appSecret != null) require32(appSecret, 'app secret')
    if (dbKey != null) require32(dbKey, 'database key')
    if (dbPath) {
      if (dbKey) {
        this.#node = hop.node_open_keyed(
          dbPath,
          key ?? null,
          key ? key.length : 0,
          appSecret ?? null,
          appSecret ? appSecret.length : 0,
          dbKey,
          dbKey.length,
        )
      } else {
        this.#node = hop.node_open(
          dbPath,
          key ?? null,
          key ? key.length : 0,
          appSecret ?? null,
          appSecret ? appSecret.length : 0,
        )
      }
    } else if (key) {
      this.#node = hop.node_with_secret(key, key.length)
    } else {
      this.#node = hop.node_new()
    }
    if (!this.#node) throw new Error('hop_node_open returned NULL')
    if (name) this.#native((node) => hop.node_set_name(node, name))
    // Cluster with sibling replicas (same identity, no shared datastore): dedup then applies
    // transparently to poll_service_requests. A string is a passphrase (derived the same way as the
    // standalone service's HOP_CLUSTER_SECRET, so they interop); a 32-byte Buffer is a raw secret.
    if (cluster != null) this.cluster(cluster)
    if (quorum != null) this.clusterQuorum(quorum)
    this.#native((node) => hop.node_tick(node, BigInt(Date.now())))
    this.#native((node) => hop.publish_prekey(node)) // so senders can seal forward-secret messages to us
    this.tickMs = tickMs
    // A running endpoint keeps the loop alive (like a server). Call close() to stop it.
    this.#timer = setInterval(() => this.#pump(), tickMs)
  }

  get address() {
    const o = Buffer.alloc(32)
    this.#native((node) => hop.node_address(node, o))
    return b58(o)
  }
  get addressBytes() {
    const o = Buffer.alloc(32)
    this.#native((node) => hop.node_address(node, o))
    return o
  }

  get legacyAddressBytes() {
    const out = Buffer.alloc(32)
    if (!this.#native((node) => hop.node_legacy_address(node, out))) throw new Error('legacy address unavailable')
    return out
  }

  get contactCode() {
    return this.#native((node) => {
      const size = Number(hop.node_contact_code(node, null, 0))
      if (!size) throw new Error('contact code unavailable')
      const out = Buffer.alloc(size)
      if (Number(hop.node_contact_code(node, out, size)) !== size) throw new Error('contact code unavailable')
      return out.subarray(0, size - 1).toString('utf8')
    })
  }

  learnContactCode(code) {
    const out = Buffer.alloc(32)
    if (!this.#native((node) => hop.learn_contact_code(node, code, out))) throw new Error('invalid contact code')
    return out
  }

  resolveAddress(address) {
    const out = Buffer.alloc(32)
    if (!this.#native((node) => hop.node_resolve_address(node, require32(address, 'address'), out))) {
      const error = new Error('unknown v2 identity')
      error.name = 'UnknownIdentity'
      throw error
    }
    return out
  }

  pollIdentityEvents() {
    return this.#native((node) => {
      const events = []
      const ok = hop.poll_identity_events(node, (_ctx, id, kind, routing, oldAddress, newAddress, expected, received, requestId) => {
        const optional = (pointer) => pointer == null ? null : addr(pointer)
        events.push({ id: addr(id), kind, routingKey: addr(routing), oldAddress: optional(oldAddress),
          newAddress: optional(newAddress), expected: optional(expected), received: optional(received), requestId: optional(requestId) })
      }, null)
      if (!ok) throw new Error('identity event polling failed')
      return events
    })
  }

  acceptIdentityEvent(id) {
    return this.#native((node) => hop.accept_identity_event(node, require32(id, 'event id')))
  }

  get isPersistent() {
    return this.#native((node) => hop.node_is_persistent(node)) ?? false
  }

  get isEncrypted() {
    return this.#native((node) => hop.node_is_encrypted(node)) ?? false
  }

  clusterMarkDone(from, requestId) {
    return this.#native((node) => hop.cluster_mark_done(node, from, requestId))
  }

  clusterWouldDrop(from, requestId) {
    return this.#native((node) => hop.cluster_would_drop(node, from, requestId)) ?? false
  }

  // Join the endpoint cluster so sibling replicas (same identity, no shared datastore) each handle a
  // given request once. Pass a string passphrase (interops with the standalone service's
  // HOP_CLUSTER_SECRET) or a 32-byte Buffer secret. Dedup then applies transparently to inbound
  // requests. Also settable via the `cluster` constructor option. Returns this.
  cluster(secretOrPassphrase) {
    if (typeof secretOrPassphrase === 'string') {
      const buf = Buffer.from(secretOrPassphrase, 'utf8')
      this.#native((node) => hop.cluster_join_passphrase(node, buf, buf.length))
    } else {
      const b = Buffer.isBuffer(secretOrPassphrase)
        ? secretOrPassphrase
        : Buffer.from(secretOrPassphrase)
      // ADV18-06: hop_cluster_join reads a fixed 32 bytes from the secret with no length param.
      if (b.length !== 32) throw new Error('cluster secret must be a 32-byte Buffer or a string passphrase')
      this.#native((node) => hop.cluster_join(node, b))
    }
    return this
  }

  // Live replica count (self + peers within the membership TTL); 1 if not clustered.
  get clusterMembers() {
    return this.#native((node) => hop.cluster_members(node))
  }

  // Require at least `min` live cluster members visible before this replica will process a request
  // using a TTL-based visibility threshold. This is a conservative failover heuristic, not consensus
  // or an at-most-once guarantee. 0 or 1 disables it. Returns this.
  clusterQuorum(min) {
    this.#native((node) => hop.cluster_set_quorum(node, min >>> 0))
    return this
  }

  // ---- §19 relay pool ------------------------------------------------------------------------
  //
  // PLAT-003: these four are the calls the v4 -> v5 ABI bump this SDK pins was taken for. No C-ABI
  // wrapper bound them, so a host built on the published SDKs had no way to reach the pool and
  // retried one fixed relay URL forever, the exact failure §19 exists to remove.

  // Offer a relay endpoint to the pool. `configured` marks an operator/user choice, which a gossiped
  // endpoint can never demote. Returns true if the endpoint is now pooled.
  relayAdd(url, configured = true) {
    return this.#native((node) => hop.relay_add(node, url, !!configured))
  }

  // The relay to dial right now, or null when there is nothing dialable. null with a non-zero
  // `relayPool().total` is the degraded "every candidate is backed off" state (wait and retry, the
  // endpoint is not offline); null with a zero total is an empty pool.
  relayNext() {
    return this.#native((node) => {
      // 2 KiB is far past any real endpoint URL. The C call writes nothing and returns 0 if a URL
      // would not fit, which surfaces here as "nothing to dial".
      const out = Buffer.alloc(2048)
      const n = hop.relay_next(node, out, out.length)
      return n === 0 ? null : out.toString('utf8', 0, n)
    })
  }

  // Report a dial outcome so the pool can score the endpoint. A success clears its failure history;
  // failures back it off exponentially and always eventually recover. Returns this.
  relayReport(url, ok) {
    this.#native((node) => hop.relay_report(node, url, !!ok))
    return this
  }

  // Pooled endpoint counts: { total } known and { available } dialable right now.
  relayPool() {
    return this.#native((node) => {
      const available = [0]
      const total = hop.relay_pool_size(node, available)
      return { total, available: available[0] }
    })
  }

  // Register a receiver for a hops:// service (the endpoint's "route"), or a listener for the
  // 'error', 'message' and 'unhandled' events.
  //
  // handler(req) returns the reply: a body alone is status 200, nothing is 204.
  // handler(req, reply) calls reply(status, body), now or later; its return value is ignored.
  // A handler that throws is tried 3 times, then the caller gets 500.
  on(service, handler) {
    if (typeof service !== 'string' || typeof handler !== 'function' || EVENTS.has(service)) {
      return super.on(service, handler)
    }
    this.#handlers.set(service, handler)
    this.#native((node) => hop.subscribe(node, service))
    return this
  }

  // Client side: call a service on a remote endpoint, named by contact code, base58 address or raw
  // address. Resolves with { status, body, text, json() } when the response returns, whatever its
  // status. Rejects with HopTimeoutError after `timeoutMs`, and at once if nothing could be sent.
  async request(dst, service, method, args = EMPTY, { timeoutMs = 15000 } = {}) {
    const requestId = this.#sendRequest(this.#destination(dst), service, method, toBuf(args))
    return this.#awaitResponse(requestId, timeoutMs, `hops://${service}/${method}`)
  }

  // Send a one-way message. Returns its 32-byte id. Delivery is store-and-forward; there is no
  // response, and a reply from the other side is a new message.
  send(to, body, { contentType } = {}) {
    const dst = this.#destination(to)
    const b = toBuf(body)
    const type =
      contentType ??
      (typeof body === 'string' ? 'text/plain' : body instanceof Uint8Array ? 'application/octet-stream' : 'application/json')
    const id = Buffer.alloc(32)
    if (!this.#native((node) => hop.send_message(node, dst, type, b, b.length, false, id))) {
      throw new Error('hop_send_message failed: unknown address or message too large')
    }
    return id
  }

  #destination(dst) {
    // Only a contact code has a colon; base58 has none.
    if (typeof dst === 'string' && dst.includes(':')) return this.learnContactCode(dst)
    // ADV18-06: the send calls read a fixed 32 bytes from dst.
    return require32(addrToBytes(dst), 'dst')
  }

  #sendRequest(dst, service, method, args) {
    const requestId = Buffer.alloc(32)
    const ok = this.#native((node) =>
      hop.send_service_request(node, dst, service, method, args, args.length, requestId),
    )
    if (!ok) throw new Error('hop_send_service_request failed: unknown address or request too large')
    return requestId
  }

  #awaitResponse(requestId, timeoutMs, what) {
    const key = requestId.toString('hex')
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(key)
        this.#finish(key)
        reject(new HopTimeoutError(`${what} timed out after ${timeoutMs}ms`, requestId))
      }, timeoutMs)
      timer.unref()
      this.#pending.set(key, { resolve, reject, timer })
    })
  }

  #finish(key) {
    this.#finished.set(key, performance.now() + RESPONSE_POSSIBLE_MS)
  }

  // Every response comes through here. True means it is to be accepted (removed) once the poll
  // returns; an id this process never waited on stays queued.
  #onResponse(key, read) {
    const waiter = this.#pending.get(key)
    if (waiter) {
      clearTimeout(waiter.timer)
      this.#pending.delete(key)
      this.#finish(key)
      waiter.resolve(read())
    }
    return this.#finished.has(key)
  }

  // Sign a self-certifying reachability record for this endpoint's address bound to `endpoint`
  // (e.g. "wss://myaddress.com/_hop"). Returns the record bytes (Buffer).
  signReach(endpoint, ttlSecs = 3600) {
    return this.#native((node) => signReach(node, endpoint, ttlSecs))
  }

  signTlsReach(endpoint, ttlSecs = 3600) {
    return this.#native((node) => signTlsReach(node, endpoint, ttlSecs))
  }

  // Wire this endpoint into an existing http/https server IN ONE CALL: the WSS bearer at `path` and
  // the /.well-known/hop discovery responder. Pass `publicUrl` (e.g. "wss://myaddress.com/_hop"), the
  // address senders will reach. On a Hop-dedicated server this also answers the well-known request;
  // to mount the well-known through an app router instead, pass serveWellKnown:false and use
  // wellKnownHandler().
  attach(server, { publicUrl, path = '/_hop', ttlSecs = 3600, serveWellKnown = true } = {}) {
    if (!publicUrl) throw new Error('attach requires { publicUrl } (e.g. "wss://myaddress.com/_hop")')
    serveWss(this, server, { path })
    if (serveWellKnown) {
      const handler = this.wellKnownHandler(publicUrl, ttlSecs)
      server.on('request', (req, res) => {
        let pathname
        try {
          pathname = new URL(req.url, 'http://x').pathname
        } catch {
          pathname = req.url
        }
        if (pathname === WELL_KNOWN_PATH) handler(req, res)
      })
    }
    return this
  }

  // A framework-agnostic request handler for GET /.well-known/hop (mount in Express/Fastify/etc.).
  wellKnownHandler(publicUrl, ttlSecs = 3600) {
    return (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(wellKnownBody(this, publicUrl, ttlSecs))
    }
  }

  // Resolve a base HTTPS URL to a verified endpoint, dial its WSS, and return the reachable address.
  // The caller then request(address, ...). Pass insecureTLS:true only for a dev/self-signed cert.
  async dialByName(baseUrl, { insecureTLS = false } = {}) {
    const fetchImpl = insecureTLS ? insecureFetch : undefined
    const { address, wssUrl, contactCode } = await resolveWellKnown(baseUrl, { fetch: fetchImpl })
    const destination = contactCode ? b58(this.learnContactCode(contactCode)) : address
    dialWss(this, wssUrl, { rejectUnauthorized: !insecureTLS })
    return destination
  }

  // ---- bearer seam: a bearer registers a link + a send function, and feeds inbound frames ----
  // A bearer registers teardown hooks here so close() can shut its sockets. If already closed, the hook
  // fires immediately.
  _registerCloser(fn) {
    if (this.#closed) {
      fn()
      return
    }
    this.#closers.push(fn)
  }
  _registerLink(linkId, role, sendFn) {
    if (this.#closed) return
    this.#links.set(linkId, sendFn)
    this.#native((node) => hop.link_up(node, BigInt(linkId), role))
  }
  _deliver(linkId, buf) {
    if (this.#closed) return // a bearer event after close() must not touch the freed/null node
    this.#native((node) => hop.bytes_received(node, BigInt(linkId), buf, buf.length))
  }
  _linkDown(linkId) {
    if (this.#closed) return
    this.#links.delete(linkId)
    this.#native((node) => hop.link_down(node, BigInt(linkId)))
  }

  // Durably accept one stable inbox id after the application has finished its own async persistence.
  // An unaccepted message is emitted once per process, and again after a restart.
  // A 64-character hex string or an exact 32-byte Buffer is accepted; every other shape is rejected.
  acceptInbox(id) {
    let idBytes
    if (Buffer.isBuffer(id) || id instanceof Uint8Array) idBytes = Buffer.from(id)
    else if (typeof id === 'string' && /^[0-9a-fA-F]{64}$/.test(id)) idBytes = Buffer.from(id, 'hex')
    else throw new TypeError('inbox id must be a 64-character hex string or a 32-byte Buffer')
    if (idBytes.length !== 32) throw new RangeError(`inbox id must be exactly 32 bytes, got ${idBytes.length}`)
    if (this.#closed) return false
    const accepted = this.#native((node) => hop.accept_inbox(node, idBytes))
    if (accepted) this.#announced.delete(idBytes.toString('hex'))
    return accepted
  }

  // Durably accept a service response after the caller has completed any asynchronous local work.
  acceptServiceResponse(requestId) {
    const id = Buffer.from(require32(requestId, 'request id'))
    if (this.#closed) return false
    return this.#native((node) => hop.accept_service_response(node, id))
  }

  // Durably accept a service request after the application has completed processing.
  acceptServiceRequest(requestId) {
    const id = Buffer.from(require32(requestId, 'request id'))
    if (this.#closed) return false
    return this.#native((node) => hop.accept_service_request(node, id))
  }

  // Reject a service request without ACK so it remains queued for redelivery.
  rejectServiceRequest(requestId) {
    const id = Buffer.from(require32(requestId, 'request id'))
    if (this.#closed) return false
    return this.#native((node) => hop.reject_service_request(node, id))
  }

  // Emit one already-decoded durable inbox item without accepting it. The optional callback is the
  // deterministic test seam for proving that only message.accept() crosses the acceptance boundary.
  _emitInbox(message, acceptInbox = (id) => this.acceptInbox(id)) {
    const idBytes = Buffer.from(message.idBytes)
    const fromBytes = Buffer.from(message.fromBytes)
    const acceptId = Buffer.from(idBytes)
    this.emit('message', {
      id: idBytes.toString('hex'),
      idBytes,
      from: message.from,
      fromBytes,
      contentType: message.contentType,
      body: message.body,
      hops: message.hops,
      createdAt: message.createdAt,
      accept: () => acceptInbox(Buffer.from(acceptId)),
      // A new one-way message to the sender; nothing links it to this one.
      reply: (body, options) => this.send(fromBytes, body, options),
    })
    return false
  }

  #pump() {
    if (this.#closed) return
    this.#native((node) => hop.node_tick(node, BigInt(Date.now())))
    // route outbound frames to the owning bearer
    this.#native((node) => hop.drain_outgoing(
      node,
      (_ctx, link, ptr, len) => {
        if (this.#closed) return
        const send = this.#links.get(Number(link))
        if (send) send(bytes(ptr, Number(len)))
      },
      null,
    ))
    if (this.#closed) return
    // inbound service requests -> handlers. An unaccepted request comes back on every poll, so each
    // sink only copies what it will act on, and the acting happens after the poll returns.
    const now = Date.now()
    const requests = []
    this.#native((node) => hop.poll_service_requests(node, (_ctx, from, rid, service, method, argPtr, argLen) => {
      if (this.#closed) return false
      const requestId = addr(rid)
      const key = requestId.toString('hex')
      let state = this.#requests.get(key)
      // Once offered to the 'unhandled' listener it is that listener's, whatever is registered later.
      if (state?.running || state?.offered || now < state?.retryAt) return false
      const handler = this.#handlers.get(service)
      const unhandled = !handler && this.listenerCount('unhandled') > 0
      if (!handler && !unhandled && this.#handlers.size === 0) return false
      if (!state) {
        state = { attempts: 0, retryAt: 0, running: false, replied: false, released: false, rejected: false, offered: false, unmatchedAt: 0 }
        this.#requests.set(key, state)
      }
      if (!handler && !unhandled) {
        state.unmatchedAt ||= now
        if (now - state.unmatchedAt < NOT_FOUND_AFTER_MS) return false
      }
      const args = handler || unhandled ? bytes(argPtr, Number(argLen)) : EMPTY
      requests.push({ key, state, handler, unhandled, req: new HopRequest(addr(from), requestId, service, method, args) })
      return false
    }, null))
    for (const request of requests) {
      if (this.#closed) return
      this.#dispatch(request)
    }
    if (this.#closed) return
    // inbound service responses -> resolve pending client requests. Acceptance can fail, so the id
    // is forgotten only once it succeeds; until then the response comes back on the next poll.
    const clock = performance.now()
    for (const [key, until] of this.#finished) {
      if (until > clock) break // oldest first
      this.#finished.delete(key)
    }
    const done = []
    this.#native((node) => hop.poll_service_responses(node, (_ctx, from, forId, status, bodyPtr, bodyLen) => {
      if (this.#closed) return false
      const requestId = addr(forId)
      const accept = this.#onResponse(requestId.toString('hex'), () =>
        new HopResponse(status, bytes(bodyPtr, Number(bodyLen)), addr(from)),
      )
      if (accept) done.push(requestId)
      return false
    }, null))
    for (const requestId of done) {
      if (this.#closed) return
      if (this.acceptServiceResponse(requestId)) this.#finished.delete(requestId.toString('hex'))
    }
    if (this.#closed) return
    // plain untraceable messages -> 'message' events
    const messages = []
    this.#native((node) => hop.poll_inbox(node, (_ctx, inboxId, from, ctype, bodyPtr, bodyLen, hops, created) => {
      if (this.#closed || this.listenerCount('message') === 0) return false
      const idBytes = addr(inboxId)
      const key = idBytes.toString('hex')
      if (this.#announced.has(key)) return false
      this.#announced.add(key)
      const fromBytes = addr(from)
      messages.push({
        idBytes,
        from: b58(fromBytes),
        fromBytes,
        contentType: ctype,
        body: bytes(bodyPtr, Number(bodyLen)),
        hops,
        createdAt: Number(created),
      })
      return false
    }, null))
    for (const message of messages) {
      if (this.#closed) return
      try {
        this._emitInbox(message)
      } catch (e) {
        this.#report(e)
      }
    }
  }

  #dispatch({ key, state, handler, unhandled, req }) {
    req.accept = () => {
      const accepted = this.acceptServiceRequest(req._rid)
      state.released ||= accepted
      if (accepted && !state.running) this.#requests.delete(key)
      return accepted
    }
    req.reject = () => {
      const rejected = this.rejectServiceRequest(req._rid)
      state.released ||= rejected
      state.rejected ||= rejected
      if (rejected && !state.running) this.#requests.delete(key)
      return rejected
    }
    if (handler) {
      this.#run(key, state, handler, req)
    } else if (unhandled) {
      // The 'unhandled' listener decides: it is offered the request once.
      state.offered = true
      const reply = this.#makeReply(req, state, key)
      queueMicrotask(() => {
        try {
          this.emit('unhandled', req, reply)
        } catch (e) {
          this.#report(e)
        }
      })
    } else {
      this.#requests.delete(key)
      this.#respond(req, 404, NOT_FOUND)
    }
  }

  // One attempt at a request. It stays queued, and is not run again, until the handler settles.
  #run(key, state, handler, req) {
    state.running = true
    state.attempts += 1
    const returnsReply = handler.length < 2
    const reply = this.#makeReply(req, state)
    Promise.resolve()
      .then(() => handler(req, reply))
      .then((value) => {
        if (!state.replied && !state.rejected) {
          if (returnsReply) {
            state.replied = true
            const nothing = value === undefined || value === null
            this.#respond(req, nothing ? 204 : 200, nothing ? EMPTY : value)
          } else if (!state.released) {
            this.acceptServiceRequest(req._rid) // the handler may still reply later
          }
        }
        this.#requests.delete(key)
      })
      .catch((e) => {
        state.running = false
        this.#report(e)
        if (!state.replied && !state.released && state.attempts < MAX_ATTEMPTS) {
          if (state.attempts > 1) state.retryAt = Date.now() + RETRY_DELAY_MS
          return
        }
        this.#requests.delete(key)
        if (state.replied || state.rejected) return // a rejected request is left for redelivery
        state.replied = true
        this.#respond(req, 500, FAILED) // never the exception text
      })
  }

  // Build the reply callable for a request. The send re-checks #closed at CALL time (not at pump
  // time), so a deferred/async reply issued after close() short-circuits instead of dereferencing
  // the freed node.
  #makeReply(req, state, key) {
    return (status, body = EMPTY) => {
      if (state.replied) throw new Error('reply already sent')
      state.replied = true
      if (key !== undefined) this.#requests.delete(key)
      return this.#respond(req, status, body)
    }
  }

  // Send the one response a request gets. A status or body that cannot be encoded, or a response
  // libhop refuses, is reported once and answered with 500; the request is never rerun for it.
  #respond(req, status, body) {
    if (this.#closed) return false
    try {
      if (!Number.isInteger(status) || status < 0 || status > 0xffff) throw new TypeError(`invalid status ${status}`)
      if (this.#sendResponse(req, status, toBuf(body))) return true
      throw new Error(`libhop refused the ${status} response to ${req.service}/${req.method}`)
    } catch (e) {
      this.#report(e)
      // If even the 500 cannot be sent, drop the request so it is not run again.
      if (!this.#closed && !this.#sendResponse(req, 500, FAILED)) this.acceptServiceRequest(req._rid)
      return false
    }
  }

  #sendResponse(req, status, body) {
    // ADV18-06: send_service_response reads a fixed 32 bytes from `to` and `for_request_id`. These
    // come from a decoded inbound request (already 32), but validate before the fixed-length read.
    require32(req._raw, 'to')
    require32(req._rid, 'forRequestId')
    return this.#native((node) =>
      hop.send_service_response(node, req._raw, req._rid, status, body, body.length),
    )
  }

  // Report a local failure without letting it take the process down, or stop the request it came
  // from being retried or answered.
  #report(error) {
    if (this.listenerCount('error') === 0) return console.error('hop endpoint:', error)
    try {
      this.emit('error', error)
    } catch (e) {
      console.error('hop endpoint: the error listener threw:', e, 'while reporting:', error)
    }
  }

  [EventEmitter.captureRejectionSymbol](error, event) {
    // Never hand an 'error' listener its own rejection: it would reject again, forever.
    if (event === 'error') console.error('hop endpoint: the error listener rejected:', error)
    else this.#report(error)
  }

  #native(fn) {
    if (this.#closed || !this.#node) throw new Error('endpoint is closed')
    const node = this.#node
    this.#activeNative += 1
    try {
      return fn(node)
    } finally {
      this.#activeNative -= 1
      if (this.#closed && this.#activeNative === 0) this.#freeNode()
    }
  }

  #freeNode() {
    if (!this.#node) return
    hop.node_free(this.#node)
    this.#node = null
  }

  close() {
    if (this.#closed) return
    this.#closed = true
    if (this.#timer) clearInterval(this.#timer)
    // Reject (not just drop) every in-flight request so an awaiting caller gets a rejection instead of a
    // promise that never settles (audit LOW: pending were cleared without rejecting the waiters).
    for (const { reject, timer } of this.#pending.values()) {
      clearTimeout(timer)
      try {
        reject(new Error('endpoint closed'))
      } catch {
        // the caller may have already settled/detached; ignore
      }
    }
    this.#pending.clear()
    this.#finished.clear()
    this.#requests.clear()
    this.#announced.clear()
    for (const c of this.#closers) {
      try {
        c()
      } catch {
        // ignore teardown errors
      }
    }
    this.#closers = []
    if (this.#activeNative === 0) this.#freeNode()
  }
}

class HopRequest {
  constructor(fromBytes, ridBytes, service, method, args) {
    this._raw = fromBytes
    this._rid = ridBytes
    this.from = b58(fromBytes) // the VERIFIED sender identity, not a spoofable header
    this.service = service
    this.method = method
    this.args = args
  }
  get text() {
    return this.args.toString('utf8')
  }
  json() {
    return JSON.parse(this.args.toString('utf8'))
  }
}

class HopResponse {
  constructor(status, body, fromBytes) {
    this.status = status
    this.body = body
    this.from = b58(fromBytes)
  }
  get text() {
    return this.body.toString('utf8')
  }
  json() {
    return JSON.parse(this.body.toString('utf8'))
  }
  // `request` has already accepted the response; this is kept so older callers keep working.
  accept() {
    return true
  }
}

// In-process bearer: connect two endpoints directly (each drains into the other). Proves the
// handler/reply ergonomics end to end with the real engine; no sockets. See tcp-bearer.mjs for the
// Internet bearer that makes an endpoint reachable by any device.
export function connectInProcess(a, b, { la = 11, lb = 22 } = {}) {
  a._registerLink(la, DIALER, (buf) => b._deliver(lb, buf))
  b._registerLink(lb, ACCEPTOR, (buf) => a._deliver(la, buf))
  return () => {
    a._linkDown(la)
    b._linkDown(lb)
  }
}

export { hop as raw }
