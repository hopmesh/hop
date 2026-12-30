# sdk/

The language wrappers over the C ABI (`sdk/hop.h`). A thin, type-safe shim so callers never touch raw
FFI, and the wrapper cannot drift from the header without the drift guard noticing.

```
sdk/hop.h      the generated C ABI header: the universal contract for every platform
sdk/apple      the Swift wrapper + xcframework packaging (its own sdk/apple/build-xcframework.sh)
sdk/android    the Kotlin/JVM wrapper via JNA (loads libhop; Android bearers + the app use it)
sdk/compose    the Compose Multiplatform CLIENT UI SDK (see sdk/compose/CLAUDE.md): a reactive HopClient
               + drop-in composables over the HopEngine seam; commonMain logic runs on Android, Desktop,
               iOS. On the JVM the seam is filled by sdk/android's JNA HopNode; on iOS by sdk/apple
sdk/node       the SERVER-side endpoint SDK via koffi (see sdk/node/CLAUDE.md): host a mailbox in a
               backend with an Express/Fastify-shaped hop.on/reply surface over the same C ABI
sdk/elixir     the Elixir SERVER endpoint SDK via a Rustler NIF (see sdk/elixir/CLAUDE.md): a
               Phoenix/Plug-shaped Hop.Endpoint; binds the `hop` crate's Rust API, not the C header
sdk/python     the Python SERVER endpoint SDK via ctypes (see sdk/python/CLAUDE.md): a Flask/FastAPI-
               shaped HopEndpoint over the C ABI; zero third-party deps (ctypes is stdlib)
sdk/go         the Go SERVER endpoint SDK via cgo (see sdk/go/CLAUDE.md): an net/http-shaped
               hop.Endpoint over the C ABI (C trampolines + runtime/cgo.Handle for the sink callbacks)
sdk/ruby       the Ruby SERVER endpoint SDK via Fiddle (see sdk/ruby/CLAUDE.md): a Sinatra/Rails-shaped
               Hop::Endpoint over the C ABI; zero gems (Fiddle is stdlib FFI, like ctypes)
sdk/crystal    the Crystal SERVER endpoint SDK via `lib` bindings (see sdk/crystal/CLAUDE.md): a
               Sinatra/Rails-shaped Hop::Endpoint over the C ABI; zero shards, block AND channel surface
sdk/iyi        the iyi SERVER endpoint SDK via `lib` bindings (see sdk/iyi/CLAUDE.md): a block-scoped
               Endpoint over the C ABI; zero packages, mirrored as hop-sdk-iyi for `iyi get`
sdk/flutter    the Dart/Flutter SERVER endpoint SDK via dart:ffi (see sdk/flutter/CLAUDE.md): an
               Express/Flask-shaped HopEndpoint over the C ABI; plain Dart (runs under `dart test` AND in
               a Flutter app), one dependency (package:ffi), single-threaded pump (no lock)
```

The layout is `sdk/<target>` (one wrapper package per binding target), matching the repo-wide
purpose/platform axis. `apple`/`android` are CLIENT SDKs (run a node on a device); `node`/`elixir`/
`python`/`go`/`ruby`/`crystal`/`iyi`/`flutter` are SERVER SDKs (host a mailbox in a service). Each is one
package, so the target dir *is* the package (no extra name level, unlike `bearers/<platform>/*` which
holds several). C-FFI targets (`node` koffi, `python` ctypes, `go` cgo, `ruby` Fiddle, `crystal` `lib`,
`iyi` `lib`, `flutter` dart:ffi) bind `sdk/hop.h`; Rust-hosting runtimes (Elixir via Rustler) bind the `hop` crate
directly. Design: `docs/endpoint-sdk.md`.

`compose` is the one CLIENT SDK that binds no ABI itself: it is a UI layer that sits ABOVE the other
client SDKs behind its own `HopEngine` seam (JVM fills it with `sdk/android`'s JNA `HopNode`, iOS with
`sdk/apple`). So it is still `sdk/<target>` and still one package, but its "binding target" is Compose
Multiplatform rather than a language FFI. See `sdk/compose/CLAUDE.md`.

## FFI discipline (do not "clean up")

- **JNA bool returns are declared `Byte`, never `Boolean`.** libhop returns a 1-byte C `_Bool`; the x86-64 SysV ABI does not zero the upper bits on a `false`, and JNA's `boolean` reads a full-width int, so a dirty-upper-bit `false` misreads as `true` (seen on x86-64 Linux). Every bool-returning native returns `Byte`, converted via `.toBool()`. `bool*` out-params are `ByteByReference`. Do not change these back.
- **JNA bool arguments are declared `Byte` too, never `Boolean`.** JNA marshals a JVM `Boolean` argument as a 32-bit int whose true value is -1, so the one-byte C bool arrives as 0xFF. Through 0.0.5 the four natives that take a bool (`hop_send_message`, `hop_send_to`, `hop_relay_add`, `hop_relay_report`) were declared `Boolean`: an optimised libhop stored that 0xFF in the bundle's `request_ack` flag, the stored bundle could not be decoded again, and a send that asked for a delivery confirmation returned an id and was never offered to a peer (measured on a Pixel 7 and on the JVM). Pass `.toCBool()`. Two things now stand behind that. `tools/codegen/verify-abi-signatures.py` rejects a `Boolean` (also nullable, or written `kotlin.Boolean`) on the `hop_*` natives and on the `Callback` interfaces they take; it does not resolve a type alias. And libhop reads every bool that crosses INTO it (the four arguments, the four callback return values) as "any non-zero byte is true" (`CBool` in `core/hop/src/cabi.rs`), so a wrong byte there no longer corrupts anything. A bool the wrapper reads BACK at the wrong width is still the wrapper's to get right. A debug libhop did not show the defect when measured (the old behaviour was undefined, so that is an observation and not a guarantee), and CI tests the wrappers against a debug libhop: a wrapper suite that passes there is not evidence about the optimised library that ships.
- **libhop is only ever handed the ten callback objects in `StandingSinks`, never one made per call.** Every callback OBJECT that JNA is handed costs a native trampoline and, on Android, a JNI global reference that is never released: JNA's Android build takes a strong reference where its other builds take a weak one (`NO_WEAK_GLOBALS`), and what that reference pins keeps the registration reachable, so collecting the callback object frees nothing. Through 0.0.7 `HopNode` built a new callback inside each `drainOutgoing` and each poll; a host that pumps six of those a little under four times a second (the React Native module's pump at its default 250 ms) used up Android's 51,200 global references in about forty minutes and was aborted (#562, seen in Grit on a Pixel 7). A native call now passes the process's standing sink for its callback type and lends it the caller's sink for the length of the call (`serving`), kept per thread because libhop calls back on the calling thread. `HopNodeCallbackReuseTest` stands in front of the bound library: it fails when a native is handed any other object, and when a native that takes a callback is missing from its pass.
- **uint8_t fields are `UByte`, not signed `Byte`** at the public surface (a hop count >= 128 would render negative). The FFI boundary keeps `Byte` for marshalling; reinterpret via `.toUByte()` when building the public value (see `HopMessage.hops`, `HopStatus.forwardHops`).
- `HOP_ABI_VERSION` is asserted at load so a wrapper built against a newer header fails loudly.

## Verify

Kotlin: `gradle test jacocoTestReport jacocoTestCoverageVerification` with `HOP_LIBDIR` pointing at a
built libhop (`cargo build -p hop --release --locked`); without the lib the JNA tests self-skip and the 80% gate fails,
keeping the grade honest. Swift: `swift test` in `sdk/apple`.
