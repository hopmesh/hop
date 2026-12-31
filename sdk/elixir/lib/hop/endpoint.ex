defmodule Hop.Request do
  @moduledoc "An inbound service request. `from` is the cryptographically verified sender identity."
  defstruct [:from, :from_bytes, :service, :method, :args, :request_id]

  @type t :: %__MODULE__{
          from: String.t(),
          from_bytes: binary(),
          service: String.t(),
          method: String.t(),
          args: binary(),
          request_id: binary()
        }
end

defmodule Hop.Endpoint do
  @moduledoc """
  Receive Hop messages in Elixir with a Phoenix/Plug-shaped surface, over hop-core (via Rustler).

      alias Hop.{Endpoint, TcpBearer}

      {:ok, server} = Endpoint.start_link()
      Endpoint.on(server, "time", fn _req -> DateTime.utc_now() end)
      {:ok, _} = TcpBearer.listen(server, 9944)   # reachable by any device
      IO.puts(Endpoint.contact_code(server))      # callers pass this to request/6

  Semantics: inbound is a durable store-and-forward consume, and a reply is a new addressed message
  that may arrive later. The DX is HTTP-shaped; delivery is delay-tolerant. core is poll-model, so
  this GenServer runs a pump on a timer. Each request is handled in its own monitored process, so a
  slow handler does not stall the pump and a handler may itself call `request/6`.
  """
  use GenServer
  require Logger
  alias Hop.Native

  @max_attempts 3
  # Delay before the attempt that follows the n-th failure: next pump tick, then one second.
  @retry_delay_ms %{1 => 0, 2 => 1_000}
  @unmatched_grace_ms 2_000
  # Core can hold a request 24 hours waiting for the peer's key and then 24 hours on the wire: no
  # reply can arrive for one older than this.
  @request_lifetime_ms 172_800_000
  # The longest delay an Erlang timer takes.
  @max_timeout_ms 4_294_967_295
  @handler_failed "the handler failed"
  @no_such_service "no such service"

  # ---- public API ----
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc """
  Register a handler for a hops:// service. It runs in its own process, once per request.

    * `fn request -> body end`: the returned value is a 200 reply. `nil` or `:ok` is a 204 with an
      empty body.
    * `fn request, reply -> ... end`: call `reply.(status, body)`, now or later from any process.
      The return value is ignored. Only the first reply is sent; `reply` returns `false` for every
      later one, and when the reply could not be sent.

  A body is a binary (sent as is) or a value `Jason` can encode. A handler that raises, throws,
  exits or dies is tried #{@max_attempts} times, after which the caller gets a 500 with the body
  `#{@handler_failed}`. A body that cannot be encoded is that 500 at once. A request for a service
  nobody registered gets a 404 after two seconds, once at least one handler exists.
  """
  def on(pid, service, fun) when is_function(fun, 1) or is_function(fun, 2),
    do: GenServer.call(pid, {:on, service, fun})

  @doc "This endpoint's base58 address (publish this, or its HNS name)."
  def address(pid), do: GenServer.call(pid, :address)
  def legacy_address(pid), do: GenServer.call(pid, :legacy_address)
  def contact_code(pid), do: GenServer.call(pid, :contact_code)
  def learn_contact_code(pid, code), do: GenServer.call(pid, {:learn_contact_code, code})

  @doc """
  Call a service on a remote endpoint and wait for the reply.

  `dst` is the server's contact code, or its base58 or raw 32-byte address once that code has been
  learned. `args` is a binary (sent as is) or a value `Jason` can encode.

  Returns `{:ok, status, body}` for any reply, including 404 and 500. After `timeout` milliseconds
  it returns `{:error, {:timeout, request_id}}`; the request is **not** cancelled and may still be
  delivered and handled. Anything else is `{:error, reason}` and nothing was sent, except
  `{:error, :closed}`, which the endpoint also returns when it stops while you are waiting.

  `timeout` is `:infinity` or an integer from 0 to #{@max_timeout_ms}. Anything else raises in the
  caller, before anything is sent.
  """
  def request(pid, dst, service, method, args \\ "", timeout \\ 15_000)
      when timeout == :infinity or timeout in 0..@max_timeout_ms do
    case encode(args) do
      {:ok, bytes} ->
        GenServer.call(pid, {:request, dst, service, method, bytes, timeout}, :infinity)

      {:error, why} ->
        {:error, {:encode, why}}
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal, :shutdown] ->
      {:error, :closed}

    :exit, {{:shutdown, _}, {GenServer, :call, _}} ->
      {:error, :closed}
  end

  def close(pid), do: GenServer.stop(pid)

  @doc "Returns true if this endpoint is backed by persistent storage."
  def persistent?(pid), do: GenServer.call(pid, :is_persistent)

  @doc "Returns true if this endpoint's persistent storage is encrypted."
  def encrypted?(pid), do: GenServer.call(pid, :is_encrypted)

  @doc "Durably accept a service request by its 32-byte request id."
  def accept_service_request(pid, request_id),
    do: GenServer.call(pid, {:accept_service_request, request_id})

  @doc "Reject a service request without ACK so it can be retried."
  def reject_service_request(pid, request_id),
    do: GenServer.call(pid, {:reject_service_request, request_id})

  @doc "Mark a request as done in the cluster dedup table."
  def cluster_mark_done(pid, from, request_id),
    do: GenServer.call(pid, {:cluster_mark_done, from, request_id})

  @doc "Check if a request would be dropped by the cluster dedup table."
  def cluster_would_drop(pid, from, request_id),
    do: GenServer.call(pid, {:cluster_would_drop, from, request_id})

  @doc "Sign a self-certifying reachability record for this endpoint's address bound to `endpoint`."
  def sign_reach(pid, endpoint, ttl_secs \\ 3600),
    do: GenServer.call(pid, {:sign_reach, endpoint, ttl_secs})

  def sign_tls_reach(pid, endpoint, ttl_secs \\ 3600),
    do: GenServer.call(pid, {:sign_tls_reach, endpoint, ttl_secs})

  @doc """
  Wire this endpoint into an HTTPS server IN ONE CALL: the WSS bearer at /_hop and the /.well-known/hop
  discovery responder, on `port` with `ssl_opts` (an `:ssl` server config). `public_url` is where
  senders reach it, e.g. "wss://myaddress.com/_hop". Returns the listen socket.
  """
  def attach(pid, port, ssl_opts, public_url, ttl_secs \\ 3600) do
    Hop.WssBearer.listen(pid, port, ssl_opts, public_url, ttl_secs)
  end

  @doc """
  Resolve a base HTTPS URL to a verified endpoint, dial its WSS, and return the reachable address
  (then use request/6). `insecure_tls: true` only for a dev/self-signed cert.
  """
  def dial_by_name(pid, base_url, opts \\ []) do
    {address, wss_url, code} = Hop.Discovery.resolve_with_contact(base_url, opts)
    address = if code, do: Hop.Native.to_b58(learn_contact_code(pid, code)), else: address

    ssl_opts =
      if Keyword.get(opts, :insecure_tls, false),
        do: [verify: :verify_none],
        else: [verify: :verify_peer, cacerts: :public_key.cacerts_get()]

    {:ok, _sock} = Hop.WssBearer.dial(pid, wss_url, ssl_opts)
    address
  end

  # ---- bearer seam (used by Hop.TcpBearer) ----
  def register_link(pid, link, role, send_fun),
    do: GenServer.call(pid, {:register_link, link, role, send_fun})

  def deliver(pid, link, bytes), do: GenServer.cast(pid, {:deliver, link, bytes})
  def link_down(pid, link), do: GenServer.cast(pid, {:link_down, link})

  # ---- GenServer ----
  @impl true
  def init(opts) do
    secret = opts[:key] || opts[:secret]
    app_secret = opts[:app_secret]
    db_path = opts[:db_path]
    db_key = opts[:db_key]

    node =
      cond do
        db_path != nil and db_key != nil ->
          Native.open_persistent_keyed(db_path, secret, app_secret, db_key)

        db_path != nil ->
          Native.open_persistent(db_path, secret, app_secret)

        secret != nil ->
          Native.open_with_secret(secret)

        true ->
          Native.open_ephemeral()
      end

    Native.tick(node, now())
    Native.publish_prekey(node)

    # Cluster with sibling replicas (same identity, no shared datastore) if a passphrase is given: dedup
    # then applies transparently to inbound requests. Interops with the service's HOP_CLUSTER_SECRET.
    if opts[:cluster], do: Native.cluster_join_passphrase(node, opts[:cluster])

    # TTL-based visibility threshold and conservative failover heuristic; not consensus or an
    # at-most-once guarantee. 0 or 1 disables it.
    if opts[:quorum], do: Native.cluster_quorum(node, opts[:quorum])
    {:ok, _} = :timer.send_interval(opts[:tick_ms] || 50, :pump)

    {:ok,
     %{
       node: node,
       handlers: %{},
       links: %{},
       # request_id => {caller, timer} for callers still waiting
       pending: %{},
       # request_id => expiry timer, for responses to drop: the caller gave up in this process, or
       # core could not yet remove a response that was delivered
       late: %{},
       accept_response: &Native.accept_service_response/2,
       # {from, request_id} => %{state, failures, replied} for requests core still holds
       requests: %{},
       # monitor ref => {from, request_id} for running handlers
       running: %{}
     }}
  end

  @impl true
  def handle_call({:on, service, fun}, _from, st) do
    Native.subscribe(st.node, service)
    {:reply, :ok, %{st | handlers: Map.put(st.handlers, service, fun)}}
  end

  def handle_call(:address, _from, st), do: {:reply, Native.to_b58(Native.address(st.node)), st}
  def handle_call(:legacy_address, _from, st), do: {:reply, Native.legacy_address(st.node), st}
  def handle_call(:contact_code, _from, st), do: {:reply, Native.contact_code(st.node), st}

  def handle_call({:learn_contact_code, code}, _from, st),
    do: {:reply, Native.learn_contact_code(st.node, code), st}

  def handle_call({:sign_tls_reach, endpoint, ttl}, _from, st),
    do: {:reply, Native.sign_tls_reach_record(st.node, endpoint, ttl), st}

  def handle_call({:sign_reach, endpoint, ttl}, _from, st),
    do: {:reply, Native.sign_reach_record(st.node, endpoint, ttl), st}

  def handle_call(:is_persistent, _from, st),
    do: {:reply, Native.is_persistent(st.node), st}

  def handle_call(:is_encrypted, _from, st),
    do: {:reply, Native.is_encrypted(st.node), st}

  def handle_call({:accept_service_request, request_id}, _from, st),
    do: {:reply, Native.accept_service_request(st.node, request_id), st}

  def handle_call({:reject_service_request, request_id}, _from, st),
    do: {:reply, Native.reject_service_request(st.node, request_id), st}

  def handle_call({:cluster_mark_done, from, request_id}, _from, st) do
    Native.cluster_mark_done(st.node, from, request_id)
    {:reply, :ok, st}
  end

  def handle_call({:cluster_would_drop, from, request_id}, _from, st),
    do: {:reply, Native.cluster_would_drop(st.node, from, request_id), st}

  def handle_call({:register_link, link, role, send_fun}, _from, st) do
    Native.connected(st.node, link, role == :dialer)
    {:reply, :ok, %{st | links: Map.put(st.links, link, send_fun)}}
  end

  def handle_call({:request, dst, service, method, args, timeout}, from, st) do
    case send_request(st.node, dst, service, method, args) do
      {:ok, req_id} -> {:noreply, await(st, req_id, from, timeout)}
      {:error, reason} -> {:reply, {:error, reason}, st}
    end
  end

  # The one place a handler's reply is claimed: a handler that dies before getting here has not
  # replied, so it is retried.
  def handle_call({:respond, {from, req_id, replied}, status, body}, _from, st),
    do: {:reply, claim(replied) and respond(st.node, from, req_id, status, body), st}

  @impl true
  def handle_cast({:deliver, link, bytes}, st) do
    Native.received(st.node, link, bytes)
    {:noreply, st}
  end

  def handle_cast({:link_down, link}, st) do
    Native.disconnected(st.node, link)
    {:noreply, %{st | links: Map.delete(st.links, link)}}
  end

  @impl true
  def handle_info(:pump, st) do
    Native.tick(st.node, now())

    # outbound frames -> the owning bearer
    for {link, bytes} <- Native.drain_outgoing(st.node) do
      case st.links[link] do
        nil -> :ok
        send_fun -> send_fun.(bytes)
      end
    end

    st = dispatch_requests(st)

    # inbound responses -> resolve pending callers
    st =
      Enum.reduce(Native.take_service_responses(st.node), st, fn {_from, for_id, status, body},
                                                                 acc ->
        route_response(acc, for_id, status, body)
      end)

    {:noreply, st}
  end

  def handle_info({:request_timeout, req_id}, st) do
    case Map.pop(st.pending, req_id) do
      {nil, _} ->
        {:noreply, st}

      {{caller, _timer}, pending} ->
        GenServer.reply(caller, {:error, {:timeout, req_id}})
        {:noreply, mark_late(%{st | pending: pending}, req_id)}
    end
  end

  def handle_info({:forget_late, req_id}, st), do: {:noreply, unmark_late(st, req_id)}

  # A handler process ended. It exits with `{:shutdown, outcome}`; any other reason means it was
  # killed (or took a linked crash), which counts as a failed attempt.
  def handle_info({:DOWN, ref, :process, _pid, reason}, st) do
    {key, running} = Map.pop!(st.running, ref)

    outcome =
      case reason do
        {:shutdown, :ok} -> :ok
        {:shutdown, {:failed, text}} -> {:failed, text}
        other -> {:failed, "handler process died: #{inspect(other)}"}
      end

    {entry, requests} = Map.pop!(st.requests, key)
    entry = finish_attempt(st.node, key, entry, outcome)
    {:noreply, %{st | running: running, requests: Map.put(requests, key, entry)}}
  end

  @impl true
  def terminate(_reason, st) do
    # Unblock any in-flight callers on close so they fail fast instead of waiting out their timeout.
    for {_rid, {caller, _timer}} <- st.pending, do: GenServer.reply(caller, {:error, :closed})
    :ok
  end

  # ---- caller side ----
  # A send that fails (bad destination, unsealable) is a value, so one caller's bad input can't crash
  # the endpoint and every other in-flight caller with it.
  defp send_request(node, dst, service, method, args) do
    with {:ok, addr} <- resolve(node, dst),
         id when is_binary(id) <- Native.send_service_request(node, addr, service, method, args) do
      {:ok, id}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # A raw address is 32 bytes and may contain any byte, so it is recognised first. Contact codes
  # contain ":", which base58 does not.
  defp resolve(_node, dst) when byte_size(dst) == 32, do: {:ok, dst}

  defp resolve(node, dst) when is_binary(dst) do
    {addr, error} =
      if String.contains?(dst, ":"),
        do: {Native.learn_contact_code(node, dst), :invalid_contact_code},
        else: {Native.from_b58(dst), :invalid_address}

    if byte_size(addr) == 32, do: {:ok, addr}, else: {:error, error}
  end

  defp await(st, req_id, caller, timeout) do
    timer =
      if timeout != :infinity,
        do: Process.send_after(self(), {:request_timeout, req_id}, timeout)

    %{st | pending: Map.put(st.pending, req_id, {caller, timer})}
  end

  # Every response goes through here. An id nobody is waiting on and that is not marked late stays
  # queued in core.
  defp route_response(st, for_id, status, body) do
    cond do
      waiter = st.pending[for_id] ->
        {caller, timer} = waiter
        if timer, do: Process.cancel_timer(timer)
        GenServer.reply(caller, {:ok, status, body})
        drop_response(%{st | pending: Map.delete(st.pending, for_id)}, for_id)

      Map.has_key?(st.late, for_id) ->
        drop_response(st, for_id)

      true ->
        st
    end
  end

  # Consume a response nobody is waiting on. If core cannot remove it durably the id stays marked, so
  # a later poll tries again instead of leaving it to hold a queue slot.
  defp drop_response(st, req_id) do
    st = unmark_late(st, req_id)
    if st.accept_response.(st.node, req_id), do: st, else: mark_late(st, req_id)
  end

  defp mark_late(st, req_id) do
    timer = Process.send_after(self(), {:forget_late, req_id}, @request_lifetime_ms)
    put_in(st.late[req_id], timer)
  end

  defp unmark_late(st, req_id) do
    {timer, late} = Map.pop(st.late, req_id)
    if timer, do: Process.cancel_timer(timer)
    %{st | late: late}
  end

  # ---- server side ----
  # Core returns every request it still holds on each poll, so `st.requests` is what stops one from
  # being handled twice.
  defp dispatch_requests(st) do
    queued = Native.take_service_requests(st.node)
    now = System.monotonic_time(:millisecond)
    st = Enum.reduce(queued, st, &dispatch_request(&1, &2, now))
    keys = MapSet.new(queued, fn {from, req_id, _, _, _} -> {from, req_id} end)

    requests =
      Map.filter(st.requests, fn {key, entry} ->
        entry.state == :running or MapSet.member?(keys, key)
      end)

    %{st | requests: requests}
  end

  defp dispatch_request({from, req_id, service, _method, _args} = item, st, now) do
    key = {from, req_id}
    entry = st.requests[key]

    case entry && entry.state do
      :running ->
        st

      # Settled, but core still holds it: the accept did not stick.
      :done ->
        Native.accept_service_request(st.node, req_id)
        st

      {:retry, due} when due > now ->
        st

      state ->
        case st.handlers[service] do
          nil -> unmatched(st, key, state, now)
          fun -> start_attempt(st, fun, item, entry || new_entry())
        end
    end
  end

  defp new_entry, do: %{state: :new, failures: 0, replied: :atomics.new(1, [])}

  # No handler for this service. With no handlers at all this endpoint is not serving, so the
  # request is left alone; otherwise the grace period covers handlers registered just after a start.
  defp unmatched(st, _key, _state, _now) when map_size(st.handlers) == 0, do: st

  defp unmatched(st, {from, req_id} = key, {:unmatched, since}, now)
       when now - since >= @unmatched_grace_ms do
    respond(st.node, from, req_id, 404, @no_such_service)
    put_in(st.requests[key].state, :done)
  end

  defp unmatched(st, _key, {:unmatched, _since}, _now), do: st

  defp unmatched(st, key, _state, now),
    do: put_in(st.requests[key], %{new_entry() | state: {:unmatched, now}})

  defp start_attempt(st, fun, {from, req_id, service, method, args}, entry) do
    req = %Hop.Request{
      from: Native.to_b58(from),
      from_bytes: from,
      service: service,
      method: method,
      args: args,
      request_id: req_id
    }

    reply = reply_fun(self(), from, req_id, entry.replied)
    {_pid, ref} = spawn_monitor(fn -> exit({:shutdown, run_handler(fun, req, reply)}) end)

    %{
      st
      | running: Map.put(st.running, ref, {from, req_id}),
        requests: Map.put(st.requests, {from, req_id}, %{entry | state: :running})
    }
  end

  # Runs in the handler's process.
  defp run_handler(fun, req, reply) do
    if is_function(fun, 2) do
      fun.(req, reply)
    else
      case fun.(req) do
        nothing when nothing in [nil, :ok] -> reply.(204, "")
        body -> reply.(200, body)
      end
    end

    :ok
  catch
    kind, reason ->
      {:failed, "#{req.service}: " <> Exception.format(kind, reason, __STACKTRACE__)}
  end

  # The `reply` handed to a handler. The flag is shared by every attempt at one request, so only the
  # first reply is ever sent. The endpoint sets it when it takes the reply.
  defp reply_fun(server, from, req_id, replied) do
    fn status, body when status in 0..0xFFFF ->
      deliver_reply(server, {from, req_id, replied}, status, body)
    end
  end

  defp claim(replied), do: :atomics.compare_exchange(replied, 1, 0, 1) == :ok

  defp deliver_reply(server, request, status, body) do
    case encode(body) do
      {:ok, bytes} ->
        GenServer.call(server, {:respond, request, status, bytes}, :infinity)

      {:error, why} ->
        Logger.error("Hop: a reply body could not be encoded: #{why}")
        GenServer.call(server, {:respond, request, 500, @handler_failed}, :infinity)
        false
    end
  catch
    # The endpoint stopped before a late reply.
    :exit, _ -> false
  end

  defp finish_attempt(node, {from, req_id}, entry, outcome) do
    with {:failed, text} <- outcome do
      Logger.error(
        "Hop handler failed (attempt #{entry.failures + 1} of #{@max_attempts}) #{text}"
      )
    end

    cond do
      outcome == :ok or :atomics.get(entry.replied, 1) == 1 ->
        Native.accept_service_request(node, req_id)
        %{entry | state: :done}

      entry.failures + 1 < @max_attempts ->
        failures = entry.failures + 1
        due = System.monotonic_time(:millisecond) + @retry_delay_ms[failures]
        %{entry | state: {:retry, due}, failures: failures}

      true ->
        if claim(entry.replied), do: respond(node, from, req_id, 500, @handler_failed)
        %{entry | state: :done}
    end
  end

  # Send a reply and consume the request. A reply core refuses (too large) is logged once and the
  # request dropped, so the handler does not run again.
  defp respond(node, from, req_id, status, body) do
    sent = Native.send_service_response(node, from, req_id, status, body)

    unless sent do
      Logger.error("Hop: core refused a #{byte_size(body)} byte reply; the request is dropped")
    end

    Native.accept_service_request(node, req_id)
    sent
  end

  # ---- helpers ----
  # Bytes go as they are, nil is an empty body, anything else is JSON.
  defp encode(bytes) when is_binary(bytes), do: {:ok, bytes}
  defp encode(nil), do: {:ok, ""}

  defp encode(value) do
    {:ok, Jason.encode!(value)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp now, do: System.system_time(:millisecond)
end
