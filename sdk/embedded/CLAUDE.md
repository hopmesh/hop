# Hop for Embedded (`sdk/embedded`)

The embedded SDK: a thin Arduino / ESP-IDF C++ library (`hop::Hop`) over the `libhop` C ABI. It is the
MCU sibling of the other SDKs (a node on a microcontroller, not a server).

This component lives only in the Hop monorepo. It is not mirrored to a standalone repo and it is not
published to the PlatformIO registry, so there is no separately distributed `Hop` package to consume;
prebuilt distribution is not wired yet.

```
library.json          the PlatformIO manifest (name "Hop", Apache-2.0, framework arduino/espidf,
                      platform espressif32) + how the prebuilt libhop archive is linked per arch
src/Hop.h, Hop.cpp     the C++ wrapper: begin / synchronized Unix clock gate / monotonic tick,
                      forward-secret sendMessage/onMessage, service RPC (on/request plus the by-hand
                      calls), the bearer seam, and address/secret persistence. It declares the
                      extern "C" libhop functions it uses and calls them; the core owns crypto
include/               release contract notes for exact-target hop.h + libhop.a archives
link-libhop.py         verifies the signed manifest and extracts only the board's exact target archive
examples/blink_send/   forward-secret messaging with explicit SNTP/RTC readiness gating
examples/orders_server/ the shared parts desk, serving over Wi-Fi TCP
examples/orders_client/ the shared parts desk caller
test/stub/             a declarations-only Arduino core so the host suite can type-check the sketches
```

## Non-obvious things

- **It wraps the C ABI, it does not reimplement anything.** Every function in `Hop.cpp` maps to a
  `hop_*` call in the C ABI header. Do not add protocol logic here; if the wrapper needs something the C
  ABI does not expose, that is a change to the ABI (in `libhop` / `core/hop` upstream), not here.
- **Two clock domains.** `tick(monotonic_ms)` takes wrapping local cadence only. A trusted Unix
  epoch-millisecond provider or `synchronizeClock` gate supplies authenticated protocol time. Never
  pass uptime to `hop_node_tick`; clockless devices initialize and wait without publishing/sending.
- **Poll model.** The core never calls you asynchronously. Draining and delivery happen inside `tick`
  after the clock gate opens. Inbound message and RPC models copy C callback bytes before invoking the
  application handler; only `onOutgoing` retains the explicit borrowed-pointer contract.
- **Messaging versus RPC.** User content is `sendMessage` -> `hop_send_message` and is always Double
  Ratchet protected or deferred. Addressed service calls use the separate `on` / `request` surface
  (and the by-hand `sendServiceRequest` / `sendServiceResponse`).
- **Every response goes through `responseTrampoline`.** It claims ids that `request` is waiting on and
  leaves unknown ones queued for `onServiceResponse`. A nested `tick` from inside a callback only
  drains outgoing frames, so a handler is never re-entered.
- **No radio.** The library moves opaque bytes across a bearer seam (`linkUp`/`bytesReceived`/`linkDown`
  + the `onOutgoing` handler). BLE, LoRa, and Wi-Fi are the integrator's to wire; that is deliberate, an
  MCU has many possible radios.
- **The minimal build.** libhop for MCUs is `hop-core` compiled with its `minimal` feature (no UniFFI,
  no SQLite), so storage is in-memory; persist identity via `secret()` into NVS/flash and restore it
  with `begin(secret, 32)`.
- **ABI version pin.** `HOP_EMBEDDED_ABI_VERSION` must track the C ABI's `HOP_ABI_VERSION`; `begin()`
  asserts `hop_abi_version()` matches, so a wrapper paired with a stale prebuilt archive fails loudly.
- **Exact target archives.** The native artifact build cross-compiles each supported Xtensa and
  RISC-V target separately. `link-libhop.py` rejects unsigned, missing, duplicate, unexpected,
  traversing, wrong-target, or wrong-digest assets before extraction.

## Verify / build

PlatformIO: `pio pkg pack` (packages the library and validates `library.json`), and build the example
with `pio run -d examples/blink_send`. A full on-device build needs the prebuilt `libhop.a`. No
release publishes one, so build the exact-target archives locally with `tools/native-artifacts.py`
and stage them with `python3 install-libhop.py --bundle <dir>`; without a bundle, gate on the
manifest + a compile of the wrapper against a stub.
Run `bash test/run-host-tests.sh` for the strict-warning mock-C host contract suite.
There is no publish step: `install-libhop.py` requires a locally built `--bundle` and fails closed
without one.
