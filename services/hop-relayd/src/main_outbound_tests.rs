//! The driver's outbound backlog. A link is owed more frames than its hand-off queue takes as soon
//! as the relay holds more than a handful of bundles, so a full queue must keep the link.
use super::*;

fn link(capacity: usize) -> (SyncSender<Vec<u8>>, Receiver<Vec<u8>>) {
    mpsc::sync_channel(capacity)
}

fn frame(index: usize, len: usize) -> Vec<u8> {
    let mut bytes = vec![0u8; len.max(8)];
    bytes[..8].copy_from_slice(&(index as u64).to_be_bytes());
    bytes
}

fn index_of(frame: &[u8]) -> usize {
    u64::from_be_bytes(frame[..8].try_into().unwrap()) as usize
}

/// Offer `count` frames of `len` bytes to `link`, numbered from `first`. Returns the links dropped.
fn offer_frames(
    backlog: &mut OutboundBacklog,
    link: u64,
    out: &SyncSender<Vec<u8>>,
    first: usize,
    count: usize,
    len: usize,
    now: Instant,
) -> Vec<u64> {
    let mut dropped = Vec::new();
    for index in first..first + count {
        backlog.offer(link, frame(index, len), out, now, &mut dropped);
    }
    dropped
}

#[test]
fn a_burst_larger_than_the_queue_arrives_in_order_and_keeps_the_link() {
    let (tx, rx) = link(MAX_OUTBOUND_FRAMES_PER_LINK);
    let writers = HashMap::from([(7u64, tx.clone())]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    let total = MAX_OUTBOUND_FRAMES_PER_LINK * 3 + 5;
    assert!(offer_frames(&mut backlog, 7, &tx, 0, total, 64, now).is_empty());
    assert_eq!(
        backlog.bytes,
        (total - MAX_OUTBOUND_FRAMES_PER_LINK) * 64,
        "the queue took its share at once and the rest waits"
    );
    let mut seen = Vec::new();
    let mut flushes = 0;
    loop {
        let before = seen.len();
        while let Ok(bytes) = rx.try_recv() {
            seen.push(index_of(&bytes));
        }
        assert!(seen.len() > before, "every round hands frames over");
        assert!(seen.len() - before <= MAX_OUTBOUND_FRAMES_PER_LINK);
        if seen.len() == total {
            break;
        }
        assert!(
            backlog.flush(&writers, now).is_empty(),
            "a link whose writer drains is never dropped"
        );
        flushes += 1;
    }
    assert_eq!(seen, (0..total).collect::<Vec<_>>());
    assert_eq!(flushes, 3);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn frames_offered_while_others_wait_go_behind_them() {
    let (tx, rx) = link(1);
    let writers = HashMap::from([(7u64, tx.clone())]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    // Frame 0 takes the queue, 1 and 2 wait.
    assert!(offer_frames(&mut backlog, 7, &tx, 0, 3, 8, now).is_empty());
    assert_eq!(index_of(&rx.try_recv().unwrap()), 0);
    // The queue has room again, but frame 3 must not overtake 1 and 2.
    assert!(offer_frames(&mut backlog, 7, &tx, 3, 1, 8, now).is_empty());
    assert!(rx.try_recv().is_err());
    let mut seen = Vec::new();
    for _ in 0..3 {
        assert!(backlog.flush(&writers, now).is_empty());
        seen.push(index_of(&rx.try_recv().unwrap()));
    }
    assert_eq!(seen, vec![1, 2, 3]);
    assert!(backlog.is_empty());
}

#[test]
fn a_frame_that_takes_a_link_past_its_budget_drops_it_before_it_is_kept() {
    let (tx, _rx) = link(1);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    // The first frame fills the queue of one. Nothing drains after it.
    assert!(offer_frames(&mut backlog, 7, &tx, 0, 1, 8, now).is_empty());
    let full = MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK / MAX_FRAME_BYTES;
    assert!(
        offer_frames(&mut backlog, 7, &tx, 1, full, MAX_FRAME_BYTES, now).is_empty(),
        "exactly the budget is kept"
    );
    assert_eq!(backlog.bytes, MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK);
    assert_eq!(offer_frames(&mut backlog, 7, &tx, 99, 1, 8, now), vec![7]);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn a_link_that_takes_no_frame_for_the_stall_limit_is_dropped() {
    let (tx, rx) = link(1);
    let writers = HashMap::from([(7u64, tx.clone())]);
    let mut backlog = OutboundBacklog::default();
    let start = Instant::now();
    assert!(offer_frames(&mut backlog, 7, &tx, 0, 3, 8, start).is_empty());
    assert!(backlog.flush(&writers, start).is_empty());
    let almost = start + OUTBOUND_STALL_LIMIT - Duration::from_millis(1);
    assert!(
        backlog.flush(&writers, almost).is_empty(),
        "inside the limit"
    );
    // The writer takes a frame, so the next one moves and the clock starts again.
    assert_eq!(index_of(&rx.try_recv().unwrap()), 0);
    assert!(backlog.flush(&writers, almost).is_empty());
    assert!(
        backlog
            .flush(&writers, start + OUTBOUND_STALL_LIMIT)
            .is_empty(),
        "progress restarted the clock"
    );
    assert_eq!(
        backlog.flush(&writers, almost + OUTBOUND_STALL_LIMIT),
        vec![7]
    );
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn a_link_whose_writer_thread_is_gone_is_dropped() {
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    // Gone before anything waits: the offer itself reports it.
    let (tx, rx) = link(MAX_OUTBOUND_FRAMES_PER_LINK);
    drop(rx);
    assert_eq!(offer_frames(&mut backlog, 7, &tx, 0, 1, 8, now), vec![7]);
    assert!(backlog.is_empty());
    // Gone while frames wait: the next hand-over reports it and forgets them.
    let (tx, rx) = link(1);
    let writers = HashMap::from([(8u64, tx.clone())]);
    assert!(offer_frames(&mut backlog, 8, &tx, 0, 3, 8, now).is_empty());
    drop(rx);
    assert_eq!(backlog.flush(&writers, now), vec![8]);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

struct FullRelay {
    backlog: OutboundBacklog,
    writers: HashMap<u64, SyncSender<Vec<u8>>>,
    _receivers: Vec<Receiver<Vec<u8>>>,
    now: Instant,
}

/// Ten links whose queues never drain: nine wait with one frame less than a link's budget, and the
/// small link 9 waits with one frame, which puts the relay exactly at its budget.
fn relay_at_its_budget() -> FullRelay {
    let now = Instant::now();
    let mut backlog = OutboundBacklog::default();
    let mut writers = HashMap::new();
    let mut receivers = Vec::new();
    let almost_full = MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK / MAX_FRAME_BYTES - 1;
    for id in 0..10u64 {
        let (tx, rx) = link(1);
        tx.try_send(Vec::new()).unwrap();
        let frames = if id == 9 { 1 } else { almost_full };
        assert!(offer_frames(&mut backlog, id, &tx, 0, frames, MAX_FRAME_BYTES, now).is_empty());
        writers.insert(id, tx);
        receivers.push(rx);
    }
    assert_eq!(backlog.bytes, MAX_OUTBOUND_BACKLOG_BYTES);
    FullRelay {
        backlog,
        writers,
        _receivers: receivers,
        now,
    }
}

#[test]
fn the_relay_wide_budget_drops_the_largest_backlog_to_make_room() {
    let FullRelay {
        mut backlog,
        writers,
        now,
        _receivers,
    } = relay_at_its_budget();
    // One more frame for the small link: the largest backlog goes (the highest id among equals) and
    // the small link keeps its frames.
    let dropped = offer_frames(&mut backlog, 9, &writers[&9], 1, 1, MAX_FRAME_BYTES, now);
    assert_eq!(dropped, vec![8]);
    assert!(backlog.links.contains_key(&9));
    assert_eq!(backlog.links[&9].bytes, 2 * MAX_FRAME_BYTES);
    assert_eq!(backlog.links.len(), 9);
    assert!(backlog.bytes <= MAX_OUTBOUND_BACKLOG_BYTES);
}

#[test]
fn the_relay_wide_budget_drops_the_offering_link_when_it_is_the_largest() {
    let FullRelay {
        mut backlog,
        writers,
        now,
        _receivers,
    } = relay_at_its_budget();
    // Link 8 is the largest and still inside its own budget. Its next frame is not kept.
    let before = backlog.bytes;
    let was = backlog.links[&8].bytes;
    let dropped = offer_frames(&mut backlog, 8, &writers[&8], 99, 1, MAX_FRAME_BYTES, now);
    assert_eq!(dropped, vec![8]);
    assert!(!backlog.links.contains_key(&8));
    assert_eq!(backlog.bytes, before - was);
}

#[test]
fn a_link_that_went_down_takes_its_backlog_with_it() {
    let (tx, _rx) = link(1);
    let mut writers = HashMap::from([(7u64, tx.clone())]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    assert!(offer_frames(&mut backlog, 7, &tx, 0, 4, 8, now).is_empty());
    assert!(!backlog.is_empty());
    writers.remove(&7);
    backlog.keep_only(&writers);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn pump_outgoing_keeps_a_link_whose_queue_is_full() {
    // An Initiator link owes a Noise handshake frame on connect, and its queue has no room.
    let mut node = Node::with_store(Identity::generate(), MemoryStore::new());
    let (tx, rx) = link(1);
    tx.try_send(vec![0xAA]).unwrap();
    let mut writers = HashMap::from([(1u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    node.handle(BearerEvent::Connected(1, Role::Initiator));
    node.tick(now_ms());
    assert!(
        !pump_outgoing(&mut node, &mut writers, &mut backlog),
        "a full queue no longer drops the link"
    );
    assert!(writers.contains_key(&1));
    assert!(!backlog.is_empty(), "the handshake frame waits");
    assert_eq!(rx.try_recv().unwrap(), vec![0xAA]);
    let mut delivered = 0;
    for _ in 0..16 {
        assert!(!pump_outgoing(&mut node, &mut writers, &mut backlog));
        while rx.try_recv().is_ok() {
            delivered += 1;
        }
        if backlog.is_empty() {
            break;
        }
    }
    assert!(
        delivered >= 1,
        "the handshake frame follows once the queue has room"
    );
    assert!(backlog.is_empty());
    assert!(writers.contains_key(&1));
}

#[test]
fn pump_outgoing_reports_and_removes_a_link_it_drops() {
    let mut node = Node::with_store(Identity::generate(), MemoryStore::new());
    let (tx, rx) = link(1);
    drop(rx);
    let mut writers = HashMap::from([(2u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    node.handle(BearerEvent::Connected(2, Role::Initiator));
    node.tick(now_ms());
    assert!(pump_outgoing(&mut node, &mut writers, &mut backlog));
    assert!(!writers.contains_key(&2));
    assert!(backlog.is_empty());
}

#[test]
fn the_driver_waits_no_longer_than_the_retry_interval_while_frames_wait() {
    let now = Instant::now();
    let second = Duration::from_secs(1);
    assert_eq!(driver_wait(now + second, now, false), second);
    assert_eq!(
        driver_wait(now + second, now, true),
        OUTBOUND_RETRY_INTERVAL
    );
    let soon = OUTBOUND_RETRY_INTERVAL / 2;
    assert_eq!(driver_wait(now + soon, now, true), soon);
    assert_eq!(driver_wait(now, now + second, true), Duration::ZERO);
    assert_eq!(driver_wait(now, now + second, false), Duration::ZERO);
}

#[test]
fn a_driver_step_hands_a_waiting_frame_over() {
    let _lock = lock_driver_statics();
    let mut node = Node::with_store(Identity::generate(), MemoryStore::new());
    let (tx, rx) = event_channel();
    let (out, out_rx) = link(1);
    out.try_send(vec![0xAA]).unwrap();
    let mut writers = HashMap::from([(1u64, out.clone())]);
    let mut previous = std::collections::HashSet::new();
    let mut schedule = DriverSchedule {
        last_stats_ms: now_ms(),
        next_tick: Instant::now() + Duration::from_millis(200),
        next_durability_probe: Instant::now() + DURABILITY_PROBE_INTERVAL,
        outbound: OutboundBacklog::default(),
    };
    let mut dropped = Vec::new();
    schedule
        .outbound
        .offer(1, vec![0xBB], &out, Instant::now(), &mut dropped);
    assert!(dropped.is_empty());
    assert!(!schedule.outbound.is_empty());
    assert_eq!(out_rx.try_recv().unwrap(), vec![0xAA]);
    assert!(driver_step(
        &mut node,
        &mut writers,
        &tx,
        &rx,
        &mut previous,
        &mut schedule,
    ));
    assert_eq!(out_rx.try_recv().unwrap(), vec![0xBB]);
    assert!(schedule.outbound.is_empty());
    assert!(writers.contains_key(&1));
}
