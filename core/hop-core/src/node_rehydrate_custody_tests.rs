use super::*;

fn store_foreign_bundles(store: &mut MemoryStore, count: usize, opts: BundleOpts) -> Vec<BundleId> {
    let sender = Identity::generate();
    let recipient = Identity::generate();
    let mut ids = Vec::new();
    for i in 0..count {
        let bundle = Bundle::create(
            &sender,
            Destination::Device(recipient.address()),
            &recipient.address(),
            &Payload::ServiceRequest {
                service: "restart".into(),
                method: "send".into(),
                args: i.to_le_bytes().to_vec(),
            },
            opts,
        )
        .unwrap();
        ids.push(bundle.id());
        assert!(store.put(bundle, 0));
    }
    ids
}

fn stored_foreign_bundles(count: usize) -> MemoryStore {
    let mut store = MemoryStore::new();
    store_foreign_bundles(&mut store, count, BundleOpts::default());
    store
}

/// A store can come back holding bundles whose life ended while the node was down. They leave
/// at the first tick anyway, so they must not count against the window first: here they would
/// push out 72 live bundles of lower priority.
#[test]
fn bundles_whose_life_has_ended_do_not_push_live_ones_out() {
    let mut store = MemoryStore::new();
    let ended = store_foreign_bundles(
        &mut store,
        100,
        BundleOpts {
            lifetime_ms: 1_000,
            ..BundleOpts::default()
        },
    );
    let live = store_foreign_bundles(
        &mut store,
        100,
        BundleOpts {
            priority: 0,
            ..BundleOpts::default()
        },
    );
    let mut node = Node::with_store(Identity::generate(), store);
    assert_eq!(node.relay_order.len(), 200);
    node.tick(2_000);
    assert!(ended.iter().all(|id| !node.store.contains(id)));
    assert!(live.iter().all(|id| node.store.contains(id)));
    assert_eq!(node.relay_order.len(), 100);
}

#[test]
fn configured_window_preserves_reopened_custody() {
    let store = stored_foreign_bundles(300);
    let mut node = Node::with_store(Identity::generate(), store);
    node.set_max_relayed(8192);
    assert_eq!(node.store.have().ids.len(), 300);
    assert_eq!(node.relay_order.len(), 300);
    node.tick(1);
    assert_eq!(node.store.have().ids.len(), 300);
    assert_eq!(node.relay_order.len(), 300);
}

#[test]
fn default_window_is_applied_on_first_tick() {
    let mut node = Node::with_store(Identity::generate(), stored_foreign_bundles(300));
    assert_eq!(node.store.have().ids.len(), 300);
    assert_eq!(node.relay_order.len(), 300);
    node.tick(1);
    assert_eq!(node.relay_order.len(), DEFAULT_MAX_RELAYED);
    assert_eq!(node.store.have().ids.len(), DEFAULT_MAX_RELAYED);
}

#[test]
fn smaller_window_is_applied_immediately_and_survives_tick() {
    let mut node = Node::with_store(Identity::generate(), stored_foreign_bundles(300));
    node.set_max_relayed(50);
    assert_eq!(node.relay_order.len(), 50);
    let retained = node.relay_order.clone();
    node.tick(1);
    assert_eq!(node.relay_order.len(), 50);
    assert!(retained.iter().all(|id| node.store.contains(id)));
}

/// Taking custody of one more bundle applies the window in force, as it always has. So a host
/// that wants a larger window has to set it before its node carries anything, which `hop-relayd`
/// does on the line after it opens the node.
#[test]
fn a_bundle_taken_before_the_first_tick_applies_the_window_in_force() {
    let mut node = Node::with_store(Identity::generate(), stored_foreign_bundles(300));
    let incoming = stored_foreign_bundles(1);
    let id = incoming.have().ids[0];
    // It comes from another sender than the 300, so it is the 300 that give way to it.
    assert_eq!(node.ingest(incoming.get(&id).unwrap()), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert_eq!(node.relay_order.len(), DEFAULT_MAX_RELAYED);
    assert_eq!(node.store.have().ids.len(), DEFAULT_MAX_RELAYED);
    node.tick(1);
    assert!(node.store.contains(&id));
    assert_eq!(node.relay_order.len(), DEFAULT_MAX_RELAYED);
    assert_eq!(node.store.have().ids.len(), DEFAULT_MAX_RELAYED);
}
