<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">@hop-mesh/endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Node service.</b><br>
  An Express/Fastify-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://www.npmjs.com/package/@hop-mesh/endpoint"><img src="https://img.shields.io/npm/v/@hop-mesh/endpoint?color=6ea8fe&label=npm" alt="npm"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/node-%E2%89%A518-6ea8fe" alt="node >=18">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`@hop-mesh/endpoint` is the **server side**: your Node service becomes a first-class address on the mesh, so
senders hand messages straight to it. Self-host is an import, not an ops project. No inbound port to
open to the world, no bearer tokens to rotate, no message queue to run: the sender identity is
authenticated by the ratchet, and delivery is durable and store-and-forward.

## Install

```sh
npm install @hop-mesh/endpoint
```

Install the matching `libhop` native library from the [Hop release](https://github.com/hopmesh/hop/releases).
For example, on x86-64 Linux, replace `X.Y.Z` with the package version:
 
```sh
VERSION=X.Y.Z
mkdir -p hop-native
gh release download "v$VERSION" --repo hopmesh/hop \
  --pattern 'libhop-x86_64-unknown-linux-gnu.tar.gz' --dir hop-native
tar -xzf hop-native/libhop-x86_64-unknown-linux-gnu.tar.gz -C hop-native
export HOP_LIBDIR="$PWD/hop-native/lib"
```

Choose the archive for your platform and architecture when using another target.

## Quick start

A parts desk: a technician in a basement reserves a part from their van's stock. The server:

<!-- example: examples/orders_server.mjs -->
```js
import { HopEndpoint } from '@hop-mesh/endpoint'
import { listen } from '@hop-mesh/endpoint/tcp'

const stock = { 'belt-a42': 5 }
const placed = new Map() // order id -> answer, so a repeat is not reserved twice
const server = new HopEndpoint()

server.on('parts/orders', (req, reply) => {
  const { id, part, qty } = req.json()
  if (!placed.has(id)) {
    const left = stock[part] ?? 0
    if (qty > left) return reply(409, { error: `only ${left} left` })
    stock[part] = left - qty
    placed.set(id, { part, qty, left: stock[part] })
  }
  reply(201, placed.get(id))
})

await listen(server, Number(process.env.PORT || 9944))
console.log(`contact code: ${server.contactCode}`)
```

The client, given the contact code the server printed:

<!-- example: examples/orders_client.mjs -->
```js
import { HopEndpoint } from '@hop-mesh/endpoint'
import { dial } from '@hop-mesh/endpoint/tcp'

const [code, host = 'localhost', port = '9944'] = process.argv.slice(2)
const client = new HopEndpoint()
dial(client, host, Number(port))

for (const [id, qty] of [['van-7-1', 2], ['van-7-2', 4]]) {
  const res = await client.request(code, 'parts/orders', 'reserve', { id, part: 'belt-a42', qty })
  const answer = res.json()
  console.log(res.status, answer.error ?? `reserved ${answer.qty} x ${answer.part}, ${answer.left} left`)
}
client.close()
```

```sh
node examples/orders_server.mjs                    # prints: contact code: hop2:...
node examples/orders_client.mjs <contact code>     # in another shell
# 201 reserved 2 x belt-a42, 3 left
# 409 only 3 left
```

## Replying

A handler that takes only the request returns its reply. A body on its own is status 200; returning
nothing is 204. Bodies are strings, bytes, or anything with a JSON form.

```js
import { HopEndpoint } from '@hop-mesh/endpoint'

const server = new HopEndpoint()
server.on('time', () => new Date().toISOString())
```

A handler that takes `(req, reply)` chooses the status, with `reply(status, body)`, now or later; its
return value is ignored. The first reply wins and a second one throws.

- A handler runs once per request while it is in progress, and may be `async` and call `request`.
- A handler that throws or rejects is tried 3 times (at once, next tick, 1 s later), then the caller
  gets 500 `the handler failed`. The exception stays local: listen with `server.on('error', fn)`,
  otherwise it is logged.
- A service nobody registered answers 404 `no such service` after 2 s, unless you listen for
  `unhandled` and answer yourself.

## Calling

`request(destination, service, method, args, { timeoutMs })` takes a contact code, a base58 address or
a raw address. It resolves with `{ status, body, from, text, json() }` for any status, including 404,
409 and 500. It rejects at once if nothing could be sent, and with `HopTimeoutError` after `timeoutMs`
(default 15 s). A timeout does not cancel the request; `requestId` names it.

```js
import { HopEndpoint, HopTimeoutError } from '@hop-mesh/endpoint'
import { dial } from '@hop-mesh/endpoint/tcp'

const client = new HopEndpoint()
dial(client, 'localhost', 9944)

try {
  const res = await client.request(process.argv[2], 'time', 'now')
  console.log(res.status, res.text)
} catch (error) {
  if (!(error instanceof HopTimeoutError)) throw error
  console.log('no answer yet for request', error.requestId.toString('hex'))
}
client.close()
```

One server holds at most 64 unanswered requests from one caller; keep fewer than that in flight.

## One-way messages

```js
import { HopEndpoint, connectInProcess } from '@hop-mesh/endpoint'

const server = new HopEndpoint()
const client = new HopEndpoint()
connectInProcess(server, client)

server.on('message', (message) => {
  message.reply(`re: ${message.body}`) // a new one-way message to the sender
  message.accept() // remove the durable copy
})
client.on('message', (message) => {
  console.log(message.body.toString()) // re: hello
  message.accept()
  server.close()
  client.close()
})

client.send(server.contactCode, 'hello')
```

A message you do not `accept()` is not emitted again until the process restarts.

## Delay tolerance

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `new HopEndpoint()` runs an in-memory
node whose state is ephemeral to the process lifetime. For restart durability across crashes or redeploys,
pass `dbPath:` (and optionally `dbKey:` for SQLCipher encryption-at-rest) along with a persisted `key:`:

```js
import fs from 'node:fs'
import { HopEndpoint } from '@hop-mesh/endpoint'

// Persistent across process restarts:
const server = new HopEndpoint({
  dbPath: '/var/lib/hop/service.db',
  key: fs.readFileSync('/etc/hop/identity.key'),
})
```

It works when the peer is offline, and there is no auth layer to bolt on, the identity is cryptographic.
## Reachable by name (WSS + discovery)

Make your endpoint reachable at `myaddress.com` with no new port and no DNS records beyond a plain `A`.
Wire the WSS bearer and the discovery route into your existing HTTPS server in one call:

```js
import fs from 'node:fs'
import https from 'node:https'
import { HopEndpoint } from '@hop-mesh/endpoint'

const hop = new HopEndpoint({ dbPath: './hop.db' })
const server = https.createServer({ key: fs.readFileSync('tls.key'), cert: fs.readFileSync('tls.crt') })
hop.attach(server, { publicUrl: 'wss://myaddress.com/_hop' }) // serves GET /.well-known/hop + wss /_hop
server.listen(443)
```

`attach` must run before `server.listen()`. It installs raw-socket admission and one absolute TLS plus
HTTP-header deadline before Node allocates or parses a Hop upgrade. Servers configured with an HTTP
header limit above Node's documented 16 KiB default are rejected instead of being silently weakened.

A client reaches it by name, verified end to end:

```js
import { HopEndpoint } from '@hop-mesh/endpoint'

const client = new HopEndpoint()
const address = await client.dialByName('https://myaddress.com') // WebPKI + self-certifying reach record
const res = await client.request(address, 'parts/orders', 'reserve', { id: 'van-7-1', part: 'belt-a42', qty: 2 })
console.log(res.status, res.json())
client.close()
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms
it. Spoof the `A` record or MITM the lookup and the attacker still cannot forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## How it maps to the core

The endpoint is a `hop-core` node in "host a mailbox" mode, over the same C ABI every Hop SDK binds,
with zero core changes:

| Endpoint          | libhop C ABI                                              |
| ----------------- | --------------------------------------------------------- |
| `hop.on(svc, fn)` | `hop_subscribe` + `hop_poll_service_requests`             |
| `reply(status,b)` | `hop_send_service_response`                               |
| `hop.request(…)`  | `hop_send_service_request` + durable response poll/accept |
| `hop.send(…)`     | `hop_send_message` + durable inbox poll/accept            |
| Internet bearer   | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

```sh
npm test              # raw ABI round-trip + in-process + real-TCP, all must pass
node examples/orders_server.mjs   # the parts desk above, with orders_client.mjs
node examples/echo.mjs        # the hop.on / reply DX in-process
node examples/tcp.mjs         # the same over a real TCP Internet bearer
node examples/discovery.mjs   # the full reachable-by-name chain (HTTPS + WSS)
```

## Status

The handler/reply surface, the client `request()`, the in-process/TCP/WSS bearers, base58 addressing,
and discovery are built and tested. HNS name publish/resolve, delegated endpoint keys, and multi-tenant
hosting are on the roadmap (each is an SDK-level follow-up, not a core change).

## The Hop family

`@hop-mesh/endpoint` is one of several SDKs over the same C ABI. Same surface, your language:
[node](https://www.npmjs.com/package/@hop-mesh/endpoint) ·
[python](https://pypi.org/project/hop-endpoint/) ·
[go](https://github.com/hopmesh/hop-sdk-go) ·
[ruby](https://rubygems.org/gems/hop-endpoint) ·
[crystal](https://github.com/hopmesh/hop-sdk-crystal) ·
[iyi](https://github.com/hopmesh/hop-sdk-iyi) ·
[elixir](https://hex.pm/packages/hop_endpoint).
The protocol core is libhop / [hop-mesh-core](https://crates.io/crates/hop-mesh-core).
The in-tree crate is hop-core, published under the hop-mesh- prefix. libhop is the C ABI it
exposes, not a separate release.

## License

[Apache-2.0](./LICENSE.md), embed it freely. The protocol core it binds (`hop-core`) is
also Apache-2.0.
