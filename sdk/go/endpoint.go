package hop

import (
	"fmt"
	"strings"
	"sync"
	"time"
)

// Request is an inbound service request. From is the cryptographically verified sender identity.
type Request struct {
	From      string // base58
	FromBytes []byte
	RequestID []byte
	Service   string
	Method    string
	Args      []byte
}

// Reply seals a hops:// response back to the request's caller. status is a uint16 (HTTP-shaped).
type Reply func(status uint16, body []byte) bool

// Handler receives an inbound request. Delivery is durable store-and-forward; a reply may arrive
// later. Treat it like a queue consumer, not a synchronous HTTP handler. See Handle for the form
// that returns its reply.
type Handler func(req *Request, reply Reply)

type config struct {
	key       []byte
	dbPath    string
	dbKey     []byte
	appSecret []byte
	tickMs    int
	cluster   string // passphrase; empty = unclustered
	quorum    uint32 // min live members before processing (CP); 0 = disabled (default)
	workers   int    // handlers that may run at once
}

// Option configures New.
type Option func(*config)

// WithKey opens the endpoint with a saved 32-byte identity secret (a stable address).
func WithKey(k []byte) Option { return func(c *config) { c.key = k } }

// WithTickMs sets the pump interval (default 50ms).
func WithTickMs(ms int) Option { return func(c *config) { c.tickMs = ms } }

// WithCluster joins the endpoint cluster keyed by a passphrase, so sibling replicas (same identity,
// no shared datastore) each handle a given request once. The same string interops with the standalone
// service's HOP_CLUSTER_SECRET. Dedup then applies transparently to inbound requests.
func WithCluster(passphrase string) Option { return func(c *config) { c.cluster = passphrase } }

// WithQuorum sets a TTL-based visibility threshold before this replica processes a request. It is a
// conservative failover heuristic, not consensus or an at-most-once guarantee. 0 or 1 disables it.
func WithQuorum(min uint32) Option { return func(c *config) { c.quorum = min } }

// WithDBPath configures persistent SQLite storage at path.
// When unset, the endpoint runs with in-memory ephemeral storage (state does not survive restart).
func WithDBPath(path string) Option { return func(c *config) { c.dbPath = path } }

// WithDBKey encrypts the persistent SQLite database at rest with the given raw key.
func WithDBKey(key []byte) Option { return func(c *config) { c.dbKey = key } }

// WithAppSecret configures a 32-byte application secret for the persistent node.
func WithAppSecret(secret []byte) Option { return func(c *config) { c.appSecret = secret } }

// Endpoint receives Hop messages with an net/http-shaped surface, over hop-core.
type Endpoint struct {
	n        *node
	mu       sync.Mutex
	nodeMu   sync.Mutex // serializes every libhop call on n vs. Close so a late bearer goroutine
	handlers map[string]serviceHandler
	links    map[uint64]func([]byte)
	pending  map[string]chan ServiceResp // reqID -> the waiting Request
	timedOut map[string]time.Time        // reqIDs given up on -> when to forget them; guarded by mu
	sweepAt  time.Time                   // next pass over timedOut; guarded by mu
	dmu      sync.Mutex                  // guards inbound; taken before mu and nodeMu, never after
	inbound  map[string]*inbound         // reqID -> state of a request libhop still has queued
	jobs     chan job
	done     chan struct{}
	closers  []func() // bearer teardown hooks (listeners/conns), run by Close before freeing n
	closed   bool
}

// withNode runs a libhop call on the node under nodeMu, unless the endpoint has been closed (in which
// case n may already be freed, so we must not touch it). Returns false when closed. Never held across a
// handler or bearer IO, so a reply issued from a handler can re-enter via its own withNode.
func (e *Endpoint) withNode(fn func(n *node)) bool {
	e.nodeMu.Lock()
	defer e.nodeMu.Unlock()
	if e.closed {
		return false
	}
	fn(e.n)
	return true
}

// registerCloser records a bearer teardown hook. If already closed, it fires immediately.
func (e *Endpoint) registerCloser(c func()) {
	e.nodeMu.Lock()
	closed := e.closed
	if !closed {
		e.closers = append(e.closers, c)
	}
	e.nodeMu.Unlock()
	if closed {
		c()
	}
}

// New starts an endpoint and its pump loop.
func New(opts ...Option) (*Endpoint, error) {
	if err := assertABI(); err != nil {
		return nil, err
	}
	cfg := config{tickMs: 50, workers: 1}
	for _, o := range opts {
		o(&cfg)
	}
	if cfg.key != nil {
		if err := require32(cfg.key, "identity key"); err != nil {
			return nil, err
		}
	}
	var n *node
	var err error
	if cfg.dbPath != "" {
		if len(cfg.dbKey) > 0 {
			n, err = nodeOpenKeyed(cfg.dbPath, cfg.key, cfg.appSecret, cfg.dbKey)
		} else {
			n, err = nodeOpen(cfg.dbPath, cfg.key, cfg.appSecret)
		}
		if err != nil {
			return nil, err
		}
	} else if cfg.key != nil {
		n = nodeWithSecret(cfg.key)
	} else {
		n = nodeNew()
	}
	e := &Endpoint{
		n:        n,
		handlers: map[string]serviceHandler{},
		links:    map[uint64]func([]byte){},
		pending:  map[string]chan ServiceResp{},
		timedOut: map[string]time.Time{},
		inbound:  map[string]*inbound{},
		jobs:     make(chan job, jobQueue),
		done:     make(chan struct{}),
	}
	n.tick(nowMs())
	n.publishPrekey()
	if cfg.cluster != "" {
		n.clusterJoinPassphrase([]byte(cfg.cluster))
	}
	if cfg.quorum > 0 {
		n.clusterSetQuorum(cfg.quorum)
	}
	for i := 0; i < max(cfg.workers, 1); i++ {
		go e.work()
	}
	go e.pumpLoop(time.Duration(cfg.tickMs) * time.Millisecond)
	return e, nil
}

// ClusterMembers reports the live replica count (self + peers within the membership TTL); 1 if not
// clustered.
func (e *Endpoint) ClusterMembers() uint32 {
	var m uint32
	e.withNode(func(n *node) { m = n.clusterMembers() })
	return m
}

// ClusterQuorum requires at least min live cluster members visible before this replica will process a
// request (CP: hold-until-coordinated); see WithQuorum. 0 or 1 disables the hold.
func (e *Endpoint) ClusterQuorum(min uint32) {
	e.withNode(func(n *node) { n.clusterSetQuorum(min) })
}

// IsPersistent reports whether the underlying node is backed by persistent storage.
func (e *Endpoint) IsPersistent() bool {
	res := false
	e.withNode(func(n *node) { res = n.isPersistent() })
	return res
}

// IsEncrypted reports whether the underlying storage is encrypted at rest.
func (e *Endpoint) IsEncrypted() bool {
	res := false
	e.withNode(func(n *node) { res = n.isEncrypted() })
	return res
}

// AcceptServiceRequest durably accepts a service request after application processing completes.
func (e *Endpoint) AcceptServiceRequest(requestID []byte) (bool, error) {
	var ok bool
	var err error
	e.withNode(func(n *node) { ok, err = n.acceptServiceRequest(requestID) })
	return ok, err
}

// RejectServiceRequest rejects a service request without ACK so it remains queued for redelivery.
func (e *Endpoint) RejectServiceRequest(requestID []byte) (bool, error) {
	var ok bool
	var err error
	e.withNode(func(n *node) { ok, err = n.rejectServiceRequest(requestID) })
	return ok, err
}

// RelayAdd offers a relay endpoint to the §19 pool. configured marks an operator/user choice, which a
// gossiped endpoint can never demote. Reports whether the endpoint is now pooled.
//
// PLAT-003: the relay-pool calls are the whole stated reason for the v4 -> v5 ABI bump this SDK pins,
// and no C-ABI wrapper bound them, so a host built on the published SDKs had no way to fail over off a
// dead relay and retried one fixed URL forever.
func (e *Endpoint) RelayAdd(url string, configured bool) bool {
	var ok bool
	e.withNode(func(n *node) { ok = n.relayAdd(url, configured) })
	return ok
}

// RelayNext reports the relay to dial right now. The second return is false when there is nothing
// dialable: with a non-zero RelayPool total that is the degraded "every candidate is backed off"
// state (WAIT and retry, the endpoint is not offline), and with a zero total it is an empty pool.
func (e *Endpoint) RelayNext() (string, bool) {
	var (
		url string
		ok  bool
	)
	e.withNode(func(n *node) { url, ok = n.relayNext() })
	return url, ok
}

// RelayReport feeds a dial outcome back to the pool so it can score the endpoint. A success clears
// that endpoint's failure history; failures back it off exponentially and always eventually recover.
func (e *Endpoint) RelayReport(url string, ok bool) {
	e.withNode(func(n *node) { n.relayReport(url, ok) })
}

// RelayPool reports how many endpoints are pooled and how many are dialable right now.
func (e *Endpoint) RelayPool() (total, available int) {
	e.withNode(func(n *node) { total, available = n.relayPool() })
	return total, available
}

// Address is this endpoint's base58 address (publish it, or its HNS name).
func (e *Endpoint) Address() string {
	var s string
	e.withNode(func(n *node) { s = toB58(n.address()) })
	return s
}

func (e *Endpoint) ContactCode() (string, error) {
	var code string
	var err error
	if !e.withNode(func(n *node) { code, err = n.contactCode() }) {
		return "", fmt.Errorf("endpoint closed")
	}
	return code, err
}

func (e *Endpoint) LearnContactCode(code string) ([]byte, error) {
	var address []byte
	var err error
	if !e.withNode(func(n *node) { address, err = n.learnContactCode(code) }) {
		return nil, fmt.Errorf("endpoint closed")
	}
	return address, err
}

func (e *Endpoint) ResolveAddress(address []byte) ([]byte, error) {
	var routing []byte
	var err error
	if !e.withNode(func(n *node) { routing, err = n.resolveAddress(address) }) {
		return nil, fmt.Errorf("endpoint closed")
	}
	return routing, err
}

func (e *Endpoint) LegacyAddress() []byte {
	var address []byte
	e.withNode(func(n *node) { address = n.legacyAddress() })
	return address
}

func (e *Endpoint) PollIdentityEvents() ([]IdentityEvent, error) {
	var events []IdentityEvent
	var err error
	if !e.withNode(func(n *node) { events, err = n.identityEvents() }) {
		return nil, fmt.Errorf("endpoint closed")
	}
	return events, err
}

func (e *Endpoint) AcceptIdentityEvent(id []byte) (bool, error) {
	var accepted bool
	var err error
	if !e.withNode(func(n *node) { accepted, err = n.acceptIdentityEvent(id) }) {
		return false, fmt.Errorf("endpoint closed")
	}
	return accepted, err
}

// DefaultRequestTimeout bounds Request when no explicit timeout is given (aligns with the other SDKs,
// which default the timeout too).
const DefaultRequestTimeout = 15 * time.Second

// lateReplyWindow is how long after sending a request its reply can still turn up. libhop may hold
// the request 24 hours waiting for the peer's key, then admits a reply for another 24 once it is on
// the wire; the pump polls it within a tick.
const lateReplyWindow = 48*time.Hour + time.Minute

// Request calls a service on a remote endpoint (dst is its contact code or base58 address). Blocks
// until the response returns (delay-tolerant) or DefaultRequestTimeout elapses, which is reported as
// a *TimeoutError. Any reply, whatever its status, is returned without an error. Use RequestTimeout
// to override the timeout.
func (e *Endpoint) Request(dst, service, method string, args []byte) (uint16, []byte, error) {
	return e.RequestTimeout(dst, service, method, args, DefaultRequestTimeout)
}

// AcceptServiceResponse durably accepts a previously-polled response by its correlation request id.
// Asynchronous consumers call this only after their own processing has completed.
func (e *Endpoint) AcceptServiceResponse(requestID []byte) (bool, error) {
	var accepted bool
	var err error
	if !e.withNode(func(n *node) { accepted, err = n.acceptServiceResponse(requestID) }) {
		return false, fmt.Errorf("endpoint is closed")
	}
	return accepted, err
}

// RequestTimeout is Request with an explicit timeout.
func (e *Endpoint) RequestTimeout(dst, service, method string, args []byte, timeout time.Duration) (uint16, []byte, error) {
	reqID, reply, err := e.send(dst, service, method, args)
	if err != nil {
		return 0, nil, err
	}
	return e.await(reqID, reply, service, method, timeout)
}

// send queues a request and registers the waiter for its reply.
func (e *Endpoint) send(dst, service, method string, args []byte) ([]byte, <-chan ServiceResp, error) {
	var dstBytes []byte
	var err error
	if strings.Contains(dst, ":") { // contact codes carry a scheme; base58 has no colon
		dstBytes, err = e.LearnContactCode(dst)
	} else {
		dstBytes, err = fromB58(dst)
	}
	if err != nil {
		return nil, nil, err
	}
	ch := make(chan ServiceResp, 1)
	var reqID []byte
	var sErr error
	// Register the waiter WHILE still holding nodeMu (inside this withNode), so pump's
	// takeServiceResponses (also serialized on nodeMu) cannot deliver the response before pending knows
	// to route it. audit LOW: Go registered pending only AFTER releasing nodeMu, a window in which a fast
	// response is dropped and the caller then waits the full timeout. This matches the atomic send+register
	// the Crystal SDK already does.
	if !e.withNode(func(n *node) {
		reqID, sErr = n.sendServiceRequest(dstBytes, service, method, args)
		if sErr == nil {
			e.mu.Lock()
			e.pending[string(reqID)] = ch
			e.mu.Unlock()
		}
	}) {
		return nil, nil, fmt.Errorf("endpoint is closed")
	}
	if sErr != nil {
		return nil, nil, sErr
	}
	return reqID, ch, nil
}

// await blocks for the reply to a sent request and accepts it.
func (e *Endpoint) await(reqID []byte, reply <-chan ServiceResp, service, method string, timeout time.Duration) (uint16, []byte, error) {
	key := string(reqID)
	forgetAt := time.Now().Add(lateReplyWindow)
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	var r ServiceResp
	select {
	case r = <-reply:
	case <-e.done: // Close() fires this, so an in-flight caller fails fast instead of blocking the full timeout
		e.mu.Lock()
		delete(e.pending, key)
		e.mu.Unlock()
		return 0, nil, fmt.Errorf("endpoint closed")
	case <-timer.C:
		e.mu.Lock()
		_, waiting := e.pending[key]
		if waiting {
			delete(e.pending, key)
			e.timedOut[key] = forgetAt
		}
		e.mu.Unlock()
		if waiting {
			return 0, nil, &TimeoutError{RequestID: reqID, service: service, method: method, after: timeout}
		}
		r = <-reply // routed as the timer fired
	}
	accepted, err := e.AcceptServiceResponse(reqID)
	if err != nil || !accepted {
		if err == nil {
			err = fmt.Errorf("service response acceptance failed")
		}
		return 0, nil, err
	}
	return r.Status, r.Body, nil
}

// routeResponse is where every polled response goes. One nobody here is waiting for stays queued,
// unless this process timed out on it.
func (e *Endpoint) routeResponse(r ServiceResp) {
	key := string(r.ForRequestID)
	e.mu.Lock()
	waiter := e.pending[key]
	delete(e.pending, key)
	_, late := e.timedOut[key]
	e.mu.Unlock()
	if waiter != nil {
		waiter <- r
		return
	}
	if !late {
		return
	}
	if ok, err := e.AcceptServiceResponse(r.ForRequestID); ok && err == nil {
		e.mu.Lock()
		delete(e.timedOut, key)
		e.mu.Unlock()
	}
}

// forgetTimedOut drops the ids of timed-out requests that can no longer be replied to.
func (e *Endpoint) forgetTimedOut(now time.Time) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if now.Before(e.sweepAt) {
		return
	}
	e.sweepAt = now.Add(time.Minute)
	for key, forgetAt := range e.timedOut {
		if now.After(forgetAt) {
			delete(e.timedOut, key)
		}
	}
}

// ---- bearer seam (used by the TCP bearer) ----
func (e *Endpoint) registerLink(link uint64, role string, send func([]byte)) {
	e.mu.Lock()
	e.links[link] = send
	e.mu.Unlock()
	e.withNode(func(n *node) { n.connected(link, role == "dialer") })
}

func (e *Endpoint) deliver(link uint64, data []byte) {
	e.withNode(func(n *node) { n.received(link, data) })
}

func (e *Endpoint) linkDown(link uint64) {
	e.mu.Lock()
	delete(e.links, link)
	e.mu.Unlock()
	e.withNode(func(n *node) { n.disconnected(link) })
}

func (e *Endpoint) pumpLoop(dt time.Duration) {
	t := time.NewTicker(dt)
	defer t.Stop()
	for {
		select {
		case <-e.done:
			return
		case <-t.C:
			e.pump()
		}
	}
}

func (e *Endpoint) pump() {
	// Each node call is its own withNode; the lock is never held across a bearer send. Handlers run in
	// the workers, so one may block or call Request without stalling the pump.
	var out []OutPacket
	if !e.withNode(func(n *node) {
		n.tick(nowMs())
		out = n.drainOutgoing()
	}) {
		return // closed
	}
	for _, p := range out {
		e.mu.Lock()
		send := e.links[p.Link]
		e.mu.Unlock()
		if send != nil {
			send(p.Bytes)
		}
	}
	now := time.Now()
	e.dispatch(now)
	e.forgetTimedOut(now)
	var resps []ServiceResp
	e.withNode(func(n *node) { resps = n.takeServiceResponses() })
	for _, r := range resps {
		e.routeResponse(r)
	}
}

// Close stops the pump, shuts the bearers, and frees the node. Safe against a late bearer goroutine:
// once closed is set, every withNode call short-circuits, so a recvLoop firing linkDown as its socket
// closes cannot dereference a freed node.
func (e *Endpoint) Close() {
	e.nodeMu.Lock()
	if e.closed {
		e.nodeMu.Unlock()
		return
	}
	e.closed = true
	closers := e.closers
	e.closers = nil
	e.nodeMu.Unlock()

	close(e.done)               // stop the pump loop
	for _, c := range closers { // stop bearer accept/recv goroutines so they exit
		func() { defer func() { _ = recover() }(); c() }()
	}
	// Free under nodeMu: any in-flight withNode has released it, and new ones see closed and skip.
	e.nodeMu.Lock()
	e.n.free()
	e.nodeMu.Unlock()
}

func nowMs() uint64 { return uint64(time.Now().UnixMilli()) }
