require "../spec_helper"

private ECHO = handler do |context|
  body = context.request.body
  context.response.headers["X-Path"] = context.request.path
  IO.copy(body, context.response) if body
end

describe "HTTP/3 on a bad network" do
  it "loses nothing" do
    with_server(ECHO) do |port|
      Network.open(port, seed: 7) do |network|
        network.loss = 0.05
        network.reordering = 0.05
        network.duplication = 0.05
        client = new_client(network.port)
        data = random_bytes(200_000)
        results = (0...10).map do |index|
          in_fiber do
            response = client.post("/#{index}", HTTP::Headers{"X-Custom" => "value #{index}"}, data)
            {response.headers["x-path"], response.body.to_slice == data}
          end
        end
        results.each_with_index { |result, index| receive(result).should eq({"/#{index}", true}) }
        network.dropped.should be > 10
        client.close
      end
    end
  end

  it "lets small responses pass large ones" do
    finished = Atomic(Bool).new(false)
    endless = handler do |context|
      next context.response << "small" unless context.request.path == "/endless"
      until finished.get
        context.response.write(Bytes.new(32_768))
      end
    end
    with_server(endless) do |port|
      Network.open(port, seed: 7) do |network|
        # So that there is always something waiting to be sent.
        network.loss = 0.03
        client = new_client(network.port)
        received = Atomic(Int64).new(0)
        large = in_fiber do
          client.get("/endless") do |response|
            buffer = Bytes.new(65_536)
            while (size = response.body_io.read(buffer)) > 0
              received.add(size)
            end
          end
          true
        end
        eventually { received.get > 2_000_000 }
        5.times { client.get("/").body.should eq "small" }
        finished.set(true)
        receive(large).should eq true
        client.close
      end
    end
  end

  it "goes on when the address of the client changes" do
    with_server(ECHO) do |port|
      Network.open(port) do |network|
        client = new_client(network.port)
        connection = client.connection
        client.post("/", body: "a").body.should eq "a"
        network.rebind
        client.post("/", body: "b").body.should eq "b"
        client.connection.should be connection
        client.close
      end
    end
  end

  it "notices that the server is gone" do
    with_server(ECHO) do |port|
      Network.open(port) do |network|
        config = HTTP3::Config.new
        config.quic.idle_timeout = 200.milliseconds
        config.quic.keep_alive_interval = 50.milliseconds
        client = new_client(network.port, config: config)
        client.get("/").status_code.should eq 200
        network.drop = ->(_from_client : Bool, _data : Bytes) { true }
        error = expect_raises(QUIC::ConnectionError) { client.post("/") }
        error.reason.kind.should eq QUIC::CloseReason::Kind::IdleTimeout
        network.drop = ->(_from_client : Bool, _data : Bytes) { false }
        client.get("/").status_code.should eq 200
        client.close
      end
    end
  end
end

describe "HTTP/3 under load" do
  it "handles many clients with many requests each, whose content does not get mixed up" do
    with_server(ECHO) do |port, server|
      results = (0...50).map do |number|
        in_fiber do
          client = new_client(port)
          bodies = (0...20).map do |index|
            in_fiber do
              data = random_bytes(1000 * (index + 1), seed: number * 100 + index)
              client.post("/", HTTP::Headers{"X-Number" => number.to_s}, data).body.to_slice == data
            end
          end
          bodies.map { |body| receive(body) }.tap { client.close }
        end
      end
      results.each { |result| receive(result).should eq Array.new(20, true) }
      eventually { server.connections.empty? }
    end
    expect_no_fibers
  end

  it "is not slowed down by connections that do nothing" do
    with_server(ECHO) do |port, server|
      idle = Array.new(100) { new_client(port).tap(&.connection) }
      eventually { server.connections.size == 100 }
      before = Process.times
      sleep 200.milliseconds
      spent = Process.times
      # Nobody polls.
      (spent.utime + spent.stime - before.utime - before.stime).should be < 0.05
      idle.each(&.close)
    end
  end
end
