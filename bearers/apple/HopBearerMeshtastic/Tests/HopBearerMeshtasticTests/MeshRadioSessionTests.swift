import Foundation
import HopContract
import XCTest

@testable import HopBearerMeshtastic

final class MeshRadioSessionTests: XCTestCase {
    final class Port: MeshRadioPort {
        var outstanding: String?
        var writes: [[UInt8]] = []
        var receivedCount = 0
        var failures = 0
        var timer: (() -> Void)?
        var timers: [() -> Void] = []
        var configuredCount = 0
        var onReceive: (() -> Void)?
        var rejectWrite = false
        var rejectRead = false
        func write(_ bytes: [UInt8]) -> Bool {
            precondition(outstanding == nil)
            if rejectWrite { return false }
            outstanding = "write"
            writes.append(bytes)
            return true
        }
        func read() -> Bool {
            precondition(outstanding == nil)
            if rejectRead { return false }
            outstanding = "read"
            return true
        }
        func schedule(delayMs: Int, action: @escaping () -> Void) {
            XCTAssertEqual(delayMs, 10_000)
            timer = action
            timers.append(action)
        }
        func received(_ bytes: [UInt8]) {
            receivedCount += 1
            onReceive?()
        }
        func configured() { configuredCount += 1 }
        func failed() { failures += 1 }
        func wrote(_ session: MeshRadioSession) {
            XCTAssertEqual(outstanding, "write")
            outstanding = nil
            session.written(true)
        }
        func read(_ session: MeshRadioSession, _ bytes: [UInt8]) {
            XCTAssertEqual(outstanding, "read")
            outstanding = nil
            session.readComplete(bytes, success: true)
        }
    }

    func testAuthenticatedLinkReceivesCallbackAndSurvivesDeadline() {
        let manager = BearerManager(clockMs: { 1_000 })
        let radio = FakeRadio()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        let sink = RecordingSink()
        manager.sink = sink
        manager.register(bearer)
        manager.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let hello = MeshFrame.hello(myId: Data(repeating: 1, count: 16), isGreater: false)
        for fragment in meshFragment(hello, msgId: 1)! {
            radio.deliverHopPacket(from: 42, payload: fragment)
        }
        _ = bearer.testLinkCount
        manager.reconcile { _ in true }
        XCTAssertTrue(bearer.testIsAuthenticated(1))
        manager.checkPreauthDeadlines(121_000)
        XCTAssertTrue(sink.downs.isEmpty)
        XCTAssertEqual(bearer.testLinkCount, 1)
        manager.stop()
    }

    func testPendingLinkUsesMeshtasticDeadline() {
        let manager = BearerManager(clockMs: { 1_000 })
        let radio = FakeRadio()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        let sink = RecordingSink()
        manager.sink = sink
        manager.register(bearer)
        manager.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let hello = MeshFrame.hello(myId: Data(repeating: 1, count: 16), isGreater: false)
        for fragment in meshFragment(hello, msgId: 1)! {
            radio.deliverHopPacket(from: 42, payload: fragment)
        }
        _ = bearer.testLinkCount
        XCTAssertEqual(sink.ups.count, 1)
        manager.checkPreauthDeadlines(11_000)
        manager.checkPreauthDeadlines(120_999)
        XCTAssertTrue(sink.downs.isEmpty)
        XCTAssertEqual(bearer.testLinkCount, 1)
        manager.checkPreauthDeadlines(121_000)
        _ = bearer.testLinkCount
        XCTAssertEqual(sink.downs, [sink.ups[0].link])
        XCTAssertEqual(bearer.testLinkCount, 0)
        manager.stop()
    }

    func testRejectsOversizedNestedQueueField() {
        let malformed: [UInt8] = [0x0a] + Array(repeating: 0xff, count: 9) + [1]
        var frame = ProtoWriter()
        frame.bytesField(11, malformed)
        XCTAssertNil(MeshtasticProto.decodeFromRadio(frame.bytes))
    }

    func testReadBudgetsDependOnMatchingNonce() {
        let p = Port()
        let session = MeshRadioSession(port: p)
        session.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(session)
        var wrong = ProtoWriter()
        wrong.varintField(7, 8)
        p.read(session, wrong.bytes)
        for _ in 0..<70 { p.read(session, [8, 1]) }
        XCTAssertEqual(p.configuredCount, 0)
        var right = ProtoWriter()
        right.varintField(7, 9)
        p.read(session, right.bytes)
        XCTAssertEqual(p.configuredCount, 1)
        for _ in 0..<64 { p.read(session, [8, 1]) }
        p.read(session, [8, 1])
        XCTAssertEqual(p.failures, 1)

        let q = Port()
        let other = MeshRadioSession(port: q)
        other.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        q.wrote(other)
        for _ in 0..<1024 { q.read(other, [8, 1]) }
        XCTAssertEqual(q.failures, 0)
        q.read(other, [8, 1])
        XCTAssertEqual(q.failures, 1)
    }

    func testStaleTimersAndCancellationCannotResumeWrites() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        var zero = ProtoWriter()
        zero.bytesField(11, [])
        p.read(s, zero.bytes)
        p.read(s, zero.bytes)
        p.read(s, [])
        s.send([42])
        p.timers[0]()
        XCTAssertNil(p.outstanding)
        s.close()
        p.timers[1]()
        XCTAssertNil(p.outstanding)
    }

    func testFailedReadAndWriteStopTheSession() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        p.rejectWrite = true
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        XCTAssertEqual(p.failures, 1)
        let q = Port()
        let t = MeshRadioSession(port: q)
        t.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        q.rejectRead = true
        q.wrote(t)
        XCTAssertEqual(q.failures, 1)
    }

    func testFailedCompletionStopsTheSession() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.outstanding = nil
        s.written(false)
        XCTAssertEqual(p.failures, 1)
        let q = Port()
        let t = MeshRadioSession(port: q)
        t.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        q.wrote(t)
        q.outstanding = nil
        t.readComplete(nil, success: false)
        XCTAssertEqual(q.failures, 1)
    }

    func testReceiveCallbackCannotOvertakeDrain() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        p.onReceive = {
            s.send([42])
            p.onReceive = nil
        }
        p.read(s, [8, 1])
        XCTAssertEqual(p.outstanding, "read")
        p.read(s, [])
        XCTAssertEqual(p.outstanding, "write")
    }

    func testConfigurationPrecedesEarlyPackets() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send([42])
        XCTAssertNil(p.outstanding)
        let config = MeshtasticProto.encodeWantConfig(9)
        s.send(config, nonce: 9)
        XCTAssertEqual(p.writes, [config])
        p.wrote(s)
        p.read(s, [])
        XCTAssertEqual(p.writes.last, [42])
    }

    func testFiveWritesAreSerializedAndDrained() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        for i in 0..<5 { s.send([UInt8(i)]) }
        XCTAssertEqual(p.writes.count, 1)
        p.wrote(s)
        p.read(s, [])
        for i in 0..<5 {
            XCTAssertEqual(p.writes.count, i + 2)
            XCTAssertEqual(p.writes.last, [UInt8(i)])
            p.wrote(s)
            p.read(s, [])
        }
        XCTAssertNil(p.outstanding)
    }

    func testLongConfigDumpSurvivesUntilMatchingCompletion() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        for i in 0..<300 {
            var frame = ProtoWriter()
            frame.varintField(99, UInt64(i))
            p.read(s, frame.bytes)
        }
        var complete = ProtoWriter()
        complete.varintField(7, 9)
        p.read(s, complete.bytes)
        p.read(s, [])
        XCTAssertEqual(p.receivedCount, 301)
        XCTAssertEqual(p.failures, 0)
    }

    func testQueueStatusStallsAndResumes() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        func status(_ free: UInt64) -> [UInt8] {
            var q = ProtoWriter()
            q.varintField(2, free)
            var frame = ProtoWriter()
            frame.bytesField(11, q.bytes)
            return frame.bytes
        }
        p.read(s, status(0))
        p.read(s, [])
        s.send([42])
        XCTAssertNil(p.outstanding)
        s.notification()
        p.read(s, status(1))
        p.read(s, [])
        XCTAssertEqual(p.outstanding, "write")
    }

    func testStalledQueueResumesAfterTimeout() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        var status = ProtoWriter()
        status.bytesField(11, [])
        p.read(s, status.bytes)
        p.read(s, [])
        s.send([42])
        XCTAssertNil(p.outstanding)
        p.timer?()
        XCTAssertEqual(p.outstanding, "write")
    }

    func testNotificationDuringReadIsNotLost() {
        let p = Port()
        let s = MeshRadioSession(port: p)
        s.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        p.wrote(s)
        s.notification()
        p.read(s, [])
        XCTAssertEqual(p.outstanding, "read")
        p.read(s, [])
        XCTAssertNil(p.outstanding)
    }

    func testAcknowledgementOnlyForUnicast() {
        func acknowledgement(_ destination: UInt32) -> UInt64? {
            var wrapper = ProtoReader(
                MeshtasticProto.encodeToRadioPacket(
                    from: 1, to: destination, id: 2, hopLimit: 3, fragment: []))
            _ = wrapper.readTag()
            guard let bytes = wrapper.readBytes() else { return nil }
            var packet = ProtoReader(bytes)
            while let (field, wire) = packet.readTag() {
                if field == 10 && wire == 0 { return packet.readVarint() }
                guard packet.skip(wire) else { return nil }
            }
            return nil
        }
        XCTAssertEqual(acknowledgement(2), 1)
        XCTAssertNil(acknowledgement(MESH_BROADCAST_ADDR))
    }

    func testObsoleteSessionWriteIsDiscardedAtRadioBoundary() {
        let port = Port()
        let session = MeshRadioSession(port: port)
        let radio = CoreBluetoothMeshtasticRadio()
        radio.setSessionForTest(2, session: session)
        let config = MeshtasticProto.encodeWantConfig(7)
        radio.send(toRadio: config, generation: 1)
        radio.awaitQueueForTest()
        XCTAssertTrue(port.writes.isEmpty)
        radio.send(toRadio: config, generation: 2)
        radio.awaitQueueForTest()
        XCTAssertEqual(port.writes, [config])
    }

    func testDiscoveryCannotBypassReconnectBackoff() {
        let radio = CoreBluetoothMeshtasticRadio()
        let id = UUID()
        var connections = 0
        radio.setRadio(id.uuidString)
        radio.holdRetryForTest(60_000)
        radio.routeDiscovery(id, inventory: false) { connections += 1 }
        radio.routeDiscovery(id, inventory: true) { connections += 1 }
        XCTAssertEqual(connections, 0)
    }

    func testQueuedDiscoveryHonorsCurrentSelection() {
        let radio = CoreBluetoothMeshtasticRadio()
        let old = UUID()
        let replacement = UUID()
        var connects = 0
        radio.setRadio(old.uuidString)
        let queued = { radio.routeDiscovery(old, inventory: false) { connects += 1 } }
        radio.routeDiscovery(old, inventory: true) { connects += 1 }
        radio.setRadio(nil)
        queued()
        radio.setRadio(replacement.uuidString)
        queued()
        radio.routeDiscovery(replacement, inventory: false) { connects += 1 }
        XCTAssertEqual(connects, 1)
    }

    func testFiveBearerFragmentsWriteInOrderThroughSession() {
        let radio = FakeRadio()
        let sink = RecordingSink()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        bearer.sink = sink
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let hello = MeshFrame.hello(myId: Data(repeating: 1, count: 16), isGreater: false)
        for fragment in meshFragment(hello, msgId: 1)! {
            radio.deliverHopPacket(from: 42, payload: fragment)
        }
        _ = bearer.testLinkCount
        radio.clearSent()
        let payload = (0..<999).map { UInt8($0 & 255) }
        bearer.send(Data(payload), on: sink.ups[0].link)
        _ = bearer.testLinkCount
        let packets = radio.sent
        XCTAssertEqual(packets.count, 5)
        let expected = meshFragment(MeshFrame.data(payload), msgId: 0)!
        let port = Port()
        let session = MeshRadioSession(port: port)
        session.send(MeshtasticProto.encodeWantConfig(9), nonce: 9)
        port.wrote(session)
        port.read(session, [])
        for packet in packets { session.send(packet) }
        for i in 0..<5 {
            XCTAssertEqual(port.outstanding, "write")
            XCTAssertEqual(port.writes[i + 1], packets[i])
            let fragment = MeshTestDecode.toRadioFragment(port.writes[i + 1])!.fragment
            XCTAssertEqual(fragment[2], UInt8(i))
            XCTAssertEqual(fragment[3], 5)
            XCTAssertEqual(Array(fragment.dropFirst(2)), Array(expected[i].dropFirst(2)))
            port.wrote(session)
            port.read(session, [])
        }
        bearer.stop()
    }

    func testDeterministicIdsReachOutboundFrames() {
        let radio = FakeRadio()
        let bearer = MeshtasticBearer(
            myId: Data(repeating: 0x80, count: 16), radio: radio,
            messageId: 0x1234, packetId: 0x1234_5678, sessionId: { 37 })
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let frame = radio.sent.first { MeshTestDecode.toRadioFragment($0) != nil }!
        var outer = ProtoReader(frame)
        _ = outer.readTag()
        var packet = ProtoReader(outer.readBytes()!)
        var packetId: UInt32?
        while let (field, wire) = packet.readTag() {
            if field == 6 && wire == 5 {
                packetId = packet.readFixed32()
            } else {
                XCTAssertTrue(packet.skip(wire))
            }
        }
        let fragment = MeshTestDecode.toRadioFragment(frame)!.fragment
        XCTAssertEqual(packetId, 0x1234_5678)
        XCTAssertEqual(Array(fragment[0...1]), [0x12, 0x34])
        XCTAssertEqual(fragment[MESH_FRAG_HEADER + MESH_HELLO_SESSION_OFFSET], 37)
        bearer.stop()
    }

    func testReconnectCreatesFreshLinkAtBothPeers() {
        let radioA = FakeRadio()
        let radioB = FakeRadio()
        let sinkA = RecordingSink()
        let sinkB = RecordingSink()
        let a = MeshtasticBearer(
            myId: Data(repeating: 0x80, count: 16), radio: radioA, sessionId: { 7 })
        let b = MeshtasticBearer(
            myId: Data(repeating: 1, count: 16), radio: radioB, sessionId: { 9 })
        a.sink = sinkA
        b.sink = sinkB
        a.start()
        b.start()
        _ = a.testLinkCount
        _ = b.testLinkCount
        radioA.fireConnect()
        radioB.fireConnect()
        _ = a.testLinkCount
        _ = b.testLinkCount
        let first = radioA.sent.compactMap { MeshTestDecode.toRadioFragment($0)?.fragment }
        radioB.clearSent()
        first.forEach { radioB.deliverHopPacket(from: 100, payload: $0) }
        _ = b.testLinkCount
        let reply = radioB.sent.compactMap { MeshTestDecode.toRadioFragment($0)?.fragment }
        reply.forEach { radioA.deliverHopPacket(from: 200, payload: $0) }
        _ = a.testLinkCount
        XCTAssertEqual(sinkA.ups.count, 1)
        XCTAssertEqual(sinkB.ups.count, 1)
        let oldRemote = sinkB.ups[0].link
        radioA.clearSent()
        radioA.fireDisconnect()
        radioA.fireConnect()
        _ = a.testLinkCount
        radioA.sent.compactMap { MeshTestDecode.toRadioFragment($0)?.fragment }
            .forEach { radioB.deliverHopPacket(from: 100, payload: $0) }
        _ = b.testLinkCount
        XCTAssertEqual(sinkB.downs, [oldRemote])
        XCTAssertEqual(sinkB.ups.count, 2)
        XCTAssertNotEqual(sinkB.ups[1].link, oldRemote)
        a.stop()
        b.stop()
    }

    func testIncomingDropDoesNotReply() {
        let radio = FakeRadio()
        let sink = RecordingSink()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        bearer.sink = sink
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let peer = Data(repeating: 1, count: 16)
        func deliver(_ session: UInt8) {
            let frame = MeshFrame.hello(myId: peer, isGreater: false, session: session)
            for fragment in meshFragment(frame, msgId: UInt16(session))! {
                radio.deliverHopPacket(from: 42, payload: fragment)
            }
            _ = bearer.testLinkCount
        }
        deliver(1)
        let old = sink.ups[0].link
        radio.clearSent()
        deliver(0)
        XCTAssertEqual(sink.downs, [old])
        XCTAssertTrue(radio.sent.isEmpty)
        bearer.stop()
    }

    func testReconnectFencesOldWritesAndChangesSession() {
        let radio = FakeRadio()
        let sink = RecordingSink()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        bearer.sink = sink
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        let first = MeshTestDecode.frame(to: MESH_BROADCAST_ADDR, in: radio.sent)!
        let peer = Data(repeating: 1, count: 16)
        for fragment in meshFragment(MeshFrame.hello(myId: peer, isGreater: false), msgId: 50)! {
            radio.deliverHopPacket(from: 42, payload: fragment)
        }
        _ = bearer.testLinkCount
        let oldLink = sink.ups[0].link
        radio.clearSent()
        radio.deferWrites = true
        bearer.send(Data([99]), on: oldLink)
        _ = bearer.testLinkCount
        radio.fireDisconnect()
        radio.fireConnect()
        _ = bearer.testLinkCount
        radio.flush()
        let frames = MeshTestDecode.allFrames(radio.sent)
        XCTAssertFalse(frames.contains { $0.body.first == M_DATA })
        let second = frames.first { $0.body.first == M_HELLO }!.body
        XCTAssertNotEqual(first[MESH_HELLO_SESSION_OFFSET], second[MESH_HELLO_SESSION_OFFSET])
        XCTAssertEqual(sink.downs, [oldLink])
        bearer.stop()
    }

    func testChangedIdentityAndCloseEmitCorrectHello() {
        let radio = FakeRadio()
        let sink = RecordingSink()
        let bearer = MeshtasticBearer(myId: Data(repeating: 0x80, count: 16), radio: radio)
        bearer.sink = sink
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        func deliver(_ id: UInt8, session: UInt8, msgId: UInt16) {
            let frame = MeshFrame.hello(
                myId: Data(repeating: id, count: 16), isGreater: false, session: session)
            for fragment in meshFragment(frame, msgId: msgId)! {
                radio.deliverHopPacket(from: 42, payload: fragment)
            }
            _ = bearer.testLinkCount
        }
        deliver(1, session: 1, msgId: 1)
        let old = sink.ups[0].link
        radio.clearSent()
        deliver(1, session: 1, msgId: 2)
        XCTAssertTrue(radio.sent.isEmpty)
        deliver(2, session: 1, msgId: 3)
        XCTAssertEqual(sink.downs, [old])
        XCTAssertEqual(sink.ups.count, 2)
        XCTAssertEqual(MeshTestDecode.allFrames(radio.sent).count, 1)
        radio.clearSent()
        bearer.close(sink.ups[1].link)
        _ = bearer.testLinkCount
        let drop = MeshTestDecode.frame(to: 42, in: radio.sent)!
        XCTAssertEqual(drop[MESH_HELLO_SESSION_OFFSET], 0)
        bearer.stop()
    }

    func testDroppingBearerStopsAndReleasesConnectedRadio() {
        final class Counter { var stops = 0 }
        final class Radio: MeshtasticRadio, MeshRadioPort {
            var onConnect: ((UInt64) -> Void)?
            var onDisconnect: ((UInt64) -> Void)?
            var onFromRadio: ((UInt64, [UInt8]) -> Void)?
            var session: MeshRadioSession?
            let counter: Counter
            init(_ counter: Counter) { self.counter = counter }
            func start() {
                session = MeshRadioSession(port: self)
                onConnect?(1)
            }
            func stop() {
                counter.stops += 1
                session?.close()
                session = nil
            }
            func send(toRadio bytes: [UInt8], generation: UInt64) {}
            func write(_ bytes: [UInt8]) -> Bool { true }
            func read() -> Bool { true }
            func schedule(delayMs: Int, action: @escaping () -> Void) {}
            func received(_ bytes: [UInt8]) {}
            func failed() {}
        }
        let counter = Counter()
        weak var released: Radio?
        do {
            let radio = Radio(counter)
            released = radio
            var bearer: MeshtasticBearer? = MeshtasticBearer(
                myId: Data(repeating: 1, count: 16), radio: radio)
            bearer?.start()
            _ = bearer?.testLinkCount
            _ = bearer?.testLinkCount
            bearer = nil
        }
        XCTAssertEqual(counter.stops, 1)
        XCTAssertNil(released)
    }

    func testSessionDoesNotRetainPort() {
        weak var released: Port?
        var session: MeshRadioSession?
        do {
            let port = Port()
            released = port
            session = MeshRadioSession(port: port)
        }
        XCTAssertNil(released)
        session?.close()
        session = nil
    }

    func testHostBluetoothKeyMustBeNonempty() {
        XCTAssertEqual(MeshtasticBearer.missingHostKey([:]), "NSBluetoothAlwaysUsageDescription")
        XCTAssertEqual(
            MeshtasticBearer.missingHostKey(["NSBluetoothAlwaysUsageDescription": " "]),
            "NSBluetoothAlwaysUsageDescription")
        XCTAssertNil(
            MeshtasticBearer.missingHostKey(["NSBluetoothAlwaysUsageDescription": "Find radios"]))
    }

    func testRestartedPeerGetsNewLink() {
        let local = Data([0x80] + [UInt8](repeating: 0, count: 15))
        let peer = Data([1] + [UInt8](repeating: 0, count: 15))
        let radio = FakeRadio()
        let sink = RecordingSink()
        let bearer = MeshtasticBearer(myId: local, radio: radio)
        bearer.sink = sink
        bearer.start()
        _ = bearer.testLinkCount
        radio.fireConnect()
        _ = bearer.testLinkCount
        func deliver(_ session: UInt8) {
            let hello = MeshFrame.hello(myId: peer, isGreater: false, session: session)
            for frag in meshFragment(hello, msgId: UInt16(session))! {
                radio.deliverHopPacket(from: 42, payload: frag)
            }
            _ = bearer.testLinkCount
        }
        deliver(1)
        let old = sink.ups[0].link
        deliver(2)
        XCTAssertEqual(sink.downs, [old])
        XCTAssertEqual(sink.ups.count, 2)
        XCTAssertNotEqual(sink.ups[1].link, old)
        bearer.stop()
    }
}
