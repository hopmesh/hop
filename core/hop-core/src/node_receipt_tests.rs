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
    assert!(is_delivered(&alice, &id));
    assert!(alice.store.contains(&id));
    assert!(alice.pending.contains_key(&id));
    assert!(alice
        .held_copies
        .iter()
        .any(|copy| copy.display_id == id && !copy.ended));
    let restarted = started_again(&alice);
    assert!(!is_delivered(&restarted, &id));
    assert!(restarted.store.contains(&id));
    assert!(restarted.pending.contains_key(&id));
    assert!(restarted.store.get(&id).unwrap().inner.flags.request_ack);
    alice.store.fail_critical_put_prefix = None;
    alice.tick(now + 1_000);
    assert!(is_delivered(&started_again(&alice), &id));
    assert!(!alice.store.contains(&id));
    assert!(!alice.pending.contains_key(&id));
    assert!(!alice.held_copies.iter().any(|copy| copy.display_id == id));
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
fn refused_vaccine_receipt_keeps_custody_until_the_retry() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(
            bob.address(),
            "text/plain".into(),
            b"vaccine".to_vec(),
            true,
        )
        .unwrap();
    alice.store.fail_critical_put_prefix = Some("sent/".into());
    alice.apply_vaccine_delivery(id);
    assert!(is_delivered(&alice, &id));
    assert!(alice.store.contains(&id));
    assert!(alice.pending.contains_key(&id));
    assert!(alice
        .held_copies
        .iter()
        .any(|copy| copy.display_id == id && !copy.ended));
    let restarted = started_again(&alice);
    assert!(restarted.store.contains(&id));
    assert!(!is_delivered(&restarted, &id));
    alice.store.fail_critical_put_prefix = None;
    alice.maintain_sent_messages();
    assert!(!alice.store.contains(&id));
    assert!(is_delivered(&started_again(&alice), &id));
}

#[test]
fn refused_traced_receipt_keeps_custody_until_the_retry() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let id = alice
        .send_message_traced(bob.address(), "text/plain".into(), b"traced".to_vec(), true)
        .unwrap();
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    for bundle in bob.take_inbox() {
        bob.read_message(&bundle).unwrap();
        bob.accept_inbox(&bundle.id()).unwrap();
    }
    alice.store.fail_critical_put_prefix = Some("sent/".into());
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    assert!(is_delivered(&alice, &id));
    assert!(alice.store.contains(&id));
    assert!(alice.pending.contains_key(&id));
    let restarted = started_again(&alice);
    assert!(restarted.store.contains(&id));
    assert!(restarted.pending.contains_key(&id));
    assert!(!is_delivered(&restarted, &id));
    alice.store.fail_critical_put_prefix = None;
    alice.maintain_sent_messages();
    assert!(!alice.store.contains(&id));
    assert!(is_delivered(&started_again(&alice), &id));
}

#[test]
fn refused_receipt_keeps_both_dispatched_copies_and_their_pairing() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"two".to_vec(), true)
        .unwrap();
    assert!(alice.owe_second_copies(bob.address()));
    let copies = alice.sent[&id].copies.clone();
    assert_eq!(copies.len(), 2);
    alice.store.fail_critical_put_prefix = Some("sent/".into());
    alice.apply_vaccine_delivery(copies[0]);
    for copy in &copies {
        assert!(alice.store.contains(copy));
        assert!(alice.pending.contains_key(copy));
        assert!(alice.twins.contains_key(copy));
    }
    let restarted = started_again(&alice);
    for copy in &copies {
        assert!(restarted.store.contains(copy));
        assert!(restarted.pending.contains_key(copy));
        assert!(restarted.twins.contains_key(copy));
    }
    alice.store.fail_critical_put_prefix = None;
    alice.maintain_sent_messages();
    assert!(copies.iter().all(|copy| !alice.store.contains(copy)));
    assert!(alice.twins.is_empty());
}

#[test]
fn sequence_and_deferred_content_commit_together() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    alice.store.fail_batch_if = Some(|batch| {
        batch
            .iter()
            .any(|m| matches!(m, KvMutation::Put { key, .. } if key == "pending_seq"))
    });
    assert!(alice
        .defer_content(
            bob.address(),
            "text/plain".into(),
            b"one".to_vec(),
            true,
            true
        )
        .is_err());
    assert_eq!(alice.pending_seq, 0);
    assert!(alice.pending_content.is_empty());
    assert!(alice.store.get_kv("pending_seq").is_none());
    assert!(alice.store.get_kv("pending_content").is_none());
}

#[test]
fn deferred_identifier_skips_an_existing_status() {
    let mut alice = Node::new(Identity::generate());
    let peer = Identity::generate().address();
    let first = alice
        .defer_content(peer, "text/plain".into(), b"same".to_vec(), true, true)
        .unwrap();
    alice.pending_content.clear();
    alice.pending_seq = 0;
    let next = alice
        .defer_content(peer, "text/plain".into(), b"same".to_vec(), true, true)
        .unwrap();
    assert_ne!(first, next);
    assert_eq!(alice.pending_seq, 2);
}

#[test]
fn deferred_identifiers_survive_restart_and_never_reuse_a_known_id() {
    let mut alice = Node::new(Identity::generate());
    let peer = Identity::generate().address();
    let first = alice
        .defer_content(peer, "text/plain".into(), b"same".to_vec(), true, true)
        .unwrap();
    alice.persist_pending_content(&[]).unwrap();
    alice.pending_content.clear();
    alice.tx.remove(&first);
    let mut restarted = started_again(&alice);
    let second = restarted
        .defer_content(peer, "text/plain".into(), b"same".to_vec(), true, true)
        .unwrap();
    assert_ne!(first, second);
    assert_eq!(restarted.pending_seq, 2);
    assert_eq!(started_again(&restarted).pending_content.len(), 1);
}

#[test]
fn a_dispatched_deferred_entry_is_not_dispatched_again_after_restart() {
    let mut w = acquainted();
    w.close(ALICE);
    w.close(BOB);
    w.open_offline(ALICE);
    let id = w.send(ALICE, BOB, b"once");
    let queued = w.nodes[ALICE].store.get_kv("pending_content").unwrap();
    w.dial(ALICE);
    w.pass(2);
    assert!(w.nodes[ALICE].sent.contains_key(&id));
    w.nodes[ALICE].store.put_kv("pending_content", queued);
    w.restart(ALICE);
    w.nodes[ALICE].flush_pending_content();
    assert!(!w.nodes[ALICE]
        .pending_content
        .iter()
        .any(|pc| pc.display_id == id));
    assert_eq!(w.nodes[ALICE].sent[&id].copies.len(), 1);
}

#[test]
fn a_second_copy_never_shortens_the_first_copys_deadline() {
    let mut node = Node::new(Identity::generate());
    node.now_ms = 100;
    let id = [7; 32];
    let (first, _) = node.sent_with_copy(id, id, 10_000).unwrap();
    node.sent.insert(id, first);
    let (second, _) = node.sent_with_copy(id, [8; 32], 100).unwrap();
    assert_eq!(second.expires_at_ms, 10_100);
}

#[test]
fn an_unsent_second_copy_preserves_the_row_past_expiry() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert!(alice
        .held_copies
        .iter()
        .any(|copy| copy.display_id == id && !copy.ended));
    alice.now_ms = alice.sent[&id].expires_at_ms + 1;
    alice.maintain_sent_messages();
    assert!(alice.sent.contains_key(&id));
    assert!(alice
        .store
        .get_kv(&Node::<super::tests::FaultStore>::sent_kv_key(&id))
        .is_some());
}

#[test]
fn a_refused_second_copy_removal_preserves_the_receipt_past_expiry() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert!(alice.record_receipt(&id, 2, 123));
    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    alice.finish_sent_delivery(&id);
    assert!(alice
        .held_copies
        .iter()
        .any(|copy| copy.display_id == id && copy.ended));
    alice.now_ms = alice.sent[&id].expires_at_ms + 1;
    alice.maintain_sent_messages();
    assert!(alice
        .store
        .get_kv(&Node::<super::tests::FaultStore>::sent_kv_key(&id))
        .is_some());
    let restarted = started_again(&alice);
    assert!(is_delivered(&restarted, &id));
}

#[test]
fn refused_single_bundle_cleanup_is_owed_after_restart() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert!(alice.record_receipt(&id, 2, 123));
    alice.store.fail_batch_if = Some(|batch| {
        batch
            .iter()
            .any(|m| matches!(m, KvMutation::RemoveBundle { .. }))
    });
    let mut restarted = started_again(&alice);
    assert!(restarted.store.contains(&id));
    assert!(!restarted.pending.contains_key(&id));
    assert!(restarted.withdrawals_owed.contains(&id));
    restarted.store.fail_batch_if = None;
    restarted.maintain_first_contacts();
    assert!(!restarted.store.contains(&id));
}

#[test]
fn refused_carrier_cleanup_is_owed_without_restoring_chunk_retransmission() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let body = vec![23; 300_000];
    let id = alice
        .send_message_traced(bob.address(), "image/jpeg".into(), body, true)
        .unwrap();
    let chunks = alice.outgoing_carriers[&id].chunks.clone();
    assert!(!chunks.is_empty());
    assert!(alice.record_receipt(&id, 3, 124));
    alice.store.fail_batch_if = Some(|batch| {
        batch
            .iter()
            .any(|m| matches!(m, KvMutation::RemoveBundle { .. }))
    });
    let mut restarted = started_again(&alice);
    assert!(restarted.withdrawals_owed.contains(&id));
    for chunk in &chunks {
        assert!(restarted.store.contains(chunk));
        assert!(!restarted.pending.contains_key(chunk));
    }
    restarted.store.fail_batch_if = None;
    restarted.maintain_first_contacts();
    assert!(chunks.iter().all(|chunk| !restarted.store.contains(chunk)));
}

#[test]
fn refused_legacy_adoption_is_retried_before_its_source_disappears() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"legacy".to_vec(), true)
        .unwrap();
    alice
        .store
        .remove_kv(&Node::<super::tests::FaultStore>::sent_kv_key(&id));
    alice.store.fail_critical_put_prefix = Some("sent/".into());
    let mut restarted = started_again(&alice);
    assert!(restarted.sent_dirty.contains(&id));
    restarted.store.fail_critical_put_prefix = None;
    restarted.maintain_sent_messages();
    assert!(!restarted.sent_dirty.contains(&id));
    assert!(restarted
        .store
        .get_kv(&Node::<super::tests::FaultStore>::sent_kv_key(&id))
        .is_some());
}

#[test]
fn sent_row_removals_are_bounded_to_128_mutations() {
    let (mut alice, _, _, _) = pair_on_a_faulty_store();
    let mut ids = Vec::new();
    for i in 0..300u32 {
        let mut id = [0; 32];
        id[..4].copy_from_slice(&i.to_be_bytes());
        let message = SentMessage {
            copies: vec![id],
            receipt: Some((1, 10)),
            expires_at_ms: 1,
        };
        alice.store.put_kv(
            &Node::<super::tests::FaultStore>::sent_kv_key(&id),
            postcard::to_allocvec(&message).unwrap(),
        );
        alice.sent.insert(id, message);
        ids.push(id);
    }
    alice.store.fail_batch_if = Some(|batch| batch.len() > 128);
    alice.forget_sent(&ids);
    assert!(alice.sent.is_empty());
    assert!(alice.store.list_kv("sent/").is_empty());
}

#[test]
fn a_refused_removal_batch_keeps_only_its_own_rows() {
    let (mut alice, _, _, _) = pair_on_a_faulty_store();
    let mut ids = Vec::new();
    for i in 0..300u32 {
        let mut id = [0; 32];
        id[..4].copy_from_slice(&i.to_be_bytes());
        let message = SentMessage {
            copies: vec![id],
            receipt: Some((1, 10)),
            expires_at_ms: 1,
        };
        alice.store.put_kv(
            &Node::<super::tests::FaultStore>::sent_kv_key(&id),
            postcard::to_allocvec(&message).unwrap(),
        );
        alice.sent.insert(id, message);
        ids.push(id);
    }
    alice.store.fail_batch_if = Some(|batch| {
        batch.iter().any(|m|
        matches!(m, KvMutation::Remove { key } if *key == Node::<super::tests::FaultStore>::sent_kv_key(&[0; 32])))
    });
    alice.forget_sent(&ids);
    for (i, id) in ids.iter().enumerate() {
        assert_eq!(alice.sent.contains_key(id), i < 128);
        assert_eq!(
            alice
                .store
                .get_kv(&Node::<super::tests::FaultStore>::sent_kv_key(id))
                .is_some(),
            i < 128
        );
    }
}

#[test]
fn dirty_row_writes_are_bounded_to_128_mutations() {
    let (mut alice, _, _, _) = pair_on_a_faulty_store();
    for i in 0..300u32 {
        let mut id = [0; 32];
        id[..4].copy_from_slice(&i.to_be_bytes());
        alice.sent.insert(
            id,
            SentMessage {
                copies: vec![id],
                receipt: None,
                expires_at_ms: 100,
            },
        );
        alice.sent_dirty.insert(id);
    }
    alice.store.fail_batch_if = Some(|batch| batch.len() > 128);
    alice.persist_dirty_sent();
    assert!(alice.sent_dirty.is_empty());
    assert_eq!(alice.store.list_kv("sent/").len(), 300);
}

#[test]
fn adoption_reads_an_existing_row_even_when_the_scan_omits_it() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message(bob.address(), "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert!(alice.record_receipt(&id, 9, 12_345));
    alice.store.omit_sent_list = true;
    let restarted = started_again(&alice);
    assert_eq!(
        restarted
            .message_status(&id)
            .map(|(_, delivered, hops, ms)| (delivered, hops, ms)),
        Some((true, 9, 12_345))
    );
}

#[test]
fn receipt_hops_and_latency_survive_restart_without_rescaling() {
    let (mut alice, _, bob, _) = pair_on_a_faulty_store();
    let id = alice
        .send_message_traced(
            bob.address(),
            "text/plain".into(),
            b"metadata".to_vec(),
            true,
        )
        .unwrap();
    let ack = Bundle::create(
        &bob.identity,
        Destination::AckTo(alice.address(), id),
        &alice.address(),
        &Payload::Ack {
            for_bundle_id: id,
            status: 0,
            delivery_hops: 7,
            delivery_ms: 12_345,
            proof: None,
        },
        BundleOpts {
            flags: BundleFlags {
                is_ack: true,
                ..Default::default()
            },
            ..Default::default()
        },
    )
    .unwrap();
    alice.on_bundle(1, ack);
    let restarted = started_again(&alice);
    assert_eq!(
        restarted
            .message_status(&id)
            .map(|(_, delivered, hops, ms)| (delivered, hops, ms)),
        Some((true, 7, 12_345))
    );
}

#[test]
fn vaccine_alone_after_sender_restart_marks_delivery() {
    let mut w = acquainted();
    w.close(BOB);
    // Unpinned, so the message stays on the session in place: a fresh signed handshake would
    // ask for Bob's prekey, give him Alice's, and let him send a receipt as well.
    for (key, _) in w.nodes[ALICE].store.list_kv("identity/") {
        w.nodes[ALICE].store.remove_kv(&key);
    }
    let id = w.send(ALICE, BOB, b"vaccine only");
    w.restart(ALICE);
    w.open(BOB);
    w.nodes[BOB].directory = Directory::new();
    w.pass(3);
    assert_eq!(w.read(BOB), [b"vaccine only".to_vec()]);
    w.pass(5);
    assert!(w.delivered(ALICE, &id));
    assert_eq!(w.nodes[ALICE].sent[&id].receipt, Some((0, 0)));
}

#[test]
fn large_traced_message_receipt_arrives_after_sender_restart() {
    let mut w = acquainted();
    w.close(BOB);
    let body: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
    let id = w.send_traced(ALICE, BOB, &body);
    assert!(w.nodes[ALICE].outgoing_carriers.contains_key(&id));
    w.restart(ALICE);
    assert!(!w.delivered(ALICE, &id));
    w.open(BOB);
    w.pass(5);
    assert_eq!(w.read(BOB), [body]);
    w.pass(5);
    assert!(w.delivered(ALICE, &id));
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
