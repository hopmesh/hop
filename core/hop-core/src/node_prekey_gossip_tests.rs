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
}

impl Fabric {
    fn new() -> Self {
        Self {
            routes: HashMap::new(),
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
        .send_message(bob, "text/plain".into(), b"to a restarted peer".to_vec(), true)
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
    // More peers than one ingest window admits on a link.
    const PEERS: usize = 150;
    let mut nodes: Vec<Node> = Vec::with_capacity(PEERS + 2);
    nodes.push(Node::new(Identity::generate())); // 0: the relay
    let mut net = Fabric::new();
    let mut peers = Vec::with_capacity(PEERS);
    for i in 0..PEERS {
        nodes.push(Node::new(Identity::generate()));
        let index = nodes.len() - 1;
        net.connect(&mut nodes, index, 1, 0, (i + 10) as LinkId);
        nodes[index].publish_prekey().unwrap();
        net.pump(&mut nodes);
        peers.push(nodes[index].address());
        // One ingest window per publisher, so the relay itself admits every advert.
        let now = ((i + 1) as u64) * 2_000;
        for node in nodes.iter_mut() {
            node.tick(now);
        }
        net.pump(&mut nodes);
    }
    let held = peers.iter().filter(|p| nodes[0].knows_prekey(p)).count();
    assert_eq!(held, PEERS, "the relay holds every peer's prekey");

    // A newcomer dials the relay, then time passes, tick by tick.
    nodes.push(Node::new(Identity::generate()));
    let newcomer = nodes.len() - 1;
    let mut now = (PEERS as u64 + 2) * 2_000;
    for node in nodes.iter_mut() {
        node.tick(now);
    }
    net.connect(&mut nodes, newcomer, 1, 0, 5_000);
    for _ in 0..30 {
        now += 1_000;
        for node in nodes.iter_mut() {
            node.tick(now);
        }
        net.pump(&mut nodes);
    }
    let known = peers.iter().filter(|p| nodes[newcomer].knows_prekey(p)).count();
    assert_eq!(
        known, PEERS,
        "thirty seconds after dialing, the newcomer can seal to only {known} of the {PEERS} peers \
         the relay knows"
    );
}
