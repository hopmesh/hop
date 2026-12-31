defmodule Hop.ReplyContractTest do
  @moduledoc "The reply contract, seen by a caller over a real loopback TCP bearer."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hop.{Endpoint, TcpBearer}

  # A server that is listening, and a client dialled into it.
  defp pair do
    server = endpoint()
    {:ok, lsock} = TcpBearer.listen(server, 0, {127, 0, 0, 1})
    {:ok, port} = :inet.port(lsock)
    {server, dial(endpoint(), port), port}
  end

  defp endpoint do
    {:ok, ep} = Endpoint.start_link()
    ep
  end

  defp dial(ep, port) do
    {:ok, _} = TcpBearer.dial(ep, "127.0.0.1", port)
    ep
  end

  defp call(client, server, service, args \\ "", timeout \\ 10_000),
    do: Endpoint.request(client, Endpoint.contact_code(server), service, "m", args, timeout)

  defp counting(test_pid, fun) do
    fn req ->
      send(test_pid, {:ran, req.service})
      fun.(req)
    end
  end

  test "the returned value is the reply, and only the first reply is sent" do
    {server, client, _port} = pair()
    test_pid = self()
    Endpoint.on(server, "json", fn req -> %{got: Jason.decode!(req.args)} end)
    Endpoint.on(server, "text", fn _req -> "plain" end)
    Endpoint.on(server, "none", fn _req -> nil end)

    Endpoint.on(server, "twice", fn _req, reply ->
      send(test_pid, {:replies, reply.(409, "first"), reply.(200, "second")})
    end)

    assert {:ok, 200, body} = call(client, server, "json", %{qty: 2})
    assert Jason.decode!(body) == %{"got" => %{"qty" => 2}}
    assert {:ok, 200, "plain"} = call(client, server, "text")
    assert {:ok, 204, ""} = call(client, server, "none")
    assert {:ok, 409, "first"} = call(client, server, "twice")
    assert_receive {:replies, true, false}
  end

  test "a handler can call another endpoint before it replies" do
    {server, client, _port} = pair()
    {upstream, _, upstream_port} = pair()
    Endpoint.on(upstream, "stock", fn _req -> "3 left" end)
    dial(server, upstream_port)
    code = Endpoint.contact_code(upstream)

    Endpoint.on(server, "order", fn _req ->
      {:ok, 200, stock} = Endpoint.request(server, code, "stock", "m")
      "reserved, " <> stock
    end)

    assert {:ok, 200, "reserved, 3 left"} = call(client, server, "order")
  end

  test "a timeout is a value, the request is still handled, and the late reply is dropped" do
    {server, client, _port} = pair()
    test_pid = self()

    Endpoint.on(server, "slow", fn _req, reply ->
      send(test_pid, {:handling, self()})

      receive do
        :go -> send(test_pid, {:replied, reply.(200, "late")})
      end
    end)

    assert {:error, {:timeout, <<id::binary-size(32)>>}} = call(client, server, "slow", "", 500)
    assert_receive {:handling, handler}
    send(handler, :go)
    assert_receive {:replied, true}
    # Once the reply lands it is consumed, so it does not hold a queue slot.
    assert eventually(fn -> :sys.get_state(client).late == %{} end)
    refute id in queued_responses(client)
  end

  test "a response core cannot remove stays marked until the removal succeeds" do
    {server, client, _port} = pair()
    test_pid = self()

    Endpoint.on(server, "slow", fn _req, reply ->
      receive do
        :go -> reply.(200, "late")
      end
    end)

    Endpoint.on(server, "fast", fn _req -> "now" end)
    Endpoint.on(server, "who", fn _req, reply -> send(test_pid, {:handler, self(), reply}) end)

    # A store that cannot remove the row, until it is restored below.
    real = :sys.get_state(client).accept_response
    :sys.replace_state(client, &%{&1 | accept_response: fn _node, _id -> false end})

    assert {:ok, 200, "now"} = call(client, server, "fast")
    assert {:error, {:timeout, late_id}} = call(client, server, "who", "", 500)
    assert_receive {:handler, _pid, reply}
    assert reply.(200, "late")

    assert eventually(fn -> late_id in queued_responses(client) end)
    Process.sleep(200)
    assert late_id in queued_responses(client)
    assert map_size(:sys.get_state(client).late) == 2

    :sys.replace_state(client, &%{&1 | accept_response: real})
    assert eventually(fn -> queued_responses(client) == [] end)
    assert :sys.get_state(client).late == %{}
  end

  test "the mark for a reply that never comes expires with the request" do
    {server, client, _port} = pair()
    Endpoint.on(server, "silent", fn _req, _reply -> :ok end)

    assert {:error, {:timeout, id}} = call(client, server, "silent", "", 200)

    %{late: %{^id => timer}} = :sys.get_state(client)
    assert Process.read_timer(timer) in 172_400_000..172_800_000
    send(client, {:forget_late, id})
    assert :sys.get_state(client).late == %{}
  end

  test "an invalid timeout raises in the caller and nothing is sent" do
    {server, client, _port} = pair()
    test_pid = self()
    Endpoint.on(server, "s", counting(test_pid, fn _ -> "ok" end))

    for timeout <- [0.5, -1, 4_294_967_296, nil] do
      assert_raise FunctionClauseError, fn -> call(client, server, "s", "", timeout) end
    end

    assert {:ok, 200, "ok"} = call(client, server, "s", "", :infinity)
    assert_received {:ran, "s"}
    refute_received {:ran, "s"}
  end

  test "a handler killed while encoding its reply is retried, then answered with 500" do
    {server, client, _port} = pair()
    test_pid = self()
    body = Jason.Fragment.new(fn _opts -> Process.exit(self(), :kill) end)
    Endpoint.on(server, "dies", counting(test_pid, fn _ -> body end))

    capture_log(fn ->
      assert {:ok, 500, "the handler failed"} = call(client, server, "dies")
    end)

    for _ <- 1..3, do: assert_received({:ran, "dies"})
    refute_received {:ran, "dies"}
  end

  test "a slow handler runs once, and a killed one does not take the endpoint down" do
    {server, client, _port} = pair()
    test_pid = self()

    Endpoint.on(
      server,
      "slow",
      counting(test_pid, fn _ ->
        Process.sleep(600)
        "done"
      end)
    )

    Endpoint.on(server, "killed", counting(test_pid, fn _ -> Process.exit(self(), :kill) end))

    log =
      capture_log(fn ->
        slow = Task.async(fn -> call(client, server, "slow") end)
        assert {:ok, 500, "the handler failed"} = call(client, server, "killed")
        assert {:ok, 200, "done"} = Task.await(slow, 10_000)
      end)

    assert log =~ "handler process died: :killed"
    assert_received {:ran, "slow"}
    refute_received {:ran, "slow"}
  end

  test "a failing handler gets three attempts, then the caller gets a 500 with no detail" do
    {server, client, _port} = pair()
    test_pid = self()
    Endpoint.on(server, "broken", counting(test_pid, fn _ -> raise "secret detail" end))

    log =
      capture_log(fn ->
        assert {:ok, 500, "the handler failed"} = call(client, server, "broken")
        Process.sleep(300)
      end)

    assert log =~ "secret detail"
    for _ <- 1..3, do: assert_received({:ran, "broken"})
    refute_received {:ran, "broken"}
  end

  test "a body that cannot be encoded is a 500 without a retry" do
    {server, client, _port} = pair()
    test_pid = self()
    Endpoint.on(server, "tuple", counting(test_pid, fn _ -> {:not, :json} end))

    capture_log(fn ->
      assert {:ok, 500, "the handler failed"} = call(client, server, "tuple")
    end)

    assert_received {:ran, "tuple"}
    refute_received {:ran, "tuple"}
  end

  test "an unknown service gets a 404, unless a handler is registered in time" do
    {server, client, _port} = pair()
    Endpoint.on(server, "known", fn _req -> "ok" end)

    late = Task.async(fn -> call(client, server, "late") end)
    missing = Task.async(fn -> call(client, server, "missing") end)
    assert Task.yield(late, 500) == nil
    Endpoint.on(server, "late", fn _req -> "here" end)

    assert {:ok, 200, "here"} = Task.await(late, 10_000)
    assert {:ok, 404, "no such service"} = Task.await(missing, 10_000)
    assert {:ok, 200, "ok"} = call(client, server, "known")
  end

  test "a destination that cannot be addressed, and a closed endpoint, fail at once" do
    client = endpoint()

    assert {:error, :invalid_contact_code} = Endpoint.request(client, "hop2:nonsense", "s", "m")
    assert {:error, :invalid_address} = Endpoint.request(client, "not an address", "s", "m")
    # A well formed address whose contact code was never learned: core refuses the send.
    stranger = Endpoint.address(endpoint())
    assert {:error, "UnknownIdentity"} = Endpoint.request(client, stranger, "s", "m")
    Endpoint.close(client)
    assert {:error, :closed} = Endpoint.request(client, "not an address", "s", "m")
  end

  defp queued_responses(client) do
    node = :sys.get_state(client).node
    Enum.map(Hop.Native.take_service_responses(node), &elem(&1, 1))
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(check, tries - 1)
    end
  end
end
