# frozen_string_literal: true

require "minitest/autorun"
require "hop"

# The reply contract: what a handler returns, what a caller gets back, and what happens when either
# side misbehaves. Real libhop, in-process links.
class TestReplies < Minitest::Test
  def setup
    @endpoints = []
    @links = 100
  end

  def teardown
    @endpoints.each(&:close)
  end

  def test_one_argument_blocks_reply_by_returning
    server, client = pair
    server.on("json") { |req| { echo: req.json["name"], kind: :ok } }
    server.on("text") { |req| "got #{req.text}" }
    server.on("nothing") { |_req| nil }
    server.on("clock") { "noon" }

    res = client.request(server.contact_code, "json", "get", { name: "café" })
    assert_equal 200, res.status
    assert_equal({ "echo" => "café", "kind" => "ok" }, res.json)

    status, body = client.request(server.address, "text", "get", "é")
    assert_equal [200, "got é".b], [status, body]

    assert_equal [204, ""], client.request(server.address_bytes, "nothing", "get").to_a
    assert_equal "noon", client.request(server.address, "clock", "get").text
  end

  def test_the_first_reply_wins_and_a_second_raises
    server, client = pair
    second = Queue.new
    runs = 0
    server.on("twice") do |_req, reply|
      runs += 1
      reply.call(201, "first")
      begin
        reply.call(500, "second")
      rescue Hop::AlreadyReplied => e
        second.push(e)
        raise
      end
    end

    _, err = capture_io do
      assert_equal [201, "first"], client.request(server.contact_code, "twice", "do").to_a
      assert_kind_of Hop::AlreadyReplied, second.pop
      sleep 0.2
    end
    assert_equal 1, runs, "a request that was answered must not run again"
    assert_match(/already answered/, err)
  end

  def test_a_two_argument_block_may_reply_later
    server, client = pair
    server.on("later") do |_req, reply|
      Thread.new do
        sleep 0.2
        reply.call(202, "done")
      end
      "ignored"
    end

    assert_equal [202, "done"], client.request(server.contact_code, "later", "do").to_a
  end

  def test_a_slow_handler_runs_once
    server, client = pair
    runs = 0
    server.on("slow") do
      runs += 1
      sleep 0.6
      "ok"
    end

    assert_equal "ok", client.request(server.contact_code, "slow", "do").text
    sleep 0.2
    assert_equal 1, runs
  end

  def test_a_handler_can_call_another_endpoint
    backend = endpoint
    server, client = pair
    link(server, backend)
    server.learn_contact_code(backend.contact_code)
    backend.on("stock") { "3" }
    server.on("order") { |_req| "left: #{server.request(backend.address, "stock", "get").text}" }

    assert_equal [200, "left: 3"], client.request(server.contact_code, "order", "place").to_a
  end

  def test_a_failing_handler_gets_three_attempts_and_then_500
    server, client = pair
    attempts = []
    server.on("broken") do
      attempts << Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise "database password is hunter2"
    end

    res = nil
    _, err = capture_io { res = client.request(server.contact_code, "broken", "do") }
    assert_equal [500, "the handler failed"], res.to_a
    assert_equal 3, attempts.length
    assert_operator attempts[2] - attempts[1], :>=, 1.0
    assert_match(/attempt 3 of 3\): RuntimeError: database password is hunter2/, err)
  end

  def test_a_value_that_cannot_be_encoded_is_500_without_a_retry
    server, client = pair
    runs = 0
    server.on("nan") do
      runs += 1
      { ratio: Float::NAN }
    end

    res = nil
    capture_io do
      res = client.request(server.contact_code, "nan", "get")
      sleep 0.2
    end
    assert_equal [500, "the handler failed"], res.to_a
    assert_equal 1, runs
  end

  def test_a_reply_libhop_refuses_is_500_without_a_rerun
    server, client = pair
    runs = 0
    server.on("huge") do
      runs += 1
      "x" * (17 * 1024 * 1024)
    end

    res = nil
    _, err = capture_io do
      res = client.request(server.contact_code, "huge", "get")
      sleep 0.2
    end
    assert_equal [500, "the handler failed"], res.to_a
    assert_equal 1, runs
    assert_equal 1, err.scan("libhop refused").length
  end

  def test_unknown_services_get_404_and_do_not_fill_the_queue
    server, client = pair
    server.on("known") { "ok" }
    code = server.contact_code

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # Two waves: libhop holds at most 64 requests per sender at once, so the second only fits if the
    # first was answered and released.
    answers = Array.new(2) do
      Array.new(35) { Thread.new { client.request(code, "nope", "get", timeout: 30).to_a } }.map(&:value)
    end.flatten(1)

    assert_equal 70, answers.length
    assert_equal [[404, "no such service"]], answers.uniq
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 2.0
    assert_equal "ok", client.request(code, "known", "get").text
  end

  def test_a_handler_registered_late_still_answers
    server, client = pair
    server.on("other") { "" }
    code = server.contact_code
    call = Thread.new { client.request(code, "late", "get").to_a }
    sleep 0.5
    server.on("late") { "here" }

    assert_equal [200, "here"], call.value
  end

  def test_eighty_calls_in_a_row_all_succeed
    server, client = pair(tick_ms: 5)
    server.on("n") { |req| req.text }
    code = server.contact_code

    80.times { |i| assert_equal i.to_s, client.request(code, "n", "get", i).text }
  end

  def test_a_timeout_carries_the_request_id_and_the_late_reply_is_dropped
    server, client = pair
    handled = Queue.new
    server.on("slow") do
      sleep 0.4
      handled.push(true)
      "too late"
    end

    error = assert_raises(Hop::TimeoutError) do
      client.request(server.contact_code, "slow", "do", timeout: 0.1)
    end
    assert_equal 32, error.request_id.bytesize
    assert_equal "hops://slow/do timed out after 0.1s", error.message
    assert handled.pop, "the request is not cancelled by the timeout"
    sleep 0.4
    assert_empty queued_responses(client)
  end

  def test_a_reply_nobody_here_waits_for_stays_queued
    server, client = pair
    server.on("svc") { "kept" }
    client.learn_contact_code(server.contact_code)
    client.send(:with_node) do |n|
      Hop::FFI.send_service_request(n, server.address_bytes, "svc", "do", "".b)
    end
    sleep 0.5

    assert_equal ["kept"], queued_responses(client).map(&:last)
  end

  def test_an_unknown_address_and_a_closed_endpoint_raise_at_once
    client = endpoint
    stranger = endpoint
    assert_raises(Hop::FFI::UnknownIdentity) { client.request(stranger.address_bytes, "svc", "get") }
    assert_raises(ArgumentError) { client.request("hop2:nonsense", "svc", "get") }
    client.close
    error = assert_raises(RuntimeError) { client.request(stranger.contact_code, "svc", "get") }
    assert_equal "endpoint is closed", error.message
  end

  def test_closing_while_a_handler_runs
    server, client = pair
    started = Queue.new
    release = Queue.new
    replied = Queue.new
    server.on("slow") do |_req, reply|
      started.push(true)
      release.pop
      replied.push(reply.call(200, "after close"))
    end

    call = Thread.new do
      client.request(server.contact_code, "slow", "do", timeout: 1)
    rescue Hop::TimeoutError => e
      e
    end
    started.pop
    server.close
    release.push(true)

    assert_equal false, replied.pop
    assert_kind_of Hop::TimeoutError, call.value
  end

  private

  def endpoint(**options)
    Hop::Endpoint.new(**options).tap { |e| @endpoints << e }
  end

  def pair(**options)
    server = endpoint(**options)
    client = endpoint(**options)
    link(server, client)
    [server, client]
  end

  def link(a, b)
    @links += 2
    Hop.connect_in_process(a, b, la: @links - 1, lb: @links)
  end

  def queued_responses(endpoint)
    endpoint.send(:with_node) { |n| Hop::FFI.take_service_responses(n) }
  end
end
