//! A first message, sent while the recipient's app is closed.
//!
//! One-time prekey secrets live in memory (DESIGN.md §25), so only the process that published a
//! prekey advert can open a first message sealed to one of its one-time prekeys. A phone's app is
//! closed most of the time, and every time it opens it is a new process. These tests pin what
//! the sender owes the recipient across that: the message arrives once the recipient's app is
//! open again, exactly once, whichever of the two apps was restarted in between.
//!
//! Measured on handsets on 26 December 2026 (Hop 0.0.6, the hosted relay): a first message sent
//! 8 s before the recipient's app joined the relay was taken by the relay and never delivered.

use super::prekey_gossip_tests::{begin_run, Fabric, ALICE, BOB, RELAY};
use super::tests::{pump_pair, FaultStore};
use super::*;

/// How far apart the tests place the one-time prekey ids of two processes. A real process draws
/// its offset at random; the tests place them so that no run can land next to another by chance.
const RUN_STEP: u32 = 0x1000_0000;

/// When the tests begin: a clock like a phone's, in January 2027. A node always keeps the signed
/// prekey of epoch 0, so a world that began at the start of time would let a recipient open what
/// a real one has long wiped the secret for.
const START_MS: u64 = 1_800_000_000_000;

/// Two phones and the relay both of them dial. Neither phone is linked to the other.
///
/// A phone's app can be closed and opened again, which makes it a new process on the phone's
/// store, as on a handset. A closed app does nothing: no clock, no link.
pub(super) struct World {
    net: Fabric,
    pub(super) nodes: [Node; 3],
    secrets: [[u8; 32]; 3],
    /// Whether each node's process is alive.
    running: [bool; 3],
    /// Each connected app's link to the relay: its own id for it, then the relay's.
    links: [Option<(LinkId, LinkId)>; 3],
    next_link: LinkId,
    next_run: u32,
    pub(super) now: u64,
}

impl World {
    /// Both apps are open, each has published a prekey through the relay, and neither has sent
    /// the other anything yet.
    pub(super) fn new() -> Self {
        let secrets = [
            Identity::generate().to_secret_bytes(),
            Identity::generate().to_secret_bytes(),
            Identity::generate().to_secret_bytes(),
        ];
        let nodes = [
            Node::from_identity_secret(&secrets[ALICE]),
            Node::from_identity_secret(&secrets[RELAY]),
            Node::from_identity_secret(&secrets[BOB]),
        ];
        let mut world = World {
            net: Fabric::new(),
            nodes,
            secrets,
            running: [false; 3],
            links: [None; 3],
            next_link: 1,
            next_run: RUN_STEP,
            now: START_MS,
        };
        world.nodes[RELAY].tick(world.now);
        world.running[RELAY] = true;
        world.open(BOB);
        world.open(ALICE);
        world.pass(2);
        world
    }

    fn address(&self, who: usize) -> PubKeyBytes {
        self.nodes[who].address()
    }

    /// Start a phone's app: a new process on the phone's store, which dials the relay and
    /// publishes its prekey, as an app does at launch. It starts later than anything before it.
    pub(super) fn open(&mut self, who: usize) {
        assert!(!self.running[who], "the app is already open");
        self.pass(1);
        let store = self.nodes[who].clone_store();
        self.nodes[who] = Node::with_store(Identity::from_secret_bytes(&self.secrets[who]), store);
        self.nodes[who].tick(self.now);
        begin_run(&mut self.nodes[who], self.next_run);
        self.next_run = self.next_run.wrapping_add(RUN_STEP);
        self.running[who] = true;
        self.dial(who);
        self.nodes[who].publish_prekey().unwrap();
        self.net.pump(&mut self.nodes);
    }

    /// Start a phone's app with no link to the relay yet. It publishes its prekey all the same,
    /// for whoever it meets first.
    pub(super) fn open_offline(&mut self, who: usize) {
        assert!(!self.running[who], "the app is already open");
        self.pass(1);
        let store = self.nodes[who].clone_store();
        self.nodes[who] = Node::with_store(Identity::from_secret_bytes(&self.secrets[who]), store);
        self.nodes[who].tick(self.now);
        begin_run(&mut self.nodes[who], self.next_run);
        self.next_run = self.next_run.wrapping_add(RUN_STEP);
        self.running[who] = true;
        self.nodes[who].publish_prekey().unwrap();
    }

    /// Close a phone's app. Its process ends, and what it kept in memory ends with it.
    pub(super) fn close(&mut self, who: usize) {
        assert!(self.running[who], "the app is not open");
        if self.links[who].is_some() {
            self.drop_link(who);
        }
        self.running[who] = false;
    }

    /// Close a phone's app and open it again: a new process on the same store.
    pub(super) fn restart(&mut self, who: usize) {
        self.close(who);
        self.open(who);
    }

    /// The app loses its link to the relay and keeps running.
    pub(super) fn drop_link(&mut self, who: usize) {
        let (own, relays) = self.links[who]
            .take()
            .expect("the app is linked to the relay");
        self.nodes[RELAY].handle(BearerEvent::Disconnected(relays));
        self.nodes[who].handle(BearerEvent::Disconnected(own));
        self.net.pump(&mut self.nodes);
    }

    /// A running app dials the relay, on link ids nothing has used before.
    pub(super) fn dial(&mut self, who: usize) {
        assert!(self.running[who] && self.links[who].is_none());
        let (own, relays) = (self.next_link, self.next_link + 1);
        self.next_link += 2;
        self.net.connect(&mut self.nodes, who, own, RELAY, relays);
        self.links[who] = Some((own, relays));
    }

    /// Let time pass for every process that is alive.
    pub(super) fn pass(&mut self, seconds: u64) {
        for _ in 0..seconds {
            self.now += 1_000;
            for who in [ALICE, RELAY, BOB] {
                if self.running[who] {
                    self.nodes[who].tick(self.now);
                }
            }
            self.net.pump(&mut self.nodes);
        }
    }

    /// A private send with a receipt asked for, the way an app sends a chat message.
    pub(super) fn send(&mut self, from: usize, to: usize, body: &[u8]) -> BundleId {
        let to = self.address(to);
        let id = self.nodes[from]
            .send_message(to, "text/plain".into(), body.to_vec(), true)
            .unwrap();
        self.net.pump(&mut self.nodes);
        id
    }

    /// The same send with no receipt asked for, which is what an app gets unless it asks.
    pub(super) fn send_quietly(&mut self, from: usize, to: usize, body: &[u8]) -> BundleId {
        let to = self.address(to);
        let id = self.nodes[from]
            .send_message(to, "text/plain".into(), body.to_vec(), false)
            .unwrap();
        self.net.pump(&mut self.nodes);
        id
    }

    /// The opt-in traced send, with a receipt asked for.
    pub(super) fn send_traced(&mut self, from: usize, to: usize, body: &[u8]) -> BundleId {
        let to = self.address(to);
        let id = self.nodes[from]
            .send_message_traced(to, "text/plain".into(), body.to_vec(), true)
            .unwrap();
        self.net.pump(&mut self.nodes);
        id
    }

    /// Read everything in an app's inbox, the way an app does, and return what it could show its
    /// user. What it cannot open, it can only put aside.
    pub(super) fn read(&mut self, who: usize) -> Vec<Vec<u8>> {
        let mut bodies = Vec::new();
        for bundle in self.nodes[who].take_inbox() {
            let id = bundle.id();
            if let Ok(Some(message)) = self.nodes[who].read_message(&bundle) {
                bodies.push(message.body);
            }
            let _ = self.nodes[who].accept_inbox(&id);
        }
        self.net.pump(&mut self.nodes);
        bodies
    }

    /// Whether the sender has the recipient's receipt for a message.
    pub(super) fn delivered(&self, who: usize, id: &BundleId) -> bool {
        self.nodes[who]
            .message_status(id)
            .is_some_and(|(_, delivered, _, _)| delivered)
    }

    fn relayed(&self, who: usize, id: &BundleId) -> u32 {
        self.nodes[who]
            .message_status(id)
            .map_or(0, |(relayed, _, _, _)| relayed)
    }
}

fn bodies(of: &[&[u8]]) -> Vec<Vec<u8>> {
    of.iter().map(|body| body.to_vec()).collect()
}

#[test]
fn a_first_message_to_a_closed_app_arrives_when_the_app_opens_again() {
    let mut w = World::new();
    w.close(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(5);
    assert!(
        w.relayed(ALICE, &id) >= 1,
        "the relay took the message while Bob's app was closed"
    );

    w.open(BOB);
    w.pass(60);
    assert_eq!(
        w.read(BOB),
        bodies(&[b"first"]),
        "Bob's app is a new process and cannot open what was sealed to the one before it, so \
         Alice owes him the message again"
    );
    w.pass(30);
    assert!(
        w.delivered(ALICE, &id),
        "the receipt lands on the message Alice's app is showing"
    );
}

#[test]
fn a_traced_first_message_to_a_closed_app_arrives_when_the_app_opens_again() {
    let mut w = World::new();
    w.close(BOB);
    let id = w.send_traced(ALICE, BOB, b"first");
    w.pass(5);

    // Bob asks Alice to start over as soon as the copy he cannot open reaches him: a traced
    // bundle is signed, so he knows whom to ask.
    w.open(BOB);
    w.pass(60);
    assert_eq!(
        w.read(BOB),
        bodies(&[b"first"]),
        "a reset costs a round trip and never a message (DESIGN.md §25)"
    );
    w.pass(30);
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn two_first_messages_to_a_closed_app_both_arrive() {
    let mut w = World::new();
    w.close(BOB);
    let one = w.send(ALICE, BOB, b"one");
    let two = w.send(ALICE, BOB, b"two");
    w.pass(5);

    w.open(BOB);
    w.pass(60);
    let mut got = w.read(BOB);
    got.sort();
    assert_eq!(got, bodies(&[b"one", b"two"]));
    w.pass(30);
    assert!(w.delivered(ALICE, &one), "the first has its receipt");
    assert!(w.delivered(ALICE, &two), "the second has its receipt");
}

#[test]
fn a_first_message_outlives_a_restart_of_the_senders_app_too() {
    let mut w = World::new();
    w.close(BOB);
    w.send(ALICE, BOB, b"first");
    w.pass(5);
    w.close(ALICE);
    w.open(ALICE);
    w.pass(5);

    w.open(BOB);
    w.pass(60);
    assert_eq!(
        w.read(BOB),
        bodies(&[b"first"]),
        "Alice's app was restarted before Bob's opened, and still owes him the message"
    );
}

#[test]
fn two_phones_that_are_never_open_together_still_get_a_first_message_across() {
    let mut w = World::new();
    w.close(BOB);
    w.send(ALICE, BOB, b"first");
    w.pass(5);
    w.close(ALICE);

    // Each app opens in turn and is closed again before the other one opens. Every opening is
    // a new process, so nothing sealed to a one-time prekey of the process before can be opened.
    let mut got = Vec::new();
    for _ in 0..3 {
        w.open(BOB);
        w.pass(30);
        got.extend(w.read(BOB));
        w.pass(5);
        w.close(BOB);

        w.open(ALICE);
        w.pass(30);
        w.close(ALICE);
    }
    assert_eq!(
        got,
        bodies(&[b"first"]),
        "the message has to get across without both apps ever being open at once, and once only"
    );
}

#[test]
fn after_a_first_message_was_sent_again_the_conversation_goes_both_ways() {
    let mut w = World::new();
    w.close(BOB);
    w.send(ALICE, BOB, b"first");
    w.pass(5);
    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(5);

    let reply = w.send(BOB, ALICE, b"reply");
    w.pass(30);
    assert_eq!(w.read(ALICE), bodies(&[b"reply"]));
    w.pass(30);
    assert!(w.delivered(BOB, &reply));

    let third = w.send(ALICE, BOB, b"third");
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"third"]));
    w.pass(30);
    assert!(w.delivered(ALICE, &third));
}

#[test]
fn a_peer_that_only_published_a_new_batch_reads_the_first_message_once() {
    let mut w = World::new();
    w.drop_link(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(5);

    // The same process dials again and publishes a new batch of one-time prekeys, as it does
    // once enough of the old batch is used. It still holds the secrets of the batch before, so
    // it opens the message as it was first sealed. Alice cannot tell and sends the second copy
    // too, which Bob must not read as a second message.
    w.dial(BOB);
    w.nodes[BOB].mint_opk_batch();
    w.nodes[BOB].publish_prekey().unwrap();
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]), "once, not twice");
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[]), "and nothing follows it");
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn a_first_message_to_an_app_that_only_lost_its_link_arrives_once() {
    let mut w = World::new();
    w.drop_link(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(5);

    w.dial(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[]), "and nothing follows it");
    assert!(w.delivered(ALICE, &id));
}

#[test]
fn a_peer_that_read_and_restarted_is_still_heard_when_it_answers() {
    let mut w = World::new();
    let id = w.send(ALICE, BOB, b"first");
    w.pass(5);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(5);
    assert!(w.delivered(ALICE, &id));

    // Bob's app is restarted, so his next advert lists none of the one-time prekeys Alice's
    // handshake named. A receipt is not an answer: her handshake is still unanswered. Bob holds
    // the session all the same, and Alice has to keep hers.
    w.restart(BOB);
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[]), "nothing is shown a second time");
    let reply = w.send(BOB, ALICE, b"reply");
    w.pass(30);
    assert_eq!(
        w.read(ALICE),
        bodies(&[b"reply"]),
        "Alice still holds the session Bob answers under"
    );
    w.pass(30);
    assert!(w.delivered(BOB, &reply));
}

#[test]
fn a_message_sent_without_asking_for_a_receipt_reaches_a_closed_app_once() {
    let mut w = World::new();
    w.close(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);
    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));

    // Nothing tells Alice that Bob has it, and his app goes on being restarted.
    for _ in 0..2 {
        w.restart(BOB);
        w.pass(30);
        assert_eq!(w.read(BOB), bodies(&[]), "it is not shown again");
    }

    // Alice remembers which two bundles are one message for as long as she carries either.
    assert!(!w.nodes[ALICE].twins.is_empty());
    w.now += u64::from(BundleOpts::default().lifetime_ms);
    w.pass(2);
    assert!(w.nodes[ALICE].twins.is_empty(), "and no longer than that");
}

#[test]
fn a_copy_kept_back_whose_first_contact_cannot_be_read_is_sent_rather_than_dropped() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.close(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);

    // Alice's app is restarted on a store whose first-contact row it cannot read, as after an
    // update that changed the row. The copy kept back is still there, and nothing is left that
    // would decide when to send it.
    w.close(ALICE);
    w.nodes[ALICE].store.put_kv(
        &Node::<MemoryStore>::first_contact_kv_key(&bob),
        vec![0xff; 3],
    );
    w.open(ALICE);
    w.pass(5);
    assert!(w.nodes[ALICE].first_contacts.is_empty());
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "so it is sent at once"
    );

    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
}

#[test]
fn a_message_read_without_a_receipt_is_not_shown_again_when_the_app_restarts() {
    let mut w = World::new();
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));

    // Alice cannot know that Bob read it. When his new advert lists none of the old one-time
    // prekeys she sends the second copy, and Bob has to know it for a message he already has.
    w.restart(BOB);
    w.pass(60);
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "the second copy left"
    );
    assert_eq!(
        w.read(BOB),
        bodies(&[]),
        "and Bob does not show the message twice"
    );
}

#[test]
fn two_first_messages_that_cross_are_each_shown_once() {
    let mut w = World::new();
    w.drop_link(ALICE);
    w.drop_link(BOB);
    w.send_quietly(ALICE, BOB, b"hello from alice");
    w.send_quietly(BOB, ALICE, b"hello from bob");
    w.dial(ALICE);
    w.dial(BOB);
    w.pass(30);
    let mut alice_read = w.read(ALICE);
    let mut bob_read = w.read(BOB);

    // Each of the two opened a handshake, and only one of the two sessions was kept by both.
    // Each app is then restarted in turn, and the other one sends its second copy.
    w.restart(ALICE);
    w.pass(60);
    alice_read.extend(w.read(ALICE));
    bob_read.extend(w.read(BOB));
    w.restart(BOB);
    w.pass(60);
    alice_read.extend(w.read(ALICE));
    bob_read.extend(w.read(BOB));

    assert_eq!(alice_read, bodies(&[b"hello from bob"]));
    assert_eq!(bob_read, bodies(&[b"hello from alice"]));
    assert_eq!(
        w.nodes[ALICE].first_contacts.len() + w.nodes[BOB].first_contacts.len(),
        1,
        "the handshake both kept is still unanswered, and the one that lost is forgotten once \
         its second copy has left"
    );
}

#[test]
fn a_copy_that_cannot_be_opened_draws_no_reset_from_a_peer_that_holds_a_session() {
    // Both say hello while offline, so each holds a session of its own making. The handshake
    // with the greater ephemeral is the one both keep, and here that has to be Bob's.
    let (mut w, stale) = loop {
        let mut w = World::new();
        let (alice, bob) = (w.address(ALICE), w.address(BOB));
        w.drop_link(ALICE);
        w.drop_link(BOB);
        let hello = w.send_traced(ALICE, BOB, b"hello from alice");
        w.send_traced(BOB, ALICE, b"hello from bob");
        let (hers, his) = (
            w.nodes[ALICE].sessions[&bob].established_by,
            w.nodes[BOB].sessions[&alice].established_by,
        );
        if his > hers {
            let stale = w.nodes[ALICE]
                .store
                .get(&hello)
                .expect("Alice carries her first copy");
            break (w, stale);
        }
    };

    // Bob's app is restarted before Alice's greeting reaches him, so he cannot open its first
    // copy. He holds the session of his own greeting, and his new advert brings her second copy.
    w.close(BOB);
    w.open(BOB);
    w.dial(ALICE);
    w.pass(60);
    assert_eq!(w.read(ALICE), bodies(&[b"hello from bob"]));
    assert_eq!(w.read(BOB), bodies(&[b"hello from alice"]));
    w.pass(30);

    // A relay that kept her first copy hands it to Bob again. Alice has nothing left to answer
    // a reset with but dropping the session both of them are using.
    w.nodes[BOB].ingest(stale);
    w.pass(40);
    assert!(
        w.nodes[BOB].last_reset_req.is_empty(),
        "Bob holds a session with Alice that works, so he asks nobody to start over"
    );

    w.send_traced(ALICE, BOB, b"third");
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"third"]));
    w.send_traced(BOB, ALICE, b"fourth");
    w.pass(30);
    assert_eq!(w.read(ALICE), bodies(&[b"fourth"]));
}

#[test]
fn an_answer_under_the_first_ratchet_ends_what_is_still_kept_back() {
    let mut w = World::new();
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    assert_eq!(
        w.nodes[ALICE].held_copies.len(),
        1,
        "no receipt was asked for, so nothing has told Alice that Bob read it"
    );
    let first_copy = w.nodes[ALICE].held_copies[0].first;

    // Bob answers under the session of the first copy, so he has no use for the second.
    w.send_quietly(BOB, ALICE, b"reply");
    w.pass(5);
    assert_eq!(w.read(ALICE), bodies(&[b"reply"]));
    assert!(w.nodes[ALICE].held_copies.is_empty());
    assert!(
        w.nodes[ALICE].store.list_kv("first-contact").is_empty(),
        "neither the first contact nor the copy has a row left"
    );

    // His app is restarted, and nothing more leaves Alice for a message he has read.
    let content_count = |node: &Node| {
        node.store
            .have()
            .ids
            .into_iter()
            .filter(|id| *id == first_copy)
            .count()
    };
    let carried = content_count(&w.nodes[ALICE]);
    w.restart(BOB);
    w.pass(30);
    assert_eq!(content_count(&w.nodes[ALICE]), carried);
    assert!(w.nodes[ALICE].held_copies.is_empty());
    assert!(w.nodes[ALICE].store.list_kv("first-contact").is_empty());
    assert_eq!(w.read(BOB), bodies(&[]));
}

#[test]
fn a_first_copy_handed_over_again_after_the_second_was_opened_draws_no_reset() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.close(BOB);
    let first = w.send_traced(ALICE, BOB, b"first");
    w.pass(5);
    let stale = w.nodes[ALICE]
        .store
        .get(&first)
        .expect("Alice carries the first copy");
    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.send_traced(BOB, ALICE, b"reply");
    w.pass(40);
    assert_eq!(w.read(ALICE), bodies(&[b"reply"]));
    let session = w.nodes[ALICE].sessions[&bob].established_by;

    // A relay that kept the first copy hands it to Bob again. He cannot open it, and he holds
    // a session with Alice that works: asking her to start over would tear that down.
    w.nodes[BOB].ingest(stale);
    w.pass(40);
    assert_eq!(w.read(BOB), bodies(&[]));
    assert!(
        w.nodes[ALICE].sessions[&bob].established_by == session,
        "Alice was not asked to start over"
    );

    w.send_traced(ALICE, BOB, b"third");
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"third"]));
    w.send_traced(BOB, ALICE, b"fourth");
    w.pass(30);
    assert_eq!(w.read(ALICE), bodies(&[b"fourth"]));
}

#[test]
fn a_private_first_message_nobody_can_open_draws_no_answer() {
    let mut w = World::new();
    w.close(BOB);
    w.send(ALICE, BOB, b"first");
    w.pass(5);
    // Alice goes quiet, so all Bob's new process gets is the copy it cannot open.
    w.drop_link(ALICE);
    w.open(BOB);
    w.pass(40);
    assert_eq!(w.read(BOB), bodies(&[]));
    assert!(
        w.nodes[BOB].last_reset_req.is_empty(),
        "the sender of a private bundle is only a claim until it opens, so Bob answers nobody"
    );
}

#[test]
fn later_messages_reach_a_peer_that_opened_the_second_copy() {
    let mut w = World::new();
    w.close(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);
    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));

    // Bob has not answered, so Alice does not know which copy he opened. He holds the session
    // of the second, and can read second copies only.
    w.send_quietly(ALICE, BOB, b"second");
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "a second copy that is owed leaves with its first, not at the next tick: a phone's app \
         may be put away before one comes"
    );
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"second"]));

    // The same once Alice's app has been restarted.
    w.restart(ALICE);
    w.pass(10);
    w.send_quietly(ALICE, BOB, b"third");
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"third"]));
}

#[test]
fn an_answer_under_the_second_ratchet_sends_what_is_still_kept_back() {
    let (mut alice, alice_link, bob, bob_link) = pair_on_a_faulty_store();
    let (me, peer) = (alice.address(), bob.address());
    let mut bob = bob;
    alice.handle(BearerEvent::Disconnected(alice_link));
    bob.handle(BearerEvent::Disconnected(bob_link));
    for body in [b"one", b"two"] {
        alice
            .send_message(peer, "text/plain".into(), body.to_vec(), false)
            .unwrap();
    }
    assert_eq!(alice.held_copies.len(), 2);

    // Bob's app is closed and opened again, and the two meet. Alice's store refuses the batch
    // that would send the second of the two copies, so that one stays kept back.
    let mut bob = reopened(&bob, START_MS + 1_000);
    alice.store.fail_critical_remove_prefix = Some(Node::<FaultStore>::held_copy_kv_key(
        &alice.held_copies[1].first,
    ));
    alice.handle(BearerEvent::Connected(93, Role::Initiator));
    bob.handle(BearerEvent::Connected(94, Role::Responder));
    pump_pair(&mut alice, 93, &mut bob, 94);
    assert_eq!(alice.held_copies.len(), 1, "one of the two could not leave");
    assert_eq!(read_all(&mut bob), bodies(&[b"one"]));
    alice.store.fail_critical_remove_prefix = None;

    // Bob answers before Alice's next tick would send it. He reads second copies only, so the
    // one still kept back goes to him with his answer.
    bob.send_message(me, "text/plain".into(), b"reply".to_vec(), false)
        .unwrap();
    pump_pair(&mut alice, 93, &mut bob, 94);
    assert_eq!(read_all(&mut alice), bodies(&[b"reply"]));
    assert!(alice.first_contacts.is_empty());
    assert!(
        alice.held_copies.is_empty(),
        "Bob reads second copies only, so the one kept back goes to him"
    );
    pump_pair(&mut alice, 93, &mut bob, 94);
    assert_eq!(read_all(&mut bob), bodies(&[b"two"]));
}

#[test]
fn a_receipt_for_one_copy_ends_the_other() {
    // The first copy is read while the second is still kept back.
    let mut w = World::new();
    let id = w.send(ALICE, BOB, b"first");
    assert_eq!(w.nodes[ALICE].held_copies.len(), 1);
    w.pass(5);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(5);
    assert!(w.delivered(ALICE, &id));
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "the copy kept back is dropped"
    );
    assert!(
        w.nodes[ALICE]
            .store
            .list_kv("first-contact-copy/")
            .is_empty(),
        "and its row with it"
    );

    // The second copy is read while the first is still carried.
    let mut w = World::new();
    w.close(BOB);
    let id = w.send(ALICE, BOB, b"first");
    w.pass(5);
    assert!(w.nodes[ALICE].store.contains(&id));
    w.open(BOB);
    w.pass(60);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(30);
    assert!(w.delivered(ALICE, &id));
    assert!(
        !w.nodes[ALICE].store.contains(&id) && !w.nodes[ALICE].pending.contains_key(&id),
        "the first copy, which Bob cannot open, is withdrawn"
    );
}

#[test]
fn a_copy_that_cannot_be_read_is_never_acknowledged() {
    let mut w = World::new();
    let bob = w.address(BOB);
    let first = w.send(ALICE, BOB, b"first");
    w.pass(5);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    w.pass(5);
    assert!(w.delivered(ALICE, &first));

    // Bob holds the session of the first copies. Both go offline, Alice writes again, and of
    // the two copies only the second finds its way to Bob.
    w.drop_link(ALICE);
    w.drop_link(BOB);
    let second = w.send(ALICE, BOB, b"second");
    w.nodes[ALICE].handle_session_reset(bob);
    let other = *w.nodes[ALICE]
        .twins
        .get(&second)
        .expect("the second copy has left");
    let copy = w.nodes[ALICE].store.get(&other).expect("Alice carries it");
    w.nodes[BOB].ingest(copy);
    assert_eq!(w.read(BOB), bodies(&[]), "Bob cannot read that copy");
    assert!(
        w.nodes[BOB].store.contains(&other),
        "he carries it on like any other private bundle, so whoever handed it to him cannot \
         tell that it was his"
    );
    assert!(
        !w.nodes[BOB].last_ack.contains_key(&other),
        "and must not say he has: Alice would stop carrying the copy he can read"
    );

    // The copy he can read arrives once both are back, and only then is the message receipted.
    w.dial(ALICE);
    w.dial(BOB);
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"second"]));
    w.pass(30);
    assert!(w.delivered(ALICE, &second));
}

/// The prekey advert a node holds for `publisher`.
fn prekey_advert_held(node: &Node, publisher: &PubKeyBytes) -> Advert {
    node.directory
        .gossip_offer(&HashSet::new())
        .into_iter()
        .find(|advert| {
            advert.body.publisher == *publisher
                && matches!(advert.body.kind, AdvertKind::PreKey { .. })
        })
        .expect("the node holds the publisher's prekey advert")
}

#[test]
fn an_older_advert_played_again_releases_nothing() {
    let mut w = World::new();
    let bob = w.address(BOB);
    // Bob's advert as Alice holds it now, and then a later one from the same process, with a
    // new batch of one-time prekeys.
    let older = prekey_advert_held(&w.nodes[ALICE], &bob);
    w.pass(1);
    w.nodes[BOB].mint_opk_batch();
    w.nodes[BOB].publish_prekey().unwrap();
    w.pass(2);
    w.send_quietly(ALICE, BOB, b"first");
    assert_eq!(w.nodes[ALICE].held_copies.len(), 1);

    // Alice's app is restarted with no link, and somebody plays her Bob's older advert. It lists
    // none of the one-time prekeys of the batch she sealed to, and it is not later than the
    // advert she sealed to.
    w.close(ALICE);
    w.open_offline(ALICE);
    let now = w.now;
    assert!(w.nodes[ALICE].directory.ingest(older, now).unwrap());
    w.nodes[ALICE].heal_session_against_fresh_prekey(bob);
    assert_eq!(
        w.nodes[ALICE].held_copies.len(),
        1,
        "nothing leaves for an advert that is not later than the one sealed to"
    );
}

#[test]
fn a_later_advert_that_still_lists_the_one_time_prekey_releases_nothing() {
    let mut w = World::new();
    w.drop_link(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    assert_eq!(w.nodes[ALICE].held_copies.len(), 1);

    // Bob's app dials again and publishes its prekey again, as an app does every few minutes.
    // It is the same process with the same one-time prekeys.
    w.dial(BOB);
    w.pass(1);
    w.nodes[BOB].publish_prekey().unwrap();
    w.pass(30);
    assert_eq!(w.read(BOB), bodies(&[b"first"]));
    assert_eq!(
        w.nodes[ALICE].held_copies.len(),
        1,
        "the second copy stays with Alice: sent, it would only put on the wire a copy that \
         rests on the signed prekey alone"
    );
}

#[test]
fn a_reset_sends_the_second_copy_once_and_keeps_the_session() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.drop_link(BOB);
    w.send_traced(ALICE, BOB, b"first");
    let session = w.nodes[ALICE].sessions[&bob].established_by;
    let carried = w.nodes[ALICE].store.have().ids.len();
    assert_eq!(w.nodes[ALICE].held_copies.len(), 1);

    w.nodes[ALICE].handle_session_reset(bob);
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "the second copy leaves"
    );
    assert_eq!(w.nodes[ALICE].store.have().ids.len(), carried + 1);
    assert!(
        w.nodes[ALICE].sessions[&bob].established_by == session,
        "and the session stays, for Bob to answer under"
    );

    w.nodes[ALICE].handle_session_reset(bob);
    assert_eq!(
        w.nodes[ALICE].store.have().ids.len(),
        carried + 1,
        "a second reset sends nothing more"
    );
    assert!(w.nodes[ALICE].sessions[&bob].established_by == session);
}

#[test]
fn what_is_kept_back_for_one_silent_peer_is_bounded_and_the_oldest_goes_first() {
    let mut w = World::new();
    w.drop_link(BOB);
    let over = 6;
    for n in 0..MAX_HELD_COPIES_PER_PEER + over {
        w.send_quietly(ALICE, BOB, format!("message {n}").as_bytes());
    }
    let numbers: Vec<u32> = w.nodes[ALICE]
        .held_copies
        .iter()
        .map(|copy| copy.msg.header.n)
        .collect();
    let newest: Vec<u32> = (over as u32..(MAX_HELD_COPIES_PER_PEER + over) as u32).collect();
    assert_eq!(numbers, newest, "the newest are kept, in the order sealed");
    assert_eq!(
        w.nodes[ALICE].store.list_kv("first-contact-copy/").len(),
        MAX_HELD_COPIES_PER_PEER,
        "and the rows are the same ones"
    );
}

#[test]
fn what_is_kept_back_for_one_silent_peer_is_bounded_in_bytes_too() {
    let mut w = World::new();
    w.drop_link(BOB);
    let body = vec![0x5a_u8; 300 * 1024];
    let sent = 2 * MAX_HELD_BYTES_PER_PEER / body.len();
    for _ in 0..sent {
        w.send_quietly(ALICE, BOB, &body);
    }
    let kept: Vec<u32> = w.nodes[ALICE]
        .held_copies
        .iter()
        .map(|copy| copy.msg.header.n)
        .collect();
    let bytes: usize = w.nodes[ALICE].held_copies.iter().map(HeldCopy::bytes).sum();
    assert!(bytes <= MAX_HELD_BYTES_PER_PEER, "{bytes} bytes are kept");
    assert!(
        kept.len() >= MAX_HELD_BYTES_PER_PEER / body.len() - 1,
        "what fits is kept: {} copies",
        kept.len()
    );
    let newest: Vec<u32> = ((sent - kept.len()) as u32..sent as u32).collect();
    assert_eq!(kept, newest, "and the oldest are the ones that went");
}

#[test]
fn what_is_kept_back_for_all_peers_together_is_bounded_and_the_oldest_goes_first() {
    let mut alice = Node::new(Identity::generate());
    alice.tick(START_MS);
    let each = 40;
    let peers = MAX_HELD_COPIES / each + 1;
    let mut addresses = Vec::new();
    for _ in 0..peers {
        let mut peer = Node::new(Identity::generate());
        peer.tick(START_MS);
        peer.publish_prekey().unwrap();
        let address = peer.address();
        let advert = prekey_advert_held(&peer, &address);
        assert!(alice.directory.ingest(advert, START_MS).unwrap());
        alice.hear_kem_of(&peer);
        for n in 0..each {
            alice
                .send_message(
                    address,
                    "text/plain".into(),
                    format!("message {n}").into_bytes(),
                    false,
                )
                .unwrap();
        }
        addresses.push(address);
    }
    assert_eq!(alice.held_copies.len(), MAX_HELD_COPIES);
    assert_eq!(
        alice.store.list_kv("first-contact-copy/").len(),
        MAX_HELD_COPIES
    );
    let over = peers * each - MAX_HELD_COPIES;
    let kept_for = |address: &PubKeyBytes| {
        alice
            .held_copies
            .iter()
            .filter(|copy| copy.peer == *address)
            .count()
    };
    assert_eq!(
        kept_for(&addresses[0]),
        each - over,
        "the peer written to first lost its oldest copies"
    );
    assert_eq!(kept_for(&addresses[peers - 1]), each);
}

/// Hand Bob every bundle Alice carries that is not in `known` yet, with no relay in between,
/// and remember them.
fn hand_over_what_is_new(w: &mut World, known: &mut HashSet<BundleId>) -> usize {
    let new: Vec<Bundle> = w.nodes[ALICE]
        .store
        .have()
        .ids
        .into_iter()
        .filter(|id| known.insert(*id))
        .filter_map(|id| w.nodes[ALICE].store.get(&id))
        .collect();
    let handed = new
        .iter()
        .filter(|bundle| {
            !matches!(
                bundle.open(&w.nodes[BOB].identity),
                Ok(Payload::ServiceRequest { service, .. })
                    if service == crate::wire_emit::SERVICE_PREKEY
            )
        })
        .count();
    for bundle in new {
        w.nodes[BOB].ingest(bundle);
    }
    handed
}

/// Bob's app has opened again as a new process, and its prekey advert reaches Alice.
fn bobs_new_advert_reaches_alice(w: &mut World) {
    let bob = w.address(BOB);
    let advert = prekey_advert_held(&w.nodes[BOB], &bob);
    let now = w.now;
    assert!(w.nodes[ALICE].directory.ingest(advert, now).unwrap());
    w.nodes[ALICE].heal_session_against_fresh_prekey(bob);
}

#[test]
fn the_last_second_copies_a_new_process_can_reach_are_read_and_the_conversation_goes_on() {
    let mut w = World::new();
    w.close(BOB);
    // Nothing goes over the relay here: the test hands Bob what he gets.
    w.drop_link(ALICE);
    let sent = MAX_UNSENT_FIRST_CONTACT as usize;
    let mut known = HashSet::new();
    for n in 0..sent {
        known.insert(w.send_quietly(ALICE, BOB, format!("message {n}").as_bytes()));
    }
    let numbers: Vec<u32> = w.nodes[ALICE]
        .held_copies
        .iter()
        .map(|copy| copy.msg.header.n)
        .collect();
    let newest: Vec<u32> = ((sent - MAX_HELD_COPIES_PER_PEER) as u32..sent as u32).collect();
    assert_eq!(
        numbers, newest,
        "the last message a first contact may seal unsent still has its second copy"
    );

    w.open_offline(BOB);
    bobs_new_advert_reaches_alice(&mut w);
    assert_eq!(
        hand_over_what_is_new(&mut w, &mut known),
        MAX_HELD_COPIES_PER_PEER
    );
    let mut got = w.read(BOB);
    got.sort();
    let mut expected: Vec<Vec<u8>> = (sent - MAX_HELD_COPIES_PER_PEER..sent)
        .map(|n| format!("message {n}").into_bytes())
        .collect();
    expected.sort();
    assert_eq!(
        got, expected,
        "a process with nothing steps over the numbers that never reach it"
    );

    // The numbers go on past the bound once second copies have left: Bob follows them.
    w.send_quietly(ALICE, BOB, b"after");
    assert_eq!(
        hand_over_what_is_new(&mut w, &mut known),
        2,
        "both copies leave"
    );
    assert_eq!(w.read(BOB), bodies(&[b"after"]));
}

#[test]
fn more_unanswered_messages_than_a_peer_could_step_over_do_not_end_the_conversation() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.close(BOB);
    w.drop_link(ALICE);
    let bound = MAX_UNSENT_FIRST_CONTACT as usize;
    for n in 0..bound {
        w.send_quietly(ALICE, BOB, format!("message {n}").as_bytes());
    }
    assert!(w.nodes[ALICE].first_contacts.contains_key(&bob));

    // One more with none of them sent, and the first contact is given up: the copies still kept
    // back would soon be out of reach of a process that has nothing, and with them all that
    // follows. From here on this is a session like any from before first contacts were recorded.
    w.send_quietly(ALICE, BOB, b"one more");
    assert!(w.nodes[ALICE].first_contacts.is_empty() && w.nodes[ALICE].held_copies.is_empty());
    assert!(w.nodes[ALICE].store.list_kv("first-contact").is_empty());
    for n in bound + 1..crate::session::MAX_SKIP + MAX_HELD_COPIES_PER_PEER + 25 {
        w.send_quietly(ALICE, BOB, format!("message {n}").as_bytes());
    }
    assert!(w.nodes[ALICE].first_contacts.is_empty() && w.nodes[ALICE].held_copies.is_empty());

    // Bob's app opens again. Nothing of the run can be opened by it, as before this change. The
    // old repair still works: his advert drops the session, and the next message starts over.
    w.open_offline(BOB);
    let mut known: HashSet<BundleId> = w.nodes[ALICE].store.have().ids.into_iter().collect();
    bobs_new_advert_reaches_alice(&mut w);
    assert!(!w.nodes[ALICE].has_session(&bob));
    w.send_quietly(ALICE, BOB, b"after");
    assert_eq!(hand_over_what_is_new(&mut w, &mut known), 1);
    assert_eq!(w.read(BOB), bodies(&[b"after"]));
}

#[test]
fn second_copies_that_have_left_are_remembered_across_a_restart_of_the_sender() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.close(BOB);
    w.drop_link(ALICE);
    // Traced sends, because a traced message is sealed at once by a process that has not yet
    // heard of the peer's prekey again. A private one waits for it.
    let sent = MAX_UNSENT_FIRST_CONTACT as usize;
    let mut known = HashSet::new();
    for n in 0..sent {
        known.insert(w.send_traced(ALICE, BOB, format!("message {n}").as_bytes()));
    }
    w.open_offline(BOB);
    bobs_new_advert_reaches_alice(&mut w);
    assert_eq!(
        hand_over_what_is_new(&mut w, &mut known),
        MAX_HELD_COPIES_PER_PEER
    );
    assert_eq!(w.read(BOB).len(), MAX_HELD_COPIES_PER_PEER);

    // Alice's app is restarted with no link, before she writes again. Bob holds the session of
    // the second copies now, so giving the first contact up here would leave him unable to read
    // her and unable to tell her so. That second copies have left is on her phone.
    w.close(ALICE);
    w.open_offline(ALICE);
    w.send_traced(ALICE, BOB, b"after");
    assert!(
        w.nodes[ALICE].first_contacts.contains_key(&bob),
        "a first contact whose second copies have left is never given up"
    );
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "and the second copy leaves with the first, as before the restart"
    );
    assert_eq!(hand_over_what_is_new(&mut w, &mut known), 2);
    assert_eq!(w.read(BOB), bodies(&[b"after"]));
}

/// A node's app closed and opened again: a new process on the node's store, with a new batch of
/// one-time prekeys and its prekey published, as an app does at launch.
fn reopened(node: &Node, now: u64) -> Node {
    let identity = Identity::from_secret_bytes(&node.identity.to_secret_bytes());
    let mut next = Node::with_store(identity, node.clone_store());
    next.tick(now);
    begin_run(&mut next, RUN_STEP);
    next.publish_prekey().unwrap();
    next
}

/// Read everything in a node's inbox, the way an app does.
fn read_all<S: Store>(node: &mut Node<S>) -> Vec<Vec<u8>> {
    let mut bodies = Vec::new();
    for bundle in node.take_inbox() {
        let id = bundle.id();
        if let Ok(Some(message)) = node.read_message(&bundle) {
            bodies.push(message.body);
        }
        let _ = node.accept_inbox(&id);
    }
    bodies
}

/// Alice, on a store that can be made to refuse, linked to Bob, whose prekey she has.
pub(super) fn pair_on_a_faulty_store() -> (Node<FaultStore>, LinkId, Node, LinkId) {
    let mut alice = Node::with_store(Identity::generate(), FaultStore::default());
    let mut bob = Node::new(Identity::generate());
    let (alice_link, bob_link) = (91, 92);
    alice.tick(START_MS);
    bob.tick(START_MS);
    alice.handle(BearerEvent::Connected(alice_link, Role::Initiator));
    bob.handle(BearerEvent::Connected(bob_link, Role::Responder));
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    alice.publish_prekey().unwrap();
    bob.publish_prekey().unwrap();
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    (alice, alice_link, bob, bob_link)
}

#[test]
fn a_receipt_ends_the_copy_kept_back_even_when_the_store_refuses_to_drop_its_row() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let peer = bob.address();
    let id = alice
        .send_message(peer, "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert_eq!(alice.held_copies.len(), 1);
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);

    // Bob reads it, and his receipt reaches Alice while her store refuses the removal.
    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    for bundle in bob.take_inbox() {
        let id = bundle.id();
        bob.read_message(&bundle).unwrap();
        bob.accept_inbox(&id).unwrap();
    }
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    assert!(alice
        .message_status(&id)
        .is_some_and(|(_, delivered, _, _)| delivered));
    alice.store.fail_critical_remove_prefix = None;

    // A message that was read has no second copy to send, whatever the peer signals next.
    let carried = alice.store.have().ids.len();
    alice.handle_session_reset(peer);
    assert_eq!(
        alice.store.have().ids.len(),
        carried,
        "nothing leaves for a message Bob has read"
    );
    alice.tick(START_MS + 1_000);
    assert!(alice.held_copies.is_empty());
    assert!(
        alice.store.list_kv("first-contact-copy/").is_empty(),
        "and the row goes once the store takes the removal"
    );
}

#[test]
fn a_queue_cleared_while_the_store_refuses_sends_nothing_later() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let peer = bob.address();
    alice.handle(BearerEvent::Disconnected(alice_link));
    bob.handle(BearerEvent::Disconnected(bob_link));
    alice
        .send_message(peer, "text/plain".into(), b"first".to_vec(), false)
        .unwrap();
    assert_eq!(alice.held_copies.len(), 1);

    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    alice.clear_queue();
    alice.store.fail_critical_remove_prefix = None;
    alice.handle_session_reset(peer);
    assert!(
        alice.store.have().ids.is_empty(),
        "what the user cleared is not sent later"
    );
    alice.tick(START_MS + 1_000);
    assert!(alice.held_copies.is_empty());
    assert!(alice.store.list_kv("first-contact-copy/").is_empty());
}

#[test]
fn a_reset_ends_the_session_when_the_handshake_that_lost_has_nothing_left_to_send() {
    // Both say hello while offline, and Bob's handshake has to be the one both keep. Alice then
    // takes his hello, so her own handshake is no longer her session with him.
    let (mut alice, peer) = loop {
        let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
        let (me, peer) = (alice.address(), bob.address());
        alice.handle(BearerEvent::Disconnected(alice_link));
        bob.handle(BearerEvent::Disconnected(bob_link));
        alice
            .send_message(
                peer,
                "text/plain".into(),
                b"hello from alice".to_vec(),
                false,
            )
            .unwrap();
        let his = bob
            .send_message(me, "text/plain".into(), b"hello from bob".to_vec(), false)
            .unwrap();
        if bob.sessions[&me].established_by > alice.sessions[&peer].established_by {
            let hello = bob.store.get(&his).expect("Bob carries his hello");
            alice.ingest(hello);
            break (alice, peer);
        }
    };
    assert!(!alice.first_contact_is_live(&peer));

    // The user clears the queue while the store refuses to drop the row of the copy kept back:
    // the copy has ended and is still there. Her first contact goes at the next tick.
    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    alice.clear_queue();
    alice.store.fail_critical_remove_prefix = None;
    assert!(alice.first_contacts.contains_key(&peer));
    assert_eq!(alice.held_copies.len(), 1);

    // Bob asks to start over before that tick. Nothing of Alice's first contact can answer
    // him, so the reset ends the session he cannot read under.
    let kept = alice.sessions[&peer].established_by;
    alice.handle_session_reset(peer);
    assert!(
        alice
            .sessions
            .get(&peer)
            .map(|session| session.established_by)
            != Some(kept),
        "the reset is acted on"
    );
}

/// A store that refuses every batch that would let a second copy leave, and takes every send.
fn refuses_to_let_a_copy_leave(batch: &[KvMutation]) -> bool {
    let drops_a_copy_row = batch.iter().any(
        |change| matches!(change, KvMutation::Remove { key } if key.starts_with("first-contact-copy/")),
    );
    let stores_a_send = batch
        .iter()
        .any(|change| matches!(change, KvMutation::Put { key, .. } if key.starts_with("session/")));
    drops_a_copy_row && !stores_a_send
}

/// A store that refuses to drop the rows of copies kept back, and takes every other batch: one
/// that lets a copy leave also stores the copy.
fn refuses_to_drop_copy_rows(batch: &[KvMutation]) -> bool {
    !batch.is_empty()
        && batch.iter().all(
            |change| matches!(change, KvMutation::Remove { key } if key.starts_with("first-contact-copy/")),
        )
}

#[test]
fn a_first_contact_whose_copies_could_not_leave_is_given_up_at_the_bound_all_the_same() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let peer = bob.address();
    alice.handle(BearerEvent::Disconnected(alice_link));
    bob.handle(BearerEvent::Disconnected(bob_link));
    let send = |alice: &mut Node<FaultStore>, n: usize| {
        alice
            .send_message(
                peer,
                "text/plain".into(),
                format!("message {n}").into_bytes(),
                false,
            )
            .unwrap();
    };
    send(&mut alice, 0);

    // Bob signals that first copies may not open, and from here on the store refuses every
    // batch that would let a second copy leave. Alice owes them and none has left.
    alice.store.fail_batch_if = Some(refuses_to_let_a_copy_leave);
    alice.handle_session_reset(peer);
    let bound = MAX_UNSENT_FIRST_CONTACT as usize;
    for n in 1..bound {
        send(&mut alice, n);
    }
    assert!(alice.first_contacts.contains_key(&peer));
    assert_eq!(alice.held_copies.len(), MAX_HELD_COPIES_PER_PEER);
    assert!(alice.twins.is_empty(), "no copy has left");

    // The bound is on copies that have left, not on the wish to send them: one more message and
    // the first contact is given up. Otherwise the copies still kept back would climb past what
    // a process with nothing can reach.
    send(&mut alice, bound);
    assert!(alice.first_contacts.is_empty() && alice.held_copies.is_empty());
    assert!(alice.twins.is_empty());
}

#[test]
fn a_copy_of_a_first_contact_the_peer_can_no_longer_open_is_dropped_and_not_sent() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let peer = bob.address();
    alice.handle(BearerEvent::Disconnected(alice_link));
    bob.handle(BearerEvent::Disconnected(bob_link));
    // Traced sends: a traced message is sealed whether or not Alice still has Bob's prekey.
    alice
        .send_message_traced(peer, "text/plain".into(), b"week one".to_vec(), false)
        .unwrap();

    // A week on Alice writes again, still to the prekey Bob published in the first week. Bob
    // signals, and her store refuses to let any copy leave.
    alice.tick(START_MS + PREKEY_EPOCH_MS);
    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    alice.handle_session_reset(peer);
    alice
        .send_message_traced(peer, "text/plain".into(), b"week two".to_vec(), false)
        .unwrap();
    alice.store.fail_critical_remove_prefix = None;
    assert_eq!(alice.held_copies.len(), 2);
    assert!(alice.first_contacts[&peer].owed);

    // Another week, and Bob has wiped the signed prekey both copies rest on. The copy of the
    // second week is not old by its own age, but its first contact says what it rests on. For
    // one tick the store also refuses to drop the rows, and takes everything else.
    alice.store.fail_batch_if = Some(refuses_to_drop_copy_rows);
    alice.tick(START_MS + 2 * PREKEY_EPOCH_MS);
    assert_eq!(alice.held_copies.len(), 2, "the rows could not be dropped");
    assert!(
        alice.twins.is_empty(),
        "and still nothing was sent to a peer that can open neither copy"
    );

    alice.store.fail_batch_if = None;
    alice.tick(START_MS + 2 * PREKEY_EPOCH_MS + 1_000);
    assert!(alice.held_copies.is_empty());
    assert!(alice.store.list_kv("first-contact-copy/").is_empty());
    assert!(alice.twins.is_empty());
}

#[test]
fn a_copy_whose_withdrawal_the_store_refused_is_withdrawn_at_the_next_tick() {
    let (mut alice, alice_link, mut bob, bob_link) = pair_on_a_faulty_store();
    let peer = bob.address();
    alice.handle(BearerEvent::Disconnected(alice_link));
    bob.handle(BearerEvent::Disconnected(bob_link));
    // Large enough to be carried in chunks, whose removal is a batch the store can refuse.
    let body = vec![0x5a_u8; 100 * 1024];
    alice
        .send_message_traced(peer, "text/plain".into(), body, true)
        .unwrap();
    let first = alice.held_copies[0].first;
    assert!(alice.outgoing_carriers.contains_key(&first));
    alice.handle_session_reset(peer);
    let second = alice.twins[&first];

    // Bob reads the second copy, and his receipt reaches Alice while her store refuses to drop
    // the first.
    alice.store.fail_critical_remove_prefix =
        Some(Node::<FaultStore>::outgoing_carrier_key(&first));
    alice.end_other_copy(&second);
    alice.store.fail_critical_remove_prefix = None;
    assert!(
        alice.outgoing_carriers.contains_key(&first),
        "the store refused"
    );
    alice.tick(START_MS + 1_000);
    assert!(
        !alice.outgoing_carriers.contains_key(&first),
        "a copy nobody is left to read is not carried on"
    );
    assert!(alice.withdrawals_owed.is_empty());
}

#[test]
fn a_message_remembered_in_two_rows_is_taken_only_with_room_for_both() {
    // Both say hello while offline, so each holds a session of its own making, and here Bob's
    // has to be the one both keep. He then opens Alice's hello without keeping its session, and
    // remembers it in two rows: one for the bundle, one for the message itself.
    let (mut w, hello) = loop {
        let mut w = World::new();
        let (alice, bob) = (w.address(ALICE), w.address(BOB));
        w.drop_link(ALICE);
        w.drop_link(BOB);
        let id = w.send_quietly(ALICE, BOB, b"hello from alice");
        w.send_quietly(BOB, ALICE, b"hello from bob");
        let hers = w.nodes[ALICE].sessions[&bob].established_by;
        let his = w.nodes[BOB].sessions[&alice].established_by;
        if his > hers {
            let hello = w.nodes[ALICE]
                .store
                .get(&id)
                .expect("Alice carries her hello");
            break (w, hello);
        }
    };
    let alice = w.address(ALICE);
    let rows = w.nodes[BOB].receiver_seen.len();

    // One row short of what Bob remembers for one sender.
    w.nodes[BOB]
        .receiver_seen_sender_count
        .insert(alice, MAX_RECEIVER_SEEN_PER_SENDER - 1);
    w.nodes[BOB].ingest(hello.clone());
    assert_eq!(w.read(BOB), bodies(&[]));
    assert_eq!(
        w.nodes[BOB].receiver_seen.len(),
        rows,
        "nothing is remembered for a message that was not taken"
    );
    assert!(w.nodes[BOB].store.list_kv("inbox-seen/").len() == rows);
    assert!(
        w.nodes[BOB].opk_used_at.is_empty(),
        "and the one-time prekey it names is not yet counted as used, so its secret is \
         still there when the message is handed over again"
    );

    // With room for both he takes it: it was left with whoever carries it, not lost.
    w.nodes[BOB]
        .receiver_seen_sender_count
        .insert(alice, MAX_RECEIVER_SEEN_PER_SENDER - 2);
    w.nodes[BOB].ingest(hello);
    assert_eq!(w.read(BOB), bodies(&[b"hello from alice"]));
    assert_eq!(w.nodes[BOB].receiver_seen.len(), rows + 2);
    assert_eq!(w.nodes[BOB].opk_used_at.len(), 1);
    assert_eq!(
        w.nodes[BOB].receiver_seen_sender_count[&alice],
        MAX_RECEIVER_SEEN_PER_SENDER
    );
}

#[test]
fn an_old_answer_under_the_second_ratchet_does_not_replace_a_newer_session() {
    loop {
        let mut w = World::new();
        let bob = w.address(BOB);
        // Alice would ask Bob for a fresh prekey on her own first contact. Bob's tell would then
        // replace the session this test measures, so keep that control exchange out of it.
        w.nodes[ALICE]
            .private_reach
            .last_ask
            .insert(bob, u64::MAX / 2);
        w.close(BOB);
        w.send_traced(ALICE, BOB, b"first");
        w.pass(5);
        w.open(BOB);
        w.pass(60);
        assert_eq!(w.read(BOB), bodies(&[b"first"]));

        // Bob answers while Alice is out of reach, and his answer waits somewhere.
        w.drop_link(ALICE);
        let answer = w.send_traced(BOB, ALICE, b"old answer");
        let old_answer = w.nodes[BOB]
            .store
            .get(&answer)
            .expect("Bob carries his answer");

        // Then Bob loses his store, and says hello again from an empty one.
        w.close(BOB);
        w.nodes[BOB] = Node::from_identity_secret(&w.secrets[BOB]);
        w.open(BOB);
        w.pass(5);
        let hello = w.send_traced(BOB, ALICE, b"hello again");
        let hello = w.nodes[BOB]
            .store
            .get(&hello)
            .expect("Bob has Alice's prekey from the relay, so the hello is sealed");
        let own = w.nodes[ALICE].sessions[&bob].established_by;
        w.nodes[ALICE].ingest(hello);
        let newer = w.nodes[ALICE].sessions[&bob].established_by;
        if newer == own {
            // Alice's own handshake won this time, which is not the case under test.
            continue;
        }

        // The old answer reaches Alice now. It opens under the second ratchet of a handshake
        // that is no longer her session with Bob.
        w.nodes[ALICE].ingest(old_answer);
        assert!(
            w.nodes[ALICE].sessions[&bob].established_by == newer,
            "the session Bob holds now stays"
        );
        assert!(
            !w.nodes[ALICE].last_reset_req.contains_key(&bob),
            "and Bob is not asked to start over: that would end the session that works"
        );
        w.dial(ALICE);
        w.pass(10);
        w.read(ALICE);
        w.send_traced(ALICE, BOB, b"after");
        w.pass(30);
        assert_eq!(w.read(BOB), bodies(&[b"after"]));
        return;
    }
}

#[test]
fn a_signed_reset_alone_brings_the_second_copy() {
    // The clock stays in epoch 0 here, so that a restarted node publishes no advert of its own
    // at its first tick: nothing but the reset can tell Alice.
    let bob_secret = Identity::generate().to_secret_bytes();
    let mut alice = Node::new(Identity::generate());
    let mut bob = Node::from_identity_secret(&bob_secret);
    alice.tick(1_000);
    bob.tick(1_000);
    alice.handle(BearerEvent::Connected(71, Role::Initiator));
    bob.handle(BearerEvent::Connected(72, Role::Responder));
    pump_pair(&mut alice, 71, &mut bob, 72);
    alice.publish_prekey().unwrap();
    bob.publish_prekey().unwrap();
    pump_pair(&mut alice, 71, &mut bob, 72);
    let peer = bob.address();
    alice.handle(BearerEvent::Disconnected(71));
    bob.handle(BearerEvent::Disconnected(72));

    let id = alice
        .send_message_traced(peer, "text/plain".into(), b"first".to_vec(), true)
        .unwrap();
    assert_eq!(alice.held_copies.len(), 1);
    let standing = alice.directory.prekey_standing(&peer);
    // Keep the private prekey control exchange out of this reset-only scenario.
    alice.private_reach.last_ask.insert(peer, 1_000);

    // Bob's app is restarted, and the two meet again before it has published anything.
    let store = bob.clone_store();
    let mut bob = Node::with_store(Identity::from_secret_bytes(&bob_secret), store);
    alice.tick(2_000);
    bob.tick(2_000);
    alice.handle(BearerEvent::Connected(73, Role::Initiator));
    bob.handle(BearerEvent::Connected(74, Role::Responder));
    pump_pair(&mut alice, 73, &mut bob, 74);

    let mut got = Vec::new();
    for bundle in bob.take_inbox() {
        let id = bundle.id();
        if let Ok(Some(message)) = bob.read_message(&bundle) {
            got.push(message.body);
        }
        let _ = bob.accept_inbox(&id);
    }
    pump_pair(&mut alice, 73, &mut bob, 74);
    assert_eq!(got, bodies(&[b"first"]));
    assert!(
        !bob.last_reset_req.is_empty(),
        "Bob could not open the first copy and asked"
    );
    assert!(
        alice.directory.prekey_standing(&peer) == standing,
        "and no advert of his told Alice"
    );
    assert!(alice
        .message_status(&id)
        .is_some_and(|(_, delivered, _, _)| delivered));
}

#[test]
fn a_first_contact_the_peer_can_no_longer_open_starts_over() {
    let mut w = World::new();
    w.close(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    assert_eq!(w.nodes[ALICE].held_copies.len(), 1);

    // Bob stays away until the signed prekey both copies rest on is past what he keeps.
    w.now += (PREKEY_EPOCH_WINDOW + 2) * PREKEY_EPOCH_MS;
    w.pass(2);
    assert!(
        w.nodes[ALICE].held_copies.is_empty(),
        "a copy nobody can open is not kept"
    );
    assert!(w.nodes[ALICE]
        .store
        .list_kv("first-contact-copy/")
        .is_empty());

    w.open(BOB);
    w.pass(30);
    w.send_quietly(ALICE, BOB, b"later");
    w.pass(30);
    assert_eq!(
        w.read(BOB),
        bodies(&[b"later"]),
        "the next message opens a handshake Bob can read"
    );
}

#[test]
fn a_refused_write_changes_nothing_and_a_refused_release_stays_kept_back() {
    let mut alice = Node::with_store(Identity::generate(), FaultStore::default());
    let mut bob = Node::new(Identity::generate());
    let (alice_link, bob_link) = (91, 92);
    alice.tick(1_000);
    bob.tick(1_000);
    alice.handle(BearerEvent::Connected(alice_link, Role::Initiator));
    bob.handle(BearerEvent::Connected(bob_link, Role::Responder));
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    bob.publish_prekey().unwrap();
    pump_pair(&mut alice, alice_link, &mut bob, bob_link);
    let peer = bob.address();

    // The store refuses the batch of a first send.
    alice.store.fail_critical_put_prefix = Some("first-contact/".into());
    assert!(alice
        .send_message(peer, "text/plain".into(), b"first".to_vec(), false)
        .is_err());
    assert!(!alice.has_session(&peer), "no session was opened");
    assert!(alice.first_contacts.is_empty() && alice.held_copies.is_empty());
    assert!(alice.drain_outgoing().is_empty(), "and nothing was offered");

    alice.store.fail_critical_put_prefix = None;
    alice
        .send_message(peer, "text/plain".into(), b"first".to_vec(), false)
        .unwrap();
    assert_eq!(alice.held_copies.len(), 1);

    // The store refuses the batch that sends the second copy.
    alice.store.fail_critical_remove_prefix = Some("first-contact-copy/".into());
    alice.handle_session_reset(peer);
    assert_eq!(
        alice.held_copies.len(),
        1,
        "a copy that could not leave is still kept back"
    );
    alice.store.fail_critical_remove_prefix = None;
    alice.tick(2_000);
    assert!(alice.held_copies.is_empty(), "and leaves at the next tick");
}

#[test]
fn rows_that_cannot_be_read_are_counted_when_a_node_starts() {
    let mut store = MemoryStore::new();
    store.put_kv("first-contact/garbled", vec![0xff; 3]);
    store.put_kv("first-contact-copy/garbled", vec![0xff; 3]);
    let mut node = Node::with_store(Identity::generate(), store);
    let report = node.take_rehydrate_report();
    assert!(report.dropped.contains(&("first-contact", 1)));
    assert!(report.dropped.contains(&("first-contact-copy", 1)));
}

#[test]
fn a_session_from_before_first_contacts_were_recorded_is_still_dropped_by_a_fresher_advert() {
    let mut w = World::new();
    let bob = w.address(BOB);
    w.close(BOB);
    w.send_quietly(ALICE, BOB, b"first");
    w.pass(5);
    // What an earlier release left on a phone: the unanswered session and nothing else.
    w.nodes[ALICE].first_contacts.clear();
    w.nodes[ALICE].held_copies.clear();
    assert!(w.nodes[ALICE].has_session(&bob));

    w.open(BOB);
    w.pass(30);
    assert!(
        !w.nodes[ALICE].has_session(&bob),
        "with no second copy to send, the next message has to open a new handshake"
    );
}

#[test]
fn a_running_app_stops_advertising_a_one_time_prekey_it_has_wiped() {
    let mut w = World::new();
    let bob = w.address(BOB);
    // One of Bob's one-time prekeys was used, and long enough ago for its secret to be wiped.
    let used = w.nodes[BOB].prekey_bundle().opks[0].id;
    let at = w.now;
    w.nodes[BOB].opk_used_at.insert(used, at);
    w.now += OPK_RETAIN_AFTER_USE_MS;
    w.pass(3);
    assert!(!w.nodes[BOB].holds_opk(used), "the secret is wiped");

    let offered = w.nodes[BOB].prekey_bundle().opks;
    assert!(
        offered.iter().all(|opk| w.nodes[BOB].holds_opk(opk.id)),
        "so Bob may not go on offering it"
    );
    let held = w.nodes[ALICE]
        .directory
        .prekey(&bob)
        .expect("Alice holds Bob's advert");
    assert!(
        !held.opks.iter().any(|opk| opk.id == used),
        "and the advert Alice holds no longer lists it"
    );
}

#[test]
fn a_large_traced_first_message_to_a_closed_app_arrives_and_is_receipted() {
    let mut w = World::new();
    w.close(BOB);
    let body = vec![0x5a_u8; 100 * 1024];
    let id = w.send_traced(ALICE, BOB, &body);
    w.pass(10);
    w.open(BOB);
    w.pass(120);
    assert_eq!(w.read(BOB), vec![body]);
    w.pass(60);
    assert!(
        w.delivered(ALICE, &id),
        "the receipt for the second copy lands on the id Alice's app holds"
    );
}
