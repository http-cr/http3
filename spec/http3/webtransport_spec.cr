require "../spec_helper"

describe "WebTransport over HTTP/3 (draft-ietf-webtrans-http3)" do
  describe "WebTransport SETTINGS" do
    it "encodes and decodes SETTINGS_ENABLE_WEBTRANSPORT (0x2b603742) and SETTINGS_WEBTRANSPORT_MAX_SESSIONS (0xc671706a)" do
      frame = HTTP3::SettingsFrame.new
      frame.enable_connect_protocol = true
      frame.h3_datagram = true
      frame.enable_webtransport = true
      frame.webtransport_max_sessions = 16_u64

      wire = frame.encode
      io = IO::Memory.new(wire, writable: false)
      decoded_type, length, payload_io = HTTP3::Frame.decode_header(io)
      decoded_type.should eq(HTTP3::FrameType::SETTINGS.value)

      decoded = HTTP3::SettingsFrame.decode(payload_io, length)
      settings = decoded.as_settings
      settings.enable_connect_protocol.should be_true
      settings.h3_datagram.should be_true
      settings.enable_webtransport.should be_true
      settings.webtransport_max_sessions.should eq(16_u64)
    end
  end

  describe "WebTransport Capsules (RFC 9297 + draft-ietf-webtrans-http3)" do
    it "encodes and decodes CLOSE_WEBTRANSPORT_SESSION (0x2843)" do
      capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(42_u32, "goodbye")
      wire = capsule.encode
      io = IO::Memory.new(wire, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      close_cap = decoded.as(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      close_cap.type.should eq(0x2843_u64)
      close_cap.error_code.should eq(42_u32)
      close_cap.error_message.should eq("goodbye")
    end

    it "encodes and decodes DRAIN_WEBTRANSPORT_SESSION (0x78ae)" do
      capsule = HTTP3::Capsule::DrainWebTransportSessionCapsule.new
      wire = capsule.encode
      io = IO::Memory.new(wire, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::DrainWebTransportSessionCapsule)
      decoded.type.should eq(0x78ae_u64)
    end
  end

  describe "RFC 9220 Extended CONNECT for WebTransport" do
    it "accepts Extended CONNECT with :method=CONNECT, :protocol=webtransport, :scheme, :authority, :path" do
      handler = HTTP3::ExtendedConnectHandler.new
      handled = false
      handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebTransport) do |_stream, _headers|
        handled = true
      end

      mock_session = MockQUIC::Session.new(MockQUIC::Session::Role::Server)
      mock_session.start
      conn = HTTP3::Connection.new(mock_session, HTTP3::Connection::Role::Server)
      quic_stream = mock_session.open_stream(MockQUIC::Stream::Kind::Bidirectional)
      stream = HTTP3::Stream.new(conn, quic_stream)

      headers = HTTP::Headers.new
      headers[":method"] = "CONNECT"
      headers[":protocol"] = "webtransport"
      headers[":scheme"] = "https"
      headers[":authority"] = "example.com:443"
      headers[":path"] = "/wt"

      handler.handle(stream, headers).should be_true
      handled.should be_true
    end

    it "wraps CLOSE_WEBTRANSPORT_SESSION capsule in an HTTP/3 DATA frame" do
      mock_session = MockQUIC::Session.new(MockQUIC::Session::Role::Server)
      mock_session.start
      conn = HTTP3::Connection.new(mock_session, HTTP3::Connection::Role::Server)
      quic_stream = mock_session.open_stream(MockQUIC::Stream::Kind::Bidirectional)
      stream = HTTP3::Stream.new(conn, quic_stream)

      wt = HTTP3::WebTransportSession.new(stream, "/wt")
      wt.close(7_u32, "done")

      io = IO::Memory.new(quic_stream.written_data, writable: false)
      frame_type, length, payload_io = HTTP3::Frame.decode_header(io)
      frame_type.should eq(HTTP3::FrameType::DATA.value)
      data_frame = HTTP3::DataFrame.decode(payload_io, length)

      cap_io = IO::Memory.new(data_frame.data, writable: false)
      cap = HTTP3::Capsule.decode(cap_io).as(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      cap.error_code.should eq(7_u32)
      cap.error_message.should eq("done")
    end
  end
end
