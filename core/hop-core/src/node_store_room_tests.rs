use super::*;
use crate::store::{HaveSet, Shortfall};

/// A memory store with the two limits the Firestore store has: a number of bundles and a total
/// of encoded bytes. Like that store, it refuses a newcomer that does not fit and says only
/// `false`. `reports` switches off what it tells the node about its room, which is the store
/// as it was before the node could ask.
struct CappedStore {
    inner: MemoryStore,
    max_bundles: usize,
    max_bytes: usize,
    reports: bool,
}

impl CappedStore {
    fn new(max_bundles: usize, max_bytes: usize) -> Self {
        Self {
            inner: MemoryStore::new(),
            max_bundles,
            max_bytes,
            reports: true,
        }
    }

    fn held_bytes(&self) -> usize {
        self.inner
            .have()
            .ids
            .iter()
            .filter_map(|id| self.held_len(id))
            .sum()
    }

    fn lacks(&self, bundle: &Bundle) -> Shortfall {
        let len = bundle.to_bytes().map_or(0, |data| data.len());
        Shortfall {
            bundles: (self.inner.have().ids.len() + 1).saturating_sub(self.max_bundles),
            bytes: (self.held_bytes() + len).saturating_sub(self.max_bytes),
        }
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
    fn get(&self, id: &BundleId) -> Option<Bundle> {
        self.inner.get(id)
    }
    fn remove(&mut self, id: &BundleId) -> Option<Bundle> {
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

/// A relay with a large window over `store`, carrying `count` bundles of one sender.
fn relay_carrying(
    store: CappedStore,
    count: usize,
    size: usize,
) -> (Node<CappedStore>, Vec<BundleId>) {
    let mut node = Node::with_store(Identity::generate(), store);
    node.set_max_relayed(8192);
    let sender = Identity::generate();
    let mut ids = Vec::new();
    for i in 0..count {
        let bundle = foreign(&sender, i, size, BundleOpts::default());
        ids.push(bundle.id());
        assert_eq!(node.ingest(bundle), IngestOutcome::Held);
    }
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
