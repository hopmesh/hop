//! A node takes a limited number of private bundles and vaccines per second on one link and drops
//! the rest unread. These tests pin that whoever sends them stays under that, so that everything
//! a node holds for a link arrives, and what somebody is waiting for arrives first.

use super::prekey_gossip_tests::{Fabric, ALICE, BOB, RELAY};
use super::receipt_tests::{acquainted, carry};
use super::*;

const NOW: u64 = 1_800_000_000_000;
/// What one link takes of private bundles and vaccines in one window.
const PACE: usize = MAX_PRIVATE_OFFERS_PER_WINDOW as usize;
/// The part of that open to the backlog no gradient steers down the link.
const SHARE: usize = MAX_UNSTEERED_OFFERS_PER_WINDOW as usize;
/// How many bundles the tests about a backlog give a node to carry.
const BACKLOG: usize = 600;

// More calls than one window and one list take between them, so that some are on no list.
const _: () = assert!(MAX_OUTSTANDING_REQUESTS > PACE + DEFAULT_MAX_RELAYED);
// More of a backlog left than one tick looks at.
const _: () = assert!(BACKLOG - SHARE > MAX_OWED_LOOKS_PER_TICK);

fn numbered(count: usize) -> Vec<Vec<u8>> {
    (0..count).map(|i| format!("{i:03}").into_bytes()).collect()
}

#[test]
fn a_message_reaches_a_phone_whose_relay_holds_more_than_a_link_takes_at_once() {
    let mut w = acquainted();
    w.nodes[RELAY].set_max_relayed(4_096);
    w.close(BOB);
    carry(&mut w.nodes[RELAY], 600);
    w.pass(5);
    let bodies = numbered(12);
    let sent: Vec<BundleId> = bodies.iter().map(|body| w.send(ALICE, BOB, body)).collect();
    w.open(BOB);
    w.pass(3);
    let mut got = w.read(BOB);
    got.sort();
    assert_eq!(got, bodies, "ahead of the backlog, on the one link");
    w.pass(5);
    assert!(sent.iter().all(|id| w.delivered(ALICE, id)));
}

#[test]
fn messages_that_come_in_faster_than_a_window_takes_still_pass_the_backlog() {
    let mut w = acquainted();
    w.nodes[RELAY].set_max_relayed(4_096);
    w.close(BOB);
    carry(&mut w.nodes[RELAY], 600);
    w.pass(1);
    w.open(BOB);
    // The backlog is on its way to Bob, a window's share at a time, when these arrive together.
    w.pass(1);
    let bodies = numbered(60);
    for body in &bodies {
        w.send(ALICE, BOB, body);
    }
    w.pass(2);
    let mut got = w.read(BOB);
    got.sort();
    assert_eq!(
        got, bodies,
        "what did not fit its window goes ahead of the backlog"
    );
}

#[test]
fn receipts_waiting_at_a_busy_relay_reach_a_sender_that_comes_back() {
    let mut w = acquainted();
    w.nodes[RELAY].set_max_relayed(4_096);
    let bodies = numbered(24);
    let sent: Vec<BundleId> = bodies.iter().map(|body| w.send(ALICE, BOB, body)).collect();
    w.pass(1);
    w.drop_link(ALICE);
    carry(&mut w.nodes[RELAY], 600);
    w.pass(3);
    assert_eq!(w.read(BOB).len(), bodies.len());
    w.pass(3);
    w.dial(ALICE);
    w.pass(15);
    let told = sent.iter().filter(|id| w.delivered(ALICE, id)).count();
    assert_eq!(told, sent.len());
}

/// Two nodes with a clock and room for more than one link takes at once. Neither says where its
/// own mail is to go, so the only gradients here are the ones a test lays: a mailbox is one of
/// 256, and among a few hundred strangers some would share a node's own.
fn two_roomy_nodes(now: u64) -> [Node; 2] {
    let mut nodes = [
        Node::new(Identity::generate()),
        Node::new(Identity::generate()),
    ];
    for node in &mut nodes {
        node.set_max_relayed(4_096);
        node.set_route_to_me(false);
        node.tick(now);
    }
    nodes
}

/// The private bundles and vaccines among the records a node has read off its links so far, in
/// the order it read them and before it let any of them in. This is what its limit counts.
fn paced_records(node: &Node) -> Vec<Bundle> {
    node.tap
        .iter()
        .filter_map(|record| match postcard::from_bytes::<Wire>(record) {
            Ok(Wire::Bundle(b))
                if b.is_private() || matches!(b.inner.dst, Destination::Vaccine(_)) =>
            {
                Some(b)
            }
            _ => None,
        })
        .collect()
}

/// The addressed bundles a node has read off its links as their sender signed them, unwrapped.
fn signed_records(node: &Node) -> usize {
    node.tap
        .iter()
        .filter(|record| {
            matches!(postcard::from_bytes::<Wire>(record), Ok(Wire::Bundle(b))
                if !b.is_private() && addressed_to(&b).is_some())
        })
        .count()
}

/// One second passes for both nodes, and what they send reaches the other.
fn second(net: &mut Fabric, nodes: &mut [Node; 2], now: &mut u64) {
    *now += 1_000;
    for node in nodes.iter_mut() {
        node.tick(*now);
    }
    net.pump(nodes);
}

/// What a node still owes its link 1: the steered, what has come in since, and the rest.
fn owed(node: &Node) -> &OwedBundles {
    match node.links.get(&1) {
        Some(LinkState::Up(est)) => &est.bundles_owed,
        _ => panic!("the link is up"),
    }
}

/// Tick both nodes until the second holds `count`, and check that no second brings it more than
/// a third of what it takes, counted as it reads them off the link: a far end two ticks late
/// then still reads all of them. The window the link came up in, which is behind us when this is
/// called, is held to the same. Each of them comes once.
fn hand_over(net: &mut Fabric, nodes: &mut [Node; 2], mut now: u64, count: usize) {
    let mut read = paced_records(&nodes[1]).len();
    assert!(read <= PACE, "{read} in the first window");
    for _ in 0..30 {
        second(net, nodes, &mut now);
        let reads = paced_records(&nodes[1]).len();
        assert!(reads - read <= PACE, "{} in one second", reads - read);
        read = reads;
    }
    assert_eq!(nodes[1].store.have().ids.len(), count);
    assert_eq!(read, count, "each of them once");
}

#[test]
fn a_link_up_hands_over_everything_a_node_holds() {
    let mut nodes = two_roomy_nodes(NOW);
    let count = MAX_PRIV_BUNDLES_PER_WINDOW as usize + 100;
    carry(&mut nodes[0], count);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    hand_over(&mut net, &mut nodes, NOW, count);
    let owed = owed(&nodes[0]);
    assert!(!owed.waiting());
    assert_eq!(
        owed.steered.capacity() + owed.fresh.capacity() + owed.rest.capacity(),
        0,
        "the lists give their memory back"
    );
}

#[test]
fn what_comes_in_faster_than_a_link_takes_it_is_handed_over_as_well() {
    let mut nodes = two_roomy_nodes(NOW);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    let count = MAX_PRIV_BUNDLES_PER_WINDOW as usize + 100;
    carry(&mut nodes[0], count);
    net.pump(&mut nodes);
    hand_over(&mut net, &mut nodes, NOW, count);
}

/// A node that is offline while its apps call services on as many strangers as it may have calls
/// open. Each call leaves a private link inside a private bundle.
fn call_strangers(node: &mut Node) {
    for _ in 0..MAX_OUTSTANDING_REQUESTS {
        let stranger = Identity::generate().address();
        node.send_service_request(stranger, "example".into(), "get".into(), vec![])
            .unwrap();
    }
}

#[test]
fn what_finds_no_room_on_a_list_is_handed_over_without_a_reconnect() {
    let mut nodes = two_roomy_nodes(NOW);
    // A phone with the room a node has unless its host gives it more, on the link to its relay.
    nodes[0].set_max_relayed(DEFAULT_MAX_RELAYED);
    let mut net = Fabric::new();
    net.connect_privately(&mut nodes, 0, 1, 1, 1);
    // All its calls are made in the one window.
    call_strangers(&mut nodes[0]);
    let owed = owed(&nodes[0]);
    assert_eq!(
        owed.fresh.len(),
        DEFAULT_MAX_RELAYED,
        "no more than the node may carry"
    );
    assert!(owed.refill, "so some calls are on no list");
    assert!(
        owed.wrapped.is_empty(),
        "a private link wraps them whatever we know of their callees"
    );
    net.pump(&mut nodes);
    hand_over(&mut net, &mut nodes, NOW, MAX_OUTSTANDING_REQUESTS);
    assert_eq!(signed_records(&nodes[1]), 0);
}

#[test]
fn a_link_up_hands_over_more_than_its_lists_have_room_for() {
    let mut nodes = two_roomy_nodes(NOW);
    nodes[0].set_max_relayed(DEFAULT_MAX_RELAYED);
    call_strangers(&mut nodes[0]);
    let mut net = Fabric::new();
    net.connect_privately(&mut nodes, 0, 1, 1, 1);
    let owed = owed(&nodes[0]);
    assert_eq!(owed.rest.len(), DEFAULT_MAX_RELAYED);
    assert!(owed.refill);
    hand_over(&mut net, &mut nodes, NOW, MAX_OUTSTANDING_REQUESTS);
}

#[test]
fn what_has_only_just_come_in_does_not_wait_behind_a_backlog() {
    let mut nodes = two_roomy_nodes(NOW);
    carry(&mut nodes[0], 600);
    let backlog: HashSet<BundleId> = nodes[0].store.have().ids.into_iter().collect();
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    // The link-up has put the backlog's share of this window on the link.
    carry(&mut nodes[0], 1);
    let newcomer = nodes[0]
        .store
        .have()
        .ids
        .into_iter()
        .find(|id| !backlog.contains(id))
        .expect("the bundle that has just come in");
    net.pump(&mut nodes);
    assert!(
        nodes[1].store.contains(&newcomer),
        "in the window it came in, with the backlog still on its way"
    );
    // And so it is in every window after, once a tick has sent the backlog's share on.
    let mut now = NOW;
    second(&mut net, &mut nodes, &mut now);
    let held: HashSet<BundleId> = nodes[0].store.have().ids.into_iter().collect();
    carry(&mut nodes[0], 1);
    let next = nodes[0]
        .store
        .have()
        .ids
        .into_iter()
        .find(|id| !held.contains(id))
        .expect("the next bundle to come in");
    net.pump(&mut nodes);
    assert!(nodes[1].store.contains(&next));
    assert!(nodes[1].store.have().ids.len() < 600);
}

#[test]
fn what_comes_in_with_no_room_left_goes_ahead_of_the_backlog() {
    let mut now = NOW;
    let mut nodes = two_roomy_nodes(now);
    carry(&mut nodes[0], 600);
    let backlog: HashSet<BundleId> = nodes[0].store.have().ids.into_iter().collect();
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    // More come in than this window has left once the backlog has had its share of it.
    carry(&mut nodes[0], 60);
    assert_eq!(owed(&nodes[0]).fresh.len(), 60 - (PACE - SHARE));
    net.pump(&mut nodes);
    second(&mut net, &mut nodes, &mut now);
    let held: HashSet<BundleId> = nodes[1].store.have().ids.into_iter().collect();
    let newcomers = held.iter().filter(|id| !backlog.contains(*id)).count();
    assert_eq!(newcomers, 60, "none of them behind the backlog");
    assert!(held.len() < 600);
}

/// Give a node `count` delivery vaccines to pass on.
fn carry_vaccines(node: &mut Node, count: usize) {
    for i in 0..count {
        let mut token = [0x5a; 32];
        token[..8].copy_from_slice(&(i as u64).to_le_bytes());
        let vaccine = Bundle::create_vaccine(
            token,
            BundleOpts {
                created_at: node.now_ms,
                ..Default::default()
            },
        );
        assert_eq!(node.ingest(vaccine), IngestOutcome::Held);
    }
}

#[test]
fn vaccines_count_against_the_same_pace() {
    let mut nodes = two_roomy_nodes(NOW);
    let count = MAX_PRIV_BUNDLES_PER_WINDOW as usize + 100;
    // As many vaccines as a node passes on at all, and private bundles for the rest.
    carry_vaccines(&mut nodes[0], MAX_RELAYED_VACCINES);
    carry(&mut nodes[0], count - MAX_RELAYED_VACCINES);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    hand_over(&mut net, &mut nodes, NOW, count);
}

#[test]
fn addressed_bundles_that_leave_wrapped_keep_the_same_pace() {
    let mut nodes = two_roomy_nodes(NOW);
    let count = MAX_OUTSTANDING_REQUESTS + 100;
    // A phone that was offline while its apps made their calls, and that carries some bundles
    // for others besides.
    call_strangers(&mut nodes[0]);
    carry(&mut nodes[0], 100);
    let mut net = Fabric::new();
    // Over a private link each call leaves inside a private bundle, and the far end counts it as
    // one.
    net.connect_privately(&mut nodes, 0, 1, 1, 1);
    hand_over(&mut net, &mut nodes, NOW, count);
    assert_eq!(
        signed_records(&nodes[1]),
        0,
        "none of them as its sender signed it"
    );
}

/// Give a node `count` private bundles to carry for one recipient.
fn carry_for(node: &mut Node, recipient: &Identity, count: usize) -> Vec<BundleId> {
    let mut ids = Vec::new();
    for _ in 0..count {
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
            &recipient.address(),
            &recipient.derive_prekey_epoch(0).public,
            &wrapped,
            Some(mailbox_of(&recipient.address())),
            BundleOpts {
                created_at: private_created_at(node.now_ms),
                ..Default::default()
            },
        )
        .unwrap();
        ids.push(bundle.id());
        assert_eq!(node.ingest(bundle), IngestOutcome::Held);
    }
    ids
}

/// The mailbox a gradient for `address` is laid by, and its private bundles travel under.
fn mailbox_of(address: &PubKeyBytes) -> crypto::MailboxRoute {
    crypto::mailbox_route(&crypto::mailbox_tag(address, MAILBOX_EPOCH))
}

/// How many of `records` travel under `mailbox`.
fn under(records: &[Bundle], mailbox: crypto::MailboxRoute) -> usize {
    records
        .iter()
        .filter(|b| b.inner.private.as_ref().and_then(|p| p.mailbox) == Some(mailbox))
        .count()
}

#[test]
fn what_a_gradient_steers_leaves_room_for_the_others_while_they_wait() {
    let mut now = NOW;
    let mut nodes = two_roomy_nodes(now);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    // Somebody behind the far end is waiting for mail, and more of it comes in than a window
    // takes. So does mail for people nobody here knows the way to.
    let waiting = Identity::generate();
    let mailbox = mailbox_of(&waiting.address());
    nodes[0].on_recv_beacon(1, mailbox, 0);
    carry_for(&mut nodes[0], &waiting, 300);
    carry(&mut nodes[0], 300);
    net.pump(&mut nodes);
    let first = paced_records(&nodes[1]);
    assert_eq!(under(&first, mailbox), PACE, "it came first and took all");
    assert_eq!(first.len(), PACE);
    second(&mut net, &mut nodes, &mut now);
    let next = &paced_records(&nodes[1])[first.len()..];
    assert_eq!(under(next, mailbox), SHARE);
    assert_eq!(next.len(), PACE, "the rest of the window is the others'");
}

#[test]
fn a_backlog_has_what_the_steered_leave_of_a_window() {
    let mut now = NOW;
    let mut nodes = two_roomy_nodes(now);
    // Both were held before the link came up: mail for somebody behind the far end, and mail
    // for people nobody here knows the way to.
    let waiting = Identity::generate();
    let mailbox = mailbox_of(&waiting.address());
    carry_for(&mut nodes[0], &waiting, 300);
    carry(&mut nodes[0], 300);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    nodes[0].on_recv_beacon(1, mailbox, 0);
    net.pump(&mut nodes);
    let first = paced_records(&nodes[1]).len();
    assert_eq!(first, PACE);
    assert!(owed(&nodes[0]).fresh.is_empty());
    second(&mut net, &mut nodes, &mut now);
    let next = &paced_records(&nodes[1])[first..];
    assert_eq!(under(next, mailbox), SHARE);
    assert_eq!(next.len(), PACE, "the rest of the window is the backlog's");
}

#[test]
fn mail_for_somebody_who_turns_up_after_the_link_still_goes_in_its_window() {
    let mut nodes = two_roomy_nodes(NOW);
    let waiting = Identity::generate();
    let mail = carry_for(&mut nodes[0], &waiting, 10);
    carry(&mut nodes[0], 600);
    let mut net = Fabric::new();
    // The link comes up before anybody has said who is behind it, and the backlog takes its share.
    net.connect(&mut nodes, 0, 1, 1, 1);
    nodes[0].on_recv_beacon(1, mailbox_of(&waiting.address()), 0);
    net.pump(&mut nodes);
    assert!(mail.iter().all(|id| nodes[1].store.contains(id)));
    assert!(paced_records(&nodes[1]).len() <= PACE);
}

#[test]
fn what_a_gradient_no_longer_steers_is_backlog_again() {
    let mut now = NOW;
    let mut nodes = two_roomy_nodes(now);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    let waiting = Identity::generate();
    nodes[0].on_recv_beacon(1, mailbox_of(&waiting.address()), 0);
    carry_for(&mut nodes[0], &waiting, 300);
    net.pump(&mut nodes);
    assert_eq!(owed(&nodes[0]).steered.len(), 300 - PACE);
    // Its lease runs out, or the link that laid it goes down.
    nodes[0].recv_gradient.clear();
    let read = paced_records(&nodes[1]).len();
    second(&mut net, &mut nodes, &mut now);
    assert_eq!(paced_records(&nodes[1]).len() - read, SHARE);
    assert!(owed(&nodes[0]).steered.is_empty());
}

#[test]
fn a_call_that_leaves_wrapped_waits_with_what_is_steered_to_its_callee() {
    let mut nodes = two_roomy_nodes(NOW);
    let callee = Identity::generate().address();
    assert!(nodes[0].note_private_peer(callee));
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    // The far end has said that the callee's mailbox is reached through it.
    nodes[0].on_recv_beacon(1, mailbox_of(&callee), 0);
    carry(&mut nodes[0], PACE);
    nodes[0]
        .send_service_request(callee, "example".into(), "get".into(), vec![])
        .unwrap();
    let owed = owed(&nodes[0]);
    assert_eq!(
        owed.steered.len(),
        1,
        "by the mailbox its wrapper will show"
    );
    assert!(owed.fresh.is_empty());
}

#[test]
fn a_call_put_off_when_it_was_due_a_wrapper_leaves_wrapped_all_the_same() {
    const DAY: u64 = 86_400_000;
    let mut nodes = two_roomy_nodes(NOW);
    let callee_node = Node::new(Identity::generate());
    nodes[0].hear_kem_of(&callee_node);
    let callee = callee_node.address();
    // We last heard that the callee is reached privately a day ago, all but half a second.
    assert!(nodes[0].note_private_peer(callee));
    let mut now = NOW + DAY - 500;
    for node in &mut nodes {
        node.tick(now);
    }
    let mut net = Fabric::new();
    // An ordinary link, to a node that is not the callee.
    net.connect(&mut nodes, 0, 1, 1, 1);
    // The window is full when the call is made.
    carry(&mut nodes[0], PACE);
    assert!(nodes[0].is_private_peer(&callee));
    nodes[0]
        .send_service_request(callee, "example".into(), "get".into(), vec![])
        .unwrap();
    net.pump(&mut nodes);
    assert_eq!(paced_records(&nodes[1]).len(), PACE);
    // By the time it reopens, the day is over.
    second(&mut net, &mut nodes, &mut now);
    assert!(!nodes[0].is_private_peer(&callee));
    assert_eq!(paced_records(&nodes[1]).len(), PACE + 1, "it has left");
    assert_eq!(signed_records(&nodes[1]), 0, "and not as we signed it");
    // The promise lasts as long as we hold the call, and no longer.
    let call: Vec<BundleId> = owed(&nodes[0]).wrapped.iter().copied().collect();
    assert_eq!(call.len(), 1);
    nodes[0].store.remove(&call[0]);
    carry(&mut nodes[0], PACE);
    assert_eq!(owed(&nodes[0]).fresh.len(), 1);
    net.pump(&mut nodes);
    second(&mut net, &mut nodes, &mut now);
    assert!(!owed(&nodes[0]).waiting());
    assert!(owed(&nodes[0]).wrapped.is_empty());
}

#[test]
fn a_bundle_that_can_go_no_further_is_not_kept_for_a_link() {
    let mut nodes = two_roomy_nodes(NOW);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    carry(&mut nodes[0], PACE);
    // The window is full when a bundle on its last hop comes in.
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
        Some(mailbox_of(&away.address())),
        BundleOpts {
            created_at: private_created_at(nodes[0].now_ms),
            hop_limit: 0,
            ..Default::default()
        },
    )
    .unwrap();
    let id = bundle.id();
    nodes[0].ingest(bundle);
    assert!(
        !nodes[0].store.contains(&id),
        "dropped as it always was, with no place in the window asked for"
    );
    assert!(!owed(&nodes[0]).waiting());
}

#[test]
fn a_message_whose_life_has_ended_is_not_sent_once_more() {
    let mut w = acquainted();
    // Alice's link is full for this window when she sends, so the message waits its turn.
    carry(&mut w.nodes[ALICE], PACE);
    w.send(ALICE, BOB, b"late");
    let read = paced_records(&w.nodes[RELAY]).len();
    // Its life ends before the window reopens.
    assert!(!w.nodes[ALICE].pending.is_empty());
    for pending in w.nodes[ALICE].pending.values_mut() {
        pending.lifetime_ms = 0;
    }
    w.pass(2);
    assert_eq!(paced_records(&w.nodes[RELAY]).len(), read);
    assert!(w.read(BOB).is_empty());
}

#[test]
fn a_tick_looks_at_only_so_many_bundles_that_no_longer_need_sending() {
    let mut now = NOW;
    let mut nodes = two_roomy_nodes(now);
    carry(&mut nodes[0], BACKLOG);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    assert_eq!(owed(&nodes[0]).rest.len(), BACKLOG - SHARE);
    // All of them are delivered, or their lives end, before the window reopens.
    for id in nodes[0].store.have().ids {
        nodes[0].store.remove(&id);
    }
    second(&mut net, &mut nodes, &mut now);
    assert_eq!(
        owed(&nodes[0]).rest.len(),
        BACKLOG - SHARE - MAX_OWED_LOOKS_PER_TICK
    );
}

#[test]
fn a_clock_set_back_does_not_hold_a_links_window_shut() {
    let mut nodes = two_roomy_nodes(NOW);
    let mut net = Fabric::new();
    net.connect(&mut nodes, 0, 1, 1, 1);
    carry(&mut nodes[0], 2 * PACE);
    net.pump(&mut nodes);
    assert_eq!(paced_records(&nodes[1]).len(), PACE);
    // The host's clock is put back an hour.
    for node in &mut nodes {
        node.tick(NOW - 3_600_000);
    }
    net.pump(&mut nodes);
    assert_eq!(paced_records(&nodes[1]).len(), 2 * PACE);
}

#[test]
fn a_clock_set_back_does_not_shut_out_what_a_link_brings() {
    let mut node = Node::new(Identity::generate());
    node.tick(NOW);
    let taken = (0..2 * MAX_PRIV_BUNDLES_PER_WINDOW)
        .filter(|_| node.allow_private_ingest(1))
        .count();
    assert_eq!(taken, MAX_PRIV_BUNDLES_PER_WINDOW as usize);
    node.tick(NOW - 3_600_000);
    assert!(
        node.allow_private_ingest(1),
        "a new window, and not the full one for another hour"
    );
}
