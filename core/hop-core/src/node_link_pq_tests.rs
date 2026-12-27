use super::*;

fn node(enabled: bool) -> Node {
    let mut node = Node::new(Identity::generate());
    node.pq_link_enabled = enabled;
    node.set_time(1_000);
    node.publish_prekey().unwrap();
    node
}

fn transfer(from: &mut Node, to: &mut Node) -> usize {
    let packets = from.drain_outgoing();
    let count = packets.len();
    for (_, bytes) in packets {
        to.handle(BearerEvent::Data(1, bytes));
    }
    count
}

fn connect(a: &mut Node, b: &mut Node) {
    a.handle(BearerEvent::Connected(1, Role::Initiator));
    b.handle(BearerEvent::Connected(1, Role::Responder));
    for _ in 0..20 {
        let n = transfer(a, b) + transfer(b, a);
        if n == 0 {
            break;
        }
    }
}

#[test]
fn capable_peers_finish_before_ordinary_records_and_keep_queued_records() {
    let mut a = node(true);
    let mut b = node(true);
    a.handle(BearerEvent::Connected(1, Role::Initiator));
    b.handle(BearerEvent::Connected(1, Role::Responder));
    assert_eq!(transfer(&mut a, &mut b), 1);
    assert_eq!(transfer(&mut b, &mut a), 1);
    // The initiator emits the third handshake message and the KEM offer only.
    assert_eq!(a.outgoing.len(), 2);
    assert!(matches!(a.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_some()));
    assert_eq!(transfer(&mut a, &mut b), 2);
    assert_eq!(b.outgoing.len(), 1);
    assert_eq!(transfer(&mut b, &mut a), 1);
    assert_eq!(a.outgoing.len(), 1);
    let queued_id = [42; 32];
    a.send_record(
        1,
        &Wire::Have(crate::store::HaveSet {
            ids: vec![queued_id],
        }),
    );
    assert_eq!(a.outgoing.len(), 1);
    assert_eq!(transfer(&mut a, &mut b), 1);
    assert!(!b.outgoing.is_empty());
    // Repeated connection events must not restart the completed exchange.
    let queued = b.outgoing.len();
    b.handle(BearerEvent::Connected(1, Role::Responder));
    assert_eq!(b.outgoing.len(), queued);
    for _ in 0..20 {
        if transfer(&mut b, &mut a) + transfer(&mut a, &mut b) == 0 {
            break;
        }
    }
    assert!(matches!(a.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_none()));
    assert!(matches!(b.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_none()));
    assert!(
        matches!(b.links.get(&1), Some(LinkState::Up(est)) if est.peer_has.contains(&queued_id))
    );
    let body = b"queued after hybrid handshake".to_vec();
    a.send_message(b.address(), "text/plain".into(), body.clone(), false)
        .unwrap();
    for _ in 0..20 {
        if transfer(&mut a, &mut b) + transfer(&mut b, &mut a) == 0 {
            break;
        }
    }
    assert!(b.inbox_items().iter().any(|item| item.body == body));
}

#[test]
fn mixed_peers_link_in_both_roles_and_legacy_parser_ignores_capability() {
    #[derive(serde::Deserialize)]
    struct LegacyAuth {
        address: [u8; 32],
    }
    for upgraded_initiates in [true, false] {
        let mut a = node(upgraded_initiates);
        let mut b = node(!upgraded_initiates);
        let upgraded = if upgraded_initiates { &a } else { &b };
        let payload = upgraded.auth_payload();
        let legacy: LegacyAuth = postcard::from_bytes(&payload).unwrap();
        assert_eq!(legacy.address, upgraded.address());
        assert_eq!(payload.len(), 33);
        connect(&mut a, &mut b);
        assert!(matches!(a.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_none()));
        assert!(matches!(b.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_none()));
    }
}

#[test]
fn key_derivation_binds_each_input_and_direction() {
    let (first, second) = keys(&[1; 32], &[2; 32], &[3; 32], &[4; 32]);
    assert_ne!(*first, *second);
    for (hash, secret, offer, accept) in [
        ([9; 32], [2; 32], [3; 32], [4; 32]),
        ([1; 32], [9; 32], [3; 32], [4; 32]),
        ([1; 32], [2; 32], [9; 32], [4; 32]),
        ([1; 32], [2; 32], [3; 32], [9; 32]),
    ] {
        let changed = keys(&hash, &secret, &offer, &accept);
        assert_ne!(*first, *changed.0);
        assert_ne!(*second, *changed.1);
    }
}

#[test]
fn stalled_upgrade_is_torn_down() {
    let mut a = node(true);
    let mut b = node(true);
    a.handle(BearerEvent::Connected(1, Role::Initiator));
    b.handle(BearerEvent::Connected(1, Role::Responder));
    transfer(&mut a, &mut b);
    transfer(&mut b, &mut a);
    assert!(matches!(a.links.get(&1), Some(LinkState::Up(est)) if est.pq.is_some()));
    a.tick(121_000);
    assert!(!a.is_link_up(1));
}
