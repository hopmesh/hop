use super::*;

fn service_post(host: &Node, path: &str, body: &[u8], pq_signature: Option<bool>) -> Bundle {
    let config = host.services.get(path).unwrap();
    let seed = config.signing_seed.unwrap();
    let tag = host.app.topic_tag(path);
    let (nonce, ciphertext) = crate::hps::seal_content(&config.content_key, body);
    let ed_sig = crate::hps::sign_publish(
        &seed,
        &host.app.id,
        &host.address(),
        &tag,
        config.epoch,
        &nonce,
        &ciphertext,
    );
    let payload = Payload::HpsPublish {
        topic_tag: tag,
        epoch: config.epoch,
        nonce: nonce.to_vec(),
        ciphertext: ciphertext.clone(),
        sig: ed_sig.to_vec(),
    };
    let mut plaintext = postcard::to_allocvec(&payload).unwrap();
    if let Some(valid) = pq_signature {
        let derived = blake3::derive_key("hop service identity v1", &seed);
        let signing_identity = Identity::from_secret_bytes(&derived);
        let message = crate::hps::publish_msg(
            &host.app.id,
            &host.address(),
            &tag,
            config.epoch,
            &nonce,
            &ciphertext,
        );
        let mut signature = pq_identity::sign(&signing_identity, &message)
            .unwrap()
            .mldsa
            .to_vec();
        if !valid {
            signature[0] ^= 1;
        }
        plaintext.extend_from_slice(&postcard::to_allocvec(&Some(signature)).unwrap());
    }
    let broadcast = crate::hps::broadcast_identity();
    let sealed = crypto::seal(&broadcast.address(), &plaintext).unwrap();
    Bundle::create_sealed(
        &host.identity,
        Destination::Broadcast,
        sealed,
        BundleOpts {
            app: host.app.id,
            created_at: host.now_ms,
            ..Default::default()
        },
    )
    .unwrap()
}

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
fn scanned_peers_upgrade_sessions_through_relay() {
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
    let alice = nodes[0].address();
    let bob = nodes[2].address();
    let alice_code = nodes[0].contact_code().unwrap();
    let bob_code = nodes[2].contact_code().unwrap();
    nodes[0].learn_contact_code(&bob_code).unwrap();
    nodes[2].learn_contact_code(&alice_code).unwrap();
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    nodes[0]
        .send_message(bob, "text/plain".into(), b"hello bob".to_vec(), true)
        .unwrap();
    nodes[2]
        .send_message(alice, "text/plain".into(), b"hello alice".to_vec(), true)
        .unwrap();
    for tick in 1..=20 {
        for node in &mut nodes {
            node.tick(1000 + tick * 1000);
        }
        pump(&mut nodes);
        if !nodes[0].inbox_items().is_empty() && !nodes[2].inbox_items().is_empty() {
            break;
        }
    }
    assert_eq!(nodes[0].inbox_items().len(), 1);
    assert_eq!(nodes[2].inbox_items().len(), 1);
    assert!(nodes[0].session_is_proven(&bob));
    assert!(nodes[2].session_is_proven(&alice));
    let (source, destination, peer) = if nodes[0].envelope_send_key(&bob).is_some() {
        (0, 2, bob)
    } else {
        assert!(nodes[2].envelope_send_key(&alice).is_some());
        (2, 0, alice)
    };
    let request = Payload::ServiceRequest {
        service: "example".into(),
        method: "query".into(),
        args: vec![9; 64],
    };
    let opts = BundleOpts {
        created_at: nodes[source].now_ms,
        ..Default::default()
    };
    let bundle = nodes[source]
        .create_addressed(peer, &request, opts)
        .unwrap();
    assert!(nodes[destination].open_addressed_session(&bundle).is_some());
    let mut changed = bundle.clone();
    changed.inner.created_at += 1;
    assert!(nodes[destination]
        .open_addressed_session(&changed)
        .is_none());
    changed = bundle.clone();
    changed.inner.priority ^= 1;
    assert!(nodes[destination]
        .open_addressed_session(&changed)
        .is_none());
    changed = bundle.clone();
    changed.inner.app[0] ^= 1;
    assert!(nodes[destination]
        .open_addressed_session(&changed)
        .is_none());
    changed = bundle.clone();
    changed.inner.lifetime_ms += 1;
    assert!(nodes[destination]
        .open_addressed_session(&changed)
        .is_none());
    changed = bundle;
    changed.inner.flags.request_ack = !changed.inner.flags.request_ack;
    assert!(nodes[destination]
        .open_addressed_session(&changed)
        .is_none());
    let service_key = nodes[0]
        .register_service(
            "news",
            crate::hps::ServiceKind::Service,
            crate::hps::AccessMode::Open,
            crate::hps::Visibility::Private,
        )
        .unwrap()
        .unwrap();
    nodes[2].hps_subscribe(alice, "news").unwrap();
    for tick in 21..=50 {
        for node in &mut nodes {
            node.tick(1000 + tick * 1000);
        }
        pump(&mut nodes);
        if nodes[2].subscriptions.contains_key("news") {
            break;
        }
    }
    assert!(nodes[2].subscriptions.contains_key("news"));
    let pinned_service_key = nodes[2]
        .hps_service_pq_public("news", &service_key)
        .unwrap()
        .unwrap();
    assert!(nodes[2]
        .hps_service_pq_mutations(
            "news",
            "news",
            Some(service_key),
            Some(vec![0; crate::pq_identity::MLDSA_PUBLIC_KEY_SIZE])
        )
        .is_err());
    let restored = Node::with_store(
        Identity::from_secret_bytes(&nodes[2].identity.to_secret_bytes()),
        nodes[2].clone_store(),
    );
    assert_eq!(
        restored
            .hps_service_pq_public("news", &service_key)
            .unwrap(),
        Some(pinned_service_key.clone())
    );
    let service_seed = nodes[0].services["news"].signing_seed.unwrap();
    let derived = blake3::derive_key("hop service identity v1", &service_seed);
    assert_eq!(
        pinned_service_key,
        pq_identity::public_key(&Identity::from_secret_bytes(&derived)).unwrap()
    );
    let normal = service_post(&nodes[0], "news", b"legacy", None);
    assert!(nodes[2].process_bundle(LOCAL_LINK, normal));
    let pq_valid = service_post(&nodes[0], "news", b"valid", Some(true));
    assert!(nodes[2].process_bundle(LOCAL_LINK, pq_valid));
    let bad = service_post(&nodes[0], "news", b"bad", Some(false));
    assert!(nodes[2].process_bundle(LOCAL_LINK, bad));
    let messages = nodes[2].take_hps_messages();
    assert_eq!(messages.len(), 2);
    assert!(messages.iter().any(|message| message.body == b"legacy"));
    assert!(messages.iter().any(|message| message.body == b"valid"));
}

#[test]
fn pq_session_upgrade_preserves_inflight_old_reply() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    let alice = nodes[0].address();
    let bob = nodes[2].address();
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    nodes[0].publish_prekey().unwrap();
    nodes[2].publish_prekey().unwrap();
    pump(&mut nodes);
    nodes[0].private_reach.last_ask.insert(bob, 1000);
    nodes[2].private_reach.last_ask.insert(alice, 1000);
    nodes[0]
        .send_message(bob, "text/plain".into(), b"old first".to_vec(), true)
        .unwrap();
    pump(&mut nodes);
    let old = nodes[2].inbox_items();
    assert_eq!(old.len(), 1);
    assert!(nodes[2].accept_inbox(&old[0].id).unwrap());
    pump(&mut nodes);
    assert!(nodes[0].current_session_is_pq(&bob));
    assert!(nodes[2].current_session_is_pq(&alice));
    assert!(nodes[0].identity_pin(&bob).unwrap().is_none());
    assert!(nodes[2].identity_pin(&alice).unwrap().is_none());
    nodes[2].handle(BearerEvent::Disconnected(2));
    nodes[1].handle(BearerEvent::Disconnected(2));
    let old_id = nodes[2]
        .send_message(alice, "text/plain".into(), b"in flight".to_vec(), true)
        .unwrap();
    let held = nodes[2].store.get(&old_id).expect("old session bundle");
    nodes[2].store.remove(&old_id);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let alice_code = nodes[0].contact_code().unwrap();
    let bob_code = nodes[2].contact_code().unwrap();
    nodes[0].learn_contact_code(&bob_code).unwrap();
    nodes[2].learn_contact_code(&alice_code).unwrap();
    nodes[0].private_reach.last_ask.remove(&bob);
    nodes[2].private_reach.last_ask.remove(&alice);
    nodes[0].ask_private_prekey(bob);
    nodes[2].ask_private_prekey(alice);
    for tick in 1..=20 {
        for node in &mut nodes {
            node.tick(1000 + tick * 1000);
        }
        pump(&mut nodes);
        if nodes[0]
            .identity_pin(&bob)
            .unwrap()
            .unwrap()
            .mldsa_pk
            .is_some()
            && nodes[2]
                .identity_pin(&alice)
                .unwrap()
                .unwrap()
                .mldsa_pk
                .is_some()
        {
            break;
        }
    }
    assert!(nodes[0]
        .identity_pin(&bob)
        .unwrap()
        .unwrap()
        .mldsa_pk
        .is_some());
    assert!(nodes[2]
        .identity_pin(&alice)
        .unwrap()
        .unwrap()
        .mldsa_pk
        .is_some());
    nodes[0]
        .send_message(bob, "text/plain".into(), b"new session".to_vec(), true)
        .unwrap();
    for tick in 1..=20 {
        for node in &mut nodes {
            node.tick(21_000 + tick * 1000);
        }
        pump(&mut nodes);
        if nodes[2].session_is_proven(&alice) {
            break;
        }
    }
    assert!(nodes[0].session_is_proven(&bob), "Alice session upgraded");
    assert!(nodes[2].session_is_proven(&alice), "Bob session upgraded");
    assert!(nodes[0].pq_fallback(&bob).is_some());
    assert!(nodes[0].process_bundle(LOCAL_LINK, held));
    pump(&mut nodes);
    assert!(nodes[0]
        .inbox_items()
        .iter()
        .any(|item| item.body == b"in flight"));
}

#[test]
fn proven_request_pins_pending_card_before_reply() {
    let mut client = Node::new(Identity::generate());
    let mut server = Node::new(Identity::generate());
    client.tick(1000);
    server.tick(1000);
    let client_address = client.address();
    let server_address = server.address();
    client
        .learn_contact_code(&server.contact_code().unwrap())
        .unwrap();
    let client_kem = crate::pq::KemPreKey::derive(&client.identity, client.prekey_epoch);
    let server_kem = crate::pq::KemPreKey::derive(&server.identity, server.prekey_epoch);
    let client_card = client.make_identity_card(client_kem.public_key()).unwrap();
    let server_card = server.make_identity_card(server_kem.public_key()).unwrap();
    client.persist_identity_card(&server_card, false).unwrap();
    server.admit_identity_card(client_card, false).unwrap();
    assert!(server.identity_pin(&client_address).unwrap().is_none());
    let server_advert = Advert::publish(
        &server.identity,
        AdvertKind::KemPreKey {
            ek: server_kem.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    let client_advert = Advert::publish(
        &client.identity,
        AdvertKind::KemPreKey {
            ek: client_kem.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    client.directory.ingest(server_advert, 1000).unwrap();
    server.directory.ingest(client_advert, 1000).unwrap();
    let id = client
        .send_service_request(server_address, "echo".into(), "get".into(), vec![])
        .unwrap();
    let request = client.store.get(&id).unwrap();
    server.process_bundle(LOCAL_LINK, request);
    let pin = server
        .identity_pin(&client_address)
        .unwrap()
        .expect("verified sender is pinned");
    assert_eq!(pin.source, identity::IdentitySource::FirstSeen);
    assert!(server.must_sign(&client_address, &pin));
    let request = server.take_service_requests().pop().unwrap();
    let reply = server
        .send_service_response(client_address, request.id, 200, b"ok".to_vec())
        .unwrap();
    client.process_bundle(LOCAL_LINK, server.store.get(&reply).unwrap());
    assert!(client
        .take_service_responses()
        .iter()
        .any(|response| response.for_id == id && response.body == b"ok"));
}

/// A channel host that does not yet hold our card sends the keys unsigned. A card we have only
/// seen must not throw them away, or the channel never opens.
#[test]
fn a_first_seen_pin_takes_unsigned_channel_keys_until_the_peer_signs() {
    let mut member = Node::new(Identity::generate());
    let mut host = Node::new(Identity::generate());
    member.tick(1_000);
    host.tick(1_000);
    let kem = crate::pq::KemPreKey::derive(&host.identity, host.prekey_epoch);
    let card = host.make_identity_card(kem.public_key()).unwrap();
    member.persist_identity_card(&card, false).unwrap();
    let keys = Payload::HpsKeys {
        path: "news".into(),
        content_key: [1u8; 32],
        service_pubkey: None,
        epoch: 1,
    };
    let from = host.address();
    assert!(!member.refuses_unsigned(&from, &keys).unwrap());
    member.note_signed_peer(&from);
    assert!(member.refuses_unsigned(&from, &keys).unwrap());
}

#[test]
fn proven_signatures_bind_both_peers_and_bundle_timing() {
    let mut sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    sender.tick(1_000);
    receiver.tick(1_000);
    sender
        .learn_contact_code(&receiver.contact_code().unwrap())
        .unwrap();
    receiver
        .learn_contact_code(&sender.contact_code().unwrap())
        .unwrap();
    let sender_key = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let receiver_key = crate::pq::KemPreKey::derive(&receiver.identity, receiver.prekey_epoch);
    let sender_card = sender.make_identity_card(sender_key.public_key()).unwrap();
    let receiver_card = receiver
        .make_identity_card(receiver_key.public_key())
        .unwrap();
    sender.persist_identity_card(&receiver_card, false).unwrap();
    receiver.persist_identity_card(&sender_card, false).unwrap();
    let opts = BundleOpts {
        created_at: 1000,
        lifetime_ms: 10_000,
        ..Default::default()
    };
    let wrapped = sender
        .wrap_proven(
            &receiver.address(),
            Payload::SessionReset,
            opts.created_at,
            opts.lifetime_ms,
        )
        .unwrap();
    let bundle = Bundle::create(
        &sender.identity,
        Destination::Device(receiver.address()),
        &receiver.address(),
        &wrapped,
        opts,
    )
    .unwrap();
    let Payload::Proven { signer, sig, inner } = wrapped else {
        unreachable!()
    };
    assert_eq!(
        receiver
            .open_proven(
                &sender.address(),
                &bundle,
                signer,
                sig.clone(),
                inner.clone()
            )
            .unwrap()
            .0,
        Payload::SessionReset
    );
    let mut bad = sig.clone();
    bad.ed25519[0] ^= 1;
    assert!(receiver
        .open_proven(&sender.address(), &bundle, signer, bad, inner.clone())
        .is_err());
    let mut bad = sig.clone();
    bad.mldsa[0] ^= 1;
    assert!(receiver
        .open_proven(&sender.address(), &bundle, signer, bad, inner.clone())
        .is_err());
    let mut changed = bundle.clone();
    changed.inner.created_at += 1;
    assert!(receiver
        .open_proven(
            &sender.address(),
            &changed,
            signer,
            sig.clone(),
            inner.clone()
        )
        .is_err());
    changed = bundle.clone();
    changed.inner.lifetime_ms += 1;
    assert!(receiver
        .open_proven(&sender.address(), &changed, signer, sig, inner)
        .is_err());
    assert!(sender
        .wrap_proven(
            &receiver.address(),
            Payload::Private {
                sender: sender.address(),
                inner: Box::new(Payload::SessionReset)
            },
            1_000,
            10_000
        )
        .is_err());
}

#[test]
fn pinned_service_calls_require_provenance() {
    let mut sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    sender.tick(1000);
    receiver.tick(1000);
    sender
        .learn_contact_code(&receiver.contact_code().unwrap())
        .unwrap();
    receiver
        .learn_contact_code(&sender.contact_code().unwrap())
        .unwrap();
    let sender_kem = crate::pq::KemPreKey::derive(&sender.identity, sender.prekey_epoch);
    let receiver_kem = crate::pq::KemPreKey::derive(&receiver.identity, receiver.prekey_epoch);
    let sender_card = sender.make_identity_card(sender_kem.public_key()).unwrap();
    let receiver_card = receiver
        .make_identity_card(receiver_kem.public_key())
        .unwrap();
    sender.persist_identity_card(&receiver_card, false).unwrap();
    receiver.persist_identity_card(&sender_card, false).unwrap();
    let advert = Advert::publish(
        &receiver.identity,
        AdvertKind::KemPreKey {
            ek: receiver_kem.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    sender.directory.ingest(advert, 1000).unwrap();
    let sender_advert = Advert::publish(
        &sender.identity,
        AdvertKind::KemPreKey {
            ek: sender_kem.public_key().to_vec(),
        },
        1000,
        60_000,
        1,
    )
    .unwrap();
    receiver.directory.ingest(sender_advert, 1000).unwrap();
    let request = Payload::ServiceRequest {
        service: "example".into(),
        method: "call".into(),
        args: vec![7; 64],
    };
    let opts = BundleOpts {
        created_at: 1000,
        ..Default::default()
    };
    let forged = Bundle::create_hybrid(
        &sender.identity,
        Destination::Device(receiver.address()),
        &receiver.address(),
        receiver_kem.public_key(),
        &request,
        opts,
    )
    .unwrap();
    assert!(!receiver.process_bundle(LOCAL_LINK, forged));
    assert!(receiver.take_service_requests().is_empty());
    let id = sender
        .send_service_request(
            receiver.address(),
            "example".into(),
            "call".into(),
            vec![7; 64],
        )
        .unwrap();
    let legitimate = sender.store.get(&id).unwrap();
    assert!(matches!(
        receiver.open_addressed(&legitimate).unwrap(),
        Payload::Proven { .. }
    ));
    receiver.process_bundle(LOCAL_LINK, legitimate);
    assert_eq!(receiver.take_service_requests().len(), 1);
    let reply_id = receiver
        .send_service_response(sender.address(), id, 200, b"reply".to_vec())
        .unwrap();
    let reply = receiver.store.get(&reply_id).unwrap();
    sender.process_bundle(LOCAL_LINK, reply);
    assert_eq!(sender.take_service_responses().len(), 1);

    let large = vec![0x5a; MAX_CARRIER_CONTENT_BYTES];
    let large_id = sender
        .send_service_request(
            receiver.address(),
            "example".into(),
            "large".into(),
            large.clone(),
        )
        .unwrap();
    let chunks = sender
        .outgoing_carriers
        .get(&large_id)
        .unwrap()
        .chunks
        .clone();
    for id in chunks {
        let chunk = sender.store.get(&id).unwrap();
        receiver.process_bundle(LOCAL_LINK, chunk);
    }
    let requests = receiver.take_service_requests();
    assert!(requests.iter().any(|item| item.args == large));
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
fn a_full_event_queue_still_pins_and_keeps_the_move() {
    let sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    for i in 0..MAX_IDENTITY_EVENTS {
        receiver
            .store
            .put_kv_critical(&format!("identity-event/test-{i}"), vec![1])
            .unwrap();
    }
    receiver
        .learn_contact_code(&sender.contact_code().unwrap())
        .unwrap();
    assert!(receiver.identity_pin(&sender.address()).unwrap().is_some());
    assert_eq!(
        receiver.store.list_kv("identity-event/").len(),
        MAX_IDENTITY_EVENTS + 1
    );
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
