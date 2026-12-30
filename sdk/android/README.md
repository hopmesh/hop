<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">Hop for Android</h1>

<p align="center">
  <b>Run a real Hop node on Android.</b><br>
  The Kotlin client SDK for the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI, packaged as a Maven AAR.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/kotlin-2.4-7f52ff" alt="kotlin 2.4">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person you meant. Held, never dropped.

This is the **Android client SDK**: it runs a genuine Hop node *on the device*, so a phone is a first-class
peer that relays for everyone else. `HopNode` is a thin, type-safe Kotlin face over `libhop` (the same C
ABI every Hop SDK binds) via JNA, with identity, forward secrecy, and the untraceable send path already
inside. The AAR bundles the native `libhop.so` for every ABI, so there's no NDK build to wire up.

Each release is built from the canonical native-artifact workflow, not from files left on a mirror
runner. `build-aar.sh` verifies the signed source-SHA manifest and independently hashed archives for
`arm64-v8a`, `armeabi-v7a`, `x86`, and `x86_64` before producing the AAR. The Maven publication includes
Prefab metadata and `hop.h`, JNA as an AAR runtime dependency, sources and documentation jars, a full
POM, SHA-256/SHA-512 sidecars, optional in-memory PGP signing, and GitHub provenance attestations.
The release gate verifies the canonical workflow's attached GitHub OIDC SLSA bundle even when the
canonical repository plan does not provide hosted attestation storage.

## Package availability

The source and package pipeline is ready: it publishes the exact standalone export to a clean temporary
Maven repository, resolves the AAR from a separate Android Gradle Plugin application, merges its manifest
and native ABI slices, and assembles an APK offline. Public v0.0.1 publication remains post-merge external state.
This source tree does not assert that a public Maven coordinate or GitHub release exists yet.

## Install after publication

```kotlin
// build.gradle.kts
dependencies {
    implementation("sh.hopme:hop:0.0.1")
}
```

## Quick start

`HopNode` is `AutoCloseable` (it owns the native handle), so drive it inside `use { }`:

```kotlin
import android.util.Log
import sh.hopme.HopNode
import sh.hopme.HopAddress

// A device-local identity with storage encrypted at rest (SQLCipher, keyed from the Android Keystore).
HopNode.openKeyed(dbPath, keystoreKey)!!.use { node ->
    node.setName("Ada's Pixel")

    // Advance the clock and publish a prekey so peers can open a forward-secret session with you.
    node.tick(System.currentTimeMillis())
    node.publishPrekey()

    // Send an untraceable, end-to-end-encrypted message to a 32-byte address.
    val dst = HopAddress.fromBase58("7Yc9…")!!
    node.send(dst, body = "meet at the ridge".toByteArray(), requestAck = true)

    // Polling is non-destructive. Accept only after your app has persisted the message.
    node.pollInbox { msg ->
        Log.d("hop", "${HopAddress.base58(msg.from)}: ${String(msg.body)}")
        if (appStore.save(msg)) node.acceptInbox(msg.id)
    }
}
```

`send(...)` is the untraceable path (§39): the address is sealed, not on the wire. Use `sendTo(...)` for
a directed send to a connected peer.

## Serve and call

`HopRuntime` ties a node to its bearers, and serves and calls `hops://` requests for you. A handler
returns the reply, and a caller only needs the contact code it was given. This is
[`examples/Orders.kt`](./examples/Orders.kt), a parts desk, which `gradle test` runs. It reads JSON with
`org.json`, which Android already ships.

<!-- example: examples/Orders.kt -->
```kotlin
// The parts desk: a technician in a basement reserves a part from their van's stock list.
//
// `servePartsDesk` answers on one runtime and `orderParts` calls it from another. `main` runs both in
// one process over a `Wire`. In an app, register your BLE, LAN or relay bearers instead and keep
// calling `tick` and `pump`; the other calls do not change.

import org.json.JSONObject
import sh.hopme.Bearer
import sh.hopme.HopNode
import sh.hopme.HopReply
import sh.hopme.HopRole
import sh.hopme.HopRuntime
import sh.hopme.LinkSink

/** The server side. Give `desk.node.contactCode()` to whoever orders. */
fun servePartsDesk(desk: HopRuntime) {
    val stock = mutableMapOf("belt-a42" to 5)
    val placed = mutableMapOf<String, String>() // order id -> answer, so a repeat is not reserved twice

    // Handlers share one background thread, so the maps need no lock.
    desk.on("parts/orders") { request ->
        val order = JSONObject(request.text)
        val id = order.getString("id")
        val part = order.getString("part")
        val qty = order.getInt("qty")

        placed[id]?.let { return@on HopReply(201, it) }
        val left = stock[part] ?: 0
        if (qty > left) return@on HopReply(409, JSONObject().put("error", "only $left left").toString())

        stock[part] = left - qty
        val receipt = JSONObject().put("part", part).put("qty", qty).put("left", left - qty).toString()
        placed[id] = receipt
        HopReply(201, receipt)
    }
}

/** The client side: reserve 2 belts, then 4 more, and describe each answer. */
fun orderParts(van: HopRuntime, code: String, print: (String) -> Unit, done: () -> Unit) {
    fun order(id: String, qty: Int, next: () -> Unit) {
        val body = JSONObject().put("id", id).put("part", "belt-a42").put("qty", qty).toString()
        van.request(code, "parts/orders", "reserve", body) { result ->
            result.onSuccess { reply ->
                val answer = JSONObject(reply.text)
                print(
                    if (reply.status == 201) {
                        "201 reserved ${answer.getInt("qty")} x ${answer.getString("part")}, ${answer.getInt("left")} left"
                    } else {
                        "${reply.status} ${answer.getString("error")}"
                    },
                )
                next()
            }.onFailure {
                print(it.message ?: it.toString())
                done()
            }
        }
    }
    // One after the other: the second answer depends on what the first one left.
    order("van-7-1", 2) { order("van-7-2", 4, done) }
}

/** Stands in for a radio: two bearers that hand each other their bytes. */
private class Wire(private val role: HopRole) : Bearer {
    override var sink: LinkSink? = null
    override val transportName = "Wire"
    lateinit var far: Wire
    override fun start() {
        sink?.linkUp(1, role, ByteArray(0))
    }
    override fun stop() {
        sink?.linkDown(1)
    }
    override fun send(bytes: ByteArray, link: Long) {
        far.sink?.linkBytes(1, bytes)
    }
}

fun partsDesk(print: (String) -> Unit) {
    HopNode.ephemeral().use { deskNode ->
        HopNode.ephemeral().use { vanNode ->
            val desk = HopRuntime(deskNode)
            val van = HopRuntime(vanNode)
            val deskWire = Wire(HopRole.ACCEPTOR)
            val vanWire = Wire(HopRole.DIALER)
            deskWire.far = vanWire
            vanWire.far = deskWire
            desk.register(deskWire)
            van.register(vanWire)
            desk.start()
            van.start()

            var finished = false
            servePartsDesk(desk)
            orderParts(van, deskNode.contactCode(), print) { finished = true }

            while (!finished) {
                val now = System.currentTimeMillis()
                desk.tick(now)
                van.tick(now)
                desk.pump()
                van.pump()
                Thread.sleep(10)
            }
            desk.stop()
            van.stop()
        }
    }
}

fun main() = partsDesk(::println)
```

It prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

**The handler.** It runs off the pump, on one background thread unless you pass `handlerExecutor`, so it
may block and may call `request` itself. A body on its own is status 200 and `null` is 204. One that
throws gets three attempts, then the caller gets 500 with `the handler failed`; the exception goes to
`runtime.onError`, never to the caller. Once any handler is registered, a request for a service with
none is answered 404 after two seconds. Delivery is at least once, so key repeats on something like the
order id.

**The caller.** `request` returns the request id and calls back once, from inside `pump()`, so keep
pumping. Any reply, 404 and 500 included, is a success. No reply within `timeoutMs` (15 seconds unless
you say) is a `HopTimeoutException` carrying that id. The request is not cancelled: it is stored and
forwarded, and can still be answered. An unknown address throws at once and sends nothing.

If you poll `pollServiceRequests` and `pollServiceResponses` yourself, that keeps working: the runtime
reads requests only after `on`, and takes only the replies to its own `request` calls.

A one-way message can be answered too. `reply` sends a new message to the sender; nothing on the wire
links it to the first one.

```kotlin
import sh.hopme.HopNode

fun acknowledge(node: HopNode) {
    node.pollInbox { message ->
        node.reply(message, "got it")
        node.acceptInbox(message.id)
    }
}
```

## The bearer seam

A node moves opaque bytes; a **bearer** (BLE, LAN, or relay) owns the transport and nothing else. The core
owns all crypto, framing, and routing. Wire a bearer to the node with four calls:

```kotlin
import sh.hopme.HopRole

node.linkUp(linkId, HopRole.DIALER)                       // a connection came up (you dialed it)
node.bytesReceived(linkId, inboundFrame)                  // frames the radio delivered, straight in
node.drainOutgoing { link, frame -> radio.send(link, frame) }  // ship queued frames out
node.linkDown(linkId)                                     // the connection dropped
```

## What the node gives you

- **Forward secrecy by default.** Device-to-device content is Double-Ratchet sealed; `isSecured(...)`
  tells you whether a session is live.
- **Untraceable by default.** `send(...)` puts no addresses on the wire; the bundle id is its own
  integrity check.
- **Durable and offline-first.** Messages are stored and forwarded, so a send works when the peer is
  gone and lands later.
- **Encrypted at rest.** `openKeyed` runs SQLCipher over the on-device store; `open` uses plain SQLite
  behind the app sandbox.
- **Identity you own.** `secret()` exports the 32-byte identity to stash in the Keystore; restore with
  `HopNode.withSecret(...)` or `HopNode.open(dbPath, secret)`.

## Status

Prototype. The node surface, the bearer seam, base58 addressing, the `hops://` request/response path,
and encrypted-at-rest storage are built and tested (`gradle test` against a built `libhop`). Iterating in
the open; the wire format and ABI are versioned and asserted at load, so a mismatched build fails loudly
instead of drifting.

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
