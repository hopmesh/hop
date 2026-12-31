<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop-endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Python service.</b><br>
  A Flask/FastAPI-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://pypi.org/project/hop-endpoint/"><img src="https://img.shields.io/pypi/v/hop-endpoint?color=3776ab&label=pypi" alt="pypi"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/python-%E2%89%A53.10-6ea8fe" alt="python >=3.10">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop-endpoint` is the **server side**: your Python service becomes a first-class address on the mesh, so
senders hand messages straight to it. Self-host is an import, not an ops project. No inbound port to open
to the world, no bearer tokens to rotate, no message queue to run: the sender identity is authenticated
by the ratchet, and delivery is durable and store-and-forward. **Zero runtime deps**, `ctypes` is stdlib.

## Install

```sh
pip install hop-endpoint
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

A parts desk: a technician reserves a part from the van's stock list. The server,
[`examples/orders_server.py`](./examples/orders_server.py):

<!-- example: examples/orders_server.py -->
```python
import os, threading
from hop_endpoint import HopEndpoint, listen

stock, placed = {"belt-a42": 5}, {}
server = HopEndpoint()

@server.on("parts/orders")
def reserve(req, reply):
    order = req.json()
    if order["id"] not in placed:
        left = stock.get(order["part"], 0)
        if order["qty"] > left:
            return reply(409, {"error": f"only {left} left"})
        stock[order["part"]] = left - order["qty"]
        placed[order["id"]] = {"part": order["part"], "qty": order["qty"], "left": stock[order["part"]]}
    reply(201, placed[order["id"]])

listen(server, int(os.environ.get("PORT", "9944")))
print(f"contact code: {server.contact_code}", flush=True)
threading.Event().wait()
```

The client, [`examples/orders_client.py`](./examples/orders_client.py), takes the contact code the
server printed:

<!-- example: examples/orders_client.py -->
```python
import sys
from hop_endpoint import HopEndpoint, dial

if len(sys.argv) < 2:
    sys.exit("usage: orders_client.py <contact code> [host] [port]")
code = sys.argv[1]
host = sys.argv[2] if len(sys.argv) > 2 else "localhost"
port = int(sys.argv[3]) if len(sys.argv) > 3 else 9944

client = HopEndpoint()
dial(client, host, port)

for order_id, qty in [("van-7-1", 2), ("van-7-2", 4)]:
    res = client.request(code, "parts/orders", "reserve", {"id": order_id, "part": "belt-a42", "qty": qty})
    answer = res.json()
    print(res.status, answer.get("error") or f"reserved {answer['qty']} x {answer['part']}, {answer['left']} left")
client.close()
```

It prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

Delivery is at least once, so the server keeps each order's first answer and repeats it for a repeated
`id`.

## Replying

A handler with one argument returns the reply. A `str`, `bytes` or JSON value is a 200, and `None` is
an empty 204:

```python
import datetime
from hop_endpoint import HopEndpoint

server = HopEndpoint()
server.on("time", lambda req: datetime.datetime.now(datetime.timezone.utc).isoformat())
```

A handler with two arguments calls `reply(status, body)`, now or later, and what it returns is ignored.
The first `reply` wins; a second raises and sends nothing.

Handlers run off the network thread, so they may block, be `async def`, or call another endpoint. They
run one at a time unless you pass `HopEndpoint(workers=4)`:

```python
from hop_endpoint import HopEndpoint

server, inventory_code = HopEndpoint(workers=4), "hop2:..."  # the other endpoint's contact code

@server.on("parts/price")
def price(req):
    return server.request(inventory_code, "parts/inventory", "price", req.json()).json()
```

What the server answers on its own:

| Case | The caller gets |
| --- | --- |
| The handler raises | 3 attempts (at once, next tick, 1 s later), then `500 the handler failed`. The exception is logged on the server and never sent |
| The body cannot be encoded as JSON, or libhop refuses it (over 16 MiB) | `500 the handler failed`, with no retry |
| No handler for the service for 2 s (once any handler is registered) | `404 no such service` |

## Calling

`client.request(dst, service, method, args, timeout=15.0)` takes a contact code, a base58 address or
the 32 raw bytes. Every reply is a response with `status`, `body`, `text` and `json()`, whatever its
status, and `status, body = client.request(...)` works too. It is already accepted when you get it.

```python
from hop_endpoint import HopEndpoint, HopTimeoutError, dial

client, code = HopEndpoint(), "hop2:..."  # the server's contact code
dial(client, "localhost", 9944)
try:
    print(client.request(code, "parts/orders", "reserve", {"id": "van-7-3", "part": "belt-a42", "qty": 1}).text)
except HopTimeoutError as e:
    print(f"no reply yet for request {e.request_id.hex()}")  # the request is NOT cancelled
```

A timeout raises `HopTimeoutError`, a `TimeoutError`. The request stays on the mesh and the server may
still act on it, so send the same order `id` if you try again. An unknown address or a closed endpoint
raises at once and sends nothing.

## Persistence

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `HopEndpoint()` runs an in-memory
node whose state is ephemeral to the process lifetime. For restart durability across crashes or redeploys,
pass `db_path=` (and optionally `db_key=` for SQLCipher encryption-at-rest) along with a persisted `key=`:

```python
# Persistent across process restarts:
from hop_endpoint import HopEndpoint

with open("/etc/hop/identity.key", "rb") as f:
    secret = f.read()

hop = HopEndpoint(db_path="/var/lib/hop/service.db", key=secret)
```

It works when the peer is offline, and there is no auth layer to bolt on, the identity is cryptographic.
core is poll-model, so the endpoint runs a background pump thread (the node is thread-safe).

## Reachable by name

Make your endpoint reachable at `myaddress.com` with no new port and no DNS records beyond a plain `A`.
`attach` wires the WSS bearer (`/_hop`) and the discovery route (`/.well-known/hop`) in one call:

```python
import ssl
from hop_endpoint import HopEndpoint

hop = HopEndpoint()
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("cert.pem", "key.pem")
hop.attach("0.0.0.0", 443, ctx, "wss://myaddress.com/_hop")
```

A client reaches it by name, verified end to end:

```python
from hop_endpoint import HopEndpoint

client = HopEndpoint()
address = client.dial_by_name("https://myaddress.com")
order = {"id": "van-7-1", "part": "belt-a42", "qty": 2}
status, body = client.request(address, "parts/orders", "reserve", order)
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still can't forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode, over the same C ABI every Hop SDK binds, with
zero core changes:

| Endpoint              | libhop C ABI                                               |
| --------------------- | ---------------------------------------------------------- |
| `hop.on(svc, fn)`     | `hop_subscribe` + `hop_poll_service_requests`              |
| a returned value, `reply(status, body)` | `hop_send_service_response` (status is a `uint16`) |
| `hop.request(...)`    | `hop_send_service_request` + durable response poll/accept  |
| the Internet bearer   | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

Point `HOP_LIBDIR` at a built `libhop`, then:

```sh
python -m unittest discover -s tests   # reply contract + in-process + TCP + reach record + WSS discovery
python examples/raw_roundtrip.py       # raw C ABI round trip (proves the ctypes bindings)
python examples/echo.py                # the hop.on / reply DX in-process
python examples/tcp.py                 # the same round trip over a real TCP bearer
python examples/discovery.py           # the full reachable-by-name chain (HTTPS + WSS)
```

The parts desk pair from the quick start, as two processes (`PYTHONPATH=.` runs it from this directory):

```sh
PYTHONPATH=. python examples/orders_server.py                          # prints its contact code
PYTHONPATH=. python examples/orders_client.py <contact-code> localhost 9944
```

The discovery example and test use `cryptography` (a dev-only extra, `pip install 'hop-endpoint[dev]'`)
solely to generate an in-process self-signed cert; it is never imported at runtime.

## Status

Prototype. Built and working: the `on` handler (also a decorator), returned replies and `reply`, the client `request()`,
the in-process / TCP / WSS bearers, base58 addressing, reach-record `attach` / `dial_by_name` discovery,
sibling-replica clustering, and the ABI-version assert. HNS name publish/resolve and multi-tenant hosting
are on the roadmap (each an SDK-level follow-up, not a core change).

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
