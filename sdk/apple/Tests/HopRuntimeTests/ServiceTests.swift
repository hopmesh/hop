// HopRuntime.on / request over a real in-process pair: two libhop nodes joined by LoopbackBearer,
// pumped on a background task the way a host loop pumps them.

import Hop
import HopContract
import PartsDeskExample
import XCTest

private func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

private final class Pair: @unchecked Sendable {
    let client: HopRuntime
    let server: HopRuntime
    let clientCode: String
    let serverCode: String
    private let lock = NSLock()
    private var dispatching = true
    private var pumping: Task<Void, Never>?

    /// false: the client still moves bytes, but its runtime does not look at its queues.
    var clientDispatches: Bool {
        get { lock.withLock { dispatching } }
        set { lock.withLock { dispatching = newValue } }
    }

    init() throws {
        let clientNode = try XCTUnwrap(HopNode.ephemeral())
        let serverNode = try XCTUnwrap(HopNode.ephemeral())
        clientCode = try XCTUnwrap(clientNode.contactCode)
        serverCode = try XCTUnwrap(serverNode.contactCode)
        client = HopRuntime(node: clientNode)
        server = HopRuntime(node: serverNode)
        let a = LoopbackBearer(isDialer: true, peerId: Data())
        let b = LoopbackBearer(isDialer: false, peerId: Data())
        a.partner = b
        b.partner = a
        clientNode.tick(nowMs: nowMs())
        serverNode.tick(nowMs: nowMs())
        client.register(a)
        server.register(b)
        client.start()
        server.start()
        clientNode.publishPrekey()
        serverNode.publishPrekey()
        bearers = [a, b]
        pumping = Task.detached { [unowned self] in
            while !Task.isCancelled {
                if clientDispatches {
                    client.pump()
                } else {
                    client.node.drainOutgoing { link, bytes in
                        self.client.bearers.send(bytes, on: link)
                    }
                }
                server.pump()
                client.tick(nowMs: nowMs())
                server.tick(nowMs: nowMs())
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// LoopbackBearer holds its partner weakly, so the pair keeps both alive.
    private var bearers: [LoopbackBearer] = []

    func stop() async {
        pumping?.cancel()
        await pumping?.value
        client.stop()
        server.stop()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult func add() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private struct Secret: Error { let detail = "db password is hunter2" }

private func responseIds(_ node: HopNode) -> [Data] {
    var ids: [Data] = []
    node.pollServiceResponses { ids.append($0.forRequestId) }
    return ids
}

private func eventually(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("never happened: \(what)")
}

final class ServiceTests: XCTestCase {
    private var pair: Pair!

    override func setUpWithError() throws { pair = try Pair() }
    override func tearDown() async throws { await pair.stop() }

    func testPartsDeskExample() async throws {
        servePartsDesk(on: pair.server)
        let expected = ["201 reserved 2 x belt-a42, 3 left", "409 only 3 left"]
        let first = try await orderParts(from: pair.serverCode, on: pair.client)
        XCTAssertEqual(first, expected)
        // Same order ids again: the desk answers as before and reserves nothing twice.
        let again = try await orderParts(from: pair.serverCode, on: pair.client)
        XCTAssertEqual(again, expected)
    }

    func testReturnShapesAndDestinationForms() async throws {
        pair.server.on("empty") { _ in nil }
        pair.server.on("echo") { request in HopReply("\(request.method):\(request.text ?? "")") }

        let empty = try await pair.client.request(
            to: pair.serverCode, service: "empty", method: "get")
        XCTAssertEqual(empty.status, 204)
        XCTAssertEqual(empty.body, Data())

        let address = pair.server.node.address
        let base58 = try await pair.client.request(
            to: HopAddress.base58(address), service: "echo", method: "a", body: Data("b".utf8))
        XCTAssertEqual(base58.status, 200)
        XCTAssertEqual(base58.text, "a:b")

        let raw = try await pair.client.request(
            to: address, service: "echo", method: "c", json: [1, 2])
        XCTAssertEqual(raw.text, "c:[1,2]")
    }

    func testUnknownServiceIs404AndALateHandlerStillAnswers() async throws {
        pair.server.on("known") { _ in nil }
        let started = ContinuousClock.now
        let missing = try await pair.client.request(
            to: pair.serverCode, service: "missing", method: "get")
        XCTAssertEqual(missing.status, 404)
        XCTAssertEqual(missing.text, "no such service")
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(2))

        let client = pair.client
        let code = pair.serverCode
        let call = Task { try await client.request(to: code, service: "late", method: "get") }
        try await Task.sleep(for: .milliseconds(700))  // the request is queued before the handler exists
        pair.server.on("late") { _ in HopReply("here") }
        let late = try await call.value
        XCTAssertEqual(late.status, 200)
        XCTAssertEqual(late.text, "here")
    }

    func testAFailingHandlerIsTriedThreeTimesThen500() async throws {
        let runs = Counter()
        pair.server.on("broken") { _ in
            runs.add()
            throw Secret()
        }
        let started = ContinuousClock.now
        let reply = try await pair.client.request(
            to: pair.serverCode, service: "broken", method: "get")
        XCTAssertEqual(reply.status, 500)
        XCTAssertEqual(reply.text, "the handler failed")
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(1))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runs.value, 3)
    }

    func testAValueThatCannotBeEncodedIs500WithoutRetry() async throws {
        let runs = Counter()
        pair.server.on("nan") { _ in
            runs.add()
            return try HopReply.json(200, Double.nan)
        }
        let reply = try await pair.client.request(
            to: pair.serverCode, service: "nan", method: "get")
        XCTAssertEqual(reply.status, 500)
        XCTAssertEqual(reply.text, "the handler failed")
        XCTAssertEqual(runs.value, 1)
    }

    func testAReplyLibhopRefusesIs500AndTheHandlerDoesNotRerun() async throws {
        let runs = Counter()
        pair.server.on("huge") { _ in
            runs.add()
            return HopReply(Data(count: 17 << 20))
        }
        let reply = try await pair.client.request(
            to: pair.serverCode, service: "huge", method: "get")
        XCTAssertEqual(reply.status, 500)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runs.value, 1)
    }

    func testASlowHandlerRunsOnceAndMayCallAnotherEndpoint() async throws {
        let runs = Counter()
        let server = pair.server
        let clientCode = pair.clientCode
        pair.client.on("inner") { _ in HopReply("from the client") }
        pair.server.on("outer") { _ in
            runs.add()
            try await Task.sleep(for: .milliseconds(600))
            let inner = try await server.request(to: clientCode, service: "inner", method: "get")
            return HopReply(201, inner.body)
        }
        let reply = try await pair.client.request(
            to: pair.serverCode, service: "outer", method: "get")
        XCTAssertEqual(reply.status, 201)
        XCTAssertEqual(reply.text, "from the client")
        XCTAssertEqual(runs.value, 1)
    }

    func testATimeoutCarriesTheIdAndOnlyItsLateReplyIsDropped() async throws {
        pair.server.on("slow") { _ in
            try await Task.sleep(for: .milliseconds(300))
            return HopReply("late")
        }
        var id = Data()
        do {
            _ = try await pair.client.request(
                to: pair.serverCode, service: "slow", method: "get", timeout: .milliseconds(100))
            XCTFail("expected a timeout")
        } catch HopRequestError.timeout(let requestId) {
            id = requestId
        }
        XCTAssertEqual(id.count, 32)

        // Sent by hand, so it is not ours to consume.
        pair.clientDispatches = false
        let byHand = try XCTUnwrap(
            pair.client.node.sendServiceRequest(
                to: pair.server.node.address, service: "slow", method: "get", args: Data()))
        try await eventually("both replies arrive") {
            Set(responseIds(pair.client.node)) == [id, byHand]
        }
        pair.clientDispatches = true
        try await eventually("the late reply is dropped") {
            !responseIds(pair.client.node).contains(id)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(responseIds(pair.client.node), [byHand])
    }

    func testAHostThatPollsByHandKeepsItsRequests() async throws {
        // The server never calls `on`, so its runtime must leave the request queue alone.
        let client = pair.client
        let code = pair.serverCode
        let call = Task { try await client.request(to: code, service: "manual", method: "get") }
        try await Task.sleep(for: .milliseconds(2300))  // past the 404 delay
        var queued: [HopServiceRequest] = []
        pair.server.node.pollServiceRequestsAccepting {
            queued.append($0)
            return false
        }
        XCTAssertEqual(queued.map(\.service), ["manual"])
        let request = try XCTUnwrap(queued.first)
        XCTAssertTrue(
            pair.server.node.sendServiceResponse(
                to: request.from, forRequestId: request.requestId, status: 202, body: Data()))
        let reply = try await call.value
        XCTAssertEqual(reply.status, 202)
    }

    func testACancelledCallThrowsCancellation() async throws {
        let client = pair.client
        let code = pair.serverCode
        let call = Task { try await client.request(to: code, service: "never", method: "get") }
        try await Task.sleep(for: .milliseconds(50))
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
    }

    func testABadDestinationThrowsAtOnce() async throws {
        let stranger = try XCTUnwrap(HopNode.ephemeral()).address
        func failure(_ call: () async throws -> HopReply) async -> Error? {
            do {
                _ = try await call()
                return nil
            } catch {
                return error
            }
        }
        let client = pair.client
        let unknown = await failure {
            try await client.request(to: stranger, service: "s", method: "m")
        }
        XCTAssertEqual(unknown as? HopError, .unknownIdentity)
        let code = await failure {
            try await client.request(to: "hop2:nope", service: "s", method: "m")
        }
        XCTAssertEqual(code as? HopRequestError, .invalidContactCode)
        let base58 = await failure {
            try await client.request(to: "0OIl", service: "s", method: "m")
        }
        XCTAssertEqual(base58 as? HopError, .invalidAddress)
        let serverCode = pair.serverCode
        let tooBig = await failure {
            try await client.request(
                to: serverCode, service: "s", method: "m", body: Data(count: 17 << 20))
        }
        XCTAssertEqual(tooBig as? HopRequestError, .refused)
    }

    func testACallBeforeTheFirstTickIsSent() async throws {
        // No tick, start or pump yet: libhop refuses a send while its clock still reads zero.
        let runtime = HopRuntime(node: try XCTUnwrap(HopNode.ephemeral()))
        do {
            _ = try await runtime.request(
                to: pair.serverCode, service: "s", method: "m", timeout: .milliseconds(50))
            XCTFail("expected a timeout")
        } catch HopRequestError.timeout {}
    }

    func testReplyingToAMessageSendsOneBackToItsSender() async throws {
        let server = pair.server.node
        _ = try XCTUnwrap(pair.client.node.learnContactCode(pair.serverCode))
        XCTAssertNotNil(pair.client.node.send(to: server.address, body: Data("hello".utf8)))
        var received: HopMessage?
        try await eventually("the message arrives") {
            server.pollInbox { received = $0 }
            return received != nil
        }
        let message = try XCTUnwrap(received)
        XCTAssertNotNil(server.reply(to: message, body: Data("re: hello".utf8)))
        var answers: [String] = []
        try await eventually("the reply arrives") {
            answers = []
            pair.client.node.pollInbox { answers.append(String(decoding: $0.body, as: UTF8.self)) }
            return !answers.isEmpty
        }
        XCTAssertEqual(answers, ["re: hello"])
    }
}
