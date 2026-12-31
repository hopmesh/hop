require "spec"
require "../src/hop"

# How many responses the node still holds: one nobody accepted takes a slot the sender never gets back.
class Hop::Endpoint
  def queued_responses : Int32
    with_node { |n| Hop::FFI.take_service_responses(n).size } || 0
  end
end

private record Receipt, part : String, left : Int32 do
  include JSON::Serializable
end

# A server and a client wired together; the block registers what the server serves.
private def pair(&)
  server = Hop::Endpoint.new(tick_ms: 10)
  client = Hop::Endpoint.new(tick_ms: 10)
  Hop.connect_in_process(server, client)
  begin
    yield server, client
  ensure
    server.close
    client.close
  end
end

private def call(client : Hop::Endpoint, server : Hop::Endpoint, service : String, args = "",
                 timeout : Time::Span = 5.seconds) : {Int32, String}
  status, body = client.request(server.contact_code, service, "get", args, timeout: timeout)
  {status.to_i, String.new(body)}
end

describe "Hop replies" do
  it "replies with what a one-argument block returns" do
    pair do |server, client|
      server.on("text") { |req| "got #{req.json["n"]}" }
      server.on("bytes") { "raw".to_slice }
      server.on("tuple") { {ok: true} }
      server.on("hash") { {"ok" => true} }
      server.on("any") { |req| req.json }
      server.on("record") { Receipt.new("belt-a42", 3) }
      server.on("nothing") { nil }

      call(client, server, "text", {n: 1}).should eq({200, "got 1"})
      call(client, server, "bytes").should eq({200, "raw"})
      call(client, server, "tuple").should eq({200, %({"ok":true})})
      call(client, server, "hash").should eq({200, %({"ok":true})})
      call(client, server, "any", "[1,2]").should eq({200, "[1,2]"})
      call(client, server, "record").should eq({200, %({"part":"belt-a42","left":3})})
      call(client, server, "nothing").should eq({204, ""})
    end
  end

  it "keeps a reply a block spawns or hands to a channel" do
    pair do |server, client|
      server.on("spawned") do |_, reply|
        spawn do
          sleep 50.milliseconds
          reply.call(202, "later")
        end
      end
      jobs = server.channel("channelled")
      spawn do
        _, reply = jobs.receive
        sleep 50.milliseconds
        reply.call(201, "from the channel")
      end

      call(client, server, "spawned").should eq({202, "later"})
      call(client, server, "channelled").should eq({201, "from the channel"})
    end
  end

  it "takes the first reply and refuses a second" do
    pair do |server, client|
      refused = Channel(Exception?).new(1)
      runs = 0
      server.on("twice") do |_, reply|
        runs += 1
        reply.call(201, "first")
        begin
          reply.call(500, "second")
          refused.send(nil)
        rescue ex : Hop::AlreadyReplied
          refused.send(ex)
        end
        "returned"
      end

      call(client, server, "twice").should eq({201, "first"})
      refused.receive.should be_a(Hop::AlreadyReplied)
      sleep 100.milliseconds
      runs.should eq 1
    end
  end

  it "runs a slow handler once" do
    pair do |server, client|
      runs = 0
      server.on("slow") do
        runs += 1
        sleep 300.milliseconds
        "done"
      end

      call(client, server, "slow").should eq({200, "done"})
      runs.should eq 1
    end
  end

  it "lets a handler call another endpoint" do
    pair do |server, client|
      upstream = Hop::Endpoint.new(tick_ms: 10)
      Hop.connect_in_process(server, upstream, 33_u64, 44_u64)
      upstream.on("stock") { "3" }
      server.on("desk") { call(server, upstream, "stock")[1] + " left" }
      begin
        call(client, server, "desk").should eq({200, "3 left"})
      ensure
        upstream.close
      end
    end
  end

  it "answers 500 after 3 attempts, without the exception text" do
    pair do |server, client|
      at = [] of Time
      server.on("broken") do
        at << Time.utc
        raise "secret database password"
        "unreached"
      end

      call(client, server, "broken").should eq({500, "the handler failed"})
      at.size.should eq 3
      (at[2] - at[1]).should be >= 1.second
      sleep 100.milliseconds
      at.size.should eq 3
    end
  end

  it "answers 500 once for a body that cannot be encoded or is refused" do
    pair do |server, client|
      runs = 0
      server.on("nan") do
        runs += 1
        {value: Float64::NAN}
      end
      server.on("huge") do
        runs += 1
        Bytes.new(16 * 1024 * 1024 + 1)
      end

      call(client, server, "nan").should eq({500, "the handler failed"})
      call(client, server, "huge").should eq({500, "the handler failed"})
      sleep 100.milliseconds
      runs.should eq 2
    end
  end

  it "answers 404 for a service nobody registered, and keeps serving" do
    pair do |server, client|
      server.on("known") { "ok" }
      # 70 is past the 64 requests the node holds for one sender, so they must not stay queued. Two
      # batches, because the node refuses what arrives while it is full.
      2.times do
        answers = Channel({Int32, String} | Exception).new(35)
        35.times do
          spawn do
            answers.send(call(client, server, "unknown"))
          rescue ex
            answers.send(ex)
          end
        end
        35.times { answers.receive.should eq({404, "no such service"}) }
      end
      call(client, server, "known").should eq({200, "ok"})
    end
  end

  it "gives a handler registered just after the request its chance" do
    pair do |server, client|
      server.on("other") { "ok" }
      answer = Channel({Int32, String}).new(1)
      spawn { answer.send(call(client, server, "late")) }
      sleep 500.milliseconds
      server.on("late") { "here now" }

      answer.receive.should eq({200, "here now"})
    end
  end

  it "raises TimeoutError with the request id and drops the late reply" do
    pair do |server, client|
      runs = 0
      server.on("slow") do
        runs += 1
        sleep 200.milliseconds
        "late"
      end

      error = expect_raises(Hop::TimeoutError, "hops://slow/get timed out") do
        call(client, server, "slow", timeout: 50.milliseconds)
      end
      error.request_id.size.should eq 32
      sleep 400.milliseconds
      runs.should eq 1 # the request was not cancelled
      client.queued_responses.should eq 0
    end
  end

  it "fails at once for an address it never learned" do
    pair do |_, client|
      stranger = Hop::Endpoint.new
      begin
        expect_raises(Hop::FFI::UnknownIdentity) { client.request(stranger.address, "x", "get") }
      ensure
        stranger.close
      end
    end
  end

  it "survives a close while a handler is running" do
    server = Hop::Endpoint.new(tick_ms: 10)
    client = Hop::Endpoint.new(tick_ms: 10)
    Hop.connect_in_process(server, client)
    started = Channel(Nil).new(1)
    finished = Channel(Nil).new(1)
    server.on("slow") do
      started.send(nil)
      sleep 100.milliseconds
      finished.send(nil)
      "too late"
    end

    spawn { call(client, server, "slow", timeout: 1.second) rescue nil }
    started.receive
    server.close
    finished.receive
    sleep 50.milliseconds
    client.close
  end
end
