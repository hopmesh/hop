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

#[test]
fn a_burst_larger_than_the_queue_arrives_in_order_and_keeps_the_link() {
    let (tx, rx) = link(MAX_OUTBOUND_FRAMES_PER_LINK);
    let writers = HashMap::from([(7u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    let total = MAX_OUTBOUND_FRAMES_PER_LINK * 3 + 5;
    for index in 0..total {
        backlog.push(7, frame(index, 64), now);
    }
    let mut seen = Vec::new();
    let mut rounds = 0;
    while seen.len() < total {
        assert!(
            backlog.flush(&writers, now).is_empty(),
            "a link whose writer drains is never dropped"
        );
        let before = seen.len();
        while let Ok(bytes) = rx.try_recv() {
            seen.push(index_of(&bytes));
        }
        assert!(seen.len() > before, "every round hands frames over");
        assert!(seen.len() - before <= MAX_OUTBOUND_FRAMES_PER_LINK);
        rounds += 1;
    }
    assert_eq!(seen, (0..total).collect::<Vec<_>>());
    assert_eq!(rounds, 4);
    assert!(backlog.flush(&writers, now).is_empty());
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn a_link_over_its_byte_budget_is_dropped() {
    let (tx, _rx) = link(1);
    let writers = HashMap::from([(7u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    // The first frame fills the queue of one. Nothing drains after it.
    backlog.push(7, frame(0, 8), now);
    for index in 0..MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK / MAX_FRAME_BYTES {
        backlog.push(7, frame(index + 1, MAX_FRAME_BYTES), now);
    }
    assert!(
        backlog.flush(&writers, now).is_empty(),
        "exactly the budget is kept"
    );
    assert_eq!(backlog.bytes, MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK);
    backlog.push(7, frame(99, 8), now);
    assert_eq!(backlog.flush(&writers, now), vec![7]);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn a_link_that_takes_no_frame_for_the_stall_limit_is_dropped() {
    let (tx, rx) = link(1);
    let writers = HashMap::from([(7u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    let start = Instant::now();
    for index in 0..3 {
        backlog.push(7, frame(index, 8), start);
    }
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
    let (tx, rx) = link(MAX_OUTBOUND_FRAMES_PER_LINK);
    drop(rx);
    let writers = HashMap::from([(7u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    backlog.push(7, frame(0, 8), now);
    assert_eq!(backlog.flush(&writers, now), vec![7]);
    assert!(backlog.is_empty());
    assert_eq!(backlog.bytes, 0);
}

#[test]
fn the_relay_wide_budget_drops_the_largest_backlog_first() {
    // Ten links, none over its own budget: nine hold one frame less than the budget, link 3 holds
    // all of it. Together they are over the relay's budget by less than link 3 alone.
    let full = MAX_OUTBOUND_BACKLOG_BYTES_PER_LINK / MAX_FRAME_BYTES;
    let links = 10u64;
    let mut writers = HashMap::new();
    let mut receivers = Vec::new();
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    for id in 0..links {
        let (tx, rx) = link(1);
        tx.try_send(Vec::new()).unwrap();
        writers.insert(id, tx);
        receivers.push(rx);
        let frames = if id == 3 { full } else { full - 1 };
        for index in 0..frames {
            backlog.push(id, frame(index, MAX_FRAME_BYTES), now);
        }
    }
    let held = (9 * (full - 1) + full) * MAX_FRAME_BYTES;
    assert!(held > MAX_OUTBOUND_BACKLOG_BYTES);
    assert!(held - full * MAX_FRAME_BYTES <= MAX_OUTBOUND_BACKLOG_BYTES);
    assert_eq!(backlog.flush(&writers, now), vec![3]);
    assert_eq!(backlog.bytes, held - full * MAX_FRAME_BYTES);
    assert_eq!(backlog.links.len(), 9);
}

#[test]
fn a_link_that_went_down_takes_its_backlog_with_it() {
    let (tx, _rx) = link(1);
    let mut writers = HashMap::from([(7u64, tx)]);
    let mut backlog = OutboundBacklog::default();
    let now = Instant::now();
    for index in 0..4 {
        backlog.push(7, frame(index, 8), now);
    }
    assert!(backlog.flush(&writers, now).is_empty());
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
    pump_outgoing(&mut node, &mut writers, &mut backlog);
    assert!(
        writers.contains_key(&1),
        "a full queue no longer drops the link"
    );
    assert!(!backlog.is_empty(), "the handshake frame waits");
    assert_eq!(rx.try_recv().unwrap(), vec![0xAA]);
    let mut delivered = 0;
    for _ in 0..16 {
        pump_outgoing(&mut node, &mut writers, &mut backlog);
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
fn the_driver_comes_back_early_while_frames_wait() {
    let _lock = lock_driver_statics();
    let mut node = Node::with_store(Identity::generate(), MemoryStore::new());
    let (tx, rx) = event_channel();
    let (out, out_rx) = link(1);
    out.try_send(vec![0xAA]).unwrap();
    let mut writers = HashMap::from([(1u64, out)]);
    let mut previous = std::collections::HashSet::new();
    let mut schedule = DriverSchedule {
        last_stats_ms: now_ms(),
        next_tick: Instant::now() + Duration::from_secs(60),
        next_durability_probe: Instant::now() + DURABILITY_PROBE_INTERVAL,
        outbound: OutboundBacklog::default(),
    };
    schedule.outbound.push(1, vec![0xBB], Instant::now());
    let started = Instant::now();
    assert!(driver_step(
        &mut node,
        &mut writers,
        &tx,
        &rx,
        &mut previous,
        &mut schedule,
    ));
    assert!(
        started.elapsed() < Duration::from_secs(10),
        "the step waited for the tick, a minute away, with a frame pending"
    );
    assert!(writers.contains_key(&1));
    assert_eq!(out_rx.try_recv().unwrap(), vec![0xAA]);
    assert!(driver_step(
        &mut node,
        &mut writers,
        &tx,
        &rx,
        &mut previous,
        &mut schedule,
    ));
    assert_eq!(
        out_rx.try_recv().unwrap(),
        vec![0xBB],
        "the waiting frame is handed over on the next step"
    );
    assert!(schedule.outbound.is_empty());
}
