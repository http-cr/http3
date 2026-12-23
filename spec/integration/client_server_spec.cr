require "../spec_helper"
require "../../src/http3/client"
require "../../src/http3/multi_session_server"

private def generate_temp_cert_and_key : {String, String}
  dir = "/tmp/http3_integration_certs_#{Process.pid}"
  Dir.mkdir_p(dir)
  cert = File.join(dir, "server.crt")
  key = File.join(dir, "server.key")
  unless File.exists?(cert) && File.exists?(key)
    Process.run("openssl", [
      "req", "-x509", "-newkey", "rsa:2048",
      "-keyout", key, "-out", cert,
      "-days", "1", "-nodes", "-subj", "/CN=localhost",
    ])
  end
  {cert, key}
end

private def read_quic_stream_to_end(stream : QUIC::Stream, timeout : Time::Span = 3.seconds) : String
  buf = Bytes.new(1024)
  deadline = Time.instant + timeout
  received = IO::Memory.new
  while Time.instant < deadline
    n = stream.read(buf)
    if n > 0
      received.write(buf[0, n])
      break if stream.finished_reading?
    elsif stream.finished_reading?
      break
    else
      sleep 5.milliseconds
    end
  end
  received.to_s
end

private def echo_single_datagram(wt : HTTP3::WebTransportSession, timeout : Time::Span = 3.seconds) : Nil
  deadline = Time.instant + timeout
  while Time.instant < deadline
    if dgram = wt.read_datagram
      wt.send_datagram("dgram-echo:#{String.new(dgram)}".to_slice)
      break
    end
    sleep 5.milliseconds
  end
end

private def forward_close_capsule(wt : HTTP3::WebTransportSession, channel : Channel(HTTP3::Capsule::CloseWebTransportSessionCapsule?)) : Nil
  cap = wt.read_capsule
  if cap.is_a?(HTTP3::Capsule::CloseWebTransportSessionCapsule)
    channel.send(cap)
  else
    channel.send(nil)
  end
end

describe "HTTP/3 & WebTransport Client <-> Server integration" do
  it "exchanges HTTP/3 GET and POST requests over real QUIC/TLS" do
    cert, key = generate_temp_cert_and_key
    ssl_ctx = OpenSSL::SSL::Context::Server.new
    ssl_ctx.certificate_chain = cert
    ssl_ctx.private_key = key

    handler = ->(ctx : HTTP::Server::Context) do
      case {ctx.request.method, ctx.request.path}
      when {"GET", "/hello"}
        ctx.response.status_code = 200
        ctx.response.content_type = "text/plain"
        ctx.response.headers["x-protocol"] = ctx.request.version
        ctx.response.print "hello over http3"
      when {"POST", "/echo"}
        body = ctx.request.body.try(&.gets_to_end) || ""
        ctx.response.status_code = 200
        ctx.response.content_type = "text/plain"
        ctx.response.print "echo:#{body}"
      else
        ctx.response.status_code = 404
        ctx.response.print "not found"
      end
    end

    server = HTTP3::MultiSessionServer.new("127.0.0.1", 0, ssl_ctx, handler)
    spawn { server.listen }

    # Wait for endpoint to bind
    50.times do
      Fiber.yield
      break if server.endpoint.started?
      sleep 5.milliseconds
    end
    port = server.endpoint.bound_address.port
    port.should be > 0

    begin
      HTTP3::Client.new("127.0.0.1", port, verify_mode: OpenSSL::SSL::VerifyMode::NONE, timeout: 5.seconds) do |client|
        resp = client.get("/hello")
        resp.status_code.should eq(200)
        resp.body.should eq("hello over http3")
        resp.headers["x-protocol"]?.should eq("HTTP/3")

        post_resp = client.post("/echo", body: "payload-123")
        post_resp.status_code.should eq(200)
        post_resp.body.should eq("echo:payload-123")
      end
    ensure
      server.stop
    end
  end

  it "establishes a live WebTransport session with datagrams, bidi/uni streams, and CLOSE capsule" do
    cert, key = generate_temp_cert_and_key
    ssl_ctx = OpenSSL::SSL::Context::Server.new
    ssl_ctx.certificate_chain = cert
    ssl_ctx.private_key = key

    handler = ->(ctx : HTTP::Server::Context) do
      ctx.response.status_code = 200
      ctx.response.print "ok"
    end

    server_uni_received = Channel(String).new(1)
    server_close_received = Channel(HTTP3::Capsule::CloseWebTransportSessionCapsule?).new(1)

    server = HTTP3::MultiSessionServer.new("127.0.0.1", 0, ssl_ctx, handler)
    server.on_webtransport = ->(wt : HTTP3::WebTransportSession) do
      wt.accept

      wt.on_bidi_stream = ->(qs : QUIC::Stream) do
        received = read_quic_stream_to_end(qs)
        qs.write("bidi-echo:#{received}".to_slice)
        qs.finish
        nil
      end

      wt.on_uni_stream = ->(qs : QUIC::Stream) do
        server_uni_received.send(read_quic_stream_to_end(qs))
        nil
      end

      spawn { echo_single_datagram(wt) }
      spawn { forward_close_capsule(wt, server_close_received) }

      nil
    end

    spawn { server.listen }
    50.times do
      Fiber.yield
      break if server.endpoint.started?
      sleep 5.milliseconds
    end
    port = server.endpoint.bound_address.port

    begin
      HTTP3::Client.new("127.0.0.1", port, verify_mode: OpenSSL::SSL::VerifyMode::NONE, timeout: 5.seconds) do |client|
        wt = client.connect_webtransport("/wt-echo")
        wt.path.should eq("/wt-echo")

        # Give peer SETTINGS a moment to finish exchanging so datagrams are enabled on both sides
        sleep 30.milliseconds

        # 1. Datagram echo
        wt.send_datagram("ping-dgram".to_slice)
        dgram_reply : Bytes? = nil
        deadline = Time.instant + 3.seconds
        while Time.instant < deadline
          if d = wt.read_datagram
            dgram_reply = d
            break
          end
          sleep 5.milliseconds
        end
        dgram_reply.should_not be_nil
        if reply = dgram_reply
          String.new(reply).should eq("dgram-echo:ping-dgram")
        end

        # 2. Bidirectional WebTransport stream (0x41 + session_id)
        bidi = wt.open_bidi_stream
        bidi.write("hello-bidi".to_slice)
        bidi.finish

        bidi_reply = IO::Memory.new
        buf = Bytes.new(1024)
        deadline = Time.instant + 3.seconds
        while Time.instant < deadline
          n = bidi.read(buf)
          if n > 0
            bidi_reply.write(buf[0, n])
            break if bidi.finished_reading?
          elsif bidi.finished_reading?
            break
          else
            sleep 5.milliseconds
          end
        end
        bidi_reply.to_s.should eq("bidi-echo:hello-bidi")

        # 3. Unidirectional WebTransport stream (0x54 + session_id)
        uni = wt.open_uni_stream
        uni.write("hello-uni".to_slice)
        uni.finish

        select
        when msg = server_uni_received.receive
          msg.should eq("hello-uni")
        when timeout(3.seconds)
          fail "Timed out waiting for server to receive WebTransport uni stream"
        end

        # 4. Graceful CLOSE_WEBTRANSPORT_SESSION capsule
        wt.close(42_u32, "bye")
        select
        when cap = server_close_received.receive
          cap.should_not be_nil
          if close_cap = cap
            close_cap.error_code.should eq(42_u32)
            close_cap.error_message.should eq("bye")
          end
        when timeout(3.seconds)
          fail "Timed out waiting for server to receive CLOSE_WEBTRANSPORT_SESSION capsule"
        end
      end
    ensure
      server.stop
    end
  end
end
