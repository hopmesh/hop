<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop-endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Ruby service.</b><br>
  A Sinatra/Rails-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://rubygems.org/gems/hop-endpoint"><img src="https://img.shields.io/gem/v/hop-endpoint?color=cc342d&label=gem" alt="gem"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/ruby-%E2%89%A53.0-6ea8fe" alt="ruby >=3.0">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop-endpoint` is the **server side**: your Ruby service becomes a first-class address on the mesh, so
senders hand messages straight to it. Self-host is an import, not an ops project. No inbound port to open
to the world, no bearer tokens to rotate, no message queue to run: the sender identity is authenticated
by the ratchet, and delivery is durable and store-and-forward. **Zero gems**, `Fiddle` is Ruby's stdlib FFI.

## Install

```sh
gem install hop-endpoint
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

Choose the archive for your platform and architecture when using another target. Ruby 3.0+ is required.

## Quick start

A technician in a basement reserves a part from their van's stock list. The server holds the stock:

<!-- example: examples/orders_server.rb -->
```ruby
# A parts desk: technicians reserve parts from their van's stock list, even from a basement with no
# signal. Run this, then give orders_client.rb the contact code it prints.
require "hop"
require "hop/tcp_bearer"

stock = { "belt-a42" => 5 }
placed = {} # order id -> answer, so a repeat is not reserved twice
server = Hop::Endpoint.new

server.on("parts/orders") do |req, reply|
  id, part, qty = req.json.values_at("id", "part", "qty")
  unless placed.key?(id)
    left = stock.fetch(part, 0)
    next reply.call(409, { error: "only #{left} left" }) if qty > left

    stock[part] = left - qty
    placed[id] = { part: part, qty: qty, left: stock[part] }
  end
  reply.call(201, placed[id])
end

Hop::TcpBearer.listen(server, Integer(ENV.fetch("PORT", "9944")))
puts "contact code: #{server.contact_code}"
$stdout.flush
sleep
```

The client is given the server's contact code and calls it:

<!-- example: examples/orders_client.rb -->
```ruby
# The technician's side: reserve two belts, then four more.
#   ruby examples/orders_client.rb <contact code> [host] [port]
require "hop"
require "hop/tcp_bearer"

code, host, port = ARGV
abort "usage: ruby examples/orders_client.rb <contact code> [host] [port]" unless code

client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, host || "localhost", Integer(port || "9944"))

[["van-7-1", 2], ["van-7-2", 4]].each do |id, qty|
  res = client.request(code, "parts/orders", "reserve", { id: id, part: "belt-a42", qty: qty })
  answer = res.json
  puts "#{res.status} #{answer["error"] || "reserved #{answer["qty"]} x #{answer["part"]}, #{answer["left"]} left"}"
end
client.close
```

Run the server, then the client with the code it printed:

```sh
ruby examples/orders_server.rb                              # prints: contact code: hop2:...
ruby examples/orders_client.rb hop2:... localhost 9944
# 201 reserved 2 x belt-a42, 3 left
# 409 only 3 left
```

## Replies

A block with one parameter, or none, answers by returning a body:

```ruby
require "hop"
require "time"

server = Hop::Endpoint.new
server.on("time") { Time.now.utc.iso8601 }          # 200
server.on("orders") { |req| { got: req.json } }     # 200, as JSON
server.on("seen") { |req| puts req.from }           # nil is 204 with an empty body
```

A block with two, `|req, reply|`, answers with `reply.call(status, body)`, at once or later from any
thread. Its return value is ignored, and the first reply wins: a second raises `Hop::AlreadyReplied`.
Leave such a block early with `next`, not `return`.

| What happens                                | What the caller gets                |
| ------------------------------------------- | ----------------------------------- |
| a String body                               | those bytes                         |
| any other body                              | its JSON                            |
| the block raises, three times in all        | 500 `the handler failed`            |
| the body cannot be encoded (`Float::NAN`)   | 500 `the handler failed`, no retry  |
| no handler for the service after 2 seconds  | 404 `no such service`               |

Exception text is printed on the server and never sent. Delivery is at least once, so make a handler
that changes something safe to repeat, as the parts desk does with the order `id`.

Handlers run on a worker thread, not the pump, so a handler may block and may call `request` on
another endpoint. There is one worker by default, which keeps handlers serial; pass
`Hop::Endpoint.new(workers: 4)` to run several at once.

## Calling

```ruby
require "hop"
require "hop/tcp_bearer"

code = ARGV.fetch(0) # the contact code you were given
client = Hop::Endpoint.new
Hop::TcpBearer.dial(client, "localhost", 9944)

begin
  res = client.request(code, "parts/orders", "reserve", { id: "van-7-3", part: "belt-a42", qty: 1 })
  puts res.status, res.json # or: status, body = client.request(...)
rescue Hop::TimeoutError => e
  puts "no reply yet for request #{e.request_id.unpack1("H*")[0, 12]}"
end
```

`request` takes a contact code, a base58 address or the 32 raw bytes. Any reply, including 404, 409
and 500, is a normal `Hop::Response` with `status`, `body`, `text` and `json`. No reply in `timeout:`
seconds (default 15) raises `Hop::TimeoutError`, which carries the `request_id`; **the request is not
cancelled**, and may still be handled. An address this endpoint has not learned, or a closed endpoint,
raises at once and sends nothing.

## Delivery and restarts

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `Hop::Endpoint.new` runs an in-memory
node whose state is ephemeral to the process lifetime. For restart durability across crashes or redeploys,
pass `db_path:` (and optionally `db_key:` for SQLCipher encryption-at-rest) along with a persisted `key:`:

```ruby
require "hop"

# Persistent across process restarts:
hop = Hop::Endpoint.new(
  db_path: "/var/lib/hop/service.db",
  key: File.binread("/etc/hop/identity.key")
)
```

It works when the peer is offline, and there is no auth layer to bolt on, the identity is cryptographic.
core is poll-model, so the endpoint runs a background pump thread (the node is thread-safe).

## Reachable by name

Make an endpoint reachable at `myaddress.com` with no new port, on a pure-stdlib WebSocket bearer (zero
gems). `attach` wires the WSS bearer (`/_hop`) and the discovery route (`/.well-known/hop`) in one call:

```ruby
require "openssl"
require "hop"

hop = Hop::Endpoint.new
ctx = OpenSSL::SSL::SSLContext.new
ctx.cert = OpenSSL::X509::Certificate.new(File.read("cert.pem"))
ctx.key  = OpenSSL::PKey::RSA.new(File.read("key.pem"))
hop.attach(443, ctx, "wss://myaddress.com/_hop")
```

A client reaches it by name, verified end to end:

```ruby
require "hop"

client = Hop::Endpoint.new
address = client.dial_by_name("https://myaddress.com")
status, body = client.request(address, "parts/orders", "reserve", { id: "van-7-1", part: "belt-a42", qty: 2 })
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still can't forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## Rails / Rack

The endpoint is just an object with a pump thread, so it drops into a long-running process. In a Rails
app, build one `Hop::Endpoint` in an initializer, keep it in a constant or a singleton, register your
`on(...)` handlers there, and call `attach` to serve WSS on the same host. The handler block runs off the
request cycle (it is the mesh inbox, not a controller action): enqueue a job, write a row, then
return the reply.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode, over the same C ABI every Hop SDK binds (via
`Fiddle`), with zero core changes:

| Endpoint                   | libhop C ABI                                               |
| -------------------------- | ---------------------------------------------------------- |
| `hop.on(svc) { }`          | `hop_subscribe` + `hop_poll_service_requests`              |
| the block's reply          | `hop_send_service_response` (status is a `uint16`)         |
| `hop.request(...)`         | `hop_send_service_request` + `hop_poll_service_responses`  |
| the Internet bearer        | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

Point `HOP_LIBDIR` at a built `libhop`, then:

```sh
ruby -Ilib test/test_hop.rb    # in-process + reach record + WSS discovery, all pass
ruby examples/raw_roundtrip.rb # raw C ABI round trip (proves the Fiddle bindings)
ruby examples/echo.rb          # the hop.on / reply DX in-process
ruby examples/tcp.rb           # the same round trip over a real TCP bearer
ruby examples/discovery.rb     # the full reachable-by-name chain (HTTPS + WSS)
```

The two-process shape is the parts desk in the quick start: `examples/orders_server.rb` and
`examples/orders_client.rb`. The server listens on `PORT` (default 9944).

## Status

Prototype. Built and working: the `on` block handler and its replies, the client `request`, the in-process /
TCP / WSS bearers, base58 addressing, reach-record `attach` / `dial_by_name` discovery, sibling-replica
clustering, the ABI-version assert, and a use-after-free-safe `close` (bearer threads that fire after
teardown short-circuit instead of touching a freed node). HNS name publish/resolve and multi-tenant
hosting are on the roadmap (each an SDK-level follow-up, not a core change).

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
