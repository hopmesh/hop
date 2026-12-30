<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">hop_endpoint</h1>

<p align="center">
  <b>Receive Hop messages in your Dart or Flutter app.</b><br>
  A first-class endpoint on the <a href="https://hopme.sh">Hop</a> mesh, over the <code>libhop</code> C ABI via <code>dart:ffi</code>.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-Apache--2.0-3ddc84" alt="license">
  <img src="https://img.shields.io/badge/dart-%E2%89%A53.1-0175c2" alt="dart >=3.1">
</p>

---

Hop is a **delay-tolerant mesh**: end-to-end encrypted datagrams that hop device to device, over BLE,
Wi-Fi, and the internet, until they reach the person or service you meant. Held, never dropped.

`hop_endpoint` makes your Dart service or Flutter app a first-class address on the mesh, so senders hand
messages straight to it. No inbound port to open to the world, no bearer tokens to rotate, no message
queue to run: the sender identity is authenticated by the ratchet, and delivery is durable and
store-and-forward. One dependency (`package:ffi`), the same C ABI every Hop SDK binds.

## Install

```sh
dart pub add hop_endpoint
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

Choose the archive for your platform and architecture when using another target. In a Flutter app,
bundle the platform shared library so the loader finds it by name (see [Flutter](#flutter) below).
Dart 3.1+ is required.

## Quick start

```dart
import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main() async {
  final hop = HopEndpoint();

  // What the handler returns is the reply.
  hop.on('time', (req) => DateTime.now().toIso8601String());

  await listen(hop, 9944); // reachable over TCP
  print(hop.contactCode); // hand this to callers (or publish a name, below)
}
```

**The DX looks like HTTP; the semantics are better.** Inbound is a store-and-forward consume; a reply
is a new addressed message that may arrive later. By default, `HopEndpoint()` runs an in-memory node with
ephemeral storage (state does not survive a process restart). To enable durability across restarts, pass
`dbPath: '/path/to/node.db'` (and optionally `dbKey: ...` for encryption at rest). When backed by
persistent storage, handled state, ratchets, and unconsumed queues survive restarts. core is poll-model,
so the endpoint runs a periodic pump on the isolate's event loop (single-threaded, so there is no locking).

## Replying

A handler takes the request and returns the reply:

| It returns                                              | The caller gets                |
| ------------------------------------------------------- | ------------------------------ |
| a `String`, bytes, or anything `jsonEncode` takes       | 200 with that body             |
| `HopResponse(status, body)` or `HopResponse.json(...)`  | that status and body           |
| nothing (`null`)                                        | 204 with an empty body         |

`req` carries `from` (the verified sender), `service`, `method`, `text` and `json`. A `List<int>` is
sent as raw bytes, so use `HopResponse.json` for a JSON array of integers.

- A handler may be `async` and may call `hop.request`. It runs once per request while in progress.
- A handler that throws gets 3 attempts (at once, on the next tick, 1 s later), then the caller gets
  500 `the handler failed`. The exception stays on your side (`onError`, or stderr).
- A request for a service nobody registered is answered 404 `no such service` after 2 s.
- Delivery is at least once: if acting twice matters, dedupe on your own id (see the parts desk).

## Calling another endpoint

```dart
import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main(List<String> args) async {
  final code = args[0]; // the contact code the server printed
  final hop = HopEndpoint();
  await dial(hop, 'localhost', 9944);
  try {
    final resp = await hop.request(code, 'time', 'get');
    print('${resp.status}: ${resp.text}');
  } on HopTimeoutException catch (e) {
    print('no reply yet to request ${e.requestId}');
  } finally {
    hop.close();
  }
}
```

The first argument is a contact code, a base58 address, or 32 raw bytes. `args` may be a `String`,
bytes, or a JSON value. A 404 or 500 is a normal response, not an exception. `request` throws at once
for an address it cannot send to, and `HopTimeoutException` (with the `requestId`) after `timeout`
(default 15 s). A timeout does not cancel the request: it may still be delivered and handled, and a
late reply to it is dropped.

## A parts desk

A technician reserves a part from a van's stock. The order `id` makes a repeat safe.

<!-- example: example/orders_server.dart -->
```dart
// The parts desk: reserve parts from a van's stock. Prints the contact code a
// client needs, then serves until interrupted. Run against a built libhop:
//   HOP_LIBDIR=../../target/release dart run example/orders_server.dart
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main() async {
  final stock = {'belt-a42': 5};
  // Order id -> receipt, so a repeated order is not reserved twice.
  final placed = <String, Map<String, Object>>{};
  final server = HopEndpoint();

  server.on('parts/orders', (req) {
    final {'id': String id, 'part': String part, 'qty': int qty} =
        req.json as Map<String, dynamic>;
    if (!placed.containsKey(id)) {
      final left = stock[part] ?? 0;
      if (qty > left) {
        return HopResponse.json(409, {'error': 'only $left left'});
      }
      stock[part] = left - qty;
      placed[id] = {'part': part, 'qty': qty, 'left': left - qty};
    }
    return HopResponse.json(201, placed[id]);
  });

  await listen(server, int.parse(Platform.environment['PORT'] ?? '9944'));
  print('contact code: ${server.contactCode}');
}
```

<!-- example: example/orders_client.dart -->
```dart
// Reserve parts from a running orders_server.dart. Run against a built libhop:
//   HOP_LIBDIR=../../target/release dart run example/orders_client.dart <contact code> [host] [port]
// ignore_for_file: avoid_print
import 'dart:io';

import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    print('usage: orders_client.dart <contact code> [host] [port]');
    exit(2);
  }
  final code = args[0];
  final host = args.length > 1 ? args[1] : 'localhost';
  final port = args.length > 2 ? int.parse(args[2]) : 9944;

  final client = HopEndpoint();
  await dial(client, host, port);
  for (final (id, qty) in [('van-7-1', 2), ('van-7-2', 4)]) {
    final res = await client.request(code, 'parts/orders', 'reserve',
        args: {'id': id, 'part': 'belt-a42', 'qty': qty});
    final answer = res.json as Map<String, dynamic>;
    final line = answer['error'] ??
        'reserved ${answer['qty']} x ${answer['part']}, ${answer['left']} left';
    print('${res.status} $line');
  }
  client.close();
}
```

The client prints:

```
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

## Reachable by name

Make an endpoint reachable at `myaddress.com` with no new port, on `dart:io`'s built-in TLS + WebSocket
(no third-party WebSocket package). `attach` wires the WSS bearer (`/_hop`) and the discovery route
(`/.well-known/hop`) in one call:

```dart
import 'dart:io';

import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main() async {
  final hop = HopEndpoint();
  hop.on('time', (req) => DateTime.now().toIso8601String());
  final ctx = SecurityContext()
    ..useCertificateChain('cert.pem')
    ..usePrivateKey('key.pem');
  await hop.attach(port: 443, context: ctx, publicUrl: 'wss://myaddress.com/_hop');
}
```

A client reaches it by name, verified end to end:

```dart
import 'package:hop_endpoint/hop_endpoint.dart';

Future<void> main() async {
  final client = HopEndpoint();
  final address = await client.dialByName('https://myaddress.com');
  final resp = await client.request(address, 'time', 'get');
  print(resp.text);
  client.close();
}
```

TLS proves the domain, a signed **reach record** proves the address, and the Noise handshake confirms it.
Spoof the `A` record or MITM the lookup and the attacker still cannot forge the cert or complete the
handshake as the address, and a request sealed to that address is unreadable to anyone else.

## Flutter

`hop_endpoint` is pure Dart (no Flutter import), so it drops into a Flutter app unchanged. Package the
`libhop` shared library per platform so the loader resolves it by name: Android `jniLibs/<abi>/libhop.so`,
iOS/macOS an embedded `libhop.dylib` (or a static xcframework), Windows `hop.dll`, Linux `libhop.so`.
Build the node in a long-lived object (an app-level singleton or a `provider`), register your `on(...)`
handlers, and drive a bearer. Keep the endpoint off the UI isolate if you push heavy traffic.

## How it maps to the core

The endpoint is a `hop-core` node in host-a-mailbox mode, over the same C ABI every Hop SDK binds (via
`dart:ffi`), with zero core changes:

| Endpoint                | libhop C ABI                                               |
| ----------------------- | ---------------------------------------------------------- |
| `hop.on(svc, fn)`       | `hop_subscribe` + `hop_poll_service_requests`              |
| the handler's return    | `hop_send_service_response` (status is a `uint16`)         |
| `hop.request(...)`      | `hop_send_service_request` + `hop_poll_service_responses`  |
| the Internet bearer     | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing`|

## Examples

Point `HOP_LIBDIR` at a built `libhop`, then:

```sh
dart test                          # in-process + TCP + reach + WSS discovery, all pass
dart run example/raw_roundtrip.dart # raw C ABI round trip (proves the dart:ffi bindings)
dart run example/echo.dart          # the hop.on / request DX in-process
dart run example/tcp.dart           # the same round trip over a real TCP bearer
dart run example/discovery.dart     # the full reachable-by-name chain (HTTPS + WSS)
```

The [parts desk](#a-parts-desk) as two processes:

```sh
dart run example/orders_server.dart                        # prints its contact code, listens on 9944
dart run example/orders_client.dart <contact code> localhost 9944
```

## Status

Prototype. Built and working: the `on` handler and its reply, the client `request`, the in-process / TCP /
WSS bearers, base58 addressing, reach-record `attach` / `dialByName` discovery, sibling-replica
clustering, the ABI-version assert, and a use-after-free-safe `close` (bearer callbacks that fire after
teardown short-circuit instead of touching a freed node). HNS name publish/resolve and multi-tenant
hosting are on the roadmap (each an SDK-level follow-up, not a core change).

## The Hop family

`hop_endpoint` is one of several SDKs over the same C ABI. Same surface, your language:
[node](https://www.npmjs.com/package/@hop-mesh/endpoint) &middot;
[python](https://pypi.org/project/hop-endpoint/) &middot;
[go](https://github.com/hopmesh/hop-sdk-go) &middot;
[ruby](https://rubygems.org/gems/hop-endpoint) &middot;
[crystal](https://github.com/hopmesh/hop-sdk-crystal) &middot;
[iyi](https://github.com/hopmesh/hop-sdk-iyi) &middot;
[elixir](https://hex.pm/packages/hop_endpoint) &middot;
flutter.
The protocol core is libhop / [hop-mesh-core](https://crates.io/crates/hop-mesh-core).
The in-tree crate is hop-core, published under the hop-mesh- prefix. The Flutter SDK is not published
yet, and libhop is the C ABI it exposes, not a separate release.

## License

[Apache-2.0](./LICENSE), embed it freely. The protocol core it binds (`hop-core`) is
also Apache-2.0.
