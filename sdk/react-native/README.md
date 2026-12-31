# @hop-mesh/react-native

Run a **Hop** mesh node inside a React Native app. Hop is a delay-tolerant, untraceable-by-default mesh
messenger: peers exchange forward-secret messages directly over local transports (BLE, LAN) and via
relays, with no phone number, no account, and no central server that can see who is talking to whom.

This package is the **cross-platform client SDK**. One TypeScript API sits over the two native Hop
client SDKs, so your JavaScript talks to the same protocol core on both platforms:

- **iOS**: the Swift SDK and iOS XCFramework slices.
- **Android**: the Kotlin SDK and native libraries for four ABIs.

The protocol, the crypto, and the wire format all live in that native core; this package only marshals
values across the React Native bridge and gives you an idiomatic, promise-based surface.

## Installation

Install the package from the [Hop release](https://github.com/hopmesh/hop/releases) by its address. It
is not on the npm registry. Replace `X.Y.Z` with the release version:

```sh
VERSION=X.Y.Z
npm install "https://github.com/hopmesh/hop/releases/download/v$VERSION/hop-mesh-react-native-$VERSION.tgz"
```

npm saves that address in `package.json`. It saves the address and a SHA-512 hash of the file in
`package-lock.json`, and `npm ci` refuses a file that does not match the hash. To upgrade, run the same
command with the new version. Your imports still name `@hop-mesh/react-native`.

The release file has a GitHub build attestation that names the commit and the workflow it came from.
To check it, sign in to the [GitHub CLI](https://cli.github.com) and run:

```sh
gh release download "v$VERSION" --repo hopmesh/hop --pattern "hop-mesh-react-native-$VERSION.tgz"
gh attestation verify "hop-mesh-react-native-$VERSION.tgz" --repo hopmesh/hop \
  --signer-workflow hopmesh/hop/.github/workflows/release.yml --source-ref "refs/tags/v$VERSION"
```

For a checkout build, stage the native artifacts first as described in the
[quickstart](https://github.com/hopmesh/hop/blob/main/docs/react-native-quickstart.md).

React Native 0.77.3 or newer is required. The package requires a native build and cannot run in Expo Go.

### iOS

The minimum iOS version is 16. Run `pod install` in the app's iOS directory. Autolinking adds the
`HopMesh` pod, which contains the Swift sources and XCFramework.

Add a nonempty `NSBluetoothAlwaysUsageDescription` to the app's Info.plist for BLE. For LAN, add
`_hoplan._tcp` to `NSBonjourServices` and provide `NSLocalNetworkUsageDescription`.

### Android

The module requires minSdk 29 and Kotlin 2.2.10 or newer. It packages `libhop.so` for four ABIs and
uses JNA from Maven Central.

For an AGP 9 host using this module, set `android.builtInKotlin=false` and `android.newDsl=false`
in `android/gradle.properties`, as HopDemo does.

Request Bluetooth scan, connect, and advertise permissions at runtime on API 31 and newer. On API 29
and 30, the host app declares and requests `ACCESS_FINE_LOCATION`. When both device and target are
API 37 or newer, request `ACCESS_LOCAL_NETWORK` for LAN. A bearer missing a host key or permission
starts disabled. On Android, grant the permission and call `setBearerEnabled`. On iOS, add the key and
restart the app so the bearer is registered.

## Quick start

```ts
import { Hop, bytesToUtf8 } from "@hop-mesh/react-native";

// A fresh, in-memory identity. Use Hop.open({ dbPath }) for a persistent on-device store,
// or Hop.open({ dbPath, key }) to encrypt that store at rest with a keystore key.
const node = await Hop.ephemeral();
await node.setName("Ada");

// Receive: start the pump, then subscribe. Inbox items repeat until you accept them.
await node.start();
node.onMessage(async (msg) => {
  console.log(`from ${msg.from}: ${bytesToUtf8(msg.body)}`);
  await node.acceptInbox(msg.id);
});

// Send an untraceable message to a base58 address.
const peerAddress = "..."; // theirs, shared out of band
const bundleId = await node.send({ to: peerAddress, body: "hello mesh" });
if (bundleId) {
  const status = await node.status(bundleId);
  console.log(status.delivered ? "delivered" : `relayed to ${status.relayed}`);
}

// Your own address, to share out of band.
console.log(await node.address());
```

### Requests and replies

Serve a service with `node.on`, and call one with `node.request`. What the handler returns is the
reply.

```ts
import { Hop } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
node.on("time", () => new Date().toISOString()); // register, then start
await node.start();
```

This is the whole parts desk: one phone holds the stock and a technician's phone reserves from it. The
two need a path to each other, such as BLE range or the same LAN.

<!-- example: examples/orders.ts -->
```ts
// Parts desk: a technician in a basement reserves a part from their van's stock list. Run
// `serveParts` on the phone that holds the stock, then pass its contact code to `orderParts` on the
// technician's phone.

import { Hop, reply, type HopNode } from "@hop-mesh/react-native";

interface Order {
  id: string;
  part: string;
  qty: number;
}

export async function serveParts(): Promise<HopNode> {
  const stock: Record<string, number> = { "belt-a42": 5 };
  const placed = new Map<string, object>(); // order id -> receipt, so a repeat is not reserved twice
  const server = await Hop.ephemeral();

  server.on("parts/orders", (req) => {
    const { id, part, qty } = req.json<Order>();
    if (!placed.has(id)) {
      const left = stock[part] ?? 0;
      if (qty > left) return reply(409, { error: `only ${left} left` });
      stock[part] = left - qty;
      placed.set(id, { part, qty, left: stock[part] });
    }
    return reply(201, placed.get(id));
  });

  await server.start();
  console.log(`contact code: ${await server.contactCode()}`);
  return server;
}

export async function orderParts(code: string): Promise<void> {
  const client = await Hop.ephemeral();
  await client.start();
  for (const [id, qty] of [["van-7-1", 2], ["van-7-2", 4]] as const) {
    const body = { id, part: "belt-a42", qty };
    const res = await client.request({ to: code, service: "parts/orders", method: "reserve", body });
    const answer = res.json();
    console.log(res.status, answer.error ?? `reserved ${answer.qty} x ${answer.part}, ${answer.left} left`);
  }
  await client.close();
}
```

`orderParts` prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

What a handler returns, or resolves:

| Return | Reply |
|---|---|
| text, bytes or a JSON value | status 200 |
| `reply(status, body)` | that status |
| nothing | status 204 |

- A handler may be `async` and may call `node.request`. It runs once per request while in progress.
- Delivery is at least once, so make a handler safe to repeat, as the order id does above.
- A handler that throws gets three attempts (at once, after one pump interval, then 1 s later). The
  caller then gets 500 with body `the handler failed`. The error is logged on your device, never sent.
- A service with no handler gets 404 `no such service` after 2 seconds, once you have at least one
  handler. If you also use `onServiceRequest`, those requests are yours to answer.
- Register handlers before `start()`, so no request arrives ahead of them.

What the caller gets:

- Any reply, including 404, 409 and 500, resolves as `{ status, from, body, text(), json() }`.
- No reply within `timeoutMs` (15 s by default) rejects with `HopTimeoutError`, which carries
  `requestId`. The request is **not** cancelled: it may still be delivered and handled.
- A request that cannot be sent rejects at once.

`to` is a contact code, a base58 address or a raw 32-byte address.

```ts
import { Hop, HopTimeoutError } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
await node.start();
const code = "hop2:..."; // theirs, shared out of band
try {
  const res = await node.request({ to: code, service: "time", method: "get", timeoutMs: 5000 });
  console.log(res.status, res.text());
} catch (error) {
  if (!(error instanceof HopTimeoutError)) throw error;
  console.log("no reply yet", error.requestId);
}
```

To answer a one-way message, use `node.reply`. It sends a new message to the sender; nothing on the
wire links the two.

```ts
import { Hop, bytesToUtf8 } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
await node.start();
node.onMessage(async (msg) => {
  if (bytesToUtf8(msg.body) === "ping") await node.reply(msg, "pong");
  await node.acceptInbox(msg.id);
});
```

### Moving bytes: the bearer seam

The client SDK owns the protocol but not the radios. To actually transmit, drive a transport from your
app: subscribe to `onOutgoing` to get packets the core wants sent, and feed inbound bytes back with
`bytesReceived`. Bring links up and down as peers connect and disconnect.

```ts
import { Hop } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
node.onOutgoing(({ link, bytes }) => myTransport.send(link, bytes));
await node.linkUp(linkId, "dialer", relayUrl); // use the actual URL for a relay link
myTransport.onData((link, bytes) => node.bytesReceived(link, bytes));
await node.linkDown(linkId);                  // the peer went away
```

Pass the relay URL for relay links so the SDK uses a throwaway identity. Omitting it selects an
identified link and exposes the node's permanent address to that peer. For ordinary peer links,
omit the relay URL.

The native bridge registers BLE and LAN when the host meets their requirements. LoRa starts disabled.
Use `await node.loraRadios(8000)` to discover Meshtastic radios, then
`await node.setLoraRadio(radio.id)` to select one and enable LoRa. Pass `null` to disable LoRa and
forget the selection. Android requires a bonded radio and Bluetooth permissions; iOS requires the
Bluetooth usage description and uses CoreBluetooth peripheral identifiers.

### hops:// by hand

`on` and `request` are built on these calls, which stay available when you want the request ids:

```ts
import { Hop, bytesToUtf8 } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
await node.start();
const svc = "..."; // the service's base58 address

node.onServiceRequest(async (req) => {
  await node.sendServiceResponse({ to: req.from, forRequestId: req.requestId, status: 200, body: "pong" });
});

const requestId = await node.sendServiceRequest({ to: svc, service: "echo", method: "GET", args: "ping" });
node.onServiceResponse(async (res) => {
  if (res.status === 200) console.log(bytesToUtf8(res.body));
  await node.acceptServiceResponse(res.forRequestId);
});
```

### hps:// group chat and broadcast channels

A group message here is not one-to-one fan-out and not a multicast bundle. It is a single
content-key-encrypted, per-writer-signed publication, flooded once, so posting to three hundred members
costs what posting to three does. Membership, invites and revocation are properties of the topic's key
handoff, never of the delivery.

A **channel** is group chat: every member holds the shared content key and writes, and each post is
signed by the writer's own identity so readers see a verified sender. A **service** is broadcast: only
the host can produce a post subscribers will verify, even if the read key leaks.

```ts
import { Hop, bytesToUtf8 } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
await node.start();

// Host a channel. Access is "open" | "requestToJoin" | "invite"; visibility is "private" | "discoverable".
// A channel resolves an EMPTY Uint8Array (it has no service signing key); a service resolves its public
// verify key. null means the register failed, which is not the same thing.
await node.hpsRegister("town/square", "channel", "requestToJoin", "discoverable");

// Join someone else's topic, then post to it.
await node.hpsSubscribe(hostAddress, "town/square");
await node.hpsPublish("town/square", "hello channel");

// Receive. Publications repeat on every poll until you accept them, exactly like the inbox.
const rawHps = node.onHpsMessage(async (msg) => {
  console.log(`${msg.path} <- ${msg.sender}: ${bytesToUtf8(msg.body)}`);
  await node.acceptHpsMessage(msg.id);
});

// Alternatively, use typed records. Remove the raw consumer so it cannot accept frames first.
rawHps.remove();
node.onHpsEnvelope({ path: "town/square" }, async (event) => {
  await saveRecord(event.type, event.value);
}, (error) => console.error(error));
await node.hpsPublishEnvelope("town/square", { type: "reaction", value: { emoji: "like" } });

// Batching is bounded. A false return means the caller must retry after flushing.
const batch = node.hpsBatcher("town/square", { maxCount: 20, maxDelayMs: 100, maxQueued: 100 });
const reaction = { type: "reaction", value: { emoji: "like" } };
if (!batch.push(reaction)) {
  await batch.flush();
  if (!batch.push(reaction)) throw new Error("batch is still full");
}

// Invites are take-and-clear, not accept-to-remove: persist what this hands you or it is gone.
node.onHpsInvite((inv) => saveInvite(inv));
await node.hpsAcceptInvite(inv.host, inv.path);

// Hosting a requestToJoin topic: approve or deny, and revoke by rotating the key without them.
for (const requester of await node.hpsPending("town/square")) await node.hpsApprove("town/square", requester);
await node.hpsRekey("town/square", "", [addressToRevoke]);
```

`hpsMyTopics()` rebuilds your topic list from the node's own store at startup, and `hpsBrowse()` finds
discoverable topics on the mesh. Only topics hosted by apps holding the same app secret are ever
surfaced, so one app's channels are invisible to another's.

### Relays: a pool, not one URL

A single hardcoded relay URL is a single point of failure. Offer the node every endpoint you know and
let it score them:

```ts
import { Hop } from "@hop-mesh/react-native";

const node = await Hop.ephemeral();
await node.relayAdd("wss://relay.example/hop");   // `configured` defaults to true: an operator choice
const url = await node.relayNext();               // the one to dial now, or null
if (url) await node.relayReport(url, true);       // scores it: success clears backoff, failure extends it
```

`relayNext()` resolving null is two different states, and a UI must tell them apart. With a non-zero
`(await node.relayPool()).total` it means every candidate is currently backed off: show that, and retry,
because the backoff always eventually recovers. With a zero total the pool is simply empty, which is what
`relayAdd` fixes.

## API

- `Hop.ephemeral()`, `Hop.withSecret(secret)`, `Hop.open({ dbPath, secret?, appSecret?, key? })` create a `HopNode`.
- `HopNode`: `address()`, `secret()`, `setName()`, `subscribe()`, `publishPrekey()`, `isSecured()`,
  `send()`, `sendTo()`, `reply()`, `status()`, `acceptInbox()`, `on()`/`request()`, the
  `sendServiceRequest`/`sendServiceResponse` surface, the hps:// surface (`hpsRegister`/`hpsSubscribe`/`hpsPublish`/`acceptHpsMessage`,
  `hpsInvite`/`hpsAcceptInvite`/`hpsDeclineInvite`/`hpsLeave`, the host controls
  `hpsPending`/`hpsApprove`/`hpsDeny`/`hpsRekey`/`hpsReach`/`hpsMembers`, and
  `hpsMyTopics`/`hpsBrowse`), the relay pool (`relayAdd`/`relayNext`/`relayReport`/`relayPool`), the
  bearer seam (`linkUp`/`linkDown`/`bytesReceived`), `start()`/`stop()`, the
  `onMessage`/`onServiceRequest`/`onServiceResponse`/`onOutgoing`/`onHpsMessage`/`onHpsInvite`
  subscriptions, and `close()`.
- `reply(status, body)` builds a handler's non-200 reply; `HopTimeoutError` is a request that got no
  reply in time.
- `HopAddress.toBase58(bytes)` / `HopAddress.fromBase58(text)` convert between raw 32-byte addresses and
  their base58 form.

Addresses are base58 strings; message bodies accept a `Uint8Array` or a UTF-8 string; ids are
`Uint8Array`s. See the TypeScript types for the full surface.

## Compatibility

The module uses the classic React Native bridge, which runs on both the old and the New Architecture
(via the interop layer). React Native 0.77.3 or newer is required.

## License

Apache-2.0. See [LICENSE.md](./LICENSE.md).
