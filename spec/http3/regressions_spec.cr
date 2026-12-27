require "../spec_helper"

private class TestBidiExtension < HTTP3::Extension
  FRAME_TYPE = 0x41_u64

  getter accepted = Channel(UInt64).new(10)

  def frame_types : Indexable(UInt64)
    {FRAME_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new(@accepted)
  end

  private class Handler < HTTP3::Extension::Handler
    def initialize(@accepted : Channel(UInt64))
    end

    def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
      @accepted.send(stream.id.to_u64)
      IO.copy(stream, stream)
      stream.close
    end
  end
end

private class TestConnectExtension < HTTP3::Extension
  getter tunnels = Channel(HTTP3::Tunnel).new(4)
  getter release = Channel(Nil).new

  def protocols : Indexable(String)
    {"test-tunnel"}
  end

  def datagrams? : Bool
    true
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new(@tunnels, @release)
  end

  private class Handler < HTTP3::Extension::Handler
    def initialize(@tunnels : Channel(HTTP3::Tunnel), @release : Channel(Nil))
    end

    def accept_connect(request : HTTP3::ConnectRequest) : Nil
      tunnel = request.accept
      @tunnels.send(tunnel)
      # Do NOT read from the tunnel until released so client writes hit flow control.
      @release.receive?
      tunnel.close
    end
  end
end

describe "HTTP3 review regressions" do
  describe "Tunnel mid-write close and timeout (H1)" do
    it "resets instead of killing the shared connection when closed mid-write from another fiber" do
      ext = TestConnectExtension.new
      config = HTTP3::Config.new
      config.quic.stream_window = 16_384
      config.quic.send_buffer_size = 16_384

      app = handler do |context|
        body = context.request.body.try(&.gets_to_end) || ""
        context.response.print("ok:#{body.bytesize}")
      end

      with_server(app, config, extensions: {ext}) do |port|
        client = new_client(port, config: config, extensions: {TestConnectExtension.new})
        begin
          tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/t")
          tunnel.wait_accepted
          # Server never reads from the tunnel, so a large write blocks on flow control.
          big = Bytes.new(256_000, 0x41_u8)
          writer = in_fiber { tunnel.write(big) }
          sleep 30.milliseconds
          tunnel.close
          receive(writer).should be_a(IO::Error)

          # Unrelated request on the SAME connection must still succeed.
          response = client.post("/after", body: "hello world")
          response.status_code.should eq 200
          response.body.should eq "ok:11"
        ensure
          ext.release.close
          client.close
        end
      end
    end

    it "resets instead of killing the shared connection after write_timeout" do
      ext = TestConnectExtension.new
      config = HTTP3::Config.new
      config.quic.stream_window = 16_384
      config.quic.send_buffer_size = 16_384

      app = handler(&.response.print("alive"))

      with_server(app, config, extensions: {ext}) do |port|
        client = new_client(port, config: config, extensions: {TestConnectExtension.new})
        begin
          tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/t")
          tunnel.wait_accepted
          tunnel.write_timeout = 30.milliseconds
          expect_raises(IO::TimeoutError) { tunnel.write(Bytes.new(256_000, 0x42_u8)) }
          # Further writes on the broken frame must also be rejected.
          expect_raises(IO::Error) { tunnel.write("more".to_slice) }
          tunnel.close

          response = client.get("/still-alive")
          response.status_code.should eq 200
          response.body.should eq "alive"
        ensure
          ext.release.close
          client.close
        end
      end
    end
  end

  it "routes extension bidirectional streams after GOAWAY while refusing new HTTP requests" do
    ext = TestBidiExtension.new
    gate = Channel(Nil).new
    started = Channel(Nil).new
    app = handler do |context|
      started.send(nil)
      gate.receive?
      context.response.print("done")
    end

    with_server(app, extensions: {ext}) do |port, server|
      client = new_client(port, extensions: {TestBidiExtension.new})
      begin
        # Keep one request open so shutdown stays in the draining phase after final GOAWAY.
        inflight = in_fiber { client.get("/hold").body }
        wait(started)
        conn = client.connection
        closing = in_fiber { server.close(5.seconds) }
        eventually { server.connections.first?.try(&.@goaway_id) != nil }

        # A new bidirectional extension stream above goaway_id must still work.
        stream = conn.open_stream(:bidirectional, TestBidiExtension::FRAME_TYPE)
        stream << "ping"
        stream.close_write
        stream.gets_to_end.should eq "ping"
        stream.close

        # A new HTTP request above goaway_id on the raw session must be refused.
        req_stream = conn.session.open_stream
        req_stream.write(Raw.get("/rejected"))
        req_stream.close_write
        expect_raises(QUIC::StreamReset) { req_stream.gets_to_end }.code.should eq HTTP3::ErrorCode::RequestRejected.value
        req_stream.close

        gate.close
        receive(inflight).should eq "done"
        receive(closing)
      ensure
        gate.close
        client.close
      end
    end
  end

  it "does not cut off a request accepted during idle shutdown at header_timeout (M1)" do
    config = HTTP3::Config.new
    config.idle_timeout = 80.milliseconds
    config.header_timeout = 100.milliseconds

    started = Channel(Nil).new(1)
    app = handler do |context|
      if context.request.path == "/slow"
        started.send(nil)
        sleep 250.milliseconds
      end
      context.response.print("completed")
    end

    with_server(app, config) do |port, server|
      RawClient.open(port) do |client|
        client.request(Raw.get("/warmup")).body.should eq "completed"
        conn = server.connections.first
        # Trigger idle shutdown directly (`shutdown(nil)`) while a request is accepted.
        slow = in_fiber { client.request(Raw.get("/slow")).body }
        receive(started)
        shutdown = in_fiber { conn.shutdown(nil) }
        # Even though /slow takes 250ms (> header_timeout of 100ms), idle shutdown
        # must let the accepted request finish cleanly.
        receive(slow).should eq "completed"
        receive(shutdown)
      end
    end
  end

  it "wakes queued open_request on GOAWAY and bounds waiting by read_timeout (M2)" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 1
    started = Channel(Nil).new
    gate = Channel(Nil).new
    app = handler do |context|
      if context.request.path == "/slow"
        started.send(nil)
        gate.receive?
      end
      context.response.print(context.request.path)
    end

    with_server(app, config) do |port|
      # 1) read_timeout bounds open_request when write_timeout is nil.
      client1 = HTTP3::Client.new("127.0.0.1", port, Fixtures.client_context)
      client1.read_timeout = 150.milliseconds
      slow1 = in_fiber { client1.get("/slow").body }
      receive(started)
      begin
        expect_raises(IO::TimeoutError) { client1.get("/queued") }
      ensure
        gate.close
        receive(slow1)
        client1.close
      end

      # 2) GOAWAY unblocks a queued open_request so Client retries on a fresh connection.
      gate2 = Channel(Nil).new
      started2 = Channel(Nil).new
      app2 = handler do |context|
        if context.request.path == "/slow"
          started2.send(nil)
          gate2.receive?
        end
        context.response.print(context.request.path)
      end
      with_server(app2, config) do |port2, server2|
        client2 = new_client(port2)
        begin
          slow2 = in_fiber { client2.get("/slow").body }
          receive(started2)
          conn = server2.connections.first
          queued = in_fiber { client2.get("/after-goaway").body }
          sleep 30.milliseconds
          # Trigger GOAWAY on that server connection while /after-goaway waits for a stream.
          spawn { conn.shutdown(5.seconds) }
          receive(queued).should eq "/after-goaway"
          gate2.close
          receive(slow2).should eq "/slow"
        ensure
          gate2.close
          client2.close
        end
      end
    end
  end

  it "detects forwarded Early-Data: 1 headers (M3)" do
    forwarded = Channel(Bool).new(2)
    app = handler do |context|
      req = context.request.as(HTTP3::Server::Request)
      forwarded.send(req.forwarded_early_data?)
      context.response.print("ok")
    end

    with_client(app) do |client|
      client.get("/plain").body.should eq "ok"
      receive(forwarded).should be_false
      client.get("/proxied", HTTP::Headers{"Early-Data" => "1"}).body.should eq "ok"
      receive(forwarded).should be_true
    end
  end

  it "refuses sending datagrams after Tunnel#close_write (L1)" do
    ext = TestConnectExtension.new
    with_server(handler { }, extensions: {ext}) do |port|
      client = new_client(port, extensions: {TestConnectExtension.new})
      begin
        tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/d")
        tunnel.wait_accepted
        tunnel.close_write
        expect_raises(IO::Error) { tunnel.send_datagram("nope".to_slice) }
        expect_raises(IO::Error) { tunnel.send_datagram?("nope".to_slice) }
        tunnel.close
      ensure
        ext.release.close
        client.close
      end
    end
  end

  it "does not leak trailers set before a handler raises onto the 500 response (L2)" do
    app = handler do |context|
      response = context.response.as(HTTP3::Server::Response)
      response.trailers["x-status"] = "complete"
      raise "handler failed"
    end

    with_client(app) do |client|
      response = client.get("/boom")
      response.status_code.should eq 500
      response.trailers.should be_nil
    end
  end

  it "omits content-length on 2xx responses to plain CONNECT (L3)" do
    app = handler do |context|
      context.response.status = :ok
    end

    with_server(app) do |port|
      RawClient.open(port) do |client|
        headers = QPACK::Headers.new([{":method", "CONNECT"}, {":authority", "example.com:443"}])
        response = client.request(Raw.frame(1, QPACK::Encoder.new.encode(0_u64, headers)))
        response.status.should eq "200"
        response.headers.any? { |name, _| name == "content-length" }.should be_false
      end
    end
  end

  it "does not leak a slot when a task raises in HTTP3::Slots (L4)" do
    slots = HTTP3::Slots.new(1)
    done = Channel(Nil).new(1)
    slots.take { raise "unexpected" }.should be_true
    slots.take { done.send(nil) }.should be_true
    receive(done)
  end

  it "rejects PRIORITY_UPDATE beyond the stream limit with H3_ID_ERROR (L5)" do
    with_server(handler(&.response.print("ok"))) do |port|
      RawClient.open(port) do |client|
        # Default max_streams_bidi is 128 (max valid ID 508); stream ID 4000 is far beyond.
        payload = IO::Memory.new
        HTTP3::Varint.write(payload, 4000_u64)
        payload << "u=0"
        client.control.write(Raw.frame(0xf0700, payload.to_slice))
        reason = client.session.wait_closed(LIMIT)
        reason.code.should eq HTTP3::ErrorCode::IdError.value
      end
    end
  end

  it "uploads IO::Memory bodies larger than SMALL_BODY directly and supports LimitedBody#peek (P1 & P3)" do
    app = handler do |context|
      data = context.request.body.try(&.gets_to_end) || ""
      context.response.print("line1\nline2:#{data.bytesize}\n")
    end

    client_config = HTTP3::Config.new
    client_config.max_response_body_size = 1024
    with_client(app, client_config: client_config) do |client|
      payload = "x" * 10_000
      client.post("/upload", body: payload) do |response|
        response.body_io.peek.should_not(be_nil).empty?.should be_false
        response.body_io.gets.should eq "line1"
        response.body_io.gets.should eq "line2:10000"
      end
    end
  end

  it "keeps incoming datagrams open across a zero-length Tunnel#read (Round 2 H1)" do
    ext = TestConnectExtension.new
    with_server(handler { }, extensions: {ext}) do |port|
      client = new_client(port, extensions: {TestConnectExtension.new})
      begin
        tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/d")
        tunnel.wait_accepted
        server_tunnel = receive(ext.tunnels)
        server_tunnel << "abcdef"

        # IO.copy with a limit triggers a final zero-length read on tunnel.
        dst = IO::Memory.new
        IO.copy(tunnel, dst, 3)
        dst.to_s.should eq "abc"

        server_tunnel.send_datagram("ping".to_slice)
        tunnel.receive_datagram(LIMIT).should eq "ping".to_slice

        tunnel.close
        server_tunnel.close
      ensure
        ext.release.close
        client.close
      end
    end
  end

  it "preserves already-sent tunnel data when a write fails with zero progress after close_write (Round 2 M1)" do
    ext = TestConnectExtension.new
    with_server(handler { }, extensions: {ext}) do |port|
      client = new_client(port, extensions: {TestConnectExtension.new})
      begin
        tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/d")
        tunnel.wait_accepted
        server_tunnel = receive(ext.tunnels)

        payload = Bytes.new(32_768, 0x5a_u8)
        tunnel.write(payload)
        tunnel.close_write
        expect_raises(IO::Error) { tunnel.write(Bytes[1]) }
        tunnel.close

        received = server_tunnel.gets_to_end
        received.bytesize.should eq payload.size
        server_tunnel.close
      ensure
        ext.release.close
        client.close
      end
    end
  end

  it "does not leak DatagramRouter stream log entries on failed or client requests (Round 2 M3 & L2)" do
    server_router = HTTP3::DatagramRouter.new(16, early: true)
    100.times do |i|
      id = (i * 4).to_u64
      server_router.close(id)
    end
    server_router.@streams.complete?.should be_true

    client_router = HTTP3::DatagramRouter.new(16, early: false)
    client_router.open(400_u64)
    client_router.@streams.complete?.should be_true
    client_router.close
    server_router.close
  end

  it "does not let a skipped stream ID defeat server idle_timeout (Round 2 M4)" do
    config = HTTP3::Config.new
    config.idle_timeout = 150.milliseconds
    config.header_timeout = 150.milliseconds
    with_server(handler(&.response.print("ok")), config) do |port|
      RawClient.open(port) do |client|
        # Open stream 0 and stream 4, only send data on stream 4 so stream 0 is skipped.
        s0 = client.session.open_stream
        s4 = client.session.open_stream
        headers = QPACK::Headers.new([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}])
        s4.write(Raw.frame(1, QPACK::Encoder.new.encode(4_u64, headers)))
        s4.close_write
        s4.gets_to_end
        s4.close

        started = Time.instant
        client.session.wait_closed(3.seconds)
        (Time.instant - started).should be < 2.seconds
        s0.close
      end
    end
  end

  it "does not kill a draining connection on PRIORITY_UPDATE for a post-GOAWAY stream (Round 2 M5)" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 4
    started = Channel(Nil).new
    gate = Channel(Nil).new
    app = handler do |context|
      if context.request.path == "/hold"
        started.send(nil)
        gate.receive?
      end
      context.response.print("ok")
    end

    with_server(app, config) do |port, server|
      RawClient.open(port) do |client|
        enc = QPACK::Encoder.new
        hold_req = client.session.open_stream
        hold_req.write(Raw.frame(1, enc.encode(hold_req.id.to_u64, QPACK::Headers.new([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/hold"}]))))
        hold_req.close_write
        receive(started)

        conn = server.connections.first
        spawn { conn.shutdown(5.seconds) }
        eventually { !conn.@goaway_id.nil? }

        # Open and let the server refuse several streams after GOAWAY, advancing
        # the stream credit window beyond @streams.next_id + max_streams_bidi * 4.
        5.times do
          s = client.session.open_stream(timeout: LIMIT)
          s.write(Raw.frame(1, enc.encode(s.id.to_u64, QPACK::Headers.new([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/x"}]))))
          s.close_write
          expect_raises(QUIC::StreamReset) { s.gets_to_end }
          s.close
        end

        next_stream = client.session.open_stream(timeout: LIMIT)
        payload = IO::Memory.new
        HTTP3::Varint.write(payload, next_stream.id.to_u64)
        payload << "u=0"
        client.control.write(Raw.frame(0xf0700, payload.to_slice))
        next_stream.close

        # The in-flight /hold request must still complete without H3_ID_ERROR.
        gate.close
        hold_req.gets_to_end.should_not be_empty
        hold_req.close
      end
    end
  end

  it "does not send an increasing GOAWAY ID on overlapping shutdown calls (Round 2 M6)" do
    started = Channel(Nil).new
    gate = Channel(Nil).new
    app = handler do |context|
      started.send(nil)
      gate.receive?
      context.response.print("done")
    end

    with_server(app) do |port, server|
      client = new_client(port)
      begin
        req = in_fiber { client.get("/slow").body }
        receive(started)
        conn = server.connections.first
        s1 = in_fiber { conn.shutdown(5.seconds) }
        eventually { !conn.@goaway_id.nil? }
        # A second overlapping shutdown must not emit MAX_REQUEST_ID again.
        s2 = in_fiber { conn.shutdown(5.seconds) }
        sleep 30.milliseconds
        gate.close
        receive(req).should eq "done"
        receive(s1)
        receive(s2)
      ensure
        gate.close
        client.close
      end
    end
  end

  it "does not reconnect a queued request when Client#close is called (Round 2 M7)" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 1
    started = Channel(Nil).new
    gate = Channel(Nil).new
    app = handler do |context|
      if context.request.path == "/slow"
        started.send(nil)
        gate.receive?
      end
      context.response.print("ok")
    end

    with_server(app, config) do |port|
      client = new_client(port)
      slow = in_fiber { client.get("/slow").body }
      receive(started)
      queued_err = Channel(Exception?).new(1)
      spawn do
        client.get("/queued")
        queued_err.send(nil)
      rescue ex
        queued_err.send(ex)
      end
      sleep 30.milliseconds
      client.close
      gate.close
      receive(queued_err).should be_a(IO::Error)
      begin
        receive(slow)
      rescue IO::Error
      end
    end
  end

  it "sends QPACK Stream Cancellation if a request dies before its first frame type (Round 2 M8)" do
    with_server(handler(&.response.print("ok"))) do |port|
      RawClient.open(port) do |client|
        req = client.session.open_stream
        req.reset(HTTP3::ErrorCode::RequestCancelled.value)
        req.close

        # Wait for the QPACK decoder stream (stream type 0x03) and check for
        # Stream Cancellation for stream 0 (0x40).
        decoder_stream = nil
        3.times do
          s = client.session.accept_stream(LIMIT).should_not be_nil
          next unless s.kind.unidirectional?
          if HTTP3::Varint.read(s) == 0x03_u64
            decoder_stream = s
            break
          end
        end
        ds = decoder_stream.should_not be_nil
        ds.read_timeout = LIMIT
        ds.read_byte.should eq 0x40_u8
      end
    end
  end

  it "finishes idle shutdown when the last request ends while a stream ID is skipped (Round 3 M1)" do
    config = HTTP3::Config.new
    config.idle_timeout = 150.milliseconds
    config.header_timeout = 200.milliseconds
    app = handler do |context|
      # Outlast header_timeout (200ms) so the server enters the active-request wait branch.
      sleep 450.milliseconds if context.request.path == "/late"
      context.response.print("ok")
    end

    with_server(app, config) do |port, server|
      RawClient.open(port) do |client|
        # Skip stream 0 and stream 4 initially; complete stream 8 so the connection
        # goes idle with goaway_id = 12 while streams 0 and 4 are missing.
        s0 = client.session.open_stream
        s4 = client.session.open_stream
        s8 = client.session.open_stream
        enc = QPACK::Encoder.new
        s8.write(Raw.frame(1, enc.encode(8_u64, QPACK::Headers.new([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}]))))
        s8.close_write
        s8.gets_to_end
        s8.close

        conn = server.connections.first
        eventually { !conn.@goaway_id.nil? }

        # Send a request on stream 4 (< goaway_id) that outlasts header_timeout while
        # stream 0 stays skipped; once stream 4 ends, idle shutdown must wake and close.
        s4.write(Raw.frame(1, enc.encode(4_u64, QPACK::Headers.new([{":method", "GET"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/late"}]))))
        s4.close_write
        s4.gets_to_end.should_not be_empty
        s4.close

        started = Time.instant
        client.session.wait_closed(3.seconds)
        (Time.instant - started).should be < 2.seconds
        s0.close
      end
    end
  end

  it "closes immediately with QPACK_DECOMPRESSION_FAILED when a timed-out blocked section later fails (Round 3 L1)" do
    config = HTTP3::Config.new
    # Blocked trailers wait on header_timeout, not read_timeout.
    config.header_timeout = 150.milliseconds
    timed_out = Channel(Nil).new(1)
    app = handler do |context|
      begin
        context.request.body.try(&.gets_to_end)
      rescue IO::TimeoutError
        timed_out.send(nil)
      end
      sleep 2.seconds
      context.response.print("ok")
    end

    with_server(app, config) do |port|
      RawClient.open(port) do |client|
        enc = QPACK::Encoder.new
        s0 = client.session.open_stream
        head = enc.encode(0_u64, QPACK::Headers.new([{":method", "POST"}, {":scheme", "https"}, {":authority", "example.com"}, {":path", "/"}]))
        # Send HEADERS, DATA, then a blocked malformed trailer section (RIC=1, invalid static index 99).
        s0.write(Raw.frame(1, head))
        s0.write(Raw.frame(0, "hi".to_slice))
        s0.write(Raw.frame(1, Bytes[0x02, 0x00, 0xff, 0x24]))
        s0.close_write

        # Wait until the handler's trailer read has actually timed out.
        receive(timed_out)
        # Now send the QPACK encoder insert that unblocks the malformed trailer section.
        qenc = client.session.open_stream(:unidirectional)
        qenc.write(Bytes[0x02, 0x3f, 0xe1, 0x1f, 0x41, 0x61, 0x01, 0x31])
        started = Time.instant
        reason = client.session.wait_closed(1.second)
        (Time.instant - started).should be < 500.milliseconds
        reason.code.should eq HTTP3::ErrorCode::QpackDecompressionFailed.value
        s0.close
        qenc.close
      end
    end
  end

  it "reports QUIC::StopSending instead of generic error on writes after an interrupted frame (Round 3 L2)" do
    config = HTTP3::Config.new
    config.quic.stream_window = 16_384
    config.quic.max_stream_window = 16_384
    config.quic.send_buffer_size = 16_384
    ext = TestConnectExtension.new
    with_server(handler { }, config, extensions: {ext}) do |port|
      client = new_client(port, config: config, extensions: {TestConnectExtension.new})
      begin
        tunnel = client.connection.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/t")
        tunnel.wait_accepted
        server_tunnel = receive(ext.tunnels)

        # Block a large write partway through a DATA frame, then interrupt with STOP_SENDING.
        write_error = Channel(Exception?).new(1)
        spawn do
          begin
            tunnel.write(Bytes.new(128_000, 1_u8))
            write_error.send(nil)
          rescue ex
            write_error.send(ex)
          end
        end
        eventually { tunnel.@message.stream.bytes_written > 0 }
        server_tunnel.stop_sending(HTTP3::ErrorCode::RequestCancelled)

        receive(write_error).should be_a(QUIC::StopSending)
        expect_raises(QUIC::StopSending) { tunnel.write(Bytes.new(16, 1_u8)) }
        tunnel.close
        server_tunnel.close
      ensure
        ext.release.close
        client.close
      end
    end
  end

  it "does not reconnect when Client#close races with a retry (Round 3 Low 1)" do
    with_server(handler { }) do |port, server|
      client = new_client(port)
      begin
        # Capture generation before close; a retry attempting to reconnect with the old generation must fail.
        generation = client.@connector.@close_generation
        client.close
        expect_raises(HTTP3::Error, "closed") { client.@connector.connection(nil, generation: generation) }
        server.connections.size.should eq 0
      ensure
        client.close
      end
    end
  end

  it "returns false from Tunnel#send_datagram? without waiting when peer SETTINGS have not arrived" do
    config = HTTP3::Config.new
    config.header_timeout = 1.second
    ext = TestConnectExtension.new
    with_server(handler { }, config, extensions: {ext}) do |port|
      # Raw QUIC client sends extended CONNECT without opening a control stream / SETTINGS.
      RawClient.open(port, control: nil) do |client|
        enc = QPACK::Encoder.new
        s0 = client.session.open_stream
        headers = QPACK::Headers.new([
          {":method", "CONNECT"},
          {":protocol", "test-tunnel"},
          {":scheme", "https"},
          {":authority", "127.0.0.1:#{port}"},
          {":path", "/t"},
        ])
        s0.write(Raw.frame(1, enc.encode(0_u64, headers)))
        server_tunnel = receive(ext.tunnels)
        started = Time.instant
        server_tunnel.send_datagram?("hi".to_slice).should be_false
        (Time.instant - started).should be < 200.milliseconds
        # Once the connection closes, send_datagram? must raise instead of returning false forever.
        client.session.close(0x100)
        eventually { !server_tunnel.@connection.session.close_reason.nil? }
        expect_raises(QUIC::ConnectionError) { server_tunnel.send_datagram?("hi".to_slice) }
        server_tunnel.close
        s0.close
      ensure
        ext.release.close
      end
    end
  end

  it "joins split cookie headers in linear time and preserves order" do
    fields = QPACK::Headers.new
    fields.add(":method", "GET")
    fields.add(":scheme", "https")
    fields.add(":authority", "example.com")
    fields.add(":path", "/")
    500.times { |i| fields.add("cookie", "k#{i}=v#{i}") }
    headers = HTTP3::Fields.parse(fields) { |_, _| }
    headers["cookie"].should start_with("k0=v0; k1=v1; ")
    headers["cookie"].should end_with("; k499=v499")
  end

  it "resets the stream instead of leaking QPACK pins when a subsequent write_head times out with no progress" do
    config = HTTP3::Config.new
    config.quic.send_buffer_size = 2000
    client_quic = QUIC::Config.new
    client_quic.stream_window = 1000
    client_quic.max_stream_window = 1000
    timed_out = Channel(Bool).new(1)
    app = handler do |context|
      response = context.response.as(HTTP3::Server::Response)
      message = context.request.as(HTTP3::Server::Request).@message
      stream = message.stream
      response.inform(:early_hints, HTTP::Headers{"x-first" => "a" * 20})
      # Fill the remaining client stream window (1000) + server send buffer (2000) to the exact byte.
      total = 1000 + 2000 - stream.bytes_written
      stream.write_timeout = 5.seconds
      stream.write(Raw.frame(0x21, Bytes.new(total - 3)))
      sleep 50.milliseconds
      stream.write_timeout = 50.milliseconds
      before = stream.bytes_written
      hit_timeout = false
      begin
        response.inform(:early_hints, HTTP::Headers{"x-first" => "a" * 20, "x-second" => "b" * 20})
      rescue IO::TimeoutError
        hit_timeout = stream.bytes_written == before && message.@write_broken
      end
      timed_out.send(hit_timeout)
    end
    with_server(app, config) do |port, server|
      RawClient.open(port, control: Raw.settings({1 => 4096, 7 => 16}), config: client_quic) do |client|
        decoder_stream = Raw.open(client.session, 3)
        eventually { !server.connections.first?.try(&.peer_settings?).nil? }
        s0 = client.send(Raw.get("/"))
        receive(timed_out).should be_true
        # Because the second write_head timed out after @head_sent, closing the response must reset the stream.
        expect_raises(QUIC::StreamReset) { s0.gets_to_end }
        # On receiving the stream reset, the peer sends QPACK Stream Cancellation and releases all pins.
        decoder_stream.write(Bytes[0x40])
        eventually { server.connections.first.@encoder.outstanding_section_count == 0 }
        s0.close
        decoder_stream.close
      end
    end
  end

  it "responds with 500 rather than resetting when oversized final headers follow a 1xx response" do
    app = handler do |context|
      response = context.response.as(HTTP3::Server::Response)
      response.inform(:early_hints, HTTP::Headers{"link" => "</a.css>; rel=preload"})
      response.headers["x-huge"] = "x" * 20_000
      response.print("body")
    end
    with_server(app) do |port|
      client_config = HTTP3::Config.new
      client_config.max_header_size = 4096
      client = new_client(port, config: client_config)
      begin
        client.get("/").status.should eq HTTP::Status::INTERNAL_SERVER_ERROR
      ensure
        client.close
      end
    end
  end

  it "allows ClientConnection#connect with timeout: Time::Span.zero when settings are known" do
    ext = TestConnectExtension.new
    with_server(handler { }, extensions: {ext}) do |port|
      client = new_client(port, extensions: {TestConnectExtension.new})
      begin
        conn = client.connection
        conn.peer_settings
        tunnel = conn.connect("test-tunnel", authority: "127.0.0.1:#{port}", path: "/z", timeout: Time::Span.zero)
        tunnel.wait_accepted
        tunnel.close
      ensure
        ext.release.close
        client.close
      end
    end
  end

  it "honors waiting_since for QPACK-blocked headers during slow uploads and after finished uploads" do
    serve_blocked = ->(delay : Time::Span, trailers : Bool, before : QUIC::Stream ->) do
      ->(session : QUIC::Session) do
        enc = QPACK::Encoder.new(capacity: 4096)
        enc.apply_settings(4096, 16)
        ins = Raw.open(session, 2)
        while stream = session.accept_stream
          next unless stream.bidirectional?
          before.call(stream)
          fields = QPACK::Headers.new
          fields.add(":status", "200") unless trailers
          fields.add("x-custom", "value")
          stream.write(Raw.frame(1, enc.encode(stream.id.to_u64, fields)))
          stream.close_write
          sleep delay
          enc.write_instructions(ins)
        end
      end
    end

    # 1) Slow upload (800ms) with read_timeout=200ms and QPACK delay=400ms must succeed.
    with_raw_server(serve_blocked.call(400.milliseconds, false, ->(_s : QUIC::Stream) { })) do |raw|
      client = HTTP3::Client.new("127.0.0.1", raw.port, Fixtures.client_context)
      client.read_timeout = 200.milliseconds
      chunks = 0
      slow_body = ProducerIO.new { (chunks += 1) > 4 ? Bytes.empty : (sleep 200.milliseconds; Bytes.new(512)) }
      begin
        client.post("/", body: slow_body).status.should eq HTTP::Status::OK
      ensure
        client.close
      end
    end

    # 2) Finished POST upload followed by a 500ms streamed download and blocked trailers (50ms)
    # with read_timeout=250ms must still give the trailers the full read_timeout from arrival.
    post_download = ->(stream : QUIC::Stream) do
      stream.read_timeout = LIMIT
      stream.skip_to_end
      stream.write(Raw.headers([{":status", "200"}]))
      4.times { sleep 120.milliseconds; stream.write(Raw.data("x" * 64)) }
    end
    with_raw_server(serve_blocked.call(50.milliseconds, true, post_download)) do |raw|
      client = HTTP3::Client.new("127.0.0.1", raw.port, Fixtures.client_context)
      client.read_timeout = 250.milliseconds
      begin
        response = client.post("/", body: "0123456789" * 10_000)
        response.status.should eq HTTP::Status::OK
        response.body.bytesize.should eq 256
      ensure
        client.close
      end
    end
  end
end
