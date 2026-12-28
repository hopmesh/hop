//! Record today, break X25519 later: what a holder of every X25519 private scalar, and of nothing
//! else, can read from the bundles a relay carried. The classical run shows the reader works.

use super::Node;
use crate::bundle::{Bundle, Payload};
use crate::crypto::{self, Identity};
use crate::discover::{Advert, AdvertKind};
use crate::pq::KemPreKey;
use crate::session::Session;
use crate::store::Store;

const TEXT: &[u8] = b"harvest-secret-text";
const ARGS: &[u8] = b"harvest-secret-args";

fn publish(node: &Node, to: &mut Node, kem: bool) {
    let prekey = AdvertKind::PreKey {
        spk_pub: node.prekey.public,
        spk_sig: node.prekey.sig.to_vec(),
        opks: node.opk_batch.publics.clone(),
        opk_sig: node.opk_batch.sig.to_vec(),
    };
    to.publish(Advert::publish(&node.identity, prekey, 0, 60_000_000, 1).unwrap());
    if kem {
        let ek = KemPreKey::derive(&node.identity, 0).public_key().to_vec();
        to.publish(
            Advert::publish(
                &node.identity,
                AdvertKind::KemPreKey { ek },
                0,
                60_000_000,
                2,
            )
            .unwrap(),
        );
    }
}

/// What the harvester can do with one recorded bundle: it holds the recipient's address, signed
/// prekey and one-time prekey scalars, but neither the identity seed nor any ML-KEM secret.
#[derive(Default)]
struct Read {
    recognized: bool,
    sender: Option<[u8; 32]>,
    text: bool,
    args: bool,
}

fn harvest(bundle: &Bundle, victim: &Node) -> Read {
    let mut read = Read {
        recognized: victim
            .spk_secrets
            .values()
            .any(|secret| bundle.recognized_by(secret)),
        ..Default::default()
    };
    let identity = &victim.identity;
    let Ok(payload) = bundle.open(identity) else {
        return read;
    };
    let (sender, inner) = match payload {
        Payload::Private { sender, inner } => (sender, *inner),
        other => (bundle.inner.src, other),
    };
    read.sender = Some(sender);
    match inner {
        Payload::ServiceRequest { args, .. } => read.args = args == ARGS,
        Payload::SessionInit {
            ek_pub,
            spk_pub,
            opk_id,
            msg,
        }
        | Payload::SessionInitPq {
            ek_pub,
            spk_pub,
            opk_id,
            msg,
            ..
        } => {
            let opk = opk_id.and_then(|id| victim.opk_secrets.get(&id));
            for spk in victim.spk_secrets.values().map(|spk| **spk) {
                let root =
                    crypto::x3dh_respond(identity, &spk, opk.map(|opk| &**opk), &sender, &ek_pub)
                        .unwrap();
                if let Ok(plain) = Session::init_responder(root, spk, spk_pub).decrypt(&msg) {
                    read.text |= plain.windows(TEXT.len()).any(|w| w == TEXT);
                }
            }
        }
        _ => {}
    }
    read
}

/// A first contact each way of sending, and a service call, as recorded off the sender.
fn record(hybrid: bool) -> (Node, [u8; 32], Vec<Bundle>) {
    let mut alice = Node::new(Identity::generate());
    let bob = Node::new(Identity::generate());
    // A classical recording can only come from a build from before the cutoff.
    alice.predates_cutoff = !hybrid;
    // A service call needs a real clock.
    alice.tick(1_000);
    publish(&bob, &mut alice, hybrid);
    let private = alice
        .send_message(bob.address(), "text/plain".into(), TEXT.to_vec(), false)
        .unwrap();
    let call = alice
        .send_service_request(bob.address(), "svc".into(), "m".into(), ARGS.to_vec())
        .unwrap();
    let mut recorded = vec![
        alice.store.get(&private).unwrap(),
        alice.store.get(&call).unwrap(),
    ];
    // The traced form of a first contact, from a second sender so it opens its own session.
    let mut carol = Node::new(Identity::generate());
    carol.predates_cutoff = !hybrid;
    publish(&bob, &mut carol, hybrid);
    let traced = carol
        .send_message_traced(bob.address(), "text/plain".into(), TEXT.to_vec(), false)
        .unwrap();
    recorded.push(carol.store.get(&traced).unwrap());
    (bob, alice.address(), recorded)
}

#[test]
fn a_classical_recording_is_readable_once_x25519_breaks() {
    let (bob, alice, recorded) = record(false);
    let [private, call, traced] = [0, 1, 2].map(|i| harvest(&recorded[i], &bob));
    assert!(private.recognized && private.text);
    assert_eq!(private.sender, Some(alice));
    assert!(call.args);
    assert!(traced.text);
}

#[test]
fn a_hybrid_recording_stays_closed_when_only_x25519_breaks() {
    let (bob, _, recorded) = record(true);
    let [private, call, traced] = [0, 1, 2].map(|i| harvest(&recorded[i], &bob));
    assert!(!private.recognized, "the tag does not name the recipient");
    assert!(private.sender.is_none() && !private.text);
    assert!(call.sender.is_none() && !call.args);
    // A traced bundle names both ends in the clear by design; its text stays closed.
    assert!(!traced.text);
    // And the intended recipient does read all of it.
    for bundle in &recorded[..2] {
        assert!(bob.open_addressed(bundle).is_ok());
    }
}
