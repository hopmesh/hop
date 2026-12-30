<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">Hop for Compose Multiplatform</h1>

<p align="center">
  <b>One Kotlin codebase. A mesh messenger on Android, Desktop, and iOS.</b><br>
  The Compose UI SDK for the <a href="https://hopme.sh">Hop</a> mesh: a reactive client and drop-in composables over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/kotlin-2.4-7f52ff" alt="kotlin 2.4">
  <img src="https://img.shields.io/badge/compose-multiplatform-4285f4" alt="compose multiplatform">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person you meant. Held, never dropped.

`sdk/android` gives you a raw `HopNode`. **This** gives you the layer above it: a reactive `HopClient` that
runs the node's tick loop for you and publishes an immutable `HopClientState` as a `StateFlow`, plus
Compose Multiplatform composables (`HopConversationScreen`, `HopMessageList`, `HopMessageComposer`,
`HopConversationList`, `HopAddressChip`) that render it. Write your messenger UI once; run it on Android,
Desktop, and iOS.

## The one idea: the engine seam

The SDK depends on a single interface, `HopEngine`, never on any one native binding. On the JVM that
engine is the JNA `HopNode` (bundled adapter, `JnaHopEngine`); on iOS you supply an adapter over the Apple
xcframework. Everything else, the reactive client, the state reducer, and every composable, is pure
`commonMain`. That is why the whole SDK is unit-tested with no native library present, against an in-memory
fake engine.

```
Compose composables  ->  HopClient (StateFlow + inbox Flow)  ->  HopEngine  ->  libhop
      you write               the SDK runs the loop            the seam       the node
```

## Quick start (shared code)

```kotlin
import androidx.compose.runtime.Composable
import sh.hopme.compose.HopAddress
import sh.hopme.compose.HopConversationScreen
import sh.hopme.compose.HopEngine
import sh.hopme.compose.rememberHopClient

@Composable
fun Chat(engine: HopEngine, peer: HopAddress) {
    val client = rememberHopClient(engine) // starts the loop, stops it when this leaves composition
    HopConversationScreen(client, peer)
}
```

`rememberHopClient` binds a `HopClient` to the composition: it starts the tick loop and closes the engine
on dispose. `HopConversationScreen` is batteries-included (history + composer); or compose your own screen
from `client.state` (a `StateFlow<HopClientState>`) and `client.inbox` (a hot `Flow` of new arrivals).

## Sending

```kotlin
import sh.hopme.compose.HopAddress
import sh.hopme.compose.HopClient
import sh.hopme.compose.HopSendResult

suspend fun meet(client: HopClient, peer: HopAddress) {
    when (val r = client.sendText(peer, "meet at the ridge")) {
        is HopSendResult.Accepted -> Unit // shown immediately as "sending", then advances on its own
        is HopSendResult.Rejected -> println(r.reason)
    }
}
```

The message appears in `state` optimistically as `HopDelivery.Pending`, and the loop advances it to
`Relayed` then `Delivered` as acks come back. `send(...)` is the untraceable path: no address on the wire.

`client.reply(message, body)` answers a message. It is a new one-way message to the sender; nothing on the
wire links it to the original.

```kotlin
import sh.hopme.compose.HopClient

suspend fun acknowledge(client: HopClient) {
    client.inbox.collect { message -> client.reply(message, "re: ${message.text}") }
}
```

## Requests

Ask a service a question and suspend until it answers. You need only the contact code you were given:

```kotlin
import sh.hopme.compose.HopClient

suspend fun serverTime(client: HopClient, code: String): String =
    client.request(code, "time", "now").text
```

The caller always gets one of three things:

- **A reply**, as a `HopReply` with `status`, `body` and `text`. A 404 or 500 is a reply, not an exception.
- **A `HopTimeoutException`** after `timeoutMs` (15 s by default), carrying the `requestId`. The request is
  not cancelled: the mesh still carries it. A reply that arrives later is dropped.
- **A `HopRequestException`** at once, if the request cannot be sent or the client stops.

This SDK calls services; it does not serve them. The client must be running, and your app supplies the
bearers that connect the node. A request body is a `String` or a `ByteArray`.

A whole example, [`examples/Orders.kt`](./examples/Orders.kt), reserves parts at a parts desk that reserves
each order id once, so a retry is safe:

<!-- example: examples/Orders.kt -->
```kotlin
// A technician reserves a part from their van's stock list: two calls to the `parts/orders` service of a
// parts desk, whose contact code they were given. Run it with a started HopClient.

package sh.hopme.compose.examples

import sh.hopme.compose.HopClient
import sh.hopme.compose.HopTimeoutException

suspend fun reserveParts(client: HopClient, code: String, print: (String) -> Unit = ::println) {
    for ((id, qty) in listOf("van-7-1" to 2, "van-7-2" to 4)) {
        val order = """{"id":"$id","part":"belt-a42","qty":$qty}"""
        try {
            val reply = client.request(code, "parts/orders", "reserve", order)
            val error = field(reply.text, "error")
            val answer = error ?: "reserved ${field(reply.text, "qty")} x ${field(reply.text, "part")}, " +
                "${field(reply.text, "left")} left"
            print("${reply.status} $answer")
        } catch (e: HopTimeoutException) {
            // Not cancelled: the desk may still get it. It answers a repeated order id the same way.
            print("no answer yet for $id")
        }
    }
}

// One flat JSON field, to keep the example free of a JSON dependency. Use your JSON library in an app.
private fun field(json: String, name: String): String? =
    Regex("\"$name\"\\s*:\\s*\"?([^\",}]*)").find(json)?.groupValues?.get(1)
```

Against a parts desk with five belts it prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Wiring the engine

### Android / Desktop (JVM)

Bring a `HopNode` from the `sh.hopme:hop` node SDK (`sdk/android` in the Hop monorepo) and wrap it
with the ready-made adapter in [`examples/jvm/JnaHopEngine.kt`](./examples/jvm/JnaHopEngine.kt) (copy it
into your app; it is shipped as an example so the library itself stays binding-neutral):

```kotlin
import sh.hopme.HopNode
import sh.hopme.compose.HopEngine
import sh.hopme.compose.examples.jvm.JnaHopEngine

fun engine(dbPath: String, keystoreKey: ByteArray): HopEngine {
    val node = HopNode.openKeyed(dbPath, keystoreKey)!! // encrypted at rest
    node.setName("Ada's Pixel")
    return JnaHopEngine(node) // hand to rememberHopClient
}
```

### iOS

The Apple node lives in the [`sdk/apple`](https://github.com/hopmesh/hop-sdk-apple) xcframework your app
already links. Implement `HopEngine` as a thin adapter over your Swift Hop node (the same handful of
forwarding calls `JnaHopEngine` makes on the JVM) and pass it to `rememberHopClient`. Nothing above the
seam changes. `learnContactCode`, `sendRequest` and `pollResponses` have default bodies, so an adapter
written earlier still compiles; override all three to make requests.

## What you get

- **Reactive, not polled.** `HopClient` owns the tick loop; you observe `StateFlow<HopClientState>`.
  Conversations are grouped by peer and ordered for you; the reducer is the single source of truth.
- **Optimistic sends with live delivery.** Outbound messages render instantly and advance through
  `Pending -> Relayed -> Delivered` as the node reports status.
- **Cross platform for real.** The client, the state, and every composable are `commonMain`. Only the wall
  clock and the JVM engine adapter are platform code.
- **Testable without a device.** The `HopEngine` seam means the whole reactive surface is verified against
  a fake engine (`gradle allTests`), no libhop required.

## Status

Prototype. The reactive client, the pure state reducer, the value types, and the Compose composables are
built and unit-tested against a fake engine (`gradle allTests`, no native library needed). The engine
adapters are app-supplied examples: `examples/jvm/JnaHopEngine.kt` for Android and Desktop over the
`sh.hopme:hop` node SDK, and an Apple-xcframework adapter on iOS. Iterating in the open.

## The Hop family

Same node, your language. The SDKs:
[node](https://www.npmjs.com/package/@hop-mesh/endpoint) &middot;
[python](https://pypi.org/project/hop-endpoint/) &middot;
[go](https://github.com/hopmesh/hop-sdk-go) &middot;
[ruby](https://rubygems.org/gems/hop-endpoint) &middot;
[crystal](https://github.com/hopmesh/hop-sdk-crystal) &middot;
[iyi](https://github.com/hopmesh/hop-sdk-iyi) &middot;
[elixir](https://hex.pm/packages/hop_endpoint) &middot;
[apple](https://github.com/hopmesh/hop-sdk-apple) &middot;
android &middot;
compose.
The protocol core:
[hop-mesh-core](https://crates.io/crates/hop-mesh-core) /
libhop /
[@hop-mesh/wasm](https://www.npmjs.com/package/@hop-mesh/wasm).
The in-tree crate is hop-core, published under the hop-mesh- prefix. The Android and Compose SDKs are
not published yet, and libhop is the C ABI it exposes, not a separate release.

## License

[Apache-2.0](./LICENSE.md), embed it freely. The protocol core it binds (`hop-core`) is
also Apache-2.0.
