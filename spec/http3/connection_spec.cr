require "../spec_helper"

describe HTTP3::Connection do
  it "initializes with a QUIC session" do
    session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
    session.start

    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    connection.quic_session.should eq(session)
    connection.role.should eq(HTTP3::Connection::Role::Server)
  end

  it "creates control streams on initialization" do
    session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
    session.start

    _connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    # Should have created 3 unidirectional streams:
    # - Control stream (type 0x00)
    # - QPACK encoder stream (type 0x02)
    # - QPACK decoder stream (type 0x03)
    uni_streams = session.streams.values.select { |stream| stream.kind == MockQUIC::Stream::Kind::Unidirectional }
    uni_streams.size.should eq(3)
  end

  it "sends SETTINGS frame on control stream" do
    session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
    session.start

    _connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    # Find control stream (first unidirectional stream created)
    control_stream = session.streams.values.find { |stream| stream.kind == MockQUIC::Stream::Kind::Unidirectional }
    control_stream.should_not be_nil

    # Check that something was written (stream type + SETTINGS frame)
    if cs = control_stream
      written = cs.written_data
      written.size.should be > 0

      # First byte should be stream type 0x00
      written[0].should eq(0x00)
    end
  end

  describe "#create_request_stream" do
    it "creates a bidirectional stream for requests" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      stream = connection.create_request_stream

      stream.should be_a(HTTP3::Stream)
      stream.quic_stream.kind.should eq(MockQUIC::Stream::Kind::Bidirectional)
    end

    it "tracks the stream in the connection" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      stream = connection.create_request_stream

      connection.streams[stream.quic_stream.id].should eq(stream)
    end
  end

  describe "#send_request" do
    it "sends a GET request" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      headers = HTTP::Headers.new
      headers[":authority"] = "example.com"

      stream = connection.send_request("GET", "/path", headers)

      # Verify HEADERS frame was sent
      mock_stream = stream.quic_stream.as(MockQUIC::Stream)
      written = mock_stream.written_data
      written.size.should be > 0

      # Should start with HEADERS frame type (0x01)
      # After decoding varint frame type and length, we should see frame type 0x01
    end

    it "sends a POST request with body" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      headers = HTTP::Headers.new
      headers[":authority"] = "example.com"
      headers["content-type"] = "application/json"

      body = %({"test": "data"})

      stream = connection.send_request("POST", "/api/test", headers, body)

      # Verify data was sent
      mock_stream = stream.quic_stream.as(MockQUIC::Stream)
      written = mock_stream.written_data
      written.size.should be > 0
    end
  end

  describe "stream handling" do
    it "handles incoming bidirectional streams" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      streams_received = [] of HTTP3::Stream

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      connection.on_stream do |stream|
        streams_received << stream
      end

      # Simulate peer opening a bidirectional stream (client request)
      quic_stream = session.receive_stream(0_u64, MockQUIC::Stream::Kind::Bidirectional)
      req_headers = HTTP::Headers{
        ":method"    => "GET",
        ":scheme"    => "https",
        ":authority" => "example.com",
        ":path"      => "/",
      }
      encoded_headers, _, _, _ = QPACK::Encoder.new(max_table_size: 0).encode(req_headers)
      quic_stream.inject_data(HTTP3::HeadersFrame.new(encoded_headers).encode)

      connection.handle_stream(quic_stream)

      # Give fiber time to execute
      Fiber.yield

      streams_received.size.should eq(1)
      streams_received[0].quic_stream.id.should eq(0)
    end
  end

  describe "error handling" do
    it "raises H3_MISSING_SETTINGS when first control frame is not SETTINGS" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Simulate peer sending control stream with wrong first frame (GOAWAY instead of SETTINGS)
      control_stream = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)

      # Write stream type 0x00 (control stream)
      control_stream.inject_data(Bytes[0x00])

      # Write GOAWAY frame (type 0x07) instead of SETTINGS
      goaway_frame = HTTP3::GoawayFrame.new(0_u64)
      control_stream.inject_data(goaway_frame.encode)

      connection.handle_stream(control_stream)

      # Give fiber time to execute and detect error
      Fiber.yield
      sleep 0.05.seconds

      # Check that error was set
      connection.error?.should be_true
      error = connection.last_error
      error.should_not be_nil
      if err = error
        err.error_code.should eq(HTTP3::Error::MISSING_SETTINGS)
        err.message.to_s.should contain("SETTINGS")
      end
    end

    it "raises H3_STREAM_CREATION_ERROR on duplicate control stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # First control stream
      control_stream1 = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      control_stream1.inject_data(Bytes[0x00]) # Stream type

      # Send SETTINGS frame first
      settings = HTTP3::SettingsFrame.new
      control_stream1.inject_data(settings.encode)

      connection.handle_stream(control_stream1)
      Fiber.yield
      sleep 0.01.seconds

      # Second control stream (duplicate)
      control_stream2 = session.receive_stream(6_u64, MockQUIC::Stream::Kind::Unidirectional)
      control_stream2.inject_data(Bytes[0x00]) # Stream type

      connection.handle_stream(control_stream2)
      connection.error?.should be_true
      err = connection.last_error
      err.should_not be_nil
      if err
        err.error_code.should eq(HTTP3::Error::STREAM_CREATION_ERROR)
        err.message.to_s.should match(/Duplicate control stream/)
      end
    end

    it "raises H3_STREAM_CREATION_ERROR on duplicate QPACK encoder stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # First encoder stream
      encoder_stream1 = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      encoder_stream1.inject_data(Bytes[0x02]) # Stream type

      connection.handle_stream(encoder_stream1)

      # Second encoder stream (duplicate)
      encoder_stream2 = session.receive_stream(6_u64, MockQUIC::Stream::Kind::Unidirectional)
      encoder_stream2.inject_data(Bytes[0x02]) # Stream type

      connection.handle_stream(encoder_stream2)
      connection.error?.should be_true
      err = connection.last_error
      err.should_not be_nil
      if err
        err.error_code.should eq(HTTP3::Error::STREAM_CREATION_ERROR)
        err.message.to_s.should match(/Duplicate QPACK encoder stream/)
      end
    end

    it "raises H3_STREAM_CREATION_ERROR on duplicate QPACK decoder stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # First decoder stream
      decoder_stream1 = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      decoder_stream1.inject_data(Bytes[0x03]) # Stream type

      connection.handle_stream(decoder_stream1)

      # Second decoder stream (duplicate)
      decoder_stream2 = session.receive_stream(6_u64, MockQUIC::Stream::Kind::Unidirectional)
      decoder_stream2.inject_data(Bytes[0x03]) # Stream type

      connection.handle_stream(decoder_stream2)
      connection.error?.should be_true
      err = connection.last_error
      err.should_not be_nil
      if err
        err.error_code.should eq(HTTP3::Error::STREAM_CREATION_ERROR)
        err.message.to_s.should match(/Duplicate QPACK decoder stream/)
      end
    end

    it "raises H3_ID_ERROR when GOAWAY stream ID increases" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create control stream and send SETTINGS first
      control_stream = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      control_stream.inject_data(Bytes[0x00]) # Stream type

      settings = HTTP3::SettingsFrame.new
      control_stream.inject_data(settings.encode)

      # First GOAWAY with stream ID 8
      goaway1 = HTTP3::GoawayFrame.new(8_u64)
      control_stream.inject_data(goaway1.encode)

      # Second GOAWAY with stream ID 12 (increases - should error)
      goaway2 = HTTP3::GoawayFrame.new(12_u64)
      control_stream.inject_data(goaway2.encode)

      connection.handle_stream(control_stream)

      # Give fiber time to execute and detect error
      Fiber.yield
      sleep 0.05.seconds

      # Check that error was set
      connection.error?.should be_true
      error = connection.last_error
      error.should_not be_nil
      if err = error
        err.error_code.should eq(HTTP3::Error::ID_ERROR)
        err.message.to_s.should contain("GOAWAY stream ID")
      end
    end
  end

  describe "#shutdown_gracefully" do
    it "sends GOAWAY frame on control stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Shutdown gracefully
      spawn do
        connection.shutdown_gracefully(drain_timeout: 0.1.seconds)
      end

      Fiber.yield
      sleep 0.05.seconds

      # Find control stream
      control_stream = session.streams.values.find { |stream| stream.kind == MockQUIC::Stream::Kind::Unidirectional }

      if cs = control_stream
        written = cs.written_data
        # Should contain stream type + SETTINGS + GOAWAY
        written.size.should be > 2
      end
    end
  end

  describe "QPACK stream processing" do
    it "accepts QPACK encoder stream from peer" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Simulate peer sending QPACK encoder stream
      encoder_stream = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      encoder_stream.inject_data(Bytes[0x02]) # Stream type 0x02 = QPACK encoder

      connection.handle_stream(encoder_stream)

      # Verify stream was registered
      connection.@peer_encoder_stream_id.should eq(2_u64)
    end

    it "accepts QPACK decoder stream from peer" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Simulate peer sending QPACK decoder stream
      decoder_stream = session.receive_stream(2_u64, MockQUIC::Stream::Kind::Unidirectional)
      decoder_stream.inject_data(Bytes[0x03]) # Stream type 0x03 = QPACK decoder

      connection.handle_stream(decoder_stream)

      # Verify stream was registered
      connection.@peer_decoder_stream_id.should eq(2_u64)
    end

    it "creates encoder and decoder streams on initialization" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      # Verify encoder and decoder streams were created
      connection.@encoder_stream.should_not be_nil
      connection.@decoder_stream.should_not be_nil
    end

    it "handles QPACK dynamic table operations" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      # Create a request stream
      stream = connection.create_request_stream

      # Send headers that might use dynamic table
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      headers["custom-header"] = "value"

      # This should work without blocking
      stream.send_headers(headers)

      # Verify headers were sent
      mock_stream = stream.quic_stream.as(MockQUIC::Stream)
      written = mock_stream.written_data
      written.size.should be > 0
    end
  end

  describe "RFC 9114 compliance" do
    it "rejects reserved HTTP/2 frame types on control stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create a peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build the data to inject
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # Valid SETTINGS frame first
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # Reserved HTTP/2 frame type 0x02 (PRIORITY)
      io.write(HTTP3::VarInt.encode(0x02_u64)) # Frame type
      io.write(HTTP3::VarInt.encode(0_u64))    # Frame length

      # Inject data into stream for reading
      peer_control_stream.inject_data(io.to_slice)

      # Handle the control stream - should raise error in fiber
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      error = connection.last_error
      error.should_not be_nil
      if err = error
        msg = err.message
        msg.should_not be_nil
        msg.to_s.should contain("Reserved HTTP/2 frame type")
      end
    end

    it "rejects duplicate SETTINGS frames" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create a peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build the data to inject
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # First SETTINGS frame
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # Second SETTINGS frame (duplicate)
      io.write(settings.encode)

      # Inject data into stream for reading
      peer_control_stream.inject_data(io.to_slice)

      # Handle the control stream - should raise error in fiber
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      error = connection.last_error
      error.should_not be_nil
      if err = error
        msg = err.message
        msg.should_not be_nil
        msg.to_s.should contain("Duplicate SETTINGS frame")
      end
    end

    it "rejects server-initiated bidirectional streams in server role" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create a server-initiated bidirectional stream (odd stream ID)
      # In QUIC, server-initiated streams have bit 0 set to 1
      peer_stream = MockQUIC::Stream.new(
        session: session,
        id: 1_u64, # Server-initiated (bit 0 = 1)
        kind: MockQUIC::Stream::Kind::Bidirectional
      )

      # Handle the stream should record STREAM_CREATION_ERROR and close connection
      connection.handle_stream(peer_stream)
      connection.error?.should be_true
      err = connection.last_error
      err.should_not be_nil
      if err
        err.error_code.should eq(HTTP3::Error::STREAM_CREATION_ERROR)
        err.message.to_s.should match(/Server received server-initiated bidirectional stream/)
      end
    end

    it "rejects new requests after GOAWAY" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      # Create a peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build the data to inject
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # SETTINGS first
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # GOAWAY
      goaway = HTTP3::GoawayFrame.new(0_u64)
      io.write(goaway.encode)

      # Inject data into stream for reading
      peer_control_stream.inject_data(io.to_slice)

      # Handle the control stream
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      # Try to create a new request stream
      expect_raises(HTTP3::Exception, /Cannot create new request after GOAWAY/) do
        connection.create_request_stream
      end
    end

    it "rejects DATA/HEADERS/PUSH_PROMISE on control stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create a peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build the data to inject
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # Valid SETTINGS frame first
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # DATA frame on control stream (not allowed)
      io.write(HTTP3::VarInt.encode(0x00_u64)) # DATA frame type
      io.write(HTTP3::VarInt.encode(5_u64))    # Frame length
      io.write("hello".to_slice)

      # Inject data into stream for reading
      peer_control_stream.inject_data(io.to_slice)

      # Handle the control stream - should raise error in fiber
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      error = connection.last_error
      error.should_not be_nil
      if err = error
        msg = err.message
        msg.should_not be_nil
        msg.to_s.should contain("not allowed on control stream")
      end
    end
  end

  describe "Server Push" do
    it "sends push promise successfully" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      server = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Open a request stream
      request_stream_quic = session.open_stream(:bidirectional)
      request_stream = HTTP3::Stream.new(server, request_stream_quic)

      # Simulate receiving MAX_PUSH_ID from client to allow pushes
      # In real scenario, client would send MAX_PUSH_ID frame on control stream
      server.test_set_max_push_id(10_u64)

      # Create push promise headers
      push_headers = HTTP::Headers.new
      push_headers[":method"] = "GET"
      push_headers[":scheme"] = "https"
      push_headers[":authority"] = "example.com"
      push_headers[":path"] = "/style.css"

      # Send push promise
      push_stream = server.push_promise(request_stream, push_headers)

      push_stream.should_not be_nil
      if ps = push_stream
        # Verify push stream was created
        ps.should be_a(HTTP3::Stream)
      end
    end

    it "rejects push promise from client" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      client = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

      # Open a request stream
      request_stream_quic = session.open_stream(:bidirectional)
      request_stream = HTTP3::Stream.new(client, request_stream_quic)

      # Create push promise headers
      push_headers = HTTP::Headers.new
      push_headers[":method"] = "GET"
      push_headers[":scheme"] = "https"
      push_headers[":authority"] = "example.com"
      push_headers[":path"] = "/style.css"

      # Client trying to push should raise error
      expect_raises(HTTP3::Exception, /Only servers can send push promises/) do
        client.push_promise(request_stream, push_headers)
      end
    end

    it "respects MAX_PUSH_ID limit" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      server = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Open a request stream
      request_stream_quic = session.open_stream(:bidirectional)
      request_stream = HTTP3::Stream.new(server, request_stream_quic)

      # Simulate receiving MAX_PUSH_ID=0 from client (allows only push ID 0)
      server.test_set_max_push_id(0_u64)

      # Create push promise headers
      push_headers = HTTP::Headers.new
      push_headers[":method"] = "GET"
      push_headers[":scheme"] = "https"
      push_headers[":authority"] = "example.com"
      push_headers[":path"] = "/style.css"

      # With MAX_PUSH_ID of 0, first push (ID 0) should work
      push_stream = server.push_promise(request_stream, push_headers)
      push_stream.should_not be_nil

      # Second push (ID 1) should fail (exceeded limit)
      push_stream2 = server.push_promise(request_stream, push_headers)
      push_stream2.should be_nil
    end

    it "handles CANCEL_PUSH frame" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build control stream data with SETTINGS and CANCEL_PUSH
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # SETTINGS frame (required first)
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # MAX_PUSH_ID frame (client must allow push ID 5 before cancelling it per RFC 9114 §7.2.3)
      max_push_id = HTTP3::MaxPushIdFrame.new(10_u64)
      io.write(max_push_id.encode)
      # CANCEL_PUSH frame
      cancel_push = HTTP3::CancelPushFrame.new(5_u64)
      io.write(cancel_push.encode)

      # Inject data
      peer_control_stream.inject_data(io.to_slice)

      # Handle the stream
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      # Verify no error occurred
      connection.last_error.should be_nil
    end

    it "handles MAX_PUSH_ID frame" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build control stream data
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # SETTINGS frame (required first)
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # MAX_PUSH_ID frame
      max_push_id = HTTP3::MaxPushIdFrame.new(100_u64)
      io.write(max_push_id.encode)

      # Inject data
      peer_control_stream.inject_data(io.to_slice)

      # Handle the stream
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      # Verify no error occurred
      connection.last_error.should be_nil
    end

    it "rejects decreasing MAX_PUSH_ID" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Create peer control stream
      peer_control_stream = session.open_stream(:unidirectional)

      # Build control stream data
      io = IO::Memory.new
      # Stream type 0x00 (control stream)
      io.write(HTTP3::VarInt.encode(0x00_u64))
      # SETTINGS frame (required first)
      settings = HTTP3::SettingsFrame.new
      io.write(settings.encode)
      # MAX_PUSH_ID frame with value 100
      max_push_id1 = HTTP3::MaxPushIdFrame.new(100_u64)
      io.write(max_push_id1.encode)
      # MAX_PUSH_ID frame with value 50 (decreasing - error)
      max_push_id2 = HTTP3::MaxPushIdFrame.new(50_u64)
      io.write(max_push_id2.encode)

      # Inject data
      peer_control_stream.inject_data(io.to_slice)

      # Handle the stream - should raise error
      connection.handle_stream(peer_control_stream)
      sleep 0.01.seconds # Give fiber time to process

      # Verify error occurred
      error = connection.last_error
      error.should_not be_nil
      if err = error
        msg = err.message
        msg.should_not be_nil
        msg.to_s.should contain("MAX_PUSH_ID decreased")
      end
    end
  end
end
