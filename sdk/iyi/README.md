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

import hop/endpoint::{Endpoint, Response, HopError}
import hop/ws::{WsBearer}
import std/slice::{Bytes}

def run : String | HopError
  Endpoint.open do |server|
    server.on("acme/orders") { |request| Response.new(201, Bytes.of("ok " + request.text)) }
    port = WsBearer.listen(server, "127.0.0.1", 0)
    code = server.contact_code
    Endpoint.open do |client|
      WsBearer.dial(client, "ws://127.0.0.1:#{port}/_hop")!
      answer = client.request(client.learn(code)!, "acme/orders", "create", Bytes.of("widget"))!
      "#{answer.status} #{answer.text}"
    end
  end
end

puts run.or_panic
```

```sh
iyi run shop.iyi   # 201 ok widget
```

An endpoint is open for the length of the block passed to `Endpoint.open`, and every task it and its
bearers started has ended when `open` returns. `request` takes the address `learn` answers: hand out your
`contact_code`, not your address. Keep your identity across restarts with a saved 32-byte `secret`, and
your queues with `db_path` (`Endpoint.open(secret: secret, db_path: "node.db")`); without them the node is
in memory only.

## Messages

`send` is one way, and `on_message` receives it. A message is accepted once your block returns.

```iyi
server.on_message { |message| puts "#{message.content_type}: #{message.text}" }
client.send(address, "text/plain", Bytes.of("hello"))!
```

## Reachable by name

`WsBearer.listen` with a TLS configuration and a public URL serves the WebSocket bearer at `/_hop` and a
signed reachability record at `/.well-known/hop`:

```iyi
tls = TlsServerConfig.from_pem(File.read("cert.pem"), File.read("key.pem"))!
WsBearer.listen(hop, "0.0.0.0", 443, tls, "wss://myaddress.com/_hop")
```

A client reaches it by name, and the domain's certificate (checked against `HTTP.tls_config`) binds the
name to the address:

```iyi
address = Discovery.dial(client, "https://myaddress.com")!
answer = client.request(address, "acme/orders", "create", order)!
```

Behind a proxy that ends TLS, leave `tls` out and give the public `wss://` URL.

## Modules

| Module          | What it gives                                                                      |
| --------------- | ---------------------------------------------------------------------------------- |
| `hop/endpoint`  | `Endpoint`, `Request`, `Response`, `Message`, `HopError`                           |
| `hop/tcp`       | `TcpBearer`: length-prefixed packets over TCP                                      |
| `hop/ws`        | `WsBearer`: one binary WebSocket message per packet                                |
| `hop/discovery` | `Discovery.dial` for a name                                                        |

`Endpoint` also covers relay pools (`relay_add`, `relay_next`, `relay_report`), clustered replicas
(`cluster`, `cluster_quorum`), identity events, and signed reach records.

Both bearers refuse a packet over 1 MiB, and a link that falls 64 packets behind is dropped, so one slow
peer does not hold up the others. A listener holds at most 1024 connections, drops one whose handshake
has not finished in 10 seconds, and `TcpBearer` drops a frame that takes more than 30 seconds to arrive
(`max_connections`, `establish_ms` and `frame_ms` change these). To carry packets another way, use the
bearer seam: `link_up`, `receive` and `link_down`.

An answer libhop refuses (a body over 16 MiB) is logged, and the request stays unanswered and
unacknowledged: its sender sends it again, and a persistent endpoint is offered it when it next opens.

## Run the examples

With `libhop` on the path (see above), from this directory:

```sh
iyi run examples/loopback.iyi                                       # a round trip in one program
iyi run examples/server.iyi                                         # prints its contact code
iyi run examples/client.iyi -- ws://127.0.0.1:9944/_hop <code>      # calls it from another terminal
iyi test                                                            # needs openssl for the TLS test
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
