# HopDemo, React Native

The Hop demo app built once in React Native and run on both iOS and Android, alongside the two native
implementations in `apps/apple/HopDemo` (SwiftUI) and `apps/android/HopDemo` (Compose). Having the same
demo three ways is the point: it is the sharpest available test of whether the client SDKs really present
the same surface, and `src/demoFormat.ts` is a direct port of presentation logic that already exists twice
natively, so there is a parity target rather than a guess.

This replaces the React Native CLI's template README, which was generic boilerplate.

## Native integration

The app autolinks one `HopMesh` pod on iOS. The pod compiles the staged Swift sources and links the
staged XCFramework. On Android, the module compiles staged Kotlin sources and packages the four native
libraries; JNA resolves from Maven Central. No local Hop Maven repository or separate Hop pods are
needed.

## What this app actually demonstrates

It runs two paths at once, and they prove different things.

**In-process loopback** (`src/loopback.ts`). Two Hop nodes in this process, paired with each other. Not a
mock: bytes are produced by the real Rust core, sealed with real crypto, and delivered through the real
inbox, so a message shown as received genuinely round-tripped through `hop-core`. It needs no network at
all, which is what makes a simulator run worth something. What it cannot do, by construction, is reach a
second device.

**A real relay bearer** (`src/relayBearer.ts`). A link from this device's node to a `hop-relayd` WebSocket
front door, which is how a node on ANOTHER device reaches this one. That door is an opaque byte pipe:
`services/hop-relayd/src/main.rs` says in its own module docs that "each link packet is exactly one WS
binary frame, so WS supplies the framing" and that "the bearer carries opaque bytes and knows nothing
about the protocol", and its test
`serve_ws_upgrade_bridges_binary_frames_both_ways_and_reports_down` pins that contract from the other side
against a real client. So the bearer adds nothing to the wire: no length prefix (that is the raw-TCP
bearer, path A), no hello, no auth message. One core packet, one binary frame, both directions.

So the earlier claim in this file, that the app cannot demonstrate device-to-device delivery, is no longer
true. What each thing proves, precisely:

| claim | status |
|---|---|
| two devices exchange a real, sealed message through a real relay | the relay bearer is what makes this possible: the sender seals, the relay carries ciphertext it cannot read, the receiver opens it |
| radio discovery | the bridge registers BLE and LAN when the app has the required host keys and permissions; physical delivery requires device verification |
| the relay accepted this node | NOT what `relay-status: up` means. `up` is the socket plus the core link. The bearer cannot read the protocol, so only a message arriving proves the handshake completed |

The relay URL comes from `HOP_RELAY_URL`, falling back to `wss://relay.hopme.sh/`, and it is editable on
screen. The editable field is not a convenience: React Native's `setUpGlobals` defines `process.env`
carrying `NODE_ENV` only, and Metro's inline plugin substitutes exactly `process.env.NODE_ENV` and
`__DEV__`, so an arbitrary environment variable is undefined in a device build. Pointing two phones at a
relay on a LAN address therefore has to be doable at runtime, and it is.

A disconnected relay is redialed automatically, starting at one second and doubling to 30 seconds
plus up to one second of jitter. A link that stays up for 20 seconds resets the delay. Changing the
URL or closing the app stops the previous connection before starting another.

Two helpers are deliberately absent rather than stubbed: `makeQrBitmap` and `jpegDownscale` are platform
graphics APIs with no bundled React Native equivalent, and the UI states the QR code is unavailable
instead of rendering an empty box.

## Prerequisites

The Android SDK and NDK, a JDK, and the Rust Android targets. `mise` provides the JDK and Gradle in this
repo, so prefer `mise exec -- gradle` over a global install.

```sh
export ANDROID_HOME=/opt/homebrew/share/android-commandlinetools
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export JAVA_HOME=/opt/homebrew/opt/openjdk@17
export PATH="$JAVA_HOME/bin:$PATH"
export PATH="$HOME/.cargo/bin:$PATH"   # rustup's cargo, not Homebrew's, which has no Android targets
```

From the repo root, build and stage the Android libraries and sources:

```sh
bash tools/build-aar.sh
node sdk/react-native/scripts/stage-native.mjs --platform android
```

A signed release bundle can be staged with
`node sdk/react-native/scripts/stage-native.mjs --bundle /path/to/native-bundle`.

Then install and build from `apps/react-native/HopDemo`:

```sh
(cd ../../../sdk/react-native && npm ci)
npm ci
(cd android && ./gradlew :app:assembleDebug)
```

## Running the tests

```sh
npm run e2e:guard          # the gate. Fast, no device. Keeps steps and app testIDs in lockstep.
npm run e2e:dry            # informational listing of scenarios and steps
npm run e2e:build:android  # detox build
npm run e2e:android        # detox run on an emulator
npm run e2e:multi          # lists the scenarios that need real hardware
npx jest                   # unit tests, including the relay bearer's framing. No device, no relay.
```

`npm run e2e:guard` is the gate, and the dry run is not. `cucumber-js` does **not** fail on an undefined
step: it prints `Undefined` and exits 0, and neither `strict` in the config nor `--strict` on the command
line changes that. `e2e/testids.test.js` does fail, and it was proven to fail by sabotage in three
directions: renaming an app testID, deleting a step definition, and adding an undefined step to the
feature file.

`__tests__/relayBearer.test.ts` is the framing proof, and it is the reason no hardware is needed to trust
the bearer. It drives `connectRelay` against a fake WebSocket and a fake node and pins the wire behaviour
that fails invisibly: one outgoing packet becomes exactly one binary frame carrying the same bytes and no
header, one inbound frame becomes exactly one `bytesReceived` with the same bytes, frames arriving before
the link is up are held rather than dropped, a text frame is refused instead of being fed to the core, and
a close takes the core link down and reports `down`. It was proven able to fail by prefixing one byte to
the outgoing frame, which is exactly the mistake that would otherwise show up as a relay dropping the link
during the Noise handshake.

Scenarios tagged `@multi-device` need two or three physical phones. Their steps throw pending naming the
hardware required and assert nothing, because a scenario that appeared to prove a mesh relay while running
alone on an emulator would be worse than no test at all.

## Notes

The app declares Kotlin 2.2.10 and minSdk 29. The host must request Bluetooth permissions before
enabling BLE. On API 29 and 30, the app declares location permission, which must also be granted.
