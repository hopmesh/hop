//! An attacker who can break Curve25519 holds every Ed25519 and X25519 private key but no seed,
//! so it holds no ML-DSA key. Here that attacker is a second node built from the victim's seed
//! that has never been given anything the ML-DSA key would sign: whatever it emits is what a
//! broken Ed25519 key alone can produce.
//!
//! Each attack is first run against a peer that never learned the victim's card, where it must
//! work (so the test can fail), and then against a peer that pinned it, where it must not.

use super::*;
use crate::pq_identity;
use crate::wire_pq::HybridSignature;

const NOW: u64 = 1_700_000_000_000;

struct Party {
    seed: Vec<u8>,
    node: Node,
}

impl Party {
    fn new() -> Self {
        let seed = Identity::generate().to_secret_bytes().to_vec();
        let mut node = Node::new(Identity::from_secret_bytes(
            seed.as_slice().try_into().unwrap(),
        ));
        node.tick(NOW);
        Self { seed, node }
    }

    fn identity(&self) -> Identity {
        Identity::from_secret_bytes(self.seed.as_slice().try_into().unwrap())
    }

    /// What someone holding this party's elliptic-curve keys can build: a node that signs as it,
    /// with no card of anyone's.
    fn impostor(&self) -> Node {
        let mut node = Node::new(self.identity());
        node.tick(NOW);
        node
    }
}

/// `who` scanned `other`'s code and then received its card, as an ordinary exchange leaves it.
fn pin(who: &mut Node, other: &mut Node) {
    who.learn_contact_code(&other.contact_code().unwrap())
        .unwrap();
    let key = crate::pq::KemPreKey::derive(&other.identity, other.prekey_epoch);
    let card = other.make_identity_card(key.public_key()).unwrap();
    who.admit_identity_card(card, true).unwrap();
}

fn call_from(sender: &mut Node, to: &Node) -> Bundle {
    let id = sender
        .send_service_request(to.address(), "door".into(), "open".into(), vec![])
        .unwrap();
    sender.store.get(&id).expect("the call left at once")
}

#[test]
fn a_forged_service_call_needs_more_than_the_curve_keys() {
    let alice = Party::new();
    let mut bob = Party::new().node;
    let mut forger = alice.impostor();
    forger.hear_kem_of(&bob);
    let forged = call_from(&mut forger, &bob);

    let mut unpinned = Party::new().node;
    let mut forger_elsewhere = alice.impostor();
    forger_elsewhere.hear_kem_of(&unpinned);
    let baseline = call_from(&mut forger_elsewhere, &unpinned);
    unpinned.process_bundle(LOCAL_LINK, baseline);
    assert_eq!(unpinned.take_service_requests().len(), 1);

    let mut real = alice.impostor();
    pin(&mut bob, &mut real);
    bob.process_bundle(LOCAL_LINK, forged);
    assert!(bob.take_service_requests().is_empty());
}

#[test]
fn a_signature_under_another_ml_dsa_key_is_refused() {
    let alice = Party::new();
    let mut bob = Party::new().node;
    let attacker = Identity::generate();
    let mut real = alice.impostor();
    pin(&mut bob, &mut real);

    let inner = postcard::to_allocvec(&Payload::ServiceRequest {
        service: "door".into(),
        method: "open".into(),
        args: vec![],
    })
    .unwrap();
    let public = pq_identity::public_key(&alice.identity()).unwrap();
    let signer = pq_identity::address(
        &alice.identity().address(),
        &pq_identity::commitment(&public),
    )
    .unwrap();
    let recipient = bob.own_v2_address().unwrap();
    let bytes = Node::<MemoryStore>::proven_bytes(
        &signer,
        &recipient,
        NOW,
        BundleOpts::default().lifetime_ms,
        &inner,
    );
    let other = pq_identity::sign(&attacker, &bytes).unwrap();
    let forged = Bundle::create_hybrid(
        &alice.identity(),
        Destination::Device(bob.address()),
        &bob.address(),
        crate::pq::KemPreKey::derive(&bob.identity, 0).public_key(),
        &Payload::Proven {
            signer,
            sig: HybridSignature {
                ed25519: alice.identity().sign(&bytes).to_vec(),
                mldsa: other.mldsa.to_vec(),
            },
            inner,
        },
        BundleOpts {
            created_at: NOW,
            ..Default::default()
        },
    )
    .unwrap();
    bob.process_bundle(LOCAL_LINK, forged);
    assert!(bob.take_service_requests().is_empty());
}

#[test]
fn a_forged_first_message_is_refused_by_a_peer_that_scanned_the_sender() {
    let alice = Party::new();
    let mut bob = Party::new().node;
    bob.publish_prekey().unwrap();
    let forge = |to: &Node| {
        let mut forger = alice.impostor();
        inject(&mut forger, to);
        let id = forger
            .send_message_traced(
                to.address(),
                "text/plain".into(),
                b"it's me".to_vec(),
                false,
            )
            .unwrap();
        forger.store.get(&id).expect("sent")
    };

    let mut unpinned = Party::new().node;
    unpinned.publish_prekey().unwrap();
    let baseline = forge(&unpinned);
    unpinned.process_bundle(LOCAL_LINK, baseline);
    assert_eq!(unpinned.inbox_items().len(), 1);

    let mut real = alice.impostor();
    pin(&mut bob, &mut real);
    let forged = forge(&bob);
    bob.process_bundle(LOCAL_LINK, forged);
    assert!(bob.inbox_items().is_empty());
    assert!(!bob.has_session(&alice.identity().address()));
}

#[test]
fn a_forged_service_response_is_not_taken_for_the_answer() {
    let bob = Party::new();
    let mut alice = Party::new().node;
    let mut real = bob.impostor();
    pin(&mut alice, &mut real);
    alice.hear_kem_of(&real);
    let request = alice
        .send_service_request(
            bob.identity().address(),
            "door".into(),
            "open".into(),
            vec![],
        )
        .unwrap();

    let mut forger = bob.impostor();
    forger.hear_kem_of(&alice);
    let id = forger
        .send_service_response(alice.address(), request, 200, b"forged".to_vec())
        .unwrap();
    alice.process_bundle(LOCAL_LINK, forger.store.get(&id).unwrap());
    assert!(alice.take_service_responses().is_empty());
    assert!(alice.outstanding_requests.contains_key(&request));
}

#[test]
fn a_swapped_key_card_or_kem_key_changes_nothing() {
    let alice = Party::new();
    let mut bob = Party::new().node;
    let mut real = alice.impostor();
    pin(&mut bob, &mut real);
    let routing = alice.identity().address();
    let pinned = bob.identity_pin(&routing).unwrap().unwrap();

    // An ML-KEM key of the attacker's, advertised under the victim's Ed25519 signature.
    let theirs = crate::pq::KemPreKey::derive(&Identity::generate(), 0);
    let advert = Advert::publish(
        &alice.identity(),
        AdvertKind::KemPreKey {
            ek: theirs.public_key().to_vec(),
        },
        NOW + 1,
        PREKEY_TTL_MS,
        9,
    )
    .unwrap();
    bob.directory.ingest(advert, NOW + 1).unwrap();
    assert!(bob
        .identity_kem(&routing)
        .is_none_or(|key| key != theirs.public_key()));

    // A card naming the attacker's ML-DSA key, correctly signed by both keys it names.
    let attacker = Identity::generate();
    let public = pq_identity::public_key(&attacker).unwrap();
    let mut card = real.make_identity_card(theirs.public_key()).unwrap();
    card.mldsa_pk = public.to_vec();
    let signed = super::identity::card_bytes(&card).unwrap();
    card.ed_sig = alice.identity().sign(&signed).to_vec();
    card.mldsa_sig = pq_identity::sign(&attacker, &signed)
        .unwrap()
        .mldsa
        .to_vec();
    assert!(bob
        .check_identity_card(&routing, &card, theirs.public_key())
        .is_err());
    assert_eq!(bob.identity_pin(&routing).unwrap().unwrap(), pinned);
    assert!(bob
        .poll_identity_events()
        .unwrap()
        .iter()
        .any(|item| matches!(item.event, super::identity::IdentityEvent::Conflict { .. })));
}

/// Give `node` the prekeys `peer` publishes.
fn inject(node: &mut Node, peer: &Node) {
    let spk = peer.identity.derive_prekey();
    let advert = Advert::publish(
        &peer.identity,
        AdvertKind::PreKey {
            spk_pub: spk.public,
            spk_sig: spk.sig.to_vec(),
            opks: Vec::new(),
            opk_sig: Vec::new(),
        },
        NOW,
        PREKEY_TTL_MS,
        1,
    )
    .unwrap();
    node.directory.ingest(advert, NOW).unwrap();
    node.hear_kem_of(peer);
}
