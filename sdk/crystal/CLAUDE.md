# sdk/crystal

The Crystal server-side endpoint SDK: `Hop::Endpoint`, an embeddable Hop endpoint with a Sinatra/Rails-
shaped surface, over the `libhop` C ABI via Crystal's built-in `lib` bindings. Sibling to `sdk/ruby`
(Fiddle), `sdk/python` (ctypes), `sdk/node` (koffi), `sdk/go` (cgo), `sdk/elixir` (Rustler); all SERVER
SDKs, same C-ABI contract. **Zero shards** (Crystal binds C directly; the WSS bearer + discovery ride
the stdlib HTTP::WebSocket / HTTP::Server / HTTP::Client / OpenSSL / JSON).

```
src/hop/ffi.cr        the `lib LibHop` C bindings + thin Hop::FFI helpers (one-to-one with hop_*, incl.
                      sign/verify_reach); links libhop via -L in @[Link] (default target/release)
src/hop/endpoint.cr   Hop::Endpoint (pump FIBER + a fiber per request) + Request + Reply + TimeoutError;
                      the `on` block surface AND the idiomatic `channel` surface (Channel({Request, Reply}))
src/hop/wss_bearer.cr the WSS bearer on stdlib HTTP::WebSocket (server + client) + HTTP::Server; also
                      answers GET /.well-known/hop on the same port
src/hop/discovery.cr  well_known_body (signed reach record) + resolve (HTTPS fetch + verify)
src/hop/tcp_bearer.cr the Internet bearer: length-prefixed frames over a socket (core does Noise)
src/hop/dev_tls.cr    DEV/TEST ONLY: in-process self-signed cert (reopens LibCrypto/LibSSL for keygen +
                      X509 sign, no openssl CLI); used by discovery.cr + the spec
src/hop.cr            top-level requires + connect_in_process
src/hop-endpoint.cr   the name applications require: shards installs under the shard name
examples/ spec/       raw_roundtrip, echo, tcp, orders_server, orders_client, discovery + two specs
```

`examples/orders_*.cr` are the parts desk every Hop SDK ships; the README copies both files verbatim
between `<!-- example: ... -->` markers, so change them together.

## Reply semantics

- A block's return type decides: String/Bytes/NamedTuple/Hash/JSON::Any/JSON::Serializable is a 200, nil
  a 204, anything else sends nothing (the handler answers later). Crystal cannot tell a one-argument
  block from a two-argument one, so this applies to both.
- A request is accepted when its handler returns, replies, or has failed 3 times. Until then it stays
  queued in the node, and `@running` keeps the pump from starting it twice.
- Every response goes through `route_response`: only ids this process timed out on are accepted and
  dropped; unknown ids stay queued.

## Non-obvious things (Crystal C-binding footguns)

- **C-callback procs must NOT be closures.** The sink procs passed to `hop_drain_outgoing` /
  `hop_poll_*` reference only their params, the `Box` type, and fully-qualified `Hop::FFI` methods, so
  they carry no captured `self` and convert to a C function pointer. Captured state travels through the
  `Void* ctx` via `Box.box` / `Box(...).unbox` (see `Hop::FFI.drain_outgoing`). Do not make them close
  over locals.
- **Pointers valid only during a call.** Sinks copy immediately: `read_bytes` does `Slice.new(ptr,
  len).dup` and guards `ptr.null? || len == 0`; `read_cstr` guards null.
- **`out` is a reserved word.** Local buffers are named `buf`, never `out`.
- **A refused TCP connect does not raise on Crystal 1.21 / macOS 27.** `TcpBearer.connect` checks the peer
  and moves to the next address. `HTTP::Client` and `WssBearer` still use the stdlib connect, so on that
  pair two WSS specs fail with a broken pipe.
- **libhop is found via `-L#{__DIR__}/../../../../target/release` in `@[Link]`** (`#{__DIR__}` resolves at
  compile time; `{{ }}` macros do NOT work in an annotation string). libhop's install_name is absolute,
  so the binary finds the dylib at runtime with no rpath/env. Point at a custom build by adding its dir
  to `CRYSTAL_LIBRARY_PATH` (an extra `-L`).
- **Teardown is use-after-free-safe.** core is poll-model, so `Hop::Endpoint` runs a pump fiber AND the
  bearers run their own accept/read fibers, all holding the node. `close` sets `@closed` under a
  reentrant `Mutex`, runs registered closers to shut bearer sockets so those fibers exit, then frees the
  node under the same lock. Every libhop call goes through `with_node`, which no-ops once `@closed` is
  set, so a bearer fiber firing `link_down` as its socket closes after teardown short-circuits instead
  of dereferencing a freed node. The `Mutex` is reentrant so a 404 `reply` issued from inside the pump re-
  enters; the lock is held only across the fast C calls, never across bearer IO or handlers.
- **`dev_tls.cr` reopens the stdlib `LibCrypto`/`LibSSL`** to add keygen + X509 sign funs (the stdlib
  binds X509 for parsing only). It reuses their pkg-config link + `Void*` type aliases and uses the
  classic OpenSSL 1.1 EC path (`EC_KEY_new_by_curve_name` + `EVP_PKEY_assign`), which also works on 3.x.

## Verify

`cargo build -p hop --release --locked` (or set `HOP_LIBDIR`), then from `sdk/crystal`: `crystal spec` (in-process, reach
record, and the full WSS discovery round trip) and the `examples/*.cr` (the parts desk runs as a pair,
with `CRYSTAL_PATH=src:...`). Toolchain: Crystal 1.15+.
Prototype: not yet a required CI job.
