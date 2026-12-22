import Foundation
import XCTest

@testable import HopBearerMeshtastic

final class MeshRadioSessionTests: XCTestCase {
    final class Port: MeshRadioPort {
        var outstanding: String?
        var writes: [[UInt8]] = []
        var receivedCount = 0
        var failures = 0
        var timer: (() -> Void)?
        func write(_ bytes: [UInt8]) -> Bool {
            precondition(outstanding == nil)
            outstanding = "write"
            writes.append(bytes)
            return true
        }
        func read() -> Bool {
            precondition(outstanding == nil)
            outstanding = "read"
            return true
        }
        func schedule(delayMs: Int, action: @escaping () -> Void) {
            XCTAssertEqual(delayMs, 10_000)
            timer = action
        }
        func received(_ bytes: [UInt8]) { receivedCount += 1 }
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
