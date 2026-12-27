use super::{
    Advert, AdvertKind, Directory, Node, MAX_PRIV_BUNDLES_PER_WINDOW, PREKEY_EPOCH_MS,
    PREKEY_EPOCH_WINDOW,
};
use crate::{crypto::Identity, pq};

#[test]
fn kem_prekey_lookup_uses_verified_retained_and_unexpired_adverts() {
    let publisher = Identity::generate();
    let other = Identity::generate();
    let key = pq::KemPreKey::derive(&publisher, 0);
    let newer = pq::KemPreKey::derive(&publisher, 1);
    let mut dir = Directory::new();
    let advert = Advert::publish(
        &publisher,
        AdvertKind::KemPreKey {
            ek: key.public_key().to_vec(),
        },
        100,
        1000,
        1,
    )
    .unwrap();
    let mut forged = advert.clone();
    forged.body.publisher = other.address();
    assert!(dir.ingest(forged, 100).is_err());
    assert!(dir.kem_prekey(&other.address(), 100).is_none());
    assert!(dir.ingest(advert, 100).unwrap());
    assert_eq!(
        dir.kem_prekey(&publisher.address(), 100),
        Some(key.public_key().as_slice())
    );
    let later = Advert::publish(
        &publisher,
        AdvertKind::KemPreKey {
            ek: newer.public_key().to_vec(),
        },
        200,
        1000,
        2,
    )
    .unwrap();
    assert!(dir.ingest(later, 200).unwrap());
    assert_eq!(
        dir.kem_prekey(&publisher.address(), 200),
        Some(newer.public_key().as_slice())
    );
    assert!(dir.kem_prekey(&publisher.address(), 1201).is_none());
}

#[test]
fn publication_is_enabled_by_default_and_tracks_rotation() {
    let mut node = Node::new(Identity::generate());
    let address = node.address();
    node.publish_prekey().unwrap();
    let base = pq::KemPreKey::derive(&node.identity, 0);
    assert_eq!(
        node.directory.kem_prekey(&address, 0),
        Some(base.public_key().as_slice())
    );
    node.tick(PREKEY_EPOCH_MS);
    let current = pq::KemPreKey::derive(&node.identity, 1);
    assert_eq!(
        node.directory.kem_prekey(&address, PREKEY_EPOCH_MS),
        Some(current.public_key().as_slice())
    );
    assert!(has_kem_prekey(&node, &base.id()));

    node.tick(PREKEY_EPOCH_MS * (PREKEY_EPOCH_WINDOW + 2));
    assert!(has_kem_prekey(&node, &base.id()));
    assert!(!has_kem_prekey(&node, &current.id()));
    let seed = node.identity.to_secret_bytes();
    let mut restored = Node::new(Identity::from_secret_bytes(&seed));
    restored.tick(PREKEY_EPOCH_MS * (PREKEY_EPOCH_WINDOW + 2));
    assert!(has_kem_prekey(&restored, &base.id()));
    assert!(!has_kem_prekey(&restored, &current.id()));
    let recent = pq::KemPreKey::derive(&node.identity, PREKEY_EPOCH_WINDOW + 1);
    assert!(has_kem_prekey(&restored, &recent.id()));
}

#[test]
fn inbound_peer_rows_are_capped_and_local_peers_survive_expiry() {
    use crate::store::Store;
    let mut node = Node::new(Identity::generate());
    for n in 0..1024u32 {
        let mut peer = [0; 32];
        peer[..4].copy_from_slice(&n.to_le_bytes());
        let mutations = node.pq_inbound_budget_mutations(&peer).unwrap();
        node.store.apply_kv_batch(&mutations).unwrap();
    }
    let newcomer = [255; 32];
    assert!(node.pq_inbound_budget_mutations(&newcomer).is_err());
    let local = [0; 32];
    node.store
        .apply_kv_batch(&Node::<crate::store::MemoryStore>::pq_local_mutations(
            &local,
        ))
        .unwrap();
    node.store
        .put_kv_critical(
            &Node::<crate::store::MemoryStore>::pq_peer_key(&local),
            vec![7],
        )
        .unwrap();
    node.now_ms = super::SESSION_MAX_IDLE_MS + 1;
    node.expire_inbound_pq_rows();
    assert_eq!(
        node.store
            .get_kv(&Node::<crate::store::MemoryStore>::pq_peer_key(&local)),
        Some(vec![7])
    );
    assert!(node.pq_inbound_budget_mutations(&newcomer).is_ok());
}

#[test]
fn kem_trial_budget_bounds_each_link_and_the_global_total() {
    let node = Node::new(Identity::generate());
    // A transfer whose every bundle opens is never throttled.
    node.pq_receive_link.set(Some(1));
    for _ in 0..1_000 {
        assert!(node.find_kem_prekey(|_| Some(())).is_some());
    }
    // Every private bundle the ingest limit admits from one link still gets its trial.
    node.pq_receive_link.set(Some(1));
    for _ in 0..MAX_PRIV_BUNDLES_PER_WINDOW {
        assert!(node.find_kem_prekey(|_| None::<()>).is_none());
    }
    assert!(node.find_kem_prekey(|_| Some(())).is_some());
    for link in 1..=4 {
        node.pq_receive_link.set(Some(link));
        for _ in 0..2 * MAX_PRIV_BUNDLES_PER_WINDOW {
            assert!(node.find_kem_prekey(|_| None::<()>).is_none());
        }
        assert!(node.find_kem_prekey(|_| Some(())).is_none());
    }
    node.pq_receive_link.set(Some(9));
    assert!(node.find_kem_prekey(|_| Some(())).is_none());

    let node = Node::new(Identity::generate());
    node.pq_receive_peer.set(Some([7; 32]));
    node.pq_receive_link.set(Some(1));
    for _ in 0..2 * MAX_PRIV_BUNDLES_PER_WINDOW {
        assert!(node.find_kem_prekey(|_| None::<()>).is_none());
    }
    node.pq_receive_link.set(Some(2));
    assert!(node.find_kem_prekey(|_| Some(())).is_none());
}

#[test]
fn advancing_the_prekey_epoch_prunes_the_kem_cache_without_a_lookup() {
    let mut node = Node::new(Identity::generate());
    node.tick(PREKEY_EPOCH_MS);
    assert!(has_kem_prekey(
        &node,
        &pq::KemPreKey::derive(&node.identity, 1).id()
    ));
    assert!(node.kem_cache.borrow().contains_key(&1));
    node.tick(PREKEY_EPOCH_MS * (PREKEY_EPOCH_WINDOW + 2));
    assert!(!node.kem_cache.borrow().contains_key(&1));
}

#[test]
fn a_held_advert_marks_a_peer_and_only_using_its_key_is_durable() {
    use crate::store::Store;
    let mut node = Node::new(Identity::generate());
    let peer = Identity::generate();
    let peer_address = peer.address();
    let other = Identity::generate();
    let seed = node.identity.to_secret_bytes();
    let key = pq::KemPreKey::derive(&peer, 0);
    let advert = Advert::publish(
        &peer,
        AdvertKind::KemPreKey {
            ek: key.public_key().to_vec(),
        },
        0,
        1000,
        1,
    )
    .unwrap();
    let mut forged = advert.clone();
    forged.body.publisher = other.address();
    node.publish(forged);
    assert!(!node.peer_supports_pq(&other.address()));
    node.publish(advert);
    assert!(node.peer_supports_pq(&peer_address));
    // Gossip alone writes nothing, however many publishers it introduces.
    assert!(node.store.list_kv("session-pq/").is_empty());
    let restored = Node::with_store(Identity::from_secret_bytes(&seed), node.store.clone());
    assert!(restored.directory.kem_prekey(&peer_address, 1001).is_none());
    assert!(!restored.peer_supports_pq(&peer_address));

    let used = node.kem_key_for(&peer_address).unwrap().unwrap();
    assert_eq!(&used[..], key.public_key().as_slice());
    let mut restored = Node::with_store(Identity::from_secret_bytes(&seed), node.store.clone());
    restored.set_time(1001);
    assert!(restored.directory.kem_prekey(&peer_address, 1001).is_none());
    assert!(restored.peer_supports_pq(&peer_address));
    assert_eq!(restored.kem_key_for(&peer_address).unwrap(), Some(used));
}

#[test]
fn deleting_a_session_drops_its_keys_and_keeps_the_mark() {
    let (mut alice, bob) = hybrid_pair();
    let dst = bob.address();
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"first".to_vec())
        .unwrap()
        .unwrap();
    alice.dispatch_content(dst, sealed, false, None).unwrap();
    assert!(alice.pq_init(&dst, &alice.held_copies[0].ek_pub).is_some());
    let ek_pub = alice.held_copies[0].ek_pub;

    alice.delete_session(&dst).unwrap();
    alice.directory = super::Directory::new();

    assert!(alice.pq_init(&dst, &ek_pub).is_none());
    assert!(!alice.envelope_keys.contains_key(&dst));
    assert!(alice.peer_supports_pq(&dst));
    assert!(alice.kem_key_for(&dst).unwrap().is_some());
}

#[test]
fn an_unanswered_hybrid_handshake_restarts_once_the_peer_has_dropped_its_key() {
    let (mut alice, bob) = hybrid_pair();
    let dst = bob.address();
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"first".to_vec())
        .unwrap()
        .unwrap();
    alice.dispatch_content(dst, sealed, false, None).unwrap();
    assert!(!alice.pq_init_outlived(&dst));
    alice.now_ms = PREKEY_EPOCH_MS / 2;
    let repeated = alice
        .session_payload(&dst, "text/plain".into(), b"retry".to_vec())
        .unwrap()
        .unwrap();
    alice.dispatch_content(dst, repeated, false, None).unwrap();
    alice.now_ms = PREKEY_EPOCH_MS * (PREKEY_EPOCH_WINDOW + 1);
    assert!(alice.pq_init_outlived(&dst));
}

fn pump_nodes(alice: &mut Node, bob: &mut Node) {
    for _ in 0..100 {
        let from_alice = alice.drain_outgoing();
        let from_bob = bob.drain_outgoing();
        if from_alice.is_empty() && from_bob.is_empty() {
            break;
        }
        for (_, bytes) in from_alice {
            bob.handle(super::BearerEvent::Data(1, bytes));
        }
        for (_, bytes) in from_bob {
            alice.handle(super::BearerEvent::Data(1, bytes));
        }
    }
}

#[test]
fn hybrid_first_contact_arrives_over_link_on_both_envelopes() {
    for private in [false, true] {
        let (mut alice, mut bob) = hybrid_pair();
        advertise_to(&alice, &mut bob, false);
        alice.handle(super::BearerEvent::Connected(1, super::Role::Initiator));
        bob.handle(super::BearerEvent::Connected(1, super::Role::Responder));
        pump_nodes(&mut alice, &mut bob);
        let body = b"hybrid over link".to_vec();
        if private {
            alice
                .send_message(bob.address(), "text/plain".into(), body.clone(), false)
                .unwrap();
        } else {
            alice
                .send_message_traced(bob.address(), "text/plain".into(), body.clone(), false)
                .unwrap();
        }
        pump_nodes(&mut alice, &mut bob);
        assert!(bob.inbox_items().iter().any(|item| item.body == body));
        assert!(bob.current_session_is_pq(&alice.address()));
    }
}

fn hybrid_pair() -> (Node, Node) {
    let mut alice = Node::new(Identity::generate());
    let bob = Node::new(Identity::generate());
    alice.pq_sessions_enabled = true;
    let prekey = Advert::publish(
        &bob.identity,
        AdvertKind::PreKey {
            spk_pub: bob.prekey.public,
            spk_sig: bob.prekey.sig.to_vec(),
            opks: bob.opk_batch.publics.clone(),
            opk_sig: bob.opk_batch.sig.to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    let kem = pq::KemPreKey::derive(&bob.identity, 0);
    let kem_advert = Advert::publish(
        &bob.identity,
        AdvertKind::KemPreKey {
            ek: kem.public_key().to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        2,
    )
    .unwrap();
    alice.publish(prekey);
    alice.publish(kem_advert);
    (alice, bob)
}

#[test]
fn hybrid_first_copy_is_committed_and_repeated_after_sender_restart() {
    let (mut alice, mut bob) = hybrid_pair();
    let dst = bob.address();
    let from = alice.address();
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"first".to_vec())
        .unwrap()
        .unwrap();
    let (ek_pub, ct) = match &sealed.payload {
        super::Payload::SessionInitPq {
            ek_pub,
            opk_id: Some(_),
            kem_ct,
            ..
        } => (*ek_pub, kem_ct.clone()),
        _ => panic!("expected hybrid first copy with an OPK"),
    };
    let payload = sealed.payload.clone();
    let bundle = alice.traced_content_bundle(dst, &payload, false).unwrap();
    alice.dispatch_content(dst, sealed, false, None).unwrap();
    bob.stage_inbound_message(&bundle, from, payload, true, false)
        .unwrap();
    assert_eq!(bob.inbox_items()[0].body, b"first");
    assert!(bob.peer_supports_pq(&from));

    let seed = alice.identity.to_secret_bytes();
    let mut alice = Node::with_store(Identity::from_secret_bytes(&seed), alice.store.clone());
    let repeated = alice
        .session_payload(&dst, "text/plain".into(), b"second".to_vec())
        .unwrap()
        .unwrap();
    match repeated.payload {
        super::Payload::SessionInitPq {
            ek_pub: repeated_ek,
            kem_ct,
            ..
        } => {
            assert_eq!(repeated_ek, ek_pub);
            assert_eq!(kem_ct, ct);
        }
        _ => panic!("expected repeated hybrid first contact"),
    }
}

#[test]
fn hybrid_second_copy_opens_after_recipient_restart() {
    let (mut alice, bob) = hybrid_pair();
    let from = alice.address();
    let dst = bob.address();
    let seed = bob.identity.to_secret_bytes();
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"after restart".to_vec())
        .unwrap()
        .unwrap();
    let first_ct = match &sealed.payload {
        super::Payload::SessionInitPq {
            kem_ct,
            opk_id: Some(_),
            ..
        } => kem_ct.clone(),
        _ => panic!("expected hybrid first copy"),
    };
    alice.dispatch_content(dst, sealed, false, None).unwrap();
    let copy = alice.held_copies.first().unwrap();
    let init = alice.pq_init(&dst, &copy.ek_pub).unwrap();
    assert_eq!(init.ciphertext, first_ct);
    let payload = Node::<super::MemoryStore>::pq_payload(
        Some(&init),
        copy.ek_pub,
        copy.spk_pub,
        None,
        copy.msg.clone(),
    );
    let bundle = alice.traced_content_bundle(dst, &payload, false).unwrap();

    let mut restarted = Node::with_store(Identity::from_secret_bytes(&seed), bob.store.clone());
    restarted
        .stage_inbound_message(&bundle, from, payload, true, false)
        .unwrap();
    assert_eq!(restarted.inbox_items()[0].body, b"after restart");
    assert!(restarted.peer_supports_pq(&from));
}

#[test]
fn hybrid_outbound_batch_failure_preserves_custody_and_metadata() {
    use super::tests::FaultStore;
    use super::{KvMutation, Payload};
    use crate::store::Store;

    fn reject_delivery(mutations: &[KvMutation]) -> bool {
        mutations
            .iter()
            .any(|mutation| matches!(mutation, KvMutation::PutBundle { .. }))
    }

    let (_, bob) = hybrid_pair();
    let mut alice = Node::with_store(Identity::generate(), FaultStore::default());
    alice.pq_sessions_enabled = true;
    let prekey = Advert::publish(
        &bob.identity,
        AdvertKind::PreKey {
            spk_pub: bob.prekey.public,
            spk_sig: bob.prekey.sig.to_vec(),
            opks: bob.opk_batch.publics.clone(),
            opk_sig: bob.opk_batch.sig.to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    let key = pq::KemPreKey::derive(&bob.identity, 0);
    let kem_advert = Advert::publish(
        &bob.identity,
        AdvertKind::KemPreKey {
            ek: key.public_key().to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        2,
    )
    .unwrap();
    alice.publish(prekey);
    alice.publish(kem_advert);
    let dst = bob.address();
    let before = alice.store.get_kv(&Node::<FaultStore>::pq_peer_key(&dst));
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"atomic".to_vec())
        .unwrap()
        .unwrap();
    assert!(matches!(&sealed.payload, Payload::SessionInitPq { .. }));
    alice.store.fail_batch_if = Some(reject_delivery);
    assert!(alice.dispatch_content(dst, sealed, false, None).is_err());
    assert!(!alice.sessions.contains_key(&dst));
    assert!(alice.held_copies.is_empty());
    assert_eq!(
        alice.store.get_kv(&Node::<FaultStore>::pq_peer_key(&dst)),
        before
    );
}

#[test]
fn hybrid_inbox_batch_failure_keeps_ratchet_and_metadata_uncommitted() {
    use super::tests::FaultStore;
    use super::{KvMutation, Payload};
    use crate::store::Store;

    fn reject_pq(mutations: &[KvMutation]) -> bool {
        mutations.iter().any(|mutation| {
            matches!(mutation, KvMutation::Put { key, .. } if key.starts_with("session-pq/"))
        })
    }

    let (mut alice, bob) = hybrid_pair();
    let dst = bob.address();
    let from = alice.address();
    let sealed = alice
        .session_payload(&dst, "text/plain".into(), b"atomic".to_vec())
        .unwrap()
        .unwrap();
    assert!(matches!(&sealed.payload, Payload::SessionInitPq { .. }));
    let payload = sealed.payload.clone();
    let bundle = alice.traced_content_bundle(dst, &payload, false).unwrap();
    let mut receiver = Node::with_store(
        Identity::from_secret_bytes(&bob.identity.to_secret_bytes()),
        FaultStore::default(),
    );
    receiver.opk_secrets = bob.opk_secrets.clone();
    receiver.store.fail_batch_if = Some(reject_pq);
    assert!(receiver
        .stage_inbound_message(&bundle, from, payload.clone(), true, false)
        .is_err());
    assert!(!receiver.peer_supports_pq(&from));
    assert!(!receiver.sessions.contains_key(&from));
    assert!(receiver.inbox_items().is_empty());
    assert!(receiver
        .store
        .get_kv(&Node::<FaultStore>::session_kv_key(&from))
        .is_none());
    receiver.store.fail_batch_if = None;
    receiver
        .stage_inbound_message(&bundle, from, payload, true, false)
        .unwrap();
    assert_eq!(receiver.inbox_items()[0].body, b"atomic");
    assert!(receiver.peer_supports_pq(&from));
}

fn advertise_to<S: super::Store>(publisher: &Node, receiver: &mut Node<S>, kem: bool) {
    let prekey = Advert::publish(
        &publisher.identity,
        AdvertKind::PreKey {
            spk_pub: publisher.prekey.public,
            spk_sig: publisher.prekey.sig.to_vec(),
            opks: publisher.opk_batch.publics.clone(),
            opk_sig: publisher.opk_batch.sig.to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    receiver.publish(prekey);
    if kem {
        let key = pq::KemPreKey::derive(&publisher.identity, 0);
        receiver.publish(
            Advert::publish(
                &publisher.identity,
                AdvertKind::KemPreKey {
                    ek: key.public_key().to_vec(),
                },
                0,
                super::PREKEY_TTL_MS,
                2,
            )
            .unwrap(),
        );
    }
}

fn make_message(
    sender: &mut Node,
    recipient: &Node,
    body: &[u8],
) -> (super::Bundle, super::Payload) {
    let dst = recipient.address();
    let sealed = sender
        .session_payload(&dst, "text/plain".into(), body.to_vec())
        .unwrap()
        .unwrap();
    let payload = sealed.payload.clone();
    let bundle = sender.traced_content_bundle(dst, &payload, false).unwrap();
    sender.dispatch_content(dst, sealed, false, None).unwrap();
    (bundle, payload)
}

#[test]
fn simultaneous_hybrid_first_contacts_converge() {
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::new(Identity::generate());
    alice.pq_sessions_enabled = true;
    bob.pq_sessions_enabled = true;
    advertise_to(&bob, &mut alice, true);
    advertise_to(&alice, &mut bob, true);
    let (a_bundle, a_payload) = make_message(&mut alice, &bob, b"alice");
    let (b_bundle, b_payload) = make_message(&mut bob, &alice, b"bob");
    bob.stage_inbound_message(&a_bundle, alice.address(), a_payload, true, false)
        .unwrap();
    alice
        .stage_inbound_message(&b_bundle, bob.address(), b_payload, true, false)
        .unwrap();
    assert_eq!(
        alice.sessions[&bob.address()].established_by,
        bob.sessions[&alice.address()].established_by
    );
    assert!(alice.current_session_is_pq(&bob.address()));
    assert!(bob.current_session_is_pq(&alice.address()));
    let (reply, payload) = make_message(&mut alice, &bob, b"converged");
    bob.stage_inbound_message(&reply, alice.address(), payload, true, false)
        .unwrap();
    assert!(bob
        .inbox_items()
        .iter()
        .any(|item| item.body == b"converged"));
}

#[test]
fn classical_session_upgrades_and_accepts_old_inflight_message() {
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::new(Identity::generate());
    // The chat starts while both run a build from before the cutoff.
    alice.predates_cutoff = true;
    bob.predates_cutoff = true;
    advertise_to(&bob, &mut alice, false);
    advertise_to(&alice, &mut bob, false);
    let (first, payload) = make_message(&mut alice, &bob, b"classical");
    assert!(matches!(&payload, super::Payload::SessionInit { .. }));
    bob.stage_inbound_message(&first, alice.address(), payload, true, false)
        .unwrap();
    let (answer, payload) = make_message(&mut bob, &alice, b"answer");
    alice
        .stage_inbound_message(&answer, bob.address(), payload, true, false)
        .unwrap();
    let (old, old_payload) = make_message(&mut alice, &bob, b"old in flight");
    let (expired, expired_payload) = make_message(&mut alice, &bob, b"too late");
    assert!(matches!(
        &old_payload,
        super::Payload::SessionMessage { .. }
    ));

    alice.predates_cutoff = false;
    bob.predates_cutoff = false;
    alice.pq_sessions_enabled = true;
    advertise_to(&bob, &mut alice, true);
    let (upgrade, pq_payload) = make_message(&mut alice, &bob, b"upgraded");
    assert!(matches!(&pq_payload, super::Payload::SessionInitPq { .. }));
    bob.stage_inbound_message(&upgrade, alice.address(), pq_payload, true, false)
        .unwrap();
    assert!(bob.current_session_is_pq(&alice.address()));
    let seed = bob.identity.to_secret_bytes();
    let mut bob = Node::with_store(Identity::from_secret_bytes(&seed), bob.store.clone());
    bob.stage_inbound_message(&old, alice.address(), old_payload, true, false)
        .unwrap();
    assert!(bob
        .inbox_items()
        .iter()
        .any(|item| item.body == b"old in flight"));
    bob.tick(PREKEY_EPOCH_MS + 1);
    assert!(bob.pq_fallback(&alice.address()).is_none());
    assert!(bob.pq_next_expiry.is_none());
    assert!(bob
        .stage_inbound_message(&expired, alice.address(), expired_payload, true, false)
        .is_err());
}

#[test]
fn marked_peer_classical_initiation_is_delivered_without_adoption() {
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::new(Identity::generate());
    alice.predates_cutoff = true;
    advertise_to(&bob, &mut alice, false);
    let (bundle, payload) = make_message(&mut alice, &bob, b"legacy first contact");
    advertise_to(&alice, &mut bob, true);
    assert!(bob.peer_supports_pq(&alice.address()));
    bob.stage_inbound_message(&bundle, alice.address(), payload, true, false)
        .unwrap();
    assert!(bob
        .inbox_items()
        .iter()
        .any(|item| item.body == b"legacy first contact"));
    assert!(!bob.sessions.contains_key(&alice.address()));
}

#[test]
fn old_session_layout_loads_without_pq_metadata() {
    use crate::store::Store;

    let mut alice = Node::new(Identity::generate());
    let bob = Node::new(Identity::generate());
    alice.predates_cutoff = true;
    advertise_to(&bob, &mut alice, false);
    let _ = make_message(&mut alice, &bob, b"classic");
    let peer = bob.address();
    let seed = alice.identity.to_secret_bytes();
    let mut store = alice.store.clone();
    let old = postcard::to_allocvec(&alice.sessions[&peer]).unwrap();
    store.put_kv(&Node::<super::MemoryStore>::session_kv_key(&peer), old);
    let mut restored = Node::with_store(Identity::from_secret_bytes(&seed), store);
    assert!(restored.sessions.contains_key(&peer));
    assert!(!restored.peer_supports_pq(&peer));
    let sealed = restored
        .session_payload(&peer, "text/plain".into(), b"again".to_vec())
        .unwrap()
        .unwrap();
    assert!(matches!(sealed.payload, super::Payload::SessionInit { .. }));
}

#[test]
fn marked_peer_without_retained_key_queues_and_legacy_peer_still_works() {
    let (mut alice, bob) = hybrid_pair();
    let dst = bob.address();
    alice.kem_key_for(&dst).unwrap();
    alice.directory = super::Directory::new();
    advertise_to(&bob, &mut alice, false);
    let id = alice
        .send_message_traced(dst, "text/plain".into(), b"wait".to_vec(), false)
        .unwrap();
    assert!(alice
        .pending_content
        .iter()
        .any(|item| item.display_id == id));
    assert!(!alice.sessions.contains_key(&dst));

    let mut legacy = Node::new(Identity::generate());
    legacy.predates_cutoff = true;
    advertise_to(&bob, &mut legacy, false);
    let sealed = legacy
        .session_payload(&dst, "text/plain".into(), b"legacy".to_vec())
        .unwrap()
        .unwrap();
    assert!(matches!(sealed.payload, super::Payload::SessionInit { .. }));
}

/// Whether `node` can still open a KEM ciphertext made for the prekey `id`.
fn has_kem_prekey(node: &Node, id: &[u8; 8]) -> bool {
    node.find_kem_prekey(|key| (key.id() == *id).then_some(()))
        .is_some()
}
