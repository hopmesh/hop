//! Randomness for a freestanding wasm32 build: every random byte comes from one C function the
//! embedding module defines, so the archive carries no wasm-bindgen import.
//!
//! With no source set, or with a source that returns `false`, every backend below reports an error
//! and the caller panics (which traps on wasm32) or fails the handshake. No path keeps going with
//! the untouched, zeroed buffer. `core/hop/tests/wasm_random.mjs` proves that against the archive.
use core::num::NonZeroU32;

type Fill = extern "C" fn(ptr: *mut u8, len: usize) -> bool;

static SOURCE: std::sync::OnceLock<Fill> = std::sync::OnceLock::new();

/// Set the module's only source of random bytes: it fills `len` bytes at `ptr` from the host's
/// CSPRNG and returns true only when all of them were written. The first call wins and returns true;
/// call it before any node opens.
///
/// The name stays out of the `hop_*` prefix on purpose: it is not part of the C ABI in `sdk/hop.h`.
#[no_mangle]
pub extern "C" fn libhop_wasm_set_random(fill: Fill) -> bool {
    SOURCE.set(fill).is_ok()
}

fn fill(dest: *mut u8, len: usize) -> bool {
    SOURCE.get().is_some_and(|source| source(dest, len))
}

/// getrandom 0.2, behind `rand_core::OsRng`.
fn fill_v02(buf: &mut [u8]) -> Result<(), getrandom_v02::Error> {
    if fill(buf.as_mut_ptr(), buf.len()) {
        Ok(())
    } else {
        Err(NonZeroU32::new(getrandom_v02::Error::CUSTOM_START)
            .expect("CUSTOM_START is not zero")
            .into())
    }
}
getrandom_v02::register_custom_getrandom!(fill_v02);

/// The `--cfg getrandom_backend="custom"` hook. getrandom 0.3 (snow) and 0.4 (the dalek crates)
/// both call this one symbol; their `Error` types share one layout.
#[no_mangle]
unsafe extern "Rust" fn __getrandom_v03_custom(
    dest: *mut u8,
    len: usize,
) -> Result<(), getrandom_v04::Error> {
    if fill(dest, len) {
        Ok(())
    } else {
        Err(getrandom_v04::Error::UNSUPPORTED)
    }
}
