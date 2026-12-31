<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop-endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Crystal service.</b><br>
  A Sinatra/Rails-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://github.com/hopmesh/hop-sdk-crystal/tags"><img src="https://img.shields.io/github/v/tag/hopmesh/hop-sdk-crystal?color=333333&label=shard&sort=semver" alt="shard"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/crystal-%E2%89%A51.15-6ea8fe" alt="crystal >=1.15">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop-endpoint` is the **server side**: your Crystal service becomes a first-class address on the mesh, so
senders hand messages straight to it. Self-host is an import, not an ops project. No inbound port to open
to the world, no bearer tokens to rotate, no message queue to run: the sender identity is authenticated
by the ratchet, and delivery is durable and store-and-forward. **Zero shards**: Crystal binds libhop
directly with `lib`, and the WSS bearer plus discovery ride the stdlib.

## Install

Add it to `shard.yml`, then `shards install`:

```yaml
dependencies:
  hop-endpoint:
    github: hopmesh/hop-sdk-crystal
```

Then `require "hop-endpoint"`.

Install the matching `libhop` native library from the [Hop release](https://github.com/hopmesh/hop/releases).
For example, on x86-64 Linux, replace `X.Y.Z` with the package version:

```sh
VERSION=X.Y.Z
mkdir -p hop-native
gh release download "v$VERSION" --repo hopmesh/hop \
  --pattern 'libhop-x86_64-unknown-linux-gnu.tar.gz' --dir hop-native
tar -xzf hop-native/libhop-x86_64-unknown-linux-gnu.tar.gz -C hop-native
export HOP_LIBDIR="$PWD/hop-native/lib"
export CRYSTAL_LIBRARY_PATH="$HOP_LIBDIR${CRYSTAL_LIBRARY_PATH:+:$CRYSTAL_LIBRARY_PATH}"
export LD_LIBRARY_PATH="$HOP_LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

Choose the archive for your platform and architecture when using another target. Crystal uses
`CRYSTAL_LIBRARY_PATH` at link time; the Linux loader uses `LD_LIBRARY_PATH` at runtime.

## Quick start: a parts desk

A technician in a basement reserves a part from their van's stock list. The server holds the stock and
answers; delivery is at least once, so it remembers each order id.

`orders_server.cr`:

<!-- example: examples/orders_server.cr -->
```crystal
# A parts desk: a technician reserves a part from their van's stock list. Run this, then run
# orders_client.cr with the contact code it prints.
require "json"
require "hop-endpoint"

stock = {"belt-a42" => 5}
# Order id to answer: delivery is at least once, so a repeat must not reserve twice.
placed = {} of String => {part: String, qty: Int32, left: Int32}

server = Hop::Endpoint.new

server.on("parts/orders") do |req, reply|
  order = req.json
  id, part, qty = order["id"].as_s, order["part"].as_s, order["qty"].as_i
  unless placed.has_key?(id)
    left = stock.fetch(part, 0)
    next reply.call(409, {error: "only #{left} left"}) if qty > left
    stock[part] = left - qty
    placed[id] = {part: part, qty: qty, left: stock[part]}
  end
  reply.call(201, placed[id])
end

# Loopback only. Listen on "0.0.0.0" to take calls from other machines.
Hop::TcpBearer.listen(server, (ENV["PORT"]? || "9944").to_i, "127.0.0.1")
puts "contact code: #{server.contact_code}"
STDOUT.flush

sleep # the endpoint serves from its own fibers
```

`orders_client.cr`, which takes the contact code the server printed:

<!-- example: examples/orders_client.cr -->
```crystal
# Reserves parts at the desk orders_server.cr runs.
#   orders_client <contact code> [host] [port]
require "json"
require "hop-endpoint"

code = ARGV[0]? || abort "usage: orders_client <contact code> [host] [port]"
host = ARGV[1]? || "localhost"
port = (ARGV[2]? || "9944").to_i

client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, host, port)

[{"van-7-1", 2}, {"van-7-2", 4}].each do |id, qty|
  status, body = client.request(code, "parts/orders", "reserve", {id: id, part: "belt-a42", qty: qty})
  answer = JSON.parse(String.new(body))
  if error = answer["error"]?
    puts "#{status} #{error}"
  else
    puts "#{status} reserved #{answer["qty"]} x #{answer["part"]}, #{answer["left"]} left"
  end
end

client.close
```

The client prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Replies

Return the reply. A block that only needs the request takes just `req`:

```crystal
require "hop-endpoint"

hop = Hop::Endpoint.new
hop.on("time") { Time.utc.to_rfc3339 }
```

| The block returns                                              | The caller gets           |
| -------------------------------------------------------------- | ------------------------- |
| a `String` or `Bytes`                                          | 200 with those bytes      |
| a `NamedTuple`, `Hash`, `JSON::Any` or `JSON::Serializable`    | 200 with JSON             |
| `nil`                                                          | 204, empty                |
| anything else (a `Fiber`, a `Channel`, `reply` itself)         | nothing yet: reply later  |

For another status, take `reply` and call it. The body may be text, bytes or anything with `to_json`.
The first reply wins: whatever the block returns afterwards is ignored, and a second `reply.call` raises
`Hop::AlreadyReplied`.

To answer later, `spawn` it. A block that returns `nil` has answered 204, so one that stores `reply` for
somebody else must end with `reply`:

```crystal
require "hop-endpoint"

hop = Hop::Endpoint.new

hop.on("reports") do |req, reply|
  spawn do
    sleep 2.seconds # the slow part
    reply.call(200, "report for #{req.text}")
  end
end
```

Each request runs once, in its own fiber, so a block may sleep or call another endpoint. A block that
raises gets 3 attempts (at once, next tick, 1 s later), then the caller gets a 500 with body
`the handler failed`; the exception is logged on your side and never sent. A request for a service nobody
registered gets a 404 (`no such service`) after 2 s.

Crystal has channels, so besides the block handler you can consume verified requests on a `Channel` and
reply from your own fiber (natural for a long-running server, or a `select` across several services):

```crystal
require "hop-endpoint"

hop = Hop::Endpoint.new
orders = hop.channel("acme/orders")
spawn do
  loop do
    req, reply = orders.receive
    reply.call(201, req.text)
  end
end
```

## Calling an endpoint

`request` takes a contact code, a base58 address or the 32 raw bytes, and returns `{status, body}`. A
404 or a 500 is a response like any other. An address it never learned, or a closed endpoint, raises at
once and sends nothing. No reply in time (15 s by default) raises `Hop::TimeoutError`:

```crystal
require "hop-endpoint"

code = ARGV[0]
client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, "localhost", 9944)

begin
  status, body = client.request(code, "time", "now", timeout: 30.seconds)
  puts "#{status} #{String.new(body)}"
rescue ex : Hop::TimeoutError
  # The request is NOT cancelled: the server may still receive and answer it. Keep the id, and make the
  # handler safe to repeat before you send again.
  puts "no reply yet for #{ex.request_id.hexstring}"
end
```

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `Hop::Endpoint.new` runs an in-memory
node with ephemeral storage (state does not survive a process restart). To enable durability across
restarts, pass `db_path: "/path/to/node.db"` (and optionally `db_key: ...` for encryption at rest).
When backed by persistent storage, handled state, ratchets, and unconsumed queues survive restarts.
core is poll-model, so the endpoint runs a background pump fiber (the node is thread-safe).

## Reachable by name

Make an endpoint reachable at `myaddress.com` with no new port, on Crystal's stdlib `HTTP::WebSocket` +
`HTTP::Server` (zero shards). `attach` wires the WSS bearer (`/_hop`) and the discovery route
(`/.well-known/hop`) in one call:

```crystal
require "openssl"
require "hop-endpoint"

hop = Hop::Endpoint.new
hop.on("acme/orders") { |req| "got #{req.text}" }

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = "cert.pem"
tls.private_key = "key.pem"
hop.attach(443, tls, "wss://myaddress.com/_hop")

sleep
```

A client reaches it by name, verified end to end:

```crystal
require "hop-endpoint"

client = Hop::Endpoint.new
address = client.dial_by_name("https://myaddress.com")
status, body = client.request(address, "acme/orders", "create", "widget")
puts "#{status} #{String.new(body)}"
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still can't forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode, over the same C ABI every Hop SDK binds (via
`lib`), with zero core changes:

| Endpoint                   | libhop C ABI                                               |
| -------------------------- | ---------------------------------------------------------- |
| `hop.on(svc) { }`          | `hop_subscribe` + `hop_poll_service_requests`              |
| `reply.call(status, body)` | `hop_send_service_response` (status is a `uint16`)         |
| `hop.request(...)`         | `hop_send_service_request` + `hop_poll_service_responses`  |
| the Internet bearer        | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

Build or fetch `libhop`, then, from the SDK directory:

```sh
crystal spec                          # replies, in-process, reach record and WSS discovery
crystal run examples/raw_roundtrip.cr # raw C ABI round trip (proves the lib bindings)
crystal run examples/echo.cr          # the hop.on / reply DX in-process
crystal run examples/tcp.cr           # the same round trip over a real TCP bearer
crystal run examples/discovery.cr     # the full reachable-by-name chain (HTTPS + WSS)
```

The parts desk, in two terminals:

```sh
export CRYSTAL_PATH="src:$(crystal env CRYSTAL_PATH)"
crystal run examples/orders_server.cr                        # prints its contact code
crystal run examples/orders_client.cr -- <contact code>      # [host] [port]
```

The discovery test generates its self-signed cert in-process (`Hop::DevTls`), no `openssl` CLI.

## Status

Prototype. Built and working: the `on` block handler and the `channel` surface, `reply`, the client
`request`, the in-process / TCP / WSS bearers, base58 addressing, reach-record `attach` / `dial_by_name`
discovery, sibling-replica clustering, the ABI-version assert, and a use-after-free-safe `close` (a
bearer fiber that fires after teardown short-circuits instead of touching a freed node). HNS name
publish/resolve and multi-tenant hosting are on the roadmap (each an SDK-level follow-up, not a core
change).

## The Hop family

`hop-endpoint` is one of several SDKs over the same C ABI. Same surface, your language:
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
