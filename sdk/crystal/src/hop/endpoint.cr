require "json"
require "openssl"
require "set"
require "./ffi"

module Hop
  # No reply arrived in time. The request is NOT cancelled: it may still be delivered and answered, and
  # `request_id` (32 bytes) is the id that answer comes back under.
  class TimeoutError < Exception
    getter request_id : Bytes

    def initialize(@request_id : Bytes, message : String)
      super(message)
    end
  end

  # A request takes one reply, and this one already had it.
  class AlreadyReplied < Exception
    def initialize
      super("this request was already replied to")
    end
  end

  # :nodoc: Bytes and text go as they are, nil is empty, anything else is sent as JSON.
  def self.encode(value) : Bytes
    case value
    when Bytes  then value
    when String then value.to_slice
    when Nil    then Bytes.empty
    else             value.to_json.to_slice
    end
  end

  # An inbound service request. `from` is the cryptographically verified sender identity (base58).
  record Request, from : String, from_bytes : Bytes, service : String, method : String, args : Bytes, request_id : Bytes = Bytes.empty do
    def text : String
      String.new(args)
    end

    def json : JSON::Any
      JSON.parse(text)
    end
  end

  # The callable handed to an `on` handler: `reply.call(status, body)`. Sealing a response is a new
  # addressed message back to the request's caller (it may arrive later, even after a restart). A
  # request takes one reply: a second `call` raises `AlreadyReplied`.
  class Reply
    FAILED = "the handler failed"

    def initialize(@endpoint : Endpoint, @to : Bytes, @request_id : Bytes)
      @replied = Atomic(Int32).new(0)
    end

    # Whether the one reply has been used.
    def sent? : Bool
      @replied.get == 1
    end

    # A String or Bytes *body* is sent as it is, anything else as JSON. A body that cannot be encoded,
    # or that libhop refuses, reaches the caller as a 500.
    def call(status : Int, body = "") : Nil
      code = status.to_u16
      raise AlreadyReplied.new unless claim?
      begin
        bytes = Hop.encode(body)
      rescue ex
        STDERR.puts "hop reply could not be encoded: #{ex.message}"
        send_failure
      else
        return unless @endpoint.send_response(@to, @request_id, code, bytes) == false
        STDERR.puts "hop reply refused by libhop (#{bytes.size} bytes)"
        send_failure
      end
    end

    # :nodoc: What the block returned. A body is a 200 and nil is a 204. Anything else (a Fiber, a
    # Channel, this Reply) sends nothing, so a handler can answer later.
    def returned(value) : Nil
      return if sent?
      case value
      when Nil
        call(204)
      when String, Bytes, NamedTuple, Hash, JSON::Any, JSON::Serializable
        call(200, value)
      end
    end

    # :nodoc: Every attempt failed. The exception text stays here.
    def fail : Nil
      send_failure if claim?
    end

    private def claim? : Bool
      @replied.swap(1) == 0
    end

    private def send_failure : Nil
      @endpoint.send_response(@to, @request_id, 500_u16, FAILED.to_slice)
    end
  end

  # Receive Hop messages in Crystal with a Sinatra/Rails-shaped surface, over the libhop C ABI.
  #
  #   hop = Hop::Endpoint.new
  #   hop.on("time") { Time.utc.to_rfc3339 }                       # return the reply
  #   hop.on("acme/orders") { |req, reply| reply.call(201, "ok") } # req.from is VERIFIED
  #
  # Semantics: inbound is a durable store-and-forward consume; a reply is a new addressed message that
  # may arrive later. The DX is HTTP-shaped; delivery is delay-tolerant. core is poll-model, so the
  # endpoint runs a background pump FIBER (spawned; the node is thread-safe). Default runtime is single
  # fiber-scheduled thread; a reentrant Mutex still guards the node so #close can free it safely even
  # under `-Dpreview_mt`.
  class Endpoint
    # How long a request for a service nobody registered waits before it is answered 404. It covers
    # handlers registered just after a restart.
    UNMATCHED_AFTER_MS = 2_000_u64

    @node : Void*

    def initialize(
      secret : Bytes? = nil,
      db_path : String? = nil,
      db_key : Bytes? = nil,
      app_secret : Bytes? = nil,
      tick_ms : Int32 = 50,
      cluster : String | Bytes | Nil = nil,
      quorum : Int? = nil,
    )
      Hop::FFI.assert_abi!
      if secret && secret.size != 32
        raise ArgumentError.new("identity key must be exactly 32 bytes, got #{secret.size}")
      end
      if db_path
        @node = if db_key
                  Hop::FFI.node_open_keyed(db_path, secret, app_secret, db_key)
                else
                  Hop::FFI.node_open(db_path, secret, app_secret)
                end
      else
        @node = secret ? Hop::FFI.node_with_secret(secret) : Hop::FFI.node_new
      end
      Hop::FFI.tick(@node, now_ms)
      Hop::FFI.publish_prekey(@node)
      @handlers = {} of String => Proc(Request, Reply, Nil)
      @links = {} of UInt64 => Proc(Bytes, Nil)
      @pending = {} of Bytes => Channel({UInt16, Bytes})
      @expired = Set(Bytes).new          # requests this process gave up waiting on
      @running = Set(Bytes).new          # requests whose handler has not finished
      @unmatched = {} of Bytes => UInt64 # request id => when it was first seen with no handler
      @closers = [] of Proc(Nil)
      @node_lock = Mutex.new(:reentrant) # serializes every libhop call on @node vs. #close
      @closed = false
      @tick = tick_ms.milliseconds
      cluster(cluster) if cluster      # dedup across sibling replicas (same identity, no shared store)
      cluster_quorum(quorum) if quorum # TTL-based visibility threshold; not consensus
      spawn pump_loop
    end

    def address : String
      Hop::FFI.to_b58(address_bytes)
    end

    def address_bytes : Bytes
      with_node { |n| Hop::FFI.address(n) } || raise "endpoint is closed"
    end

    def legacy_address_bytes : Bytes
      with_node { |n| Hop::FFI.legacy_address(n) } || raise "endpoint is closed"
    end

    def contact_code : String
      with_node { |n| Hop::FFI.contact_code(n) } || raise "endpoint is closed"
    end

    def learn_contact_code(code : String) : Bytes
      with_node { |n| Hop::FFI.learn_contact_code(n, code) } || raise "endpoint is closed"
    end

    def resolve_address(address : Bytes) : Bytes
      with_node { |n| Hop::FFI.resolve_address(n, address) } || raise "endpoint is closed"
    end

    def poll_identity_events : Array(Hop::FFI::IdentityEvent)
      with_node { |n| Hop::FFI.poll_identity_events(n) } || raise "endpoint is closed"
    end

    def accept_identity_event(id : Bytes) : Bool
      with_node { |n| Hop::FFI.accept_identity_event(n, id) } || false
    end

    def persistent? : Bool
      with_node { |n| Hop::FFI.node_is_persistent(n) } || false
    end

    def encrypted? : Bool
      with_node { |n| Hop::FFI.node_is_encrypted(n) } || false
    end

    def accept_service_request(request_id : Bytes) : Bool
      with_node { |n| Hop::FFI.accept_service_request(n, request_id) } || false
    end

    def reject_service_request(request_id : Bytes) : Bool
      with_node { |n| Hop::FFI.reject_service_request(n, request_id) } || false
    end

    def cluster_mark_done(from : Bytes, request_id : Bytes) : Nil
      with_node { |n| Hop::FFI.cluster_mark_done(n, from, request_id) }
    end

    def cluster_would_drop(from : Bytes, request_id : Bytes) : Bool
      with_node { |n| Hop::FFI.cluster_would_drop(n, from, request_id) } || false
    end

    # Join the endpoint cluster so sibling replicas (same identity, no shared datastore) each handle a
    # given request once. A String is a passphrase (interops with the standalone service's
    # HOP_CLUSTER_SECRET); a 32-byte Bytes is a raw secret. Dedup then applies transparently.
    def cluster(secret_or_passphrase : String | Bytes) : self
      case secret_or_passphrase
      in String
        with_node { |n| Hop::FFI.cluster_join_passphrase(n, secret_or_passphrase.to_slice) }
      in Bytes
        raise ArgumentError.new("cluster secret must be 32 bytes") unless secret_or_passphrase.size == 32
        with_node { |n| Hop::FFI.cluster_join(n, secret_or_passphrase) }
      end
      self
    end

    # Live replica count (self + peers within the membership TTL); 1 if not clustered.
    def cluster_members : UInt32
      with_node { |n| Hop::FFI.cluster_members(n) } || 0_u32
    end

    # Require at least *min* live cluster members visible before this replica will process a request
    # using a TTL-based visibility threshold. This is a conservative failover heuristic, not consensus
    # or an at-most-once guarantee. 0 or 1 disables it. Returns self.
    def cluster_quorum(min : Int) : self
      with_node { |n| Hop::FFI.cluster_set_quorum(n, min.to_u32) }
      self
    end

    # ---- §19 relay pool ----
    #
    # PLAT-003: the four calls the v4 -> v5 ABI bump this SDK pins was taken for. No C-ABI wrapper
    # bound them, so a host built on the published SDKs had no way to reach the pool and retried one
    # fixed relay URL forever, the exact failure §19 exists to remove.

    # Offer a relay endpoint to the pool. *configured* marks an operator/user choice, which a gossiped
    # endpoint can never demote. Returns true if the endpoint is now pooled.
    def relay_add(url : String, configured : Bool = true) : Bool
      with_node { |n| Hop::FFI.relay_add(n, url, configured) } || false
    end

    # The relay to dial right now, or nil when there is nothing dialable. nil with a non-zero
    # `relay_pool` total is the degraded "every candidate is backed off" state (wait and retry, this
    # endpoint is not offline); nil with a zero total is an empty pool.
    def relay_next : String?
      with_node { |n| Hop::FFI.relay_next(n) }
    end

    # Feed a dial outcome back to the pool. A success clears that endpoint's failure history; failures
    # back it off exponentially and always eventually recover. Returns self.
    def relay_report(url : String, ok : Bool) : self
      with_node { |n| Hop::FFI.relay_report(n, url, ok) }
      self
    end

    # {total pooled endpoints, how many are dialable right now}.
    def relay_pool : Tuple(Int32, Int32)
      with_node { |n| Hop::FFI.relay_pool(n) } || {0, 0}
    end

    # Register a receiver for a hops:// service. The block gets (req, reply) and may take only `req`.
    #
    # * Return the reply: a String, Bytes, NamedTuple, Hash, JSON::Any or JSON::Serializable is a 200
    #   (the last four as JSON), and nil is a 204.
    # * Or call `reply.call(status, body)` for another status. The first reply wins.
    # * To reply later, `spawn` it, or end the block with `reply`: any other return value sends
    #   nothing.
    #
    # Each request runs once, in its own fiber, so a block may sleep or call #request. A block that
    # raises gets 3 attempts (at once, next tick, 1 s later), then the caller gets a 500.
    def on(service : String, &block : Request, Reply -> T) : self forall T
      with_node { |n| Hop::FFI.subscribe(n, service) }
      @handlers[service] = ->(request : Request, reply : Reply) do
        reply.returned(block.call(request, reply))
        nil
      end
      self
    end

    # The idiomatic Crystal/Go alternative to a block handler: receive verified requests for `service`
    # on a Channel and reply from your own fiber (a long-running server usually reads it in a loop, or
    # `select`s over several services). Same delivery, just channels instead of a callback.
    #
    #   orders = hop.channel("acme/orders")
    #   spawn do
    #     loop do
    #       req, reply = orders.receive
    #       reply.call(201, req.text)
    #     end
    #   end
    def channel(service : String, buffer : Int32 = 32) : Channel({Request, Reply})
      ch = Channel({Request, Reply}).new(buffer)
      on(service) do |req, reply|
        ch.send({req, reply})
        reply # sends nothing: whoever reads the channel answers
      end
      ch
    end

    # Call a service on a remote endpoint and return {status, body}. Blocks the calling fiber until the
    # response returns (delay-tolerant). `dst` is a contact code, a base58 address or the 32 raw bytes.
    # `args` that are not a String or Bytes are sent as JSON. Any status, 404 and 500 included, is a
    # response; no reply within `timeout` raises `TimeoutError`.
    def request(dst : String | Bytes, service : String, method : String,
                args = "", timeout : Time::Span = 15.seconds) : {UInt16, Bytes}
      payload = Hop.encode(args)
      ch = Channel({UInt16, Bytes}).new(1)
      id = send_request(address_of(dst), service, method, payload, ch)
      await_response(id, ch, timeout) ||
        raise TimeoutError.new(id, "hops://#{service}/#{method} timed out after #{timeout}")
    end

    # Sign a self-certifying reachability record for this endpoint's address bound to `endpoint`.
    def sign_reach(endpoint : String, ttl_secs : UInt32 = 3600_u32) : Bytes
      with_node { |n| Hop::FFI.sign_reach(n, endpoint, ttl_secs) } || raise "endpoint is closed"
    end

    def sign_tls_reach(endpoint : String, ttl_secs : UInt32 = 3600_u32) : Bytes
      with_node { |n| Hop::FFI.sign_tls_reach(n, endpoint, ttl_secs) } || raise "endpoint is closed"
    end

    # Start an HTTPS server (WSS bearer at /_hop + /.well-known/hop) IN ONE CALL. `public_url` is where
    # senders reach it, e.g. "wss://myaddress.com/_hop". Returns the HTTP::Server (already listening).
    def attach(port : Int32, tls : OpenSSL::SSL::Context::Server, public_url : String,
               ttl_secs : UInt32 = 3600_u32, host : String = "0.0.0.0")
      Hop::WssBearer.serve(self, port, tls, public_url, ttl_secs, host)
    end

    # Resolve a base HTTPS URL to a verified endpoint, dial its WSS, and return the reachable address
    # (then use #request). Set insecure_tls: true only for a dev/self-signed cert.
    def dial_by_name(base_url : String, insecure_tls : Bool = false) : String
      info = Hop::Discovery.resolve(base_url, insecure_tls)
      address = (code = info[:contact_code]) ? Hop::FFI.to_b58(learn_contact_code(code)) : info[:address]
      Hop::WssBearer.dial(self, info[:wss_url], insecure_tls)
      address
    end

    # Register a teardown hook (e.g. a bearer's listening socket). #close runs these before freeing the
    # node so bearer fibers unblock and exit. If already closed, the hook fires immediately.
    def register_closer(&block : -> Nil) : Nil
      run_now = @node_lock.synchronize { @closed ? true : (@closers << block; false) }
      block.call if run_now
    end

    # ---- bearer seam (called from bearer fibers) ----
    def register_link(link : UInt64, role : Symbol, send_fn : Bytes -> Nil) : Nil
      with_node do |n|
        @links[link] = send_fn
        Hop::FFI.connected(n, link, role == :dialer)
      end
    end

    def deliver(link : UInt64, data : Bytes) : Nil
      with_node { |n| Hop::FFI.received(n, link, data) }
    end

    def link_down(link : UInt64) : Nil
      with_node do |n|
        @links.delete(link)
        Hop::FFI.disconnected(n, link)
      end
    end

    # Internal: seal a hops:// response (used by Reply). false: libhop refused it. nil: closed.
    protected def send_response(to : Bytes, request_id : Bytes, status : UInt16, body : Bytes) : Bool?
      with_node { |n| Hop::FFI.send_service_response(n, to, request_id, status, body) }
    end

    def close : Nil
      already = @node_lock.synchronize do
        next true if @closed
        @closed = true
        false
      end
      return if already

      @closers.each { |c| c.call rescue nil } # unblock bearer accept/read fibers so they exit
      # Wake any in-flight request waiters so they fail fast instead of blocking their full timeout:
      # closing the channel makes their `ch.receive` raise Channel::ClosedError (rescued in #request).
      @node_lock.synchronize do
        @pending.each_value(&.close)
        @pending.clear
      end
      # Free only after @closed is set: a late bearer-fiber call (a WSS run firing #link_down as its
      # socket closes) now short-circuits in #with_node instead of dereferencing a freed node.
      @node_lock.synchronize do
        return if @node.null?
        Hop::FFI.node_free(@node)
        @node = Pointer(Void).null
      end
    end

    private def now_ms : UInt64
      Time.utc.to_unix_ms.to_u64
    end

    private def address_of(dst : String | Bytes) : Bytes
      return dst if dst.is_a?(Bytes)
      dst.includes?(':') ? learn_contact_code(dst) : Hop::FFI.from_b58(dst) # base58 has no ':'
    end

    # Send + register the waiter under @node_lock so #pump (which also holds it) cannot deliver the
    # response before @pending knows to route it.
    private def send_request(dst : Bytes, service : String, method : String, args : Bytes,
                             waiter : Channel({UInt16, Bytes})) : Bytes
      id = with_node do |n|
        sent = Hop::FFI.send_service_request(n, dst, service, method, args)
        @pending[sent] = waiter
        sent
      end
      id || raise "endpoint is closed"
    end

    # Wait for the response to `id` and accept it. nil: it did not come in time.
    private def await_response(id : Bytes, waiter : Channel({UInt16, Bytes}),
                               timeout : Time::Span) : {UInt16, Bytes}?
      response = nil
      select
      when response = waiter.receive
      when timeout(timeout)
        gave_up = @node_lock.synchronize do
          next false unless @pending.delete(id)
          @expired << id
          true
        end
        return nil if gave_up
        response = waiter.receive # the pump delivered it as the timer fired
      end
      accepted = with_node { |n| Hop::FFI.accept_service_response(n, id) }
      raise "service response acceptance failed" unless accepted
      response
    rescue Channel::ClosedError
      # #close closed our waiter channel: fail fast instead of blocking the full timeout.
      raise "endpoint is closed"
    end

    # Every response goes through here. One nobody here gave up on stays queued in the node; one that
    # is late for a request this process timed out on is accepted and dropped.
    private def route_response(id : Bytes, status : UInt16, body : Bytes) : Nil
      @node_lock.synchronize do
        if waiter = @pending.delete(id)
          waiter.send({status, body}) # buffered, never blocks
        elsif @expired.delete(id)
          with_node { |n| Hop::FFI.accept_service_response(n, id) }
        end
      end
    end

    # Start a fiber for each request that has a handler and none running, and answer the ones whose
    # service nobody registered. A request stays queued in the node until it is accepted.
    private def dispatch_requests : Nil
      with_node do |n|
        Hop::FFI.take_service_requests(n).each do |(frm, rid, service, method, args)|
          next if @running.includes?(rid)
          if handler = @handlers[service]?
            @unmatched.delete(rid)
            @running << rid
            request = Request.new(Hop::FFI.to_b58(frm), frm, service, method, args, rid)
            spawn serve(handler, request, Reply.new(self, frm, rid))
          elsif !@handlers.empty?
            now = now_ms
            next if now < (@unmatched[rid] ||= now) + UNMATCHED_AFTER_MS
            @unmatched.delete(rid)
            Reply.new(self, frm, rid).call(404, "no such service")
            Hop::FFI.accept_service_request(n, rid)
          end
        end
      end
    end

    # One request's fiber. A handler that raises runs again on the next tick and once more 1 s later;
    # the request is accepted when the handler returns, replies, or has used all three.
    private def serve(handler : Proc(Request, Reply, Nil), request : Request, reply : Reply) : Nil
      attempts = 0
      loop do
        begin
          handler.call(request, reply)
          break
        rescue ex
          STDERR.puts "hop handler error (#{request.service}): #{ex.message}"
          break if reply.sent?
          attempts += 1
          if attempts == 3
            reply.fail
            break
          end
          sleep(attempts == 1 ? @tick : 1.second)
          return if @closed # still queued, so the next process runs it
        end
      end
      accept_service_request(request.request_id)
    ensure
      @node_lock.synchronize { @running.delete(request.request_id) }
    end

    # Run a libhop call on the node under the reentrant lock, unless the endpoint has been closed (in
    # which case @node may already be freed, so we must not touch it). Returns nil when closed.
    private def with_node(&)
      @node_lock.synchronize do
        return nil if @closed
        yield @node
      end
    end

    private def pump_loop : Nil
      until @closed
        begin
          pump
        rescue ex
          STDERR.puts "hop pump error: #{ex.message}"
        end
        sleep @tick
      end
    end

    private def pump : Nil
      # Collect under the lock (fast C calls, no IO); do bearer IO + user handlers OUTSIDE it so a
      # slow socket write or handler never blocks #close or another link.
      outgoing = with_node { |n| Hop::FFI.tick(n, now_ms); Hop::FFI.drain_outgoing(n) }
      return unless outgoing
      outgoing.each { |(link, data)| (fn = @links[link]?) && fn.call(data) }

      dispatch_requests

      responses = with_node { |n| Hop::FFI.take_service_responses(n) }
      return unless responses
      responses.each { |(_frm, for_id, status, body)| route_response(for_id, status, body) }
    end
  end
end
