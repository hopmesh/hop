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
use super::*;

/// How far apart the tests place the one-time prekey ids of two processes. A real process draws
/// its offset at random; the tests place them so that no run can land next to another by chance.
const RUN_STEP: u32 = 0x1000_0000;

/// Two phones and the relay both of them dial. Neither phone is linked to the other.
///
/// A phone's app can be closed and opened again, which makes it a new process on the phone's
/// store, as on a handset. A closed app does nothing: no clock, no link.
struct World {
    net: Fabric,
    nodes: [Node; 3],
    secrets: [[u8; 32]; 3],
    /// Whether each node's process is alive.
    running: [bool; 3],
    /// Each connected app's link to the relay: its own id for it, then the relay's.
    links: [Option<(LinkId, LinkId)>; 3],
    next_link: LinkId,
    next_run: u32,
    now: u64,
}

impl World {
    /// Both apps are open, each has published a prekey through the relay, and neither has sent
    /// the other anything yet.
    fn new() -> Self {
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
            now: 1_000,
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
    fn open(&mut self, who: usize) {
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

    /// Close a phone's app. Its process ends, and what it kept in memory ends with it.
    fn close(&mut self, who: usize) {
        assert!(self.running[who], "the app is not open");
        self.drop_link(who);
        self.running[who] = false;
    }

    /// The app loses its link to the relay and keeps running.
    fn drop_link(&mut self, who: usize) {
        let (own, relays) = self.links[who]
            .take()
            .expect("the app is linked to the relay");
        self.nodes[RELAY].handle(BearerEvent::Disconnected(relays));
        self.nodes[who].handle(BearerEvent::Disconnected(own));
        self.net.pump(&mut self.nodes);
    }

    /// A running app dials the relay, on link ids nothing has used before.
    fn dial(&mut self, who: usize) {
        assert!(self.running[who] && self.links[who].is_none());
        let (own, relays) = (self.next_link, self.next_link + 1);
        self.next_link += 2;
        self.net.connect(&mut self.nodes, who, own, RELAY, relays);
        self.links[who] = Some((own, relays));
    }

    /// Let time pass for every process that is alive.
    fn pass(&mut self, seconds: u64) {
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
    fn send(&mut self, from: usize, to: usize, body: &[u8]) -> BundleId {
        let to = self.address(to);
        let id = self.nodes[from]
            .send_message(to, "text/plain".into(), body.to_vec(), true)
            .unwrap();
        self.net.pump(&mut self.nodes);
        id
    }

    /// The opt-in traced send, with a receipt asked for.
    fn send_traced(&mut self, from: usize, to: usize, body: &[u8]) -> BundleId {
        let to = self.address(to);
        let id = self.nodes[from]
            .send_message_traced(to, "text/plain".into(), body.to_vec(), true)
            .unwrap();
        self.net.pump(&mut self.nodes);
        id
    }

    /// Read everything in an app's inbox, the way an app does, and return what it could show its
    /// user. What it cannot open, it can only put aside.
    fn read(&mut self, who: usize) -> Vec<Vec<u8>> {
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
    fn delivered(&self, who: usize, id: &BundleId) -> bool {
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

    w.open(BOB);
    w.pass(30);
    let mut got = w.read(BOB);
    // Reading what he cannot open is what makes Bob ask Alice to start over.
    w.pass(60);
    got.extend(w.read(BOB));
    assert_eq!(
        got,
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
    // it can open the message as it was first sealed, and must not be sent it a second time.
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
