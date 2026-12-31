// The parts desk: a technician in a basement reserves a part from their van's stock list.
//
// `servePartsDesk` answers on one runtime and `orderParts` calls it from another. Register whatever
// bearers your app uses on each runtime and keep calling `pump()`; these calls do not change.

import Foundation
import Hop

struct Order: Codable {
    let id: String
    let part: String
    let qty: Int
}

struct Receipt: Codable {
    let part: String
    let qty: Int
    let left: Int
}

struct Refusal: Codable {
    let error: String
}

/// An actor, because handlers for different requests run concurrently.
actor PartsDesk {
    private var stock = ["belt-a42": 5]
    private var placed: [String: Receipt] = [:]  // order id -> answer, so a repeat is not reserved twice

    func reserve(_ order: Order) throws -> HopReply {
        if let receipt = placed[order.id] { return try .json(201, receipt) }
        let left = stock[order.part] ?? 0
        if order.qty > left { return try .json(409, Refusal(error: "only \(left) left")) }
        stock[order.part] = left - order.qty
        let receipt = Receipt(part: order.part, qty: order.qty, left: left - order.qty)
        placed[order.id] = receipt
        return try .json(201, receipt)
    }
}

/// The server side. Hand the server's `runtime.node.contactCode` to whoever orders.
public func servePartsDesk(on runtime: HopRuntime) {
    let desk = PartsDesk()
    runtime.on("parts/orders") { request in try await desk.reserve(request.json()) }
}

/// The client side: reserve 2 belts, then 4 more, and describe each answer.
public func orderParts(from code: String, on runtime: HopRuntime) async throws -> [String] {
    var lines: [String] = []
    for (id, qty) in [("van-7-1", 2), ("van-7-2", 4)] {
        let reply = try await runtime.request(
            to: code, service: "parts/orders", method: "reserve",
            json: Order(id: id, part: "belt-a42", qty: qty))
        if reply.status == 201 {
            let receipt: Receipt = try reply.json()
            lines.append("201 reserved \(receipt.qty) x \(receipt.part), \(receipt.left) left")
        } else {
            let refusal: Refusal = try reply.json()
            lines.append("\(reply.status) \(refusal.error)")
        }
    }
    return lines
}
