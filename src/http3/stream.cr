require "http/headers"
require "quic"

require "./frame"
require "./varint"
require "./stream_protocol"
require "./header_validator"
require "./priority"
require "./response_output"

module HTTP3
  class Connection
  end

  # HTTP/3 Stream
  #
  # Wraps a QUIC stream and handles HTTP/3 framing.
  # Used for request/response streams.
  class Stream
    Log = ::Log.for(self)

    # Type alias for stream types - supports both mock and real QUIC streams
    alias AnyStream = StreamProtocol | QUIC::Stream

    # Stream state machine (RFC 9114 Section 6.1)
    enum State
      # Initial state - stream created but no frames sent/received
      Idle

      # Headers sent/received but stream not yet finished
      Open

      # Local side sent FIN (half-closed local)
      HalfClosedLocal

      # Remote side sent FIN (half-closed remote)
      HalfClosedRemote

      # Both sides finished - stream fully closed
      Closed
    end

    getter connection : Connection
    getter quic_stream : AnyStream

    # Stream state (RFC 9114 Section 6.1)
    @state : State = State::Idle

    # Buffered frames waiting to be processed
    @frame_buffer : IO::Memory

    # State tracking for single request/response per stream (RFC 9114 Section 4.1)
    @headers_sent : Bool = false
    @headers_received : Bool = false

    # Trailer support (RFC 9114 Section 4.1.2)
    # Trailers are carried in a second HEADERS frame after DATA frames
    @trailers_sent : Bool = false
    @trailers_received : Bool = false
    @received_data : Bool = false

    # Content-Length validation (RFC 9114 Section 4.1.2)
    @expected_content_length : UInt64? = nil
    @received_body_bytes : UInt64 = 0_u64

    # Priority (RFC 9218)
    property priority : Priority

    # Datagram support (RFC 9297)
    @datagram_buffer : Array(Bytes)

    def initialize(@connection : Connection, @quic_stream : AnyStream)
      @frame_buffer = IO::Memory.new
      @priority = Priority.new
      @datagram_buffer = [] of Bytes
    end

    # Get current stream state
    def state : State
      @state
    end

    # Transition to a new state with validation
    # RFC 9114 Section 6.1: Stream state transitions
    private def transition_to(new_state : State)
      # Validate transition is legal
      case @state
      when State::Idle
        # From Idle, can transition to Open or Closed
        unless new_state.open? || new_state.closed?
          raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
            "Invalid state transition from Idle to #{new_state}")
        end
      when State::Open
        # From Open, can transition to HalfClosedLocal, HalfClosedRemote, or Closed
        unless new_state.half_closed_local? || new_state.half_closed_remote? || new_state.closed?
          raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
            "Invalid state transition from Open to #{new_state}")
        end
      when State::HalfClosedLocal
        # From HalfClosedLocal, can only transition to Closed
        unless new_state.closed?
          raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
            "Invalid state transition from HalfClosedLocal to #{new_state}")
        end
      when State::HalfClosedRemote
        # From HalfClosedRemote, can only transition to Closed
        unless new_state.closed?
          raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
            "Invalid state transition from HalfClosedRemote to #{new_state}")
        end
      when State::Closed
        # Cannot transition from Closed state
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Stream already closed, cannot transition to #{new_state}")
      end

      Log.debug { "Stream #{@quic_stream.id} state transition: #{@state} → #{new_state}" }
      @state = new_state
    end

    # Check if we can send frames in the current state
    private def validate_can_send_frames
      case @state
      when State::Idle, State::Open, State::HalfClosedRemote
        # Can send frames
      when State::HalfClosedLocal, State::Closed
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
          "Cannot send frames on stream #{@quic_stream.id} in state #{@state}")
      end
    end

    # Check if we can receive frames in the current state
    private def validate_can_receive_frames
      case @state
      when State::Idle, State::Open, State::HalfClosedLocal
        # Can receive frames
      when State::HalfClosedRemote, State::Closed
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
          "Cannot receive frames on stream #{@quic_stream.id} in state #{@state}")
      end
    end

    # Read headers from the stream (reads HEADERS frame)
    def read_headers : HTTP::Headers
      # Validate we can receive frames
      validate_can_receive_frames

      # RFC 9114 Section 4.1: Only one request/response per stream
      if @headers_received
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Multiple HEADERS frames on stream #{@quic_stream.id}")
      end

      # Read frames until we get HEADERS
      loop do
        frame_type_value, frame_length, payload_io = read_frame

        case frame_type_value
        when FrameType::HEADERS.value
          headers_frame = HeadersFrame.decode(payload_io, frame_length)
          @headers_received = true

          # Transition to Open state when headers received
          if @state.idle?
            transition_to(State::Open)
          end

          return decode_headers(headers_frame.encoded_headers)
        when FrameType::DATA.value
          # DATA before HEADERS is a protocol error
          raise HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED, "DATA frame before HEADERS")
        else
          # Skip other frames (unknown frames per RFC 9114 Section 9)
          Log.warn { "Skipping unexpected frame type 0x#{frame_type_value.to_s(16)} on request stream" }
        end
      end
    end

    @pending_trailers_payload : Bytes? = nil
    @frame_buffer_pos : Int64 = 0_i64

    # Read data from the stream (reads DATA frames)
    def read_data : Bytes?
      frame_type_value, frame_length, payload_io = read_frame

      case frame_type_value
      when FrameType::DATA.value
        data_frame = DataFrame.decode(payload_io, frame_length)
        data = data_frame.data
        @received_data = true

        # RFC 9114 Section 4.1.2: Validate Content-Length
        if data
          @received_body_bytes += data.size
          if expected = @expected_content_length
            if @received_body_bytes > expected
              raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR,
                "Body exceeds Content-Length (expected #{expected}, received #{@received_body_bytes})")
            end
          end
        end

        data
      when FrameType::HEADERS.value
        headers_frame = HeadersFrame.decode(payload_io, frame_length)
        @pending_trailers_payload = headers_frame.encoded_headers
        nil
      else
        nil
      end
    end

    # Read trailers from the stream (reads trailing HEADERS frame)
    # RFC 9114 Section 4.1.2: Trailers are carried in a second HEADERS frame
    def read_trailers : HTTP::Headers?
      return nil unless @headers_received
      return nil if @trailers_received

      if pending = @pending_trailers_payload
        @pending_trailers_payload = nil
        @trailers_received = true
        trailers = decode_headers(pending, validate: false)
        HeaderValidator.validate_trailer_headers(trailers)
        return trailers
      end

      begin
        frame_type_value, frame_length, payload_io = read_frame

        case frame_type_value
        when FrameType::HEADERS.value
          headers_frame = HeadersFrame.decode(payload_io, frame_length)
          @trailers_received = true
          trailers = decode_headers(headers_frame.encoded_headers, validate: false)
          HeaderValidator.validate_trailer_headers(trailers)
          trailers
        else
          nil
        end
      rescue IO::EOFError
        if @state.open?
          transition_to(State::HalfClosedRemote)
        elsif @state.half_closed_local?
          transition_to(State::Closed)
        end
        nil
      end
    end

    # Send headers on the stream (sends HEADERS frame)
    def send_headers(headers : HTTP::Headers, validate : Bool = true)
      # Validate we can send frames
      validate_can_send_frames

      # RFC 9114 Section 4.1: Only one request/response per stream
      if @headers_sent
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Headers already sent on stream #{@quic_stream.id}")
      end

      # Validate headers if requested (default: true)
      if validate
        # Determine if this is a request or response based on presence of :method or :status
        if headers.has_key?(":method")
          # Pass Extended CONNECT setting from peer settings
          enable_connect_protocol = @connection.@peer_settings.try(&.enable_connect_protocol) || false
          HeaderValidator.validate_request_headers(headers, enable_connect_protocol)
        elsif headers.has_key?(":status")
          HeaderValidator.validate_response_headers(headers)
        end
      end

      # Encode headers using QPACK
      encoded_headers, encoder_instructions, _required_insert_count, _blocks = @connection.qpack_encoder.encode(headers, @quic_stream.id)

      # Send encoder instructions if any
      unless encoder_instructions.empty?
        if encoder_stream = @connection.@encoder_stream
          encoder_stream.write(encoder_instructions)
        end
      end

      # Create and send HEADERS frame
      headers_frame = HeadersFrame.new(encoded_headers)
      @quic_stream.write(headers_frame.encode)
      @headers_sent = true

      # Transition to Open state when headers sent
      if @state.idle?
        transition_to(State::Open)
      end

      Log.debug { "Sent HEADERS on stream #{@quic_stream.id}" }
    end

    # Send data on the stream (sends DATA frame)
    def send_data(data : Bytes, fin : Bool = false)
      data_frame = DataFrame.new(data)
      encoded = data_frame.encode

      # Handle both StreamProtocol (mock) and QUIC::Stream (real)
      case stream = @quic_stream
      when StreamProtocol
        stream.write(encoded, fin: fin)
      when QUIC::Stream
        stream.write(encoded)
        stream.finish if fin
      end

      Log.debug { "Sent DATA (#{data.size} bytes) on stream #{@quic_stream.id}" }
    end

    # Send trailers on the stream (sends trailing HEADERS frame)
    # RFC 9114 Section 4.1.2: Trailers are carried in a second HEADERS frame
    # Must be called after send_headers and send_data
    def send_trailers(trailers : HTTP::Headers)
      # Validate we can send frames
      validate_can_send_frames

      # Trailers can only be sent after headers
      unless @headers_sent
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Cannot send trailers before headers on stream #{@quic_stream.id}")
      end

      # Can only send trailers once
      if @trailers_sent
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Trailers already sent on stream #{@quic_stream.id}")
      end

      # Validate trailers (RFC 9110 Section 6.5)
      HeaderValidator.validate_trailer_headers(trailers)

      # Encode trailers using QPACK
      encoded_trailers, encoder_instructions, _required_insert_count, _blocks = @connection.qpack_encoder.encode(trailers, @quic_stream.id)

      # Send encoder instructions if any
      unless encoder_instructions.empty?
        if encoder_stream = @connection.@encoder_stream
          encoder_stream.write(encoder_instructions)
        end
      end

      # Create and send trailing HEADERS frame
      trailers_frame = HeadersFrame.new(encoded_trailers)
      @quic_stream.write(trailers_frame.encode)
      @trailers_sent = true

      Log.debug { "Sent trailers on stream #{@quic_stream.id}" }
    end

    # Finish the stream (send FIN)
    def finish
      @quic_stream.finish

      # Update state when we finish sending
      case @state
      when State::Open
        transition_to(State::HalfClosedLocal)
      when State::HalfClosedRemote
        transition_to(State::Closed)
      end
    end

    # Close the stream with an error code
    #
    # Uses per-stream error codes for application-level errors
    # Assumes QUIC::Stream supports close(error_code: UInt64)
    def close_with_error(error : HTTP3::Error)
      @quic_stream.close(error_code: error.to_u64)
      Log.debug { "Closed stream #{@quic_stream.id} with error 0x#{error.to_u64.to_s(16)}" }
    end

    # Check if stream is finished
    def finished? : Bool
      @quic_stream.finished_reading? && @quic_stream.finished_writing?
    end

    # Validate message completeness when stream finishes
    # RFC 9114 Section 4.1.2: Stream closure must not truncate message
    # Should be called when stream receives FIN
    def validate_completion
      # RFC 9114 Section 8.1: H3_REQUEST_INCOMPLETE if stream ends prematurely
      unless @headers_received
        raise HTTP3::Exception.new(HTTP3::Error::REQUEST_INCOMPLETE,
          "Stream #{@quic_stream.id} closed without receiving headers")
      end

      # Validate Content-Length was satisfied
      if expected = @expected_content_length
        if @received_body_bytes < expected
          raise HTTP3::Exception.new(HTTP3::Error::REQUEST_INCOMPLETE,
            "Stream #{@quic_stream.id} closed with incomplete body: expected #{expected}, received #{@received_body_bytes}")
        end
      end

      # Transition state when remote finishes
      case @state
      when State::Open
        transition_to(State::HalfClosedRemote)
      when State::HalfClosedLocal
        transition_to(State::Closed)
      end
    end

    # Prepend raw bytes that were peeked from the underlying QUIC stream
    protected def prepend_buffer(bytes : Bytes) : Nil
      return if bytes.empty?
      @frame_buffer.seek(0, IO::Seek::End)
      @frame_buffer.write(bytes)
    end

    FORBIDDEN_REQUEST_STREAM_FRAMES = Set{
      FrameType::SETTINGS.value,
      FrameType::GOAWAY.value,
      FrameType::MAX_PUSH_ID.value,
      FrameType::CANCEL_PUSH.value,
      0x02_u64,
      0x06_u64,
      0x08_u64,
      0x09_u64,
    }

    # Read a frame from the QUIC stream with persistent cross-read buffering
    # (supports multiple frames per QUIC read, split frames, and frames > 16 KB).
    private def read_frame : {UInt64, UInt64, IO}
      chunk = Bytes.new(16384)

      loop do
        if decoded = try_decode_buffered_frame
          return decoded
        end

        bytes_read = @quic_stream.read(chunk)
        if bytes_read == 0
          handle_empty_stream_read
          next
        end

        @frame_buffer.seek(0, IO::Seek::End)
        @frame_buffer.write(chunk[0, bytes_read])
      end
    end

    private def try_decode_buffered_frame : {UInt64, UInt64, IO}?
      buffered = @frame_buffer.size - @frame_buffer_pos
      return nil unless buffered > 0

      slice = @frame_buffer.to_slice[@frame_buffer_pos, buffered.to_i]
      frame_io = IO::Memory.new(slice, writable: false)
      frame_type_value, frame_length, payload_io = Frame.decode_header(frame_io)

      @frame_buffer_pos += frame_io.pos
      if @frame_buffer_pos >= @frame_buffer.size
        @frame_buffer.clear
        @frame_buffer_pos = 0_i64
      end

      if FORBIDDEN_REQUEST_STREAM_FRAMES.includes?(frame_type_value)
        raise HTTP3::Exception.new(
          HTTP3::Error::FRAME_UNEXPECTED,
          "Frame type 0x#{frame_type_value.to_s(16)} not allowed on request stream"
        )
      end

      {frame_type_value, frame_length, payload_io}
    rescue IO::EOFError
      # Incomplete frame in buffer - need more bytes from QUIC stream
      nil
    end

    private def handle_empty_stream_read : Nil
      if !@quic_stream.finished_reading? && !@quic_stream.is_a?(StreamProtocol)
        sleep 1.millisecond
        return
      end
      validate_completion
      raise IO::EOFError.new("Stream ended")
    end

    # Decode QPACK-encoded headers
    private def decode_headers(encoded : Bytes, validate : Bool = true) : HTTP::Headers
      result = decode_qpack_with_retry(encoded)

      if result.blocked?
        raise HTTP3::Exception.new(HTTP3::Error::QPACK_DECOMPRESSION_FAILED,
          "QPACK decoder blocked on stream #{@quic_stream.id}")
      elsif error = result.error
        raise HTTP3::Exception.new(HTTP3::Error::QPACK_DECOMPRESSION_FAILED,
          "QPACK decompression failed: #{error}")
      elsif qpack_headers = result.headers
        enforce_max_field_section_size(qpack_headers)
        validate_wire_headers(qpack_headers) if validate
        headers = build_http_headers(qpack_headers, validate)
        send_decoder_instruction_section_ack if result.required_insert_count > 0
        headers
      else
        raise HTTP3::Exception.new(HTTP3::Error::QPACK_DECOMPRESSION_FAILED, "QPACK decode failed without error")
      end
    end

    private def decode_qpack_with_retry(encoded : Bytes)
      result = @connection.qpack_decoder.decode(encoded, @quic_stream.id)
      if result.blocked? && !@quic_stream.is_a?(StreamProtocol)
        50.times do
          sleep 1.millisecond
          result = @connection.qpack_decoder.decode(encoded, @quic_stream.id)
          break unless result.blocked?
        end
      end
      result
    end

    # RFC 9114 Section 4.2.2: Enforce MAX_FIELD_SECTION_SIZE on uncompressed field section size
    private def enforce_max_field_section_size(qpack_headers) : Nil
      max_size = @connection.@settings.max_field_section_size
      return unless max_size > 0

      uncompressed_size = 0_u64
      qpack_headers.each do |name, value|
        uncompressed_size += name.bytesize.to_u64 + value.bytesize.to_u64 + 32_u64
      end
      if uncompressed_size > max_size
        raise HTTP3::Exception.new(HTTP3::Error::EXCESSIVE_LOAD,
          "Uncompressed header section size (#{uncompressed_size}) exceeds MAX_FIELD_SECTION_SIZE (#{max_size})")
      end
    end

    # Validate raw wire-ordered QPACK::Headers BEFORE copying into HTTP::Headers
    # (preserves exact wire order for pseudo-header ordering & catches unknown/prohibited pseudo-headers)
    private def validate_wire_headers(qpack_headers) : Nil
      regular_started = false
      seen_pseudos = Set(String).new
      qpack_headers.each do |name, _value|
        name.each_byte do |byte|
          if byte >= 'A'.ord && byte <= 'Z'.ord
            raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Field name must be lowercase: #{name}")
          end
        end
        if name.starts_with?(':')
          if regular_started
            raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Pseudo-header #{name} after regular header")
          end
          if seen_pseudos.includes?(name)
            raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Duplicate pseudo-header: #{name}")
          end
          seen_pseudos.add(name)
        else
          regular_started = true
        end
      end
    end

    private def build_http_headers(qpack_headers, validate : Bool) : HTTP::Headers
      headers = HTTP::Headers.new
      begin
        qpack_headers.each do |name, value|
          headers.add(name, value)
        end
      rescue ex : ArgumentError
        raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Invalid header name: #{ex.message}")
      end

      if validate
        if headers.has_key?(":method")
          enable_connect_protocol = @connection.@settings.enable_connect_protocol
          HeaderValidator.validate_request_headers(headers, enable_connect_protocol)
        elsif headers.has_key?(":status")
          HeaderValidator.validate_response_headers(headers)
        end
      end

      if content_length = headers["content-length"]?
        parsed_cl = content_length.to_u64?
        unless parsed_cl
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Invalid Content-Length header: #{content_length}")
        end
        @expected_content_length = parsed_cl
      end

      headers
    end

    # Send Section Acknowledgment decoder instruction
    # Called after successfully decoding headers (RFC 9204 Section 4.4.1)
    private def send_decoder_instruction_section_ack
      # Generate Section Acknowledgment instruction for this stream
      instruction = @connection.qpack_decoder.section_acknowledgment(@quic_stream.id)

      # Send on decoder stream to peer's encoder
      if decoder_stream = @connection.@decoder_stream
        decoder_stream.write(instruction)
        Log.debug { "Sent Section Acknowledgment for stream #{@quic_stream.id}" }
      end
    end

    # Send Stream Cancellation decoder instruction
    # Should be called when a stream is reset/cancelled (RFC 9204 Section 4.4.2)
    def send_stream_cancellation
      # Generate Stream Cancellation instruction for this stream
      instruction = @connection.qpack_decoder.stream_cancellation(@quic_stream.id)

      # Send on decoder stream to peer's encoder
      if decoder_stream = @connection.@decoder_stream
        decoder_stream.write(instruction)
        Log.debug { "Sent Stream Cancellation for stream #{@quic_stream.id}" }
      end
    end

    # Send a datagram on this stream (RFC 9297)
    def send_datagram(payload : Bytes)
      @connection.send_datagram(@quic_stream.id, payload)
    end

    # Receive a datagram (called by connection)
    def receive_datagram(payload : Bytes)
      @datagram_buffer << payload
    end

    # Read a datagram from the buffer (non-blocking)
    # Returns nil if no datagrams are available
    def read_datagram : Bytes?
      @datagram_buffer.shift?
    end
  end
end
