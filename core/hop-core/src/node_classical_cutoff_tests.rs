use super::*;

/// Messages and calls share one queued row, so whichever writes last must use the same format.
#[test]
fn a_queued_call_survives_a_chat_queued_after_it() {
    let seed = Identity::generate().to_secret_bytes();
    let mut sender = Node::from_identity_secret(&seed);
    let receiver = Node::new(Identity::generate());
    sender.tick(1000);
    let call = sender
        .send_service_request(receiver.address(), "echo".into(), "call".into(), vec![])
        .unwrap();
    let chat = sender
        .send_message(
            receiver.address(),
            "text/plain".into(),
            b"hi".to_vec(),
            true,
        )
        .unwrap();
    let store = sender.clone_store();
    sender = Node::with_store(Identity::from_secret_bytes(&seed), store);
    let queued: Vec<_> = sender
        .pending_content
        .iter()
        .map(|pc| {
            (
                pc.display_id,
                matches!(pc.kind, PendingContentKind::Message),
            )
        })
        .collect();
    assert_eq!(queued, vec![(call, false), (chat, true)]);
}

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

/// Run the bearers dry and return what `node` can show, accepting all of it.
fn exchange(a: &mut Node, b: &mut Node) {
    crate::node::tests::pump_pair(a, 1, b, 1);
}

fn shown(node: &mut Node) -> Vec<Vec<u8>> {
    let mut bodies = Vec::new();
    for bundle in node.take_inbox() {
        if let Ok(Some(message)) = node.read_message(&bundle) {
            bodies.push(message.body);
        }
        node.accept_inbox(&bundle.id()).unwrap();
    }
    bodies
}

#[test]
fn a_chat_started_before_the_cutoff_keeps_working_both_ways() {
    let bob_seed = Identity::generate().to_secret_bytes();
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::from_identity_secret(&bob_seed);
    // Both run a build from before ML-KEM.
    for node in [&mut alice, &mut bob] {
        node.predates_cutoff = true;
        node.pq_sessions_enabled = false;
        node.tick(1000);
    }
    alice.handle(BearerEvent::Connected(1, Role::Initiator));
    bob.handle(BearerEvent::Connected(1, Role::Responder));
    exchange(&mut alice, &mut bob);
    alice.publish_prekey().unwrap();
    bob.publish_prekey().unwrap();
    exchange(&mut alice, &mut bob);
    let (a, b) = (alice.address(), bob.address());
    alice
        .send_message_traced(b, "t".into(), b"hello".to_vec(), false)
        .unwrap();
    exchange(&mut alice, &mut bob);
    assert_eq!(shown(&mut bob), vec![b"hello".to_vec()]);
    bob.send_message(a, "t".into(), b"hi".to_vec(), false)
        .unwrap();
    exchange(&mut alice, &mut bob);
    assert_eq!(shown(&mut alice), vec![b"hi".to_vec()]);

    // Bob updates; Alice does not.
    let store = bob.clone_store();
    let mut bob = Node::with_store(Identity::from_secret_bytes(&bob_seed), store);
    bob.tick(2000);
    alice.handle(BearerEvent::Disconnected(1));
    alice.handle(BearerEvent::Connected(1, Role::Initiator));
    bob.handle(BearerEvent::Connected(1, Role::Responder));
    exchange(&mut alice, &mut bob);
    bob.publish_prekey().unwrap();
    exchange(&mut alice, &mut bob);
    for (round, private) in [false, true].into_iter().enumerate() {
        let out = format!("from bob {round}").into_bytes();
        let back = format!("from alice {round}").into_bytes();
        let send = |node: &mut Node, to, body: Vec<u8>| {
            if private {
                node.send_message(to, "t".into(), body, false).unwrap();
            } else {
                node.send_message_traced(to, "t".into(), body, false)
                    .unwrap();
            }
        };
        send(&mut bob, a, out.clone());
        exchange(&mut alice, &mut bob);
        assert_eq!(shown(&mut alice), vec![out]);
        send(&mut alice, b, back.clone());
        exchange(&mut alice, &mut bob);
        assert_eq!(shown(&mut bob), vec![back]);
    }

    // A stranger on the old build cannot start one with the updated app, which is told why.
    let mut mallory = Node::new(Identity::generate());
    mallory.predates_cutoff = true;
    mallory.pq_sessions_enabled = false;
    mallory.tick(2000);
    mallory.handle(BearerEvent::Connected(2, Role::Initiator));
    bob.handle(BearerEvent::Connected(2, Role::Responder));
    crate::node::tests::pump_pair(&mut mallory, 2, &mut bob, 2);
    mallory
        .send_message_traced(b, "t".into(), b"new".to_vec(), false)
        .unwrap();
    crate::node::tests::pump_pair(&mut mallory, 2, &mut bob, 2);
    assert!(shown(&mut bob).is_empty());
    let stranger = mallory.address();
    assert!(bob
        .poll_identity_events()
        .unwrap()
        .iter()
        .any(|item| matches!(
            item.event,
            identity::IdentityEvent::OutdatedPeer { routing_key } if routing_key == stranger
        )));
}

#[test]
fn a_channel_joined_before_any_link_gets_its_key_once_adverts_arrive() {
    let app = crate::app::AppKeys::from_secret([4u8; 32]);
    let node = || {
        let mut n = Node::with_store_app(Identity::generate(), MemoryStore::new(), app.clone());
        n.tick(1000);
        n.publish_prekey().unwrap();
        n
    };
    let (mut host, mut relay, mut member) = (node(), node(), node());
    host.register_service(
        "ch",
        hps::ServiceKind::Channel,
        hps::AccessMode::Open,
        hps::Visibility::Private,
    )
    .unwrap();
    member.hps_subscribe(host.address(), "ch").unwrap();
    // The member meets the relay, which later meets the host: they are never linked directly.
    member.handle(BearerEvent::Connected(1, Role::Initiator));
    relay.handle(BearerEvent::Connected(1, Role::Responder));
    relay.handle(BearerEvent::Connected(2, Role::Initiator));
    host.handle(BearerEvent::Connected(2, Role::Responder));
    let mut now = 1000;
    for _ in 0..60 {
        now += 1000;
        for n in [&mut host, &mut relay, &mut member] {
            n.tick(now);
        }
        loop {
            let mut moved = false;
            for (link, bytes) in member.drain_outgoing() {
                moved = true;
                relay.handle(BearerEvent::Data(link, bytes));
            }
            for (link, bytes) in relay.drain_outgoing() {
                moved = true;
                let to = if link == 1 { &mut member } else { &mut host };
                to.handle(BearerEvent::Data(link, bytes));
            }
            for (link, bytes) in host.drain_outgoing() {
                moved = true;
                relay.handle(BearerEvent::Data(link, bytes));
            }
            if !moved {
                break;
            }
        }
    }
    // The member pinned the host from its answer; the host, which pinned nobody, signed the key
    // grant all the same, so it was accepted.
    assert!(member.identity_pin(&host.address()).unwrap().is_some());
    member.hps_publish("ch", b"hello").unwrap();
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
