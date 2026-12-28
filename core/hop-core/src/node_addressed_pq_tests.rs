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
    // A classical seal only comes from a build from before the cutoff, and is still read.
    sender.predates_cutoff = true;
    let classical = sender
        .create_addressed(recipient.address(), &payloads[0], BundleOpts::default())
        .unwrap();
    assert_eq!(recipient.open(&classical).unwrap(), payloads[0]);
    sender.predates_cutoff = false;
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
fn admitting_legacy_member_rotates_away_from_protected_key() {
    let mut host = Node::new(Identity::generate());
    let member = Node::new(Identity::generate());
    let legacy = Node::new(Identity::generate());
    let path = "/channel";
    host.services.insert(
        path.into(),
        hps::ServiceConfig::new(hps::ServiceKind::Channel),
    );
    host.hps_members
        .entry(path.into())
        .or_default()
        .insert(member.address());
    connect_kem(&mut host, &member);
    host.maybe_rotate_pq_channel(path).unwrap();
    let protected = host.services[path].content_key;
    let id = host.admit_channel_member(path, legacy.address()).unwrap();
    assert_ne!(host.services[path].content_key, protected);
    // A member with no ML-KEM key is sent nothing: its keys wait for one.
    assert!(host.store.get(&id).is_none());
    assert!(host
        .pending_content
        .iter()
        .any(|item| item.display_id == id));
}

#[test]
fn failed_rotation_retries_the_persisted_generation() {
    let mut host = Node::new(Identity::generate());
    let member = Node::new(Identity::generate());
    let path = "/channel";
    let cfg = hps::ServiceConfig::new(hps::ServiceKind::Channel);
    host.store
        .put_kv_critical(
            &Node::<crate::store::MemoryStore>::hps_svc_key(path),
            postcard::to_allocvec(&cfg).unwrap(),
        )
        .unwrap();
    host.services.insert(path.into(), cfg);
    host.store
        .put_kv_critical(
            &Node::<crate::store::MemoryStore>::pq_peer_key(&member.address()),
            vec![0; 7],
        )
        .unwrap();
    host.store
        .put_kv_critical(
            &Node::<crate::store::MemoryStore>::hps_pq_rotation_key(path),
            postcard::to_allocvec(&vec![member.address()]).unwrap(),
        )
        .unwrap();
    let epoch = host.services[path].epoch;
    let key = host.services[path].content_key;
    host.maybe_rotate_pq_channel(path).unwrap();
    let mut restarted = Node::with_store(
        Identity::from_secret_bytes(&host.identity.to_secret_bytes()),
        host.store.clone(),
    );
    restarted.maybe_rotate_pq_channel(path).unwrap();
    assert_eq!(restarted.services[path].epoch, epoch);
    assert_eq!(restarted.services[path].content_key, key);
}

#[test]
fn cached_addressed_key_expires_without_losing_the_pin() {
    let mut sender = Node::new(Identity::generate());
    let peer = Node::new(Identity::generate());
    connect_kem(&mut sender, &peer);
    assert!(sender.kem_key_for(&peer.address()).unwrap().is_some());
    sender.set_time(PREKEY_EPOCH_MS * (PREKEY_EPOCH_WINDOW + 1));
    assert!(sender.peer_supports_pq(&peer.address()));
    assert!(sender.kem_key_for(&peer.address()).unwrap().is_none());
    let id = sender
        .send_service_request(peer.address(), "x".into(), "y".into(), vec![])
        .unwrap();
    // The call waits for a current key.
    assert!(sender.store.get(&id).is_none());
    assert!(sender
        .pending_content
        .iter()
        .any(|item| item.display_id == id));
}

#[test]
fn a_used_key_still_seals_a_call_after_its_advert_expires() {
    let mut sender = Node::new(Identity::generate());
    let peer = Node::new(Identity::generate());
    connect_kem(&mut sender, &peer);
    sender.pq_sessions_enabled = true;
    let call = Payload::ServiceRequest {
        service: "x".into(),
        method: "y".into(),
        args: vec![],
    };
    sender
        .create_addressed(peer.address(), &call, BundleOpts::default())
        .unwrap();
    sender.set_time(60_001);
    assert!(sender
        .directory
        .kem_prekey(&peer.address(), sender.now_ms)
        .is_none());
    let later = sender
        .create_addressed(peer.address(), &call, BundleOpts::default())
        .unwrap();
    assert!(later.inner.payload.ciphertext.len() > crate::pq::CIPHERTEXT_SIZE);
    assert_eq!(peer.open_addressed(&later).unwrap(), call);
}

#[test]
fn a_marked_peer_we_hold_no_key_for_is_not_sent_a_classical_call() {
    use crate::store::{MemoryStore, Store};
    let mut sender = Node::new(Identity::generate());
    let peer = Node::new(Identity::generate());
    sender.pq_sessions_enabled = true;
    // A mark with no key: their hybrid handshake reached us and their advert never did.
    sender
        .store
        .put_kv_critical(
            &Node::<MemoryStore>::pq_peer_key(&peer.address()),
            vec![0; 7],
        )
        .unwrap();
    assert!(sender
        .send_service_request(peer.address(), "x".into(), "y".into(), vec![])
        .is_err());
}
