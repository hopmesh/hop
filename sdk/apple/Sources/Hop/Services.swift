// hops:// the easy way: answer a request by returning a value, and call one with the contact code you
// were given. Everything here sits on the HopNode calls in Hop.swift and is driven by `pump()`, so a
// host that polls and replies by hand keeps working as long as it never calls `on`.

import Foundation

/// The answer to an hops:// request: what a handler returns and what `request` gives the caller.
public struct HopReply: Sendable {
    public let status: UInt16
    public let body: Data

    public init(_ status: UInt16, _ body: Data = Data()) {
        self.status = status
        self.body = body
    }

    public init(_ status: UInt16, _ text: String) { self.init(status, Data(text.utf8)) }

    /// A body on its own is status 200.
    public init(_ body: Data) { self.init(200, body) }

    /// A body on its own is status 200.
    public init(_ text: String) { self.init(200, Data(text.utf8)) }

    /// A reply carrying `value` as JSON.
    public static func json(_ status: UInt16, _ value: some Encodable) throws -> HopReply {
        HopReply(status, try JSONEncoder().encode(value))
    }

    /// The body as UTF-8 text, or nil when it is not valid UTF-8.
    public var text: String? { String(data: body, encoding: .utf8) }

    /// The body decoded from JSON.
    public func json<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(type, from: body)
    }
}

extension HopServiceRequest {
    /// The arguments as UTF-8 text, or nil when they are not valid UTF-8.
    public var text: String? { String(data: args, encoding: .utf8) }

    /// The arguments decoded from JSON.
    public func json<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(type, from: args)
    }
}

/// Why `HopRuntime.request` produced no reply. A reply of any status, 404 and 500 included, is a
/// `HopReply` and never an error. An address this node does not know throws `HopError`.
public enum HopRequestError: Error, Equatable, LocalizedError {
    /// No reply yet. The request is NOT cancelled: it can still be delivered and answered.
    case timeout(requestId: Data)
    /// The destination looked like a contact code but could not be learned. Nothing was sent.
    case invalidContactCode
    /// libhop refused the request (for example a body over its size limit). Nothing was sent.
    case refused

    public var errorDescription: String? {
        switch self {
        case .timeout: return "No reply before the timeout. The request is still on its way."
        case .invalidContactCode: return "Not a valid contact code."
        case .refused: return "libhop refused the request."
        }
    }
}

extension HopNode {
    /// Answer a one-way message with a new one-way message to its sender. Nothing on the wire links
    /// the two. Returns the bundle id, or nil on error.
    @discardableResult
    public func reply(to message: HopMessage, body: Data, contentType: String = "text/plain")
        -> Data?
    {
        send(to: message.from, contentType: contentType, body: body)
    }
}

/// The request and reply bookkeeping behind `HopRuntime.on` and `HopRuntime.request`.
///
/// `lock` covers all mutable state AND every libhop call that changes a queue, so a poll can never
/// hand out a request that a finishing handler is answering at the same moment. Poll callbacks only
/// copy items out: libhop holds its node lock while they run, so replying inside one would deadlock.
final class ServiceDispatch: @unchecked Sendable {
    typealias Handler = @Sendable (HopServiceRequest) async throws -> HopReply?

    private struct Inbound {
        let firstSeen: ContinuousClock.Instant
        var retryAt: ContinuousClock.Instant
        var failures = 0
        /// A handler holds it (or it could not be removed), so it is not dispatched again.
        var running = false
    }

    private static let attempts = 3
    private static let retryDelay = Duration.seconds(1)
    private static let unknownServiceDelay = Duration.seconds(2)

    private let node: HopNode
    private let clockMs: () -> UInt64
    private let clock = ContinuousClock()
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    /// Queued requests this process has seen, by request id.
    private var inbound: [Data: Inbound] = [:]
    /// Calls still waiting for a reply, by request id.
    private var waiting: [Data: AsyncStream<HopReply>.Continuation] = [:]
    /// Ids this process gave up on: a late reply is accepted and dropped so it frees its queue slot.
    private var abandoned: Set<Data> = []

    init(node: HopNode, clockMs: @escaping () -> UInt64) {
        self.node = node
        self.clockMs = clockMs
    }

    func on(_ service: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[service] = handler }
    }

    /// Called from `HopRuntime.pump()`. Touches the response queue only while this process has calls
    /// of its own out, and the request queue only once a handler is registered.
    func pump() {
        lock.withLock {
            deliverResponses()
            dispatchRequests()
        }
    }

    // MARK: caller side

    func request(
        to destination: String, service: String, method: String, body: Data, timeout: Duration
    ) async throws -> HopReply {
        node.tick(nowMs: clockMs())  // learning a contact code is stamped with the node's clock
        let address: Data
        if destination.contains(":") {
            guard let learned = node.learnContactCode(destination) else {
                throw HopRequestError.invalidContactCode
            }
            address = learned
        } else {
            guard let decoded = HopAddress.fromBase58(destination) else {
                throw HopError.invalidAddress
            }
            address = decoded
        }
        return try await request(
            to: address, service: service, method: method, body: body, timeout: timeout)
    }

    func request(
        to destination: Data, service: String, method: String, body: Data, timeout: Duration
    ) async throws -> HopReply {
        // libhop refuses a send before the node's first tick, and a host may call before its loop runs.
        node.tick(nowMs: clockMs())
        _ = try node.resolveAddressChecked(destination)
        let (replies, deliver) = AsyncStream.makeStream(of: HopReply.self)
        let id = try lock.withLock {
            guard
                let id = node.sendServiceRequest(
                    to: destination, service: service, method: method, args: body)
            else { throw HopRequestError.refused }
            waiting[id] = deliver
            return id
        }
        return try await wait(for: id, replies, deliver, timeout: timeout)
    }

    private func wait(
        for id: Data, _ replies: AsyncStream<HopReply>,
        _ deliver: AsyncStream<HopReply>.Continuation,
        timeout: Duration
    ) async throws -> HopReply {
        let timer = Task.detached {
            try? await Task.sleep(for: timeout)
            deliver.finish()
        }
        defer { timer.cancel() }
        // Ends with no element on timeout, and when the calling task is cancelled.
        for await reply in replies { return reply }
        lock.withLock {
            if waiting.removeValue(forKey: id) != nil { abandoned.insert(id) }
        }
        try Task.checkCancellation()
        throw HopRequestError.timeout(requestId: id)
    }

    /// Lock held.
    private func deliverResponses() {
        if waiting.isEmpty && abandoned.isEmpty { return }
        var mine: [HopServiceResponse] = []
        node.pollServiceResponses { response in
            // Anything else belongs to a host that sends and polls by hand: leave it queued.
            if waiting[response.forRequestId] != nil || abandoned.contains(response.forRequestId) {
                mine.append(response)
            }
        }
        for response in mine { route(response) }
    }

    /// The one place a response of ours is consumed. Lock held.
    private func route(_ response: HopServiceResponse) {
        let id = response.forRequestId
        if node.acceptServiceResponse(forRequestId: id) {
            abandoned.remove(id)
        } else {
            abandoned.insert(id)  // still queued: retry the accept on the next pump
        }
        if let caller = waiting.removeValue(forKey: id) {
            caller.yield(HopReply(response.status, response.body))
            caller.finish()
        }
    }

    // MARK: service side

    /// Lock held.
    private func dispatchRequests() {
        if handlers.isEmpty { return }
        var queued: [HopServiceRequest] = []
        node.pollServiceRequestsAccepting { request in
            queued.append(request)
            return false
        }
        let now = clock.now
        for request in queued {
            let id = request.requestId
            var entry = inbound[id] ?? Inbound(firstSeen: now, retryAt: now)
            inbound[id] = entry
            if entry.running { continue }
            if let handler = handlers[request.service] {
                if now < entry.retryAt { continue }
                entry.running = true
                inbound[id] = entry
                Task.detached { await self.run(request, handler) }
            } else if now - entry.firstSeen >= Self.unknownServiceDelay {
                // The delay covers a handler registered just after a restart.
                answer(request, HopReply(404, "no such service"))
            }
        }
        // Forget requests that left the queue some other way (expired, or accepted by hand).
        if !inbound.isEmpty {
            let ids = Set(queued.map(\.requestId))
            inbound = inbound.filter { $0.value.running || ids.contains($0.key) }
        }
    }

    private func run(_ request: HopServiceRequest, _ handler: Handler) async {
        do {
            let reply = try await handler(request) ?? HopReply(204)
            lock.withLock { answer(request, reply) }
        } catch {
            lock.withLock { failed(request, error) }
        }
    }

    /// Lock held. Tries at once, on the next pump, then after a second; then answers 500. The error
    /// text stays here and never reaches the caller.
    private func failed(_ request: HopServiceRequest, _ error: Error) {
        NSLog("hop: the handler for %@ failed: %@", request.service, String(describing: error))
        guard var entry = inbound[request.requestId] else { return }
        entry.failures += 1
        // A value that cannot be encoded will not encode on a second try either.
        if error is EncodingError || entry.failures >= Self.attempts {
            answer(request, HopReply(500, "the handler failed"))
            return
        }
        entry.running = false
        entry.retryAt = entry.failures == 1 ? clock.now : clock.now + Self.retryDelay
        inbound[request.requestId] = entry
    }

    /// Lock held. Sending a response also accepts the request, which removes it from the queue.
    private func answer(_ request: HopServiceRequest, _ reply: HopReply) {
        let id = request.requestId
        func send(_ reply: HopReply) -> Bool {
            node.sendServiceResponse(
                to: request.from, forRequestId: id, status: reply.status, body: reply.body)
        }
        var removed = send(reply)
        if !removed {
            NSLog("hop: libhop refused the %d reply for %@", Int(reply.status), request.service)
            // Never rerun the handler for this: answer 500, or failing that drop the request.
            removed = send(HopReply(500, "the handler failed")) || node.acceptServiceRequest(id)
        }
        if removed {
            inbound[id] = nil
        } else {
            inbound[id]?.running = true  // still queued, and must not reach a handler again
        }
    }
}
