use super::*;

#[test]
fn phase1_prekey_receiver_accepts_appended_identity_card() {
    let publisher = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    let advert = Advert::publish(
        &publisher.identity,
        AdvertKind::PreKey {
            spk_pub: publisher.prekey.public,
            spk_sig: publisher.prekey.sig.to_vec(),
            opks: publisher.opk_batch.publics.clone(),
            opk_sig: publisher.opk_batch.sig.to_vec(),
        },
        0,
        60_000,
        1,
    )
    .unwrap();
    let kem = Advert::publish(
        &publisher.identity,
        AdvertKind::KemPreKey {
            ek: crate::pq::KemPreKey::derive(&publisher.identity, publisher.prekey_epoch)
                .public_key()
                .to_vec(),
        },
        0,
        60_000,
        2,
    )
    .unwrap();
    let AdvertKind::KemPreKey { ek } = &kem.body.kind else {
        unreachable!()
    };
    let card = publisher.make_identity_card(ek).unwrap();
    let args = postcard::to_allocvec(&(advert, Some(kem), card)).unwrap();
    let _: (Advert, Option<Advert>) = postcard::from_bytes(&args).unwrap();
    receiver
        .learn_contact_code(&publisher.contact_code().unwrap())
        .unwrap();
    assert!(receiver.receive_private_prekey(publisher.address(), "ask", &args));
    assert!(receiver
        .identity_pin(&publisher.address())
        .unwrap()
        .unwrap()
        .mldsa_pk
        .is_some());
    assert!(receiver.knows_prekey(&publisher.address()));
    assert!(receiver
        .directory
        .kem_prekey(&publisher.address(), 0)
        .is_some());
}

#[test]
fn unverified_proven_is_not_accepted_or_acknowledged() {
    let sender = Identity::generate();
    let mut receiver = Node::new(Identity::generate());
    let dst = receiver.address();
    let payload = Payload::Proven {
        signer: [7; 32],
        sig: crate::wire_pq::HybridSignature {
            ed25519: vec![8; 64],
            mldsa: vec![9; crate::pq_identity::MLDSA_SIGNATURE_SIZE],
        },
        inner: vec![1, 2, 3],
    };
    let options = BundleOpts {
        flags: BundleFlags {
            request_ack: true,
            ..Default::default()
        },
        ..Default::default()
    };
    let addressed =
        Bundle::create(&sender, Destination::Device(dst), &dst, &payload, options).unwrap();
    let private = Bundle::create_private(
        &dst,
        &crypto::address_to_x(&dst).unwrap(),
        &Payload::Private {
            sender: sender.address(),
            inner: Box::new(payload),
        },
        None,
        options,
    )
    .unwrap();
    for bundle in [addressed, private] {
        let id = bundle.id();
        assert!(!receiver.process_bundle(LOCAL_LINK, bundle));
        assert!(!receiver.store.seen(&id));
        assert!(!receiver.receiver_seen.contains_key(&id));
    }
    assert!(receiver.store.have().ids.into_iter().all(|id| {
        receiver
            .store
            .get(&id)
            .is_some_and(|bundle| !bundle.inner.flags.is_ack)
    }));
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
            let destination = match (source, link) {
                (0, 1) => Some((1, 1)),
                (1, 1) => Some((0, 1)),
                (1, 2) => Some((2, 2)),
                (2, 2) => Some((1, 2)),
                _ => None,
            };
            if let Some((index, link)) = destination {
                nodes[index].handle(BearerEvent::Data(link, data));
            }
        }
    }
}

#[test]
fn first_message_fetches_prekeys_over_relay() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let destination = nodes[2].address();
    assert!(!nodes[0].knows_prekey(&destination));
    let id = nodes[0]
        .send_message(destination, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    pump(&mut nodes);
    let inbox = nodes[2].inbox_items();
    assert_eq!(inbox.len(), 1);
    assert_eq!(inbox[0].body, b"hello");
    assert!(nodes[2].accept_inbox(&inbox[0].id).unwrap());
    pump(&mut nodes);
    assert!(nodes[0].message_status(&id).unwrap().1);
}

#[test]
fn large_service_response_reassembles_through_private_wrappers() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let caller = nodes[0].address();
    let service = nodes[2].address();
    nodes[0].ask_private_prekey(service);
    pump(&mut nodes);
    let request = nodes[0]
        .send_service_request(service, "example".into(), "get".into(), vec![])
        .unwrap();
    pump(&mut nodes);
    let requests = nodes[2].take_service_requests();
    assert_eq!(requests.len(), 1);
    assert!(nodes[2].accept_service_request(&requests[0].id));
    nodes[2]
        .send_service_response(caller, request, 0, vec![0x5a; MAX_CARRIER_CONTENT_BYTES])
        .unwrap();
    pump(&mut nodes);
    let responses = nodes[0].take_service_responses();
    assert_eq!(responses.len(), 1);
    assert_eq!(responses[0].body, vec![0x5a; MAX_CARRIER_CONTENT_BYTES]);
}

#[test]
fn queued_service_reply_stays_wrapped_after_restart() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    connect_phone(&mut nodes, 0, 1, true);
    connect_phone(&mut nodes, 2, 2, false);
    pump(&mut nodes);
    let caller = nodes[0].address();
    let service = nodes[2].address();
    nodes[0].ask_private_prekey(service);
    pump(&mut nodes);
    let request = nodes[0]
        .send_service_request(service, "example".into(), "get".into(), vec![])
        .unwrap();
    pump(&mut nodes);
    let pending = nodes[2].take_service_requests();
    assert_eq!(pending.len(), 1);
    assert!(nodes[2].accept_service_request(&pending[0].id));
    nodes[1].handle(BearerEvent::Disconnected(2));
    nodes[2].handle(BearerEvent::Disconnected(2));
    nodes[2]
        .send_service_response(caller, request, 0, vec![0x5a; MAX_CARRIER_CONTENT_BYTES])
        .unwrap();
    let secret = nodes[2].identity.to_secret_bytes();
    let store = nodes[2].clone_store();
    nodes[2] = Node::with_store(Identity::from_secret_bytes(&secret), store);
    nodes[2].tick(1001);
    nodes[1].tap.clear();
    connect_phone(&mut nodes, 2, 2, false);
    pump(&mut nodes);
    assert!(!nodes[1].tap.is_empty());
    for needle in address_forms(&caller) {
        assert!(!scan(&nodes[1].tap, &needle));
    }
    let responses = nodes[0].take_service_responses();
    assert_eq!(responses.len(), 1);
    assert_eq!(responses[0].body, vec![0x5a; MAX_CARRIER_CONTENT_BYTES]);
}

#[test]
fn fresh_prekey_reply_heals_first_message_after_restart() {
    let seed = Identity::generate().to_secret_bytes();
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::from_identity_secret(&seed),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let destination = nodes[2].address();
    nodes[0].ask_private_prekey(destination);
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Disconnected(2));
    nodes[2].handle(BearerEvent::Disconnected(2));
    nodes[0]
        .send_message(
            destination,
            "text/plain".into(),
            b"after restart".to_vec(),
            true,
        )
        .unwrap();
    pump(&mut nodes);
    nodes[2] = Node::from_identity_secret(&seed);
    nodes[2].tick(10_000);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    nodes[0].tick(601_001);
    nodes[1].tick(601_001);
    nodes[2].tick(601_001);
    pump(&mut nodes);
    let inbox = nodes[2].inbox_items();
    assert_eq!(inbox.len(), 1);
    assert_eq!(inbox[0].body, b"after restart");
}

#[test]
fn private_prekey_is_not_gossiped_until_received_publicly() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[0].handle(BearerEvent::Connected(1, Role::Initiator));
    nodes[1].handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut nodes);
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    let owner = nodes[0].address();
    let advert = Advert::publish(
        &nodes[0].identity,
        AdvertKind::PreKey {
            spk_pub: nodes[0].prekey.public,
            spk_sig: nodes[0].prekey.sig.to_vec(),
            opks: nodes[0].opk_batch.publics.clone(),
            opk_sig: nodes[0].opk_batch.sig.to_vec(),
        },
        1000,
        PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    let bytes = postcard::to_allocvec(&advert).unwrap();
    let observer = nodes[2].address();
    assert!(!nodes[1].receive_private_prekey(observer, "tell", &bytes));
    assert!(!nodes[1].receive_private_prekey(owner, "tell", &bytes));
    nodes[1].private_reach.last_ask.insert(owner, 1000);
    assert!(nodes[1].receive_private_prekey(owner, "tell", &bytes));
    nodes[1].offer_adverts_to_all();
    pump(&mut nodes);
    assert!(!nodes[2].knows_prekey(&owner));
    nodes[1].on_advert(1, owner, advert);
    pump(&mut nodes);
    assert!(nodes[2].knows_prekey(&owner));
}

#[test]
fn private_peer_survives_store_restart() {
    let identity = Identity::generate();
    let peer = Identity::generate().address();
    let mut node = Node::new(Identity::from_secret_bytes(&identity.to_secret_bytes()));
    node.tick(1000);
    assert!(node.note_private_peer(peer));
    let reply = Bundle::create(
        &node.identity,
        Destination::Device(peer),
        &peer,
        &Payload::ServiceResponse {
            for_bundle_id: [7; 32],
            status: 0,
            body: vec![1, 2, 3],
        },
        BundleOpts::default(),
    )
    .unwrap();
    assert!(node.store.put(reply.clone(), 1000));
    let store = node.clone_store();
    let mut restarted = Node::with_store(identity, store);
    restarted.tick(1001);
    assert!(restarted.is_private_peer(&peer));
    let queued = restarted.store.get(&reply.id()).unwrap();
    let wrapper = restarted.wrap_for_private_peer(&queued, peer).unwrap();
    assert!(wrapper.is_private());
    assert!(!matches!(wrapper.inner.dst, Destination::Device(_)));
    restarted.tick(86_401_000);
    assert!(!restarted.is_private_peer(&peer));
}

/// A relay keeps every wrapper it is handed, so a restart must offer the same one again.
#[test]
fn a_restart_offers_the_same_wrapper() {
    let identity = Identity::generate();
    let peer = Identity::generate().address();
    let mut node = Node::new(Identity::from_secret_bytes(&identity.to_secret_bytes()));
    node.tick(1000);
    let inner = Bundle::create(
        &node.identity,
        Destination::Device(peer),
        &peer,
        &Payload::ServiceResponse {
            for_bundle_id: [7; 32],
            status: 0,
            body: vec![1, 2, 3],
        },
        BundleOpts::default(),
    )
    .unwrap();
    assert!(node.store.put(inner.clone(), 1000));
    let first = node.wrap_for_private_peer(&inner, peer).unwrap();

    let store = node.clone_store();
    let mut restarted = Node::with_store(identity, store);
    restarted.tick(1001);
    let again = restarted.wrap_for_private_peer(&inner, peer).unwrap();
    assert_eq!(again.id(), first.id());
}

#[test]
fn spool_after_first_beacon_is_requested_without_reconnect() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    nodes[1].handle(BearerEvent::Connected(2, Role::Initiator));
    nodes[2].handle(BearerEvent::Connected(2, Role::Responder));
    pump(&mut nodes);
    nodes[2].publish_recv_beacon();
    pump(&mut nodes);
    let destination = nodes[2].address();
    let bucket = route_key(&crypto::mailbox_tag(&destination, MAILBOX_EPOCH));
    assert!(nodes[1].take_wanted_mailboxes().contains(&bucket));
    let kem = crate::pq::KemPreKey::derive(&nodes[2].identity, 0);
    let inner = Bundle::create_hybrid(
        &nodes[0].identity,
        Destination::Device(destination),
        &destination,
        kem.public_key(),
        &Payload::ServiceRequest {
            service: "test".into(),
            method: "read".into(),
            args: vec![],
        },
        BundleOpts {
            created_at: 1000,
            ..Default::default()
        },
    )
    .unwrap();
    let spooled = nodes[0].wrap_for_private_peer(&inner, destination).unwrap();
    nodes[2].publish_recv_beacon();
    pump(&mut nodes);
    assert!(!nodes[1].take_wanted_mailboxes().contains(&bucket));
    nodes[1].tick(121_000);
    nodes[2].publish_recv_beacon();
    pump(&mut nodes);
    assert!(nodes[1].take_wanted_mailboxes().contains(&bucket));
    nodes[1].ingest(spooled);
    pump(&mut nodes);
    assert_eq!(nodes[2].take_service_requests().len(), 1);
}

#[test]
fn prekey_answers_are_limited_and_require_a_valid_advert() {
    let sender = Node::new(Identity::generate());
    let mut receiver = Node::new(Identity::generate());
    receiver.tick(1000);
    let advert = Advert::publish(
        &sender.identity,
        AdvertKind::PreKey {
            spk_pub: sender.prekey.public,
            spk_sig: sender.prekey.sig.to_vec(),
            opks: sender.opk_batch.publics.clone(),
            opk_sig: sender.opk_batch.sig.to_vec(),
        },
        1000,
        PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    let mut forged = advert.clone();
    forged.sig[0] ^= 1;
    assert!(!receiver.receive_private_prekey(
        sender.address(),
        "ask",
        &postcard::to_allocvec(&forged).unwrap()
    ));
    let args = postcard::to_allocvec(&advert).unwrap();
    assert!(receiver.receive_private_prekey(sender.address(), "ask", &args));
    assert!(receiver.receive_private_prekey(sender.address(), "ask", &args));
    assert_eq!(receiver.private_reach.answer_window.len(), 1);
    assert_eq!(receiver.private_reach.verified_adverts.len(), 1);
    receiver.private_reach.verification_window = (1000, 64);
    assert!(!receiver.receive_private_prekey(sender.address(), "ask", &args));
    receiver.private_reach.verification_window = (1000, 0);
    receiver.private_reach.answer_window = std::iter::repeat_n(1000, 64).collect();
    let second = Node::new(Identity::generate());
    let other = Advert::publish(
        &second.identity,
        AdvertKind::PreKey {
            spk_pub: second.prekey.public,
            spk_sig: second.prekey.sig.to_vec(),
            opks: second.opk_batch.publics.clone(),
            opk_sig: second.opk_batch.sig.to_vec(),
        },
        1000,
        PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    assert!(receiver.receive_private_prekey(
        second.address(),
        "ask",
        &postcard::to_allocvec(&other).unwrap()
    ));
    assert!(!receiver
        .private_reach
        .last_answer
        .contains_key(&second.address()));
}

/// Whether any record holds `needle` as a contiguous run of bytes.
fn scan(records: &[Vec<u8>], needle: &[u8]) -> bool {
    records
        .iter()
        .any(|record| record.windows(needle.len()).any(|window| window == needle))
}

/// Every form in which a node's permanent address could appear: raw and base58.
fn address_forms(address: &PubKeyBytes) -> [Vec<u8>; 2] {
    [
        address.to_vec(),
        bs58::encode(address).into_string().into_bytes(),
    ]
}

/// Two phones (0 and 2) and a relay in the middle (1). Phone links are the given `private` flag.
/// The relay sees each phone on link 1 or 2.
fn phones_and_relay(private: bool) -> [Node; 3] {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.tick(1000);
    }
    connect_phone(&mut nodes, 0, 1, private);
    connect_phone(&mut nodes, 2, 2, private);
    pump(&mut nodes);
    nodes
}

fn connect_phone(nodes: &mut [Node; 3], phone: usize, link: LinkId, private: bool) {
    if private {
        nodes[phone].handle(BearerEvent::ConnectedPrivately(link, Some("relay".into())));
    } else {
        nodes[phone].handle(BearerEvent::Connected(link, Role::Initiator));
    }
    nodes[1].handle(BearerEvent::Connected(link, Role::Responder));
}

/// Everything the relay received in a run: the presence advert, a message and its receipt, a
/// service call, 60 seconds of ticks, and a reconnect.
fn run_traffic(nodes: &mut [Node; 3], private: bool) {
    let bob = nodes[2].address();
    nodes[0].publish_prekey().unwrap();
    nodes[2].publish_prekey().unwrap();
    pump(nodes);
    nodes[0]
        .send_message(bob, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    pump(nodes);
    let inbox = nodes[2].inbox_items();
    assert_eq!(inbox.len(), 1, "the message reaches bob");
    nodes[2].accept_inbox(&inbox[0].id).unwrap();
    pump(nodes);
    nodes[0]
        .send_service_request(bob, "svc".into(), "method".into(), b"args".to_vec())
        .unwrap();
    pump(nodes);
    nodes[0].publish_prekey().unwrap();
    pump(nodes);
    for step in 1..=60u64 {
        for node in nodes.iter_mut() {
            node.tick(1000 + step * 1000);
        }
        pump(nodes);
    }
    nodes[0].handle(BearerEvent::Disconnected(1));
    nodes[1].handle(BearerEvent::Disconnected(1));
    connect_phone(nodes, 0, 1, private);
    pump(nodes);
}

#[test]
fn a_private_relay_link_never_carries_either_phones_permanent_address() {
    let mut nodes = phones_and_relay(true);
    for (phone, link) in [(0, 1), (2, 2)] {
        assert!(
            matches!(nodes[phone].links.get(&link), Some(LinkState::Up(est)) if est.private && est.hybrid)
        );
        assert!(matches!(nodes[1].links.get(&link), Some(LinkState::Up(est)) if est.hybrid));
    }
    run_traffic(&mut nodes, true);
    let alice = nodes[0].address();
    let bob = nodes[2].address();
    let tap = &nodes[1].tap;
    assert!(!tap.is_empty(), "the relay received records to scan");
    for address in [alice, bob] {
        for needle in address_forms(&address) {
            assert!(
                !scan(tap, &needle),
                "a private relay link carried a permanent address form"
            );
        }
    }
}

#[test]
fn private_relay_first_message_negotiates_hybrid_and_is_acknowledged() {
    let mut nodes = phones_and_relay(true);
    let alice = nodes[0].address();
    let bob = nodes[2].address();
    assert!(!nodes[0].knows_prekey(&bob));
    assert!(!nodes[2].knows_prekey(&alice));
    assert!(nodes[0]
        .directory
        .kem_prekey(&bob, nodes[0].now_ms)
        .is_none());
    let id = nodes[0]
        .send_message(bob, "text/plain".into(), b"hybrid first".to_vec(), true)
        .unwrap();
    pump(&mut nodes);
    assert!(nodes[0]
        .directory
        .kem_prekey(&bob, nodes[0].now_ms)
        .is_some());
    assert!(nodes[2]
        .directory
        .kem_prekey(&alice, nodes[2].now_ms)
        .is_some());
    assert!(nodes[1]
        .directory
        .kem_prekey(&alice, nodes[1].now_ms)
        .is_none());
    assert!(nodes[1]
        .directory
        .kem_prekey(&bob, nodes[1].now_ms)
        .is_none());
    assert!(nodes[0].has_session(&bob));
    assert!(nodes[2].has_session(&alice));
    assert!(nodes[0].envelope_keys.contains_key(&bob));
    assert!(nodes[2].envelope_keys.contains_key(&alice));
    let inbox = nodes[2].inbox_items();
    assert_eq!(inbox.len(), 1);
    assert_eq!(inbox[0].body, b"hybrid first");
    assert!(nodes[2].accept_inbox(&inbox[0].id).unwrap());
    pump(&mut nodes);
    assert!(nodes[0].message_status(&id).unwrap().1);
}

#[test]
fn private_wrapper_uses_hybrid_when_kem_key_is_known() {
    let mut nodes = phones_and_relay(true);
    let bob = nodes[2].address();
    nodes[0].ask_private_prekey(bob);
    pump(&mut nodes);
    assert!(nodes[0]
        .directory
        .kem_prekey(&bob, nodes[0].now_ms)
        .is_some());
    let inner = Bundle::create(
        &nodes[0].identity,
        Destination::Device(bob),
        &bob,
        &Payload::ServiceRequest {
            service: "test".into(),
            method: "test".into(),
            args: vec![],
        },
        BundleOpts::default(),
    )
    .unwrap();
    let wrapper = nodes[0].wrap_for_private_peer(&inner, bob).unwrap();
    assert!(nodes[2].envelope_match(&wrapper).is_some());
    assert!(!wrapper.recognized_by(&nodes[2].identity.link_secret()));
    assert!(matches!(
        nodes[2].open_addressed(&wrapper),
        Ok(Payload::Private { .. })
    ));
}

#[test]
fn an_identified_relay_link_carries_the_permanent_address_so_the_scan_can_fail() {
    let mut nodes = phones_and_relay(false);
    run_traffic(&mut nodes, false);
    let alice = nodes[0].address();
    assert!(
        scan(&nodes[1].tap, &alice),
        "an identified link must show the address, or the scan proves nothing"
    );
}

#[test]
fn identity_key_recognizes_wrapper_and_sender_must_match() {
    let sender = Identity::generate();
    let victim = Identity::generate();
    let mut recipient = Node::new(Identity::generate());
    let dst = recipient.address();
    let inner = Bundle::create(
        &sender,
        Destination::Device(dst),
        &dst,
        &Payload::Carrier {
            stream_id: [9; 16],
            seq: 0,
            bytes: vec![1, 2, 3],
            fin: false,
        },
        BundleOpts {
            flags: BundleFlags {
                request_ack: true,
                ..Default::default()
            },
            ..Default::default()
        },
    )
    .unwrap();
    let payload = |claimed| Payload::Private {
        sender: claimed,
        inner: Box::new(Payload::Carrier {
            stream_id: [0; 16],
            seq: 0,
            bytes: inner.to_bytes().unwrap(),
            fin: true,
        }),
    };
    let public = crypto::address_to_x(&dst).unwrap();
    let forged = Bundle::create_private(
        &dst,
        &public,
        &payload(victim.address()),
        None,
        BundleOpts::default(),
    )
    .unwrap();
    assert!(recipient.recognizes(&forged));
    assert!(recipient.vaccine_token_for(&forged).is_some());
    assert!(!recipient.deliver_private(&forged, &forged.id()));
    let valid = Bundle::create_private(
        &dst,
        &public,
        &payload(sender.address()),
        None,
        BundleOpts::default(),
    )
    .unwrap();
    let mut relay = Node::new(Identity::generate());
    assert!(relay.store.put(valid.clone(), 0));
    relay.metered_attribution.insert(valid.id(), ([8; 16], 42));
    assert!(recipient.deliver_private(&valid, &valid.id()));
    let vaccine = recipient
        .store
        .have()
        .ids
        .into_iter()
        .filter_map(|id| recipient.store.get(&id))
        .find(|bundle| matches!(bundle.inner.dst, Destination::Vaccine(_)))
        .expect("successful wrapper delivery emits a vaccine");
    assert!(relay.process_bundle(LOCAL_LINK, vaccine));
    assert!(!relay.store.contains(&valid.id()));
    let usage = relay.take_usage();
    assert_eq!(usage.len(), 1);
    assert_eq!(usage[0].0, [8; 16]);
    assert_eq!(usage[0].1.bundles, 1);
    assert_eq!(usage[0].1.payload_bytes, 42);
}
