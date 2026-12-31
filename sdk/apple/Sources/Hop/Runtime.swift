// Runtime: ties a HopNode (libhop) to the BearerManager. Lives in Hop (needs the node); the
// bearer contract it drives lives in HopContract.
import Foundation

#if canImport(HopContract)
    import HopContract
#endif

/// Ties a HopNode (the C ABI) to a BearerManager: every bearer link drives the node's seam, and
/// `pump()` drains the node's outbound packets back to the owning bearer. A host creates a node, adds
/// the bearer packages it wants, then start() + pump() on its loop.
///
/// Sendable because every stored property is set once in `init`; the node, the bearer manager and the
/// service dispatch each guard their own state, so `request` may be awaited from any actor.
public final class HopRuntime: @unchecked Sendable {
    public let node: HopNode
    public let bearers: BearerManager
    private let services: ServiceDispatch

    // Strong: the manager holds its sink weakly, so there is no cycle, and a callback still in flight
    // when the runtime is released finds the node alive.
    private final class NodeSink: LinkSink {
        let node: HopNode
        let bearers: BearerManager
        init(_ node: HopNode, bearers: BearerManager) {
            self.node = node
            self.bearers = bearers
        }
        func linkUp(_ link: LinkId, role: HopRole, peerId: Data) {
            if let relay = bearers.relayScope(of: link) {
                node.linkUpPrivate(link, relay: relay)
            } else {
                node.linkUp(link, role: role)
            }
        }
        func linkBytes(_ link: LinkId, _ bytes: Data) { node.bytesReceived(link, bytes) }
        func linkDown(_ link: LinkId) { node.linkDown(link) }
    }
    private lazy var nodeSink = NodeSink(node, bearers: bearers)

    public init(
        node: HopNode, baseLinkId: LinkId = 1_000_000,
        clockMs: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.node = node
        self.services = ServiceDispatch(node: node, clockMs: clockMs)
        self.bearers = BearerManager(baseLinkId: baseLinkId, clockMs: clockMs)
        self.bearers.sink = nodeSink
    }

    public func register(_ bearer: Bearer) { bearers.register(bearer) }
    public func start() { bearers.start() }
    public func stop() { bearers.stop() }

    /// Deliver replies to waiting `request` calls, hand queued requests to `on` handlers, then drain
    /// the node's queued outbound packets, routing each to the bearer that owns its link.
    public func pump() {
        services.pump()
        node.drainOutgoing { link, bytes in self.bearers.send(bytes, on: link) }
    }

    /// Answer hops:// requests for `service` by returning the reply; returning nil answers 204.
    ///
    /// `pump()` starts one task per request, so the handler may await, including another `request`,
    /// and handlers for different requests run concurrently. Delivery is at least once: a handler
    /// that throws is tried 3 times before the caller gets 500, and a restart replays anything not
    /// yet answered. Once any handler is registered the runtime owns the request queue, and a request
    /// for a service nothing handles is answered 404 after 2 seconds.
    public func on(
        _ service: String,
        _ handler: @escaping @Sendable (HopServiceRequest) async throws -> HopReply?
    ) {
        services.on(service, handler)
    }

    /// Call `service` on the endpoint named by a contact code or a base58 address, and await its
    /// reply. Keep `pump()` running while you wait. Throws `HopRequestError.timeout` with the request
    /// id when no reply arrived in time (the request stays on its way), and throws at once, sending
    /// nothing, for an address this node does not know. A reply that arrives after a timeout is
    /// accepted and dropped.
    public func request(
        to destination: String, service: String, method: String, body: Data = Data(),
        timeout: Duration = .seconds(15)
    ) async throws -> HopReply {
        try await services.request(
            to: destination, service: service, method: method, body: body, timeout: timeout)
    }

    /// `request` to a raw 32-byte address.
    public func request(
        to destination: Data, service: String, method: String, body: Data = Data(),
        timeout: Duration = .seconds(15)
    ) async throws -> HopReply {
        try await services.request(
            to: destination, service: service, method: method, body: body, timeout: timeout)
    }

    /// `request` with `json` encoded as the body.
    public func request(
        to destination: String, service: String, method: String, json: some Encodable,
        timeout: Duration = .seconds(15)
    ) async throws -> HopReply {
        try await request(
            to: destination, service: service, method: method, body: JSONEncoder().encode(json),
            timeout: timeout)
    }

    /// `request` to a raw 32-byte address with `json` encoded as the body.
    public func request(
        to destination: Data, service: String, method: String, json: some Encodable,
        timeout: Duration = .seconds(15)
    ) async throws -> HopReply {
        try await request(
            to: destination, service: service, method: method, body: JSONEncoder().encode(json),
            timeout: timeout)
    }
    public func tick(nowMs: UInt64) {
        node.tick(nowMs: nowMs)
        bearers.reconcile { self.node.isLinkUp($0) }
        bearers.checkPreauthDeadlines(nowMs)
    }
}
