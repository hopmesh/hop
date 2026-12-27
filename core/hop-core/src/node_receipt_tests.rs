//! What the sender's app is told about a message it sent, and what it takes for the receipt to
//! land on the id that app holds, across a restart of either app.

use super::first_contact_tests::World;
use super::prekey_gossip_tests::{ALICE, BOB, RELAY};
use super::*;

/// Both phones have sent and read a message, so neither has a first contact open.
pub(super) fn acquainted() -> World {
    let mut w = World::new();
    w.send_quietly(ALICE, BOB, b"hello");
    w.pass(2);
    assert_eq!(w.read(BOB), [b"hello".to_vec()]);
    w.send_quietly(BOB, ALICE, b"hello back");
    w.pass(2);
    assert_eq!(w.read(ALICE), [b"hello back".to_vec()]);
    assert!(w.nodes[ALICE].first_contacts.is_empty());
    w
}

/// Give a node `count` private bundles between strangers to carry, as a relay holds, or a phone
/// that has been among people.
pub(super) fn carry(node: &mut Node, count: usize) {
    for _ in 0..count {
        let away = Identity::generate();
        let wrapped = Payload::Private {
            sender: Identity::generate().address(),
            inner: Box::new(Payload::Ack {
                for_bundle_id: [0; 32],
                status: 0,
                delivery_hops: 1,
                delivery_ms: 1,
                proof: None,
            }),
        };
        let bundle = Bundle::create_private(
            &away.address(),
            &away.derive_prekey_epoch(0).public,
            &wrapped,
            Some(crypto::mailbox_route(&crypto::mailbox_tag(
                &away.address(),
                MAILBOX_EPOCH,
            ))),
            BundleOpts {
                created_at: private_created_at(node.now_ms),
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(node.ingest(bundle), IngestOutcome::Held);
    }
}

#[test]
fn a_restart_of_the_recipient_never_costs_a_running_sender_its_receipt() {
    for first_contact in [false, true] {
        for stage in 0..5 {
            let mut w = if first_contact {
                World::new()
            } else {
                acquainted()
            };
            carry(&mut w.nodes[RELAY], 64);
            let id = match stage {
                // Closed as the message is sent.
                0 => {
                    w.close(BOB);
                    let id = w.send(ALICE, BOB, b"now");
                    w.open(BOB);
                    id
                }
                // Dies with the message staged and not taken.
                1 => {
                    let id = w.send(ALICE, BOB, b"now");
                    w.restart(BOB);
                    id
                }
                // Takes the message without a link, dies with the receipts still in its store.
                2 => {
                    let id = w.send(ALICE, BOB, b"now");
                    w.drop_link(BOB);
                    assert_eq!(w.read(BOB), [b"now".to_vec()]);
                    w.restart(BOB);
                    id
                }
                // Takes it before it has heard Alice's prekey: a vaccine and no ACK.
                3 => {
                    w.close(BOB);
                    let id = w.send(ALICE, BOB, b"now");
                    w.open(BOB);
                    w.nodes[BOB].directory = Directory::new();
                    id
                }
                // Two restarts in a row.
                _ => {
                    w.close(BOB);
                    let id = w.send(ALICE, BOB, b"now");
                    w.open(BOB);
                    w.restart(BOB);
                    id
                }
            };
            let case = format!("stage {stage}, first contact {first_contact}");
            let mut got = w.read(BOB);
            w.pass(5);
            got.extend(w.read(BOB));
            w.pass(5);
            assert!(w.delivered(ALICE, &id), "{case}");
            assert_eq!(w.nodes[ALICE].pending_count(), 0, "{case}");
            if stage != 2 {
                assert_eq!(got, [b"now".to_vec()], "{case}");
            }
        }
    }
}
