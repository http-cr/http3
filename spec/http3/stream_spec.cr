require "../spec_helper"

describe HTTP3::Stream do
  describe "#send_headers" do
    it "sends a HEADERS frame" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"

      stream.send_headers(headers)

      written = quic_stream.written_data
      written.size.should be > 0

      # Decode to verify it's a HEADERS frame
      io = IO::Memory.new(written, writable: false)
      frame_type = HTTP3::VarInt.decode(io)
      frame_type.should eq(HTTP3::FrameType::HEADERS.value)
    end
  end

  describe "#send_data" do
    it "sends a DATA frame" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      data = Bytes[1, 2, 3, 4, 5]
      stream.send_data(data)

      written = quic_stream.written_data
      written.size.should be > 0

      # Decode to verify it's a DATA frame
      io = IO::Memory.new(written, writable: false)
      frame_type = HTTP3::VarInt.decode(io)
      frame_type.should eq(HTTP3::FrameType::DATA.value)

      frame_length = HTTP3::VarInt.decode(io)
      frame_length.should eq(5)

      payload = Bytes.new(frame_length)
      io.read_fully(payload)
      payload.should eq(data)
    end
  end

  describe "#finish" do
    it "finishes the QUIC stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      stream.finish

      quic_stream.finished_writing?.should be_true
    end
  end

  describe "#read_headers" do
    it "reads HEADERS frame from stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Encode headers using connection's encoder
      test_headers = HTTP::Headers.new
      test_headers[":method"] = "GET"
      test_headers[":scheme"] = "https"
      test_headers[":path"] = "/"
      test_headers[":authority"] = "example.com"

      encoded_headers, _encoder_instructions, _required_insert_count, _blocks = connection.qpack_encoder.encode(test_headers)

      # Create HEADERS frame
      headers_frame = HTTP3::HeadersFrame.new(encoded_headers)
      frame_bytes = headers_frame.encode

      # Inject into stream
      quic_stream.inject_data(frame_bytes)

      # Read headers
      decoded_headers = stream.read_headers

      decoded_headers[":method"].should eq("GET")
      decoded_headers[":scheme"].should eq("https")
      decoded_headers[":path"].should eq("/")
    end
  end

  describe "#read_data" do
    it "reads DATA frames" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Create and inject DATA frame
      test_data = Bytes[1, 2, 3, 4, 5]
      data_frame = HTTP3::DataFrame.new(test_data)
      frame_bytes = data_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Read data
      read_data = stream.read_data

      read_data.should_not be_nil
      if data = read_data
        data.should eq(test_data)
      end
    end

    it "returns nil for non-DATA frames" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Encode headers using connection's encoder
      test_headers = HTTP::Headers.new
      test_headers[":method"] = "GET"
      test_headers[":scheme"] = "https"
      test_headers[":path"] = "/"
      test_headers[":authority"] = "example.com"

      encoded_headers, _encoder_instructions, _required_insert_count, _blocks = connection.qpack_encoder.encode(test_headers)

      # Create HEADERS frame (not DATA)
      headers_frame = HTTP3::HeadersFrame.new(encoded_headers)
      frame_bytes = headers_frame.encode

      quic_stream.inject_data(frame_bytes)

      # read_data should return nil for HEADERS frame
      read_data = stream.read_data

      read_data.should be_nil
    end
  end

  describe "error handling" do
    it "raises H3_FRAME_UNEXPECTED for DATA before HEADERS" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Inject DATA frame first (before HEADERS)
      test_data = Bytes[1, 2, 3, 4, 5]
      data_frame = HTTP3::DataFrame.new(test_data)
      frame_bytes = data_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Reading headers should raise FRAME_UNEXPECTED
      expect_raises(HTTP3::Exception, /DATA frame before HEADERS/) do
        stream.read_headers
      end
    end

    it "raises H3_FRAME_UNEXPECTED for SETTINGS on request stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Inject SETTINGS frame on request stream (not allowed)
      settings_frame = HTTP3::SettingsFrame.new
      frame_bytes = settings_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Reading should raise FRAME_UNEXPECTED
      expect_raises(HTTP3::Exception, /not allowed on request stream/) do
        stream.read_headers
      end
    end

    it "raises H3_FRAME_UNEXPECTED for GOAWAY on request stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Inject GOAWAY frame on request stream (not allowed)
      goaway_frame = HTTP3::GoawayFrame.new(0_u64)
      frame_bytes = goaway_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Reading should raise FRAME_UNEXPECTED
      expect_raises(HTTP3::Exception, /not allowed on request stream/) do
        stream.read_headers
      end
    end

    it "raises H3_FRAME_UNEXPECTED for MAX_PUSH_ID on request stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Inject MAX_PUSH_ID frame on request stream (not allowed)
      max_push_frame = HTTP3::MaxPushIdFrame.new(100_u64)
      frame_bytes = max_push_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Reading should raise FRAME_UNEXPECTED
      expect_raises(HTTP3::Exception, /not allowed on request stream/) do
        stream.read_headers
      end
    end

    it "raises H3_FRAME_UNEXPECTED for CANCEL_PUSH on request stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Inject CANCEL_PUSH frame on request stream (not allowed)
      cancel_push_frame = HTTP3::CancelPushFrame.new(42_u64)
      frame_bytes = cancel_push_frame.encode

      quic_stream.inject_data(frame_bytes)

      # Reading should raise FRAME_UNEXPECTED
      expect_raises(HTTP3::Exception, /not allowed on request stream/) do
        stream.read_headers
      end
    end

    it "handles close_with_error correctly" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Close with error code
      stream.close_with_error(HTTP3::Error::REQUEST_CANCELLED)

      # Verify stream was closed with correct error code
      quic_stream.close_error_code.should eq(HTTP3::Error::REQUEST_CANCELLED.to_u64)
    end

    it "handles large payloads" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Create large payload (1 MB)
      large_data = Bytes.new(1024 * 1024) { |i| (i % 256).to_u8 }

      # Should be able to send large payload without error
      stream.send_data(large_data)

      written = quic_stream.written_data
      written.size.should be > 0

      # Verify it's a DATA frame
      io = IO::Memory.new(written, writable: false)
      frame_type = HTTP3::VarInt.decode(io)
      frame_type.should eq(HTTP3::FrameType::DATA.value)

      # Verify frame length
      frame_length = HTTP3::VarInt.decode(io)
      frame_length.should eq(large_data.size)
    end
  end

  describe "ResponseOutput" do
    it "writes DATA frames" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      output = HTTP3::Stream::ResponseOutput.new(stream)

      data = "Hello, world!"
      output.write(data.to_slice)

      written = quic_stream.written_data
      written.size.should be > 0

      # Should contain DATA frame
      io = IO::Memory.new(written, writable: false)
      frame_type = HTTP3::VarInt.decode(io)
      frame_type.should eq(HTTP3::FrameType::DATA.value)
    end

    it "closes the stream when closed" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      output = HTTP3::Stream::ResponseOutput.new(stream)

      output.close

      output.closed?.should be_true
      quic_stream.finished_writing?.should be_true
    end

    it "writes headers when write_headers is called" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      output = HTTP3::Stream::ResponseOutput.new(stream)

      headers = HTTP::Headers.new
      headers[":status"] = "200"
      headers["content-type"] = "text/plain"

      output.write_headers(headers)

      written = quic_stream.written_data
      written.size.should be > 0
    end
  end

  describe "RFC 9114 compliance" do
    it "rejects multiple HEADERS frames on same stream" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"

      # Send headers once
      stream.send_headers(headers)

      # Try to send headers again
      expect_raises(HTTP3::Exception, /Headers already sent/) do
        stream.send_headers(headers)
      end
    end

    it "rejects multiple read_headers calls" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Encode headers using connection's encoder
      test_headers = HTTP::Headers.new
      test_headers[":method"] = "GET"
      test_headers[":scheme"] = "https"
      test_headers[":path"] = "/"
      test_headers[":authority"] = "example.com"

      encoded_headers, _encoder_instructions, _required_insert_count, _blocks = connection.qpack_encoder.encode(test_headers)

      # Create and inject HEADERS frame twice
      headers_frame = HTTP3::HeadersFrame.new(encoded_headers)
      quic_stream.inject_data(headers_frame.encode)
      quic_stream.inject_data(headers_frame.encode)

      # Read headers once
      stream.read_headers

      # Try to read headers again
      expect_raises(HTTP3::Exception, /Multiple HEADERS frames/) do
        stream.read_headers
      end
    end

    it "validates Content-Length during body read" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Encode headers with Content-Length
      test_headers = HTTP::Headers.new
      test_headers[":method"] = "POST"
      test_headers[":scheme"] = "https"
      test_headers[":path"] = "/"
      test_headers[":authority"] = "example.com"
      test_headers["content-length"] = "5"

      encoded_headers, _encoder_instructions, _required_insert_count, _blocks = connection.qpack_encoder.encode(test_headers)

      # Inject HEADERS frame
      headers_frame = HTTP3::HeadersFrame.new(encoded_headers)
      quic_stream.inject_data(headers_frame.encode)

      # Read headers to set up Content-Length expectation
      headers = stream.read_headers
      headers["content-length"].should eq("5")

      # Now inject a DATA frame with too much data (10 bytes when Content-Length is 5)
      large_data = Bytes.new(10, 0xFF_u8)
      data_frame = HTTP3::DataFrame.new(large_data)
      quic_stream.inject_data(data_frame.encode)

      # Reading this data should raise MESSAGE_ERROR because it exceeds Content-Length
      expect_raises(HTTP3::Exception, /Body exceeds Content-Length/) do
        stream.read_data
      end
    end

    it "detects incomplete requests when stream ends without headers" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Close the stream without sending any data
      quic_stream.finish

      # Validate completion should raise REQUEST_INCOMPLETE
      expect_raises(HTTP3::Exception, /closed without receiving headers/) do
        stream.validate_completion
      end
    end

    it "enforces MAX_FIELD_SECTION_SIZE" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

      # Set a smaller MAX_FIELD_SECTION_SIZE for testing (100 bytes)
      # This allows us to test with a small frame that fits in the read buffer
      connection.@settings.max_field_section_size = 100

      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Encode a valid header block whose uncompressed size (> 150 bytes) exceeds 100 bytes
      big_headers = HTTP::Headers.new
      big_headers[":method"] = "GET"
      big_headers[":scheme"] = "https"
      big_headers[":path"] = "/"
      big_headers[":authority"] = "example.com"
      big_headers["x-large"] = "a" * 120
      large_encoded_headers, _, _, _ = connection.qpack_encoder.encode(big_headers)
      headers_frame = HTTP3::HeadersFrame.new(large_encoded_headers)

      # Inject the frame
      quic_stream.inject_data(headers_frame.encode)

      # Reading headers should raise EXCESSIVE_LOAD because uncompressed size exceeds the limit
      expect_raises(HTTP3::Exception, /exceeds MAX_FIELD_SECTION_SIZE/) do
        stream.read_headers
      end
    end
  end

  describe "trailer support" do
    it "sends trailers after headers and data" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Send headers
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      stream.send_headers(headers)

      # Send data
      data = Bytes[1, 2, 3, 4, 5]
      stream.send_data(data)

      # Send trailers
      trailers = HTTP::Headers.new
      trailers["x-checksum"] = "abc123"
      trailers["x-timing"] = "100ms"
      stream.send_trailers(trailers)

      # Verify trailers were written
      written = quic_stream.written_data
      written.size.should be > 0
    end

    it "raises error if trailers sent before headers" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      trailers = HTTP::Headers.new
      trailers["x-checksum"] = "abc123"

      expect_raises(HTTP3::Exception, /Cannot send trailers before headers/) do
        stream.send_trailers(trailers)
      end
    end

    it "raises error if trailers sent twice" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Send headers
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      stream.send_headers(headers)

      # Send trailers
      trailers = HTTP::Headers.new
      trailers["x-checksum"] = "abc123"
      stream.send_trailers(trailers)

      # Try to send trailers again
      expect_raises(HTTP3::Exception, /Trailers already sent/) do
        stream.send_trailers(trailers)
      end
    end

    it "reads trailers after data" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Prepare request headers
      request_headers = HTTP::Headers.new
      request_headers[":method"] = "GET"
      request_headers[":scheme"] = "https"
      request_headers[":path"] = "/"
      request_headers[":authority"] = "example.com"

      # Use a separate encoder for this test to avoid QPACK blocking
      test_encoder = QPACK::Encoder.new
      test_decoder = connection.qpack_decoder

      # Encode headers
      encoded_headers, encoder_instructions, _, _ = test_encoder.encode(request_headers, quic_stream.id)

      # Process encoder instructions if any
      unless encoder_instructions.empty?
        test_decoder.process_encoder_instructions(encoder_instructions)
      end

      headers_frame = HTTP3::HeadersFrame.new(encoded_headers)

      # Inject headers frame
      quic_stream.inject_data(headers_frame.encode)

      # Read headers
      received_headers = stream.read_headers
      received_headers[":method"].should eq("GET")

      # Inject DATA frame
      data = Bytes[1, 2, 3, 4, 5]
      data_frame = HTTP3::DataFrame.new(data)
      quic_stream.inject_data(data_frame.encode)

      # Read data
      received_data = stream.read_data
      received_data.should eq(data)

      # Prepare trailers
      trailers = HTTP::Headers.new
      trailers["x-checksum"] = "abc123"

      # Encode trailers
      encoded_trailers, trailer_instructions, _, _ = test_encoder.encode(trailers, quic_stream.id)

      # Process trailer encoder instructions if any
      unless trailer_instructions.empty?
        test_decoder.process_encoder_instructions(trailer_instructions)
      end

      trailers_frame = HTTP3::HeadersFrame.new(encoded_trailers)

      # Inject trailers frame
      quic_stream.inject_data(trailers_frame.encode)

      # Read trailers
      received_trailers = stream.read_trailers
      received_trailers.should_not be_nil
      received_trailers.try(&.["x-checksum"]).should eq("abc123")
    end

    it "returns nil when no trailers present" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)
      quic_stream = session.open_stream(:bidirectional)
      stream = HTTP3::Stream.new(connection, quic_stream)

      # Try to read trailers without any data
      trailers = stream.read_trailers
      trailers.should be_nil
    end
  end
end
