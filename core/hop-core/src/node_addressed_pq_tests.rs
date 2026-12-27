use super::*;

fn connect_kem(sender: &mut Node, recipient: &Node) {
    let key = crate::pq::KemPreKey::derive(&recipient.identity, recipient.prekey_epoch);
    let advert = Advert::publish(
        &recipient.identity,
        AdvertKind::KemPreKey {
            ek: key.public_key().to_vec(),
        },
        0,
        60_000,
        1,
    )
    .unwrap();
    assert!(sender.remember_kem_advert(&advert));
    assert!(sender.directory.ingest(advert, 0).unwrap());
}

#[test]
fn addressed_payloads_open_with_hybrid_and_classical_seals() {
    let mut sender = Node::new(Identity::generate());
    let recipient = Node::new(Identity::generate());
    let payloads = [
        Payload::ServiceRequest {
            service: "example".into(),
            method: "get".into(),
            args: vec![7; 48_000],
        },
        Payload::HttpRequest {
            host: "example.test".into(),
            method: "POST".into(),
            url: "/".into(),
            headers: vec![],
            body: vec![9; 48_000],
            max_resp_bytes: 100,
        },
        Payload::Carrier {
            stream_id: [3; 16],
            seq: 0,
            bytes: vec![1; 48_000],
            fin: true,
        },
    ];
    let classical = sender
        .create_addressed(recipient.address(), &payloads[0], BundleOpts::default())
        .unwrap();
    assert_eq!(recipient.open(&classical).unwrap(), payloads[0]);
    sender.pq_sessions_enabled = true;
    connect_kem(&mut sender, &recipient);
    for payload in payloads {
        let bundle = sender
            .create_addressed(recipient.address(), &payload, BundleOpts::default())
            .unwrap();
        assert!(bundle.open(&recipient.identity).is_err());
        assert_eq!(recipient.open(&bundle).unwrap(), payload);
    }
}

#[test]
fn channel_rotates_once_when_all_members_have_kem_keys() {
    let mut host = Node::new(Identity::generate());
    let member = Node::new(Identity::generate());
    host.pq_sessions_enabled = true;
    let path = "/channel";
    host.services.insert(
        path.into(),
        hps::ServiceConfig::new(hps::ServiceKind::Channel),
    );
    host.hps_members
        .entry(path.into())
        .or_default()
        .insert(member.address());
    let old_key = host.services[path].content_key;
    host.maybe_rotate_pq_channel(path).unwrap();
    assert_eq!(host.services[path].content_key, old_key);
    connect_kem(&mut host, &member);
    let id = host.hps_publish(path, b"new message").unwrap();
    let new_key = host.services[path].content_key;
    assert_ne!(new_key, old_key);
    let post = host.store.get(&id).unwrap();
    let Payload::HpsPublish {
        nonce, ciphertext, ..
    } = post.open(&hps::broadcast_identity()).unwrap()
    else {
        panic!("expected channel post")
    };
    let nonce: [u8; 12] = nonce.try_into().unwrap();
    assert!(hps::open_content(&old_key, &nonce, &ciphertext).is_none());
    assert_eq!(
        hps::open_content(&new_key, &nonce, &ciphertext).unwrap(),
        b"new message"
    );
    host.maybe_rotate_pq_channel(path).unwrap();
    assert_eq!(host.services[path].content_key, new_key);
}

#[test]
fn marked_peer_without_retained_key_returns_error() {
    let mut sender = Node::new(Identity::generate());
    let peer = Node::new(Identity::generate());
    connect_kem(&mut sender, &peer);
    sender.pq_sessions_enabled = true;
    sender.set_time(60_001);
    assert!(sender
        .directory
        .kem_prekey(&peer.address(), sender.now_ms)
        .is_none());
    assert!(sender
        .send_service_request(peer.address(), "x".into(), "y".into(), vec![])
        .is_err());
}
