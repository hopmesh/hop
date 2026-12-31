<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">Hop for Apple</h1>

<p align="center">
  <b>Run a real Hop node on iOS and macOS.</b><br>
  The Swift client SDK for the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI, shipped as a prebuilt xcframework.
</p>

<p align="center">
  <a href="https://swift.org/package-manager/"><img src="https://img.shields.io/badge/SwiftPM-compatible-F05138" alt="SwiftPM"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/swift-5.9%2B-F05138" alt="swift 5.9+">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person you meant. Held, never dropped.

This is the **Apple client SDK**: it runs a genuine Hop node *on the device*, so a phone is a first-class
peer that relays for everyone else. `HopNode` is a thin, type-safe Swift face over `libhop` (the same C
ABI every Hop SDK binds), with identity, forward secrecy, and the untraceable send path already inside.
The Rust core rides along as a prebuilt static library in an xcframework, so the whole stack builds and
links for iOS devices and macOS with no manual `-L`/`-l` flags.

## Install

### Swift Package Manager

Add the package in Xcode (File > Add Package Dependencies), or depend on the `Hop` product in
`Package.swift`:

```swift
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.macOS(.v13), .iOS(.v16)],
    dependencies: [.package(url: "https://github.com/hopmesh/hop-sdk-apple.git", from: "0.2.0")],
    targets: [.target(name: "MyApp", dependencies: [.product(name: "Hop", package: "hop-sdk-apple")])]
)
```

The published manifest uses the immutable `v0.2.0/libhop.xcframework.zip` release URL and its SwiftPM
checksum. That archive is produced by the protected canonical native-artifact workflow, carries an
architecture manifest with per-slice SHA-256 values, and is verified again before the SDK release is
created.

For local development in the standalone package, run
`python3 install-local-xcframework.py --version v0.2.0`, then temporarily use `Package.local.swift` as
`Package.swift` while building. The installer applies the same signature, digest, checksum, and slice
checks as the release job. In the monorepo, `./build-xcframework.sh` remains the source-build path.
The published manifest never consults environment variables or silently selects local files.

### CocoaPods

One line. `CHop` and `HopContract` come with it, resolved from trunk:

```ruby
platform :ios, '16.0'

target 'MyApp' do
  pod 'HopSDK'
end
```

```swift
import Hop
```

**The pod is `HopSDK`, the module is `Hop`**, and the mismatch is deliberate rather than an oversight.
CocoaPods builds each pod into an archive named after the pod, so a pod called `Hop` produces `libHop.a`,
while the compiled core the `CHop` pod vendors is `libhop.a`. macOS volumes are case-insensitive by
default, so those are the same file name, and `-l` resolves by name against an ordered search path. Both
outcomes were measured: with the wrapper's directory first, CocoaPods' own `-l"hop"` picked up the Swift
wrapper and every core symbol stayed undefined; adding the core by explicit path as well linked the
wrapper twice and failed with 129 duplicate Swift symbols. `HopSDK` produces `libHopSDK.a`, which cannot
collide, and `s.module_name = "Hop"` keeps `import Hop` identical to the SwiftPM product. So the Podfile
says `HopSDK` and your source never mentions it.

Three pods, one per SwiftPM target, because CocoaPods compiles one pod into one module and the SDK's own
sources do `import CHop` and `import HopContract`. Folding them together would collapse both into the
`Hop` module and break those imports, so packaging would have dictated a change to shipping source.
`HopSDK` depends on the other two by exact version, and you never name them.

`HopSDK` is a static framework (`s.static_framework = true`). The Hop symbols live in the static
`libhop.a` that `CHop` vendors, and a dynamic framework does not absorb a static dependency, so under
`use_frameworks!` the link ended in undefined symbols. Static is also what the SwiftPM product does.
You do not have to configure anything for this; it is recorded here because it is the reason
`use_frameworks!` works.

## Quick start

```swift
import Foundation
import Hop

// A device-local identity with storage encrypted at rest (SQLCipher, keyed from the Keychain).
guard let node = HopNode.openKeyed(dbPath: dbURL.path, key: keychainKey) else { return }
node.setName("Ada's iPhone")

// Advance the clock and publish a prekey so peers can open a forward-secret session with you.
node.tick(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
node.publishPrekey()

// Send an untraceable, end-to-end-encrypted message to a 32-byte address.
let dst = HopAddress.fromBase58("7Yc9…")!
node.send(to: dst, body: Data("meet at the ridge".utf8), requestAck: true)

// Polling is non-destructive. Accept only after your app has persisted the message.
node.pollInbox { msg in
    print(HopAddress.base58(msg.from), String(decoding: msg.body, as: UTF8.self))
    if appStore.save(msg) { node.acceptInbox(msg.id) }
}
```

`send(to:)` is the untraceable path (§39): the address is sealed, not on the wire. Use `sendTo(peer:)`
for a directed send to a peer you're connected to, `node.reply(to: msg, body:)` to answer a message
(a new one-way message to its sender; nothing on the wire links the two), and `HopRuntime.on` /
`request` below for `hops://` request/response.

## Requests and replies

`HopRuntime` pairs a node with your bearers. Answer a request by returning the reply, and call an
endpoint with the contact code it gave you. Both work as long as your loop keeps calling `pump()`.
These calls are on `main` and ship in 0.2.0.

```swift
import Foundation
import Hop

/// `runtime` already has your bearers registered and started.
func run(_ runtime: HopRuntime) -> Task<Void, Never> {
    Task {
        while !Task.isCancelled {
            runtime.tick(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
            runtime.pump()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

// The endpoint. `runtime.node.contactCode` is what it hands out.
func serveTime(on runtime: HopRuntime) {
    runtime.on("time") { _ in HopReply(ISO8601DateFormatter().string(from: Date())) }
}

// The caller.
func askTime(_ code: String, on runtime: HopRuntime) async {
    do {
        let reply = try await runtime.request(to: code, service: "time", method: "get")
        print(reply.status, reply.text ?? "")
    } catch HopRequestError.timeout(let requestId) {
        // Not cancelled: the request stays on its way.
        print("no reply yet for", requestId.map { String(format: "%02x", $0) }.joined())
    } catch {
        print("not sent:", error.localizedDescription)
    }
}
```

- **Handlers** get the `HopServiceRequest` (`text`, `json()`, `method`, `from`). Return a `HopReply`:
  `HopReply("text")` or `HopReply(data)` is 200, `try .json(201, value)` or `HopReply(409, "why")` sets
  the status, and `nil` is 204. A handler may await, including another `request`. Handlers for
  different requests run concurrently, so keep shared state in an actor.
- **Delivery is at least once.** A handler that throws is tried 3 times, then the caller gets 500 (the
  error stays on your device). A value that cannot be encoded is 500 at once. A restart replays what was
  not answered, so make repeats harmless.
- **The caller** gets every reply, 404 and 500 included, as a `HopReply`. No reply within `timeout`
  (default 15 s) throws `HopRequestError.timeout(requestId:)`; a late reply is then accepted and dropped.
  An address the node does not know throws `HopError` at once. The destination is a contact code, a
  base58 address or the raw 32 bytes.
- **Unknown services** are answered 404 `no such service` after 2 seconds, once you have any handler.
- **Polling by hand still works.** The runtime reads the request queue only after `on`, and takes only
  the responses to its own `request` calls. After `on`, leave requests to the runtime, and accept only
  responses you sent yourself.

### A parts desk

A technician reserves a part from their van's stock list. This is
[`Examples/Orders.swift`](./Examples/Orders.swift), which the package tests run over two runtimes: call
`servePartsDesk` on the endpoint and `orderParts` with its contact code, and you get
`201 reserved 2 x belt-a42, 3 left` then `409 only 3 left`.

<!-- example: Examples/Orders.swift -->
```swift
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
```

## The bearer seam

A node moves opaque bytes; a **bearer** (BLE, LAN, relay) owns the radio and nothing else. The core owns
all crypto, framing, and routing. Wire a bearer to the node with four calls:

```swift
import Hop

node.linkUp(linkId, role: .dialer)                 // a connection came up (you dialed it)
node.bytesReceived(linkId, inboundFrame)           // frames the radio delivered, straight in
node.drainOutgoing { link, frame in radio.send(link, frame) }  // ship queued frames out
node.linkDown(linkId)                              // the connection dropped
```

`HopContract` (a pure-Swift product, no `libhop`) carries the `Bearer` / `LinkSink` / `BearerManager`
contract and the link multiplexer, so a bearer package can depend on the contract without double-linking
the Rust core.

## What the node gives you

- **Forward secrecy by default.** Device-to-device content is Double-Ratchet sealed; `isSecured(_:)`
  tells you whether a session is live.
- **Untraceable by default.** `send(to:)` puts no addresses on the wire; the bundle id is its own
  integrity check.
- **Durable and offline-first.** Messages are stored and forwarded, so a send works when the peer is
  gone and lands later.
- **Encrypted at rest.** `openKeyed` runs SQLCipher over the on-device store; `open` uses plain SQLite
  behind file protection.
- **Identity you own.** `secret` exports the 32-byte identity to stash in the Keychain; restore with
  `HopNode.with(secret:)` or `open(dbPath:secret:)`.

## Status

Prototype. The node surface, the bearer seam, base58 addressing, the `hops://` request/response path,
and encrypted-at-rest storage are built and tested (`swift test` in this package). Iterating in the open;
the wire format and ABI are versioned and asserted at load, so a mismatched build fails loudly instead of
drifting.

## The Hop family

Same node, your language. The SDKs:
[node](https://www.npmjs.com/package/@hop-mesh/endpoint) ·
[python](https://pypi.org/project/hop-endpoint/) ·
[go](https://github.com/hopmesh/hop-sdk-go) ·
[ruby](https://rubygems.org/gems/hop-endpoint) ·
[crystal](https://github.com/hopmesh/hop-sdk-crystal) ·
[iyi](https://github.com/hopmesh/hop-sdk-iyi) ·
[elixir](https://hex.pm/packages/hop_endpoint) ·
[apple](https://github.com/hopmesh/hop-sdk-apple) ·
android.
The protocol core:
[hop-mesh-core](https://crates.io/crates/hop-mesh-core) /
libhop /
[@hop-mesh/wasm](https://www.npmjs.com/package/@hop-mesh/wasm).
The in-tree crate is hop-core, published under the hop-mesh- prefix. The Android SDK is not published
yet, and libhop is the C ABI it exposes, not a separate release.

## License

[Apache-2.0](./LICENSE.md), embed it freely. The protocol core it binds (`hop-core`) is
also Apache-2.0.
