<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop_endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Elixir service.</b><br>
  A Phoenix/Plug-shaped endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over <code>hop-core</code> via a Rustler NIF.
</p>

<p align="center">
  <a href="https://hex.pm/packages/hop_endpoint"><img src="https://img.shields.io/hexpm/v/hop_endpoint?color=7a5299&label=hex" alt="hex"></a>
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/elixir-%E2%89%A51.15-6ea8fe" alt="elixir >=1.15">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop` is the **server side**: your Elixir service becomes a first-class address on the mesh, so senders
hand messages straight to it. Self-host is a dependency, not an ops project. No inbound port to open to
the world, no bearer tokens to rotate, no message queue to run: the sender identity is authenticated by
the ratchet, and delivery is durable and store-and-forward.

## Install

Add it to `mix.exs`:

```elixir
def deps do
  [{:hop_endpoint, "~> 0.0"}]
end
```

The native side is a **Rustler NIF** that compiles `hop-core`, the Rust protocol core, into your app on
the first `mix` build, so you need a Rust toolchain present. The Hex archive includes the exact four
Rust crates needed by the NIF under `native/vendor` plus `native/Cargo.lock`; no path escapes the Hex
package and no monorepo checkout is required. Those protocol sources are Apache-2.0, as is the
Elixir wrapper. `:ssl`, `:public_key`, and `:crypto` power the WSS bearer and discovery,
with no third-party WebSocket deps.

## Quick start

A parts desk: a technician reserves a part from their van's stock list. The server:

<!-- example: examples/orders_server.exs -->
```elixir
# The parts desk server: a technician reserves a part from their van's stock list.
#   PORT=9944 mise exec -- mix run examples/orders_server.exs
alias Hop.{Endpoint, Request, TcpBearer}

{:ok, desk} = Agent.start_link(fn -> %{stock: %{"belt-a42" => 5}, placed: %{}} end)
{:ok, server} = Endpoint.start_link()

Endpoint.on(server, "parts/orders", fn %Request{} = req, reply ->
  %{"id" => id, "part" => part, "qty" => qty} = Jason.decode!(req.args)

  # Delivery is at least once, so a repeated order id gets the first answer back.
  {status, answer} =
    Agent.get_and_update(desk, fn %{stock: stock, placed: placed} = state ->
      left = Map.get(stock, part, 0)

      cond do
        receipt = placed[id] ->
          {{201, receipt}, state}

        qty > left ->
          {{409, %{error: "only #{left} left"}}, state}

        true ->
          receipt = %{part: part, qty: qty, left: left - qty}
          state = %{stock: %{stock | part => left - qty}, placed: Map.put(placed, id, receipt)}
          {{201, receipt}, state}
      end
    end)

  reply.(status, answer)
end)

{:ok, _} = TcpBearer.listen(server, String.to_integer(System.get_env("PORT", "9944")))
IO.puts("contact code: #{Endpoint.contact_code(server)}")
Process.sleep(:infinity)
```

The client takes the contact code the server printed:

<!-- example: examples/orders_client.exs -->
```elixir
# The parts desk client. Run orders_server.exs first and pass the contact code it prints.
#   mise exec -- mix run examples/orders_client.exs <contact code> [host] [port]
alias Hop.{Endpoint, TcpBearer}

{code, host, port} =
  case System.argv() do
    [code | rest] ->
      {code, Enum.at(rest, 0, "localhost"), String.to_integer(Enum.at(rest, 1, "9944"))}

    [] ->
      IO.puts(:stderr, "usage: mix run examples/orders_client.exs <contact code> [host] [port]")
      System.halt(2)
  end

{:ok, client} = Endpoint.start_link()
{:ok, _} = TcpBearer.dial(client, host, port)

for {id, qty} <- [{"van-7-1", 2}, {"van-7-2", 4}] do
  order = %{id: id, part: "belt-a42", qty: qty}
  {:ok, status, body} = Endpoint.request(client, code, "parts/orders", "reserve", order)

  case Jason.decode!(body) do
    %{"error" => error} ->
      IO.puts("#{status} #{error}")

    %{"part" => part, "qty" => reserved, "left" => left} ->
      IO.puts("#{status} reserved #{reserved} x #{part}, #{left} left")
  end
end

Endpoint.close(client)
```

It prints:

```text
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Replying

A one-argument handler's return value is the reply, with status 200:

```elixir
alias Hop.Endpoint

Endpoint.on(server, "time", fn _req -> DateTime.utc_now() end)
```

- A binary is sent as is. Anything else is encoded with `Jason`. `nil` or `:ok` is a 204 with an empty
  body.
- A two-argument handler, `fn req, reply -> ... end`, picks the status with `reply.(status, body)`, now
  or later from any process. Its return value is ignored. Only the first reply is sent; `reply` returns
  `false` for any later one, and when the reply could not be sent.
- `req.from` is a verified identity, not a spoofable header.
- Each request runs once in its own process, so a handler may block or call `request` itself. Requests
  are handled concurrently: keep shared state in a process, such as the `Agent` above.
- A handler that raises, throws, exits or dies is tried three times (at once, on the next tick, one
  second later). Then the caller gets 500 with the body `the handler failed`. The exception is logged
  here and never sent. A body that cannot be encoded is that 500 with no retry.
- A request for a service nobody registered gets 404 `no such service` after two seconds, once the
  endpoint has at least one handler.

## Calling

```elixir
alias Hop.Endpoint

case Endpoint.request(client, contact_code, "parts/orders", "reserve", order, 5_000) do
  {:ok, status, body} -> {status, body}
  {:error, {:timeout, request_id}} -> {:still_pending, request_id}
  {:error, reason} -> {:not_sent, reason}
end
```

- `request` takes a contact code, or the base58 or raw address of a code already learned.
- Every reply is `{:ok, status, body}`, 404 and 500 included.
- A timeout (15 seconds by default) is a value, not an exit, and it does **not** cancel the request: it
  may still be delivered and handled, so give orders an id the server can recognise.
- An address that cannot be used, or a closed endpoint, is `{:error, reason}` at once.

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `Hop.Endpoint.start_link([])` runs an in-memory
node whose state is ephemeral to the process lifetime. For restart durability across crashes or redeploys,
pass `db_path:` (and optionally `db_key:` for SQLCipher encryption-at-rest) along with a persisted `secret:` (or `key:`):

```elixir
# Persistent across process restarts:
alias Hop.Endpoint

{:ok, server} =
  Endpoint.start_link(
    db_path: "/var/lib/hop/service.db",
    secret: File.read!("/etc/hop/identity.key")
  )
```

It works when the peer is offline, and there is no auth layer to bolt on, the identity is cryptographic.
`Hop.Endpoint` is a `GenServer` that owns the node and runs the poll-model pump on a timer.

## Reachable by name

Make an endpoint reachable at `myaddress.com` with no new port, on a WSS bearer over Erlang's built-in
`:ssl`. `attach` wires the WSS bearer (`/_hop`) and the discovery route (`/.well-known/hop`) in one call:

```elixir
alias Hop.Endpoint

{:ok, _} = Endpoint.attach(server, 443, [certfile: cert, keyfile: key], "wss://myaddress.com/_hop")
```

A client reaches it by name, verified end to end:

```elixir
alias Hop.Endpoint

address = Endpoint.dial_by_name(client, "https://myaddress.com")
{:ok, 201, body} = Endpoint.request(client, address, "parts/orders", "reserve", order)
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still can't forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode. Elixir reaches it through a Rustler NIF that
binds the same `HopNode` Rust object the C ABI wraps (panic guards intact), with zero core changes:

| Endpoint                       | hop-core operation                                          |
| ------------------------------ | ----------------------------------------------------------- |
| `Hop.Endpoint.on(svc, fun)`    | subscribe + poll service requests                           |
| a handler's return or `reply`  | send service response (status is a `uint16`)                |
| `Hop.Endpoint.request(...)`    | send service request + poll service responses               |
| the Internet bearer            | link up / bytes received / drain outgoing                   |

`Hop.TcpBearer` moves opaque frames over `:gen_tcp` with `packet: 4`; core does the Noise handshake and
all crypto over those bytes.

## Examples

Elixir and Erlang come from mise (`.mise.toml` pins them). Rustler compiles the native crate on the first
run:

```sh
mise trust
mise exec -- mix deps.get
mise exec -- mix test                           # round trips + reach record + WSS discovery, all pass
mise exec -- mix run examples/raw_roundtrip.exs # raw round trip through the NIF (Hop.Native)
mise exec -- mix run examples/echo.exs          # the DX in-process
mise exec -- mix run examples/tcp.exs           # the same round trip over a real TCP bearer
mise exec -- mix run examples/discovery.exs     # the full reachable-by-name chain (HTTPS + WSS)
```

Two-process shape (the parts desk above: a standalone server plus a client that dials it):

```sh
mise exec -- mix run examples/orders_server.exs     # prints its contact code, listens on 9944
mise exec -- mix run examples/orders_client.exs <contact code> localhost 9944
```

## Status

Prototype. Built and working: `on` / `reply` / `request`, the GenServer pump, the TCP / WSS bearers,
base58 addressing, reach-record `attach` / `dial_by_name` discovery, and sibling-replica clustering. HNS
name publish/resolve and multi-tenant hosting are on the roadmap (each an SDK-level follow-up, not a core
change).

## The Hop family

`hop_endpoint` is one of several SDKs over the same protocol core. Same surface, your language:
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
