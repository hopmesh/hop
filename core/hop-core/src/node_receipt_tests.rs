//! What the sender's app is told about a message it sent, and what it takes for the receipt to
//! land on the id that app holds, across a restart of either app.

use super::first_contact_tests::{pair_on_a_faulty_store, World};
use super::prekey_gossip_tests::{ALICE, BOB, RELAY};
use super::tests::pump_pair;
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

/// A new process on what a node's store holds.
fn started_again<S: Store + Clone>(node: &Node<S>) -> Node<S> {
    Node::with_store(
        Identity::from_secret_bytes(&node.identity_secret()),
        node.store.clone(),
    )
}

fn is_delivered<S: Store>(node: &Node<S>, id: &BundleId) -> bool {
    node.message_status(id)
        .is_some_and(|(_, delivered, _, _)| delivered)
}

// --- the recipient's app is restarted, the sender's keeps running ------------------------------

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

// --- the sender's app is restarted -------------------------------------------------------------

#[test]
fn a_private_message_is_shown_delivered_after_the_senders_app_was_restarted() {
    let mut w = acquainted();
    w.close(BOB);
    let id = w.send(ALICE, BOB, b"while you were away");
    w.pass(2);
    w.restart(ALICE);
    assert_eq!(
        w.nodes[ALICE].pending_count(),
        1,
        "the message is still on its way"
    );
    w.open(BOB);
    w.pass(5);
    assert_eq!(w.read(BOB), [b"while you were away".to_vec()]);
    w.pass(5);
    assert!(w.delivered(ALICE, &id));
    assert_eq!(w.nodes[ALICE].pending_count(), 0);
}

fn second_copy_then_restart(traced: bool) {
    let mut w = World::new();
    w.close(BOB);
    let id = if traced {
        w.send_traced(ALICE, BOB, b"first")
    } else {
        w.send(ALICE, BOB, b"first")
    };
    w.pass(5);
    // Bob's new prekey brings the second copy. His app has it and has not taken it yet.
    w.open(BOB);
    w.pass(2);
    assert_eq!(w.nodes[BOB].inbox_items().len(), 1);
    assert!(!w.delivered(ALICE, &id));
    w.restart(ALICE);
    w.pass(2);
    assert_eq!(w.read(BOB), [b"first".to_vec()]);
    w.pass(5);
    assert!(
        w.delivered(ALICE, &id),
        "the receipt lands on the message Alice's app shows"
    );
    assert_eq!(w.nodes[ALICE].pending_count(), 0, "and ends the other copy");
}

#[test]
fn the_receipt_for_a_second_copy_finds_its_message_after_the_senders_app_was_restarted() {
    second_copy_then_restart(false);
}

#[test]
fn and_so_does_the_receipt_for_the_second_copy_of_a_traced_message() {
    second_copy_then_restart(true);
}

#[test]
fn a_message_that_waited_for_a_prekey_is_shown_delivered_after_a_restart() {
    let mut w = acquainted();
    w.close(ALICE);
    w.close(BOB);
    // Alice's app starts with no link and an empty directory, so the message waits for Bob's
    // prekey under a handle of its own, and leaves under another id once she has it.
    w.open_offline(ALICE);
    let id = w.send(ALICE, BOB, b"sent offline");
    assert_eq!(w.nodes[ALICE].pending_content.len(), 1);
    w.dial(ALICE);
    w.pass(2);
    assert!(w.nodes[ALICE].pending_content.is_empty());
    w.restart(ALICE);
    w.open(BOB);
    w.pass(5);
    assert_eq!(w.read(BOB), [b"sent offline".to_vec()]);
    w.pass(5);
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn a_restart_does_not_evict_our_own_undelivered_messages() {
    let mut w = acquainted();
    w.close(BOB);
    let sent: Vec<BundleId> = (0..64)
        .map(|i| w.send(ALICE, BOB, format!("{i:03}").as_bytes()))
        .collect();
    carry(&mut w.nodes[ALICE], DEFAULT_MAX_RELAYED);
    w.restart(ALICE);
    let held = sent
        .iter()
        .filter(|id| w.nodes[ALICE].store.contains(id))
        .count();
    assert_eq!(held, sent.len());
}

#[test]
fn a_receipt_the_app_did_not_live_to_see_is_there_after_a_restart() {
    let mut w = acquainted();
    let id = w.send(ALICE, BOB, b"hello again");
    w.read(BOB);
    w.pass(2);
    assert!(w.delivered(ALICE, &id));
    w.restart(ALICE);
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn a_first_contact_in_a_store_from_before_the_sent_rows_is_still_ours() {
    // Bob's app keeps running without a link, so it can open the first copy.
    let mut w = World::new();
    w.drop_link(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(2);
    // What 0.0.7 leaves: the copy kept back names the first copy and the id the app holds.
    for (key, _) in w.nodes[ALICE].store.list_kv("sent/") {
        w.nodes[ALICE].store.remove_kv(&key);
    }
    w.restart(ALICE);
    assert_eq!(w.nodes[ALICE].pending_count(), 1);
    w.dial(BOB);
    w.pass(3);
    assert_eq!(w.read(BOB), [b"first".to_vec()]);
    w.pass(3);
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn a_process_that_ends_as_the_receipt_comes_finishes_when_it_starts_again() {
    let mut w = World::new();
    w.drop_link(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(2);
    let mut store = w.nodes[ALICE].clone_store();
    w.dial(BOB);
    w.pass(3);
    assert_eq!(w.read(BOB), [b"first".to_vec()]);
    w.pass(3);
    assert!(w.delivered(ALICE, &id));

    // The receipt is the first thing written. This process got no further.
    for (key, row) in w.nodes[ALICE].store.list_kv("sent/") {
        store.put_kv(&key, row);
    }
    let secret = w.nodes[ALICE].identity_secret();
    let mut again = Node::with_store(Identity::from_secret_bytes(&secret), store);
    assert!(is_delivered(&again, &id));
    assert_eq!(again.pending_count(), 0, "it is not sent again");
    assert!(!again.store.contains(&id));
    assert!(
        again.held_copies.is_empty(),
        "and neither is its second copy"
    );
    again.tick(w.now + 1_000);
    assert!(again.store.list_kv("first-contact-copy/").is_empty());
}

#[test]
fn a_receipt_the_store_refused_is_written_at_the_next_tick() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let now = alice.now_ms;
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"hi".to_vec(), true)
        .unwrap();
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    for bundle in bob.take_inbox() {
        bob.read_message(&bundle).unwrap();
        bob.accept_inbox(&bundle.id()).unwrap();
    }
    alice.store.fail_critical_put_prefix = Some("sent/".into());
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    alice.store.fail_critical_put_prefix = None;
    assert!(is_delivered(&alice, &id));
    assert!(!is_delivered(&started_again(&alice), &id));
    alice.tick(now + 1_000);
    assert!(is_delivered(&started_again(&alice), &id));
}

#[test]
fn a_message_never_reaches_the_store_without_its_row() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    alice.store.fail_batch_if = Some(|batch| {
        let bundle = batch
            .iter()
            .any(|change| matches!(change, KvMutation::PutBundle { .. }));
        let row = batch.iter().any(
            |change| matches!(change, KvMutation::Put { key, .. } if key.starts_with("sent/")),
        );
        bundle && !row
    });
    alice
        .send_message(bob.address(), "text/plain".into(), b"hi".to_vec(), true)
        .expect("the row is in the batch that stores the first copy");
    assert_eq!(alice.held_copies.len(), 1);
    assert!(alice.owe_second_copies(bob.address()));
    assert!(
        alice.held_copies.is_empty(),
        "and in the one that stores the second"
    );
    let again = started_again(&alice);
    assert_eq!(again.pending_count(), 2);
    assert_eq!(again.twins.len(), 2);
}

#[test]
fn what_we_keep_about_a_message_ends_with_it() {
    let mut w = acquainted();
    w.send(ALICE, BOB, b"read");
    w.read(BOB);
    w.pass(2);
    w.close(BOB);
    w.send(ALICE, BOB, b"on its way");
    assert_eq!(w.nodes[ALICE].store.list_kv("sent/").len(), 3);
    w.nodes[ALICE].clear_queue();
    assert_eq!(
        w.nodes[ALICE].store.list_kv("sent/").len(),
        1,
        "a cleared queue keeps the receipts"
    );
    let over = w.now + u64::from(w.nodes[ALICE].default_lifetime_ms) + 1;
    w.nodes[ALICE].tick(over);
    assert!(w.nodes[ALICE].store.list_kv("sent/").is_empty());
}

#[test]
fn receipts_nobody_reads_are_bounded() {
    let mut node = Node::new(Identity::generate());
    node.tick(1_800_000_000_000);
    let id = |i: usize| {
        let mut id = [0; 32];
        id[..8].copy_from_slice(&(i as u64).to_be_bytes());
        id
    };
    for i in 0..MAX_KEPT_RECEIPTS + 10 {
        let (message, _) = node
            .sent_with_copy(id(i), id(i), 1_000_000 + i as u32)
            .unwrap();
        node.sent.insert(id(i), message);
        node.record_receipt(&id(i), 1, 1);
    }
    node.tick(1_800_000_001_000);
    assert_eq!(node.sent.len(), MAX_KEPT_RECEIPTS);
    assert_eq!(node.store.list_kv("sent/").len(), MAX_KEPT_RECEIPTS);
    assert!(
        (0..10).all(|i| !node.sent.contains_key(&id(i))),
        "the oldest go"
    );
}
