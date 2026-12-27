use super::{EndpointSource, RelayPool, BACKOFF_BASE_MS, MAX_POOL_ENDPOINTS};
use crate::{crypto::Identity, node::Node};

#[test]
fn relay_api_prefers_configured_until_backoff_and_after_recovery() {
    let mut node = Node::new(Identity::generate());
    let configured = "wss://configured";
    let bundled = "wss://bundled";
    assert!(node.relay_add(configured, true));
    assert!(node.relay_add(bundled, false));
    for _ in 0..50 {
        node.relay_report(bundled, true);
    }
    assert_eq!(node.relay_next().as_deref(), Some(configured));
    node.relay_report(configured, false);
    assert_eq!(node.relay_next().as_deref(), Some(configured));
    node.relay_report(configured, false);
    assert_eq!(node.relay_next().as_deref(), Some(bundled));
    node.tick(BACKOFF_BASE_MS);
    assert_eq!(node.relay_next().as_deref(), Some(configured));
}

#[test]
fn discovered_relay_cannot_outrank_or_evict_failing_configured_relay() {
    let mut pool = RelayPool::new();
    let configured = "wss://configured";
    assert!(pool.add(configured, None, EndpointSource::Configured));
    assert!(pool.add("wss://stranger", None, EndpointSource::Discovered));
    for _ in 0..50 {
        pool.record_success("wss://stranger", 0);
    }
    assert_eq!(pool.next_dial(0).unwrap().url, configured);
    pool.record_failure(configured, 0);
    assert_eq!(pool.next_dial(0).unwrap().url, configured);
    for i in 0..MAX_POOL_ENDPOINTS {
        pool.add(
            format!("wss://discovered{i}"),
            None,
            EndpointSource::Discovered,
        );
    }
    assert_eq!(pool.len(), MAX_POOL_ENDPOINTS);
    assert!(pool
        .endpoints()
        .iter()
        .any(|endpoint| endpoint.url == configured));
    pool.record_failure(configured, 0);
    assert_eq!(pool.next_dial(0).unwrap().url, "wss://stranger");
    assert_eq!(pool.next_dial(BACKOFF_BASE_MS).unwrap().url, configured);
}
