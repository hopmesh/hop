<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop-sdk-go</h1>

<p align="center">
  <b>Receive Hop messages in your Go service.</b><br>
  A net/http-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI.
</p>

<p align="center">
  <a href="https://pkg.go.dev/github.com/hopmesh/hop-sdk-go"><img src="https://pkg.go.dev/badge/github.com/hopmesh/hop-sdk-go.svg" alt="Go Reference"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/go-%E2%89%A51.21-6ea8fe" alt="go >=1.21">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop-sdk-go` is the **server side**: your Go service becomes a first-class address on the mesh, so senders
hand messages straight to it. Self-host is an import, not an ops project. No inbound port to open to the
world, no bearer tokens to rotate, no message queue to run: the sender identity is authenticated by the
ratchet, and delivery is durable and store-and-forward.

## Install

Install the signed native core to a stable user prefix, export the emitted environment, then add the
same module version:

```sh
go run github.com/hopmesh/hop-sdk-go/cmd/hop-install@v0.0.1 --version v0.0.1

export HOP_PREFIX="$HOME/.local/hop/v0.0.1"
export PKG_CONFIG_PATH="$HOP_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

# macOS
export DYLD_LIBRARY_PATH="$HOP_PREFIX/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
# Linux
export LD_LIBRARY_PATH="$HOP_PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

go get github.com/hopmesh/hop-sdk-go@v0.0.1
```

The versioned command runs directly from Go's read-only module cache but writes only to
`$HOME/.local/hop/v0.0.1` (override the base with `--prefix`). It verifies the detached signature over
the canonical native manifest, canonical builder identity, release tag, source SHA, exact host target,
archive inventory, size, and every SHA-256 before installation. The installed `hop.pc` supplies both
`hop.h` and `libhop`; cgo has no parent-checkout or writable-module-cache assumption. The release job
also verifies the attached GitHub OIDC SLSA provenance bundle before publishing these signed assets.

## Quick start

A parts desk: a technician in a basement reserves a part from their van's stock list. The server
keeps the stock and answers each order.

<!-- example: examples/orders_server/main.go -->
```go
// The parts desk: a technician reserves a part from their van's stock list. Run it, then give
// examples/orders_client the contact code it prints.
//
//	go run ./examples/orders_server
package main

import (
	"fmt"
	"log"
	"os"
	"strconv"

	hop "github.com/hopmesh/hop-sdk-go"
)

type order struct {
	ID   string `json:"id"`
	Part string `json:"part"`
	Qty  int    `json:"qty"`
}

type receipt struct {
	Part string `json:"part"`
	Qty  int    `json:"qty"`
	Left int    `json:"left"`
}

func main() {
	port := 9944
	if p := os.Getenv("PORT"); p != "" {
		var err error
		if port, err = strconv.Atoi(p); err != nil {
			log.Fatalf("PORT: %v", err)
		}
	}
	server, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}

	// Handlers run one at a time by default, so these maps need no lock.
	stock := map[string]int{"belt-a42": 5}
	placed := map[string]receipt{} // order id -> answer, so a repeat is not reserved twice

	server.Handle("parts/orders", func(req *hop.Request) (*hop.Response, error) {
		var o order
		if err := req.JSON(&o); err != nil || o.Qty < 1 {
			return hop.Text(400, "bad order"), nil
		}
		answer, repeat := placed[o.ID]
		if !repeat {
			left := stock[o.Part]
			if o.Qty > left {
				return hop.JSON(409, map[string]string{"error": fmt.Sprintf("only %d left", left)}), nil
			}
			stock[o.Part] = left - o.Qty
			answer = receipt{Part: o.Part, Qty: o.Qty, Left: stock[o.Part]}
			placed[o.ID] = answer
		}
		return hop.JSON(201, answer), nil
	})

	if _, err := hop.Listen(server, port); err != nil {
		log.Fatal(err)
	}
	code, err := server.ContactCode()
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println("contact code:", code)
	select {} // keep serving
}
```

The client needs only the contact code the server prints:

<!-- example: examples/orders_client/main.go -->
```go
// Reserves parts from examples/orders_server, using the contact code it prints.
//
//	go run ./examples/orders_client <contact code> [host] [port]
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"strconv"

	hop "github.com/hopmesh/hop-sdk-go"
)

type order struct {
	ID   string `json:"id"`
	Part string `json:"part"`
	Qty  int    `json:"qty"`
}

type answer struct {
	Part  string `json:"part"`
	Qty   int    `json:"qty"`
	Left  int    `json:"left"`
	Error string `json:"error"`
}

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: orders_client <contact code> [host] [port]")
	}
	code, host, port := os.Args[1], "localhost", 9944
	if len(os.Args) > 2 {
		host = os.Args[2]
	}
	if len(os.Args) > 3 {
		var err error
		if port, err = strconv.Atoi(os.Args[3]); err != nil {
			log.Fatalf("port: %v", err)
		}
	}

	client, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}
	defer client.Close()
	if _, err := hop.Dial(client, host, port); err != nil {
		log.Fatal(err)
	}

	for _, o := range []order{{"van-7-1", "belt-a42", 2}, {"van-7-2", "belt-a42", 4}} {
		args, err := json.Marshal(o)
		if err != nil {
			log.Fatal(err)
		}
		status, body, err := client.Request(code, "parts/orders", "reserve", args)
		var timeout *hop.TimeoutError
		if errors.As(err, &timeout) {
			// Not cancelled: the order can still be placed, and its id keeps a retry from doubling it.
			log.Fatalf("no reply yet to request %x: %v", timeout.RequestID, err)
		} else if err != nil {
			log.Fatal(err)
		}
		var a answer
		if err := json.Unmarshal(body, &a); err != nil {
			log.Fatalf("%d %s", status, body)
		}
		if a.Error != "" {
			fmt.Println(status, a.Error)
		} else {
			fmt.Printf("%d reserved %d x %s, %d left\n", status, a.Qty, a.Part, a.Left)
		}
	}
}
```

It prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Replying

`Handle` answers a request by returning a value. `req.From` is a verified identity, not a spoofable
header, and `req.JSON(&v)` decodes the arguments.

| The handler returns | The caller gets |
| --- | --- |
| `hop.JSON(status, v)` or `hop.Text(status, s)` | that status and body |
| `&hop.Response{Body: b}` | 200 and `b` |
| `nil, nil` | 204 and an empty body |
| an error, or it panics | a second attempt at once, a third a second later, then 500 `the handler failed` |

The error text is logged on your side and never sent. A value `hop.JSON` cannot encode, or a body too
large for libhop, is a 500 with no second attempt. A handler that calls `runtime.Goexit` has failed
like one that panics.

`On(service, func(req *hop.Request, reply hop.Reply))` is the same thing for a reply sent by calling
`reply(status, body)`, during the handler or after it returns. A request gets one reply: a second
`reply` returns `false`. A reply libhop refuses also returns `false`, and the caller gets 500.

A handler runs once per request, off the pump, so it may block or call `Request` itself. Handlers run
one at a time unless you pass `hop.WithWorkers(n)`, which needs shared state to be locked.

A request for a service nobody registered is answered 404 `no such service` after two seconds, once
the endpoint has any handler.

On the calling side, `Request` takes a contact code or an address. Any reply, including 404 or 500, is
a normal `(status, body)`. No reply in `hop.DefaultRequestTimeout` (15 s, or your own with
`RequestTimeout`) is a `*hop.TimeoutError` carrying the `RequestID`. **The request is not cancelled**,
and delivery is at least once, so make handlers safe to repeat. An unknown address or a closed
endpoint fails at once.

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `hop.New()` runs an in-memory node with
ephemeral storage (state does not survive a process restart). To enable durability across restarts, pass
`hop.WithDBPath("/path/to/node.db")` (and optionally `hop.WithDBKey(...)` for encryption at rest). When
backed by persistent storage, handled state, ratchets, and unconsumed queues survive restarts. core is
poll-model, so the endpoint runs a pump goroutine (the node is thread-safe).

## Reachable by name

Make an endpoint reachable at `myaddress.com` with no new port. In Go a WS upgrade is a plain
`http.Handler`, so `Attach` wires the WSS bearer (`/_hop`) and the discovery route (`/.well-known/hop`)
into your mux in one call:

```go
package main

import (
	"log"
	"net/http"

	hop "github.com/hopmesh/hop-sdk-go"
)

func main() {
	server, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}
	server.Handle("parts/orders", func(req *hop.Request) (*hop.Response, error) {
		return hop.Text(200, "received"), nil
	})

	httpsServer := hop.NewHTTPServer(":443", http.NotFoundHandler()) // your app's handler
	if err := server.Attach(httpsServer, "wss://myaddress.com/_hop"); err != nil {
		log.Fatal(err)
	}
	log.Fatal(httpsServer.ListenAndServeTLS("cert.pem", "key.pem"))
}
```

`(*Endpoint).Attach` is mandatory and must run before any serve method. The returned server path installs
raw `ConnState` admission before TLS, one absolute five-second TLS plus HTTP-head deadline, a 16 KiB
header cap, and bounded pending and WebSocket workers. Starting an unattached server or attaching after
start returns an error; these limits cannot be left as optional caller configuration.

A client reaches it by name, verified end to end:

```go
package main

import (
	"fmt"
	"log"

	hop "github.com/hopmesh/hop-sdk-go"
)

func main() {
	client, err := hop.New()
	if err != nil {
		log.Fatal(err)
	}
	defer client.Close()

	address, err := client.DialByName("https://myaddress.com", false)
	if err != nil {
		log.Fatal(err)
	}
	status, body, err := client.Request(address, "parts/orders", "reserve",
		[]byte(`{"id":"van-7-1","part":"belt-a42","qty":2}`))
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(status, string(body))
}
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still can't forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode, over the same C ABI every Hop SDK binds (via
cgo), with zero core changes:

| Endpoint                      | libhop C ABI                                               |
| ----------------------------- | ---------------------------------------------------------- |
| `server.Handle(svc, h)`, `On` | `hop_subscribe` + `hop_poll_service_requests`              |
| the returned reply, `reply`   | `hop_send_service_response` (status is a `uint16`)         |
| `client.Request(...)`         | `hop_send_service_request` + `hop_poll_service_responses`  |
| the Internet bearer           | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

Install `libhop` and export the `HOP_PREFIX` environment shown above, then:

```sh
go test ./...               # raw ABI + in-process + TCP + reach record + WSS discovery, all pass
go run ./examples/echo      # the On / reply DX in-process
go run ./examples/tcp       # the same round trip over a real TCP bearer
go run ./examples/discovery # the full reachable-by-name chain (HTTPS + WSS)
```

Two-process shape (the parts desk above, a standalone server plus a client that dials it):

```sh
go run ./examples/orders_server                  # prints its contact code, listens on tcp port 9944
go run ./examples/orders_client <contact code> localhost 9944
```

(The raw C ABI round trip lives in `TestRawRoundTrip`, since Go's FFI layer is unexported; `go test`
runs it.)

## Status

Prototype. Built and working: `Handle`, `On` and `reply`, the client `Request`, the in-process / TCP / WSS bearers,
base58 addressing, reach records (`SignReach` / `VerifyReach`) with `Attach` / `DialByName` discovery,
sibling-replica clustering, and the ABI-version assert. HNS name publish/resolve and multi-tenant hosting
are on the roadmap (each an SDK-level follow-up, not a core change).

## The Hop family

`hop-sdk-go` is one of several SDKs over the same C ABI. Same surface, your language:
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
