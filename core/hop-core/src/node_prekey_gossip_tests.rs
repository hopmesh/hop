//! Prekey adverts reaching a node THROUGH A RELAY, after a restart and under the ingest limiter.
//!
//! A private send needs the recipient's prekey in the sender's directory (`send_message` defers
//! without one), and so does the receipt a recipient sends back. The directory is rebuilt from
//! gossip, so these tests pin what gossip owes a node in the two cases a phone hits every day:
//! its app was restarted, and the relay it dials knows more peers than one ingest window admits.
//!
//! Measured on handsets on 26 December 2026 (Hop 0.0.6, the hosted relay): a first message between
//! two phones stayed at `relayed=0` until the RECIPIENT's app was restarted, in both directions.

use super::*;
use std::collections::HashMap;

/// The same in-memory fabric the main test module uses: route each node's outgoing bytes to the
/// peer on the matching link id until nothing moves.
struct Fabric {
    routes: HashMap<(usize, LinkId), (usize, LinkId)>,
    /// Records (not handshake packets) each node has put on each of its links.
    records: HashMap<(usize, LinkId), usize>,
}

impl Fabric {
    fn new() -> Self {
        Self {
            routes: HashMap::new(),
            records: HashMap::new(),
        }
    }

    fn connect(&mut self, nodes: &mut [Node], a: usize, la: LinkId, b: usize, lb: LinkId) {
        self.routes.insert((a, la), (b, lb));
        self.routes.insert((b, lb), (a, la));
        nodes[a].handle(BearerEvent::Connected(la, Role::Initiator));
        nodes[b].handle(BearerEvent::Connected(lb, Role::Responder));
        self.pump(nodes);
    }

    fn pump(&mut self, nodes: &mut [Node]) {
        for _ in 0..1000 {
            let mut any = false;
            for i in 0..nodes.len() {
                for (link, bytes) in nodes[i].drain_outgoing() {
                    any = true;
                    if !matches!(decode_link_packet(&bytes), Some(LinkPacket::Handshake(_))) {
                        *self.records.entry((i, link)).or_default() += 1;
                    }
                    if let Some(&(j, jl)) = self.routes.get(&(i, link)) {
                        nodes[j].handle(BearerEvent::Data(jl, bytes));
                    }
                }
            }
            if !any {
                break;
            }
        }
    }
}

/// Read and accept everything in a node's inbox, the way an app does, and return the bodies.
fn read_all(node: &mut Node) -> Vec<Vec<u8>> {
    let mut bodies = Vec::new();
    for bundle in node.take_inbox() {
        let id = bundle.id();
        if let Some(message) = node.read_message(&bundle).unwrap() {
            bodies.push(message.body);
        }
        node.accept_inbox(&id).unwrap();
    }
    bodies
}

const ALICE: usize = 0;
const RELAY: usize = 1;
const BOB: usize = 2;

/// Alice and Bob each dial the relay and publish a prekey. Neither is linked to the other.
fn two_peers_on_a_relay(alice_secret: &[u8; 32], bob_secret: &[u8; 32]) -> (Fabric, [Node; 3]) {
    let mut nodes = [
        Node::from_identity_secret(alice_secret),
        Node::new(Identity::generate()),
        Node::from_identity_secret(bob_secret),
    ];
    let mut net = Fabric::new();
    net.connect(&mut nodes, BOB, 1, RELAY, 2);
    nodes[BOB].publish_prekey().unwrap();
    net.pump(&mut nodes);
    net.connect(&mut nodes, ALICE, 1, RELAY, 1);
    nodes[ALICE].publish_prekey().unwrap();
    net.pump(&mut nodes);
    (net, nodes)
}

/// Stop and start one peer's app: the same identity on the same store, and a fresh link to the
/// relay, which drops the stale one. The restarted node publishes its prekey as an app does.
fn restart(
    net: &mut Fabric,
    nodes: &mut [Node; 3],
    who: usize,
    secret: &[u8; 32],
    old_relay_link: LinkId,
    new_link: LinkId,
    new_relay_link: LinkId,
) {
    let store = nodes[who].clone_store();
    nodes[who] = Node::with_store(Identity::from_secret_bytes(secret), store);
    nodes[RELAY].handle(BearerEvent::Disconnected(old_relay_link));
    net.connect(nodes, who, new_link, RELAY, new_relay_link);
    nodes[who].publish_prekey().unwrap();
    net.pump(nodes);
}

#[test]
fn two_peers_on_a_relay_exchange_a_private_message_with_a_receipt() {
    // The control: without any restart the path works end to end.
    let alice_secret = Identity::generate().to_secret_bytes();
    let bob_secret = Identity::generate().to_secret_bytes();
    let (mut net, mut nodes) = two_peers_on_a_relay(&alice_secret, &bob_secret);
    let bob = nodes[BOB].address();
    assert!(nodes[ALICE].knows_prekey(&bob));

    let id = nodes[ALICE]
        .send_message(bob, "text/plain".into(), b"hello".to_vec(), true)
        .unwrap();
    net.pump(&mut nodes);
    assert_eq!(read_all(&mut nodes[BOB]), vec![b"hello".to_vec()]);
    net.pump(&mut nodes);
    let (_, delivered, _, _) = nodes[ALICE].message_status(&id).expect("status");
    assert!(delivered, "the receipt came back through the relay");
}

#[test]
fn a_restarted_sender_still_reaches_a_peer_it_met_through_the_relay() {
    let alice_secret = Identity::generate().to_secret_bytes();
    let bob_secret = Identity::generate().to_secret_bytes();
    let (mut net, mut nodes) = two_peers_on_a_relay(&alice_secret, &bob_secret);
    let bob = nodes[BOB].address();
    assert!(
        nodes[ALICE].knows_prekey(&bob),
        "first contact: Alice learns Bob's prekey through the relay"
    );

    restart(&mut net, &mut nodes, ALICE, &alice_secret, 1, 2, 3);

    assert!(
        nodes[ALICE].knows_prekey(&bob),
        "after a restart Alice must still hold Bob's prekey: Bob has published nothing new, and \
         the relay will not send her the advert a second time"
    );
    let id = nodes[ALICE]
        .send_message(bob, "text/plain".into(), b"after restart".to_vec(), true)
        .unwrap();
    net.pump(&mut nodes);
    assert_eq!(
        read_all(&mut nodes[BOB]),
        vec![b"after restart".to_vec()],
        "the message must leave Alice and reach Bob without Bob restarting"
    );
    net.pump(&mut nodes);
    let (relayed, delivered, _, _) = nodes[ALICE].message_status(&id).expect("status");
    assert!(relayed >= 1, "the bundle was handed to the relay");
    assert!(delivered, "and Bob's receipt came back");
}

#[test]
fn a_restarted_recipient_still_sends_its_receipt_back() {
    let alice_secret = Identity::generate().to_secret_bytes();
    let bob_secret = Identity::generate().to_secret_bytes();
    let (mut net, mut nodes) = two_peers_on_a_relay(&alice_secret, &bob_secret);
    let bob = nodes[BOB].address();
    let alice = nodes[ALICE].address();

    // Bob's app restarts. He republishes, so Alice (still connected) learns his fresh prekey.
    restart(&mut net, &mut nodes, BOB, &bob_secret, 2, 2, 4);
    assert!(nodes[ALICE].knows_prekey(&bob));

    let id = nodes[ALICE]
        .send_message(
            bob,
            "text/plain".into(),
            b"to a restarted peer".to_vec(),
            true,
        )
        .unwrap();
    net.pump(&mut nodes);
    assert_eq!(
        read_all(&mut nodes[BOB]),
        vec![b"to a restarted peer".to_vec()]
    );
    net.pump(&mut nodes);
    let (_, delivered, _, _) = nodes[ALICE].message_status(&id).expect("status");
    assert!(
        delivered,
        "Bob restarted and Alice published nothing since, so Bob's directory no longer holds her \
         prekey (known: {}); his receipt must reach her all the same",
        nodes[BOB].knows_prekey(&alice)
    );
}

#[test]
fn a_node_that_dials_a_busy_relay_learns_every_prekey_it_holds() {
    // More publishers than one ingest window admits on a link. Their adverts are signed and held
    // by the relay; the publishers themselves need not be running for the newcomer to be owed them.
    const PEERS: usize = 150;
    let mut nodes = [
        Node::new(Identity::generate()), // the relay
        Node::new(Identity::generate()), // the newcomer
    ];
    let mut net = Fabric::new();
    let mut now = 1_000u64;
    tick_all(&mut net, &mut nodes, now);
    let mut peers = Vec::with_capacity(PEERS);
    for i in 0..PEERS as u64 {
        let advert = foreign_prekey(i);
        peers.push(advert.body.publisher);
        nodes[0].publish(advert);
    }
    let held = peers.iter().filter(|p| nodes[0].knows_prekey(p)).count();
    assert_eq!(held, PEERS, "the relay holds every peer's prekey");

    // The newcomer dials the relay, then time passes, tick by tick.
    net.connect(&mut nodes, 1, 1, 0, 1);
    for _ in 0..30 {
        now += 1_000;
        tick_all(&mut net, &mut nodes, now);
    }
    let known = peers.iter().filter(|p| nodes[1].knows_prekey(p)).count();
    assert_eq!(
        known, PEERS,
        "thirty seconds after dialing, the newcomer can seal to only {known} of the {PEERS} peers \
         the relay knows"
    );
}

/// A signed prekey advert from an identity that is not one of the test's nodes.
fn foreign_prekey(created_at: u64) -> Advert {
    let publisher = Identity::generate();
    let spk = publisher.derive_prekey();
    let kind = AdvertKind::PreKey {
        spk_pub: spk.public,
        spk_sig: spk.sig.to_vec(),
        opks: Vec::new(),
        opk_sig: Vec::new(),
    };
    Advert::publish(&publisher, kind, created_at, PREKEY_TTL_MS, 1).unwrap()
}

fn prekeys_held(node: &Node) -> Vec<Advert> {
    let mut held = node.directory.gossip_offer(&HashSet::new());
    held.retain(|advert| matches!(advert.body.kind, AdvertKind::PreKey { .. }));
    held
}

fn tick_all(net: &mut Fabric, nodes: &mut [Node], now: u64) {
    for node in nodes.iter_mut() {
        node.tick(now);
    }
    net.pump(nodes);
}

#[test]
fn a_restart_is_noticed_when_the_new_prekey_came_another_way() {
    let alice_secret = Identity::generate().to_secret_bytes();
    let bob_secret = Identity::generate().to_secret_bytes();
    let (mut net, mut nodes) = two_peers_on_a_relay(&alice_secret, &bob_secret);
    let bob = nodes[BOB].address();

    nodes[RELAY].handle(BearerEvent::Disconnected(1));
    nodes[ALICE] = Node::from_identity_secret(&alice_secret);
    nodes[ALICE].publish_prekey().unwrap();
    // A neighbour of Alice hands the relay her new advert before her own link is up, so the copy
    // that arrives on her link is a duplicate.
    let fresh = prekeys_held(&nodes[ALICE]).pop().unwrap();
    nodes[RELAY].publish(fresh);

    net.connect(&mut nodes, ALICE, 2, RELAY, 3);
    assert!(
        nodes[ALICE].knows_prekey(&bob),
        "the relay must see the restart even when Alice's advert is not news to it"
    );
}

#[test]
fn a_flap_or_a_replenished_batch_is_not_a_restart() {
    let alice_secret = Identity::generate().to_secret_bytes();
    let bob_secret = Identity::generate().to_secret_bytes();
    let (mut net, mut nodes) = two_peers_on_a_relay(&alice_secret, &bob_secret);
    for _ in 0..40 {
        nodes[RELAY].publish(foreign_prekey(0));
    }
    for s in 1..=10 {
        tick_all(&mut net, &mut nodes, s * 1_000);
    }

    // Alice's link drops and returns, and her running app replenishes its one-time prekeys.
    nodes[ALICE].handle(BearerEvent::Disconnected(1));
    nodes[RELAY].handle(BearerEvent::Disconnected(1));
    nodes[ALICE].mint_opk_batch();
    nodes[ALICE].publish_prekey().unwrap();
    net.connect(&mut nodes, ALICE, 2, RELAY, 3);
    assert_eq!(
        net.records.get(&(RELAY, 3)),
        None,
        "the relay owes a peer that kept running nothing it already sent"
    );
}

#[test]
fn a_link_carries_our_prekey_first_then_linked_publishers_at_the_pace() {
    // The relay's own prekey and the linked publisher's are older than everything it relays, so
    // recency alone would put them last.
    let mut nodes = [
        Node::new(Identity::generate()), // the relay
        Node::new(Identity::generate()), // a publisher linked to it
        Node::new(Identity::generate()), // the newcomer
    ];
    let mut net = Fabric::new();
    nodes[0].publish_prekey().unwrap();
    nodes[1].publish_prekey().unwrap();
    net.connect(&mut nodes, 1, 1, 0, 1);
    tick_all(&mut net, &mut nodes, 5_000);
    for i in 0..100 {
        nodes[0].publish(foreign_prekey(1_000 + i));
    }

    net.connect(&mut nodes, 2, 1, 0, 2);
    let (relay, linked) = (nodes[0].address(), nodes[1].address());
    let pace = MAX_ADVERT_OFFERS_PER_WINDOW as usize;
    assert!(nodes[2].knows_prekey(&relay), "our own prekey leads");
    assert!(nodes[2].knows_prekey(&linked), "then a live publisher's");
    assert_eq!(prekeys_held(&nodes[2]).len(), pace, "one window's worth");

    // A prekey we publish in the middle of the backlog goes out with the next window.
    let fresh = nodes[0].publish_prekey().unwrap();
    tick_all(&mut net, &mut nodes, 6_000);
    assert!(
        nodes[2].directory.contains(&fresh),
        "never behind the backlog"
    );
    assert!(prekeys_held(&nodes[2]).len() <= 2 * pace);
}

#[test]
fn a_dropped_link_loses_none_of_the_backlog_and_repeats_none_of_it() {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    let mut net = Fabric::new();
    for node in nodes.iter_mut() {
        node.tick(1_000);
    }
    const HELD: usize = 100;
    for i in 0..HELD as u64 {
        nodes[0].publish(foreign_prekey(i));
    }
    net.connect(&mut nodes, 1, 1, 0, 1);
    for s in 2..5 {
        tick_all(&mut net, &mut nodes, s * 1_000);
    }
    let before = prekeys_held(&nodes[1]).len();
    assert!(before > 0 && before < HELD, "the link drops mid-backlog");

    nodes[0].handle(BearerEvent::Disconnected(1));
    nodes[1].handle(BearerEvent::Disconnected(1));
    net.connect(&mut nodes, 1, 2, 0, 2);
    for s in 5..25 {
        tick_all(&mut net, &mut nodes, s * 1_000);
    }
    assert_eq!(prekeys_held(&nodes[1]).len(), HELD, "all of it arrived");
    assert_eq!(
        net.records[&(0, 1)] + net.records[&(0, 2)],
        HELD,
        "and each advert crossed once"
    );
}

#[test]
fn an_app_left_running_gossips_one_prekey_not_every_one_it_ever_published() {
    // Hosts re-publish every two minutes. At six hours that used to be 180 adverts, all of them
    // re-sent to every neighbour every twelve seconds.
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    for i in 1..=180u64 {
        nodes[0].tick(i * 120_000);
        nodes[0].publish_prekey().unwrap();
        tick_all(&mut net, &mut nodes, i * 120_000);
    }
    let me = nodes[0].address();
    assert_eq!(nodes[0].directory.advert_ids_by_publisher(&me).len(), 1);
    assert_eq!(nodes[1].directory.advert_ids_by_publisher(&me).len(), 1);
}

#[test]
fn two_apps_sharing_an_identity_do_not_refill_each_others_links() {
    let shared = Identity::generate().to_secret_bytes();
    let mut nodes = [
        Node::from_identity_secret(&shared),
        Node::new(Identity::generate()), // the relay
        Node::from_identity_secret(&shared),
    ];
    for node in nodes.iter_mut() {
        node.set_route_to_me(false); // no receiver beacons, so every record is an advert
    }
    let mut net = Fabric::new();
    const HELD: usize = 40;
    for _ in 0..HELD {
        nodes[RELAY].publish(foreign_prekey(0));
    }
    net.connect(&mut nodes, 0, 1, RELAY, 1);
    net.connect(&mut nodes, 2, 1, RELAY, 2);
    // Each publishes in turn, so the newest batch of this publisher keeps jumping between two runs.
    for s in 1..=120u64 {
        if s % 10 == 0 {
            let app = if s % 20 == 0 { 0 } else { 2 };
            nodes[app].publish_prekey().unwrap();
        }
        tick_all(&mut net, &mut nodes, s * 1_000);
    }
    for link in [1, 2] {
        assert_eq!(
            net.records[&(RELAY, link)],
            HELD,
            "each app hears each foreign prekey once"
        );
    }
}

#[test]
fn a_restarted_relay_is_refilled_by_the_peers_it_had_synced() {
    // The relay's directory dies with its process too. Bob is away when it comes back, so only
    // Alice, who met him through the old process, can give the new one his prekey.
    let secrets: Vec<_> = (0..3)
        .map(|_| Identity::generate().to_secret_bytes())
        .collect();
    let mut nodes: Vec<Node> = secrets
        .iter()
        .map(|secret| Node::from_identity_secret(secret))
        .collect();
    nodes.push(Node::new(Identity::generate())); // Carol, who has met nobody
    const CAROL: usize = 3;
    let mut net = Fabric::new();
    // A relay publishes nothing itself. Its first tick rotates the signed prekey in, and that does.
    let mut now = 1_766_000_000_000u64;
    tick_all(&mut net, &mut nodes, now);
    net.connect(&mut nodes, BOB, 1, RELAY, 2);
    net.connect(&mut nodes, ALICE, 1, RELAY, 1);
    for _ in 0..3 {
        now += 1_000;
        tick_all(&mut net, &mut nodes, now);
    }
    let bob = nodes[BOB].address();
    assert!(nodes[ALICE].knows_prekey(&bob));

    nodes[BOB].handle(BearerEvent::Disconnected(1));
    nodes[RELAY] = Node::from_identity_secret(&secrets[RELAY]);
    nodes[RELAY].tick(now);
    assert!(!nodes[RELAY].knows_prekey(&bob), "its directory is gone");
    nodes[ALICE].handle(BearerEvent::Disconnected(1));
    net.connect(&mut nodes, ALICE, 11, RELAY, 11);
    net.connect(&mut nodes, CAROL, 1, RELAY, 3);
    for _ in 0..3 {
        now += 1_000;
        tick_all(&mut net, &mut nodes, now);
    }
    assert!(nodes[CAROL].knows_prekey(&bob));
}

#[test]
fn an_advert_is_not_sent_back_to_the_peer_that_gave_it() {
    let mut nodes = [
        Node::new(Identity::generate()), // the relay
        Node::new(Identity::generate()),
    ];
    for node in nodes.iter_mut() {
        node.set_route_to_me(false); // no receiver beacons, so every record is an advert
    }
    const HELD: usize = 20;
    for _ in 0..HELD {
        nodes[0].publish(foreign_prekey(0));
    }
    let mut net = Fabric::new();
    net.connect(&mut nodes, 1, 1, 0, 1);
    for s in 1..=20 {
        tick_all(&mut net, &mut nodes, s * 1_000);
    }
    assert_eq!(net.records.get(&(0, 1)), Some(&HELD));
    assert_eq!(net.records.get(&(1, 1)), None, "nothing comes back");
}
