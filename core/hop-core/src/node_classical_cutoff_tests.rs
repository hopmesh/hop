use super::*;

#[test]
fn deferred_service_request_survives_restart_and_correlates_reply() {
    let seed = Identity::generate().to_secret_bytes();
    let mut sender = Node::from_identity_secret(&seed);
    let mut receiver = Node::new(Identity::generate());
    sender.tick(1000);
    receiver.tick(1000);
    let handle = sender
        .send_service_request(
            receiver.address(),
            "echo".into(),
            "call".into(),
            b"hello".to_vec(),
        )
        .unwrap();
    assert_eq!(sender.pending_content.len(), 1);
    let store = sender.clone_store();
    sender = Node::with_store(Identity::from_secret_bytes(&seed), store);
    sender.tick(1000);
    assert_eq!(sender.pending_content[0].display_id, handle);
    let receiver_key = crate::pq::KemPreKey::derive(&receiver.identity, receiver.prekey_epoch);
    let sender_key = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let receiver_advert = Advert::publish(
        &receiver.identity,
        AdvertKind::KemPreKey {
            ek: receiver_key.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    let sender_advert = Advert::publish(
        &sender.identity,
        AdvertKind::KemPreKey {
            ek: sender_key.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    sender.directory.ingest(receiver_advert, 1000).unwrap();
    receiver.directory.ingest(sender_advert, 1000).unwrap();
    sender.flush_pending_content();
    assert!(sender.pending_content.is_empty());
    let real = *sender
        .tx_alias
        .iter()
        .find(|(_, display)| **display == handle)
        .unwrap()
        .0;
    let request = sender.store.get(&real).unwrap();
    let store = sender.clone_store();
    sender = Node::with_store(Identity::from_secret_bytes(&seed), store);
    sender.tick(1000);
    assert_eq!(sender.display_id(&real), handle);
    receiver.process_bundle(LOCAL_LINK, request);
    let requests = receiver.take_service_requests();
    assert_eq!(requests.len(), 1);
    let reply_id = receiver
        .send_service_response(sender.address(), real, 200, b"ok".to_vec())
        .unwrap();
    let reply = receiver.store.get(&reply_id).unwrap();
    sender.process_bundle(LOCAL_LINK, reply);
    let responses = sender.take_service_responses();
    assert_eq!(responses.len(), 1);
    assert_eq!(responses[0].for_id, handle);
    assert_eq!(responses[0].body, b"ok");
}

#[test]
fn deferred_call_expiry_is_reported_with_handle() {
    let mut sender = Node::new(Identity::generate());
    sender.tick(1000);
    let peer = Identity::generate().address();
    let handle = sender
        .send_service_request(peer, "echo".into(), "call".into(), vec![])
        .unwrap();
    sender.tick(1000 + BundleOpts::default().lifetime_ms as u64);
    assert!(sender.pending_content.is_empty());
    assert!(sender.poll_identity_events().unwrap().iter().any(|item| matches!(item.event, identity::IdentityEvent::RequestExpired { routing_key, id } if routing_key == peer && id == handle)));
}

#[test]
fn new_classical_service_call_is_refused() {
    let sender = Identity::generate();
    let mut receiver = Node::new(Identity::generate());
    receiver.tick(1000);
    let request = Payload::ServiceRequest {
        service: "echo".into(),
        method: "call".into(),
        args: vec![],
    };
    let bundle = Bundle::create(
        &sender,
        Destination::Device(receiver.address()),
        &receiver.address(),
        &request,
        BundleOpts {
            created_at: 1000,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(!receiver.process_bundle(LOCAL_LINK, bundle));
    assert!(receiver.take_service_requests().is_empty());
    assert!(receiver.poll_identity_events().unwrap().iter().any(|item|
        matches!(item.event, identity::IdentityEvent::OutdatedPeer { routing_key } if routing_key == sender.address())));
}

#[test]
fn legacy_pending_content_is_readable() {
    let old = vec![LegacyPendingContent {
        display_id: [1; 32],
        dst: [2; 32],
        content_type: "text/plain".into(),
        body: vec![3],
        request_ack: true,
        private: false,
    }];
    let bytes = postcard::to_allocvec(&old).unwrap();
    let decoded = Node::<MemoryStore>::decode_pending_content(&bytes).unwrap();
    assert_eq!(decoded[0].display_id, [1; 32]);
    assert!(matches!(decoded[0].kind, PendingContentKind::Message));
}
