// Serving hops:// requests: registration, replies, and the workers that run handlers off the pump.
package hop

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"sync"
	"time"
)

// ServiceFunc answers a request by returning the reply. Returning nil, nil replies 204. Returning an
// error (or panicking) runs the handler again, three attempts in all, and then replies 500.
type ServiceFunc func(req *Request) (*Response, error)

// Response is what a ServiceFunc sends back. A zero Status is 200.
type Response struct {
	Status uint16
	Body   []byte
	err    error // v could not be encoded by JSON
}

// JSON is a reply carrying v as JSON. A value that cannot be encoded is answered with 500.
func JSON(status uint16, v any) *Response {
	body, err := json.Marshal(v)
	return &Response{Status: status, Body: body, err: err}
}

// Text is a reply carrying s.
func Text(status uint16, s string) *Response { return &Response{Status: status, Body: []byte(s)} }

// JSON decodes the request's arguments into v.
func (r *Request) JSON(v any) error { return json.Unmarshal(r.Args, v) }

// TimeoutError reports that no reply arrived in time. The request is not cancelled: it stays on the
// mesh and the service may still run it.
type TimeoutError struct {
	RequestID []byte // 32 bytes
	service   string
	method    string
	after     time.Duration
}

func (t *TimeoutError) Error() string {
	return fmt.Sprintf("hops://%s/%s timed out after %s", t.service, t.method, t.after)
}

// Timeout reports true, as net.Error does.
func (t *TimeoutError) Timeout() bool { return true }

const (
	maxAttempts         = 3
	retryDelay          = time.Second     // before the last attempt
	unknownServiceAfter = 2 * time.Second // covers handlers registered just after a restart
	jobQueue            = 1024            // requests past this wait in libhop for a later tick
)

var (
	handlerFailed = []byte("the handler failed")
	noSuchService = []byte("no such service")
)

// serviceHandler is the one shape On and Handle register. An error means the attempt failed.
type serviceHandler func(req *Request, reply Reply) error

// WithWorkers sets how many handlers may run at once. The default is 1, so handlers run one at a time.
func WithWorkers(n int) Option { return func(c *config) { c.workers = n } }

// On registers a receiver for a hops:// service. The handler may reply before or after it returns.
func (e *Endpoint) On(service string, h Handler) {
	e.register(service, func(req *Request, reply Reply) error {
		h(req, reply)
		return nil
	})
}

// Handle registers a handler that returns its reply.
func (e *Endpoint) Handle(service string, h ServiceFunc) {
	e.register(service, func(req *Request, reply Reply) error {
		res, err := h(req)
		switch {
		case err != nil:
			return err
		case res == nil:
			reply(204, nil)
		case res.err != nil:
			log.Printf("hop: reply to hops://%s could not be encoded: %v", service, res.err)
			reply(500, handlerFailed)
		default:
			status := res.Status
			if status == 0 {
				status = 200
			}
			reply(status, res.Body)
		}
		return nil
	})
}

func (e *Endpoint) register(service string, h serviceHandler) {
	e.mu.Lock()
	e.handlers[service] = h
	e.mu.Unlock()
	e.withNode(func(n *node) { n.subscribe(service) })
}

// inbound is what the endpoint remembers about one request libhop still has queued.
type inbound struct {
	mu      sync.Mutex // serialises replies
	replied bool       // guarded by mu

	busy        bool      // queued for or running in a worker; guarded by Endpoint.dmu
	retryAt     time.Time // guarded by Endpoint.dmu
	unmatchedAt time.Time // guarded by Endpoint.dmu
	attempts    int       // failed attempts; only the worker running the request touches it
}

type job struct {
	handler serviceHandler
	req     ServiceReq
	in      *inbound
}

// respond makes the one reply a request gets. The first call settles it: a reply libhop refuses is
// replaced by a 500, so nothing replies again or reruns the handler. It returns false if the request
// was already answered, the endpoint is closed, or libhop refused the reply.
func (e *Endpoint) respond(in *inbound, to, requestID []byte, status uint16, body []byte) bool {
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.replied {
		return false
	}
	sent := false
	e.withNode(func(n *node) {
		in.replied = true
		if sent = n.sendServiceResponse(to, requestID, status, body); !sent {
			log.Printf("hop: libhop refused a %d byte reply with status %d, replying 500", len(body), status)
			n.sendServiceResponse(to, requestID, 500, handlerFailed)
		}
	})
	return sent
}

func (in *inbound) answered() bool {
	in.mu.Lock()
	defer in.mu.Unlock()
	return in.replied
}

// dispatch hands queued requests to the workers. libhop returns a request on every poll until it is
// accepted, so inbound is what stops one from running twice.
func (e *Endpoint) dispatch(now time.Time) {
	// Held across the poll: a worker accepts a request before it clears busy here, so this snapshot
	// never shows a finished request as runnable.
	e.dmu.Lock()
	defer e.dmu.Unlock()
	var reqs []ServiceReq
	if !e.withNode(func(n *node) { reqs = n.takeServiceRequests() }) {
		return
	}
	queued := make(map[string]bool, len(reqs))
	for _, r := range reqs {
		key := string(r.RequestID)
		queued[key] = true
		in := e.inbound[key]
		if in != nil && (in.busy || now.Before(in.retryAt)) {
			continue
		}
		e.mu.Lock()
		h, serving := e.handlers[r.Service], len(e.handlers) > 0
		e.mu.Unlock()
		if !serving {
			continue
		}
		if in == nil {
			in = &inbound{}
			e.inbound[key] = in
		}
		if h == nil {
			switch {
			case in.unmatchedAt.IsZero():
				in.unmatchedAt = now
			case now.Sub(in.unmatchedAt) >= unknownServiceAfter:
				e.respond(in, r.From, r.RequestID, 404, noSuchService)
				e.withNode(func(n *node) { n.acceptServiceRequest(r.RequestID) })
			}
			continue
		}
		select {
		case e.jobs <- job{h, r, in}:
			in.busy = true
		default: // the workers are behind
		}
	}
	for key, in := range e.inbound {
		if !queued[key] && !in.busy {
			delete(e.inbound, key)
		}
	}
}

func (e *Endpoint) work() {
	for {
		select {
		case <-e.done:
			return
		case j := <-e.jobs:
			select {
			case <-e.done: // closed while queued
				return
			default:
				e.run(j)
			}
		}
	}
}

// run makes one attempt at a request and settles it. A handler can end the attempt by returning, by
// panicking or by calling runtime.Goexit, which also ends this worker, so a new one takes its place.
func (e *Endpoint) run(j job) {
	r := j.req
	req := &Request{From: toB58(r.From), FromBytes: r.From, RequestID: r.RequestID, Service: r.Service, Method: r.Method, Args: r.Args}
	var err error
	returned := false
	defer func() {
		rec := recover()
		switch {
		case rec != nil:
			err = fmt.Errorf("panic: %v", rec)
		case !returned:
			err = errors.New("the handler called runtime.Goexit")
			defer func() { go e.work() }()
		}
		e.settle(j, err)
	}()
	err = j.handler(req, func(status uint16, body []byte) bool {
		return e.respond(j.in, r.From, r.RequestID, status, body)
	})
	returned = true
}

// settle accepts the request after an attempt, or leaves it queued for another one.
func (e *Endpoint) settle(j job, err error) {
	finished := true
	if err != nil {
		j.in.attempts++
		log.Printf("hop: handler for hops://%s failed (attempt %d of %d): %v", j.req.Service, j.in.attempts, maxAttempts, err)
		if !j.in.answered() {
			if j.in.attempts < maxAttempts {
				finished = false
			} else {
				e.respond(j.in, j.req.From, j.req.RequestID, 500, handlerFailed)
			}
		}
	}
	if finished {
		e.withNode(func(n *node) { n.acceptServiceRequest(j.req.RequestID) })
	}
	e.dmu.Lock()
	defer e.dmu.Unlock()
	j.in.busy = false
	if !finished && j.in.attempts == maxAttempts-1 {
		j.in.retryAt = time.Now().Add(retryDelay)
	}
}
