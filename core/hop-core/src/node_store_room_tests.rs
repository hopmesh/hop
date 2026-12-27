use super::*;
use crate::access::{KeyServer, KeyedAccess};
use crate::store::{HaveSet, Shortfall};
use crate::wire_stamp::CARRIAGE_EPOCH_MS;

/// A memory store with the two limits the Firestore store has: a number of bundles and a total
/// of encoded bytes. Like that store, it refuses a newcomer that does not fit and says only
/// `false`, and in a trade it takes the newcomer first and lets the victims go after.
/// `reports` switches off what it tells the node about its room, which is the store as it was
/// before the node could ask.
struct CappedStore {
    inner: MemoryStore,
    max_bundles: usize,
    max_bytes: usize,
    reports: bool,
    /// What lies behind the store refuses every trade.
    refuses_trades: bool,
    /// What lies behind the store fails every removal: the bundle stays held.
    stuck: bool,
    /// Trades asked for, and removals done one at a time.
    trades: usize,
    removals: usize,
}

fn encoded_len(bundle: &Bundle) -> usize {
    bundle.to_bytes().map_or(0, |data| data.len())
}

fn bytes_in(store: &MemoryStore) -> usize {
    store
        .have()
        .ids
        .iter()
        .filter_map(|id| store.get(id))
        .map(|bundle| encoded_len(&bundle))
        .sum()
}

impl CappedStore {
    fn new(max_bundles: usize, max_bytes: usize) -> Self {
        Self {
            inner: MemoryStore::new(),
            max_bundles,
            max_bytes,
            reports: true,
            refuses_trades: false,
            stuck: false,
            trades: 0,
            removals: 0,
        }
    }

    fn held_bytes(&self) -> usize {
        bytes_in(&self.inner)
    }

    /// What `bundle` lacks in a store that holds what `held` holds.
    fn lacks_in(&self, held: &MemoryStore, bundle: &Bundle) -> Shortfall {
        Shortfall {
            bundles: (held.held_count() + 1).saturating_sub(self.max_bundles),
            bytes: (bytes_in(held) + encoded_len(bundle)).saturating_sub(self.max_bytes),
        }
    }

    fn lacks(&self, bundle: &Bundle) -> Shortfall {
        self.lacks_in(&self.inner, bundle)
    }
}

impl Store for CappedStore {
    fn put(&mut self, bundle: Bundle, now_ms: u64) -> bool {
        self.lacks(&bundle).is_none() && self.inner.put(bundle, now_ms)
    }
    fn rehydrate(&mut self, bundle: Bundle, now_ms: u64) -> bool {
        self.lacks(&bundle).is_none() && self.inner.rehydrate(bundle, now_ms)
    }
    fn shortfall(&self, bundle: &Bundle) -> Shortfall {
        if self.reports {
            self.lacks(bundle)
        } else {
            Shortfall::default()
        }
    }
    fn held_len(&self, id: &BundleId) -> Option<usize> {
        self.inner.get(id)?.to_bytes().ok().map(|data| data.len())
    }
    fn displace(
        &mut self,
        victims: &[BundleId],
        bundle: Bundle,
        now_ms: u64,
        rehold: bool,
    ) -> bool {
        self.trades += 1;
        if self.refuses_trades {
            return false;
        }
        let mut after = self.inner.clone();
        for victim in victims {
            after.remove(victim);
        }
        if !self.lacks_in(&after, &bundle).is_none() {
            return false;
        }
        let held = if rehold {
            self.inner.rehydrate(bundle, now_ms)
        } else {
            self.inner.put(bundle, now_ms)
        };
        if held && !self.stuck {
            for victim in victims {
                self.inner.remove(victim);
            }
        }
        held
    }
    fn get(&self, id: &BundleId) -> Option<Bundle> {
        self.inner.get(id)
    }
    fn remove(&mut self, id: &BundleId) -> Option<Bundle> {
        if self.stuck {
            return None;
        }
        self.removals += 1;
        self.inner.remove(id)
    }
    fn seen(&self, id: &BundleId) -> bool {
        self.inner.seen(id)
    }
    fn contains(&self, id: &BundleId) -> bool {
        self.inner.contains(id)
    }
    fn have(&self) -> HaveSet {
        self.inner.have()
    }
    fn prune(&mut self, now_ms: u64) {
        self.inner.prune(now_ms)
    }
    fn put_kv(&mut self, key: &str, value: Vec<u8>) {
        self.inner.put_kv(key, value)
    }
    fn get_kv(&self, key: &str) -> Option<Vec<u8>> {
        self.inner.get_kv(key)
    }
    fn remove_kv(&mut self, key: &str) {
        self.inner.remove_kv(key)
    }
    fn list_kv(&self, prefix: &str) -> Vec<(String, Vec<u8>)> {
        self.inner.list_kv(prefix)
    }
    fn apply_kv_batch(&mut self, mutations: &[KvMutation]) -> std::result::Result<(), String> {
        self.inner.apply_kv_batch(mutations)
    }
    fn put_kv_if_absent_critical(
        &mut self,
        key: &str,
        value: Vec<u8>,
    ) -> std::result::Result<bool, String> {
        self.inner.put_kv_if_absent_critical(key, value)
    }
}

/// One sender's bundle number `i` to somebody else, carrying `size` bytes.
fn foreign(sender: &Identity, i: usize, size: usize, opts: BundleOpts) -> Bundle {
    let recipient = Identity::generate();
    let mut args = vec![0u8; size.max(8)];
    args[..8].copy_from_slice(&(i as u64).to_le_bytes());
    Bundle::create(
        sender,
        Destination::Device(recipient.address()),
        &recipient.address(),
        &Payload::ServiceRequest {
            service: "room".into(),
            method: "send".into(),
            args,
        },
        opts,
    )
    .unwrap()
}

/// Hand `node` `count` bundles of `sender`, which it takes.
fn carry(
    node: &mut Node<CappedStore>,
    sender: &Identity,
    count: usize,
    size: usize,
) -> Vec<BundleId> {
    (0..count)
        .map(|i| {
            let bundle = foreign(sender, i, size, BundleOpts::default());
            let id = bundle.id();
            assert_eq!(node.ingest(bundle), IngestOutcome::Held);
            id
        })
        .collect()
}

/// A relay with a window of `window` over `store`.
fn relay(store: CappedStore, window: usize) -> Node<CappedStore> {
    let mut node = Node::with_store(Identity::generate(), store);
    node.set_max_relayed(window);
    node
}

/// A relay with a large window over `store`, carrying `count` bundles of one sender.
fn relay_carrying(
    store: CappedStore,
    count: usize,
    size: usize,
) -> (Node<CappedStore>, Vec<BundleId>) {
    let mut node = relay(store, 8192);
    let ids = carry(&mut node, &Identity::generate(), count, size);
    (node, ids)
}

fn held(node: &Node<CappedStore>, ids: &[BundleId]) -> usize {
    ids.iter().filter(|id| node.store.contains(id)).count()
}

/// A relay carrying `count` bundles of one size, in a store whose byte limit leaves a newcomer
/// `short(that size)` bytes short; and that newcomer.
fn relay_short_of_bytes(
    count: usize,
    short: impl Fn(usize) -> usize,
) -> (Node<CappedStore>, Vec<BundleId>, Bundle) {
    let (mut node, ids) = relay_carrying(CappedStore::new(usize::MAX, usize::MAX), count, 200);
    let one = node.store.held_len(&ids[0]).unwrap();
    assert!(ids.iter().all(|id| node.store.held_len(id) == Some(one)));
    let newcomer = foreign(&Identity::generate(), 0, 200, BundleOpts::default());
    let len = newcomer.to_bytes().unwrap().len();
    node.store.max_bytes = node.store.held_bytes() + len - short(one);
    assert_eq!(node.store.shortfall(&newcomer).bytes, short(one));
    (node, ids, newcomer)
}

/// The defect: the store is full by its own count, the window is far from full, and the node
/// has no way to learn why `put` said no. Every newcomer is refused.
#[test]
fn a_store_that_does_not_report_its_room_refuses_every_newcomer_when_full() {
    let mut store = CappedStore::new(10, usize::MAX);
    store.reports = false;
    let (mut node, ids) = relay_carrying(store, 10, 64);
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(newcomer), IngestOutcome::Rejected);
    assert_eq!(held(&node, &ids), 10);
}

#[test]
fn a_store_full_by_count_takes_a_newcomer_and_gives_up_the_oldest() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert!(!node.store.contains(&ids[0]));
    assert_eq!(held(&node, &ids[1..]), 9);
    assert_eq!(node.store.have().ids.len(), 10);
    assert_eq!(node.relay_order.len(), 10);
    assert!(!node.relay_order.contains(&ids[0]));
}

/// The same from a peer's link as from our own durable storage.
#[test]
fn a_newcomer_from_a_link_gets_room_too() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    let id = newcomer.id();
    assert!(node.process_bundle(7, newcomer));
    assert!(node.store.contains(&id));
    assert_eq!(held(&node, &ids), 9);
    assert_eq!(node.store.have().ids.len(), 10);
}

/// Under the window a newcomer that is worth less than everything we carry is the one evicted.
/// A full store must not turn that round.
#[test]
fn a_newcomer_of_lower_utility_displaces_nothing_we_have_not_yet_relayed() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let order = node.relay_order.clone();
    let low = BundleOpts {
        priority: 0,
        ..BundleOpts::default()
    };
    let newcomer = foreign(&Identity::generate(), 0, 64, low);
    assert_eq!(node.ingest(newcomer), IngestOutcome::Rejected);
    assert_eq!(held(&node, &ids), 10);
    assert_eq!(node.relay_order, order);
}

/// A bundle we have relayed and held past the grace is the preferred victim under the window,
/// whatever the newcomer is worth. The same here.
#[test]
fn a_bundle_already_relayed_gives_way_to_any_newcomer() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    node.relay_fwd.insert(ids[3], 0);
    node.now_ms = EVICT_GRACE_MS;
    let low = BundleOpts {
        priority: 0,
        ..BundleOpts::default()
    };
    let newcomer = foreign(&Identity::generate(), 0, 64, low);
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert!(!node.store.contains(&ids[3]));
    assert_eq!(held(&node, &ids), 9);
}

#[test]
fn a_store_full_by_bytes_takes_a_newcomer_that_a_few_bundles_make_room_for() {
    // One byte more than two of the bundles we carry, so three have to go.
    let (mut node, ids, newcomer) = relay_short_of_bytes(10, |one| 2 * one + 1);
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    // The oldest go, and no more of them than the newcomer needs.
    assert_eq!(held(&node, &ids[..3]), 0);
    assert_eq!(held(&node, &ids[3..]), 7);
    assert!(node.store.held_bytes() <= node.store.max_bytes);
}

/// One large bundle must not flush many small ones, and when it cannot be given room nothing
/// is evicted for it.
#[test]
fn a_newcomer_that_needs_more_than_the_bound_displaces_nothing() {
    let (mut node, ids, newcomer) = relay_short_of_bytes(12, |one| MAX_ROOM_EVICTIONS * one + 1);
    let order = node.relay_order.clone();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Rejected);
    assert_eq!(held(&node, &ids), 12);
    assert_eq!(node.relay_order, order);
    // The node saw that itself, and did not put the store to the work of a trade.
    assert_eq!(node.store.trades, 0);
}

/// Exactly the bound is still given room.
#[test]
fn a_newcomer_that_needs_exactly_the_bound_is_taken() {
    let (mut node, ids, newcomer) = relay_short_of_bytes(12, |one| MAX_ROOM_EVICTIONS * one);
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert_eq!(held(&node, &ids), 12 - MAX_ROOM_EVICTIONS);
}

/// A bundle the store has already seen is refused whatever room there is, so it must not cost
/// us one we carry.
#[test]
fn a_duplicate_displaces_nothing() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let again = node.store.get(&ids[5]).unwrap();
    assert!(!node.process_bundle(7, again));
    assert_eq!(held(&node, &ids), 10);
    assert_eq!(node.relay_order.len(), 10);
    // The store would turn the trade down, but only after copying what it holds. A duplicate
    // is common, so the node does not ask at all.
    assert_eq!(node.store.trades, 0);
}

/// A bundle we evicted and now pull back from our own durable storage is given room like any
/// newcomer: the store still knows its id, and `rehydrate` is what re-holds it.
#[test]
fn a_bundle_pulled_back_from_durable_storage_gets_room() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let evicted = node.store.remove(&ids[9]).unwrap();
    node.relay_order.retain(|id| *id != ids[9]);
    let filler = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(filler), IngestOutcome::Held);
    assert_eq!(node.store.have().ids.len(), 10);
    assert!(node.store.seen(&ids[9]) && !node.store.contains(&ids[9]));
    assert_eq!(node.ingest(evicted), IngestOutcome::Held);
    assert!(node.store.contains(&ids[9]));
    assert!(!node.store.contains(&ids[0]));
    assert_eq!(node.store.have().ids.len(), 10);
}

fn vaccine(n: u8) -> Bundle {
    Bundle::create_vaccine([n; 32], BundleOpts::default())
}

/// Minting a vaccine is free. Under the window a flood of them evicts its own oldest and never
/// genuine carriage, and a full store must not open a way round that.
#[test]
fn a_vaccine_displaces_only_the_oldest_vaccine() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 8, 64);
    let (first, second) = (vaccine(1), vaccine(2));
    assert_eq!(node.ingest(first.clone()), IngestOutcome::Held);
    assert_eq!(node.ingest(second.clone()), IngestOutcome::Held);
    assert_eq!(node.store.have().ids.len(), 10);
    let third = vaccine(3);
    assert_eq!(node.ingest(third.clone()), IngestOutcome::Held);
    assert_eq!(held(&node, &ids), 8);
    assert!(!node.store.contains(&first.id()));
    assert!(node.store.contains(&second.id()) && node.store.contains(&third.id()));
    assert_eq!(
        node.relay_vaccines.iter().copied().collect::<Vec<_>>(),
        vec![second.id(), third.id()]
    );
    assert_eq!(node.relay_order.len(), 10);
}

/// The list of vaccines can name one that has already left the store (it is tidied at the next
/// tick). That entry is passed over, and the oldest vaccine still held is the one that goes.
#[test]
fn a_vaccine_that_already_left_is_passed_over() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 8, 64);
    let (first, second) = (vaccine(1), vaccine(2));
    assert_eq!(node.ingest(first.clone()), IngestOutcome::Held);
    assert_eq!(node.ingest(second.clone()), IngestOutcome::Held);
    node.store.remove(&first.id());
    node.relay_order.retain(|id| *id != first.id());
    let filler = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(filler), IngestOutcome::Held);
    assert_eq!(node.store.have().ids.len(), 10);
    assert_eq!(node.relay_vaccines.front(), Some(&first.id()));
    let third = vaccine(3);
    assert_eq!(node.ingest(third.clone()), IngestOutcome::Held);
    assert!(!node.store.contains(&second.id()));
    assert!(node.store.contains(&third.id()));
    assert_eq!(held(&node, &ids), 8);
    assert_eq!(
        node.relay_vaccines.iter().copied().collect::<Vec<_>>(),
        vec![third.id()]
    );
}

/// All or nothing holds for a vaccine too: the one vaccine that may go has to cover the bytes.
#[test]
fn a_vaccine_is_not_displaced_when_that_would_not_make_room() {
    let mut node = Node::with_store(
        Identity::generate(),
        CappedStore::new(usize::MAX, usize::MAX),
    );
    node.set_max_relayed(8192);
    let small = vaccine(1);
    assert_eq!(node.ingest(small.clone()), IngestOutcome::Held);
    node.store.max_bytes = node.store.held_bytes();
    // A later timestamp takes more bytes to encode, so this one is a little larger.
    let larger = Bundle::create_vaccine(
        [2; 32],
        BundleOpts {
            created_at: u64::MAX / 2,
            ..BundleOpts::default()
        },
    );
    assert!(node.store.shortfall(&larger).bytes > node.store.held_len(&small.id()).unwrap());
    node.now_ms = u64::MAX / 2;
    assert_eq!(node.ingest(larger), IngestOutcome::Rejected);
    assert!(node.store.contains(&small.id()));
    assert_eq!(node.relay_vaccines.front(), Some(&small.id()));
    assert_eq!(node.store.trades, 0, "the node saw that itself");
}

#[test]
fn a_vaccine_displaces_nothing_when_we_hold_no_vaccine() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let order = node.relay_order.clone();
    assert_eq!(node.ingest(vaccine(1)), IngestOutcome::Rejected);
    assert_eq!(held(&node, &ids), 10);
    assert_eq!(node.relay_order, order);
}

/// The other way round stays as under the window: a vaccine is in the eviction order like any
/// relayed bundle, so a genuine newcomer can displace one.
#[test]
fn a_genuine_newcomer_can_displace_a_vaccine() {
    let mut node = Node::with_store(Identity::generate(), CappedStore::new(3, usize::MAX));
    node.set_max_relayed(8192);
    let oldest = vaccine(1);
    assert_eq!(node.ingest(oldest.clone()), IngestOutcome::Held);
    let sender = Identity::generate();
    for i in 0..2 {
        let bundle = foreign(&sender, i, 64, BundleOpts::default());
        assert_eq!(node.ingest(bundle), IngestOutcome::Held);
    }
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert!(!node.store.contains(&oldest.id()));
    // And it leaves the list that counts vaccines against their own limit, or the next vaccine
    // would be counted against one that is gone.
    assert!(node.relay_vaccines.is_empty());
}

/// A relay that carries nothing for others has nothing to give up: the store refuses as before.
#[test]
fn with_nothing_relayed_the_store_refuses_as_before() {
    let mut node = Node::with_store(Identity::generate(), CappedStore::new(0, usize::MAX));
    node.set_max_relayed(8192);
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(newcomer), IngestOutcome::Rejected);
    assert!(node.relay_order.is_empty());
}

// --- the trade is one step in the store, and nothing is forgotten before it is made ----------

const TENANT: TenantId = [7u8; 16];

/// What lies behind the store can fail at the moment of the trade. Then nothing is given up:
/// not the bundle, and not what the node keeps about it.
#[test]
fn when_the_store_refuses_the_trade_nothing_is_given_up() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    let order = node.relay_order.clone();
    node.relay_fwd.insert(ids[0], 1);
    node.metered_attribution.insert(ids[0], (TENANT, 64));
    assert!(node.forwarded.contains_key(&ids[0]));
    node.store.refuses_trades = true;
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Rejected);
    assert_eq!(node.store.trades, 1, "the node did ask for the trade");
    assert_eq!(node.store.removals, 0);
    assert_eq!(held(&node, &ids), 10);
    assert!(!node.store.contains(&id));
    assert_eq!(node.relay_order, order);
    assert!(node.relay_fwd.contains_key(&ids[0]));
    assert!(node.forwarded.contains_key(&ids[0]));
    assert!(node.metered_attribution.contains_key(&ids[0]));
    assert!(node.take_carriage().is_empty());
}

/// A victim the store could not let go after it took the newcomer is still ours: the node
/// carries both and forgets nothing about it. The next newcomer makes room for that much more.
#[test]
fn a_victim_the_store_cannot_let_go_stays_ours() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    node.relay_fwd.insert(ids[0], 1);
    node.metered_attribution.insert(ids[0], (TENANT, 64));
    node.store.stuck = true;
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id) && node.store.contains(&ids[0]));
    assert_eq!(node.store.have().ids.len(), 11);
    assert!(node.relay_order.contains(&id) && node.relay_order.contains(&ids[0]));
    assert!(node.relay_fwd.contains_key(&ids[0]));
    assert!(node.forwarded.contains_key(&ids[0]));
    assert!(node.metered_attribution.contains_key(&ids[0]));
    assert!(node.take_carriage().is_empty());
    node.store.stuck = false;
    let next = foreign(&Identity::generate(), 1, 64, BundleOpts::default());
    assert_eq!(node.ingest(next), IngestOutcome::Held);
    assert_eq!(node.store.have().ids.len(), 10);
    assert!(!node.store.contains(&ids[0]) && !node.store.contains(&ids[1]));
    assert_eq!(node.relay_order.len(), 10);
}

/// The trade is the store's to make: the node removes nothing itself. Only when the store has
/// let the bundle go does the node forget what it kept about it.
#[test]
fn the_node_forgets_a_displaced_bundle_once_the_store_has_let_it_go() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    node.relay_fwd.insert(ids[0], 1);
    node.metered_attribution.insert(ids[0], (TENANT, 64));
    let newcomer = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert_eq!((node.store.trades, node.store.removals), (1, 0));
    assert!(!node.store.contains(&ids[0]));
    assert!(!node.relay_fwd.contains_key(&ids[0]));
    assert!(!node.forwarded.contains_key(&ids[0]));
    // It went before any proof of delivery: never billed, counted once as carried for
    // nothing, and out of what a storage sample adds up without waiting for the next tick.
    assert!(!node.metered_attribution.contains_key(&ids[0]));
    assert!(node.sample_storage_bytes().is_empty());
    let gap = node.take_carriage();
    assert_eq!(gap.len(), 1);
    assert_eq!(
        (gap[0].0, gap[0].1.bundles, gap[0].1.payload_bytes),
        (TENANT, 1, 64)
    );
    node.tick(1);
    assert!(
        node.take_carriage().is_empty(),
        "the tick does not count it a second time"
    );
}

/// The window lets a bundle go only when the store has. A store that could not remove it still
/// holds it, so it keeps its place and what we know about it, and the next arrival tries again.
#[test]
fn a_bundle_the_store_cannot_remove_keeps_its_place_in_the_window() {
    let mut node = relay(CappedStore::new(usize::MAX, usize::MAX), 2);
    let sender = Identity::generate();
    let ids = carry(&mut node, &sender, 2, 64);
    node.relay_fwd.insert(ids[0], 1);
    node.store.stuck = true;
    let third = foreign(&sender, 2, 64, BundleOpts::default());
    assert_eq!(node.ingest(third.clone()), IngestOutcome::Held);
    assert_eq!(node.relay_order, vec![ids[0], ids[1], third.id()]);
    assert!(node.store.contains(&ids[0]));
    assert!(node.relay_fwd.contains_key(&ids[0]));
    node.store.stuck = false;
    let fourth = foreign(&sender, 3, 64, BundleOpts::default());
    assert_eq!(node.ingest(fourth.clone()), IngestOutcome::Held);
    assert_eq!(node.relay_order, vec![third.id(), fourth.id()]);
    assert_eq!(node.store.have().ids.len(), 2);
}

/// The same for the limit vaccines have among themselves.
#[test]
fn a_vaccine_the_store_cannot_remove_stays_counted() {
    let mut node = relay(CappedStore::new(usize::MAX, usize::MAX), 8192);
    let first = vaccine(0);
    assert_eq!(node.ingest(first.clone()), IngestOutcome::Held);
    for n in 1..MAX_RELAYED_VACCINES as u8 {
        assert_eq!(node.ingest(vaccine(n)), IngestOutcome::Held);
    }
    node.store.stuck = true;
    assert_eq!(node.ingest(vaccine(200)), IngestOutcome::Held);
    assert_eq!(node.relay_vaccines.len(), MAX_RELAYED_VACCINES + 1);
    assert_eq!(node.relay_vaccines.front(), Some(&first.id()));
    assert!(node.store.contains(&first.id()));
    assert!(node.relay_order.contains(&first.id()));
}

// --- the window is asked as if the newcomer were already held ---------------------------------

/// A bundle with no hop left is dropped at the first offer to anybody, so taking it would cost
/// a bundle we could still deliver. With room it is held as before. Without, nothing gives way.
#[test]
fn a_bundle_with_no_hop_left_displaces_nothing() {
    let with_hops = |i: usize, hop_limit: u8| {
        let opts = BundleOpts {
            hop_limit,
            ..BundleOpts::default()
        };
        foreign(&Identity::generate(), i, 64, opts)
    };
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 9, 64);
    let fits = with_hops(0, 0);
    let fits_id = fits.id();
    assert_eq!(
        node.ingest(fits),
        IngestOutcome::Held,
        "with room it is held"
    );
    assert_eq!(node.ingest(with_hops(1, 0)), IngestOutcome::Rejected);
    assert_eq!(node.store.trades, 0);
    assert_eq!(held(&node, &ids), 9);
    assert!(node.store.contains(&fits_id));
    assert_eq!(
        node.ingest(with_hops(2, 1)),
        IngestOutcome::Held,
        "one hop left is enough"
    );
}

/// The window counts a bundle against its sender once it is held. Asked beforehand, it has to
/// count the newcomer too: here its sender is the one over its share, so that sender's oldest
/// gives way, and not the bundle of somebody within theirs.
#[test]
fn a_newcomer_counts_toward_its_own_sender_s_share() {
    let mut node = relay(CappedStore::new(10, usize::MAX), 10);
    let (within, over) = (Identity::generate(), Identity::generate());
    let kept = carry(&mut node, &within, 5, 64);
    let theirs = carry(&mut node, &over, 5, 64);
    let newcomer = foreign(&over, 5, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert_eq!(held(&node, &kept), 5);
    assert!(!node.store.contains(&theirs[0]));
    assert_eq!(held(&node, &theirs[1..]), 4);
}

/// And the newcomer is one of its sender's bundles when that sender is over its share: worth
/// less than the others, it is the one the window would evict, so it is the one refused.
#[test]
fn a_newcomer_worth_least_among_its_over_share_sender_s_bundles_loses() {
    let mut node = relay(CappedStore::new(10, usize::MAX), 10);
    let (within, over) = (Identity::generate(), Identity::generate());
    let kept = carry(&mut node, &within, 5, 64);
    let theirs = carry(&mut node, &over, 5, 64);
    let low = BundleOpts {
        priority: 0,
        ..BundleOpts::default()
    };
    assert_eq!(
        node.ingest(foreign(&over, 5, 64, low)),
        IngestOutcome::Rejected
    );
    assert_eq!(held(&node, &kept) + held(&node, &theirs), 10);
    assert_eq!(node.store.trades, 0);
}

/// A sender over its share gives way whatever the newcomer is worth: under the window the share
/// comes before the worth. (With the wide window of the tests further up nobody is over a
/// share, and there the newcomer worth least is the one that loses.)
#[test]
fn a_sender_over_its_share_gives_way_to_a_newcomer_worth_less() {
    let mut node = relay(CappedStore::new(10, usize::MAX), 10);
    let ids = carry(&mut node, &Identity::generate(), 10, 64);
    let low = BundleOpts {
        priority: 0,
        ..BundleOpts::default()
    };
    let newcomer = foreign(&Identity::generate(), 0, 64, low);
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id));
    assert!(!node.store.contains(&ids[0]));
    assert_eq!(held(&node, &ids), 9);
}

/// A bundle can leave the store while its id stays in the window's order until the next tick
/// (a handoff to its destination does that). Such an id frees nothing: the newcomer is given
/// the room of a bundle that is really held.
#[test]
fn an_id_whose_bundle_already_left_is_not_counted_as_room() {
    let (mut node, ids) = relay_carrying(CappedStore::new(10, usize::MAX), 10, 64);
    node.store.remove(&ids[0]);
    assert!(node.relay_order.contains(&ids[0]));
    let filler = foreign(&Identity::generate(), 0, 64, BundleOpts::default());
    assert_eq!(node.ingest(filler.clone()), IngestOutcome::Held);
    assert_eq!(node.store.have().ids.len(), 10);
    let newcomer = foreign(&Identity::generate(), 1, 64, BundleOpts::default());
    let id = newcomer.id();
    assert_eq!(node.ingest(newcomer), IngestOutcome::Held);
    assert!(node.store.contains(&id) && node.store.contains(&filler.id()));
    assert!(
        !node.store.contains(&ids[1]),
        "the oldest bundle really held gave way"
    );
    assert_eq!(held(&node, &ids[2..]), 8);
    assert!(!node.relay_order.contains(&ids[0]));
    assert_eq!(node.relay_order.len(), 10);
}

const NOW: u64 = 100 * CARRIAGE_EPOCH_MS + 5;

/// A keyed relay with a window of `window` over `store` that knows one tenant, and that
/// tenant's stamper.
fn keyed_relay(store: CappedStore, window: usize) -> (Node<CappedStore>, Stamper) {
    let key = Identity::generate();
    let stamper = Stamper::new(TENANT, Identity::from_secret_bytes(&key.to_secret_bytes()));
    let mut node = relay(store, window);
    node.set_time(NOW);
    let mut server = KeyServer::new();
    server.insert(TENANT, key.address());
    node.set_access_policy(AccessPolicy::Keyed(KeyedAccess::new(
        server,
        HashSet::new(),
    )));
    node.refresh_access();
    (node, stamper)
}

/// A bundle the tenant vouches for, at the priority the tenant gave it.
fn stamped(stamper: &Stamper, i: usize, priority: u8) -> Bundle {
    let opts = BundleOpts {
        priority,
        ..BundleOpts::default()
    };
    let mut bundle = foreign(&Identity::generate(), i, 64, opts);
    let id = bundle.id();
    bundle.env.access = Some(Box::new(stamper.stamp(&id, NOW)));
    bundle
}

/// Hand `node` `count` bundles the tenant vouches for at `priority`, over a link.
fn carry_stamped(
    node: &mut Node<CappedStore>,
    stamper: &Stamper,
    count: usize,
    priority: u8,
) -> Vec<BundleId> {
    (0..count)
        .map(|i| {
            let bundle = stamped(stamper, i, priority);
            let id = bundle.id();
            assert!(node.process_bundle(7, bundle));
            id
        })
        .collect()
}

/// A newcomer the tenant vouches for counts under the tenant, like the tenant's bundles we
/// hold, and not under whoever sent it. Here the tenant fills the window, so the tenant is the
/// one over its share, and of its bundles the newcomer is worth least: it is the one refused.
/// Counted under its sender it would stand apart and push out the tenant's oldest.
#[test]
fn on_a_keyed_relay_a_newcomer_counts_under_its_tenant() {
    let (mut node, stamper) = keyed_relay(CappedStore::new(10, usize::MAX), 10);
    let ids = carry_stamped(&mut node, &stamper, 10, 5);
    assert!(!node.process_bundle(7, stamped(&stamper, 10, 4)));
    assert_eq!(held(&node, &ids), 10);
    assert_eq!(node.store.trades, 0);
    // One worth more than the tenant's others does push out the oldest of them.
    assert!(node.process_bundle(7, stamped(&stamper, 11, 6)));
    assert!(!node.store.contains(&ids[0]));
    assert_eq!(held(&node, &ids), 9);
}

/// On a keyed relay a tenant's own priority orders its bundles, and it is known the moment the
/// stamp is verified. The newcomer is weighed with it, as it will be once held, and not at the
/// level of a bundle nobody vouches for.
#[test]
fn on_a_keyed_relay_a_newcomer_is_weighed_by_its_tenant_s_priority() {
    let (mut node, stamper) = keyed_relay(CappedStore::new(10, usize::MAX), 8192);
    let ids = carry_stamped(&mut node, &stamper, 10, 5);
    let one = node.metered_attribution[&ids[1]].1;
    assert_eq!(node.sample_storage_bytes(), vec![(TENANT, 10 * one)]);
    let newcomer = stamped(&stamper, 10, 6);
    let id = newcomer.id();
    assert!(node.process_bundle(7, newcomer));
    assert!(node.store.contains(&id));
    assert!(!node.store.contains(&ids[0]));
    assert_eq!(held(&node, &ids), 9);
    // The storage sample counts what is held now, and the bundle that went is the gap.
    assert_eq!(node.sample_storage_bytes(), vec![(TENANT, 10 * one)]);
    let gap = node.take_carriage();
    assert_eq!(gap.len(), 1);
    assert_eq!((gap[0].0, gap[0].1.bundles), (TENANT, 1));
    // One worth less than everything held is still the one that loses.
    assert!(!node.process_bundle(7, stamped(&stamper, 11, 4)));
    assert_eq!(held(&node, &ids), 9);
    assert!(node.store.contains(&id));
}
