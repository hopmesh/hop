import Foundation
import HopContract
import XCTest

@testable import HopBearerBle

final class CentralVisitTests: XCTestCase {
    private let token = UUID()
    private let id = UUID()
    private let first = Data(repeating: 1, count: 16)
    private let second = Data(repeating: 2, count: 16)
    private var linked = Set<Data>()
    private var clock = 1_000.0

    private func core() -> CentralCore {
        CentralCore(
            myId: Data(repeating: 9, count: 16), now: { self.clock }, jitter: { 0 },
            appInBackground: { false }, haveLinkTo: { self.linked.contains($0) },
            haveLinkToPrefix: { prefix in self.linked.contains { $0.prefix(6) == prefix } })
    }

    func testLinkedFirstStillVisitsSecondAndQuarantineExpires() {
        let c = core()
        linked.insert(first)
        _ = c.discovered(id, advPrefix: nil)
        XCTAssertTrue(c.instancesFound(id, count: 2).contains(.readInstance(id, index: 0)))
        XCTAssertTrue(
            c.readEndpointValue(id, psm: 128, peerId: first).contains(.readInstance(id, index: 1)))
        XCTAssertTrue(
            c.readEndpointValue(id, psm: 129, peerId: second).contains(.openL2CAP(id, psm: 129)))
        _ = c.channelOpened(id, token: token)
        _ = c.dialerLinkUp(id, peer: second, token: token)
        linked.insert(second)
        clock += BACKOFF_QUARANTINE_S - 0.001
        XCTAssertEqual(c.discovered(id, advPrefix: nil), [])
        clock += 0.001
        XCTAssertTrue(c.discovered(id, advPrefix: nil).contains(.discoverServices(id)))
    }

    func testFailedReadSkipsAndAbortRotates() {
        let c = core()
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 2)
        XCTAssertTrue(c.instanceReadFailed(id).contains(.readInstance(id, index: 1)))
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        _ = c.channelOpened(id, token: token)
        XCTAssertNil(c.failCount[id.uuidString])
        _ = c.dialerLinkUp(id, peer: second, token: token)
        clock += BACKOFF_QUARANTINE_S
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 2)
        _ = c.dialTimeoutFired(id)
        _ = c.readDrained(id)
        clock += 3
        _ = c.discovered(id, advPrefix: nil)
        XCTAssertTrue(c.instancesFound(id, count: 2).contains(.readInstance(id, index: 1)))
    }

    func testDuplicateAndCap() {
        let c = core()
        linked.insert(first)
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 99)
        for index in 0..<8 {
            let effects = c.readEndpointValue(id, psm: 128, peerId: first)
            XCTAssertFalse(effects.contains(.openL2CAP(id, psm: 128)))
            if index < 7 { XCTAssertTrue(effects.contains(.readInstance(id, index: index + 1))) }
        }
        XCTAssertTrue(c.retained.contains(id))
        _ = c.disconnected(id)
        XCTAssertFalse(c.retained.contains(id))
    }

    func testTwoLinksAndServiceChange() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 2)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        _ = c.channelOpened(id, token: token)
        _ = c.dialerLinkUp(id, peer: first, token: token)
        _ = c.dialerLinkUp(id, peer: second, token: token)
        XCTAssertEqual(c.dialerLinkClosed(id, peer: first, token: token, wasUp: true), [])
        XCTAssertTrue(c.servicesChanged(id).contains(.discoverServices(id)))
        _ = c.instancesFound(id, count: 0)
        XCTAssertTrue(
            c.dialerLinkClosed(id, peer: second, token: token, wasUp: true).contains(
                .cancelConnection(id)))
        XCTAssertEqual(c.disconnected(id), [])
    }

    func testPrefixMismatchChargesDeviceAndPeerFailuresAreSeparate() {
        let c = core()
        _ = c.discovered(id, advPrefix: first.prefix(6))
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        for attempt in 0..<4 {
            _ = c.channelOpenFailed(id)
            if attempt < 3 { _ = c.readEndpointValue(id, psm: 129, peerId: second) }
        }
        XCTAssertNotNil(c.failCount[hex(first.prefix(6))])
        XCTAssertNotNil(c.peerFailCount[hex(second.prefix(6))])
        XCTAssertNil(c.peerFailCount[hex(first.prefix(6))])
    }

    func testPeerFailureSurvivesSuccessfulDeviceVisitAndDoesNotBlockSibling() {
        let c = core()
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 2)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        for attempt in 0..<4 {
            _ = c.channelOpenFailed(id)
            if attempt < 3 { _ = c.readEndpointValue(id, psm: 128, peerId: first) }
        }
        XCTAssertTrue(
            c.readEndpointValue(id, psm: 129, peerId: second).contains(.openL2CAP(id, psm: 129)))
        _ = c.channelOpened(id, token: token)
        XCTAssertNil(c.failCount[id.uuidString])
        XCTAssertEqual(c.peerFailCount[hex(first.prefix(6))], 1)
        XCTAssertNil(c.peerFailCount[hex(second.prefix(6))])
    }

    func testZeroPsmAndDisconnectedAwaitingHello() {
        let c = core()
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 2)
        XCTAssertTrue(
            c.readEndpointValue(id, psm: 0, peerId: first).contains(.readInstance(id, index: 1)))
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        _ = c.channelOpened(id, token: token)
        XCTAssertEqual(c.disconnected(id), [])
        XCTAssertEqual(c.peerFailCount[hex(second.prefix(6))], 1)
        XCTAssertEqual(c.dialerLinkClosed(id, peer: second, token: token, wasUp: false), [])
        XCTAssertEqual(c.peerFailCount[hex(second.prefix(6))], 1)
    }

    func testServiceChangeDuringVisitRunsAfterOpen() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        XCTAssertEqual(c.servicesChanged(id), [])
        XCTAssertTrue(c.channelOpened(id, token: token).contains(.discoverServices(id)))
    }

    func testAbandonedOpenCannotBeReplacedUntilCallback() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 2)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        _ = c.dialTimeoutFired(id)
        clock += BACKOFF_QUARANTINE_S
        XCTAssertEqual(c.discovered(id, advPrefix: nil), [])
        XCTAssertTrue(c.isAbandonedOpen(id))
        XCTAssertEqual(c.openDrained(id), [])
        XCTAssertTrue(c.discovered(id, advPrefix: nil).contains(.discoverServices(id)))
        XCTAssertFalse(c.isAbandonedOpen(id))
    }

    func testClosingDeviceWaitsForDisconnectBeforeRedial() {
        let c = core()
        linked.insert(first)
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 1)
        XCTAssertTrue(
            c.readEndpointValue(id, psm: 128, peerId: first).contains(.cancelConnection(id)))
        XCTAssertEqual(c.discovered(id, advPrefix: second.prefix(6)), [])
        XCTAssertEqual(c.disconnected(id), [])
        XCTAssertTrue(c.discovered(id, advPrefix: second.prefix(6)).contains(.connect(id)))
    }

    func testTimedOutReadDrainsBeforeServiceRefresh() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 2)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        XCTAssertEqual(c.servicesChanged(id), [])
        _ = c.dialTimeoutFired(id)
        XCTAssertEqual(c.discovered(id, advPrefix: nil), [])
        XCTAssertTrue(c.readDrained(id).contains(.discoverServices(id)))
        XCTAssertEqual(c.readDrained(id), [])
    }

    func testStaleLinkCallbacksCannotRemoveReplacement() {
        let c = core()
        let replacement = UUID()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        _ = c.disconnected(id)
        clock += 3
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: replacement)
        XCTAssertEqual(c.dialerLinkUp(id, peer: first, token: token), [])
        XCTAssertEqual(c.peerFailCount[hex(first.prefix(6))], 1)
        XCTAssertEqual(c.dialerLinkClosed(id, peer: first, token: token, wasUp: false), [])
        XCTAssertTrue(
            c.dialerLinkClosed(id, peer: first, token: replacement, wasUp: false).contains(
                .cancelConnection(id)))
        XCTAssertEqual(c.peerFailCount[hex(first.prefix(6))], 2)
    }

    func testPeerFailuresExpireWithoutDeviceFailures() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        _ = c.dialerLinkClosed(id, peer: first, token: token, wasUp: false)
        _ = c.disconnected(id)
        clock += LOST_S + 3
        _ = c.discovered(id, advPrefix: nil)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 129, peerId: second)
        _ = c.channelOpened(id, token: token)
        _ = c.dialerLinkClosed(id, peer: second, token: token, wasUp: false)
        XCTAssertNil(c.peerFailCount[hex(first.prefix(6))])
        XCTAssertEqual(c.peerFailCount[hex(second.prefix(6))], 1)
    }

    func testInvalidationWaitsForTimedOutDiscoveryCallback() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.channelOpened(id, token: token)
        _ = c.servicesChanged(id)
        c.discoveryStarted(id)
        XCTAssertEqual(c.servicesChanged(id), [])
        _ = c.dialTimeoutFired(id)
        XCTAssertEqual(c.discovered(id, advPrefix: nil), [])
        XCTAssertTrue(c.discoveryArrived(id)?.contains(.discoverServices(id)) == true)
    }

    func testAbandonedOpenClearedOnDisconnect() {
        let c = core()
        _ = c.restore(id, isConnected: true)
        _ = c.instancesFound(id, count: 1)
        _ = c.readEndpointValue(id, psm: 128, peerId: first)
        _ = c.dialTimeoutFired(id)
        XCTAssertTrue(c.isAbandonedOpen(id))
        _ = c.disconnected(id)
        XCTAssertFalse(c.isAbandonedOpen(id))
        XCTAssertEqual(c.openDrained(id), [])
    }
}
