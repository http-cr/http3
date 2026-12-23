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

  # HTTP/3 bidirectional request/response stream (RFC 9114 Section 4.1).
  #
  # Wraps a `QUIC::Stream` (or `StreamProtocol` test double) and handles
  # HTTP/3 `HEADERS` and `DATA` framing, QPACK header compression/decompression,
  # RFC 9114 stream state transitions, Content-Length validation, trailers,
  # RFC 9218 stream priority, and RFC 9297 HTTP/3 datagrams.
  #
  # ```
  # stream = connection.create_request_stream
  # stream.send_headers(HTTP::Headers{
  #   ":method"    => "GET",
  #   ":scheme"    => "https",
  #   ":authority" => "example.com",
  #   ":path"      => "/",
  # })
  # stream.finish
  # response_headers = stream.read_headers
  # ```
  class Stream
    # Structured logger for HTTP/3 stream events.
    #
    # ```
    # HTTP3::Stream::Log.debug { "Reading frame" }
    # ```
    Log = ::Log.for(self)

    # Union type for underlying QUIC streams accepted by `HTTP3::Stream`,
    # supporting both production `QUIC::Stream` and `StreamProtocol` test doubles.
    #
    # ```
    # stream : HTTP3::Stream::AnyStream = quic_stream
    # ```
    alias AnyStream = StreamProtocol | QUIC::Stream

    # HTTP/3 stream lifecycle state machine (RFC 9114 Section 6.1).
    #
    # ```
    # stream.state # => HTTP3::Stream::State::Idle
    # ```
    enum State
      # Initial state: stream created with no frames sent or received yet.
      Idle

      # Active state: headers have been sent or received and neither side has closed.
      Open

      # Local side sent FIN; remote side may still send frames.
      HalfClosedLocal

      # Remote side sent FIN; local side may still send frames.
      HalfClosedRemote

      # Both sides have finished; no further frames may be sent or received.
      Closed
    end

    # The parent `HTTP3::Connection` that owns this stream.
    #
    # ```
    # stream.connection # => connection
    # ```
    getter connection : Connection

    # The underlying QUIC stream (or `StreamProtocol` test double).
    #
    # ```
    # stream.quic_stream.id # => 0_u64
    # ```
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

    # The RFC 9218 `Priority` assigned to this stream.
    #
    # ```
    # stream.priority = HTTP3::Priority.new(1_u8, true)
    # stream.priority.urgency # => 1_u8
    # ```
    property priority : Priority

    # Datagram support (RFC 9297)
    @datagram_buffer : Array(Bytes)

    # Creates a new `HTTP3::Stream` bound to `connection` and `quic_stream`.
    #
    # ```
    # stream = HTTP3::Stream.new(connection, quic_stream)
    # ```
    def initialize(@connection : Connection, @quic_stream : AnyStream)
      @frame_buffer = IO::Memory.new
      @priority = Priority.new
      @datagram_buffer = [] of Bytes
    end

    # Returns the current `State` of this stream.
    #
    # ```
    # stream.state # => HTTP3::Stream::State::Idle
    # ```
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

    # Reads and QPACK-decodes the initial `HEADERS` frame on this stream.
    #
    # Transitions the stream from `State::Idle` to `State::Open`. Raises
    # `HTTP3::Exception` if a `DATA` frame arrives before `HEADERS`, if headers
    # were already received, or if validation/decompression fails.
    #
    # ```
    # headers = stream.read_headers
    # headers[":method"]? # => "GET"
    # ```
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

    # Reads the next `DATA` frame payload from this stream.
    #
    # Returns `Bytes` for a `DATA` frame, or `nil` when a trailing `HEADERS`
    # frame or other non-data frame is encountered (buffering trailers for
    # `#read_trailers`). Raises `IO::EOFError` when the stream ends, or
    # `HTTP3::Exception` (`Error::MESSAGE_ERROR`) if received bytes exceed
    # `Content-Length`.
    #
    # ```
    # while chunk = stream.read_data
    #   body_io.write(chunk)
    # end
    # ```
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

    # Reads and validates trailing headers (a second `HEADERS` frame after
    # `DATA` frames per RFC 9114 Section 4.1.2), or returns `nil` if no
    # trailers were sent before EOF.
    #
    # ```
    # if trailers = stream.read_trailers
    #   puts trailers["x-checksum"]?
    # end
    # ```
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

    # QPACK-encodes and sends `headers` in a `HEADERS` frame on this stream.
    #
    # Validates request/response headers via `HeaderValidator` unless
    # `validate: false` is passed, writes any generated QPACK encoder
    # instructions to the connection's encoder stream, and transitions the
    # stream to `State::Open`.
    #
    # ```
    # stream.send_headers(HTTP::Headers{":status" => "200", "content-type" => "text/plain"})
    # ```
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

    # Sends `data` wrapped in an HTTP/3 `DATA` frame on this stream.
    #
    # Pass `fin: true` to close the write side of the stream immediately after
    # writing this frame.
    #
    # ```
    # stream.send_data("Hello, HTTP/3!".to_slice, fin: true)
    # ```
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

    # Validates, QPACK-encodes, and sends `trailers` as a trailing `HEADERS`
    # frame (RFC 9114 Section 4.1.2). Must be called after `#send_headers`.
    #
    # ```
    # stream.send_trailers(HTTP::Headers{"x-digest" => "abc123"})
    # stream.finish
    # ```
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

    # Finishes the local write side of this stream (sends QUIC FIN) and updates `#state`.
    #
    # ```
    # stream.finish
    # ```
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

    # Abruptly closes/resets this stream with the given `HTTP3::Error` code.
    #
    # ```
    # stream.close_with_error(HTTP3::Error::REQUEST_CANCELLED)
    # ```
    def close_with_error(error : HTTP3::Error)
      @quic_stream.close(error_code: error.to_u64)
      Log.debug { "Closed stream #{@quic_stream.id} with error 0x#{error.to_u64.to_s(16)}" }
    end

    # Returns `true` if both the read and write sides of the underlying QUIC
    # stream have finished.
    #
    # ```
    # stream.finished? # => false
    # ```
    def finished? : Bool
      @quic_stream.finished_reading? && @quic_stream.finished_writing?
    end

    # Validates message completeness when the remote side closes the stream
    # (RFC 9114 Section 4.1.2) and transitions `#state` accordingly.
    #
    # Raises `HTTP3::Exception` (`Error::REQUEST_INCOMPLETE`) if headers were
    # never received or fewer bytes than `Content-Length` arrived.
    #
    # ```
    # stream.validate_completion
    # ```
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

    # Frame type identifiers that are forbidden on HTTP/3 request streams
    # (control-stream-only frames and reserved HTTP/2 frame types).
    #
    # ```
    # HTTP3::Stream::FORBIDDEN_REQUEST_STREAM_FRAMES.includes?(HTTP3::FrameType::SETTINGS.value) # => true
    # ```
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

    # Sends a QPACK Stream Cancellation instruction for this stream on the
    # connection's decoder stream (RFC 9204 Section 4.4.2).
    #
    # ```
    # stream.send_stream_cancellation
    # ```
    def send_stream_cancellation
      # Generate Stream Cancellation instruction for this stream
      instruction = @connection.qpack_decoder.stream_cancellation(@quic_stream.id)

      # Send on decoder stream to peer's encoder
      if decoder_stream = @connection.@decoder_stream
        decoder_stream.write(instruction)
        Log.debug { "Sent Stream Cancellation for stream #{@quic_stream.id}" }
      end
    end

    # Sends an HTTP/3 datagram `payload` associated with this stream (RFC 9297).
    #
    # ```
    # stream.send_datagram("ping".to_slice)
    # ```
    def send_datagram(payload : Bytes)
      @connection.send_datagram(@quic_stream.id, payload)
    end

    # Enqueues an incoming HTTP/3 datagram `payload` delivered by `Connection`.
    #
    # ```
    # stream.receive_datagram("pong".to_slice)
    # ```
    def receive_datagram(payload : Bytes)
      @datagram_buffer << payload
    end

    # Pops and returns the next buffered HTTP/3 datagram for this stream,
    # or `nil` if the buffer is empty (non-blocking).
    #
    # ```
    # if dgram = stream.read_datagram
    #   puts String.new(dgram)
    # end
    # ```
    def read_datagram : Bytes?
      @datagram_buffer.shift?
    end
  end
end
