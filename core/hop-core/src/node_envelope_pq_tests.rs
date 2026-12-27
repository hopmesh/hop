use super::{Advert, AdvertKind, BearerEvent, Node, Payload, Role};
use crate::crypto::{self, Identity};
use crate::pq;
use crate::store::Store;

fn advertise(publisher: &Node, receiver: &mut Node) {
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
    let kem = pq::KemPreKey::derive(&publisher.identity, 0);
    let kem = Advert::publish(
        &publisher.identity,
        AdvertKind::KemPreKey {
            ek: kem.public_key().to_vec(),
        },
        0,
        super::PREKEY_TTL_MS,
        2,
    )
    .unwrap();
    receiver.publish(prekey);
    receiver.publish(kem);
}

fn pump(alice: &mut Node, bob: &mut Node) {
    for _ in 0..100 {
        let from_alice = alice.drain_outgoing();
        let from_bob = bob.drain_outgoing();
        if from_alice.is_empty() && from_bob.is_empty() {
            break;
        }
        for (_, bytes) in from_alice {
            bob.handle(BearerEvent::Data(1, bytes));
        }
        for (_, bytes) in from_bob {
            alice.handle(BearerEvent::Data(1, bytes));
        }
    }
}

fn say(from: &mut Node, to: &mut Node, body: &[u8], alice_first: bool) {
    from.send_message(to.address(), "text/plain".into(), body.to_vec(), true)
        .unwrap();
    if alice_first {
        pump(from, to);
    } else {
        pump(to, from);
    }
    assert!(to.inbox_items().iter().any(|item| item.body == body));
}

/// Two hybrid nodes on one link after a message each way.
fn answered_pair() -> (Node, Node) {
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::new(Identity::generate());
    alice.pq_sessions_enabled = true;
    bob.pq_sessions_enabled = true;
    advertise(&bob, &mut alice);
    advertise(&alice, &mut bob);
    alice.handle(BearerEvent::Connected(1, Role::Initiator));
    bob.handle(BearerEvent::Connected(1, Role::Responder));
    pump(&mut alice, &mut bob);
    say(&mut alice, &mut bob, b"one", true);
    say(&mut bob, &mut alice, b"two", false);
    (alice, bob)
}

fn private_bundle(from: &mut Node, to: &Node) -> super::Bundle {
    let inner = Payload::SessionReset;
    from.private_content_bundle(to.address(), to.prekey.public, inner, false)
        .unwrap()
}

#[test]
fn repeated_recognition_in_one_receive_pass_reuses_the_match() {
    let mut alice = Node::new(Identity::generate());
    let bob = Node::new(Identity::generate());
    advertise(&bob, &mut alice);
    let bundle = private_bundle(&mut alice, &bob);
    bob.pq_receive_link.set(Some(1));
    assert!(bob.envelope_match(&bundle).is_some());
    let first = bob.pq_trials.borrow().total;
    assert!(first > 0);
    assert!(bob.envelope_match(&bundle).is_some());
    assert_eq!(bob.pq_trials.borrow().total, first);
}

#[test]
fn answered_session_uses_an_envelope_a_relay_token_cannot_open() {
    let (mut alice, bob) = answered_pair();
    let bundle = private_bundle(&mut alice, &bob);

    assert!(!bob
        .spk_secrets
        .values()
        .any(|secret| bundle.recognized_by(secret)));
    assert!(bob.recognizes(&bundle));
    assert!(!alice.recognizes(&bundle), "the token has a direction");
    assert!(matches!(
        bob.open_addressed(&bundle),
        Ok(Payload::Private { sender, .. }) if sender == alice.address()
    ));
    assert!(bundle.open(&bob.identity).is_err());
    bundle.verify().unwrap();

    // What a vaccine reveals still lets a relay find and drop its copy, and opens nothing.
    let token = bob.vaccine_token_for(&bundle).unwrap();
    let header = bundle.inner.private.as_ref().unwrap();
    let content_id = bundle.private_content_id().unwrap();
    assert_eq!(
        crypto::recognition_tag_from_shared(&token, &content_id),
        header.tag
    );
    assert!(pq::open_envelope(&token, &alice.address(), &bundle.inner.payload).is_err());
    assert_eq!(bob.true_hops(&bundle), 0);

    let classical = super::Bundle::create_private(
        &bob.address(),
        &bob.prekey.public,
        &Payload::Private {
            sender: alice.address(),
            inner: Box::new(Payload::SessionReset),
        },
        None,
        Default::default(),
    )
    .unwrap();
    assert_eq!(
        bundle.inner.payload.ciphertext.len(),
        classical.inner.payload.ciphertext.len()
    );
}

#[test]
fn acked_messages_flow_both_ways_after_the_reply() {
    let (mut alice, mut bob) = answered_pair();
    assert!(alice.envelope_send_key(&bob.address()).is_some());
    assert_eq!(
        alice.envelope_send_key(&bob.address()),
        bob.envelope_send_key(&alice.address())
    );
    accept_all(&mut alice);
    accept_all(&mut bob);
    pump(&mut alice, &mut bob);
    say(&mut alice, &mut bob, b"three", true);
    accept_all(&mut bob);
    pump(&mut alice, &mut bob);
    assert!(alice.pending.is_empty(), "the envelope ACK proof clears");
    say(&mut bob, &mut alice, b"four", false);
    accept_all(&mut alice);
    pump(&mut alice, &mut bob);
    assert!(bob.pending.is_empty());
}

/// Take every waiting message, which is what releases its deferred ACK.
fn accept_all(node: &mut Node) {
    let ids: Vec<_> = node.inbox_items().iter().map(|item| item.id).collect();
    for id in ids {
        node.accept_inbox(&id).unwrap();
    }
}

#[test]
fn an_unanswered_initiator_keeps_the_classical_envelope() {
    let mut alice = Node::new(Identity::generate());
    let bob = Node::new(Identity::generate());
    alice.pq_sessions_enabled = true;
    advertise(&bob, &mut alice);
    alice
        .send_message(bob.address(), "text/plain".into(), b"hello".to_vec(), false)
        .unwrap();
    assert!(alice.envelope_send_key(&bob.address()).is_none());
}

#[test]
fn envelope_recognition_survives_restart_and_expires_with_replaced_keys() {
    let (mut alice, bob) = answered_pair();
    let bundle = private_bundle(&mut alice, &bob);
    let seed = bob.identity.to_secret_bytes();
    let mut restarted = Node::with_store(Identity::from_secret_bytes(&seed), bob.store.clone());
    assert!(restarted.recognizes(&bundle));
    assert!(restarted.open_addressed(&bundle).is_ok());

    // A new handshake replaces the key: what was in flight still opens, until the window ends.
    let peer = alice.address();
    alice.delete_session(&restarted.address()).unwrap();
    let init = super::node_session_pq::PqInit {
        ephemeral: [7; 32],
        id: [0; 8],
        ciphertext: Vec::new(),
        envelope: Some([9; 32]),
    };
    let mutation = restarted.pq_inbound_mutation(&peer, init, true).unwrap();
    restarted.store.apply_kv_batch(&[mutation]).unwrap();
    restarted.reload_envelope_keys(&peer);
    assert!(restarted.recognizes(&bundle));
    restarted.tick(super::PREKEY_EPOCH_MS + 2);
    assert!(!restarted.recognizes(&bundle));
}

#[test]
#[ignore = "measurement, run by hand"]
fn measure_recognition_at_the_session_cap() {
    let (mut alice, mut bob) = answered_pair();
    let bundle = private_bundle(&mut alice, &bob);
    bob.envelope_keys.clear();
    for n in 0..4096u32 {
        let mut peer = [0u8; 32];
        peer[..4].copy_from_slice(&n.to_le_bytes());
        bob.envelope_keys.insert(peer, vec![[1; 32]]);
    }
    let started = std::time::Instant::now();
    for _ in 0..100 {
        assert!(!bob.recognizes(std::hint::black_box(&bundle)));
    }
    println!("miss at 4096 sessions: {:?}", started.elapsed() / 100);
}
