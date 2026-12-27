use super::*;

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
    assert!(nodes[1].receive_private_prekey(owner, "tell", &bytes));
    nodes[1].offer_adverts_to_all();
    pump(&mut nodes);
    assert!(!nodes[2].knows_prekey(&owner));
    nodes[1].on_advert(1, owner, advert);
    pump(&mut nodes);
    assert!(nodes[2].knows_prekey(&owner));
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
    let inner = Bundle::create(
        &nodes[0].identity,
        Destination::Device(destination),
        &destination,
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
        &Payload::SessionReset,
        BundleOpts::default(),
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
    assert!(recipient.deliver_private(&valid, &valid.id()));
}
