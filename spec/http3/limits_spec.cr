require "../spec_helper"

private alias Code = HTTP3::ErrorCode

private def config(&) : HTTP3::Config
  config = HTTP3::Config.new
  yield config
  config
end

# How many bytes are in use, not counting garbage.
private def used_memory : Int64
  # Finalizers run in the collection after the one that finds the garbage.
  3.times { GC.collect }
  stats = GC.stats
  (stats.heap_size - stats.free_bytes).to_i64
end

private ECHO = handler do |context|
  body = context.request.body
  IO.copy(body, context.response) if body
end

describe "Limits of a server" do
  describe "for the time a client takes" do
    it "rejects requests whose headers do not arrive, and does not hold up others meanwhile" do
      with_server(ECHO, config(&.header_timeout=(300.milliseconds))) do |port|
        RawClient.open(port) do |client|
          # Nothing yet, part of a frame, and one that trickles.
          stalled = [Bytes.empty, Bytes[0x40], Bytes[1, 0x20], Raw.get("/", {"a", "b" * 3000})[0, 50]].map { |content| client.send(content, fin: false) }
          stalled[0].write_byte(1)
          trickle = in_fiber do
            loop do
              stalled[3].write_byte('x'.ord.to_u8)
              sleep 10.milliseconds
            end
          end
          10.times { client.request(Raw.join(Raw.post, Raw.data("x"))).body.should eq "x" }
          stalled.each { |stream| Raw.reset_code(stream).should eq Code::RequestRejected.value }
          receive(trickle).should be_a QUIC::StopSending
          client.request(Raw.get("/")).status.should eq "200"
        end
      end
    end

    it "gives handlers an error when a body does not arrive, and answers with status 408" do
      error = Channel(Exception).new(1)
      stubborn = handler do |context|
        ECHO.call(context)
      rescue exception
        error.send(exception)
        raise exception
      end
      with_server(stubborn, config(&.read_timeout=(50.milliseconds))) do |port|
        RawClient.open(port) do |client|
          stream = client.send(Raw.post({"content-length", "3"}), fin: false)
          Raw.read(stream).status.should eq "408"
          receive(error).should be_a IO::TimeoutError
          client.request(Raw.get("/")).status.should eq "200"
        end
      end
    end

    it "gives up responses that are not read" do
      error = Channel(Exception).new(1)
      endless = handler do |context|
        next if context.request.path == "/"
        loop { context.response.write(Bytes.new(100_000)) }
      rescue exception
        error.send(exception)
        raise exception
      end
      with_server(endless, config(&.write_timeout=(100.milliseconds))) do |port|
        RawClient.open(port) do |client|
          stream = client.send(Raw.get("/endless"))
          receive(error).as(HTTP::Server::ClientError).cause.should be_a IO::TimeoutError
          Raw.reset_code(stream).should eq Code::InternalError.value
          client.request(Raw.get("/")).status.should eq "200"
        end
      end
    end

    it "closes connections that are not used" do
      with_server(ECHO, config(&.idle_timeout=(100.milliseconds))) do |port|
        RawClient.open(port) do |client|
          client.request(Raw.get("/")).status.should eq "200"
          client.close_code.should eq Code::NoError.value
        end
        # Datagrams and settings do not count.
        RawClient.open(port, &.close_code.should(eq(Code::NoError.value)))
        # Even if there never was a request, or anything else.
        RawClient.open(port, control: nil, &.close_code.should(eq(Code::NoError.value)))
      end
    end

    it "does not close connections because of a request that takes long" do
      release = Channel(Nil).new
      slow = handler do |context|
        release.receive?
        context.response << "done"
      end
      with_client(slow, config(&.idle_timeout=(250.milliseconds))) do |client, server|
        response = in_fiber { client.get("/").body }
        eventually { server.connections[0]?.try { |connection| connection.@active == 1 } || false }
        connection = server.connections[0]
        # It would be ending if it was idle.
        sleep 600.milliseconds
        connection.going_away?.should be_false
        release.close
        receive(response).should eq "done"
        eventually { connection.closed? }
      end
    end
  end

  describe "for the size of request bodies" do
    it "refuses what is announced to be larger, with status 413" do
      called = false
      with_client(handler { |_| called = true }, config(&.max_request_body_size=(10_i64))) do |client|
        client.post("/", body: "x" * 11).status_code.should eq 413
        called.should be_false
        client.post("/", body: "x" * 10).status_code.should eq 200
      end
    end

    it "stops reading what is larger than allowed" do
      size = handler { |context| context.response << context.request.body.try(&.getb_to_end.size) }
      with_client(size, config(&.max_request_body_size=(100_000_i64))) do |client|
        client.post("/", body: ProducerIO.new { Bytes.new(1000) }).status_code.should eq 413
        remaining = 100
        client.post("/", body: ProducerIO.new { (remaining -= 1) < 0 ? Bytes.empty : Bytes.new(1000) }).body.should eq "100000"
      end
    end

    it "does not hold bodies in memory" do
      release = Channel(Nil).new
      busy = handler { |context| release.receive? if context.request.method == "POST" }
      with_server(busy) do |port, server|
        RawClient.open(port) do |client|
          client.request(Raw.get("/warm")).status.should eq "200"
          before = used_memory
          data = Raw.data(Bytes.new(50_000))
          20.times do
            stream = client.send(Raw.post, fin: false)
            stream.write_timeout = LIMIT
            spawn { loop { stream.write(data) } rescue nil }
          end
          # As much as fits into their windows.
          session = server.connections[0].session
          window = server.config.quic.stream_window
          eventually { session.buffered_bytes >= 20 * (window - 1000) }
          session.buffered_bytes.should be <= 20 * window
          # The client is in the same process, and has buffers as well.
          limit = 20 * (window + client.session.config.send_buffer_size)
          (used_memory - before).should be < 2 * limit
          # Requests without a body still work.
          release.close
          client.request(Raw.get("/")).status.should eq "200"
        end
      end
    end
  end

  it "does not hold much for clients that do not read responses" do
    large = Bytes.new(4_000_000)
    config = config(&.quic.memory_limit=(4_000_000_i64))
    with_server(handler { |context| context.response.write(large) if context.request.path == "/large" }, config) do |port, server|
      client_config = QUIC::Config.new
      client_config.stream_window = client_config.max_stream_window = 100
      clients = Array.new(4) { RawClient.new(port, Raw.settings, client_config) }
      clients.each(&.request(Raw.get("/")).status.should(eq("200")))
      before = used_memory
      clients.each { |client| 100.times { client.send(Raw.get("/large")) } }
      sessions = server.connections.map(&.session)
      eventually { sessions.all? { |session| session.@endpoint.budget.used > 3_000_000 } }
      # More than the limit only by what is guaranteed.
      sessions.sum(&.buffered_bytes).should be <= 4_000_000 + 400 * 4096
      # With 128 KB for each, it would be more than 50 MB.
      (used_memory - before).should be < 25_000_000
      # Others are served.
      newcomer = new_client(port)
      newcomer.get("/large").body.bytesize.should eq 4_000_000
      newcomer.close
      clients.each(&.session.close)
      eventually { sessions[0].@endpoint.budget.used == 0 }
    end
  end

  describe "for the number of requests" do
    it "runs as many handlers as allowed, lets as many wait, and rejects the rest" do
      running = Atomic(Int32).new(0)
      most = Atomic(Int32).new(0)
      release = Channel(Nil).new
      busy = handler do |_|
        most.max(running.add(1) + 1)
        release.receive?
        running.sub(1)
      end
      with_server(busy, config(&.max_concurrent_requests=(3))) do |port|
        RawClient.open(port) do |client|
          streams = Array.new(10) { client.send(Raw.get("/")) }
          rejected = streams[6..].map { |stream| Raw.reset_code(stream) }
          rejected.uniq.should eq [Code::RequestRejected.value]
          eventually { running.get == 3 }
          release.close
          streams[0, 6].each { |stream| Raw.read(stream).status.should eq "200" }
          most.get.should eq 3
        end
      end
    end

    it "does not let clients start any number of handlers by resetting requests" do
      started = Atomic(Int32).new(0)
      release = Channel(Nil).new
      slow = handler do |context|
        next if context.request.path == "/"
        started.add(1)
        release.receive?
      end
      with_server(slow, config(&.max_concurrent_requests=(10))) do |port|
        RawClient.open(port) do |client|
          1000.times do |index|
            stream = client.session.open_stream(timeout: LIMIT)
            stream.write(Raw.get("/slow"))
            client.session.drain(LIMIT) if index < 20
            stream.reset(Code::RequestCancelled.value)
            stream.stop_sending(Code::RequestCancelled.value)
            stream.close
          end
          client.session.drain(LIMIT)
          started.get.should be <= 10
          release.close
          eventually { client.request(Raw.get("/")).status == "200" rescue false }
        end
      end
    end
  end

  it "disconnects clients that do not read what others depend on" do
    config = config(&.header_timeout=(100.milliseconds))
    config.quic.send_buffer_size = 1
    names = handler { |context| context.response.headers["X-New"] = "x" * 500 }
    with_server(names, config) do |port|
      client_config = QUIC::Config.new
      client_config.stream_window = client_config.max_stream_window = 60
      # With a dynamic table, but without reading the instructions for it.
      RawClient.open(port, control: Raw.settings({1 => 4096}), config: client_config) do |client|
        spawn { 4.times { client.request(Raw.get("/")) } rescue nil }
        client.close_code.should eq Code::ExcessiveLoad.value
      end
    end
  end

  it "does not leave requests waiting for a connection that is over" do
    config = config(&.header_timeout=(1.hour))
    with_server(ECHO, config) do |port, server|
      RawClient.open(port) do |client|
        # Needs the first entry of the dynamic table.
        client.send(Raw.frame(1, Bytes[2, 0, 0x80]))
        eventually { server.connections[0]?.try { |connection| connection.@requests.size == 1 } || false }
        eventually { server.connections[0].@decoder.blocked_stream_count == 1 }
      end
      eventually { server.connections.empty? }
      eventually { http3_fibers.none?("HTTP3 request") }
    end
  end

  it "does not keep any number of priorities for requests to come" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 200
    with_server(handler { |context| context.response << context.request.as(HTTP3::Server::Request).priority.urgency }, config) do |port, server|
      RawClient.open(port) do |client|
        128.times { |index| client.control.write(Raw.frame(0xf0700, Raw.join(Raw.varint(4 * index), "u=1".to_slice))) }
        eventually { server.connections[0]?.try { |connection| connection.@early_priorities.has_key?(4_u64 * 127) } || false }
        client.request(Raw.get("/")).body.should eq "1"
        129.times { |index| client.control.write(Raw.frame(0xf0700, Raw.join(Raw.varint(4 * (index + 1)), "u=1".to_slice))) }
        eventually { server.connections[0].@early_priorities.has_key?(4_u64 * 129) }
        client.request(Raw.get("/")).body.should eq "3"
      end
    end
  end

  it "answers other clients while one is hostile" do
    with_server(ECHO) do |port|
      RawClient.open(port) do |hostile|
        100.times { hostile.send(Bytes[1, 0x7f], fin: false) }
        client = new_client(port)
        20.times { client.post("/", body: "x").body.should eq "x" }
        client.close
      end
    end
  end
end
