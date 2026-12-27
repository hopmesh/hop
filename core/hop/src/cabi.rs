//! libhop, the versioned C ABI for hop-core: the universal client SDK.
//!
//! This is the ONE contract every non-Rust client binds: mobile bearer libs (Swift/Kotlin via the
//! generated `hop.h`), C/C++ tools, and embedded FULL clients, e.g. an ESP32 that opens a node,
//! secures sessions, and pushes sensor data to a `hops://` service. cbindgen generates
//! `include/hop.h` from this module (see `cbindgen.toml`).
//!
//! It is the poll-model byte seam, link up / bytes in / link down / drain out, keyed by `LinkId`
//! (u64) + `HopLinkRole`, PLUS the full client surface (open, identity, subscribe, send). Nothing
//! transport-specific crosses it: no BLE, no beacon, no service id, pure bytes + ids. The optional
//! UniFFI layer (the rest of this crate) wraps the SAME `HopNode`, so mobile gets ergonomic bindings
//! while every other target binds this C ABI.

#![allow(clippy::missing_safety_doc)]

use std::ffi::{c_void, CStr};
use std::os::raw::c_char;
use std::sync::Arc;

use crate::HopNode;

/// Aggregate cap for variable-length byte slices crossing the C boundary. Larger application bodies
/// must be chunked by the caller; fixed-width keys use tighter per-call caps below.
pub const MAX_C_ABI_INPUT_BYTES: usize = 16 * 1024 * 1024;
/// Byte length written by [`hop_validate_wire_bundle`]. The layout is documented on that function.
pub const HOP_WIRE_BUNDLE_METADATA_LEN: usize = 211;
const MAX_C_ABI_PASSPHRASE_BYTES: usize = 4096;
const MAX_C_ABI_REACH_RECORD_BYTES: usize = 64 * 1024;

const WIRE_META_CONTENT_ID: usize = 61;
const WIRE_META_RECOGNITION_TAG: usize = 93;
const WIRE_META_RECOGNITION_EPHEMERAL: usize = 109;
const WIRE_META_MAILBOX_PRESENT: usize = 141;
const WIRE_META_MAILBOX: usize = 142;
const WIRE_META_INTEGRITY_KIND: usize = 144;
const WIRE_META_SIGNATURE_LEN: usize = 145;
const WIRE_META_SIGNATURE: usize = 147;

/// Which side opened a bearer link (the Noise role). Mirrors hop-core's internal `Role`.
#[repr(C)]
pub enum HopLinkRole {
    /// We dialed out (BLE central / TCP connect / Wi-Fi inviter) → Noise initiator.
    Dialer = 0,
    /// A peer connected in (peripheral / listener / invitee) → Noise responder.
    Acceptor = 1,
}

/// The kind of `hps://` topic hosted at a path (DESIGN.md §32). Mirrors hop-core's `ServiceKind`.
#[repr(C)]
pub enum HopHpsKind {
    /// Anyone with the content key reads AND writes; each publication signed by its writer.
    Channel = 0,
    /// Only the owner broadcasts (signed by the service key); subscribers read.
    Service = 1,
}

/// Who may obtain a topic's keys (DESIGN.md §32). Mirrors hop-core's `AccessMode`.
#[repr(C)]
pub enum HopHpsAccess {
    /// Keys handed to anyone who asks (anonymous membership).
    Open = 0,
    /// Requester asks; the host approves before keys are handed off.
    RequestToJoin = 1,
    /// Host invites a destination; the destination accepts, then receives keys.
    Invite = 2,
}

/// Whether a topic announces itself for discovery (DESIGN.md §32). Mirrors hop-core's `Visibility`.
#[repr(C)]
pub enum HopHpsVisibility {
    /// Reachable only by a known address+path or an invite.
    Private = 0,
    /// Host broadcasts an (app-encrypted) discovery advert so same-app peers can browse it.
    Discoverable = 1,
}

/// A C `bool` crossing INTO libhop: an argument, or the value a caller-supplied callback returns.
/// It is read as the byte it occupies, never as a Rust `bool`.
///
/// A Rust `bool` is only valid as 0 or 1, and a foreign caller does not have to honour that. JNA
/// marshals a JVM `Boolean` argument as a 32-bit int whose true value is -1, which arrives here as
/// the byte 0xFF. With the parameter typed `bool`, an optimised build copied that byte verbatim into
/// the stored bundle's `request_ack` flag; the stored bundle could then no longer be decoded, so a
/// send that asked for a delivery confirmation returned an id and was never offered to any peer.
/// Every bool input is therefore typed `CBool` and read through [`CBool::get`], which treats any
/// non-zero byte as true, the same conversion C applies when it makes a `_Bool`.
///
/// The header does not change: `cbindgen.toml` renames this to `bool`, and a `_Bool` and a byte are
/// passed the same way, so a C caller still passes a `bool`. Values libhop hands OUT (returns,
/// `bool *` out-params, callback arguments) stay Rust `bool`, which Rust itself keeps at 0 or 1.
#[repr(transparent)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CBool(u8);

impl CBool {
    /// Wrap the raw byte a foreign caller passed. Any value is accepted.
    pub const fn from_byte(byte: u8) -> Self {
        CBool(byte)
    }

    /// The truth value: any non-zero byte is true.
    #[inline]
    pub const fn get(self) -> bool {
        self.0 != 0
    }
}

impl From<bool> for CBool {
    fn from(value: bool) -> Self {
        CBool(value as u8)
    }
}

// ---- internal helpers (not exported) ----------------------------------------------------------

unsafe fn node_ref<'a>(node: *const HopNode) -> Option<&'a HopNode> {
    if node.is_null() {
        None
    } else {
        Some(&*node)
    }
}

struct ActiveNodeGuard(*const HopNode);
impl Drop for ActiveNodeGuard {
    fn drop(&mut self) {
        unsafe {
            Arc::decrement_strong_count(self.0);
        }
    }
}

unsafe fn node_guard<'a>(node: *const HopNode) -> Option<(&'a HopNode, ActiveNodeGuard)> {
    if node.is_null() {
        None
    } else {
        Arc::increment_strong_count(node);
        Some((&*node, ActiveNodeGuard(node)))
    }
}
unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    CStr::from_ptr(p).to_str().ok()
}

/// Build a NUL-terminated C string for a sink callback, STRIPPING any interior NUL bytes rather than
/// collapsing the whole value to empty (audit LOW: the sinks used `CString::new(s).unwrap_or_default()`,
/// which on an interior NUL silently dropped the entire content-type / service / method / endpoint to
/// `""`). None of those fields legitimately contains a NUL, so filtering is lossless for valid input and
/// preserves as much as possible for a hostile one, instead of a silent total loss.
fn c_string_lossy(s: String) -> std::ffi::CString {
    match std::ffi::CString::new(s) {
        Ok(c) => c,
        Err(e) => {
            let filtered: Vec<u8> = e.into_vec().into_iter().filter(|&b| b != 0).collect();
            std::ffi::CString::new(filtered).unwrap_or_default()
        }
    }
}
unsafe fn slice<'a>(p: *const u8, len: usize) -> &'a [u8] {
    bounded_slice(p, len, MAX_C_ABI_INPUT_BYTES).unwrap_or(&[])
}

/// Validate lengths before constructing a Rust slice. A NULL pointer is valid only for an empty
/// slice, and an over-limit length is rejected before the pointer is dereferenced.
unsafe fn bounded_slice<'a>(p: *const u8, len: usize, max: usize) -> Option<&'a [u8]> {
    if len > max || (p.is_null() && len != 0) {
        None
    } else if len == 0 {
        Some(&[])
    } else {
        Some(std::slice::from_raw_parts(p, len))
    }
}

// The hps:// enum params (kind / access / visibility) cross as plain `u32`, never as the `#[repr(C)]`
// enums by value, for the same reason `hop_link_up` takes `role: u32` (core-ffi-05): materializing a
// Rust enum from an out-of-range C int is instant UB. `hop_link_up` can map anything-but-0 onto
// Acceptor because both roles are equally safe; an ACCESS MODE cannot be defaulted that way, because
// silently reading a garbage int as `Open` would hand a topic's keys to anyone who asks. So these
// decoders REJECT an out-of-range discriminant and the call fails, rather than guessing.
fn hps_kind(v: u32) -> Option<crate::HpsKind> {
    match v {
        0 => Some(crate::HpsKind::Channel),
        1 => Some(crate::HpsKind::Service),
        _ => None,
    }
}
fn hps_kind_code(k: &crate::HpsKind) -> u32 {
    match k {
        crate::HpsKind::Channel => HopHpsKind::Channel as u32,
        crate::HpsKind::Service => HopHpsKind::Service as u32,
    }
}
fn hps_access(v: u32) -> Option<crate::HpsAccess> {
    match v {
        0 => Some(crate::HpsAccess::Open),
        1 => Some(crate::HpsAccess::RequestToJoin),
        2 => Some(crate::HpsAccess::Invite),
        _ => None,
    }
}
fn hps_access_code(a: &crate::HpsAccess) -> u32 {
    match a {
        crate::HpsAccess::Open => HopHpsAccess::Open as u32,
        crate::HpsAccess::RequestToJoin => HopHpsAccess::RequestToJoin as u32,
        crate::HpsAccess::Invite => HopHpsAccess::Invite as u32,
    }
}
fn hps_visibility(v: u32) -> Option<crate::HpsVisibility> {
    match v {
        0 => Some(crate::HpsVisibility::Private),
        1 => Some(crate::HpsVisibility::Discoverable),
        _ => None,
    }
}

/// Write a 32-byte bundle id to a nullable out-param, the shape every id-returning `hop_*` call uses.
unsafe fn write_id(out: *mut u8, id: &[u8]) {
    if !out.is_null() {
        std::ptr::copy_nonoverlapping(id.as_ptr(), out, id.len().min(32));
    }
}

// ---- lifecycle --------------------------------------------------------------------------------

/// The libhop C-ABI version. Bump on any signature or semantic change to an exported `hop_*`
/// function. A wrapper should assert `hop_abi_version() == HOP_ABI_VERSION` at load so a wrapper
/// built against a newer header fails loudly instead of drifting silently (F-28). This is the
/// *ABI* version and is independent of the *wire* format version (bundle.rs `BUNDLE_VERSION`).
///
/// v4 -> v5: added the §19 relay-pool calls (`hop_relay_add`, `hop_relay_next`,
/// `hop_relay_report`, `hop_relay_pool_size`). Additive, so a v4 caller still links; what the bump
/// buys is that a wrapper which binds those four calls cannot be paired at runtime with a v4
/// library that does not export them, because the load-time assertion is `==`.
///
/// PLAT-003: this note used to say the bump "is what lets a wrapper assert it can actually reach
/// failover", which was false of every wrapper for as long as it stood. A version integer confers
/// no capability; binding the symbols does, and no C-ABI wrapper bound them. The functions named
/// in a bump note are now MACHINE-CHECKED against every wrapper pinned to that version by
/// tools/codegen/check-abi-version.sh, so this paragraph can no longer describe a surface the
/// wrappers do not expose.
///
/// v5 -> v6: added the §32 `hps://` pub/sub surface, which the C ABI had no exports for at all, so
/// every wrapper that sits on it (Swift, Kotlin, and the React Native bridge above them) could not
/// reach group chat or channels even though the protocol has shipped in the two native UniFFI
/// drivers for as long as it has existed. The calls are `hop_hps_register`, `hop_hps_subscribe`,
/// `hop_hps_publish`, `hop_poll_hps_messages`, `hop_accept_hps_message`, `hop_hps_invite`,
/// `hop_hps_accept_invite`, `hop_hps_decline_invite`, `hop_poll_hps_invites`, `hop_hps_leave`,
/// `hop_hps_pending`, `hop_hps_approve`, `hop_hps_deny`, `hop_hps_rekey`, `hop_hps_reach`,
/// `hop_hps_members`, `hop_hps_my_topics` and `hop_hps_browse`. Additive, so a v5 caller still
/// links; the bump is what stops a wrapper that binds them being paired with a v5 library that does
/// not export them, and what holds every wrapper to binding the whole surface (PLAT-003).
///
/// v6 -> v7: added explicit service-request acceptance (`hop_accept_service_request`,
/// `hop_reject_service_request`) and storage encryption inspection (`hop_node_is_encrypted`).
///
/// v7 -> v8: identity codes, address resolution and durable identity events:
/// `hop_node_legacy_address`, `hop_node_resolve_address`, `hop_node_contact_code`,
/// `hop_learn_contact_code`, `hop_poll_identity_events`, `hop_accept_identity_event`.
pub const HOP_ABI_VERSION: u32 = 8;

/// Returns the ABI version this shared library implements (see [`HOP_ABI_VERSION`]).
#[no_mangle]
pub extern "C" fn hop_abi_version() -> u32 {
    HOP_ABI_VERSION
}

/// Decode, verify, and canonically re-encode one complete bundle without constructing protocol state.
/// On success, writes exactly [`HOP_WIRE_BUNDLE_METADATA_LEN`] bytes to `out_metadata`:
/// `[version:1, destination:1, private:1, is_ack:1, wire_len_le:4, ciphertext_len_le:4,
/// copies_le:2, hops:1, trace_len:1, created_at_le:8, lifetime_ms_le:4, hop_limit:1,
/// id:32, private_content_id:32, recognition_tag:16, recognition_ephemeral:32,
/// mailbox_present:1, mailbox:2, integrity_kind:1, signature_len_le:2, signature:64]`.
/// `integrity_kind` is 0 for an Ed25519-signed bundle, 1 for a private wire ID, and 2 for a vaccine
/// ID. Fields that do not apply are zero-filled. Returns false on invalid pointers or lengths,
/// decode/verification failure, a non-canonical encoding, or an output buffer shorter than 211 bytes.
///
/// `mailbox` is a FIXED 2-byte slot carrying a VARIABLE-WIDTH routing prefix, left-aligned and
/// zero-padded. Its width is a privacy dial (`MAILBOX_ROUTE_PREFIX_BYTES`, which sets the recipient
/// anonymity set and narrowed 2 -> 1 in wire v12). Keeping the SLOT fixed lets that dial turn without
/// disturbing this published layout, so it costs no ABI bump and no SDK churn. Read
/// `mailbox_present` first; the padding bytes are always zero.
#[no_mangle]
pub unsafe extern "C" fn hop_validate_wire_bundle(
    bytes: *const u8,
    len: usize,
    out_metadata: *mut u8,
    out_metadata_len: usize,
) -> bool {
    catch(false, || {
        let Some(bytes) = bounded_slice(bytes, len, hop_core::bundle::MAX_BUNDLE_WIRE_BYTES) else {
            return false;
        };
        if out_metadata.is_null() || out_metadata_len < HOP_WIRE_BUNDLE_METADATA_LEN {
            return false;
        }
        let Some(metadata) = validated_wire_metadata(bytes) else {
            return false;
        };
        std::ptr::copy(
            metadata.as_ptr(),
            out_metadata,
            HOP_WIRE_BUNDLE_METADATA_LEN,
        );
        true
    })
}

fn validated_wire_metadata(bytes: &[u8]) -> Option<[u8; HOP_WIRE_BUNDLE_METADATA_LEN]> {
    use hop_core::bundle::{Bundle, Destination};

    let bundle = Bundle::from_bytes(bytes).ok()?;
    bundle.verify().ok()?;
    if bundle.to_bytes().ok()?.as_slice() != bytes {
        return None;
    }

    let destination = match &bundle.inner.dst {
        Destination::Device(_) => 0,
        Destination::AckTo(_, _) => 1,
        Destination::Broadcast => 2,
        Destination::Vaccine(_) => 3,
    };
    let wire_len = u32::try_from(bytes.len()).ok()?;
    let ciphertext_len = u32::try_from(bundle.inner.payload.ciphertext.len()).ok()?;
    let trace_len = u8::try_from(bundle.env.trace.len()).ok()?;
    let signature_len = u16::try_from(bundle.sig.len()).ok()?;
    if bundle.sig.len() > 64 {
        return None;
    }

    let mut metadata = [0u8; HOP_WIRE_BUNDLE_METADATA_LEN];
    metadata[0] = bundle.inner.version;
    metadata[1] = destination;
    metadata[2] = u8::from(bundle.is_private());
    metadata[3] = u8::from(bundle.inner.flags.is_ack);
    metadata[4..8].copy_from_slice(&wire_len.to_le_bytes());
    metadata[8..12].copy_from_slice(&ciphertext_len.to_le_bytes());
    metadata[12..14].copy_from_slice(&bundle.env.copies.to_le_bytes());
    metadata[14] = bundle.env.hops;
    metadata[15] = trace_len;
    metadata[16..24].copy_from_slice(&bundle.inner.created_at.to_le_bytes());
    metadata[24..28].copy_from_slice(&bundle.inner.lifetime_ms.to_le_bytes());
    metadata[28] = bundle.env.hop_limit;
    metadata[29..61].copy_from_slice(&bundle.id());
    if let Some(content_id) = bundle.private_content_id() {
        metadata[WIRE_META_CONTENT_ID..WIRE_META_RECOGNITION_TAG].copy_from_slice(&content_id);
    }
    if let Some(header) = &bundle.inner.private {
        metadata[WIRE_META_RECOGNITION_TAG..WIRE_META_RECOGNITION_EPHEMERAL]
            .copy_from_slice(&header.tag);
        metadata[WIRE_META_RECOGNITION_EPHEMERAL..WIRE_META_MAILBOX_PRESENT]
            .copy_from_slice(&header.ephemeral);
        if let Some(mailbox) = header.mailbox {
            metadata[WIRE_META_MAILBOX_PRESENT] = 1;
            // The ABI slot is a FIXED 2 bytes holding a VARIABLE-WIDTH prefix, left-aligned and zero-padded.
            // crypto::MAILBOX_ROUTE_PREFIX_BYTES is a privacy dial (it sets the recipient anonymity
            // set) and moved 2 -> 1 in wire v12. Keeping the slot fixed means that dial can turn
            // without breaking the published layout that nine SDK wrappers parse, so it costs no
            // HOP_ABI_VERSION bump. Copying the whole slot instead panics the moment the two differ.
            metadata[WIRE_META_MAILBOX..WIRE_META_MAILBOX + mailbox.len()]
                .copy_from_slice(&mailbox);
        }
        metadata[WIRE_META_INTEGRITY_KIND] = 1;
    } else if matches!(&bundle.inner.dst, Destination::Vaccine(_)) {
        metadata[WIRE_META_INTEGRITY_KIND] = 2;
    }
    metadata[WIRE_META_SIGNATURE_LEN..WIRE_META_SIGNATURE]
        .copy_from_slice(&signature_len.to_le_bytes());
    metadata[WIRE_META_SIGNATURE..WIRE_META_SIGNATURE + bundle.sig.len()]
        .copy_from_slice(&bundle.sig);
    Some(metadata)
}

/// Run a constructor closure, converting a panic into a NULL return so it never unwinds across
/// the `extern "C"` boundary (which is undefined behavior). See F-26.
fn catch_ctor(f: impl FnOnce() -> *const HopNode) -> *const HopNode {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(std::ptr::null())
}

/// Run a closure, swallowing any panic so it can never unwind across the `extern "C"` boundary
/// (which is UB and aborts the whole host process) (core-ffi-01). A panic in hop-core reached via
/// hostile/malformed network bytes (`hop_bytes_received`) must degrade to a dropped operation, not
/// take down every C-ABI consumer (ESP32, C tools, JNA/Swift wrappers). The node's lock is
/// poison-tolerant, so a panic mid-call does not brick the node either. Returns `r` on panic.
fn catch<R>(default: R, f: impl FnOnce() -> R) -> R {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(default)
}

/// Open a node with persistent storage at `db_path` (UTF-8 C string), a saved 32-byte identity
/// `secret` (pass NULL/0 for a fresh identity), and a 32-byte `app_secret` (NULL/0 = open fabric).
/// Returns an owning handle to free with `hop_node_free`, or NULL on a NULL/non-UTF-8 `db_path`.
///
/// If the db path exists but can't be opened it is quarantined and reopened fresh; only if that
/// also fails does the node run with EPHEMERAL storage (call `hop_node_is_persistent` to detect
/// this) rather than silently, and rather than NULL (F-26).
#[no_mangle]
pub unsafe extern "C" fn hop_node_open(
    db_path: *const c_char,
    secret: *const u8,
    secret_len: usize,
    app_secret: *const u8,
    app_secret_len: usize,
) -> *const HopNode {
    if app_secret_len != 0 && app_secret_len != 32 {
        return std::ptr::null();
    }
    if app_secret_len == 32 && app_secret.is_null() {
        return std::ptr::null();
    }
    let Some(path) = cstr(db_path) else {
        return std::ptr::null();
    };
    let path = path.to_string();
    let (Some(secret), Some(app)) = (
        bounded_slice(secret, secret_len, 32),
        bounded_slice(app_secret, app_secret_len, 32),
    ) else {
        return std::ptr::null();
    };
    let secret = secret.to_vec();
    let app = app.to_vec();
    catch_ctor(|| Arc::into_raw(HopNode::open(path, secret, app)))
}

/// Like `hop_node_open`, but ENCRYPTS the store at rest with a raw `key` (typically 32 bytes) the host
/// derives and stores in the platform Keychain/Keystore (F-25). Real encryption requires libhop to be
/// built with the store's `sqlcipher` feature; builds without `sqlcipher` reject a non-empty key
/// (fail closed) and return NULL. A NULL/empty key behaves like `hop_node_open`. NULL/non-UTF-8 `db_path` ⇒ NULL.
#[no_mangle]
pub unsafe extern "C" fn hop_node_open_keyed(
    db_path: *const c_char,
    secret: *const u8,
    secret_len: usize,
    app_secret: *const u8,
    app_secret_len: usize,
    key: *const u8,
    key_len: usize,
) -> *const HopNode {
    if app_secret_len != 0 && app_secret_len != 32 {
        return std::ptr::null();
    }
    if app_secret_len == 32 && app_secret.is_null() {
        return std::ptr::null();
    }
    // ABI-001: plain builds without sqlcipher must fail closed (return NULL) when key is provided.
    if key_len > 0 && !cfg!(feature = "sqlcipher") {
        return std::ptr::null();
    }
    let Some(path) = cstr(db_path) else {
        return std::ptr::null();
    };
    let path = path.to_string();
    let (Some(secret), Some(app), Some(key)) = (
        bounded_slice(secret, secret_len, 32),
        bounded_slice(app_secret, app_secret_len, 32),
        bounded_slice(key, key_len, 64),
    ) else {
        return std::ptr::null();
    };
    let secret = secret.to_vec();
    let app = app.to_vec();
    let key = key.to_vec();
    catch_ctor(|| Arc::into_raw(HopNode::open_keyed(path, secret, app, key)))
}

/// Create a node with a fresh identity and ephemeral (in-memory) storage. Free with `hop_node_free`.
#[no_mangle]
pub unsafe extern "C" fn hop_node_new() -> *const HopNode {
    catch_ctor(|| Arc::into_raw(HopNode::new()))
}

/// Open a node from a saved 32-byte identity `secret` with ephemeral (in-memory) storage. Pass
/// NULL/0 for a fresh identity. Free with `hop_node_free`.
#[no_mangle]
pub unsafe extern "C" fn hop_node_with_secret(
    secret: *const u8,
    secret_len: usize,
) -> *const HopNode {
    let Some(secret) = bounded_slice(secret, secret_len, 32) else {
        return std::ptr::null();
    };
    let secret = secret.to_vec();
    catch_ctor(|| Arc::into_raw(HopNode::with_secret(secret)))
}

/// Whether this node has durable storage. Returns false when the db path was unusable and the
/// node is running ephemerally (state will not survive a restart); the host should surface this
/// rather than treat the database as ground truth (F-26). NULL handle ⇒ false.
#[no_mangle]
pub unsafe extern "C" fn hop_node_is_persistent(node: *const HopNode) -> bool {
    node_ref(node).map(|n| n.is_persistent()).unwrap_or(false)
}

/// True only when the store is SQLCipher-keyed at rest (F-25, audit-001). NULL handle returns false.
#[no_mangle]
pub unsafe extern "C" fn hop_node_is_encrypted(node: *const HopNode) -> bool {
    node_ref(node).map(|n| n.is_encrypted()).unwrap_or(false)
}

/// How many persisted records failed to decode on startup (F-03). Non-zero ⇒ an upgrade changed
/// a struct's on-disk layout and dropped that state; surface it to the user. NULL handle ⇒ 0.
#[no_mangle]
pub unsafe extern "C" fn hop_node_rehydrate_dropped(node: *const HopNode) -> u32 {
    node_ref(node).map(|n| n.rehydrate_dropped()).unwrap_or(0)
}

/// Free a node handle returned by any constructor. Safe to pass NULL.
///
/// Ownership: this consumes the one strong reference each constructor returned. The caller must
/// ensure no other thread is calling into the same handle concurrently with free (the ABI does
/// not expose a retain/clone), and must not use the pointer afterward.
#[no_mangle]
pub unsafe extern "C" fn hop_node_free(node: *const HopNode) {
    if !node.is_null() {
        drop(Arc::from_raw(node));
    }
}

// ---- identity ---------------------------------------------------------------------------------

/// Write this node's 32-byte address into `out` (must have room for 32 bytes). False on NULL.
#[no_mangle]
pub unsafe extern "C" fn hop_node_address(node: *const HopNode, out: *mut u8) -> bool {
    catch(false, || {
        let (Some(node), false) = (node_ref(node), out.is_null()) else {
            return false;
        };
        let addr = node.address();
        if addr.len() != 32 {
            return false;
        }
        std::ptr::copy_nonoverlapping(addr.as_ptr(), out, 32);
        true
    })
}

/// Write this node's legacy routing address into a 32-byte output buffer.
#[no_mangle]
pub unsafe extern "C" fn hop_node_legacy_address(node: *const HopNode, out: *mut u8) -> bool {
    catch(false, || {
        let (Some(node), false) = (node_ref(node), out.is_null()) else {
            return false;
        };
        let address = node.legacy_address();
        std::ptr::copy_nonoverlapping(address.as_ptr(), out, 32);
        true
    })
}

/// Resolve a routing key or known v2 address into the 32-byte routing key.
#[no_mangle]
pub unsafe extern "C" fn hop_node_resolve_address(
    node: *const HopNode,
    address: *const u8,
    out: *mut u8,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if address.is_null() || out.is_null() {
            return false;
        }
        let Ok(routing) = node.resolve_address(slice(address, 32).to_vec()) else {
            return false;
        };
        std::ptr::copy_nonoverlapping(routing.as_ptr(), out, 32);
        true
    })
}

/// Copy the contact code including its NUL terminator. Returns required capacity, or 0 on error.
#[no_mangle]
pub unsafe extern "C" fn hop_node_contact_code(
    node: *const HopNode,
    out: *mut c_char,
    capacity: usize,
) -> usize {
    catch(0, || {
        let Some(node) = node_ref(node) else { return 0 };
        let Ok(code) = node.contact_code() else {
            return 0;
        };
        let bytes = code.as_bytes();
        let required = bytes.len() + 1;
        if !out.is_null() && capacity >= required {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), out.cast(), bytes.len());
            *out.add(bytes.len()) = 0;
        }
        required
    })
}

/// Learn a contact code and write the resulting v2 address to `out`.
#[no_mangle]
pub unsafe extern "C" fn hop_learn_contact_code(
    node: *const HopNode,
    code: *const c_char,
    out: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(code), false) = (node_ref(node), cstr(code), out.is_null()) else {
            return false;
        };
        let Ok(address) = node.learn_contact_code(code.to_string()) else {
            return false;
        };
        std::ptr::copy_nonoverlapping(address.as_ptr(), out, 32);
        true
    })
}

/// Poll identity events. Each byte field is valid only during the callback; absent fields are NULL.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_identity_events(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            *mut c_void,
            *const u8,
            *const c_char,
            *const u8,
            *const u8,
            *const u8,
            *const u8,
            *const u8,
            *const u8,
        ),
    >,
    ctx: *mut c_void,
) -> bool {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return false;
    };
    let Ok(events) = catch(
        Err(crate::FfiError::Hop("identity event polling failed".into())),
        || node.poll_identity_events(),
    ) else {
        return false;
    };
    for event in events {
        let kind = c_string_lossy(event.kind);
        let ptr = |value: &[u8]| {
            if value.is_empty() {
                std::ptr::null()
            } else {
                value.as_ptr()
            }
        };
        sink(
            ctx,
            event.id.as_ptr(),
            kind.as_ptr(),
            ptr(&event.routing_key),
            ptr(&event.old_address),
            ptr(&event.new_address),
            ptr(&event.expected),
            ptr(&event.received),
            ptr(&event.request_id),
        );
    }
    true
}

/// Acknowledge an identity event after the host has durably acted on it.
#[no_mangle]
pub unsafe extern "C" fn hop_accept_identity_event(node: *const HopNode, id: *const u8) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if id.is_null() {
            return false;
        }
        node.accept_identity_event(slice(id, 32).to_vec())
            .unwrap_or(false)
    })
}

/// Write this node's 32-byte identity secret into `out` (room for 32 bytes) so the host can persist
/// it (e.g. in the Keychain) and restore the node later with `hop_node_with_secret`/`hop_node_open`.
/// Returns the number of bytes written (32), or 0 on NULL.
#[no_mangle]
pub unsafe extern "C" fn hop_node_secret(node: *const HopNode, out: *mut u8) -> usize {
    catch(0, || {
        let (Some(node), false) = (node_ref(node), out.is_null()) else {
            return 0;
        };
        let s = node.secret();
        let n = s.len().min(32);
        std::ptr::copy_nonoverlapping(s.as_ptr(), out, n);
        n
    })
}

/// Set the display name this node reports via presence / `hop.identify` (DESIGN.md §29).
#[no_mangle]
pub unsafe extern "C" fn hop_node_set_name(node: *const HopNode, name: *const c_char) {
    catch((), || {
        if let (Some(node), Some(name)) = (node_ref(node), cstr(name)) {
            node.set_name(name.to_string());
        }
    })
}

// ---- relay pool (DESIGN.md §19) ---------------------------------------------------------------
//
// A node's internet reach used to be one hardcoded URL, so one operator going dark took reach to
// zero. These four calls let a driver hold many candidates and fail over, with the backoff and
// eviction policy living in Rust so every platform shares one tested implementation.

/// Offer a relay endpoint to the pool. `configured` non-zero marks an operator/user choice, which
/// a gossiped endpoint can never demote. Returns true if the endpoint is now pooled.
#[no_mangle]
pub unsafe extern "C" fn hop_relay_add(
    node: *const HopNode,
    url: *const c_char,
    configured: CBool,
) -> bool {
    catch(false, || match (node_ref(node), cstr(url)) {
        (Some(node), Some(url)) => node.relay_add(url, configured.get()),
        _ => false,
    })
}

/// Write the relay the host should dial right now into `out` (`out_cap` bytes incl. NUL) and return
/// its length. Returns 0 when there is nothing to dial, which means either an empty pool OR every
/// candidate backed off; the latter is a WAIT-and-retry state, not permanent loss of reach. Use
/// [`hop_relay_pool_size`] to tell them apart.
#[no_mangle]
pub unsafe extern "C" fn hop_relay_next(
    node: *const HopNode,
    out: *mut c_char,
    out_cap: usize,
) -> usize {
    catch(0, || {
        let Some(node) = node_ref(node) else {
            return 0;
        };
        if out.is_null() || out_cap == 0 {
            return 0;
        }
        let url = node.relay_next();
        let b = url.as_bytes();
        if b.is_empty() || b.len() + 1 > out_cap {
            return 0;
        }
        std::ptr::copy_nonoverlapping(b.as_ptr(), out as *mut u8, b.len());
        *out.add(b.len()) = 0; // NUL-terminate
        b.len()
    })
}

/// Report a dial outcome so the pool can score it. A success clears that endpoint's failure
/// history; failures back it off exponentially and always eventually recover.
#[no_mangle]
pub unsafe extern "C" fn hop_relay_report(node: *const HopNode, url: *const c_char, ok: CBool) {
    catch((), || {
        if let (Some(node), Some(url)) = (node_ref(node), cstr(url)) {
            node.relay_report(url, ok.get());
        }
    })
}

/// Total pooled endpoints, and how many are dialable right now, via `out_available` (may be NULL).
/// `size > 0` with `available == 0` is the degraded "everything backed off" state a UI should show
/// as such rather than as offline.
#[no_mangle]
pub unsafe extern "C" fn hop_relay_pool_size(
    node: *const HopNode,
    out_available: *mut usize,
) -> usize {
    catch(0, || {
        let Some(node) = node_ref(node) else {
            return 0;
        };
        if !out_available.is_null() {
            *out_available = node.relay_pool_available() as usize;
        }
        node.relay_pool_size() as usize
    })
}

// ---- clock ------------------------------------------------------------------------------------

/// Advance authenticated protocol time: expire adverts, retransmit unacked bundles, and prune dedup.
/// `now_ms` must be plausible, non-regressing Unix epoch milliseconds from synchronized wall time.
/// Monotonic uptime counters such as Arduino `millis()` or `esp_timer_get_time()` are not Unix time.
#[no_mangle]
pub unsafe extern "C" fn hop_node_tick(node: *const HopNode, now_ms: u64) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            node.tick(now_ms);
        }
    })
}

// ---- bearer seam: inbound (bearer -> core) ----------------------------------------------------

/// A bearer link came up. `role` = which side dialed (the Noise initiator/responder selector),
/// using the [`HopLinkRole`] discriminants (0 = Dialer, 1 = Acceptor).
///
/// core-ffi-05: `role` is taken as a plain `u32`, not the `HopLinkRole` enum by value. A C caller
/// passing an out-of-range int would otherwise materialize an invalid Rust enum (instant UB) before
/// any validation runs. Here only `0` selects Dialer; any other value is treated as Acceptor, so a
/// bad int can never be UB.
#[no_mangle]
pub unsafe extern "C" fn hop_link_up(node: *const HopNode, link: u64, role: u32) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            let is_dialer = role == HopLinkRole::Dialer as u32;
            node.connected(link, is_dialer);
        }
    })
}

/// A relay link came up, and we dialed it. The link authenticates with a throwaway identity, so the
/// relay never learns the permanent address of this node (DESIGN.md §39). `relay` is the relay's
/// identity string, used to reuse the throwaway identity across short reconnects; NULL means a
/// one-off identity. Always the initiator. Use `hop_link_up` for every identified link.
#[no_mangle]
pub unsafe extern "C" fn hop_link_up_private(
    node: *const HopNode,
    link: u64,
    relay: *const c_char,
) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            let relay = if relay.is_null() {
                None
            } else {
                cstr(relay).map(str::to_owned)
            };
            node.connected_private(link, relay);
        }
    })
}

/// Whether this exact link has completed its handshake and remains up.
#[no_mangle]
pub unsafe extern "C" fn hop_link_is_up(node: *const HopNode, link: u64) -> bool {
    catch(
        false,
        || matches!(node_ref(node), Some(node) if node.node().is_link_up(link)),
    )
}

/// One frame of opaque bytes arrived on `link`.
#[no_mangle]
pub unsafe extern "C" fn hop_bytes_received(
    node: *const HopNode,
    link: u64,
    data: *const u8,
    len: usize,
) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            if let Some(data) = bounded_slice(data, len, hop_core::node::MAX_LINK_PACKET_BYTES) {
                node.received(link, data.to_vec());
            }
        }
    })
}

/// A bearer link dropped.
#[no_mangle]
pub unsafe extern "C" fn hop_link_down(node: *const HopNode, link: u64) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            node.disconnected(link);
        }
    })
}

// ---- bearer seam: outbound (core -> bearer, POLLED) -------------------------------------------

/// Drain queued outbound packets. Synchronously invokes `sink(ctx, link, bytes_ptr, bytes_len)`
/// once per packet during this call. This is the POLL model; core never pushes asynchronously.
/// The byte pointer is valid only for the duration of each `sink` call; copy what you keep.
#[no_mangle]
pub unsafe extern "C" fn hop_drain_outgoing(
    node: *const HopNode,
    sink: Option<extern "C" fn(ctx: *mut c_void, link: u64, bytes: *const u8, len: usize)>,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    // core-ffi-01: the node-side drain may panic; contain it so it can't unwind across the ABI. The
    // sink is a foreign fn: if IT panics that's the host's contract to uphold, outside our reach.
    let packets = catch(Vec::new(), || node.drain_outgoing());
    for pkt in packets {
        sink(ctx, pkt.link, pkt.bytes.as_ptr(), pkt.bytes.len());
    }
}

// ---- client API (full client, e.g. ESP32) -----------------------------------------------------

/// Subscribe the directory to a service `topic` (UTF-8 C string).
#[no_mangle]
pub unsafe extern "C" fn hop_subscribe(node: *const HopNode, topic: *const c_char) {
    catch((), || {
        if let (Some(node), Some(topic)) = (node_ref(node), cstr(topic)) {
            node.subscribe(topic.to_string());
        }
    })
}

/// Publish this node's prekey advert (DESIGN.md §25) so peers can seal forward-secret messages to
/// us; it gossips on link-up. Call once after opening (and after the first `hop_node_tick` sets a
/// real clock, else the advert is judged expired). Returns true on success.
#[no_mangle]
pub unsafe extern "C" fn hop_publish_prekey(node: *const HopNode) -> bool {
    catch(
        false,
        || matches!(node_ref(node), Some(node) if node.publish_prekey().is_ok()),
    )
}

/// Drain newly-received messages (poll model). Invokes
/// `sink(ctx, inbox_id32, from32, content_type_cstr, body_ptr, body_len, hops, created_at_ms)` once
/// per message during this call. `inbox_id` and `from` each point at 32 bytes; `content_type` is a
/// NUL-terminated UTF-8 string; `body` is `body_len` bytes. All pointers are valid only for the
/// callback. Returning true is synchronous host acceptance: core then durably removes that item and
/// emits its ACK/vaccine. Returning false, exiting, or failing acceptance persistence leaves it queued
/// for redelivery.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_inbox(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            inbox_id: *const u8,
            from: *const u8,
            content_type: *const c_char,
            body: *const u8,
            body_len: usize,
            hops: u8,
            created_at: u64,
        ) -> CBool,
    >,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    let inbox = catch(Vec::new(), || node.take_inbox());
    for m in inbox {
        let ct = c_string_lossy(m.content_type);
        let id = m.id.clone();
        let accepted = sink(
            ctx,
            m.id.as_ptr(),
            m.from.as_ptr(),
            ct.as_ptr(),
            m.body.as_ptr(),
            m.body.len(),
            m.hops,
            m.created_at,
        );
        if accepted.get() {
            let _ = node.accept_inbox(id);
        }
    }
}

/// Durably accept one item previously returned by [`hop_poll_inbox`]. `inbox_id` points to exactly
/// 32 bytes. Returns false for NULL, an unknown/already-accepted id, or a persistence failure.
#[no_mangle]
pub unsafe extern "C" fn hop_accept_inbox(node: *const HopNode, inbox_id: *const u8) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if inbox_id.is_null() {
            return false;
        }
        node.accept_inbox(slice(inbox_id, 32).to_vec())
            .unwrap_or(false)
    })
}

/// Send to a DIRECTLY-CONNECTED peer `dst` (32 bytes), sealed with the key learned at handshake
/// (the directed §27 path; prefer `hop_send_message` unless you specifically want a directed send).
/// On success writes the 32-byte bundle id to `out_id` (may be NULL) and returns true; false if not
/// connected to that peer or on error.
#[no_mangle]
pub unsafe extern "C" fn hop_send_to(
    node: *const HopNode,
    dst: *const u8,
    content_type: *const c_char,
    body: *const u8,
    body_len: usize,
    request_ack: CBool,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        let Some(ct) = cstr(content_type) else {
            return false;
        };
        if dst.is_null() {
            return false;
        }
        let Some(body) = bounded_slice(body, body_len, MAX_C_ABI_INPUT_BYTES) else {
            return false;
        };
        match node.send_to(
            slice(dst, 32).to_vec(),
            ct.to_string(),
            body.to_vec(),
            request_ack.get(),
        ) {
            Ok(id) => {
                if !out_id.is_null() {
                    std::ptr::copy_nonoverlapping(id.as_ptr(), out_id, id.len().min(32));
                }
                true
            }
            Err(_) => false,
        }
    })
}

/// Delivery status of a message we sent, by its 32-byte bundle `id`. Writes each field to its
/// (nullable) out-param: `relayed` = distinct peers handed a copy; `delivered` = destination
/// confirmed; `hops`/`ms` = the FORWARD-path (A→B) length + latency the destination reported (§39
/// private ACK), 0 until delivered. Returns false on NULL node/id.
#[no_mangle]
pub unsafe extern "C" fn hop_message_status(
    node: *const HopNode,
    id: *const u8,
    out_relayed: *mut u32,
    out_delivered: *mut bool,
    out_hops: *mut u8,
    out_ms: *mut u32,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if id.is_null() {
            return false;
        }
        let st = node.message_status(slice(id, 32).to_vec());
        if !out_relayed.is_null() {
            *out_relayed = st.relayed;
        }
        if !out_delivered.is_null() {
            *out_delivered = st.delivered;
        }
        if !out_hops.is_null() {
            *out_hops = st.delivery_hops;
        }
        if !out_ms.is_null() {
            *out_ms = st.delivery_ms;
        }
        true
    })
}

/// True iff messaging `addr` (32 bytes) is forward-secret: a ratchet session exists (DESIGN.md §25)
/// rather than a static seal. Drives a lock indicator. False on NULL.
#[no_mangle]
pub unsafe extern "C" fn hop_is_secured(node: *const HopNode, addr: *const u8) -> bool {
    catch(
        false,
        || matches!((node_ref(node), addr.is_null()), (Some(node), false) if node.is_secured(slice(addr, 32).to_vec())),
    )
}

// ---- hops:// request/response (a FULL round trip, HDP in BOTH directions) --------------------
//
// Distinct from `hop_send_message` (a one-way HDP datagram whose only "response" is the network
// delivery-ACK): a hops:// service request expects a sealed RESPONSE back over the network. The
// caller fires a request and later drains the reply; the host drains requests and seals responses.
// This is what makes an ESP32 a full hops:// client (e.g. POST weather → get an ack/result body).

/// Send a hops:// service request to `dst` (32 bytes): invoke `method` on `service` with `args`.
/// The reply arrives later via `hop_poll_service_responses`. Writes the 32-byte request id to
/// `out_id` (may be NULL) and returns true.
#[no_mangle]
pub unsafe extern "C" fn hop_send_service_request(
    node: *const HopNode,
    dst: *const u8,
    service: *const c_char,
    method: *const c_char,
    args: *const u8,
    args_len: usize,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        let (Some(service), Some(method)) = (cstr(service), cstr(method)) else {
            return false;
        };
        if dst.is_null() {
            return false;
        }
        let Some(args) = bounded_slice(args, args_len, MAX_C_ABI_INPUT_BYTES) else {
            return false;
        };
        match node.send_service_request(
            slice(dst, 32).to_vec(),
            service.to_string(),
            method.to_string(),
            args.to_vec(),
        ) {
            Ok(id) => {
                if !out_id.is_null() {
                    std::ptr::copy_nonoverlapping(id.as_ptr(), out_id, id.len().min(32));
                }
                true
            }
            Err(_) => false,
        }
    })
}

/// Seal a hops:// response back to a request's caller (host side). `to` = the request's `from`;
/// `for_request_id` = its `request_id`. Returns true on success.
#[no_mangle]
pub unsafe extern "C" fn hop_send_service_response(
    node: *const HopNode,
    to: *const u8,
    for_request_id: *const u8,
    status: u16,
    body: *const u8,
    body_len: usize,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if to.is_null() || for_request_id.is_null() {
            return false;
        }
        let Some(body) = bounded_slice(body, body_len, MAX_C_ABI_INPUT_BYTES) else {
            return false;
        };
        let for_req = slice(for_request_id, 32);
        let ok = node
            .send_service_response(
                slice(to, 32).to_vec(),
                for_req.to_vec(),
                status,
                body.to_vec(),
            )
            .is_ok();
        if ok {
            let _ = node.accept_service_request(for_req.to_vec());
        }
        ok
    })
}

// ---- endpoint cluster coordination (DESIGN.md §40) --------------------------------------------
//
// Self-clustering endpoint replicas (same identity, no shared datastore) dedup addressed requests
// among themselves over an `hps://` cluster topic (implemented in the `hop-endpoint-core` crate).
// The gate is TRANSPARENT: after hop_cluster_join, a request a sibling already handled is dropped
// before hop_poll_service_requests surfaces it, so every SDK gets dedup by adding one join call.
// Additive to the ABI (no existing signature changed), so HOP_ABI_VERSION is unchanged.

/// Join the endpoint cluster keyed by the 32-byte `secret` (all replicas of one endpoint pass the
/// same secret). `hop_send_service_response` marks a request complete for the siblings automatically;
/// a fire-and-forget handler calls `hop_cluster_mark_done`. No-op if `secret` is null.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_join(node: *const HopNode, secret: *const u8) {
    catch((), || {
        if let (Some(node), false) = (node_ref(node), secret.is_null()) {
            let mut s = [0u8; 32];
            s.copy_from_slice(slice(secret, 32));
            node.cluster_join(s);
        }
    })
}

/// Join the endpoint cluster from a passphrase (the 32-byte secret is derived from it): every replica
/// given the same string joins the same cluster, across languages and the standalone service. This is
/// the ergonomic entry point; `hop_cluster_join` takes a raw 32-byte secret. No-op if `pass` is null.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_join_passphrase(
    node: *const HopNode,
    pass: *const u8,
    pass_len: usize,
) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            if let Some(pass) = bounded_slice(pass, pass_len, MAX_C_ABI_PASSPHRASE_BYTES) {
                node.cluster_join_passphrase(pass);
            }
        }
    })
}

/// Explicit completion for a fire-and-forget handler (one that sends no response): mark request
/// `(from32, request_id32)` handled and gossip it so sibling replicas drop their copies.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_mark_done(
    node: *const HopNode,
    from: *const u8,
    request_id: *const u8,
) {
    catch((), || {
        if let (Some(node), false, false) = (node_ref(node), from.is_null(), request_id.is_null()) {
            let mut f = [0u8; 32];
            let mut i = [0u8; 32];
            f.copy_from_slice(slice(from, 32));
            i.copy_from_slice(slice(request_id, 32));
            node.cluster_mark_done(f, i);
        }
    })
}

/// Whether request `(from32, request_id32)` would be dropped as already handled by a sibling replica
/// (introspection; the poll path applies this automatically). False if `node` is null or unclustered.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_would_drop(
    node: *const HopNode,
    from: *const u8,
    request_id: *const u8,
) -> bool {
    catch(false, || {
        let (Some(node), false, false) = (node_ref(node), from.is_null(), request_id.is_null())
        else {
            return false;
        };
        let mut f = [0u8; 32];
        let mut i = [0u8; 32];
        f.copy_from_slice(slice(from, 32));
        i.copy_from_slice(slice(request_id, 32));
        node.cluster_would_drop(f, i)
    })
}

/// Live replica count (self + peers within the membership TTL); 1 if not clustered, 0 if `node` null.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_members(node: *const HopNode) -> u32 {
    catch(0, || {
        node_ref(node).map(|n| n.cluster_members()).unwrap_or(0)
    })
}

/// Require at least `min_live_members` recently visible before processing. This TTL-based threshold
/// is a conservative failover heuristic, not consensus or an at-most-once guarantee. `0` disables it.
#[no_mangle]
pub unsafe extern "C" fn hop_cluster_set_quorum(node: *const HopNode, min_live_members: u32) {
    catch((), || {
        if let Some(node) = node_ref(node) {
            node.cluster_quorum(min_live_members);
        }
    })
}

/// Poll hops:// service requests addressed to this node (host side) without consuming them. Invokes
/// `sink(ctx, from32, request_id32, service_cstr, method_cstr, args_ptr, args_len)` per request.
/// Returning true is synchronous host acceptance. Returning false leaves the request queued for
/// redelivery until [`hop_accept_service_request`] or [`hop_reject_service_request`] succeeds.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_service_requests(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            from: *const u8,
            request_id: *const u8,
            service: *const c_char,
            method: *const c_char,
            args: *const u8,
            args_len: usize,
        ) -> CBool,
    >,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    // core-ffi-01: the node-side drain may panic; contain it so it can't unwind across the ABI (the
    // sink is a foreign fn: if IT panics that is the host's contract, outside our reach).
    let requests = catch(Vec::new(), || node.take_service_requests());
    for r in requests {
        let svc = c_string_lossy(r.service);
        let mth = c_string_lossy(r.method);
        let accepted = sink(
            ctx,
            r.from.as_ptr(),
            r.request_id.as_ptr(),
            svc.as_ptr(),
            mth.as_ptr(),
            r.args.as_ptr(),
            r.args.len(),
        );
        if accepted.get() {
            let _ = node.accept_service_request(r.request_id);
        }
    }
}

/// Durably accept one request previously returned by [`hop_poll_service_requests`].
/// `request_id` points to exactly 32 bytes. Returns false for NULL, an unknown/already-accepted
/// request id, or a persistence failure.
#[no_mangle]
pub unsafe extern "C" fn hop_accept_service_request(
    node: *const HopNode,
    request_id: *const u8,
) -> bool {
    catch(false, || {
        let (Some(node), false) = (node_ref(node), request_id.is_null()) else {
            return false;
        };
        let request_id = slice(request_id, 32);
        node.accept_service_request(request_id.to_vec())
            .unwrap_or(false)
    })
}

/// Reject one request previously returned by [`hop_poll_service_requests`] without ACK or dedup
/// consumption so a retransmission can retry. Returns false for NULL or an unknown request id.
#[no_mangle]
pub unsafe extern "C" fn hop_reject_service_request(
    node: *const HopNode,
    request_id: *const u8,
) -> bool {
    catch(false, || {
        let (Some(node), false) = (node_ref(node), request_id.is_null()) else {
            return false;
        };
        let request_id = slice(request_id, 32);
        node.reject_service_request(request_id.to_vec())
            .unwrap_or(false)
    })
}

/// Poll hops:// service responses sealed back to this node (caller side). Invokes
/// `sink(ctx, from32, for_request_id32, status, body_ptr, body_len)` per response. Returning true is
/// synchronous acceptance. Returning false leaves the durable row queued for redelivery until
/// [`hop_accept_service_response`] succeeds.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_service_responses(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            from: *const u8,
            for_request_id: *const u8,
            status: u16,
            body: *const u8,
            body_len: usize,
        ) -> CBool,
    >,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    // core-ffi-01: contain a panic in the node-side drain (see hop_poll_service_requests).
    let responses = catch(Vec::new(), || node.take_service_responses());
    for r in responses {
        let accepted = sink(
            ctx,
            r.from.as_ptr(),
            r.for_request_id.as_ptr(),
            r.status,
            r.body.as_ptr(),
            r.body.len(),
        );
        if accepted.get() {
            let _ = node.accept_service_response(r.id);
        }
    }
}

/// Durably accept one response previously returned by [`hop_poll_service_responses`].
/// `request_id` is the 32-byte `for_request_id` supplied to the callback. Returns false for NULL, an
/// unknown/already-accepted request id, or a persistence failure.
#[no_mangle]
pub unsafe extern "C" fn hop_accept_service_response(
    node: *const HopNode,
    request_id: *const u8,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if request_id.is_null() {
            return false;
        }
        let request_id = slice(request_id, 32);
        let Some(response_id) = node
            .take_service_responses()
            .into_iter()
            .find(|response| response.for_request_id.as_slice() == request_id)
            .map(|response| response.id)
        else {
            return false;
        };
        node.accept_service_response(response_id).unwrap_or(false)
    })
}

// ---- hps:// pub/sub: services & channels (DESIGN.md §32) --------------------------------------
//
// PLAT-005: the C ABI exported NOTHING from this surface. hps:// is implemented end to end in the
// core and exposed over UniFFI, and both native drivers consume it, but every wrapper that sits on
// the C ABI instead (Swift, Kotlin, and the React Native bridge above them) had no way to reach it,
// so a client built on the SDK could not host, join, or post to a channel at all.
//
// A Hop group message is NOT one-to-one fan-out and NOT a multicast bundle: it is a single
// content-key-encrypted, per-writer-signed publication, flooded once. Membership, invites and
// revocation are properties of the topic's key handoff, which is why the invite / approve / rekey
// calls below are part of the messaging surface rather than a separate access-control API.
//
// Conventions match the rest of this file: addresses and bundle ids are exactly 32 bytes, list
// results arrive through a `sink(ctx, ...)` callback during the call (so the ABI allocates nothing
// the caller must free, and every pointer is valid only for that callback), and every body is
// wrapped in `catch` so a panic degrades to a dropped op instead of unwinding across `extern "C"`.

/// Register (host) an `hps://` topic at `path`, minting and persisting its keys. `kind` is a
/// [`HopHpsKind`] discriminant, `access` a [`HopHpsAccess`], `visibility` a [`HopHpsVisibility`],
/// each as a plain `uint32_t`.
///
/// A `Service` topic has a public key (only the owner broadcasts, signed by it); a `Channel` has
/// none (writers sign with their own identity). So the key is written to `out_pubkey` (`out_pubkey_cap`
/// bytes, may be NULL to ignore) and its length to `out_pubkey_len` (may be NULL); a channel writes
/// zero bytes. The bool return, not the length, is what says whether registration happened: returns
/// false on a NULL node/path, an out-of-range `kind`/`access`/`visibility`, or a key that does not
/// fit in `out_pubkey_cap`.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_register(
    node: *const HopNode,
    path: *const c_char,
    kind: u32,
    access: u32,
    visibility: u32,
    out_pubkey: *mut u8,
    out_pubkey_cap: usize,
    out_pubkey_len: *mut usize,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        let (Some(kind), Some(access), Some(visibility)) = (
            hps_kind(kind),
            hps_access(access),
            hps_visibility(visibility),
        ) else {
            return false;
        };
        let pk = match node.try_register_service(path.to_string(), kind, access, visibility) {
            Ok(pk) => pk,
            Err(_) => return false,
        };
        if !out_pubkey.is_null() {
            if pk.len() > out_pubkey_cap {
                return false;
            }
            std::ptr::copy_nonoverlapping(pk.as_ptr(), out_pubkey, pk.len());
        }
        if !out_pubkey_len.is_null() {
            *out_pubkey_len = pk.len();
        }
        true
    })
}

/// Subscribe to `hps://{host}/{path}`: seal a keys request to `host` (32 bytes), which for an `Open`
/// topic replies with the topic keys, for `RequestToJoin` queues us for approval, and for `Invite`
/// ignores us. Publications then arrive via [`hop_poll_hps_messages`]. Writes the 32-byte subscribe
/// bundle id to `out_id` (may be NULL) and returns true.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_subscribe(
    node: *const HopNode,
    host: *const u8,
    path: *const c_char,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if host.is_null() {
            return false;
        }
        match node.hps_subscribe(slice(host, 32).to_vec(), path.to_string()) {
            Ok(id) => {
                write_id(out_id, &id);
                true
            }
            Err(_) => false,
        }
    })
}

/// Publish `body` to a topic we host or (for a channel) belong to: encrypted once to the topic's
/// content key, signed by the service key for a service or by our own identity for a channel, and
/// flooded once to every subscriber. Writes the 32-byte bundle id to `out_id` (may be NULL).
/// Returns false for an unknown path, a body over [`MAX_C_ABI_INPUT_BYTES`], or no write access.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_publish(
    node: *const HopNode,
    path: *const c_char,
    body: *const u8,
    body_len: usize,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        let Some(body) = bounded_slice(body, body_len, MAX_C_ABI_INPUT_BYTES) else {
            return false;
        };
        match node.hps_publish(path.to_string(), body.to_vec()) {
            Ok(id) => {
                write_id(out_id, &id);
                true
            }
            Err(_) => false,
        }
    })
}

/// Drain received `hps://` publications (poll model, the same shape as [`hop_poll_inbox`]). Invokes
/// `sink(ctx, id32, path_cstr, sender32, body_ptr, body_len)` once per publication during this call.
/// `id` and `sender` each point at 32 bytes; `path` is a NUL-terminated UTF-8 string; every pointer
/// is valid only for the callback, so copy what you keep. `sender` is the VERIFIED writer for a
/// channel and the host for a service. Returning true is synchronous host acceptance: core then
/// durably removes that publication. Returning false leaves it queued for redelivery until
/// [`hop_accept_hps_message`] succeeds.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_hps_messages(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            id: *const u8,
            path: *const c_char,
            sender: *const u8,
            body: *const u8,
            body_len: usize,
        ) -> CBool,
    >,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    let msgs = catch(Vec::new(), || node.take_hps_messages());
    for m in msgs {
        let path = c_string_lossy(m.path);
        let accepted = sink(
            ctx,
            m.id.as_ptr(),
            path.as_ptr(),
            m.sender.as_ptr(),
            m.body.as_ptr(),
            m.body.len(),
        );
        if accepted.get() {
            let _ = node.accept_hps_message(m.id);
        }
    }
}

/// Durably accept one publication previously returned by [`hop_poll_hps_messages`]. `id` points to
/// exactly 32 bytes. Returns false for NULL, an unknown/already-accepted id, or a persistence failure.
#[no_mangle]
pub unsafe extern "C" fn hop_accept_hps_message(node: *const HopNode, id: *const u8) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        if id.is_null() {
            return false;
        }
        node.accept_hps_message(slice(id, 32).to_vec())
            .unwrap_or(false)
    })
}

/// Host to destination: invite `dest` (32 bytes) to a topic we host, the `Invite`-mode key handoff.
/// The invite arrives at `dest` via [`hop_poll_hps_invites`]; keys are only sealed once it accepts.
/// Writes the 32-byte invite bundle id to `out_id` (may be NULL).
#[no_mangle]
pub unsafe extern "C" fn hop_hps_invite(
    node: *const HopNode,
    path: *const c_char,
    dest: *const u8,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if dest.is_null() {
            return false;
        }
        match node.hps_invite(path.to_string(), slice(dest, 32).to_vec()) {
            Ok(id) => {
                write_id(out_id, &id);
                true
            }
            Err(_) => false,
        }
    })
}

/// Member to host: accept an invite we received, after which the host seals us the topic keys.
/// `host` is 32 bytes. Writes the 32-byte accept bundle id to `out_id` (may be NULL).
#[no_mangle]
pub unsafe extern "C" fn hop_hps_accept_invite(
    node: *const HopNode,
    host: *const u8,
    path: *const c_char,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if host.is_null() {
            return false;
        }
        match node.hps_accept_invite(slice(host, 32).to_vec(), path.to_string()) {
            Ok(id) => {
                write_id(out_id, &id);
                true
            }
            Err(_) => false,
        }
    })
}

/// Decline a received invite. This is DURABLE: the invite is dropped from storage so it does not
/// reappear after a restart. `host` is 32 bytes. Returns false on NULL args.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_decline_invite(
    node: *const HopNode,
    host: *const u8,
    path: *const c_char,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if host.is_null() {
            return false;
        }
        node.hps_decline_invite(slice(host, 32).to_vec(), path.to_string())
            .is_ok()
    })
}

/// Drain invites we have received, clearing them. Invokes `sink(ctx, host32, path_cstr, kind)` once
/// per invite, where `kind` is a [`HopHpsKind`] discriminant. Pointers are valid only for the
/// callback. Unlike the publication queue this is a take-and-clear drain, not an accept-to-remove
/// one: an invite the host does not act on is gone, so persist what you surface.
#[no_mangle]
pub unsafe extern "C" fn hop_poll_hps_invites(
    node: *const HopNode,
    sink: Option<extern "C" fn(ctx: *mut c_void, host: *const u8, path: *const c_char, kind: u32)>,
    ctx: *mut c_void,
) {
    let (Some((node, _guard)), Some(sink)) = (node_guard(node), sink) else {
        return;
    };
    let invites = catch(Vec::new(), || node.take_hps_invites());
    for i in invites {
        let path = c_string_lossy(i.path);
        sink(ctx, i.host.as_ptr(), path.as_ptr(), hps_kind_code(&i.kind));
    }
}

/// Member to host: leave a topic, so the host stops re-keying us on rotation. Writes the 32-byte
/// leave bundle id to `out_id` (may be NULL) and sets `*out_has_id` (may be NULL) to whether there
/// was one: leaving a topic we HOST sends no bundle, which is a success with no id rather than a
/// failure. Returns false only on NULL args or a core error.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_leave(
    node: *const HopNode,
    path: *const c_char,
    out_id: *mut u8,
    out_has_id: *mut bool,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        match node.hps_leave(path.to_string()) {
            Ok(id) => {
                if !out_has_id.is_null() {
                    *out_has_id = !id.is_empty();
                }
                if !id.is_empty() {
                    write_id(out_id, &id);
                }
                true
            }
            Err(_) => false,
        }
    })
}

/// Host: the join requests queued on a `RequestToJoin` topic, each a requester address. Invokes
/// `sink(ctx, addr32)` once per requester (may be NULL to just count) and returns the count.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_pending(
    node: *const HopNode,
    path: *const c_char,
    sink: Option<extern "C" fn(ctx: *mut c_void, addr: *const u8)>,
    ctx: *mut c_void,
) -> usize {
    catch(0, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return 0;
        };
        let pending = node.hps_pending(path.to_string());
        if let Some(sink) = sink {
            for a in &pending {
                sink(ctx, a.as_ptr());
            }
        }
        pending.len()
    })
}

/// Host: approve a pending requester (32 bytes), sealing them the topic keys. Writes the 32-byte
/// keys bundle id to `out_id` (may be NULL).
#[no_mangle]
pub unsafe extern "C" fn hop_hps_approve(
    node: *const HopNode,
    path: *const c_char,
    requester: *const u8,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if requester.is_null() {
            return false;
        }
        match node.hps_approve(path.to_string(), slice(requester, 32).to_vec()) {
            Ok(id) => {
                write_id(out_id, &id);
                true
            }
            Err(_) => false,
        }
    })
}

/// Host: deny a pending requester (32 bytes) and drop the request. No keys are sealed.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_deny(
    node: *const HopNode,
    path: *const c_char,
    requester: *const u8,
) -> bool {
    catch(false, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return false;
        };
        if requester.is_null() {
            return false;
        }
        node.hps_deny(path.to_string(), slice(requester, 32).to_vec())
            .is_ok()
    })
}

/// Host: selective forward rotation, which is how a member is REVOKED. Mints a new content key and
/// seals it to every retained member except the `remove_count` addresses packed back to back in
/// `remove` (32 bytes each, so `remove_count * 32` bytes read); a removed member keeps only the dead
/// key, so it can still read history it already has and nothing published afterwards. `new_path`
/// empty (or NULL) keeps the same path; a non-empty one moves the topic. Invokes `sink(ctx, id32)`
/// once per rekey bundle (may be NULL) and returns the count, or 0 on NULL args, an over-long
/// `remove` array, or a core error.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_rekey(
    node: *const HopNode,
    path: *const c_char,
    new_path: *const c_char,
    remove: *const u8,
    remove_count: usize,
    sink: Option<extern "C" fn(ctx: *mut c_void, id: *const u8)>,
    ctx: *mut c_void,
) -> isize {
    catch(-1, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return -1;
        };
        // A NULL new_path means "keep the path", the same as the empty string the core expects.
        let new_path = if new_path.is_null() {
            ""
        } else {
            match cstr(new_path) {
                Some(s) => s,
                None => return -1,
            }
        };
        if remove_count > 0 && remove.is_null() {
            return -1;
        }
        let Some(bytes) = remove_count
            .checked_mul(32)
            .and_then(|n| bounded_slice(remove, n, MAX_C_ABI_INPUT_BYTES))
        else {
            return -1;
        };
        let removed: Vec<Vec<u8>> = bytes.chunks_exact(32).map(|c| c.to_vec()).collect();
        let Ok(ids) = node.hps_rekey(path.to_string(), new_path.to_string(), removed) else {
            return -1;
        };
        if let Some(sink) = sink {
            for id in &ids {
                sink(ctx, id.as_ptr());
            }
        }
        ids.len() as isize
    })
}

/// Host: a topic's reach, the number of distinct addresses that have acked a publication on it. This
/// is the delivery sense for a flood: there is no per-recipient receipt, so reach is what a UI can
/// honestly show. 0 on NULL args or an unknown path.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_reach(node: *const HopNode, path: *const c_char) -> u32 {
    catch(0, || match (node_ref(node), cstr(path)) {
        (Some(node), Some(path)) => node.hps_reach(path.to_string()),
        _ => 0,
    })
}

/// Host: the retained-member set for a topic. Invokes `sink(ctx, addr32)` once per member (may be
/// NULL to just count) and returns the count.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_members(
    node: *const HopNode,
    path: *const c_char,
    sink: Option<extern "C" fn(ctx: *mut c_void, addr: *const u8)>,
    ctx: *mut c_void,
) -> usize {
    catch(0, || {
        let (Some(node), Some(path)) = (node_ref(node), cstr(path)) else {
            return 0;
        };
        let members = node.hps_members(path.to_string());
        if let Some(sink) = sink {
            for a in &members {
                sink(ctx, a.as_ptr());
            }
        }
        members.len()
    })
}

/// Every topic this node hosts or follows, so an app can rebuild its channel list after a restart:
/// the node persists topics, the app's in-memory list does not. Invokes
/// `sink(ctx, host32, path_cstr, kind, hosting, access)` once per topic (may be NULL to just count),
/// where `kind` is a [`HopHpsKind`] and `access` a [`HopHpsAccess`] discriminant. Returns the count.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_my_topics(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            host: *const u8,
            path: *const c_char,
            kind: u32,
            hosting: bool,
            access: u32,
        ),
    >,
    ctx: *mut c_void,
) -> usize {
    catch(0, || {
        let Some(node) = node_ref(node) else {
            return 0;
        };
        let topics = node.hps_my_topics();
        if let Some(sink) = sink {
            for t in &topics {
                let path = c_string_lossy(t.path.clone());
                sink(
                    ctx,
                    t.host.as_ptr(),
                    path.as_ptr(),
                    hps_kind_code(&t.kind),
                    t.hosting,
                    hps_access_code(&t.access),
                );
            }
        }
        topics.len()
    })
}

/// Same-app discoverable topics seen on the mesh: the descriptors a `Discoverable` host broadcasts,
/// decrypted with the app secret, so this only ever surfaces topics from the same app fabric.
/// Invokes `sink(ctx, host32, path_cstr, kind, title_cstr, summary_cstr, access)` once per topic
/// (may be NULL to just count) and returns the count.
#[no_mangle]
pub unsafe extern "C" fn hop_hps_browse(
    node: *const HopNode,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            host: *const u8,
            path: *const c_char,
            kind: u32,
            title: *const c_char,
            summary: *const c_char,
            access: u32,
        ),
    >,
    ctx: *mut c_void,
) -> usize {
    catch(0, || {
        let Some(node) = node_ref(node) else {
            return 0;
        };
        let found = node.browse_discoverable();
        if let Some(sink) = sink {
            for t in &found {
                let path = c_string_lossy(t.path.clone());
                let title = c_string_lossy(t.title.clone());
                let summary = c_string_lossy(t.summary.clone());
                sink(
                    ctx,
                    t.host.as_ptr(),
                    path.as_ptr(),
                    hps_kind_code(&t.kind),
                    title.as_ptr(),
                    summary.as_ptr(),
                    hps_access_code(&t.access),
                );
            }
        }
        found.len()
    })
}

// ---- address encoding helpers (base58) --------------------------------------------------------

/// Encode a 32-byte `addr` as base58 into the C buffer `out` (`out_cap` bytes incl. NUL). Returns
/// the string length (excluding NUL), or 0 on NULL / insufficient capacity.
#[no_mangle]
pub unsafe extern "C" fn hop_address_to_base58(
    addr: *const u8,
    out: *mut c_char,
    out_cap: usize,
) -> usize {
    if addr.is_null() || out.is_null() || out_cap == 0 {
        return 0;
    }
    let s = bs58::encode(slice(addr, 32)).into_string();
    let b = s.as_bytes();
    if b.len() + 1 > out_cap {
        return 0;
    }
    std::ptr::copy_nonoverlapping(b.as_ptr(), out as *mut u8, b.len());
    *out.add(b.len()) = 0; // NUL-terminate
    b.len()
}

/// Decode a base58 address C string `text` into `out32` (32 bytes). Returns true iff it decoded to
/// exactly 32 bytes.
#[no_mangle]
pub unsafe extern "C" fn hop_address_from_base58(text: *const c_char, out32: *mut u8) -> bool {
    let Some(text) = cstr(text) else {
        return false;
    };
    if out32.is_null() {
        return false;
    }
    match bs58::decode(text).into_vec() {
        Ok(v) if v.len() == 32 => {
            std::ptr::copy_nonoverlapping(v.as_ptr(), out32, 32);
            true
        }
        _ => false,
    }
}

/// Send a message to the 32-byte address `dst`, untraceable by default (DESIGN.md §39).
/// `content_type` is a UTF-8 C string (e.g. "text/plain"); `body`/`body_len` is the payload. If
/// `request_ack`, a private delivery confirmation is requested. On success writes the 32-byte
/// bundle id into `out_id` (room for 32 bytes, may be NULL to ignore) and returns true.
#[no_mangle]
pub unsafe extern "C" fn hop_send_message(
    node: *const HopNode,
    dst: *const u8,
    content_type: *const c_char,
    body: *const u8,
    body_len: usize,
    request_ack: CBool,
    out_id: *mut u8,
) -> bool {
    catch(false, || {
        let Some(node) = node_ref(node) else {
            return false;
        };
        let Some(ct) = cstr(content_type) else {
            return false;
        };
        if dst.is_null() {
            return false;
        }
        let Some(body) = bounded_slice(body, body_len, MAX_C_ABI_INPUT_BYTES) else {
            return false;
        };
        match node.send_message(
            slice(dst, 32).to_vec(),
            ct.to_string(),
            body.to_vec(),
            request_ack.get(),
        ) {
            Ok(id) => {
                if !out_id.is_null() {
                    std::ptr::copy_nonoverlapping(id.as_ptr(), out_id, id.len().min(32));
                }
                true
            }
            Err(_) => false,
        }
    })
}

// ---- reachability records: self-certifying endpoint discovery (DESIGN.md §30) ----------------

/// Sign a self-certifying reachability record for THIS node's address, binding it to `endpoint`
/// (UTF-8 C string, e.g. "wss://myaddress.com/_hop") for `ttl_secs`. Invokes `sink(ctx, bytes, len)`
/// once with the signed record bytes (serve at /.well-known/hop or gossip). No-op on NULL args.
#[no_mangle]
pub unsafe extern "C" fn hop_sign_reach_record(
    node: *const HopNode,
    endpoint: *const c_char,
    ttl_secs: u32,
    sink: Option<extern "C" fn(ctx: *mut c_void, bytes: *const u8, len: usize)>,
    ctx: *mut c_void,
) {
    let (Some(node), Some(endpoint), Some(sink)) = (node_ref(node), cstr(endpoint), sink) else {
        return;
    };
    let bytes = catch(Vec::new(), || {
        node.sign_reach_record(endpoint.to_string(), ttl_secs)
    });
    sink(ctx, bytes.as_ptr(), bytes.len());
}

/// Sign a reach record with the identity commitment for serving over authenticated TLS only.
#[no_mangle]
pub unsafe extern "C" fn hop_sign_tls_reach_record(
    node: *const HopNode,
    endpoint: *const c_char,
    ttl_secs: u32,
    sink: Option<extern "C" fn(ctx: *mut c_void, bytes: *const u8, len: usize)>,
    ctx: *mut c_void,
) {
    let (Some(node), Some(endpoint), Some(sink)) = (node_ref(node), cstr(endpoint), sink) else {
        return;
    };
    let bytes = catch(Vec::new(), || {
        let Ok(code) = node.contact_code() else {
            return Vec::new();
        };
        let Ok(code) = hop_core::pq_identity::ContactCode::decode(&code) else {
            return Vec::new();
        };
        node.node()
            .sign_reach_record(endpoint.to_string(), ttl_secs)
            .to_tls_bytes(&code.commitment)
    });
    sink(ctx, bytes.as_ptr(), bytes.len());
}

/// Verify a reachability record. `now_secs` = current Unix time to enforce expiry (0 skips the expiry
/// check). Returns true iff valid; on a valid record invokes `sink(ctx, address32, endpoint_cstr,
/// issued_at, ttl_secs)` once. Self-certifying: the record is checked against the address it names,
/// no external anchor. `bytes`/`len` is the record from `hop_sign_reach_record`.
#[no_mangle]
pub unsafe extern "C" fn hop_verify_reach_record(
    bytes: *const u8,
    len: usize,
    now_secs: u64,
    sink: Option<
        extern "C" fn(
            ctx: *mut c_void,
            address: *const u8,
            endpoint: *const c_char,
            issued_at: u64,
            ttl_secs: u32,
        ),
    >,
    ctx: *mut c_void,
) -> bool {
    let now = if now_secs == 0 { None } else { Some(now_secs) };
    let Some(bytes) = bounded_slice(bytes, len, MAX_C_ABI_REACH_RECORD_BYTES) else {
        return false;
    };
    let rec = catch(None, || hop_core::reach::ReachRecord::verify(bytes, now));
    match rec {
        Some(r) => {
            if let Some(sink) = sink {
                let ep = c_string_lossy(r.claim.endpoint);
                sink(
                    ctx,
                    r.claim.address.as_ptr(),
                    ep.as_ptr(),
                    r.claim.issued_at,
                    r.claim.ttl_secs,
                );
            }
            true
        }
        None => false,
    }
}

/// Extract a contact code from a verified reach record fetched over authenticated TLS.
/// `expected_address` is the 32-byte routing address from the same TLS response.
/// Callers must not use this with cached, gossiped, plaintext, or unverified-TLS records.
/// Returns the required NUL-terminated buffer size, or zero when verification fails.
#[no_mangle]
pub unsafe extern "C" fn hop_tls_reach_contact_code(
    bytes: *const u8,
    len: usize,
    expected_address: *const u8,
    now_secs: u64,
    out: *mut c_char,
    capacity: usize,
) -> usize {
    catch(0, || {
        if expected_address.is_null() || now_secs == 0 {
            return 0;
        }
        let Some(bytes) = bounded_slice(bytes, len, MAX_C_ABI_REACH_RECORD_BYTES) else {
            return 0;
        };
        let Some(record) = hop_core::reach::ReachRecord::verify(bytes, Some(now_secs)) else {
            return 0;
        };
        if record.claim.address.as_slice() != slice(expected_address, 32) {
            return 0;
        }
        let Ok((_, trailer)) = postcard::take_from_bytes::<hop_core::reach::ReachRecord>(bytes)
        else {
            return 0;
        };
        let Ok(commitment) = <[u8; 32]>::try_from(trailer) else {
            return 0;
        };
        let code = hop_core::pq_identity::ContactCode {
            routing_key: record.claim.address,
            commitment,
        };
        if code.address().is_err() {
            return 0;
        }
        let encoded = code.encode();
        let required = encoded.len() + 1;
        if !out.is_null() && capacity >= required {
            std::ptr::copy_nonoverlapping(encoded.as_ptr(), out.cast(), encoded.len());
            *out.add(encoded.len()) = 0;
        }
        required
    })
}

#[cfg(test)]
mod tests {
    //! quality-net-08: direct tests of the C ABI entry points (they had none; only the higher-level
    //! Rust API and the foreign wrappers were exercised). These call the `extern "C"` functions the
    //! way a C/Swift/Kotlin host does - through raw pointers - so a regression in the ABI seam itself
    //! (not just the Rust core) is caught here rather than only on-device.
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn tls_reach_contact_code_requires_matching_fresh_verified_record() {
        let identity = hop_core::crypto::Identity::generate();
        let expected = identity.address();
        let record = hop_core::reach::ReachRecord::sign(&identity, "wss://example.test", 60, 1000);
        let bytes = record.to_tls_bytes(&[42; 32]);
        let extract = |data: &[u8], address: &[u8; 32], now| unsafe {
            hop_tls_reach_contact_code(
                data.as_ptr(),
                data.len(),
                address.as_ptr(),
                now,
                std::ptr::null_mut(),
                0,
            )
        };
        let needed = extract(&bytes, &expected, 1001);
        assert!(needed > 1);
        let mut out = vec![0u8; needed];
        assert_eq!(
            unsafe {
                hop_tls_reach_contact_code(
                    bytes.as_ptr(),
                    bytes.len(),
                    expected.as_ptr(),
                    1001,
                    out.as_mut_ptr().cast(),
                    out.len(),
                )
            },
            needed
        );
        let code = std::str::from_utf8(&out[..needed - 1]).unwrap();
        let parsed = hop_core::pq_identity::ContactCode::decode(code).unwrap();
        assert_eq!(parsed.routing_key, expected);
        assert_eq!(parsed.commitment, [42; 32]);
        assert_eq!(extract(&bytes, &[0; 32], 1001), 0);
        assert_eq!(extract(&bytes, &expected, 1061), 0);
        assert_eq!(extract(&bytes, &expected, 0), 0);
        assert_eq!(extract(&record.to_bytes(), &expected, 1001), 0);
        let mut damaged = bytes.clone();
        damaged[0] ^= 1;
        assert_eq!(extract(&damaged, &expected, 1001), 0);
    }

    #[test]
    fn c_string_lossy_strips_interior_nuls_instead_of_emptying() {
        // audit LOW: a value with an interior NUL must be preserved (minus the NUL), not silently
        // collapsed to "" the way CString::new(..).unwrap_or_default() did.
        assert_eq!(
            c_string_lossy("text/plain".into()).to_bytes(),
            b"text/plain"
        );
        assert_eq!(
            c_string_lossy("a\0b\0c".into()).to_bytes(),
            b"abc",
            "interior NULs are stripped, not emptied"
        );
        assert_eq!(c_string_lossy(String::new()).to_bytes(), b"");
    }

    #[test]
    fn abi_version_matches_the_constant() {
        assert_eq!(hop_abi_version(), HOP_ABI_VERSION);
    }

    #[test]
    fn hostile_repro_abi_005_nonzero_short_app_secret_fails_construction() {
        unsafe {
            let path = std::ffi::CString::new(format!(
                "{}/hop-short-secret-test.db",
                std::env::temp_dir().display()
            ))
            .unwrap();
            let secret = [1u8; 32];
            let short_app_secret = [99u8; 31];

            let node = hop_node_open(
                path.as_ptr(),
                secret.as_ptr(),
                32,
                short_app_secret.as_ptr(),
                31,
            );
            assert!(
                node.is_null(),
                "short app secret (31 bytes) must return NULL"
            );
        }
    }
    #[test]
    fn hostile_repro_abi_001_plain_build_fails_closed_on_keyed_open() {
        unsafe {
            let db_file = format!(
                "{}/hop-abi-001-test-{}.db",
                std::env::temp_dir().display(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            );
            let path = std::ffi::CString::new(db_file.clone()).unwrap();
            let secret = [1u8; 32];
            let key = [42u8; 32];

            let node = hop_node_open_keyed(
                path.as_ptr(),
                secret.as_ptr(),
                32,
                std::ptr::null(),
                0,
                key.as_ptr(),
                32,
            );

            #[cfg(not(feature = "sqlcipher"))]
            {
                assert!(
                    node.is_null(),
                    "plain build without sqlcipher must fail closed (return NULL) when key is provided"
                );
                assert!(
                    !std::path::Path::new(&db_file).exists(),
                    "plain build must not create a plaintext database when keyed open was requested"
                );
            }

            #[cfg(feature = "sqlcipher")]
            {
                assert!(
                    !node.is_null(),
                    "sqlcipher build must succeed on keyed open"
                );
                assert!(
                    hop_node_is_encrypted(node),
                    "sqlcipher node must report is_encrypted=true"
                );
                hop_node_free(node);

                // Reopen with wrong key
                let bad_key = [99u8; 32];
                let node_bad = hop_node_open_keyed(
                    path.as_ptr(),
                    secret.as_ptr(),
                    32,
                    std::ptr::null(),
                    0,
                    bad_key.as_ptr(),
                    32,
                );
                assert!(
                    node_bad.is_null()
                        || !hop_node_is_encrypted(node_bad)
                        || !hop_node_is_persistent(node_bad),
                    "wrong key must not decrypt database"
                );
                if !node_bad.is_null() {
                    hop_node_free(node_bad);
                }
                let _ = std::fs::remove_file(&db_file);
            }
        }
    }

    #[test]
    fn hostile_repro_abi_004_hps_rekey_failure_distinguishable_from_zero_recipients() {
        unsafe {
            let node = hop_node_new();
            let topic = std::ffi::CString::new("test/topic").unwrap();
            let bad_topic = std::ffi::CString::new("nonexistent/topic").unwrap();
            assert!(hop_hps_register(
                node,
                topic.as_ptr(),
                HopHpsKind::Channel as u32,
                HopHpsAccess::Open as u32,
                HopHpsVisibility::Discoverable as u32,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut()
            ));

            let count = hop_hps_rekey(
                node,
                topic.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                None,
                std::ptr::null_mut(),
            );
            assert_eq!(count, 0, "successful rekey with 0 members emits 0 bundles");

            let err_count = hop_hps_rekey(
                node,
                bad_topic.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                None,
                std::ptr::null_mut(),
            ) as isize;
            assert_eq!(
                err_count, -1,
                "rekeying nonexistent topic must return -1 error"
            );
            hop_node_free(node);
        }
    }

    #[test]
    fn hostile_repro_abi_002_service_request_polling_is_non_destructive() {
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (_aa, ba) = connect(a, b);

            let service = std::ffi::CString::new("test.service").unwrap();
            let method = std::ffi::CString::new("call").unwrap();
            let mut req_id1 = [0u8; 32];
            assert!(hop_send_service_request(
                a,
                ba.as_ptr(),
                service.as_ptr(),
                method.as_ptr(),
                b"arg1".as_ptr(),
                4,
                req_id1.as_mut_ptr(),
            ));

            pump(a, 11, b, 22);

            // First poll: simulates handler running without accepting.
            let reqs = poll_requests(b);
            assert_eq!(reqs.len(), 1);

            // Invariant: polling must be non-destructive until explicit acceptance.
            // On unfixed tree, take_service_requests completed app delivery during the first poll,
            // so the request was drained and the second poll returns empty!
            let reqs2 = poll_requests(b);
            assert_eq!(
                reqs2.len(),
                1,
                "unaccepted service request must remain queued across polls"
            );

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn null_handles_are_safe_and_falsey() {
        // Every accessor must tolerate a NULL handle (a host that failed a ctor) without UB.
        unsafe {
            let mut buf = [0u8; 32];
            assert!(!hop_node_address(std::ptr::null(), buf.as_mut_ptr()));
            assert_eq!(hop_node_secret(std::ptr::null(), buf.as_mut_ptr()), 0);
            assert!(!hop_node_is_persistent(std::ptr::null()));
            assert_eq!(hop_node_rehydrate_dropped(std::ptr::null()), 0);
            hop_node_free(std::ptr::null()); // documented no-op on NULL
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(256))]

        #[test]
        fn null_and_over_limit_input_lengths_are_rejected_before_dereference(
            len in prop_oneof![
                Just(0usize),
                Just(1usize),
                Just(31usize),
                Just(32usize),
                Just(33usize),
                Just(MAX_C_ABI_INPUT_BYTES + 1),
                Just(usize::MAX),
            ]
        ) {
            unsafe {
                let null_result = bounded_slice(std::ptr::null(), len, MAX_C_ABI_INPUT_BYTES);
                prop_assert_eq!(null_result.is_some(), len == 0);

                let byte = [0x5au8];
                if len == 0 || len == 1 || len > MAX_C_ABI_INPUT_BYTES {
                    let valid_result = bounded_slice(byte.as_ptr(), len, MAX_C_ABI_INPUT_BYTES);
                    prop_assert_eq!(valid_result.is_some(), len <= 1);
                }

                let node = hop_node_new();
                prop_assert!(!node.is_null());
                hop_bytes_received(node, 1, std::ptr::null(), len);
                let restored = hop_node_with_secret(std::ptr::null(), len);
                if len == 0 {
                    prop_assert!(!restored.is_null());
                    hop_node_free(restored);
                } else {
                    prop_assert!(restored.is_null());
                }
                hop_node_free(node);
            }
        }
    }

    #[test]
    fn new_node_yields_a_nonzero_address_then_frees() {
        unsafe {
            let node = hop_node_new();
            assert!(!node.is_null(), "ctor returns a handle");
            let mut addr = [0u8; 32];
            assert!(hop_node_address(node, addr.as_mut_ptr()));
            assert_ne!(addr, [0u8; 32], "a real Ed25519 address, not zeros");
            hop_node_free(node);
        }
    }

    #[test]
    fn with_secret_is_deterministic_across_the_abi() {
        // The whole point of hop_node_secret + hop_node_with_secret: a host persists the secret and
        // restores the SAME identity. Prove the address round-trips through the C ABI.
        unsafe {
            let seed = [7u8; 32];
            let a = hop_node_with_secret(seed.as_ptr(), seed.len());
            let b = hop_node_with_secret(seed.as_ptr(), seed.len());
            let (mut aa, mut ba) = ([0u8; 32], [0u8; 32]);
            assert!(hop_node_address(a, aa.as_mut_ptr()));
            assert!(hop_node_address(b, ba.as_mut_ptr()));
            assert_eq!(aa, ba, "same secret -> same identity through the ABI");

            // And the secret read back out re-creates the same identity.
            let mut secret_out = [0u8; 32];
            assert_eq!(hop_node_secret(a, secret_out.as_mut_ptr()), 32);
            let c = hop_node_with_secret(secret_out.as_ptr(), secret_out.len());
            let mut ca = [0u8; 32];
            assert!(hop_node_address(c, ca.as_mut_ptr()));
            assert_eq!(ca, aa, "secret read back re-creates the identity");

            hop_node_free(a);
            hop_node_free(b);
            hop_node_free(c);
        }
    }

    // core-ffi-sdk-r2-01: panic-containment regression. Every hop_* body that calls into the node is
    // wrapped in `catch(default, ...)` so a panic reached via crafted/hostile state degrades to a
    // dropped op instead of unwinding across `extern "C"` (UB that aborts the whole host). These tests
    // prove the mechanism the wraps depend on: a panicking closure yields the default and DOES NOT
    // escape. Before the fix, hop_send_to / hop_message_status / hop_is_secured / the service
    // send+poll fns / hop_publish_prekey / hop_subscribe / hop_node_address|secret|set_name had no
    // such guard.

    #[test]
    fn catch_contains_an_unwinding_panic_and_returns_the_default() {
        // The bool-returning fns (hop_send_to, hop_is_secured, hop_message_status, the service
        // send fns, hop_publish_prekey, hop_node_address) default to false on panic.
        let r = catch(false, || -> bool { panic!("boom from a core path") });
        assert!(!r, "a panic yields the `false` default, not an unwind");

        // The usize-returning hop_node_secret defaults to 0.
        let n = catch(0usize, || -> usize { panic!("boom") });
        assert_eq!(
            n, 0,
            "hop_node_secret's default on panic is 0 bytes written"
        );

        // The Vec-returning drains (hop_poll_service_requests/responses) default to empty.
        let v = catch(Vec::<u8>::new(), || -> Vec<u8> { panic!("boom") });
        assert!(
            v.is_empty(),
            "a drain panic yields an empty batch, not an unwind"
        );

        // The unit-returning fns (hop_subscribe, hop_node_set_name) simply swallow it.
        catch((), || panic!("boom"));
    }

    #[test]
    fn catch_is_transparent_when_no_panic_occurs() {
        // Wrapping must NOT change the happy-path result: the fix is pure containment, no behavior
        // change on the normal path (adversarial self-check: no black-holing of a good return).
        assert!(catch(false, || true));
        assert_eq!(catch(0usize, || 7usize), 7);
        assert_eq!(catch(Vec::new(), || vec![1u8, 2, 3]), vec![1, 2, 3]);
    }

    // ---- test harness: wire two in-process nodes together through the C ABI ------------------
    //
    // A C/Swift/Kotlin host feeds bearer bytes in via `hop_bytes_received` and pumps them out via
    // `hop_drain_outgoing`. This harness plays the bearer for TWO nodes: it drains one node's
    // outgoing packets and hands each straight to the other node's `hop_bytes_received`, keyed by a
    // shared link id. That exercises the full inbound+outbound byte seam end to end, exactly as the
    // real transport would, but without a network or device.

    /// Context a sink writes into: collects (link, bytes) drained from a node.
    struct DrainCollector {
        packets: Vec<(u64, Vec<u8>)>,
    }

    extern "C" fn drain_sink(ctx: *mut c_void, link: u64, bytes: *const u8, len: usize) {
        unsafe {
            let c = &mut *(ctx as *mut DrainCollector);
            c.packets.push((link, slice(bytes, len).to_vec()));
        }
    }

    /// Drain every outgoing packet a node has queued, as a host would.
    unsafe fn drain(node: *const HopNode) -> Vec<(u64, Vec<u8>)> {
        let mut c = DrainCollector {
            packets: Vec::new(),
        };
        hop_drain_outgoing(node, Some(drain_sink), &mut c as *mut _ as *mut c_void);
        c.packets
    }

    /// Pump bytes between two nodes until the wire goes quiet. `link_a` is the link id node A uses
    /// for this bearer; `link_b` is node B's. Bytes A drains on `link_a` arrive at B on `link_b`,
    /// and vice-versa. Returns after no node has anything left to send (or a safety cap).
    unsafe fn pump(a: *const HopNode, link_a: u64, b: *const HopNode, link_b: u64) {
        for _ in 0..1000 {
            let mut any = false;
            for (_l, bytes) in drain(a) {
                any = true;
                hop_bytes_received(b, link_b, bytes.as_ptr(), bytes.len());
            }
            for (_l, bytes) in drain(b) {
                any = true;
                hop_bytes_received(a, link_a, bytes.as_ptr(), bytes.len());
            }
            if !any {
                break;
            }
        }
    }

    /// Bring up a bearer link between two fresh nodes (A dials, B accepts), pump the handshake, and
    /// gossip prekeys so `hop_send_message` can open a forward-secret session. Returns the two
    /// addresses. Uses distinct link ids per node so the harness never conflates directions.
    unsafe fn connect(a: *const HopNode, b: *const HopNode) -> ([u8; 32], [u8; 32]) {
        const LA: u64 = 11;
        const LB: u64 = 22;
        // Give both a real clock so prekey adverts aren't judged expired.
        hop_node_tick(a, 1_000);
        hop_node_tick(b, 1_000);
        hop_link_up(a, LA, HopLinkRole::Dialer as u32);
        hop_link_up(b, LB, HopLinkRole::Acceptor as u32);
        pump(a, LA, b, LB);
        assert!(hop_publish_prekey(a), "A publishes its prekey");
        assert!(hop_publish_prekey(b), "B publishes its prekey");
        pump(a, LA, b, LB);
        let (mut aa, mut ba) = ([0u8; 32], [0u8; 32]);
        assert!(hop_node_legacy_address(a, aa.as_mut_ptr()));
        assert!(hop_node_legacy_address(b, ba.as_mut_ptr()));
        (aa, ba)
    }

    /// Like [`connect`] but WITHOUT gossiping prekeys: brings up the bearer link and pumps the
    /// handshake so the two nodes are authenticated peers, yet neither knows the other's prekey. A
    /// `hop_send_message` here has no session material to ratchet against, so it MUST defer (never
    /// static-seal) until a prekey arrives. Uses the SAME link ids as `connect` so `pump(a, 11, b, 22)`
    /// works unchanged.
    unsafe fn link_only(a: *const HopNode, b: *const HopNode) -> ([u8; 32], [u8; 32]) {
        const LA: u64 = 11;
        const LB: u64 = 22;
        hop_node_tick(a, 1_000);
        hop_node_tick(b, 1_000);
        hop_link_up(a, LA, HopLinkRole::Dialer as u32);
        hop_link_up(b, LB, HopLinkRole::Acceptor as u32);
        pump(a, LA, b, LB);
        let (mut aa, mut ba) = ([0u8; 32], [0u8; 32]);
        assert!(hop_node_legacy_address(a, aa.as_mut_ptr()));
        assert!(hop_node_legacy_address(b, ba.as_mut_ptr()));
        (aa, ba)
    }

    /// Inbox collector for `hop_poll_inbox`.
    type PolledInboxItem = (Vec<u8>, String, Vec<u8>, u8, Vec<u8>);

    struct InboxCollector {
        msgs: Vec<PolledInboxItem>,
        accept: bool,
    }
    extern "C" fn inbox_sink(
        ctx: *mut c_void,
        inbox_id: *const u8,
        from: *const u8,
        content_type: *const c_char,
        body: *const u8,
        body_len: usize,
        hops: u8,
        _created_at: u64,
    ) -> CBool {
        unsafe {
            let c = &mut *(ctx as *mut InboxCollector);
            let ct = CStr::from_ptr(content_type).to_string_lossy().into_owned();
            c.msgs.push((
                slice(from, 32).to_vec(),
                ct,
                slice(body, body_len).to_vec(),
                hops,
                slice(inbox_id, 32).to_vec(),
            ));
        }
        unsafe { (*(ctx as *mut InboxCollector)).accept.into() }
    }
    unsafe fn poll_inbox_with_acceptance(
        node: *const HopNode,
        accept: bool,
    ) -> Vec<PolledInboxItem> {
        let mut c = InboxCollector {
            msgs: Vec::new(),
            accept,
        };
        hop_poll_inbox(node, Some(inbox_sink), &mut c as *mut _ as *mut c_void);
        c.msgs
    }
    unsafe fn poll_inbox(node: *const HopNode) -> Vec<PolledInboxItem> {
        poll_inbox_with_acceptance(node, true)
    }

    #[test]
    fn node_open_persists_and_restores_the_same_identity_from_disk() {
        // hop_node_open is the disk-backed ctor a real host uses. Prove it (a) returns a persistent
        // node, (b) survives a free + reopen at the same path, restoring the SAME identity from the
        // saved secret, all through the C string / raw-pointer surface. NULL/non-UTF-8 path -> NULL.
        unsafe {
            // NULL path is rejected with a NULL handle (documented sentinel), not a crash.
            assert!(
                hop_node_open(std::ptr::null(), std::ptr::null(), 0, std::ptr::null(), 0).is_null()
            );

            let dir = std::env::temp_dir().join(format!("hop-abi-open-{}", std::process::id()));
            let _ = std::fs::create_dir_all(&dir);
            let db = dir.join("node.db");
            let c_path = std::ffi::CString::new(db.to_str().unwrap()).unwrap();

            let n1 = hop_node_open(c_path.as_ptr(), std::ptr::null(), 0, std::ptr::null(), 0);
            assert!(!n1.is_null(), "open returns a handle");
            assert!(
                hop_node_is_persistent(n1),
                "a real db path is persistent storage"
            );
            let mut addr1 = [0u8; 32];
            assert!(hop_node_address(n1, addr1.as_mut_ptr()));
            let mut secret = [0u8; 32];
            assert_eq!(hop_node_secret(n1, secret.as_mut_ptr()), 32);
            hop_node_free(n1);

            // Reopen the SAME path with the saved secret: identity must be restored.
            let n2 = hop_node_open(
                c_path.as_ptr(),
                secret.as_ptr(),
                secret.len(),
                std::ptr::null(),
                0,
            );
            assert!(!n2.is_null());
            let mut addr2 = [0u8; 32];
            assert!(hop_node_address(n2, addr2.as_mut_ptr()));
            assert_eq!(addr1, addr2, "identity restored from the persisted secret");
            assert_eq!(
                hop_node_rehydrate_dropped(n2),
                0,
                "a clean reopen drops no persisted records"
            );
            hop_node_free(n2);
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    // ABI-001: a keyed open on a build without the sqlcipher feature now fails closed (see
    // hostile_repro_abi_001_plain_build_fails_closed_on_keyed_open), so the at-rest round trip is only
    // meaningful, and only runs, when the cipher is compiled in.
    #[cfg(feature = "sqlcipher")]
    #[test]
    fn node_open_keyed_encrypts_at_rest_and_still_round_trips_identity() {
        // hop_node_open_keyed is the SQLCipher-at-rest ctor (F-25): same identity guarantees as
        // hop_node_open, plus a raw key. Prove the keyed open yields a persistent node whose identity
        // round-trips across a reopen with the same key. NULL path -> NULL sentinel.
        unsafe {
            assert!(hop_node_open_keyed(
                std::ptr::null(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0
            )
            .is_null());

            let dir = std::env::temp_dir().join(format!("hop-abi-keyed-{}", std::process::id()));
            let _ = std::fs::create_dir_all(&dir);
            let db = dir.join("node.db");
            let c_path = std::ffi::CString::new(db.to_str().unwrap()).unwrap();
            let key = [0x5Au8; 32];
            let secret = [3u8; 32];

            let n1 = hop_node_open_keyed(
                c_path.as_ptr(),
                secret.as_ptr(),
                secret.len(),
                std::ptr::null(),
                0,
                key.as_ptr(),
                key.len(),
            );
            assert!(!n1.is_null());
            assert!(hop_node_is_persistent(n1));
            let mut addr1 = [0u8; 32];
            assert!(hop_node_address(n1, addr1.as_mut_ptr()));
            hop_node_free(n1);

            let n2 = hop_node_open_keyed(
                c_path.as_ptr(),
                secret.as_ptr(),
                secret.len(),
                std::ptr::null(),
                0,
                key.as_ptr(),
                key.len(),
            );
            assert!(!n2.is_null());
            let mut addr2 = [0u8; 32];
            assert!(hop_node_address(n2, addr2.as_mut_ptr()));
            assert_eq!(addr1, addr2, "keyed reopen restores the same identity");
            hop_node_free(n2);
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn is_secured_flips_true_only_after_a_forward_secret_send_over_the_abi() {
        // hop_is_secured is the lock indicator the UI shows: true iff a ratchet session exists to the
        // peer (a real forward-secret conversation), not merely a link. Prove it is false before any
        // message and flips true once A actually sends a forward-secret message to B through the ABI.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (_aa, ba) = connect(a, b);
            // A link + gossiped prekeys is NOT yet a session: no lock until a real send.
            assert!(
                !hop_is_secured(a, ba.as_ptr()),
                "not secured until a forward-secret message is sent"
            );

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"open a session";
            assert!(hop_send_message(
                a,
                ba.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                false.into(),
                std::ptr::null_mut(),
            ));
            assert!(
                hop_is_secured(a, ba.as_ptr()),
                "A now holds a ratchet session to B: the lock shows"
            );
            // The lock claim is only honest if the content ACTUALLY rode that session end to end. Pump
            // it to B and prove B decrypts the exact body: a forward-secret delivery, not a bare
            // handshake side effect. (Without this the test could pass on any session-establishing
            // artifact and the "forward-secret message" claim would outrun what it verified.)
            pump(a, 11, b, 22);
            let rejected = poll_inbox_with_acceptance(b, false);
            assert_eq!(rejected.len(), 1, "a rejected callback sees the message");

            let inbox = poll_inbox(b);
            assert_eq!(inbox.len(), 1, "exactly one message arrived at B");
            assert_eq!(
                inbox[0].4, rejected[0].4,
                "rejection redelivers the same id"
            );
            assert_eq!(
                inbox[0].2.as_slice(),
                &body[..],
                "B decrypted the forward-secret body: the message rode the ratchet, not a static seal"
            );
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn send_without_a_known_prekey_defers_never_static_seals_then_flushes_ratcheted() {
        // The critical §25 invariant at the C ABI: content is ALWAYS forward-secret. A
        // hop_send_message to a peer whose prekey we do NOT yet hold must NOT static-seal or ship
        // anything in the clear; it defers ("Securing…") until the prekey arrives, then sends
        // ratcheted. Every other ABI test pre-connects via `connect` (which gossips prekeys on both
        // sides), so this deferral path had no ABI coverage. Drive it entirely through the raw ABI.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            // Linked + authenticated, but NO prekey gossiped: A cannot ratchet to B yet.
            let (_aa, ba) = link_only(a, b);
            assert!(
                !hop_is_secured(a, ba.as_ptr()),
                "no session before any send (and no prekey to open one)"
            );

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"defer me until the prekey lands";
            let mut handle = [0u8; 32];
            assert!(
                hop_send_message(
                    a,
                    ba.as_ptr(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    true.into(),
                    handle.as_mut_ptr(),
                ),
                "the send is ACCEPTED (deferred) even without a prekey, returning a stable handle"
            );
            assert_ne!(handle, [0u8; 32], "a real deferral handle was written");

            // (a) Pump the wire. B's prekey now reaches A through a private prekey ask (hop.prekey),
            // so the deferred content may flush here, but only ratcheted: it is never static-sealed.
            pump(a, 11, b, 22);

            // (b) Now B publishes + gossips its prekey. A must flush the deferred content RATCHETED:
            // the session flips secured only now (proving forward secrecy), and B decrypts the exact
            // body. Publishing the prekey requires a real clock on B (adverts aren't judged expired).
            hop_node_tick(b, 1_000);
            assert!(hop_publish_prekey(b), "B publishes its prekey");
            pump(a, 11, b, 22); // gossip the prekey to A, which flushes the deferred send
            pump(a, 11, b, 22); // shuttle the now-ratcheted content to B

            assert!(
                hop_is_secured(a, ba.as_ptr()),
                "is_secured flips true ONLY after the deferred content was sent forward-secret"
            );
            let inbox = poll_inbox(b);
            assert_eq!(
                inbox.len(),
                1,
                "the once-deferred message finally arrived at B"
            );
            assert_eq!(
                inbox[0].2.as_slice(),
                &body[..],
                "B decrypted the exact deferred body: it flushed ratcheted, never static-sealed"
            );

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn send_message_crosses_two_nodes_and_arrives_in_the_peer_inbox() {
        // The end-to-end reason libhop exists: node A sends, node B receives the plaintext. Drive it
        // entirely through the C ABI (send + drain + received + poll_inbox) so a regression anywhere
        // on the byte seam is caught. Assert the delivered from-address, content-type, and body.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (aa, ba) = connect(a, b);

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"hello over the abi";
            let mut id = [0u8; 32];
            assert!(
                hop_send_message(
                    a,
                    ba.as_ptr(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    true.into(),
                    id.as_mut_ptr(),
                ),
                "send_message returns true and writes a bundle id"
            );
            assert_ne!(id, [0u8; 32], "a real bundle id was written");

            pump(a, 11, b, 22);
            let inbox = poll_inbox(b);
            assert_eq!(inbox.len(), 1, "exactly one message arrived at B");
            let (from, cty, got_body, _hops, inbox_id) = &inbox[0];
            assert_eq!(from.as_slice(), &aa[..], "from == A's address");
            assert_eq!(cty, "text/plain");
            assert_eq!(got_body.as_slice(), &body[..], "body arrives intact");
            assert_eq!(inbox_id.len(), 32, "poll exposes a stable inbox id");

            // Returning true from the callback accepts the item, so a second poll is empty.
            assert!(poll_inbox(b).is_empty(), "inbox accepted on first poll");
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn message_status_transitions_to_delivered_after_a_private_ack() {
        // hop_send_message with request_ack asks the recipient for a §39 private delivery
        // confirmation. Before the ACK returns, message_status reports delivered=false; after the
        // round trip is pumped, it must flip to delivered=true. This is the send-receipt the UI
        // shows, driven purely through the ABI.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (_aa, ba) = connect(a, b);

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"ack me";
            let mut id = [0u8; 32];
            assert!(hop_send_message(
                a,
                ba.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                true.into(),
                id.as_mut_ptr(),
            ));

            // Immediately: not yet delivered.
            let mut delivered = true;
            assert!(hop_message_status(
                a,
                id.as_ptr(),
                std::ptr::null_mut(),
                &mut delivered,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            ));
            assert!(!delivered, "not delivered before the ACK round trip");

            // Pump the message to B, let B poll (which triggers the private ACK), pump the ACK back.
            pump(a, 11, b, 22);
            let _ = poll_inbox(b);
            pump(a, 11, b, 22);

            let mut delivered2 = false;
            let mut hops = 0u8;
            assert!(hop_message_status(
                a,
                id.as_ptr(),
                std::ptr::null_mut(),
                &mut delivered2,
                &mut hops,
                std::ptr::null_mut(),
            ));
            assert!(delivered2, "delivered flips true after the private ACK");
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn a_non_canonical_bool_byte_reads_as_exactly_true() {
        // A foreign caller is not held to 0 or 1 where the header says `bool`. JNA passed a JVM
        // Boolean as -1, so `request_ack` arrived as the byte 0xFF. `CBool` reads the byte, and any
        // non-zero byte must come out as the one valid true, never as the byte that went in.
        for byte in [1u8, 2, 0x80, 0xFF] {
            assert_eq!(CBool::from_byte(byte).get() as u8, 1, "byte {byte:#04x}");
        }
        assert_eq!(CBool::from_byte(0).get() as u8, 0);
        assert_eq!(CBool::from(true), CBool::from_byte(1));
        assert_eq!(CBool::from(false), CBool::from_byte(0));

        // Every bool ARGUMENT in the ABI is read that way. These coercions stop compiling if one is
        // typed `bool` again; the generated header says `bool` either way, so nothing else would.
        let _: unsafe extern "C" fn(*const HopNode, *const c_char, CBool) -> bool = hop_relay_add;
        let _: unsafe extern "C" fn(*const HopNode, *const c_char, CBool) = hop_relay_report;
        type SendFn = unsafe extern "C" fn(
            *const HopNode,
            *const u8,
            *const c_char,
            *const u8,
            usize,
            CBool,
            *mut u8,
        ) -> bool;
        let _: SendFn = hop_send_message;
        let _: SendFn = hop_send_to;
    }

    #[test]
    fn a_foreign_send_whose_ack_flag_arrives_as_0xff_is_stored_offered_and_acknowledged() {
        // The whole failure, through the disk-backed store a phone uses and the way a foreign
        // caller reaches it: an opaque function pointer whose flag is a raw byte, so 0xFF arrives
        // at run time exactly as JNA delivered it. The bundle must be stored, read back, offered to
        // the peer and delivered, and the private ACK must return.
        //
        // With the parameter typed `bool`, an OPTIMISED libhop stored a flag byte that could not be
        // decoded again: the send returned an id and the bundle was never offered. An unoptimised
        // build did not show that when measured, so this test tells the two apart only under
        // `cargo test --release`. In the default profile the guard is the signature check in
        // `a_non_canonical_bool_byte_reads_as_exactly_true`.
        type ForeignSend = unsafe extern "C" fn(
            *const HopNode,
            *const u8,
            *const c_char,
            *const u8,
            usize,
            u8,
            *mut u8,
        ) -> bool;
        unsafe {
            let foreign_send: ForeignSend =
                std::hint::black_box(std::mem::transmute::<*const (), ForeignSend>(
                    hop_send_message as *const (),
                ));
            let dir = std::env::temp_dir().join(format!("hop-abi-cbool-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let open = |name: &str| {
                let path = std::ffi::CString::new(dir.join(name).to_str().unwrap()).unwrap();
                let node = hop_node_open(path.as_ptr(), std::ptr::null(), 0, std::ptr::null(), 0);
                assert!(!node.is_null(), "open returns a handle");
                assert!(hop_node_is_persistent(node), "the node is disk-backed");
                node
            };
            let a = open("a.db");
            let b = open("b.db");
            let (_aa, ba) = connect(a, b);

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"ack me, whatever byte says so";
            let mut id = [0u8; 32];
            assert!(foreign_send(
                a,
                ba.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                std::hint::black_box(0xFF),
                id.as_mut_ptr(),
            ));

            pump(a, 11, b, 22);
            let got = poll_inbox(b);
            assert_eq!(got.len(), 1, "the stored bundle was offered and delivered");
            assert_eq!(got[0].2.as_slice(), &body[..], "body arrives intact");
            pump(a, 11, b, 22);

            let mut delivered = false;
            assert!(hop_message_status(
                a,
                id.as_ptr(),
                std::ptr::null_mut(),
                &mut delivered,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            ));
            assert!(
                delivered,
                "the acknowledgement that 0xFF asked for came back"
            );
            hop_node_free(a);
            hop_node_free(b);
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    // ---- service request/response full round trip (hops://) ----------------------------------

    // (from, request_id, service, method, args)
    type SvcReqRow = (Vec<u8>, Vec<u8>, String, String, Vec<u8>);
    // (from, for_request_id, status, body)
    type SvcRespRow = (Vec<u8>, Vec<u8>, u16, Vec<u8>);

    struct SvcReqCollector {
        reqs: Vec<SvcReqRow>,
        accept: bool,
    }
    #[allow(clippy::too_many_arguments)]
    extern "C" fn svc_req_sink(
        ctx: *mut c_void,
        from: *const u8,
        request_id: *const u8,
        service: *const c_char,
        method: *const c_char,
        args: *const u8,
        args_len: usize,
    ) -> CBool {
        unsafe {
            let c = &mut *(ctx as *mut SvcReqCollector);
            c.reqs.push((
                slice(from, 32).to_vec(),
                slice(request_id, 32).to_vec(),
                CStr::from_ptr(service).to_string_lossy().into_owned(),
                CStr::from_ptr(method).to_string_lossy().into_owned(),
                slice(args, args_len).to_vec(),
            ));
            c.accept.into()
        }
    }
    unsafe fn poll_requests_with_acceptance(node: *const HopNode, accept: bool) -> Vec<SvcReqRow> {
        let mut c = SvcReqCollector {
            reqs: Vec::new(),
            accept,
        };
        hop_poll_service_requests(node, Some(svc_req_sink), &mut c as *mut _ as *mut c_void);
        c.reqs
    }
    unsafe fn poll_requests(node: *const HopNode) -> Vec<SvcReqRow> {
        poll_requests_with_acceptance(node, false)
    }

    struct SvcRespCollector {
        resps: Vec<SvcRespRow>,
        accept: bool,
    }
    extern "C" fn svc_resp_sink(
        ctx: *mut c_void,
        from: *const u8,
        for_request_id: *const u8,
        status: u16,
        body: *const u8,
        body_len: usize,
    ) -> CBool {
        unsafe {
            let c = &mut *(ctx as *mut SvcRespCollector);
            c.resps.push((
                slice(from, 32).to_vec(),
                slice(for_request_id, 32).to_vec(),
                status,
                slice(body, body_len).to_vec(),
            ));
            c.accept.into()
        }
    }
    unsafe fn poll_responses_with_acceptance(
        node: *const HopNode,
        accept: bool,
    ) -> Vec<SvcRespRow> {
        let mut c = SvcRespCollector {
            resps: Vec::new(),
            accept,
        };
        hop_poll_service_responses(node, Some(svc_resp_sink), &mut c as *mut _ as *mut c_void);
        c.resps
    }
    unsafe fn poll_responses(node: *const HopNode) -> Vec<SvcRespRow> {
        poll_responses_with_acceptance(node, false)
    }

    #[test]
    fn hops_service_request_response_round_trips_through_the_abi() {
        // The full hops:// round trip that makes an ESP32 a real client: caller A fires a service
        // request; host B drains it, seals a response; caller A drains the response. Assert the ids
        // line up (response.for_request_id == request.request_id), the service/method/args survive,
        // and the status + body come back. All through the extern "C" surface.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (aa, ba) = connect(a, b);

            let service = std::ffi::CString::new("weather").unwrap();
            let method = std::ffi::CString::new("report").unwrap();
            let args = b"temp=21";
            let mut req_id = [0u8; 32];
            assert!(
                hop_send_service_request(
                    a,
                    ba.as_ptr(),
                    service.as_ptr(),
                    method.as_ptr(),
                    args.as_ptr(),
                    args.len(),
                    req_id.as_mut_ptr(),
                ),
                "service request fires and writes a request id"
            );
            assert_ne!(req_id, [0u8; 32]);

            pump(a, 11, b, 22);
            let reqs = poll_requests(b);
            assert_eq!(reqs.len(), 1, "B drains exactly one request");
            let (from, got_req_id, svc, mth, got_args) = &reqs[0];
            assert_eq!(from.as_slice(), &aa[..], "request came from A");
            assert_eq!(got_req_id.as_slice(), &req_id[..], "request id matches");
            assert_eq!(svc, "weather");
            assert_eq!(mth, "report");
            assert_eq!(got_args.as_slice(), &args[..], "args survive the codec");

            // B seals a response back.
            let resp_body = b"stored";
            assert!(
                hop_send_service_response(
                    b,
                    from.as_ptr(),
                    got_req_id.as_ptr(),
                    200,
                    resp_body.as_ptr(),
                    resp_body.len(),
                ),
                "response seals and queues"
            );
            pump(a, 11, b, 22);

            let resps = poll_responses(a);
            assert_eq!(resps.len(), 1, "A drains exactly one response");
            let (rfrom, for_id, status, body) = &resps[0];
            assert_eq!(rfrom.as_slice(), &ba[..], "response came from B");
            assert_eq!(
                for_id.as_slice(),
                &req_id[..],
                "for_request_id ties the response to the original request"
            );
            assert_eq!(*status, 200u16, "status code round-trips");
            assert_eq!(body.as_slice(), &resp_body[..], "response body round-trips");
            assert_eq!(
                poll_responses(a),
                resps,
                "a false callback leaves the same response queued"
            );
            assert!(
                hop_accept_service_response(a, req_id.as_ptr()),
                "explicit acceptance removes the durable response"
            );
            assert!(poll_responses(a).is_empty());
            assert!(!hop_accept_service_response(a, req_id.as_ptr()));

            let mut callback_req_id = [0u8; 32];
            assert!(hop_send_service_request(
                a,
                ba.as_ptr(),
                service.as_ptr(),
                method.as_ptr(),
                args.as_ptr(),
                args.len(),
                callback_req_id.as_mut_ptr(),
            ));
            pump(a, 11, b, 22);
            let callback_reqs = poll_requests(b);
            assert_eq!(callback_reqs.len(), 1);
            let (from, got_req_id, _, _, _) = &callback_reqs[0];
            assert_eq!(got_req_id.as_slice(), &callback_req_id);
            assert!(hop_send_service_response(
                b,
                from.as_ptr(),
                got_req_id.as_ptr(),
                201,
                resp_body.as_ptr(),
                resp_body.len(),
            ));
            pump(a, 11, b, 22);
            let accepted = poll_responses_with_acceptance(a, true);
            assert_eq!(accepted.len(), 1);
            assert_eq!(accepted[0].1.as_slice(), &callback_req_id);
            assert!(
                poll_responses(a).is_empty(),
                "a true callback accepts the response"
            );
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    // ---- base58 address codec ----------------------------------------------------------------

    #[test]
    fn base58_address_round_trips_and_rejects_garbage() {
        unsafe {
            // A node's real address must survive encode -> decode unchanged.
            let node = hop_node_new();
            let mut addr = [0u8; 32];
            assert!(hop_node_address(node, addr.as_mut_ptr()));

            let mut buf = [0i8; 64];
            let n = hop_address_to_base58(addr.as_ptr(), buf.as_mut_ptr(), buf.len());
            assert!(n > 0, "encoded to a non-empty base58 string");
            // NUL-terminated at the reported length.
            assert_eq!(buf[n], 0, "output is NUL-terminated at the reported length");

            let mut decoded = [0u8; 32];
            assert!(hop_address_from_base58(buf.as_ptr(), decoded.as_mut_ptr()));
            assert_eq!(decoded, addr, "base58 round-trips the address exactly");

            // Too-small buffer must refuse (return 0), not overflow.
            let mut tiny = [0i8; 4];
            assert_eq!(
                hop_address_to_base58(addr.as_ptr(), tiny.as_mut_ptr(), tiny.len()),
                0,
                "insufficient capacity returns 0, never overruns"
            );

            // Non-base58 / wrong-length garbage must be rejected.
            let bad = std::ffi::CString::new("0OIl+not+base58").unwrap();
            assert!(
                !hop_address_from_base58(bad.as_ptr(), decoded.as_mut_ptr()),
                "invalid base58 is rejected"
            );
            let short = std::ffi::CString::new("aaa").unwrap(); // decodes to < 32 bytes
            assert!(
                !hop_address_from_base58(short.as_ptr(), decoded.as_mut_ptr()),
                "a valid-base58 but wrong-length string is rejected"
            );

            // NULL inputs are handled without UB.
            assert_eq!(
                hop_address_to_base58(std::ptr::null(), buf.as_mut_ptr(), buf.len()),
                0
            );
            assert!(!hop_address_from_base58(
                std::ptr::null(),
                decoded.as_mut_ptr()
            ));
            hop_node_free(node);
        }
    }

    #[test]
    fn link_down_ends_the_directed_send_path() {
        // hop_send_to (the directed §27 path) only works to a peer we're DIRECTLY linked to. Prove
        // it succeeds while the link is up, then that hop_link_down removes the peer link so the very
        // same send now returns a clean false. Drives link_up + link_down through the ABI.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (_aa, ba) = connect(a, b);
            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"x";
            assert!(
                hop_send_to(
                    a,
                    ba.as_ptr(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    false.into(),
                    std::ptr::null_mut(),
                ),
                "send_to a directly-linked peer succeeds while the link is up"
            );

            hop_link_down(a, 11);
            // No live peer link remains, so a directed send_to must now fail cleanly.
            assert!(
                !hop_send_to(
                    a,
                    ba.as_ptr(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    false.into(),
                    std::ptr::null_mut(),
                ),
                "send_to a peer whose link dropped is a clean false"
            );
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn send_to_directly_connected_peer_delivers() {
        // hop_send_to is the directed §27 path: it only works to a peer we're directly linked to.
        // Prove it succeeds across a live ABI link and the message lands in the peer's inbox.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            let (aa, ba) = connect(a, b);

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let body = b"directed hello";
            let mut id = [0u8; 32];
            assert!(
                hop_send_to(
                    a,
                    ba.as_ptr(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    false.into(),
                    id.as_mut_ptr(),
                ),
                "send_to a directly-connected peer succeeds"
            );
            assert_ne!(id, [0u8; 32]);
            pump(a, 11, b, 22);
            let inbox = poll_inbox(b);
            assert_eq!(inbox.len(), 1);
            assert_eq!(inbox[0].0.as_slice(), &aa[..]);
            assert_eq!(inbox[0].2.as_slice(), &body[..]);
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn garbage_bytes_on_a_link_are_swallowed_not_unwound() {
        // hop_bytes_received is the single most hostile entry: it takes raw network bytes. Feeding
        // random garbage on an up link (and on a link that was never brought up) must never panic or
        // unwind across the ABI, and must leave the node still usable afterwards.
        unsafe {
            let node = hop_node_new();
            hop_link_up(node, 5, HopLinkRole::Acceptor as u32);
            let junk = [0xABu8; 128];
            hop_bytes_received(node, 5, junk.as_ptr(), junk.len());
            // A never-up link id, too.
            hop_bytes_received(node, 999, junk.as_ptr(), junk.len());
            // Zero-length frame.
            hop_bytes_received(node, 5, std::ptr::null(), 0);

            // The node still answers accessors afterwards: no brick, no poisoned lock.
            let mut addr = [0u8; 32];
            assert!(
                hop_node_address(node, addr.as_mut_ptr()),
                "node still usable after hostile bytes"
            );
            assert_ne!(addr, [0u8; 32]);
            hop_node_free(node);
        }
    }

    #[test]
    fn null_and_garbage_inputs_return_sentinels_across_the_send_surface() {
        // Every send/query entry point must reject NULL node / NULL required pointers with its
        // documented sentinel (false / 0), never dereference NULL, never unwind.
        unsafe {
            let ct = std::ffi::CString::new("text/plain").unwrap();
            let dst = [1u8; 32];
            let body = b"x";
            // NULL node on each send path.
            assert!(!hop_send_message(
                std::ptr::null(),
                dst.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                false.into(),
                std::ptr::null_mut()
            ));
            assert!(!hop_send_to(
                std::ptr::null(),
                dst.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                false.into(),
                std::ptr::null_mut()
            ));
            assert!(!hop_publish_prekey(std::ptr::null()));
            assert!(!hop_is_secured(std::ptr::null(), dst.as_ptr()));
            assert!(!hop_message_status(
                std::ptr::null(),
                dst.as_ptr(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut()
            ));

            // Live node, but NULL required pointers -> documented false, no deref.
            let node = hop_node_new();
            assert!(
                !hop_send_message(
                    node,
                    std::ptr::null(),
                    ct.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    false.into(),
                    std::ptr::null_mut()
                ),
                "NULL dst rejected"
            );
            assert!(
                !hop_send_message(
                    node,
                    dst.as_ptr(),
                    std::ptr::null(),
                    body.as_ptr(),
                    body.len(),
                    false.into(),
                    std::ptr::null_mut()
                ),
                "NULL content_type rejected"
            );
            assert!(
                !hop_is_secured(node, std::ptr::null()),
                "NULL addr rejected"
            );
            assert!(
                !hop_message_status(
                    node,
                    std::ptr::null(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut()
                ),
                "NULL id rejected"
            );
            assert!(
                !hop_send_service_request(
                    node,
                    std::ptr::null(),
                    ct.as_ptr(),
                    ct.as_ptr(),
                    std::ptr::null(),
                    0,
                    std::ptr::null_mut()
                ),
                "NULL dst on service request rejected"
            );
            assert!(
                !hop_send_service_response(
                    node,
                    std::ptr::null(),
                    std::ptr::null(),
                    200,
                    std::ptr::null(),
                    0
                ),
                "NULL to/request_id on service response rejected"
            );
            hop_node_free(node);
        }
    }

    #[test]
    fn drain_and_poll_are_noops_with_a_null_sink_or_null_node() {
        // The poll-model drains must tolerate a NULL sink and a NULL node without UB (a host that
        // passes a bad callback, or drains a node that failed to open).
        unsafe {
            let node = hop_node_new();
            hop_drain_outgoing(node, None, std::ptr::null_mut());
            hop_poll_inbox(node, None, std::ptr::null_mut());
            hop_poll_service_requests(node, None, std::ptr::null_mut());
            hop_poll_service_responses(node, None, std::ptr::null_mut());
            // NULL node with a real-looking sink is also safe.
            hop_drain_outgoing(std::ptr::null(), Some(drain_sink), std::ptr::null_mut());
            // Node still fine.
            let mut addr = [0u8; 32];
            assert!(hop_node_address(node, addr.as_mut_ptr()));
            hop_node_free(node);
        }
    }

    #[test]
    fn subscribe_and_set_name_are_tolerant_and_effect_free_of_panics() {
        // These unit-returning entry points have no return to assert, so drive their observable
        // safety: NULL node, NULL string, and a valid call must all run without unwinding, and the
        // node must remain usable (subscribe/set_name touch node state under the lock).
        unsafe {
            let topic = std::ffi::CString::new("hops.chat").unwrap();
            let name = std::ffi::CString::new("esp32-01").unwrap();
            // NULL node: no-op.
            hop_subscribe(std::ptr::null(), topic.as_ptr());
            hop_node_set_name(std::ptr::null(), name.as_ptr());

            let node = hop_node_new();
            // NULL string args: no-op, no deref.
            hop_subscribe(node, std::ptr::null());
            hop_node_set_name(node, std::ptr::null());
            // Valid calls run clean.
            hop_subscribe(node, topic.as_ptr());
            hop_node_set_name(node, name.as_ptr());
            // Node still answers after mutating its state under the lock.
            let mut addr = [0u8; 32];
            assert!(hop_node_address(node, addr.as_mut_ptr()));
            assert_ne!(addr, [0u8; 32]);
            hop_node_free(node);
        }
    }

    #[test]
    fn link_role_out_of_range_is_treated_as_acceptor_not_ub() {
        // core-ffi-05: hop_link_up takes role as a plain u32. A C caller passing an out-of-range int
        // (here 7) must NOT materialize an invalid enum (UB); only 0 selects Dialer, anything else is
        // Acceptor. Prove a garbage role still yields a working link that completes a handshake.
        unsafe {
            let a = hop_node_new();
            let b = hop_node_new();
            hop_node_tick(a, 1_000);
            hop_node_tick(b, 1_000);
            let code = node_ref(b).unwrap().contact_code().unwrap();
            let code = std::ffi::CString::new(code).unwrap();
            let mut learned = [0u8; 32];
            assert!(hop_learn_contact_code(
                a,
                code.as_ptr(),
                learned.as_mut_ptr()
            ));
            // A dials (0). B accepts via a GARBAGE role int (7) -> must behave as Acceptor.
            hop_link_up(a, 11, 0);
            hop_link_up(b, 22, 7);
            pump(a, 11, b, 22);
            assert!(hop_publish_prekey(a));
            assert!(hop_publish_prekey(b));
            pump(a, 11, b, 22);
            let mut ba = [0u8; 32];
            assert!(hop_node_address(b, ba.as_mut_ptr()));
            // If the garbage role int had corrupted the handshake, no session forms and this send
            // never reaches B. Delivery to B's inbox proves the link came up as an Acceptor.
            let ct = std::ffi::CString::new("t").unwrap();
            let body = b"role-check";
            assert!(hop_send_message(
                a,
                ba.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                false.into(),
                std::ptr::null_mut(),
            ));
            pump(a, 11, b, 22);
            let inbox = poll_inbox(b);
            assert_eq!(
                inbox.len(),
                1,
                "garbage role int behaved as Acceptor and the message delivered"
            );
            assert_eq!(inbox[0].2.as_slice(), &body[..]);
            hop_node_free(a);
            hop_node_free(b);
        }
    }

    // ---- reachability records through the ABI ----
    struct BytesOut {
        bytes: Vec<u8>,
    }
    extern "C" fn reach_sign_sink(ctx: *mut c_void, bytes: *const u8, len: usize) {
        unsafe {
            (*(ctx as *mut BytesOut)).bytes = slice(bytes, len).to_vec();
        }
    }
    struct ReachOut {
        address: Vec<u8>,
        endpoint: String,
        ttl_secs: u32,
    }
    extern "C" fn reach_verify_sink(
        ctx: *mut c_void,
        address: *const u8,
        endpoint: *const c_char,
        _issued_at: u64,
        ttl_secs: u32,
    ) {
        unsafe {
            let o = &mut *(ctx as *mut ReachOut);
            o.address = slice(address, 32).to_vec();
            o.endpoint = CStr::from_ptr(endpoint).to_string_lossy().into_owned();
            o.ttl_secs = ttl_secs;
        }
    }

    #[test]
    fn reach_record_signs_and_verifies_through_the_abi() {
        unsafe {
            let node = hop_node_new();
            hop_node_tick(node, 1_700_000_000_000); // ms clock => issued_at 1_700_000_000s
            let mut addr = [0u8; 32];
            assert!(hop_node_legacy_address(node, addr.as_mut_ptr()));

            let ep = std::ffi::CString::new("wss://myaddress.com/_hop").unwrap();
            let mut signed = BytesOut { bytes: Vec::new() };
            hop_sign_reach_record(
                node,
                ep.as_ptr(),
                3600,
                Some(reach_sign_sink),
                &mut signed as *mut _ as *mut c_void,
            );
            assert!(!signed.bytes.is_empty(), "sign produced a record");

            let mut v = ReachOut {
                address: vec![],
                endpoint: String::new(),
                ttl_secs: 0,
            };
            let ok = hop_verify_reach_record(
                signed.bytes.as_ptr(),
                signed.bytes.len(),
                1_700_000_100, // within the 3600s ttl
                Some(reach_verify_sink),
                &mut v as *mut _ as *mut c_void,
            );
            assert!(ok, "a valid record verifies through the ABI");
            assert_eq!(v.address, addr, "self-certifies THIS node's address");
            assert_eq!(v.endpoint, "wss://myaddress.com/_hop");
            assert_eq!(v.ttl_secs, 3600);

            // Tamper one byte: verification must fail (self-certifying, no anchor bypass).
            let mut bad = signed.bytes.clone();
            let last = bad.len() - 1;
            bad[last] ^= 0xff;
            assert!(
                !hop_verify_reach_record(bad.as_ptr(), bad.len(), 0, None, std::ptr::null_mut()),
                "a tampered record is rejected"
            );

            hop_node_free(node);
        }
    }

    #[test]
    fn wrapped_send_paths_run_clean_on_the_happy_path() {
        // Drive the newly-wrapped fns through a live node to confirm the catch wrapper didn't alter
        // their normal return (a `catch` mistakenly returning the default would surface here).
        unsafe {
            let node = hop_node_new();
            assert!(
                hop_publish_prekey(node),
                "prekey publishes cleanly through the wrap"
            );

            let ct = std::ffi::CString::new("text/plain").unwrap();
            let dst = [9u8; 32];
            let body = b"hi";
            let mut out_id = [0u8; 32];
            // Not connected to `dst`, so send_to must return false (its documented failure), NOT
            // panic and NOT the catch-default masking a real send. Either way: no unwind.
            let sent = hop_send_to(
                node,
                dst.as_ptr(),
                ct.as_ptr(),
                body.as_ptr(),
                body.len(),
                false.into(),
                out_id.as_mut_ptr(),
            );
            assert!(!sent, "send_to to an unconnected peer is a clean false");

            // is_secured on an unknown peer is a clean false.
            assert!(!hop_is_secured(node, dst.as_ptr()));

            // message_status for an unknown id returns true (fields written) with delivered=false.
            let mut relayed = 1u32;
            let mut delivered = true;
            let ok = hop_message_status(
                node,
                out_id.as_ptr(),
                &mut relayed,
                &mut delivered,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            );
            assert!(ok);
            assert!(!delivered, "an unknown bundle id is not delivered");
            assert_eq!(relayed, 0);

            hop_node_free(node);
        }
    }

    #[test]
    fn an_onion_relay_survives_the_abi_round_trip_and_fails_over() {
        // A v3 onion dial string is ~70 chars, roughly three times a short `wss://` one, and it
        // crosses the ABI through a caller-sized buffer. So the risk Tor adds at THIS seam is not
        // policy (the pool is transport-blind, see hop-core relay_pool tests) but truncation: a
        // host that sized its buffer for clearnet would silently dial a chopped hostname.
        unsafe {
            let node = hop_node_new();
            hop_node_tick(node, 1_000);

            let onion = std::ffi::CString::new(
                "ws://i3azam4xowcraffcdopctb4uq7wq23uhi3azam4xowcraffcdopctb4d.onion/_hop",
            )
            .unwrap();
            let clearnet = std::ffi::CString::new("wss://relay.example/_hop").unwrap();
            assert!(hop_relay_add(node, onion.as_ptr(), true.into()));
            assert!(hop_relay_add(node, clearnet.as_ptr(), true.into()));

            let mut avail = 0usize;
            assert_eq!(hop_relay_pool_size(node, &mut avail), 2);
            assert_eq!(avail, 2);

            // Round trip: what comes back must be the FULL onion URL, byte for byte.
            hop_relay_report(node, clearnet.as_ptr(), false.into());
            hop_relay_report(node, clearnet.as_ptr(), false.into());
            let mut buf = [0i8; 256];
            let n = hop_relay_next(node, buf.as_mut_ptr(), buf.len());
            let got = CStr::from_ptr(buf.as_ptr()).to_str().unwrap();
            assert_eq!(n, onion.as_bytes().len());
            assert_eq!(
                got,
                onion.to_str().unwrap(),
                "a blocked clearnet relay fails over to the onion endpoint, untruncated"
            );

            // A buffer too small must refuse rather than hand back a truncated hostname.
            let mut small = [0i8; 16];
            assert_eq!(
                hop_relay_next(node, small.as_mut_ptr(), small.len()),
                0,
                "an undersized buffer yields nothing, never a partial URL"
            );

            hop_node_free(node);
        }
    }

    // ---- hps:// pub/sub through the C ABI (PLAT-005) ------------------------------------------
    //
    // These are the only exercise of the §32 surface from a C caller's position. The UniFFI tests in
    // lib.rs cover the same protocol through Rust types; what is proven HERE is the seam the wrappers
    // actually bind: u32 enum discriminants, 32-byte address pointers, sink callbacks, and the
    // accept-to-remove queue semantics.

    /// One publication captured from `hop_poll_hps_messages`, as (id, path, sender, body).
    type PolledHpsMessage = (Vec<u8>, String, Vec<u8>, Vec<u8>);

    struct HpsCollector {
        msgs: Vec<PolledHpsMessage>,
        accept: bool,
    }

    extern "C" fn hps_sink(
        ctx: *mut c_void,
        id: *const u8,
        path: *const c_char,
        sender: *const u8,
        body: *const u8,
        body_len: usize,
    ) -> CBool {
        unsafe {
            let c = &mut *(ctx as *mut HpsCollector);
            c.msgs.push((
                slice(id, 32).to_vec(),
                cstr(path).unwrap_or_default().to_string(),
                slice(sender, 32).to_vec(),
                slice(body, body_len).to_vec(),
            ));
            c.accept.into()
        }
    }

    unsafe fn poll_hps(node: *const HopNode, accept: bool) -> Vec<PolledHpsMessage> {
        let mut c = HpsCollector {
            msgs: Vec::new(),
            accept,
        };
        hop_poll_hps_messages(node, Some(hps_sink), &mut c as *mut _ as *mut c_void);
        c.msgs
    }

    struct InviteCollector {
        invites: Vec<(Vec<u8>, String, u32)>,
    }

    extern "C" fn invite_sink(ctx: *mut c_void, host: *const u8, path: *const c_char, kind: u32) {
        unsafe {
            let c = &mut *(ctx as *mut InviteCollector);
            c.invites.push((
                slice(host, 32).to_vec(),
                cstr(path).unwrap_or_default().to_string(),
                kind,
            ));
        }
    }

    unsafe fn poll_invites(node: *const HopNode) -> Vec<(Vec<u8>, String, u32)> {
        let mut c = InviteCollector {
            invites: Vec::new(),
        };
        hop_poll_hps_invites(node, Some(invite_sink), &mut c as *mut _ as *mut c_void);
        c.invites
    }

    struct AddrCollector {
        addrs: Vec<Vec<u8>>,
    }
    extern "C" fn addr_sink(ctx: *mut c_void, addr: *const u8) {
        unsafe {
            let c = &mut *(ctx as *mut AddrCollector);
            c.addrs.push(slice(addr, 32).to_vec());
        }
    }

    struct TopicCollector {
        topics: Vec<(Vec<u8>, String, u32, bool, u32)>,
    }
    extern "C" fn topic_sink(
        ctx: *mut c_void,
        host: *const u8,
        path: *const c_char,
        kind: u32,
        hosting: bool,
        access: u32,
    ) {
        unsafe {
            let c = &mut *(ctx as *mut TopicCollector);
            c.topics.push((
                slice(host, 32).to_vec(),
                cstr(path).unwrap_or_default().to_string(),
                kind,
                hosting,
                access,
            ));
        }
    }

    struct BrowseCollector {
        found: Vec<(String, String, String, u32)>,
    }
    #[allow(clippy::too_many_arguments)]
    extern "C" fn browse_sink(
        ctx: *mut c_void,
        _host: *const u8,
        path: *const c_char,
        _kind: u32,
        title: *const c_char,
        summary: *const c_char,
        access: u32,
    ) {
        unsafe {
            let c = &mut *(ctx as *mut BrowseCollector);
            c.found.push((
                cstr(path).unwrap_or_default().to_string(),
                cstr(title).unwrap_or_default().to_string(),
                cstr(summary).unwrap_or_default().to_string(),
                access,
            ));
        }
    }

    /// Two ephemeral nodes on the SAME app secret. hps join proofs are keyed to the app fabric, so
    /// two nodes on different (or absent) app secrets can link and still never key each other.
    unsafe fn hps_pair(app: u8) -> (*const HopNode, *const HopNode) {
        let db = std::ffi::CString::new(":memory:").unwrap();
        let secret = [app; 32];
        let a = hop_node_open(db.as_ptr(), std::ptr::null(), 0, secret.as_ptr(), 32);
        let b = hop_node_open(db.as_ptr(), std::ptr::null(), 0, secret.as_ptr(), 32);
        assert!(!a.is_null() && !b.is_null(), "both nodes open");
        (a, b)
    }

    fn cs(s: &str) -> std::ffi::CString {
        std::ffi::CString::new(s).unwrap()
    }

    #[test]
    fn a_channel_hosted_on_one_node_reaches_a_subscriber_on_another() {
        // The whole point of PLAT-005, end to end through the C ABI only: host a channel, join it
        // from a second node, publish once, and have the subscriber receive AND accept it. Before
        // this surface existed no C-ABI caller could do any of the four.
        unsafe {
            let (a, b) = hps_pair(6);
            let (a_addr, _b_addr) = connect(a, b);
            let path = cs("room");

            // Host. A channel has no service pubkey, but registration still succeeded, which is
            // exactly the distinction the bool return exists to make.
            let mut pk = [0xFFu8; 32];
            let mut pk_len = usize::MAX;
            assert!(hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Channel as u32,
                HopHpsAccess::Open as u32,
                HopHpsVisibility::Private as u32,
                pk.as_mut_ptr(),
                pk.len(),
                &mut pk_len,
            ));
            assert_eq!(pk_len, 0, "a channel exposes no service key");
            pump(a, 11, b, 22);

            // Join: B asks A for the keys. Open access means A hands them over unprompted.
            let mut sub_id = [0u8; 32];
            assert!(hop_hps_subscribe(
                b,
                a_addr.as_ptr(),
                path.as_ptr(),
                sub_id.as_mut_ptr()
            ));
            assert_ne!(sub_id, [0u8; 32], "a real subscribe bundle id");
            pump(a, 11, b, 22);

            // Publish once. This is ONE flooded publication, not per-member fan-out.
            let body = b"hello room";
            let mut pub_id = [0u8; 32];
            assert!(hop_hps_publish(
                a,
                path.as_ptr(),
                body.as_ptr(),
                body.len(),
                pub_id.as_mut_ptr()
            ));
            pump(a, 11, b, 22);

            // The subscriber receives it, with the writer's address verified, and accepts it.
            let got = poll_hps(b, true);
            assert_eq!(got.len(), 1, "the subscriber received the publication");
            assert_eq!(got[0].1, "room");
            assert_eq!(got[0].2, a_addr.to_vec(), "sender is the verified writer");
            assert_eq!(got[0].3, body.to_vec());

            // Accepted, so it does not come back. That is the queue contract the poll model rests on.
            assert!(
                poll_hps(b, true).is_empty(),
                "an accepted publication is durably removed"
            );

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn an_unaccepted_publication_is_redelivered_until_accepted() {
        // Returning false from the sink must leave the row queued, and the standalone
        // hop_accept_hps_message must be able to clear it later. A host that crashes between poll
        // and persist has to see the message again, or a channel silently drops posts.
        unsafe {
            let (a, b) = hps_pair(7);
            let (a_addr, _) = connect(a, b);
            let path = cs("feed");
            assert!(hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Channel as u32,
                HopHpsAccess::Open as u32,
                HopHpsVisibility::Private as u32,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
            ));
            pump(a, 11, b, 22);
            assert!(hop_hps_subscribe(
                b,
                a_addr.as_ptr(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);
            let body = b"keep me";
            assert!(hop_hps_publish(
                a,
                path.as_ptr(),
                body.as_ptr(),
                body.len(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);

            // Refuse acceptance twice: the same publication comes back both times.
            let first = poll_hps(b, false);
            assert_eq!(first.len(), 1);
            let second = poll_hps(b, false);
            assert_eq!(second.len(), 1, "a refused publication is redelivered");
            assert_eq!(first[0].0, second[0].0, "same publication id");

            // Now accept it out of band, by id, the way a host that persisted asynchronously would.
            assert!(hop_accept_hps_message(b, first[0].0.as_ptr()));
            assert!(poll_hps(b, false).is_empty());
            // Accepting twice is a clean false, not a panic.
            assert!(!hop_accept_hps_message(b, first[0].0.as_ptr()));

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn request_to_join_needs_host_approval_before_a_publication_lands() {
        // The moderation path: pending lists the requester, approve seals the keys, and only THEN
        // does a publication decrypt. Proves hop_hps_pending's sink+count and hop_hps_approve.
        unsafe {
            let (a, b) = hps_pair(8);
            let (a_addr, b_addr) = connect(a, b);
            let path = cs("lobby");
            assert!(hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Channel as u32,
                HopHpsAccess::RequestToJoin as u32,
                HopHpsVisibility::Private as u32,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
            ));
            pump(a, 11, b, 22);
            assert!(hop_hps_subscribe(
                b,
                a_addr.as_ptr(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);

            // Queued, not keyed. The count and the sink must agree.
            let mut pending = AddrCollector { addrs: Vec::new() };
            let n = hop_hps_pending(
                a,
                path.as_ptr(),
                Some(addr_sink),
                &mut pending as *mut _ as *mut c_void,
            );
            assert_eq!(n, 1);
            assert_eq!(pending.addrs, vec![b_addr.to_vec()]);
            // A NULL sink still counts, which is what a caller that only wants a badge number does.
            assert_eq!(
                hop_hps_pending(a, path.as_ptr(), None, std::ptr::null_mut()),
                1
            );

            // Approve, then publish: now it lands.
            let mut keys_id = [0u8; 32];
            assert!(hop_hps_approve(
                a,
                path.as_ptr(),
                b_addr.as_ptr(),
                keys_id.as_mut_ptr()
            ));
            pump(a, 11, b, 22);
            let body = b"welcome";
            assert!(hop_hps_publish(
                a,
                path.as_ptr(),
                body.as_ptr(),
                body.len(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);
            let got = poll_hps(b, true);
            assert_eq!(got.len(), 1);
            assert_eq!(got[0].3, body.to_vec());

            // The host now sees the member, and reach is readable through the ABI.
            let mut members = AddrCollector { addrs: Vec::new() };
            let m = hop_hps_members(
                a,
                path.as_ptr(),
                Some(addr_sink),
                &mut members as *mut _ as *mut c_void,
            );
            assert_eq!(m, 1);
            assert_eq!(members.addrs, vec![b_addr.to_vec()]);
            let _ = hop_hps_reach(a, path.as_ptr());

            // Rekey with the member removed: revocation is a key rotation, not a delete.
            let mut ids = AddrCollector { addrs: Vec::new() };
            hop_hps_rekey(
                a,
                path.as_ptr(),
                std::ptr::null(),
                b_addr.as_ptr(),
                1,
                Some(addr_sink),
                &mut ids as *mut _ as *mut c_void,
            );

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn an_invite_reaches_the_destination_and_accepting_it_keys_them() {
        // Invite mode: the host invites, the member drains the invite through the sink, accepts, and
        // is then a keyed member. Proves hop_hps_invite / hop_poll_hps_invites / hop_hps_accept_invite.
        unsafe {
            let (a, b) = hps_pair(9);
            let (a_addr, b_addr) = connect(a, b);
            let path = cs("vip");
            assert!(hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Channel as u32,
                HopHpsAccess::Invite as u32,
                HopHpsVisibility::Discoverable as u32,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
            ));
            pump(a, 11, b, 22);
            pump(a, 11, b, 22);

            let mut invite_id = [0u8; 32];
            assert!(hop_hps_invite(
                a,
                path.as_ptr(),
                b_addr.as_ptr(),
                invite_id.as_mut_ptr()
            ));
            pump(a, 11, b, 22);

            let invites = poll_invites(b);
            assert_eq!(invites.len(), 1, "the destination received the invite");
            assert_eq!(invites[0].0, a_addr.to_vec());
            assert_eq!(invites[0].1, "vip");
            assert_eq!(invites[0].2, HopHpsKind::Channel as u32);
            // Drained: an invite is take-and-clear, not accept-to-remove.
            assert!(poll_invites(b).is_empty());

            assert!(hop_hps_accept_invite(
                b,
                a_addr.as_ptr(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);
            let mut members = AddrCollector { addrs: Vec::new() };
            hop_hps_members(
                a,
                path.as_ptr(),
                Some(addr_sink),
                &mut members as *mut _ as *mut c_void,
            );
            assert!(
                members.addrs.contains(&b_addr.to_vec()),
                "accepting an invite makes the destination a member"
            );

            // The member's own topic list now carries the followed topic, which is what an app
            // rebuilds its channel list from after a restart.
            let mut mine = TopicCollector { topics: Vec::new() };
            let count = hop_hps_my_topics(b, Some(topic_sink), &mut mine as *mut _ as *mut c_void);
            assert_eq!(count, mine.topics.len());
            assert!(mine.topics.iter().any(|t| t.1 == "vip" && !t.3));
            let hosted = TopicCollector { topics: Vec::new() };
            let mut hosted = hosted;
            hop_hps_my_topics(a, Some(topic_sink), &mut hosted as *mut _ as *mut c_void);
            assert!(
                hosted
                    .topics
                    .iter()
                    .any(|t| t.1 == "vip" && t.3 && t.4 == HopHpsAccess::Invite as u32),
                "the host's own list reports it hosting, with the access mode it registered"
            );

            // Declining a second invite is durable and leaves nothing to drain.
            assert!(hop_hps_invite(
                a,
                path.as_ptr(),
                b_addr.as_ptr(),
                std::ptr::null_mut()
            ));
            pump(a, 11, b, 22);
            assert!(hop_hps_decline_invite(b, a_addr.as_ptr(), path.as_ptr()));
            assert!(poll_invites(b).is_empty());

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn a_discoverable_topic_is_browsable_by_a_same_app_peer() {
        // Browse only ever surfaces same-app topics: the descriptor is encrypted to the app secret.
        // Prove the sink carries the descriptor fields, and that leave/reach do not fail on a hosted
        // topic (leaving one we host sends no bundle, which is a success with no id).
        unsafe {
            let (a, b) = hps_pair(10);
            let _ = connect(a, b);
            let path = cs("town-square");
            let mut pk_len = usize::MAX;
            let mut pk = [0u8; 32];
            assert!(hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Service as u32,
                HopHpsAccess::Open as u32,
                HopHpsVisibility::Discoverable as u32,
                pk.as_mut_ptr(),
                pk.len(),
                &mut pk_len,
            ));
            assert_eq!(pk_len, 32, "a service exposes its signing key");
            assert_ne!(pk, [0u8; 32]);
            pump(a, 11, b, 22);
            pump(a, 11, b, 22);

            let mut seen = BrowseCollector { found: Vec::new() };
            let n = hop_hps_browse(b, Some(browse_sink), &mut seen as *mut _ as *mut c_void);
            assert_eq!(n, seen.found.len());
            assert!(
                seen.found.iter().any(|t| t.0 == "town-square"),
                "a discoverable topic is browsable by a same-app peer, saw {:?}",
                seen.found
            );

            // Leaving a topic we host is a success with no bundle id.
            let mut has_id = true;
            assert!(hop_hps_leave(
                a,
                path.as_ptr(),
                std::ptr::null_mut(),
                &mut has_id
            ));
            assert!(!has_id, "leaving a hosted topic sends no leave bundle");

            hop_node_free(a);
            hop_node_free(b);
        }
    }

    #[test]
    fn an_out_of_range_enum_discriminant_is_refused_not_defaulted() {
        // core-ffi-05's sibling. hop_link_up can map a garbage role int onto Acceptor because both
        // roles are equally safe. An ACCESS MODE cannot: reading a garbage int as `Open` would hand a
        // topic's keys to anyone who asks. So a bad discriminant must FAIL the call.
        unsafe {
            let (a, _b) = hps_pair(11);
            let path = cs("nope");
            for (kind, access, vis) in [
                (
                    99,
                    HopHpsAccess::Open as u32,
                    HopHpsVisibility::Private as u32,
                ),
                (
                    HopHpsKind::Channel as u32,
                    99,
                    HopHpsVisibility::Private as u32,
                ),
                (HopHpsKind::Channel as u32, HopHpsAccess::Open as u32, 99),
            ] {
                assert!(
                    !hop_hps_register(
                        a,
                        path.as_ptr(),
                        kind,
                        access,
                        vis,
                        std::ptr::null_mut(),
                        0,
                        std::ptr::null_mut(),
                    ),
                    "an out-of-range discriminant refuses registration"
                );
            }
            // And nothing was registered, so a publish to that path fails.
            let body = b"x";
            assert!(!hop_hps_publish(
                a,
                path.as_ptr(),
                body.as_ptr(),
                body.len(),
                std::ptr::null_mut()
            ));

            // A pubkey buffer too small refuses rather than truncating the key.
            let service = cs("svc");
            let mut tiny = [0u8; 4];
            assert!(
                !hop_hps_register(
                    a,
                    service.as_ptr(),
                    HopHpsKind::Service as u32,
                    HopHpsAccess::Open as u32,
                    HopHpsVisibility::Private as u32,
                    tiny.as_mut_ptr(),
                    tiny.len(),
                    std::ptr::null_mut(),
                ),
                "an undersized pubkey buffer refuses, never truncates"
            );

            hop_node_free(a);
            hop_node_free(_b);
        }
    }

    #[test]
    fn every_hps_entry_point_is_null_safe() {
        // A host that failed a constructor, or passes a NULL address, must get a clean falsey answer
        // rather than UB. Mirrors `null_handles_are_safe_and_falsey` for the §32 surface.
        unsafe {
            let path = cs("x");
            let null = std::ptr::null();
            assert!(!hop_hps_register(
                null,
                path.as_ptr(),
                0,
                0,
                0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_subscribe(
                null,
                std::ptr::null(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_publish(
                null,
                path.as_ptr(),
                std::ptr::null(),
                0,
                std::ptr::null_mut()
            ));
            assert!(!hop_accept_hps_message(null, std::ptr::null()));
            assert!(!hop_hps_invite(
                null,
                path.as_ptr(),
                std::ptr::null(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_accept_invite(
                null,
                std::ptr::null(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_decline_invite(
                null,
                std::ptr::null(),
                path.as_ptr()
            ));
            assert!(!hop_hps_leave(
                null,
                path.as_ptr(),
                std::ptr::null_mut(),
                std::ptr::null_mut()
            ));
            assert_eq!(
                hop_hps_pending(null, path.as_ptr(), None, std::ptr::null_mut()),
                0
            );
            assert!(!hop_hps_approve(
                null,
                path.as_ptr(),
                std::ptr::null(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_deny(null, path.as_ptr(), std::ptr::null()));
            assert_eq!(
                hop_hps_rekey(
                    null,
                    path.as_ptr(),
                    std::ptr::null(),
                    std::ptr::null(),
                    0,
                    None,
                    std::ptr::null_mut()
                ),
                -1
            );
            assert_eq!(hop_hps_reach(null, path.as_ptr()), 0);
            assert_eq!(
                hop_hps_members(null, path.as_ptr(), None, std::ptr::null_mut()),
                0
            );
            assert_eq!(hop_hps_my_topics(null, None, std::ptr::null_mut()), 0);
            assert_eq!(hop_hps_browse(null, None, std::ptr::null_mut()), 0);
            // NULL sinks on a real node are a no-op, not a crash.
            let node = hop_node_new();
            hop_poll_hps_messages(node, None, std::ptr::null_mut());
            hop_poll_hps_invites(node, None, std::ptr::null_mut());
            // A NULL address argument on a real node is refused before any dereference.
            assert!(!hop_hps_subscribe(
                node,
                std::ptr::null(),
                path.as_ptr(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_invite(
                node,
                path.as_ptr(),
                std::ptr::null(),
                std::ptr::null_mut()
            ));
            assert!(!hop_hps_deny(node, path.as_ptr(), std::ptr::null()));
            // A remove count whose byte length would overflow is rejected before the pointer is read.
            assert_eq!(
                hop_hps_rekey(
                    node,
                    path.as_ptr(),
                    std::ptr::null(),
                    std::ptr::null(),
                    usize::MAX,
                    None,
                    std::ptr::null_mut()
                ),
                -1,
                "an overflowing remove_count is refused, never dereferenced"
            );
            hop_node_free(node);
        }
    }

    /// STORE-005 at the C seam: when durable persistence of the service record fails,
    /// `hop_hps_register` returns false and no advert ever reaches a peer.
    #[test]
    fn cabi_hps_register_store_failure_returns_false_and_publishes_no_advert() {
        unsafe {
            let (a, b) = hps_pair(25);
            let _ = connect(a, b);
            let a_node = node_ref(a).unwrap();
            a_node.inject_kv_failure("hps/svc/%").unwrap();
            let path = cs("failed-topic");
            let mut pk = [0u8; 32];
            let mut pk_len = 0usize;
            let ok = hop_hps_register(
                a,
                path.as_ptr(),
                HopHpsKind::Service as u32,
                HopHpsAccess::Open as u32,
                HopHpsVisibility::Discoverable as u32,
                pk.as_mut_ptr(),
                pk.len(),
                &mut pk_len,
            );
            assert!(
                !ok,
                "hop_hps_register must return false when durable persistence fails"
            );
            pump(a, 11, b, 22);
            pump(a, 11, b, 22);
            let mut seen = BrowseCollector { found: Vec::new() };
            let n = hop_hps_browse(b, Some(browse_sink), &mut seen as *mut _ as *mut c_void);
            assert_eq!(n, 0);
            assert!(
                !seen.found.iter().any(|t| t.0 == "failed-topic"),
                "no advert must be published"
            );
            hop_node_free(a);
            hop_node_free(b);
        }
    }
}
