# frozen_string_literal: true

require "json"
require "monitor"
require "timeout"
require "hop/ffi"

module Hop
  # An inbound service request. `from` is the cryptographically verified sender identity (base58).
  # `args` is the raw bytes; `text` and `json` read them.
  Request = Struct.new(:from, :from_bytes, :service, :method, :args, :request_id) do
    def text = args.dup.force_encoding(Encoding::UTF_8)
    def json = JSON.parse(text)
  end

  # What a service answered. Any status is a normal response, never an exception. Destructures as
  # `status, body = hop.request(...)`.
  Response = Struct.new(:status, :body) do
    alias_method :to_ary, :to_a
    def text = body.dup.force_encoding(Encoding::UTF_8)
    def json = JSON.parse(text)
  end

  # No reply arrived in time. The request is NOT cancelled: it can still be delivered and handled.
  class TimeoutError < RuntimeError
    attr_reader :request_id # the 32-byte id of the request that is still outstanding

    def initialize(message, request_id)
      super(message)
      @request_id = request_id
    end
  end

  # A handler answered one request twice. Only the first reply was sent.
  class AlreadyReplied < RuntimeError; end

  # Receive Hop messages in Ruby with a Sinatra/Rails-shaped surface, over the libhop C ABI.
  #
  #   hop = Hop::Endpoint.new
  #   hop.on("time") { Time.now.to_s }                              # the return value is a 200 reply
  #   hop.on("acme/orders") { |req, reply| reply.call(201, "ok") }  # req.from is VERIFIED
  #
  # Semantics: inbound is a durable store-and-forward consume; a reply is a new addressed message that
  # may arrive later. The DX is HTTP-shaped; delivery is delay-tolerant. core is poll-model, so the
  # endpoint runs a background pump thread (the node is thread-safe). Handlers run on +workers+
  # threads, off the pump, so a handler may block and may call #request.
  class Endpoint
    # Sentinel pushed to a pending request queue by #close, so a blocked caller fails fast instead of
    # waiting out its full timeout. A unique object, never equal to a real Response.
    CLOSED = Object.new

    HANDLER_FAILED = "the handler failed" # the whole 500 body: exception text never leaves the process
    NO_SUCH_SERVICE = "no such service"
    ATTEMPTS = 3 # at once, on the next tick, then RETRY_AFTER seconds later
    RETRY_AFTER = 1.0
    UNKNOWN_SERVICE_AFTER = 2.0 # covers a handler registered just after a restart

    # One inbound request across every attempt at it, so it can only ever be answered once.
    Exchange = Struct.new(:request, :handler, :wants_reply, :attempts, :running, :not_before, :replied)
    private_constant :Exchange

    def initialize(key: nil, db_path: nil, db_key: nil, app_secret: nil, tick_ms: 50, cluster: nil, quorum: nil,
                   workers: 1)
      Hop::FFI.assert_abi!
      raise ArgumentError, "workers must be a positive Integer" unless workers.is_a?(Integer) && workers >= 1
      if key && key.bytesize != 32
        raise ArgumentError, "identity key must be exactly 32 bytes, got #{key.bytesize}"
      end
      if app_secret && app_secret.bytesize != 32
        raise ArgumentError, "app_secret must be exactly 32 bytes, got #{app_secret.bytesize}"
      end
      @node = if db_path
                if db_key
                  Hop::FFI.node_open_keyed(db_path, key, app_secret, db_key)
                else
                  Hop::FFI.node_open(db_path, key, app_secret)
                end
              elsif key
                Hop::FFI.node_with_secret(key)
              else
                Hop::FFI.node_new
              end
      Hop::FFI.tick(@node, now_ms)
      Hop::FFI.publish_prekey(@node)
      @handlers = {}
      @links = {}
      @pending = {}   # request id => the queue its caller waits on
      @abandoned = {} # request ids this process timed out on; their late replies are dropped
      @inflight = {}  # request id => Exchange, while it runs or waits for a retry
      @unmatched = {} # request id => when it was first seen without a handler
      @jobs = Queue.new
      @closers = []
      @node_lock = Monitor.new   # serializes every libhop call on @node vs. #close, and guards the
      @closed = false            # tables above; reentrant so nested calls do not deadlock
      cluster(cluster) if cluster # dedup across sibling replicas (same identity, no shared store)
      cluster_quorum(quorum) if quorum # TTL-based visibility threshold; not consensus
      @thread = Thread.new { pump_loop(tick_ms / 1000.0) }
      workers.times { Thread.new { work } }
    end

    def address = Hop::FFI.to_b58(address_bytes)
    def address_bytes = with_node { |n| Hop::FFI.address(n) }
    def legacy_address_bytes = with_node { |n| Hop::FFI.legacy_address(n) }
    def contact_code = with_node { |n| Hop::FFI.contact_code(n) }
    def learn_contact_code(code) = with_node { |n| Hop::FFI.learn_contact_code(n, code) }
    def resolve_address(address) = with_node { |n| Hop::FFI.resolve_address(n, address) }
    def poll_identity_events = with_node { |n| Hop::FFI.poll_identity_events(n) }
    def accept_identity_event(id) = with_node { |n| Hop::FFI.accept_identity_event(n, id) }

    # Join the endpoint cluster so sibling replicas (same identity, no shared datastore) each handle a
    # given request once. Pass a String passphrase (interops with the service's HOP_CLUSTER_SECRET) or
    # a 32-byte binary String secret. Dedup then applies transparently. Returns self.
    def cluster(secret_or_passphrase)
      if secret_or_passphrase.is_a?(String) && secret_or_passphrase.encoding != Encoding::BINARY
        with_node { |n| Hop::FFI.cluster_join_passphrase(n, secret_or_passphrase) }
      else
        b = secret_or_passphrase.to_str
        raise ArgumentError, "cluster secret must be 32 bytes or a passphrase string" unless b.bytesize == 32
        with_node { |n| Hop::FFI.cluster_join(n, b) }
      end
      self
    end

    # Live replica count (self + peers within the membership TTL); 1 if not clustered.
    def cluster_members = with_node { |n| Hop::FFI.cluster_members(n) }

    # Require at least +min+ live cluster members visible before this replica will process a request
    # using a TTL-based visibility threshold. This is a conservative failover heuristic, not consensus
    # or an at-most-once guarantee. 0 or 1 disables it. Returns self.
    def cluster_quorum(min)
      with_node { |n| Hop::FFI.cluster_set_quorum(n, min) }
      self
    end

    def persistent? = with_node { |n| Hop::FFI.node_is_persistent(n) } || false
    def encrypted? = with_node { |n| Hop::FFI.node_is_encrypted(n) } || false

    def cluster_mark_done(from, request_id)
      with_node { |n| Hop::FFI.cluster_mark_done(n, from, request_id) }
    end

    def cluster_would_drop(from, request_id)
      with_node { |n| Hop::FFI.cluster_would_drop(n, from, request_id) } || false
    end

    # ---- §19 relay pool ------------------------------------------------------------------------
    #
    # PLAT-003: the four calls the v4 -> v5 ABI bump this SDK pins was taken for. No C-ABI wrapper
    # bound them, so a host built on the published SDKs had no way to reach the pool and retried one
    # fixed relay URL forever, the exact failure §19 exists to remove.

    # Offer a relay endpoint to the pool. +configured+ marks an operator/user choice, which a gossiped
    # endpoint can never demote. Returns true if the endpoint is now pooled.
    def relay_add(url, configured = true) = with_node { |n| Hop::FFI.relay_add(n, url, configured) }

    # The relay to dial right now, or nil when there is nothing dialable. nil with a non-zero
    # +relay_pool+ total is the degraded "every candidate is backed off" state (wait and retry, this
    # endpoint is not offline); nil with a zero total is an empty pool.
    def relay_next = with_node { |n| Hop::FFI.relay_next(n) }

    # Feed a dial outcome back to the pool. A success clears that endpoint's failure history; failures
    # back it off exponentially and always eventually recover. Returns self.
    def relay_report(url, ok)
      with_node { |n| Hop::FFI.relay_report(n, url, ok) }
      self
    end

    # [total pooled endpoints, how many are dialable right now].
    def relay_pool = with_node { |n| Hop::FFI.relay_pool(n) }

    # Register a handler for a hops:// service.
    #
    # A block with one parameter (or none) answers by returning a body: status 200, or 204 when it
    # returns nil. A block with two, |req, reply|, answers with reply.call(status, body), at once or
    # later; its return value is ignored. A String body is sent as bytes, anything else as JSON.
    #
    # A block that raises is run again, three times in all, and then the caller gets 500.
    def on(service, &block)
      raise ArgumentError, "on(#{service.inspect}) needs a block" unless block

      types = block.parameters.map(&:first)
      wants_reply = types.include?(:rest) || types.count { |type| type == :req || type == :opt } >= 2
      with_node do |n|
        Hop::FFI.subscribe(n, service)
        @handlers[service] = [block, wants_reply]
      end
      self
    end

    # Call a service on a remote endpoint, named by contact code, base58 address or 32 raw bytes, and
    # block for its Response. A String +args+ is sent as bytes, anything else as JSON.
    #
    # Raises Hop::TimeoutError after +timeout+ seconds; the request itself stays outstanding. An unknown
    # address or a closed endpoint raises at once, and nothing is sent.
    def request(dst, service, method, args = "", timeout: 15.0)
      waiter = Queue.new
      request_id = send_request(dst, service, method, encode(args), waiter)
      wait_response(request_id, waiter, timeout, "hops://#{service}/#{method}")
    end

    # Sign a self-certifying reachability record for this endpoint's address bound to `endpoint`.
    def sign_reach(endpoint, ttl_secs = 3600) = with_node { |n| Hop::FFI.sign_reach(n, endpoint, ttl_secs) }
    def sign_tls_reach(endpoint, ttl_secs = 3600) = with_node { |n| Hop::FFI.sign_reach(n, endpoint, ttl_secs, tls: true) }

    # Start an HTTPS server (WSS bearer at /_hop + /.well-known/hop) IN ONE CALL. `public_url` is where
    # senders reach it, e.g. "wss://myaddress.com/_hop". Returns the server (call #shutdown to stop).
    def attach(port, ssl_context, public_url, ttl_secs: 3600)
      require "hop/wss_bearer"
      Hop::WssBearer.serve(self, port, ssl_context, public_url, ttl_secs)
    end

    # Resolve a base HTTPS URL to a verified endpoint, dial its WSS, and return the reachable address
    # (then use #request). Set insecure_tls: true only for a dev/self-signed cert.
    def dial_by_name(base_url, insecure_tls: false)
      require "hop/discovery"
      require "hop/wss_bearer"
      info = Hop::Discovery.resolve(base_url, insecure_tls: insecure_tls)
      address = info[:contact_code] ? Hop::FFI.to_b58(learn_contact_code(info[:contact_code])) : info[:address]
      Hop::WssBearer.dial(self, info[:wss_url], insecure_tls: insecure_tls)
      address
    end

    # Register a teardown hook (e.g. a bearer's listening socket). #close runs these before freeing the
    # node so bearer threads unblock and exit. If already closed, the hook fires immediately.
    def register_closer(&block)
      run_now = @node_lock.synchronize { @closed ? true : (@closers << block; false) }
      block.call if run_now
    end

    # Durably accept a service request by its 32-byte request id.
    def accept_service_request(request_id)
      with_node { |n| Hop::FFI.accept_service_request(n, request_id) }
    end

    # Reject a service request without ACK so it can be retried.
    def reject_service_request(request_id)
      with_node { |n| Hop::FFI.reject_service_request(n, request_id) }
    end

    # ---- bearer seam (called from bearer threads) ----
    def register_link(link, role, send_fn)
      with_node do |n|
        @links[link] = send_fn
        Hop::FFI.connected(n, link, role == :dialer)
      end
    end

    def deliver(link, data) = with_node { |n| Hop::FFI.received(n, link, data) }

    def link_down(link)
      with_node do |n|
        @links.delete(link)
        Hop::FFI.disconnected(n, link)
      end
    end

    def close
      @node_lock.synchronize do
        return if @closed

        @closed = true
      end
      # Unstarted requests stay unaccepted in libhop. A handler already running finishes on its own;
      # its reply is refused by #with_node rather than touching the freed node.
      @jobs.clear
      @jobs.close
      @closers.each { |c| c.call rescue nil } # unblock bearer accept/read threads so they exit
      # Wake any in-flight request waiters so they fail fast instead of blocking their full timeout.
      @node_lock.synchronize do
        @pending.each_value { |q| q.push(CLOSED) }
        @pending.clear
      end
      @thread.join(1) unless Thread.current == @thread
      # Free only after @closed is set and the pump has stopped: a late bearer-thread call (a WSS
      # run_link firing #link_down as its socket EOFs) now short-circuits in #with_node instead of
      # dereferencing a freed node.
      @node_lock.synchronize do
        next unless @node

        Hop::FFI.node_free(@node)
        @node = nil
      end
    end

    private

    def now_ms = (Time.now.to_f * 1000).to_i
    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def encode(value)
      case value
      when String then value.b
      when nil then "".b
      when Symbol then value.name.b
      else JSON.generate(value).b
      end
    end

    # ---- caller side ----
    def send_request(dst, service, method, body, waiter)
      with_node do |n|
        id = Hop::FFI.send_service_request(n, destination(n, dst), service, method, body)
        @pending[id] = waiter # under @node_lock, so #pump cannot route the response first
        id
      end || raise("endpoint is closed")
    end

    def destination(node, dst)
      return dst if dst.bytesize == 32

      dst.include?(":") ? Hop::FFI.learn_contact_code(node, dst) : Hop::FFI.from_b58(dst)
    end

    def wait_response(request_id, waiter, timeout, label)
      response = Timeout.timeout(timeout) { waiter.pop } # a Response, or CLOSED if #close woke us
      raise "endpoint is closed" if response.equal?(CLOSED)

      accepted = with_node { |n| Hop::FFI.accept_service_response(n, request_id) }
      raise "service response acceptance failed" unless accepted

      response
    rescue Timeout::Error
      @node_lock.synchronize do
        @pending.delete(request_id)
        @abandoned[request_id] = true
      end
      raise TimeoutError.new("#{label} timed out after #{timeout}s", request_id)
    end

    # Run a libhop call on the node under the reentrant lock, unless the endpoint has been closed (in
    # which case @node may already be freed, so we must not touch it). Returns nil when closed.
    def with_node
      @node_lock.synchronize do
        return nil if @closed

        yield @node
      end
    end

    def pump_loop(dt)
      until @closed
        begin
          pump
        rescue StandardError => e
          warn "hop pump error: #{e}"
        end
        sleep(dt)
      end
    end

    def pump
      outgoing = with_node do |n|
        Hop::FFI.tick(n, now_ms)
        out = Hop::FFI.drain_outgoing(n).map { |link, data| [@links[link], data] }
        dispatch(n, Hop::FFI.take_service_requests(n))
        Hop::FFI.take_service_responses(n).each { |_from, id, status, body| route_response(n, id, status, body) }
        out
      end
      outgoing&.each { |fn, data| fn&.call(data) }
    end

    # Every response passes through here, under @node_lock. A reply to a request this process gave up
    # on is accepted and dropped; one for an id it does not know stays queued in libhop.
    def route_response(node, request_id, status, body)
      if (waiter = @pending.delete(request_id))
        waiter.push(Response.new(status, body))
      elsif @abandoned.key?(request_id) && Hop::FFI.accept_service_response(node, request_id)
        @abandoned.delete(request_id)
      end
    end

    # ---- serving side ----
    # libhop surfaces a request on every poll until it is accepted, so this runs under @node_lock and
    # skips the ones already in hand.
    def dispatch(node, requests)
      now = monotonic
      requests.each do |from, id, service, method, args|
        exchange = @inflight[id]
        if exchange
          next if exchange.running || now < exchange.not_before
        else
          handler, wants_reply = @handlers[service]
          unless handler
            refuse_unknown(node, from, id, now)
            next
          end
          @unmatched.delete(id)
          request = Request.new(Hop::FFI.to_b58(from), from, service, method, args, id)
          exchange = @inflight[id] = Exchange.new(request, handler, wants_reply, 0, false, 0.0, false)
        end
        exchange.running = true
        @jobs.push(exchange)
      end
      forget_vanished(requests) unless @unmatched.empty? && @inflight.empty?
    end

    def refuse_unknown(node, from, request_id, now)
      return if @handlers.empty?
      return if now - (@unmatched[request_id] ||= now) < UNKNOWN_SERVICE_AFTER

      @unmatched.delete(request_id)
      send_response(node, from, request_id, 404, NO_SUCH_SERVICE.b)
    end

    # Drop bookkeeping for requests libhop no longer holds (expired, or a sibling replica took them).
    def forget_vanished(requests)
      held = requests.to_h { |request| [request[1], true] }
      @unmatched.delete_if { |id, _| !held[id] }
      @inflight.delete_if { |id, exchange| !exchange.running && !held[id] }
    end

    def work
      while (exchange = @jobs.pop) # nil once #close has closed the queue
        begin
          run(exchange)
        rescue StandardError => e
          warn "hop worker error: #{e.class}: #{e.message}"
        end
      end
    end

    def run(exchange)
      return if @closed

      request = exchange.request
      handler = exchange.handler
      if exchange.wants_reply
        handler.call(request, ->(status, body = "") { answer(exchange, status, body) })
      else
        value = handler.lambda? && handler.arity.zero? ? handler.call : handler.call(request)
        answer(exchange, value.nil? ? 204 : 200, value)
      end
    rescue StandardError, ScriptError, SystemStackError => e
      failed(exchange, e)
    else
      with_node do |n|
        Hop::FFI.accept_service_request(n, request.request_id) # a no-op if the reply accepted it
        @inflight.delete(request.request_id)
      end
    end

    # The first reply wins: a later one raises and sends nothing. False if nothing could be sent.
    def answer(exchange, status, body)
      request = exchange.request
      with_node do |n|
        if exchange.replied
          raise AlreadyReplied, "hops://#{request.service}/#{request.method} was already answered"
        end

        begin
          bytes = encode(body)
        rescue StandardError, SystemStackError => e
          warn "hop: the reply to hops://#{request.service}/#{request.method} cannot be encoded: " \
               "#{e.class}: #{e.message}"
          status = 500
          bytes = HANDLER_FAILED.b
        end
        sent = send_response(n, request.from_bytes, request.request_id, status, bytes)
        exchange.replied = true
        sent
      end || false
    end

    # Sending a response also accepts the request. One libhop refuses (too large) must not leave the
    # request queued for another run, so the caller gets a 500 instead.
    def send_response(node, to, request_id, status, body)
      return true if Hop::FFI.send_service_response(node, to, request_id, status, body)

      warn "hop: libhop refused a #{body.bytesize}-byte reply"
      Hop::FFI.send_service_response(node, to, request_id, 500, HANDLER_FAILED.b) ||
        Hop::FFI.accept_service_request(node, request_id)
      false
    end

    def failed(exchange, error)
      request = exchange.request
      attempt = nil
      with_node do |n|
        attempt = exchange.attempts += 1
        if !exchange.replied && attempt < ATTEMPTS
          exchange.not_before = attempt == 1 ? 0.0 : monotonic + RETRY_AFTER
          exchange.running = false # still queued in libhop; a later pump runs it again
        else
          answer(exchange, 500, HANDLER_FAILED) unless exchange.replied
          Hop::FFI.accept_service_request(n, request.request_id)
          @inflight.delete(request.request_id)
        end
      end
      return unless attempt

      warn "hop: handler for hops://#{request.service}/#{request.method} failed " \
           "(attempt #{attempt} of #{ATTEMPTS}): #{error.class}: #{error.message}"
    end
  end
end
