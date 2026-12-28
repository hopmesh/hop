// Value-semantics coverage for the driver's UI models. These are the invariants SwiftUI relies on:
//
//   • Peer identity is the 32-byte address, NOT the name, so a rename (identify/presence update) does
//     not churn list diffing / navigation (the comment on Peer.== spells this out). Equality + hashing
//     must key on address only.
//   • HpsTopic.writable gates the compose box: a channel (anyone writes) or a service we host.
//   • HpsMsgRow is Codable (it is persisted to channels.json), so it must round-trip losslessly.
//
// All pure value types, no node/radio, so they run headlessly on macOS.

import XCTest
import Foundation
@testable import HopDriver

final class ModelTests: XCTestCase {

    private func addr(_ b: UInt8) -> Data { Data(repeating: b, count: 32) }

    // MARK: Peer. Identity is the address; name/metadata do not affect equality or hashing.

    func testPeersWithSameAddressAreEqualRegardlessOfName() {
        let a = HopBearer.Peer(address: addr(0x01), name: "Alice", hops: 0)
        let b = HopBearer.Peer(address: addr(0x01), name: "Alice (renamed)", hops: 3, active: false,
                               platform: "android", app: "Other")
        XCTAssertEqual(a, b, "same address -> same peer, even after a rename or metadata change")
        XCTAssertEqual(a.hashValue, b.hashValue, "equal peers must hash equal (Set/Dictionary key stability)")
    }

    func testPeersWithDifferentAddressesDiffer() {
        let a = HopBearer.Peer(address: addr(0x01), name: "Same", hops: 0)
        let b = HopBearer.Peer(address: addr(0x02), name: "Same", hops: 0)
        XCTAssertNotEqual(a, b, "different address -> different peer even with the same name")
    }

    func testPeerIdIsItsAddress() {
        let p = HopBearer.Peer(address: addr(0x07), name: "n", hops: 1)
        XCTAssertEqual(p.id, addr(0x07), "Identifiable id is the raw address")
    }

    func testPeerDedupesByAddressInASet() {
        // A Set keyed on Peer must collapse two sightings of one address (different names/hops) to one.
        let set: Set<HopBearer.Peer> = [
            HopBearer.Peer(address: addr(0x09), name: "first", hops: 0),
            HopBearer.Peer(address: addr(0x09), name: "second", hops: 2),
            HopBearer.Peer(address: addr(0x0A), name: "other", hops: 0),
        ]
        XCTAssertEqual(set.count, 2, "one entry per distinct address")
    }

    func testIdentityMoveRetainsHistoryAfterPartialReplay() {
        let old = addr(1)
        let new = addr(2)
        let peer = HopBearer.Peer(address: old, name: "Alice", hops: 1)
        let first = HopBearer.Message(
            peer: "Alice", text: "first", incoming: true,
            peerAddr: old, inboxId: addr(3))
        let second = HopBearer.Message(
            peer: "Alice", text: "second", incoming: false,
            peerAddr: old, bundleId: addr(4))
        let moved = HopBearer.moveIdentity(
            old: old, new: new, contacts: [old: peer],
            messages: [first, second])
        XCTAssertNil(moved.0[old])
        XCTAssertEqual(moved.0[new]?.name, "Alice")
        XCTAssertEqual(moved.1.map(\.text), ["first", "second"])
        XCTAssertTrue(moved.1.allSatisfy { $0.peerAddr == new })
        let replay = HopBearer.moveIdentity(
            old: old, new: new, contacts: [old: peer],
            messages: moved.1)
        XCTAssertEqual(replay.0.count, 1)
        XCTAssertEqual(replay.1.map(\.text), ["first", "second"])
        XCTAssertTrue(replay.1.allSatisfy { $0.peerAddr == new })
    }

    // MARK: HpsTopic.writable. Channel OR a service we host.

    func testChannelIsAlwaysWritable() {
        let t = HopBearer.HpsTopic(host: addr(0x01), path: "chat", isChannel: true, hosting: false)
        XCTAssertTrue(t.writable, "a channel is writable by anyone")
    }

    func testHostedServiceIsWritable() {
        let t = HopBearer.HpsTopic(host: addr(0x01), path: "svc", isChannel: false, hosting: true)
        XCTAssertTrue(t.writable, "a service we host is writable by us")
    }

    func testSubscribedServiceIsNotWritable() {
        let t = HopBearer.HpsTopic(host: addr(0x01), path: "svc", isChannel: false, hosting: false)
        XCTAssertFalse(t.writable, "a service we only follow is read-only")
    }

    // MARK: HpsMsgRow. Codable round-trip (persisted to channels.json).

    func testHpsMsgRowCodableRoundTrip() throws {
        let row = HopBearer.HpsMsgRow(path: "room/1", sender: addr(0x22), text: "gm", at: 1_725_000_000_000)
        let data = try JSONEncoder().encode(row)
        let back = try JSONDecoder().decode(HopBearer.HpsMsgRow.self, from: data)
        XCTAssertEqual(back.path, "room/1")
        XCTAssertEqual(back.sender, addr(0x22))
        XCTAssertEqual(back.text, "gm")
        XCTAssertEqual(back.at, 1_725_000_000_000)
    }
}
