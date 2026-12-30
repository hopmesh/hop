# sdk/react-native

The **cross-platform React Native client SDK**: one TypeScript surface (`@hop-mesh/react-native`) over
the two native Hop client SDKs. It stages Swift and Kotlin sources plus native libraries inside the
package. It adds no protocol: it marshals values across the RN bridge and mirrors the native `HopNode`
surface.

```
src/base64.ts   dependency-free base64 <-> bytes + utf8 helpers (the single JS encode/decode point)
src/types.ts    the public value types (HopMessage/HopStatus/service req+resp/open+send options)
src/native.ts   the bridge contract (HopNativeModule) + lazy react-native accessors + a test seam
src/node.ts     HopNode: one method per bridge call; takes native+emitter by injection (unit-testable)
src/services.ts node.on / node.request: the reply contract, in JavaScript over the pump's events
examples/       orders.ts, the README's shared example; npm test compiles and runs it
src/index.tsx   the Hop factory (ephemeral/withSecret/open) + HopAddress; wires the real native module
ios/            HopMesh.swift (RCTEventEmitter wrapping the Swift HopNode) + HopMesh.m (RCT_EXTERN)
android/        HopMeshModule.kt (wraps the Kotlin HopNode) + HopMeshPackage.kt + build.gradle
HopMesh.podspec React-Core + staged Swift sources and XCFramework
.github/actions/ci  the composite action the ROOT ci.yml calls (this package's only gate)
```

## Native staging

`scripts/stage-native.mjs` stages sources and native libraries into the gitignored `ios/vendor` and
`android/vendor` directories. Use `--bundle` for signed native release artifacts, `--platform` to select
one platform, and `--sources-only` for compilation checks. The `prepack` check refuses source-only
staging, modified or unlisted vendor files, and publishing from tree mode.

## The bridge contract (keep all three sides in lockstep)

`src/native.ts` `HopNativeModule` is the source of truth for the JS <-> native surface. Every method is
implemented in BOTH `ios/HopMesh.swift` (+ the `RCT_EXTERN_METHOD` selector in `HopMesh.m`) and
`android/.../HopMeshModule.kt`. Change one, change all three, or a call silently no-ops on one platform.

This rule is enforced by `tools/rn-bridge-lockstep-guard.py`, which runs in CI and fails the build if
any method is missing from any side.

- **Binary crosses as base64, addresses as base58.** The RN bridge only carries JSON scalars. Bodies,
  32-byte ids, and secrets are base64 strings; addresses are base58 strings (the native `HopAddress`
  helpers do the conversion so `send`/`isSecured` can take the human-facing form). `base64.ts` is the
  only JS place that touches the encoding.
- **Node handles are opaque integers** minted natively, one per `HopNode`. A persistent open that fails
  resolves `-1` (JS maps that to `null`), matching the native `open` returning nil on a bad path.
- **The core is poll-model.** Nothing is delivered until `start()` runs the native pump, which ticks,
  drains outbound (emitted as `HopMesh:outgoing` for a JS bearer), and polls the inbox, the hops://
  queues and the hps:// queues, emitting one event per item. Events carry `node: <handle>` so `HopNode`
  filters to its own handle. The hps:// message poll is the NON-accepting one, like the inbox poll, so a
  publication survives a JS-side crash and is redelivered until `acceptHpsMessage`; the hps:// invite
  poll is take-and-clear, so a host must persist what the event hands it.

## Testability

`node.ts` and the pure helpers never import `react-native` at module top level (`native.ts` requires it
lazily). Tests inject a fake module via `__setHopNativeForTesting` and a fake emitter, so the whole JS
layer runs under plain Node. See `test/*.test.cjs`.

## Verify

`npm install` then `npm test` (runs `tsc` to `lib/`, compiles `examples/` and runs the `node --test` suite). `npm run typecheck`
for types only. CI runs the package action and compiles the native halves through HopDemo. Keep the
surface in sync with `sdk/apple`
`Sources/Hop/Hop.swift` and `sdk/android` `src/main/kotlin/sh/hopme/Hop.kt`.

## Do not

- Do not add em-dashes or en-dashes anywhere (repo-wide law; the token guard scans this subtree).
- Do not let `node.ts`/`base64.ts`/`types.ts` import `react-native` at the top level, or the unit tests
  stop running under Node.
