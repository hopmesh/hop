<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop for iyi</h1>

<p align="center">
  <b>Receive Hop messages in your iyi program.</b><br>
  An endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://github.com/hopmesh/hop-sdk-iyi/tags"><img src="https://img.shields.io/github/v/tag/hopmesh/hop-sdk-iyi?color=333333&label=pack&sort=semver" alt="pack"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/iyi-%E2%89%A50.22.0-6ea8fe" alt="iyi >=0.22.0">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

This pack is the **server side**: your iyi program becomes a first-class address on the mesh, so senders
hand messages straight to it. The sender of every request is authenticated, and a request or message sent
while you are away is held until it can be delivered.

Needs iyi 0.22.0 or later and `libhop` with C ABI 8 (Hop 0.2.0 or later), on macOS or Linux.

## Install

```sh
iyi init example.test/shop
iyi get github.com/hopmesh/hop-sdk-iyi --as hop
```

Then fetch the matching `libhop` from the [Hop release](https://github.com/hopmesh/hop/releases):

```sh
V=X.Y.Z; T=aarch64-apple-darwin   # or x86_64-unknown-linux-gnu
mkdir hop-native
curl -fsSL "https://github.com/hopmesh/hop/releases/download/v$V/libhop-$T.tar.gz" | tar xz -C hop-native
export IYI_LIBRARY_PATH="$PWD/hop-native/lib"
# macOS: the published library names the build machine's path, so give it its own.
install_name_tool -id "$IYI_LIBRARY_PATH/libhop.dylib" "$IYI_LIBRARY_PATH/libhop.dylib"
# Linux: the loader finds it here.
export LD_LIBRARY_PATH="$IYI_LIBRARY_PATH"
```

## Quick start

```iyi
module shop

import hop/endpoint::{Endpoint}
import hop/ws

def run : String | Error
  Endpoint.open do |server|
    server.on("acme/orders") { |request| "ok " + request.text }
    port = server.listen_ws("127.0.0.1", 0)
    code = server.contact_code
    Endpoint.open do |client|
      client.dial_ws("ws://127.0.0.1:#{port}/_hop")!
      answer = client.request(code, "acme/orders", "create", "widget")!
      "#{answer.status} #{answer.text}"
    end
  end
end

puts run.or_panic
```

```sh
iyi run shop.iyi   # 200 ok widget
```

An endpoint is open for the length of the block passed to `Endpoint.open`, and every task it and its
bearers started has ended when `open` returns. `import hop/ws` gives every endpoint `listen_ws` and
`dial_ws`; `hop/tcp` gives `listen_tcp` and `dial_tcp`. Keep your identity across restarts with a saved
32-byte `secret`, and your queues with `db_path` (`Endpoint.open(secret: secret, db_path: "node.db")`);
without them the node is in memory only.

## Replies

What an `on` block returns is the reply:

| The block returns                 | The caller gets                      |
| --------------------------------- | ------------------------------------ |
| a `String` or `Bytes`             | 200 with that body                   |
| `Response.new(status, body)`      | that status and body                 |
| `nil`                             | 204 with no body                     |
| nothing, because it panicked      | 500 with `the handler failed`        |

A block runs once per request, in its own task, so it may take its time and may call `request`. A request
for a service with no `on` block is answered 404 `no such service` after 2 seconds.

`request` takes the other endpoint's contact code, or an address you already learned, and a `String` or
`Bytes` body. It answers one of:

- a `Response`, whatever its status (`text`, `json` and `status`);
- a `TimeoutError` after `timeout_ms` (15 seconds unless you pass it). The request is not cancelled, and
  `request_id` names it;
- a `HopError` when nothing was sent: an address it cannot read, or a closed endpoint.

```iyi
import hop/endpoint::{Response, TimeoutError}

case answer = client.request(code, "parts/orders", "reserve", order)
when Response     then puts "#{answer.status} #{answer.text}"
when TimeoutError then puts "still pending: #{answer.message}"
else                   puts answer.message
end
```

## A parts desk

A technician reserves a part from a van's stock list: a server with `parts/orders` and a client that asks
for more than is left the second time. Delivery is at least once, so the server keeps each order's answer
by its `id` and a repeat reserves nothing more. Save these as `examples/orders_server.iyi` and
`examples/orders_client.iyi`.

<!-- example: examples/orders_server.iyi -->
```iyi
# A parts desk: serves hops://parts/orders, where a technician reserves parts from a van's stock list.
#
#   iyi run examples/orders_server.iyi        # listens on PORT, 9944 by default
#   iyi run examples/orders_client.iyi -- <contact code>
module examples/orders_server

import hop/endpoint::{Endpoint, Request, Response}
import std/json::{JSON}
import hop/tcp

# An order is `{"id":"van-7-1","part":"belt-a42","qty":2}`. Delivery is at least once, so a repeated
# id gets the first answer and reserves nothing more.
def reserve(request : Request, stock : Hash(String, Int32), placed : Hash(String, String)) : Response
  order = request.json
  return Response.new(400, "not a JSON order") unless order
  id = order["id"].as_s
  if answer = placed[id]?
    return Response.new(201, answer)
  end
  part = order["part"].as_s
  qty = order["qty"].as_i
  left = stock[part]? || 0
  return Response.new(409, JSON.to_json({"error" => "only #{left} left"})) if qty > left
  stock[part] = left - qty
  answer = JSON.to_json({"part" => part, "qty" => qty, "left" => left - qty})
  placed[id] = answer
  Response.new(201, answer)
end

def serve : Nil | Error
  stock = {"belt-a42" => 5}
  placed = {} of String => String
  Endpoint.open do |server|
    server.on("parts/orders") { |request| reserve(request, stock, placed) }
    server.listen_tcp("127.0.0.1", (ENV["PORT"]? || "9944").to_i)
    puts "contact code: #{server.contact_code}"
    STDOUT.flush
    Channel(Nil).new.receive
    nil
  end
end

serve.or_panic
```

<!-- example: examples/orders_client.iyi -->
```iyi
# Reserves parts from a running examples/orders_server.iyi.
#
#   iyi run examples/orders_client.iyi -- <contact code> [host] [port]
module examples/orders_client

import hop/endpoint::{Endpoint}
import std/json::{JSON}
import hop/tcp

def order(code : String, host : String, port : Int32) : Nil | Error
  Endpoint.open do |client|
    client.dial_tcp(host, port)!
    [{"van-7-1", 2}, {"van-7-2", 4}].each do |line|
      id, qty = line
      answer = client.request(code, "parts/orders", "reserve", JSON.to_json({"id" => id, "part" => "belt-a42", "qty" => qty}))!
      reply = answer.json
      if answer.status == 201 && reply
        puts "201 reserved #{reply["qty"].as_i} x #{reply["part"].as_s}, #{reply["left"].as_i} left"
      else
        puts "#{answer.status} #{reply ? reply["error"].as_s : answer.text}"
      end
    end
    nil
  end
end

args = Program.args
if args.empty?
  STDERR.puts "usage: orders_client <contact code> [host] [port]"
  exit(1)
end
order(args[0], args[1]? || "localhost", (args[2]? || "9944").to_i).or_panic
```

The client prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Messages

`send` is one way, and `on_message` receives it. A message is accepted once your block returns.
`message.reply` sends a new one-way message back to its sender; nothing on the wire links the two.

```iyi
import hop/endpoint::{Endpoint}

server.on_message { |message| message.reply("re: " + message.text) }
client.send(server.contact_code, "hello")!
```

The content type is `text/plain` for a `String` and `application/octet-stream` for `Bytes`, unless you
pass `content_type:`.

## Reachable by name

`listen_ws` with a TLS configuration and a public URL serves the WebSocket bearer at `/_hop` and a signed
reachability record at `/.well-known/hop`:

```iyi
import hop/ws
import std/file::{File}
import std/tls::{TlsServerConfig}

tls = TlsServerConfig.from_pem(File.read("cert.pem"), File.read("key.pem"))!
server.listen_ws("0.0.0.0", 443, tls, "wss://myaddress.com/_hop")
```

A client reaches it by name, and the domain's certificate (checked against `HTTP.tls_config`) binds the
name to the address:

```iyi
import hop/discovery

address = client.dial_name("https://myaddress.com")!
answer = client.request(address, "parts/orders", "reserve", order)!
```

Behind a proxy that ends TLS, leave `tls` out and give the public `wss://` URL.

## Modules

| Module          | What it gives                                                          |
| --------------- | ---------------------------------------------------------------------- |
| `hop/endpoint`  | `Endpoint`, `Request`, `Response`, `Message`, `HopError`, `TimeoutError` |
| `hop/tcp`       | `listen_tcp` and `dial_tcp`: length-prefixed packets over TCP          |
| `hop/ws`        | `listen_ws` and `dial_ws`: one binary WebSocket message per packet     |
| `hop/discovery` | `dial_name`                                                            |

`Endpoint` also covers relay pools (`relay_add`, `relay_next`, `relay_report`), clustered replicas
(`cluster`, `cluster_quorum`), identity events, and signed reach records.

Both bearers refuse a packet over 1 MiB, and a link that falls 64 packets behind is dropped, so one slow
peer does not hold up the others. A listener holds at most 1024 connections, drops one whose handshake
has not finished in 10 seconds, and TCP drops a frame that takes more than 30 seconds to arrive
(`max_connections`, `establish_ms` and `frame_ms` change these). To carry packets another way, use the
bearer seam: `link_up`, `receive` and `link_down`.

An answer libhop refuses (a body over 16 MiB) is logged, and the request stays unanswered and
unacknowledged: its sender sends it again, and a persistent endpoint is offered it when it next opens.

## Run the examples

With `libhop` on the path (see above), from this directory:

```sh
iyi run examples/loopback.iyi                  # a round trip in one program
iyi run examples/orders_server.iyi             # prints its contact code
iyi run examples/orders_client.iyi -- <code>   # calls it from another terminal
iyi test                                       # needs openssl for the TLS test
```

## The Hop family

This is one of several SDKs over the same C ABI:
[node](https://www.npmjs.com/package/@hop-mesh/endpoint) ·
[python](https://pypi.org/project/hop-endpoint/) ·
[go](https://github.com/hopmesh/hop-sdk-go) ·
[ruby](https://rubygems.org/gems/hop-endpoint) ·
[crystal](https://github.com/hopmesh/hop-sdk-crystal) ·
[elixir](https://hex.pm/packages/hop_endpoint) ·
[iyi](https://github.com/hopmesh/hop-sdk-iyi).
The protocol core is libhop / [hop-mesh-core](https://crates.io/crates/hop-mesh-core).

## License

[Apache-2.0](./LICENSE.md), embed it freely. The protocol core it binds (`hop-core`) is also Apache-2.0.
