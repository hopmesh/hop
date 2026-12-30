# sdk/iyi

The iyi endpoint pack, exported to `hopmesh/hop-sdk-iyi` (module
`github.com/hopmesh/hop-sdk-iyi`), over the `libhop` C ABI through `@[Link("hop")]`. Sibling of
`sdk/crystal` and the other server SDKs. No dependency outside iyi's std. The git tag is the version:
`iyi.mod` names none.

```
abi.iyi        the only @[Unsafe] module: `lib LibHop` (every ABI function but the verifier's exclusion
               list), the Node wrapper, and the raw-memory helpers
endpoint.iyi   Endpoint: the pump, handler and writer tasks, request/send, the bearer seam
tcp.iyi        listen_tcp, dial_tcp: 4-byte big-endian length, 1 MiB
ws.iyi         listen_ws, dial_ws: /_hop, one binary message per packet, 1 MiB, /.well-known/hop
discovery.iyi  dial_name over HTTPS
*_test.iyi     each is a program; `iyi test` runs them all
examples/      loopback, orders_server, orders_client (the parts desk every SDK ships)
```

## Rules that keep it correct

- **One unit owns the node.** Every task is spawned with `unit: :same` and `Server.serve` gets
  `workers: 1`, so nothing needs a lock.
- **Close by leaving the group early** (`return yield(hop)`): that is what cancels the pump and the
  bearers' tasks.
- **Never close a WebSocket from a second task** (`two fibers reading one fd`). A link is dropped by
  closing its raw socket (`IyiSocket#close`, `TlsStream#abort`), which is why the dialer does the
  handshake itself and the acceptor wraps std/websocket's takeover to keep the socket.
- **Each handler runs in its own task**, inside a nested group so a panic is caught: a request handler
  that panics answers 500 (one attempt); a message handler that panics leaves the message queued for the
  next open.
- **A bearer's methods are a trait's default methods** (`pub trait WsLinks` plus `impl WsLinks for
  Endpoint`), over a private class. Their bodies resolve in the module that declares the trait; the body
  of an `impl` method resolves in `endpoint`, which cannot import the bearers.
- **A response is taken only for an id this process sent** (`settle`): one it waits on, or one it
  stopped waiting on. Any other stays queued in libhop.
- **A request with no handler is answered 404** after `UNMATCHED_NS`, once the endpoint has a handler.
- **Each link has a writer task and a 64-packet channel.** The pump never writes, so a stalled peer
  cannot block it; a full channel drops the link.
- **Accepted links have a handshake deadline** (`link_up`'s `establish_ms`), checked by the pump with
  `hop_link_is_up`, so a silent peer cannot keep a listener's place.
- **A request is accepted only by a sent answer** (`hop_send_service_response` does it). A refused one
  stays pending and in `@serving`, so the handler does not run again every tick.
- **User callbacks run at a task boundary** (`guarded`): `close` must reach `hop_node_free` even when
  one panics.
- **C callbacks take no closures.** State travels through `ctx` with `Box`. A local declared in a callback
  must not share its name with one outside it, or the proc captures and will not convert.
- **Every pointer lives only during its callback:** copy it.
- **A CA certificate is not a server certificate** to std/x509: the discovery test signs a leaf with a
  throwaway CA.
- iyi 0.22.0 warns that `Endpoint` is `HopSdkIyi::Endpoint` while running the examples, because the
  module and its class share a name. A consumer's build does not warn.

## Verify

`cargo build -p hop --release --locked`, then from `sdk/iyi` with `IYI_LIBRARY_PATH` and
`LD_LIBRARY_PATH` set to `target/release`:

```sh
iyi fmt --check *.iyi examples
iyi test
iyi run examples/loopback.iyi      # last line: 201
PORT=19944 iyi run examples/orders_server.iyi                 # terminal 1
iyi run examples/orders_client.iyi -- <code> localhost 19944  # terminal 2: two exact lines
```

The ABI guards in `tools/codegen/` read `abi.iyi` as they read the Crystal bindings. Full-line `#`
comments are stripped before parsing, so keep comments on their own lines in `abi.iyi`.
