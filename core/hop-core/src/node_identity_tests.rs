use super::*;

fn take_events(node: &mut Node) -> Vec<IdentityEvent> {
    let items = node.poll_identity_events().unwrap();
    for item in &items {
        assert!(node.accept_identity_event(&item.id).unwrap());
    }
    items.into_iter().map(|item| item.event).collect()
}

fn pump(nodes: &mut [Node; 3]) {
    for _ in 0..1000 {
        let mut packets = Vec::new();
        for (index, node) in nodes.iter_mut().enumerate() {
            packets.extend(
                node.drain_outgoing()
                    .into_iter()
                    .map(|(link, data)| (index, link, data)),
            );
        }
        if packets.is_empty() {
            break;
        }
        for (source, link, data) in packets {
            let dest = match (source, link) {
                (0, 1) => Some((1, 1)),
                (1, 1) => Some((0, 1)),
                (1, 2) => Some((2, 2)),
                (2, 2) => Some((1, 2)),
                _ => None,
            };
            if let Some((index, link)) = dest {
                nodes[index].handle(BearerEvent::Data(link, data));
            }
        }
    }
}

#[test]
fn relay_only_contacts_pin_and_survive_restart() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[0].pq_sessions_enabled = true;
    nodes[2].pq_sessions_enabled = true;
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let alice = nodes[0].address();
    let bob = nodes[2].address();
    nodes[0]
        .send_message(bob, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    nodes[2]
        .send_message(alice, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    pump(&mut nodes);
    let alice_pin = nodes[0]
        .identity_pin(&bob)
        .unwrap()
        .expect("Alice pins Bob");
    let bob_pin = nodes[2]
        .identity_pin(&alice)
        .unwrap()
        .expect("Bob pins Alice");
    assert!(alice_pin.mldsa_pk.is_some());
    assert!(bob_pin.mldsa_pk.is_some());
    let seed = nodes[0].identity.to_secret_bytes();
    let store = nodes[0].clone_store();
    let restored = Node::with_store(Identity::from_secret_bytes(&seed), store);
    assert_eq!(restored.identity_pin(&bob).unwrap(), Some(alice_pin));
}

#[test]
fn conflicting_card_leaves_pin_and_directory_unchanged() {
    let sender = Node::new(Identity::generate());
    let attacker = Identity::generate();
    let mut receiver = Node::new(Identity::generate());
    receiver
        .learn_contact_code(&sender.contact_code().unwrap())
        .unwrap();
    take_events(&mut receiver);
    let key = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let mut card = sender.make_identity_card(key.public_key()).unwrap();
    card.mldsa_pk = pq_identity::public_key(&attacker).unwrap().to_vec();
    let bytes = card_bytes(&card).unwrap();
    let sig = pq_identity::sign(&attacker, &bytes).unwrap();
    card.ed_sig = sender.identity.sign(&bytes).to_vec();
    card.mldsa_sig = sig.mldsa.to_vec();
    let prekey = Advert::publish(
        &sender.identity,
        AdvertKind::PreKey {
            spk_pub: sender.prekey.public,
            spk_sig: sender.prekey.sig.to_vec(),
            opks: sender.opk_batch.publics.clone(),
            opk_sig: sender.opk_batch.sig.to_vec(),
        },
        0,
        60_000,
        1,
    )
    .unwrap();
    let kem = Advert::publish(
        &sender.identity,
        AdvertKind::KemPreKey {
            ek: key.public_key().to_vec(),
        },
        0,
        60_000,
        2,
    )
    .unwrap();
    let before = receiver.identity_pin(&sender.address()).unwrap();
    let args = postcard::to_allocvec(&(prekey, Some(kem), card)).unwrap();
    assert!(!receiver.receive_private_prekey(sender.address(), "ask", &args));
    assert_eq!(receiver.identity_pin(&sender.address()).unwrap(), before);
    assert!(matches!(
        take_events(&mut receiver).as_slice(),
        [IdentityEvent::Conflict { .. }]
    ));
    assert!(receiver
        .directory
        .kem_prekey(&sender.address(), receiver.now_ms)
        .is_none());
    assert!(!receiver.knows_prekey(&sender.address()));
}

#[test]
fn scanned_code_is_durable_and_replacement_reports_move() {
    let sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    let code = sender.contact_code().unwrap();
    let parsed = ContactCode::decode(&code).unwrap();
    let first_address = parsed.address().unwrap();
    assert_eq!(
        receiver.learn_contact_code(&code).unwrap(),
        sender.address()
    );
    assert_eq!(
        receiver.routing_for_address(&first_address),
        Some(sender.address())
    );
    let first_events = receiver.poll_identity_events().unwrap();
    assert_eq!(receiver.poll_identity_events().unwrap(), first_events);
    let mut restarted = Node::with_store(
        Identity::from_secret_bytes(&receiver.identity.to_secret_bytes()),
        receiver.clone_store(),
    );
    assert_eq!(restarted.poll_identity_events().unwrap(), first_events);
    assert!(matches!(take_events(&mut restarted).as_slice(),
        [IdentityEvent::Moved { old_address, new_address, .. }]
        if *old_address == sender.address() && *new_address == first_address));
    assert!(restarted.poll_identity_events().unwrap().is_empty());
    receiver = restarted;
    let replacement = ContactCode {
        routing_key: sender.address(),
        commitment: [47; 32],
    };
    let second_address = replacement.address().unwrap();
    receiver.learn_contact_code(&replacement.encode()).unwrap();
    assert_eq!(receiver.routing_for_address(&first_address), None);
    assert_eq!(
        receiver.routing_for_address(&second_address),
        Some(sender.address())
    );
    assert!(matches!(take_events(&mut receiver).as_slice(),
        [IdentityEvent::Moved { old_address, new_address, .. }]
        if *old_address == first_address && *new_address == second_address));
    let restored = Node::with_store(
        Identity::from_secret_bytes(&receiver.identity.to_secret_bytes()),
        receiver.clone_store(),
    );
    assert_eq!(
        restored.routing_for_address(&second_address),
        Some(sender.address())
    );
}

#[test]
fn unsolicited_card_waits_for_accepted_conversation() {
    let sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    let key = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let card = sender.make_identity_card(key.public_key()).unwrap();
    receiver
        .check_identity_card(&sender.address(), &card, key.public_key())
        .unwrap();
    receiver.admit_identity_card(card, false).unwrap();
    assert!(receiver.identity_pin(&sender.address()).unwrap().is_none());
    receiver
        .store
        .apply_kv_batch(&[Node::<MemoryStore>::identity_acceptance_mutation(
            &sender.address(),
        )])
        .unwrap();
    receiver.pin_pending_after_acceptance(&sender.address());
    let pin = receiver.identity_pin(&sender.address()).unwrap().unwrap();
    assert_eq!(pin.source, IdentitySource::FirstSeen);
    assert!(pin.remote);
}

#[test]
fn full_event_queue_refuses_pin_without_losing_move() {
    let sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    for i in 0..MAX_IDENTITY_EVENTS {
        receiver
            .store
            .put_kv_critical(&format!("identity-event/test-{i}"), vec![1])
            .unwrap();
    }
    assert!(receiver
        .learn_contact_code(&sender.contact_code().unwrap())
        .is_err());
    assert!(receiver.identity_pin(&sender.address()).unwrap().is_none());
}

#[test]
fn remote_cap_preserves_user_initiated_pins() {
    let mut receiver = Node::new(Identity::generate());
    let sender = Node::new(Identity::generate());
    let seed_pin = IdentityPin {
        commit: [1; 32],
        source: IdentitySource::FirstSeen,
        mldsa_pk: None,
        ek_hash: None,
        made_ms: 0,
        expires_ms: 0,
        pinned_ms: 0,
        remote: true,
    };
    let value = postcard::to_allocvec(&seed_pin).unwrap();
    for i in 0..MAX_REMOTE_PINS {
        receiver
            .store
            .put_kv_critical(&format!("identity/test-{i}"), value.clone())
            .unwrap();
    }
    let key = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let card = sender.make_identity_card(key.public_key()).unwrap();
    assert!(receiver.admit_identity_card(card.clone(), true).is_err());
    assert!(receiver.identity_pin(&sender.address()).unwrap().is_none());
    receiver.note_identity_user_send(sender.address());
    receiver.admit_identity_card(card, true).unwrap();
    assert!(
        !receiver
            .identity_pin(&sender.address())
            .unwrap()
            .unwrap()
            .remote
    );
    assert_eq!(
        receiver.store.list_kv("identity/").len(),
        MAX_REMOTE_PINS + 1
    );
}

#[test]
fn invalid_persisted_pin_fails_closed() {
    let peer = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    let kem = crate::pq::KemPreKey::derive(&peer.identity, peer.prekey_epoch);
    let advert = Advert::publish(
        &peer.identity,
        AdvertKind::KemPreKey {
            ek: kem.public_key().to_vec(),
        },
        0,
        60_000,
        1,
    )
    .unwrap();
    receiver.directory.ingest(advert, 0).unwrap();
    receiver
        .store
        .put_kv_critical(
            &Node::<MemoryStore>::identity_key(&peer.address()),
            vec![255],
        )
        .unwrap();
    assert!(receiver.identity_pin(&peer.address()).is_err());
    assert!(receiver.identity_kem(&peer.address()).is_none());
    assert!(receiver.peer_supports_pq(&peer.address()));
}

#[test]
fn pinned_kem_key_requires_matching_live_card() {
    let peer = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    let kem = crate::pq::KemPreKey::derive(&peer.identity, peer.prekey_epoch);
    let advert = Advert::publish(
        &peer.identity,
        AdvertKind::KemPreKey {
            ek: kem.public_key().to_vec(),
        },
        0,
        60_000,
        1,
    )
    .unwrap();
    assert!(receiver.directory.ingest(advert, 0).unwrap());
    assert!(receiver.identity_kem(&peer.address()).is_some());
    assert!(receiver.kem_key_for(&peer.address()).unwrap().is_some());
    receiver
        .learn_contact_code(&peer.contact_code().unwrap())
        .unwrap();
    assert!(receiver.identity_kem(&peer.address()).is_none());
    assert!(receiver.kem_key_for(&peer.address()).unwrap().is_none());
    let mut wrong = peer.make_identity_card(kem.public_key()).unwrap();
    wrong.ek_hash = [3; 32];
    receiver.persist_identity_card(&wrong, false).unwrap();
    assert!(receiver.identity_kem(&peer.address()).is_none());
    assert!(receiver.kem_key_for(&peer.address()).unwrap().is_none());
    let valid = peer.make_identity_card(kem.public_key()).unwrap();
    receiver.persist_identity_card(&valid, false).unwrap();
    assert!(receiver.identity_kem(&peer.address()).is_some());
    assert!(receiver.kem_key_for(&peer.address()).unwrap().is_some());
}
