<p align="center">
  <img alt="Hop" src="https://hopme.sh/hop-mark.svg" width="200">
</p>

<h1 align="center">Hop for Embedded</h1>

<p align="center">
  <b>The Hop mesh on a microcontroller.</b><br>
  A small Arduino / ESP-IDF C++ class over the <code>libhop</code> C ABI, for ESP32 and friends.
</p>

Hop for Embedded runs a real Hop node on a microcontroller. It exposes forward-secret user messaging,
addressed `hops://` RPC, identity persistence, and a radio-neutral bearer seam over the same `libhop`
C ABI used by the other SDKs.

## Install

Hop for Embedded lives only in the Hop monorepo, at `sdk/embedded`. It is consumed as a sibling from
inside that tree, not as a separately published dependency: there is no PlatformIO registry package
and no release to fetch, because prebuilt distribution is not wired yet.

Point PlatformIO at the checkout:

```ini
[env:esp32dev]
platform = espressif32
framework = arduino
board = esp32dev
lib_deps = symlink:///path/to/monorepo/sdk/embedded
```

The library supplies `Hop.h` and needs a prebuilt `libhop` archive for each exact supported Rust
target. Each archive is bound to the canonical repository, full source SHA, tag/version, builder
workflow/run, target, size, and SHA-256 by a detached-signed manifest. `link-libhop.py` verifies the
signature and archive inventory before extracting only the target mapped to the selected MCU. The
PlatformIO build does not need the network once the signed archives are staged.

Build those archives locally with `tools/native-artifacts.py`, then stage the signed bundle:

```sh
python3 install-libhop.py --bundle /path/to/release-assets
```

`--bundle` is required and the installer fails closed without it. Use repeated
`--target <exact-triple>` options to install only the boards this checkout builds. The installer
requires the GitHub CLI (`gh`) to verify the bundle's Sigstore attestation and its canonical
workflow, source commit, runner, and subject inventory before anything is staged.

## Clock Contract

Hop protocol time is authenticated data. Bundle creation, advert expiry, rotating prekeys, mailbox
epochs, and receiver beacons require plausible Unix epoch milliseconds. Device uptime is not Unix
time.

After `begin()`, the node is initialized but intentionally not protocol-ready. Supply time in one of
two ways:

```cpp
#include <Hop.h>

// Yours: false until SNTP, GNSS, a trusted host, or an RTC has synchronized.
bool readTrustedUnixEpochMilliseconds(uint64_t &unixEpochMs);

void useClock(hop::Hop &node) {
  node.setUnixTimeProvider(readTrustedUnixEpochMilliseconds);
}
```

or anchor a one-time trusted sample for offline operation:

```cpp
#include <Arduino.h>
#include <Hop.h>

void anchorClock(hop::Hop &node, uint64_t trustedUnixEpochMs) {
  node.synchronizeClock(trustedUnixEpochMs, static_cast<uint32_t>(millis()));
}
```

Then pump with a local monotonic counter:

```cpp
#include <Arduino.h>
#include <Hop.h>

void pump(hop::Hop &node) {
  hop::ClockStatus status = node.tick(static_cast<uint32_t>(millis()));
  if (status != hop::ClockStatus::Ready) {
    // Keep transports initialized, but wait. No authenticated Hop state is emitted.
  }
}
```

`millis()` is used only to advance elapsed local time and remains safe across rollover. It is never
used as the Unix epoch origin. A provider sample outside 2020 through 2099, behind the last accepted
time, or stale relative to monotonic progress closes the gate. A later valid sample reopens it. Every
restart begins in `WaitingForSync`; a prior process's clock anchor is not trusted implicitly.

For ESP32, obtain epoch time from `gettimeofday()` only after an explicit SNTP/RTC synchronization
gate. Do not use `esp_timer_get_time()`, FreeRTOS ticks, or Arduino uptime as protocol epoch time.

## Forward-Secret Messaging

User content uses `sendMessage`, which calls `hop_send_message`. It never falls back to statically
sealed service requests. The destination is a contact code, a base58 address, or 32 raw bytes.

```cpp
#include <Hop.h>

static hop::Hop node;

void chat(const char *peerContactCode) {
  node.onMessage([](const hop::Message &message) {
    if (message.text() == "ping") {
      node.reply(message, "pong");
    }
    return true; // synchronous acceptance; false requests redelivery
  });

  hop::SendResult result = node.sendMessage(peerContactCode, "ping", true);
  if (result.status == hop::OperationStatus::Deferred) {
    // Accepted locally, waiting for the peer prekey and a Double Ratchet session.
  }
}
```

`reply` sends a new one-way message to the sender. Nothing on the wire links it to the original.

`Ok` means a ratcheted bundle was emitted. `Deferred` means libhop accepted the message into its local
queue but has not emitted user content because no peer prekey/session is available yet. The minimal
embedded store is in-memory, so deferred state does not survive a device restart.

Every `Message` owns copies of its id, sender, content type, and body. Retaining or copying it after the
callback returns is safe.

## Addressed RPC

`hops://` service RPC is statically sealed by design and has explicit names so it cannot be mistaken
for chat. Serve a request by returning the reply, and call a service with its contact code:

```cpp
#include <Arduino.h>
#include <Hop.h>

static hop::Hop node;

void serveParts() {
  node.on("parts/orders", [](const hop::ServiceRequest &request) {
    // request.method and request.text() say what was asked.
    return hop::Reply(201, "{\"part\":\"belt-a42\",\"qty\":2,\"left\":3}");
  });
}

void reserveParts(const char *serverContactCode) {
  node.request(serverContactCode, "parts/orders", "reserve",
               "{\"id\":\"van-7-1\",\"part\":\"belt-a42\",\"qty\":2}",
               [](const hop::ServiceResponse &response) {
                 Serial.printf("%u %s\n", response.status, response.text().c_str());
               });
}
```

**Replying.**

- `return "text";` is status 200, `return hop::Reply(409, body);` is any other status, and
  `return hop::Reply();` is 204 with no body. A lambda with more than one kind of return needs
  `-> hop::Reply`. Bodies are text or bytes; JSON is yours to encode.
- The handler runs inside `tick()`, once per request. Delivery is at least once, so keep your own
  order id if running twice would matter.
- A handler that throws gets three attempts (now, the next tick, one second later), then the caller
  gets 500 `the handler failed`. The exception text goes only to `onHandlerError` on this device.
- A request for a service nobody registered gets 404 `no such service` after two seconds.

**Calling.**

- `request` returns at once with the request id in `SendResult::id`. The callback runs inside
  `tick()`, once, with whatever status came back.
- There is no timeout and nothing is cancelled. The callback is held until the reply lands, even if
  that is hours later, so do not queue requests without bound.
- A result other than `Ok` means nothing was sent (not begun, clock not ready, unknown address) and
  the callback will not run.

**By hand.** `onServiceRequest`, `sendServiceResponse`, `sendServiceRequest`, and
`onServiceResponse` still work. Use them to answer a request later: return `true` from
`onServiceRequest` and call `sendServiceResponse` when the work is done. `onServiceRequest` receives
whatever no `on` handler claimed, so it replaces the automatic 404. `onServiceResponse` receives
replies that no `request` callback is waiting for; return `false` to keep one queued and call
`acceptServiceResponse` once your work is durable.

## Examples

| Sketch | What it does |
| --- | --- |
| `examples/orders_server` | A parts desk: reserves stock and replies 201 or 409 |
| `examples/orders_client` | Orders 2 belts, then 4, and prints both answers |
| `examples/blink_send` | A button sends a forward-secret message |

The two orders sketches carry Hop over Wi-Fi TCP. Set the Wi-Fi name and password in both, flash the
server, then paste its printed contact code and IP address into the client. The client prints:

```text
201 reserved 2 x belt-a42, 3 left
409 only 3 left
```

The endpoint SDKs (Node, Python, Go and the rest) ship the same parts desk over the same TCP framing,
so either sketch can be paired with one of theirs.

## Bearer Seam

Hop does not own a radio. Once `ready()` is true, report links and frames:

```cpp
#include <Hop.h>

void onFrame(hop::Hop &node, uint64_t linkId, const uint8_t *frame, size_t frameLen) {
  node.linkUp(linkId, hop::LinkRole::Dialer); // once, when the link opens
  node.bytesReceived(linkId, frame, frameLen);
  node.linkDown(linkId); // when it closes
}
```

`onOutgoing` receives opaque frames to transmit. `linkUp` and `bytesReceived` return
`ClockNotReady` before trusted epoch time, preventing inbound work from creating near-zero protocol
records. `linkDown` remains available for cleanup after a later clock fault.

## Identity Persistence

```cpp
#include <Hop.h>

void saveIdentity(hop::Hop &node) {
  uint8_t secret[32];
  node.secret(secret); // save to NVS or flash
}

// On the next boot, before supplying a fresh trusted clock:
void restoreIdentity(hop::Hop &node, const uint8_t (&secret)[32]) {
  node.begin(secret, sizeof(secret));
}
```

## C ABI Mapping

| C++ surface | C ABI |
| --- | --- |
| `sendMessage`, `reply` / `onMessage` | `hop_send_message` / `hop_poll_inbox` |
| `on` | `hop_subscribe` / `hop_poll_service_requests` / `hop_send_service_response` |
| `request` | `hop_learn_contact_code` / `hop_send_service_request` / `hop_poll_service_responses` |
| `sendServiceRequest` | `hop_send_service_request` |
| `sendServiceResponse` | `hop_send_service_response` |
| `acceptServiceResponse` | `hop_accept_service_response` |
| `onServiceRequest` / `onServiceResponse` | `hop_poll_service_requests` / `hop_poll_service_responses` |
| `tick` after clock validation | `hop_node_tick` |
| bearer seam | `hop_link_up` / `hop_bytes_received` / `hop_drain_outgoing` |

`begin()` asserts ABI 8 through `hop_abi_version()` so a stale prebuilt archive fails at startup.
`tools/codegen/check-abi-version.sh` holds this sentence to the constant, so an ABI bump that forgets
this line reddens CI instead of leaving integrators a stale number to trust.
Every wrapper input consumed by C as exactly 32 bytes is size-checked before that pointer enters C.

## Host Tests

The mock-C host suite compiles the wrapper with strict warnings and covers clock gating, rollover,
restart behavior, exact symbol routing, complete RPC correlation, handler replies, retries and 404,
fixed-width rejection, and callback byte ownership. It also type-checks every example against a stub
Arduino core:

```sh
bash test/run-host-tests.sh
```

## License

[Apache-2.0](./LICENSE.md). The protocol core (`hop-core`, published on crates.io as
[hop-mesh-core](https://crates.io/crates/hop-mesh-core)) is also Apache-2.0.
