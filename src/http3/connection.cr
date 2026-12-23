require "http/headers"
require "http/server"
require "qpack"
require "quic"

require "./buffered_stream"
require "./error"
require "./frame"
require "./settings"
require "./stream"
require "./stream_protocol"

module HTTP3
  # HTTP/3 Connection (RFC 9114 Section 3).
  #
  # Manages an HTTP/3 connection over a `QUIC::Session` (or `SessionProtocol`
  # test double), including the unidirectional control stream, QPACK encoder
  # and decoder streams, bidirectional request/response streams, RFC 9218
  # priority scheduling, RFC 9114 server push, RFC 9220 Extended CONNECT,
  # RFC 9297 HTTP/3 datagrams, and WebTransport session routing.
  #
  # ```
  # conn = HTTP3::Connection.new(quic_session, HTTP3::Connection::Role::Client)
  # conn.start_streams!
  # stream = conn.send_request("GET", "/", HTTP::Headers{":authority" => "example.com"})
  # headers = stream.read_headers
  # ```
  class Connection
    # :nodoc:
    # Structured logger for HTTP/3 connection events.
    #
    # ```
    # HTTP3::Connection::Log.debug { "Connection initialized" }
    # ```
    Log = ::Log.for(self)

    # :nodoc:
    # Union type for underlying QUIC streams accepted by `Connection`,
    # supporting both production `QUIC::Stream` and `StreamProtocol` test doubles.
    #
    # ```
    # stream : HTTP3::Connection::AnyStream = quic_stream
    # ```
    alias AnyStream = StreamProtocol | QUIC::Stream

    # Endpoint role for an `HTTP3::Connection` (`Client` or `Server`).
    #
    # ```
    # role = HTTP3::Connection::Role::Server
    # ```
    enum Role
      # Client endpoint initiating HTTP/3 requests.
      Client

      # Server endpoint accepting and serving HTTP/3 requests.
      Server
    end

    # The underlying QUIC session (`QUIC::Session` or `SessionProtocol`).
    #
    # ```
    # conn.quic_session
    # ```
    getter quic_session : SessionProtocol | QUIC::Session

    # Whether this connection operates as `Role::Client` or `Role::Server`.
    #
    # ```
    # conn.role # => HTTP3::Connection::Role::Client
    # ```
    getter role : Role

    # The QPACK header encoder for outgoing field sections (RFC 9204).
    #
    # ```
    # conn.qpack_encoder
    # ```
    getter qpack_encoder : QPACK::Encoder

    # The QPACK header decoder for incoming field sections (RFC 9204).
    #
    # ```
    # conn.qpack_decoder
    # ```
    getter qpack_decoder : QPACK::Decoder

    # Map of active HTTP/3 request streams keyed by QUIC stream ID.
    #
    # ```
    # conn.streams.size # => 0
    # ```
    getter streams : Hash(UInt64, Stream)

    # Priority-based stream scheduler (RFC 9218).
    #
    # ```
    # conn.scheduler.empty? # => true
    # ```
    getter scheduler : Scheduler

    # Automatic server push manager (RFC 9114 Section 4.6).
    #
    # ```
    # conn.push_manager.register_push("/", ["/style.css"])
    # ```
    getter push_manager : ServerPushManager

    # Extended CONNECT protocol dispatcher (RFC 9220).
    #
    # ```
    # conn.extended_connect_handler
    # ```
    getter extended_connect_handler : ExtendedConnectHandler

    # Control stream (unidirectional, one per direction)
    @control_stream : AnyStream?

    # QPACK streams (unidirectional)
    @encoder_stream : AnyStream?
    @decoder_stream : AnyStream?

    # Track last known received count for Insert Count Increment
    @last_sent_known_received_count : UInt64 = 0_u64

    # Peer's control stream ID (received)
    @peer_control_stream_id : UInt64?

    # Peer's QPACK stream IDs (received)
    @peer_encoder_stream_id : UInt64?
    @peer_decoder_stream_id : UInt64?

    # Settings from peer
    @peer_settings : SettingsFrame::Settings?

    # Track if peer sent SETTINGS as first frame on control stream (RFC 9114 Section 3.2)
    @peer_control_stream_settings_received : Bool = false

    # Track received GOAWAY stream IDs (RFC 9114 Section 5.2)
    @received_goaway_stream_id : UInt64? = nil

    # Local HTTP/3 settings advertised to the peer in our `SETTINGS` frame.
    #
    # ```
    # conn.settings.qpack_max_table_capacity # => 4096_u64
    # ```
    getter settings : SettingsFrame::Settings

    # Active WebTransport sessions keyed by CONNECT stream ID (draft-ietf-webtrans-http3)
    @webtransport_sessions : Hash(UInt64, WebTransportSession) = {} of UInt64 => WebTransportSession

    # Datagram support (RFC 9297)
    @datagram_enabled : Bool = false

    # Server Push state (RFC 9114 Section 4.6)
    @max_push_id : UInt64 = 0_u64  # Maximum push ID advertised by peer
    @next_push_id : UInt64 = 0_u64 # Next push ID we will use
    @push_streams : Hash(UInt64, Stream) = {} of UInt64 => Stream
    @cancelled_push_ids : Set(UInt64) = Set(UInt64).new
    @received_max_push_id : Bool = false # Track if peer sent MAX_PUSH_ID

    # Handler for processing requests (server only)
    @handler : (HTTP::Server::Context ->)?

    # Callback for new request streams
    @on_stream : Proc(Stream, Nil)?

    # Error state tracking for testing fiber-based errors
    @last_error : HTTP3::Exception?
    @error_mutex : Mutex = Mutex.new

    # Pending error flag to prevent CLOSED_CRITICAL_STREAM race
    @pending_error : HTTP3::Exception? = nil

    # Track if connection is closing to prevent multiple close calls
    @closing : Bool = false

    # Creates a new `HTTP3::Connection` over `quic_session` with the given `role`,
    # optional server request `handler`, and optional local `settings`.
    #
    # If `quic_session.handshake_completed?` is already `true`, the control and
    # QPACK unidirectional streams are opened immediately; otherwise call
    # `#start_streams!` once the QUIC handshake finishes.
    #
    # ```
    # conn = HTTP3::Connection.new(quic_session, HTTP3::Connection::Role::Server, handler: handler)
    # ```
    def initialize(@quic_session, @role : Role, @handler : (HTTP::Server::Context ->)? = nil, settings : SettingsFrame::Settings? = nil)
      # RFC 9204 Section 5: SETTINGS_QPACK_MAX_TABLE_CAPACITY defaults to 0 until peer advertises non-zero capacity
      @qpack_encoder = QPACK::Encoder.new(max_table_size: 0)
      @qpack_decoder = QPACK::Decoder.new
      @streams = {} of UInt64 => Stream
      @settings = settings || begin
        s = SettingsFrame::Settings.new
        s.qpack_max_table_capacity = 4096_u64
        s.max_field_section_size = 16384_u64
        s.qpack_blocked_streams = 100_u64
        s
      end

      # Initialize scheduler, push manager, and extended CONNECT handler
      @scheduler = Scheduler.new
      @push_manager = ServerPushManager.new
      @extended_connect_handler = ExtendedConnectHandler.new

      # HTTP/3 streams will be created after handshake completes
      # Only initialize immediately if handshake is already complete
      # Otherwise, streams will be initialized on first use via ensure_streams_initialized
      if @quic_session.handshake_completed?
        initialize_http3_streams
      end

      Log.debug { "Control streams initialized" }
    end

    # Opens the local HTTP/3 control stream and QPACK encoder/decoder streams
    # and transmits the initial `SETTINGS` frame. Safe to call after the QUIC
    # handshake completes (idempotent).
    #
    # ```
    # quic_session.wait_for_handshake
    # conn.start_streams!
    # ```
    def start_streams! : Nil
      ensure_streams_initialized
    end

    # Ensure HTTP/3 streams are initialized (lazy initialization after handshake)
    private def ensure_streams_initialized
      return if @control_stream # Already initialized

      # Can only create streams after handshake completes
      unless @quic_session.handshake_completed?
        Log.warn { "Attempted to initialize HTTP/3 streams before handshake complete" }
        raise "Cannot create HTTP/3 streams: QUIC handshake not yet complete"
      end

      Log.debug { "Initializing HTTP/3 streams after handshake" }
      initialize_http3_streams
    end

    # Initialize HTTP/3 control and QPACK streams
    # Called after QUIC handshake completes to ensure peer transport parameters allow stream creation
    private def initialize_http3_streams
      # Create control stream (inlined to help type inference with duck typing)
      control_stream = @quic_session.open_stream(:unidirectional)
      control_stream.write(VarInt.encode(0x00_u64))
      @control_stream = control_stream

      # Create QPACK encoder stream (stream type 0x02)
      encoder_stream = @quic_session.open_stream(:unidirectional)
      encoder_stream.write(VarInt.encode(0x02_u64))
      @encoder_stream = encoder_stream

      # Create QPACK decoder stream (stream type 0x03)
      decoder_stream = @quic_session.open_stream(:unidirectional)
      decoder_stream.write(VarInt.encode(0x03_u64))
      @decoder_stream = decoder_stream

      # Send SETTINGS frame on control stream
      send_settings

      # RFC 9114 Section 9: Send GREASE frame to exercise extensibility
      # Implementations SHOULD send frames of unknown types
      send_grease_frame if Random.rand < 0.5 # 50% chance

      Log.debug { "HTTP/3 streams initialized" }
    end

    # Send SETTINGS frame on control stream
    private def send_settings
      if control_stream = @control_stream
        settings_frame = SettingsFrame.new
        settings_frame.qpack_max_table_capacity = @settings.qpack_max_table_capacity
        settings_frame.max_field_section_size = @settings.max_field_section_size
        settings_frame.qpack_blocked_streams = @settings.qpack_blocked_streams
        settings_frame.enable_connect_protocol = true if @settings.enable_connect_protocol
        settings_frame.h3_datagram = true if @settings.h3_datagram
        settings_frame.enable_webtransport = true if @settings.enable_webtransport
        if @settings.webtransport_max_sessions > 0
          settings_frame.webtransport_max_sessions = @settings.webtransport_max_sessions
        end

        # RFC 9114 Section 9: Add GREASE settings to exercise extensibility
        # Settings identifiers of the format 0x1f * N + 0x21 are reserved
        # Endpoints SHOULD include at least one such setting
        grease_id = generate_grease_setting_id
        grease_value = Random.rand(0_u64..1000_u64)
        settings_frame[grease_id] = grease_value

        encoded = settings_frame.encode
        control_stream.write(encoded)

        Log.debug { "Sent SETTINGS frame: #{@settings.inspect} (GREASE: 0x#{grease_id.to_s(16)} = #{grease_value})" }
      end
    end

    # Generate a GREASE setting identifier (RFC 9114 Section 9)
    # Format: 0x1f * N + 0x21 for non-negative integer N
    private def generate_grease_setting_id : UInt64
      n = Random.rand(0..10)
      (0x1f_u64 * n) + 0x21_u64
    end

    # Send a GREASE frame on the control stream (RFC 9114 Section 9)
    # Frames of unknown types may be sent to exercise extensibility
    # Format: 0x1f * N + 0x21 for non-negative integer N
    private def send_grease_frame
      if control_stream = @control_stream
        # Generate reserved frame type (same pattern as settings)
        n = Random.rand(0..10)
        grease_frame_type = (0x1f_u64 * n) + 0x21_u64

        # Generate random payload (0-32 bytes)
        payload_size = Random.rand(0..32)
        payload = Bytes.new(payload_size) { Random.rand(256).to_u8 }

        # Encode frame: type (varint) + length (varint) + payload
        io = IO::Memory.new
        VarInt.encode(io, grease_frame_type)
        VarInt.encode(io, payload.size.to_u64)
        io.write(payload)

        control_stream.write(io.to_slice)

        Log.debug { "Sent GREASE frame: type=0x#{grease_frame_type.to_s(16)}, length=#{payload_size}" }
      end
    end

    # Dispatches a newly opened peer QUIC stream to the appropriate HTTP/3
    # handler (request stream, control stream, QPACK encoder/decoder stream,
    # push stream, or WebTransport stream).
    #
    # ```
    # conn.handle_stream(quic_stream)
    # ```
    def handle_stream(quic_stream : AnyStream)
      Log.debug { "handle_stream called for stream #{quic_stream.id}" }

      # Ensure our HTTP/3 streams are initialized before processing peer streams
      ensure_streams_initialized

      # Read stream type (first varint on unidirectional streams)
      # For bidirectional streams (requests), there's no stream type prefix
      stream_id = quic_stream.id

      if bidirectional?(stream_id)
        # RFC 9114 Section 6.1: Server MUST reject server-initiated bidirectional streams
        if @role == Role::Server && server_initiated?(stream_id)
          error = HTTP3::Exception.new(HTTP3::Error::STREAM_CREATION_ERROR,
            "Server received server-initiated bidirectional stream")
          set_error(error)
          close(error.error_code)
          return
        end

        # Bidirectional stream = request stream
        handle_request_stream(quic_stream)
      else
        # Unidirectional stream - read type prefix
        handle_unidirectional_stream(quic_stream)
      end
    end

    private def bidirectional?(stream_id : UInt64) : Bool
      # QUIC stream IDs: bit 1 indicates directionality
      # 0 = bidirectional, 1 = unidirectional
      (stream_id & 0x02) == 0
    end

    private def server_initiated?(stream_id : UInt64) : Bool
      # QUIC stream IDs: bit 0 indicates initiator
      # 0 = client-initiated, 1 = server-initiated
      (stream_id & 0x01) != 0
    end

    private def handle_unidirectional_stream(quic_stream : AnyStream)
      stream_type = read_stream_type(quic_stream)

      case stream_type
      when 0x00 # Control stream
        handle_peer_control_stream(quic_stream)
      when 0x02 # QPACK encoder stream
        handle_peer_qpack_encoder_stream(quic_stream)
      when 0x03 # QPACK decoder stream
        handle_peer_qpack_decoder_stream(quic_stream)
      when 0x01 # Push stream (RFC 9114 Section 4.6 / 6.2.2)
        if @role == Role::Server
          error = HTTP3::Exception.new(HTTP3::Error::STREAM_CREATION_ERROR,
            "Client MUST NOT open a push stream")
          set_error(error)
          close(error.error_code)
          return
        end
        spawn process_push_stream(quic_stream)
      when 0x54 # WebTransport unidirectional stream (draft-ietf-webtrans-http3)
        handle_webtransport_uni_stream(quic_stream)
      else
        # Unknown stream type - must be ignored per RFC 9114 Section 6.2
        Log.warn { "Unknown stream type #{stream_type} on stream #{quic_stream.id}, ignoring" }
      end
    end

    private def read_stream_type(quic_stream : AnyStream) : UInt64
      # Read first byte to determine varint length
      first_byte_buffer = Bytes.new(1)
      bytes_read = quic_stream.read(first_byte_buffer)

      if bytes_read == 0
        raise "Stream closed before stream type could be read"
      end

      first_byte = first_byte_buffer[0]
      length_prefix = (first_byte >> 6) & 0x03

      # Determine how many additional bytes we need
      total_bytes_needed = case length_prefix
                           when 0x00 then 1 # 1 byte total
                           when 0x01 then 2 # 2 bytes total
                           when 0x02 then 4 # 4 bytes total
                           when 0x03 then 8 # 8 bytes total
                           else           raise "Invalid varint length prefix"
                           end

      # Read remaining bytes if needed
      if total_bytes_needed > 1
        remaining_bytes = Bytes.new(total_bytes_needed - 1)
        bytes_read = quic_stream.read(remaining_bytes)
        raise "Stream closed before varint could be read" if bytes_read < remaining_bytes.size

        # Combine bytes and decode
        all_bytes = Bytes.new(total_bytes_needed)
        all_bytes[0] = first_byte
        remaining_bytes.copy_to(all_bytes[1, remaining_bytes.size])
        VarInt.decode(all_bytes)
      else
        # Single byte varint
        (first_byte & 0x3F).to_u64
      end
    end

    private def raise_critical_stream_closed(message : String) : NoReturn
      existing_error = @error_mutex.synchronize { @pending_error }
      if existing_error && error_priority(existing_error.error_code) > error_priority(HTTP3::Error::CLOSED_CRITICAL_STREAM)
        Log.debug { "#{message}, but using existing higher-priority error: #{existing_error.error_code}" }
        raise existing_error
      end

      closed_error = HTTP3::Exception.new(HTTP3::Error::CLOSED_CRITICAL_STREAM, message)
      set_error(closed_error)
      raise closed_error
    end

    private def handle_critical_stream_http3_error(ex : HTTP3::Exception) : Nil
      set_error(ex)

      if ex.error_code == HTTP3::Error::CLOSED_CRITICAL_STREAM
        Log.debug { "CLOSED_CRITICAL_STREAM detected, deferring close to allow higher-priority errors" }
        sleep 5.milliseconds
        final_error = @error_mutex.synchronize { @pending_error }
        if final_error && final_error.error_code != HTTP3::Error::CLOSED_CRITICAL_STREAM
          Log.debug { "Using higher-priority error: #{final_error.error_code}" }
          close(final_error.error_code)
        else
          close(ex.error_code)
        end
      else
        close(ex.error_code)
      end
    end

    private def check_and_close_on_critical_stream_error(stream_id : UInt64) : Nil
      check_critical_stream_closed(stream_id)
    rescue error : HTTP3::Exception
      set_error(error)
      close(error.error_code)
    end

    # Check if a critical stream was closed
    #
    # RFC 9114 Section 3.2: Closing control, encoder, or decoder streams is a
    # connection error of type H3_CLOSED_CRITICAL_STREAM
    #
    # This method should be called when a stream closes to check if it's critical
    private def check_critical_stream_closed(stream_id : UInt64)
      # Don't override with CLOSED_CRITICAL_STREAM if a more specific error is pending
      return if @pending_error

      if stream_id == @peer_control_stream_id ||
         stream_id == @peer_encoder_stream_id ||
         stream_id == @peer_decoder_stream_id
        raise HTTP3::Exception.new(HTTP3::Error::CLOSED_CRITICAL_STREAM,
          "Critical stream #{stream_id} was closed")
      end
    end

    # Validate that control-only frames are not received on request streams
    #
    # RFC 9114 Section 7.2: SETTINGS, GOAWAY, MAX_PUSH_ID, and CANCEL_PUSH
    # frames MUST only be sent on the control stream
    private def validate_control_only_frame(frame_type : UInt64, stream_id : UInt64)
      control_only = [
        FrameType::SETTINGS.value,
        FrameType::GOAWAY.value,
        FrameType::MAX_PUSH_ID.value,
        FrameType::CANCEL_PUSH.value,
      ]

      if control_only.includes?(frame_type)
        # Check if this is the control stream
        unless stream_id == @peer_control_stream_id
          raise HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
            "Frame type 0x#{frame_type.to_s(16)} only allowed on control stream")
        end
      end
    end

    # Initiates a graceful HTTP/3 connection shutdown by sending a `GOAWAY`
    # frame with `last_stream_id`, waiting up to `drain_timeout` for in-flight
    # requests, and closing the underlying QUIC session.
    #
    # ```
    # conn.shutdown_gracefully(HTTP3::Error::NO_ERROR, last_stream_id: 4_u64, drain_timeout: 2.seconds)
    # ```
    def shutdown_gracefully(error_code : Error | UInt64 = 0_u64, last_stream_id : UInt64 = 0_u64, drain_timeout : Time::Span = 5.seconds)
      # Convert error code to UInt64
      error_value = error_code.is_a?(Error) ? error_code.to_u64 : error_code

      # Send GOAWAY on control stream
      if control_stream = @control_stream
        goaway = GoawayFrame.new(last_stream_id)
        control_stream.write(goaway.encode)
        Log.info { "Sent GOAWAY with stream_id=#{last_stream_id}" }
      end

      # Use QUIC's graceful shutdown if available
      @quic_session.shutdown_gracefully(drain_timeout) do
        # GOAWAY already sent above
      end

      Log.info { "Graceful shutdown complete with error code 0x#{error_value.to_s(16)}" }
    end

    # Immediately closes the HTTP/3 connection with `error_code` (sending a
    # best-effort `GOAWAY` with `last_stream_id` and closing `#quic_session`).
    #
    # ```
    # conn.close(HTTP3::Error::NO_ERROR)
    # ```
    def close(error_code : Error | UInt64 = 0_u64, last_stream_id : UInt64 = 0_u64)
      # Prevent multiple close calls
      return if @closing
      @closing = true

      # CRITICAL: Prefer @pending_error (first error detected via set_error) over passed parameter
      # This ensures the FIRST error wins in race conditions, not the last fiber to call close()
      # Pre-validation ensures set_error() is called BEFORE raise, marking first error
      passed_code = error_code.is_a?(Error) ? error_code.to_u64 : error_code
      error_value = if pending = @pending_error
                      Log.debug { "Using first error (@pending_error): #{pending.error_code} (0x#{pending.error_code.to_u64.to_s(16)})" }
                      pending.error_code.to_u64
                    elsif passed_code != 0_u64
                      Log.debug { "Using passed error code: 0x#{passed_code.to_s(16)}" }
                      passed_code
                    else
                      0_u64
                    end

      Log.debug { "Closing HTTP/3 connection with error code 0x#{error_value.to_s(16)} (#{Error.from_value?(error_value) || "unknown"})" }

      # Send GOAWAY on control stream (best effort)
      if control_stream = @control_stream
        goaway = GoawayFrame.new(last_stream_id)
        begin
          control_stream.write(goaway.encode)
          Log.debug { "Sent GOAWAY frame with stream_id=#{last_stream_id}" }
        rescue ex
          Log.debug { "Failed to send GOAWAY: #{ex.message}" }
        end
      else
        Log.debug { "No control stream available for GOAWAY" }
      end

      # Clean up scheduler and push manager
      @scheduler.clear
      @push_manager.clear_rules

      # Close QUIC session immediately with error code
      Log.debug { "Calling QUIC session close with error code 0x#{error_value.to_s(16)}" }
      @quic_session.close(error_value)
      Log.info { "Closed connection with error code 0x#{error_value.to_s(16)}" }
    end

    # Logs `error` (and optional `message`) and closes the connection with that
    # `HTTP3::Error` code.
    #
    # ```
    # conn.close_with_error(HTTP3::Error::FRAME_UNEXPECTED, "Unexpected frame on control stream")
    # ```
    def close_with_error(error : Error, message : String? = nil)
      Log.error { "Closing connection due to error: #{error} - #{message}" }
      close(error)
    end

    # Registers a callback invoked whenever a new request or push `Stream` is
    # opened by the peer.
    #
    # ```
    # conn.on_stream do |stream|
    #   puts "Opened stream #{stream.quic_stream.id}"
    # end
    # ```
    def on_stream(&block : Stream ->)
      @on_stream = block
    end

    # Dequeues and returns the next highest-priority stream from `#scheduler`,
    # or `nil` if no streams are queued.
    #
    # ```
    # if stream = conn.next_prioritized_stream
    #   # process stream
    # end
    # ```
    def next_prioritized_stream : Stream?
      @scheduler.dequeue
    end

    # Configures automatic HTTP/3 Server Push rules using the `ServerPushConfig` DSL.
    #
    # ```
    # conn.configure_push do |config|
    #   config.on("/") do |path_config|
    #     path_config.push "/style.css", content_type: "text/css"
    #     path_config.push "/app.js", content_type: "application/javascript"
    #   end
    # end
    # ```
    def configure_push(& : ServerPushConfig ->)
      config = ServerPushConfig.new
      yield config
      @push_manager = config.manager
    end

    # Registers an RFC 9220 Extended CONNECT handler for `protocol`.
    #
    # ```
    # conn.register_protocol(HTTP3::ExtendedConnectHandler::Protocol::WebTransport) do |stream, headers|
    #   session = HTTP3::WebTransportSession.new(stream, headers[":path"])
    #   session.accept
    # end
    # ```
    def register_protocol(protocol : ExtendedConnectHandler::Protocol, &handler : Stream, HTTP::Headers ->)
      @extended_connect_handler.register(protocol, &handler)
    end

    # Returns the most recent `HTTP3::Exception` recorded on this connection,
    # or `nil` if no error has occurred.
    #
    # ```
    # if err = conn.last_error
    #   puts err.error_code
    # end
    # ```
    def last_error : HTTP3::Exception?
      @error_mutex.synchronize { @last_error }
    end

    # Set error state (used internally by error handlers)
    # Uses error priority - specific errors override generic ones
    private def set_error(error : HTTP3::Exception)
      @error_mutex.synchronize do
        @last_error = error

        if pending = @pending_error
          if error_priority(error.error_code) > error_priority(pending.error_code)
            Log.debug { "Replacing pending error #{pending.error_code} (priority #{error_priority(pending.error_code)}) with #{error.error_code} (priority #{error_priority(error.error_code)})" }
            @pending_error = error
          end
        else
          @pending_error = error
        end
      end
    end

    # Priority weights used to resolve concurrent HTTP/3 protocol errors so
    # more specific errors take precedence over generic ones (e.g.,
    # `MISSING_SETTINGS` over `CLOSED_CRITICAL_STREAM`).
    #
    # ```
    # HTTP3::Connection::ERROR_PRIORITIES[HTTP3::Error::MISSING_SETTINGS] # => 100
    # ```
    private ERROR_PRIORITIES = {
      Error::MISSING_SETTINGS           => 100,
      Error::SETTINGS_ERROR             => 95,
      Error::MESSAGE_ERROR              => 90,
      Error::QPACK_DECOMPRESSION_FAILED => 85,
      Error::QPACK_ENCODER_STREAM_ERROR => 85,
      Error::QPACK_DECODER_STREAM_ERROR => 85,
      Error::STREAM_CREATION_ERROR      => 80,
      Error::CLOSED_CRITICAL_STREAM     => 75,
      Error::ID_ERROR                   => 70,
      Error::FRAME_UNEXPECTED           => 50,
      Error::FRAME_ERROR                => 45,
      Error::GENERAL_PROTOCOL_ERROR     => 20,
      Error::INTERNAL_ERROR             => 10,
      Error::NO_ERROR                   => 0,
    }

    # Determine error priority - higher values = more specific/important
    # Specific protocol errors should override generic errors
    private def error_priority(error_code : Error) : Int32
      ERROR_PRIORITIES.fetch(error_code, 30)
    end

    # Returns `true` if any `HTTP3::Exception` has been recorded on this connection.
    #
    # ```
    # conn.error? # => false
    # ```
    def error? : Bool
      @error_mutex.synchronize { !@last_error.nil? }
    end

    # :nodoc:
    # Test helper that simulates receiving a `MAX_PUSH_ID` frame with `push_id`
    # from the peer, enabling server push in unit tests.
    #
    # ```
    # conn.test_set_max_push_id(10_u64)
    # ```
    def test_set_max_push_id(push_id : UInt64)
      @max_push_id = push_id
      @received_max_push_id = true
    end
  end
end

require "./connection/control_stream"
require "./connection/qpack_streams"
require "./connection/request_streams"
require "./connection/push_streams"
require "./connection/webtransport"
