//! Rustler NIF: binds the `hop` crate's public `HopNode` Rust API (the same object the C ABI wraps,
//! with its panic guards) into the BEAM. The ergonomics + pump loop + bearer live in Elixir
//! (lib/hop/endpoint.ex); this layer is a thin, one-to-one bridge. Bytes cross as Erlang binaries.
use hop::HopNode;
use rustler::{Binary, Env, NewBinary, NifResult, ResourceArc};
use std::sync::Arc;

struct NodeRes(Arc<HopNode>);

#[rustler::resource_impl]
impl rustler::Resource for NodeRes {}

fn mkbin<'a>(env: Env<'a>, data: &[u8]) -> Binary<'a> {
    let mut b = NewBinary::new(env, data.len());
    b.as_mut_slice().copy_from_slice(data);
    b.into()
}

#[rustler::nif]
fn open_ephemeral() -> ResourceArc<NodeRes> {
    ResourceArc::new(NodeRes(HopNode::new()))
}

#[rustler::nif]
fn open_with_secret(secret: Binary) -> ResourceArc<NodeRes> {
    ResourceArc::new(NodeRes(HopNode::with_secret(secret.as_slice().to_vec())))
}

#[rustler::nif]
fn open(
    db_path: String,
    secret: Option<Binary>,
    app_secret: Option<Binary>,
) -> ResourceArc<NodeRes> {
    let sec = secret.map(|s| s.as_slice().to_vec()).unwrap_or_default();
    let app_sec = app_secret
        .map(|s| s.as_slice().to_vec())
        .unwrap_or_default();
    ResourceArc::new(NodeRes(HopNode::open(db_path, sec, app_sec)))
}

#[rustler::nif]
fn open_persistent(
    db_path: String,
    secret: Option<Binary>,
    app_secret: Option<Binary>,
) -> ResourceArc<NodeRes> {
    let sec = secret.map(|s| s.as_slice().to_vec()).unwrap_or_default();
    let app_sec = app_secret
        .map(|s| s.as_slice().to_vec())
        .unwrap_or_default();
    ResourceArc::new(NodeRes(HopNode::open(db_path, sec, app_sec)))
}

#[rustler::nif]
fn open_keyed(
    db_path: String,
    secret: Option<Binary>,
    app_secret: Option<Binary>,
    key: Binary,
) -> NifResult<ResourceArc<NodeRes>> {
    let sec = secret.map(|s| s.as_slice().to_vec()).unwrap_or_default();
    let app_sec = app_secret
        .map(|s| s.as_slice().to_vec())
        .unwrap_or_default();
    let node = HopNode::open_keyed(db_path, sec, app_sec, key.as_slice().to_vec());
    if !key.as_slice().is_empty() && !node.is_encrypted() {
        return Err(rustler::Error::Term(Box::new("encryption_unavailable")));
    }
    Ok(ResourceArc::new(NodeRes(node)))
}

#[rustler::nif]
fn open_persistent_keyed(
    db_path: String,
    secret: Option<Binary>,
    app_secret: Option<Binary>,
    key: Binary,
) -> NifResult<ResourceArc<NodeRes>> {
    let sec = secret.map(|s| s.as_slice().to_vec()).unwrap_or_default();
    let app_sec = app_secret
        .map(|s| s.as_slice().to_vec())
        .unwrap_or_default();
    let node = HopNode::open_keyed(db_path, sec, app_sec, key.as_slice().to_vec());
    if !key.as_slice().is_empty() && !node.is_encrypted() {
        return Err(rustler::Error::Term(Box::new("encryption_unavailable")));
    }
    Ok(ResourceArc::new(NodeRes(node)))
}

#[rustler::nif]
fn is_persistent(node: ResourceArc<NodeRes>) -> bool {
    node.0.is_persistent()
}

#[rustler::nif]
fn address<'a>(env: Env<'a>, node: ResourceArc<NodeRes>) -> Binary<'a> {
    mkbin(env, &node.0.address())
}

#[rustler::nif]
fn tick(node: ResourceArc<NodeRes>, now_ms: u64) {
    node.0.tick(now_ms);
}

#[rustler::nif]
fn connected(node: ResourceArc<NodeRes>, link: u64, initiator: bool) {
    node.0.connected(link, initiator);
}

#[rustler::nif]
fn disconnected(node: ResourceArc<NodeRes>, link: u64) {
    node.0.disconnected(link);
}

#[rustler::nif]
fn received(node: ResourceArc<NodeRes>, link: u64, data: Binary) {
    node.0.received(link, data.as_slice().to_vec());
}

#[rustler::nif]
fn drain_outgoing<'a>(env: Env<'a>, node: ResourceArc<NodeRes>) -> Vec<(u64, Binary<'a>)> {
    node.0
        .drain_outgoing()
        .into_iter()
        .map(|p| (p.link, mkbin(env, &p.bytes)))
        .collect()
}

#[rustler::nif]
fn subscribe(node: ResourceArc<NodeRes>, topic: String) {
    node.0.subscribe(topic);
}

#[rustler::nif]
fn publish_prekey(node: ResourceArc<NodeRes>) -> bool {
    node.0.publish_prekey().is_ok()
}

// Endpoint clustering (DESIGN.md §40): join a cluster and dedup applies transparently to the poll.
#[rustler::nif]
fn cluster_join_passphrase(node: ResourceArc<NodeRes>, passphrase: Binary) {
    node.0.cluster_join_passphrase(passphrase.as_slice());
}

#[rustler::nif]
fn cluster_members(node: ResourceArc<NodeRes>) -> u32 {
    node.0.cluster_members()
}

// Require at least `min_live_members` live cluster members visible before this replica processes a
// request using a TTL-based visibility threshold; this is not consensus or at-most-once.
#[rustler::nif]
fn cluster_quorum(node: ResourceArc<NodeRes>, min_live_members: u32) {
    node.0.cluster_quorum(min_live_members);
}

#[rustler::nif]
fn cluster_mark_done(node: ResourceArc<NodeRes>, from: Binary, request_id: Binary) {
    if let (Ok(f), Ok(r)) = (from.as_slice().try_into(), request_id.as_slice().try_into()) {
        node.0.cluster_mark_done(f, r);
    }
}

#[rustler::nif]
fn cluster_would_drop(node: ResourceArc<NodeRes>, from: Binary, request_id: Binary) -> bool {
    if let (Ok(f), Ok(r)) = (from.as_slice().try_into(), request_id.as_slice().try_into()) {
        node.0.cluster_would_drop(f, r)
    } else {
        false
    }
}

#[rustler::nif]
fn send_service_request<'a>(
    env: Env<'a>,
    node: ResourceArc<NodeRes>,
    dst: Binary,
    service: String,
    method: String,
    args: Binary,
) -> NifResult<Binary<'a>> {
    match node.0.send_service_request(
        dst.as_slice().to_vec(),
        service,
        method,
        args.as_slice().to_vec(),
    ) {
        Ok(id) => Ok(mkbin(env, &id)),
        Err(e) => Err(rustler::Error::Term(Box::new(format!("{e:?}")))),
    }
}

#[rustler::nif]
fn send_service_response(
    node: ResourceArc<NodeRes>,
    to: Binary,
    for_request_id: Binary,
    status: u16,
    body: Binary,
) -> bool {
    node.0
        .send_service_response(
            to.as_slice().to_vec(),
            for_request_id.as_slice().to_vec(),
            status,
            body.as_slice().to_vec(),
        )
        .is_ok()
}

#[rustler::nif]
fn take_service_requests<'a>(
    env: Env<'a>,
    node: ResourceArc<NodeRes>,
) -> Vec<(Binary<'a>, Binary<'a>, String, String, Binary<'a>)> {
    node.0
        .take_service_requests()
        .into_iter()
        .map(|r| {
            (
                mkbin(env, &r.from),
                mkbin(env, &r.request_id),
                r.service,
                r.method,
                mkbin(env, &r.args),
            )
        })
        .collect()
}

#[rustler::nif]
fn take_service_responses<'a>(
    env: Env<'a>,
    node: ResourceArc<NodeRes>,
) -> Vec<(Binary<'a>, Binary<'a>, u16, Binary<'a>)> {
    node.0
        .take_service_responses()
        .into_iter()
        .map(|r| {
            (
                mkbin(env, &r.from),
                mkbin(env, &r.for_request_id),
                r.status,
                mkbin(env, &r.body),
            )
        })
        .collect()
}

#[rustler::nif]
fn accept_service_response(node: ResourceArc<NodeRes>, for_request_id: Binary) -> bool {
    let Some(response_id) = node
        .0
        .take_service_responses()
        .into_iter()
        .find(|response| response.for_request_id == for_request_id.as_slice())
        .map(|response| response.id)
    else {
        return false;
    };
    node.0.accept_service_response(response_id).unwrap_or(false)
}

#[rustler::nif]
fn accept_service_request(node: ResourceArc<NodeRes>, request_id: Binary) -> bool {
    node.0
        .accept_service_request(request_id.as_slice().to_vec())
        .unwrap_or(false)
}

#[rustler::nif]
fn reject_service_request(node: ResourceArc<NodeRes>, request_id: Binary) -> bool {
    node.0
        .reject_service_request(request_id.as_slice().to_vec())
        .unwrap_or(false)
}

#[rustler::nif]
fn is_encrypted(node: ResourceArc<NodeRes>) -> bool {
    node.0.is_encrypted()
}

#[rustler::nif]
fn to_b58(addr: Binary) -> String {
    hop::address_base58(addr.as_slice().to_vec())
}

#[rustler::nif]
fn from_b58<'a>(env: Env<'a>, text: String) -> Binary<'a> {
    mkbin(env, &hop::address_from_base58(text))
}

#[rustler::nif]
fn sign_reach_record<'a>(
    env: Env<'a>,
    node: ResourceArc<NodeRes>,
    endpoint: String,
    ttl_secs: u32,
) -> Binary<'a> {
    mkbin(env, &node.0.sign_reach_record(endpoint, ttl_secs))
}

#[rustler::nif]
fn legacy_address<'a>(env: Env<'a>, node: ResourceArc<NodeRes>) -> Binary<'a> {
    mkbin(env, &node.0.legacy_address())
}

#[rustler::nif]
fn contact_code(node: ResourceArc<NodeRes>) -> String {
    node.0.contact_code().unwrap_or_default()
}

#[rustler::nif]
fn learn_contact_code<'a>(env: Env<'a>, node: ResourceArc<NodeRes>, code: String) -> Binary<'a> {
    mkbin(env, &node.0.learn_contact_code(code).unwrap_or_default())
}

#[rustler::nif]
fn sign_tls_reach_record<'a>(
    env: Env<'a>,
    node: ResourceArc<NodeRes>,
    endpoint: String,
    ttl_secs: u32,
) -> Binary<'a> {
    extern "C" fn sink(ctx: *mut std::ffi::c_void, bytes: *const u8, len: usize) {
        unsafe { *ctx.cast::<Vec<u8>>() = std::slice::from_raw_parts(bytes, len).to_vec() };
    }
    let Ok(endpoint) = std::ffi::CString::new(endpoint) else { return mkbin(env, &[]) };
    let mut result = Vec::new();
    unsafe {
        hop::cabi::hop_sign_tls_reach_record(
            Arc::as_ptr(&node.0), endpoint.as_ptr(), ttl_secs, Some(sink),
            (&mut result as *mut Vec<u8>).cast(),
        );
    }
    mkbin(env, &result)
}

#[rustler::nif]
fn tls_reach_contact_code(bytes: Binary, address: Binary, now_secs: u64) -> Option<String> {
    if address.len() != 32 { return None; }
    let bytes = bytes.as_slice();
    let address = address.as_slice();
    unsafe {
        let size = hop::cabi::hop_tls_reach_contact_code(
            bytes.as_ptr(), bytes.len(), address.as_ptr(), now_secs, std::ptr::null_mut(), 0,
        );
        if size == 0 { return None; }
        let mut out = vec![0u8; size];
        if hop::cabi::hop_tls_reach_contact_code(
            bytes.as_ptr(), bytes.len(), address.as_ptr(), now_secs, out.as_mut_ptr().cast(), size,
        ) != size { return None; }
        String::from_utf8(out[..size - 1].to_vec()).ok()
    }
}

// Returns {valid, address, endpoint, issued_at, ttl_secs}. valid=false => the record is bad/expired.
#[rustler::nif]
fn verify_reach_record<'a>(
    env: Env<'a>,
    bytes: Binary,
    now_secs: u64,
) -> (bool, Binary<'a>, String, u64, u32) {
    let info = hop::verify_reach_record(bytes.as_slice().to_vec(), now_secs);
    (
        info.valid,
        mkbin(env, &info.address),
        info.endpoint,
        info.issued_at,
        info.ttl_secs,
    )
}

rustler::init!("Elixir.Hop.Native");
