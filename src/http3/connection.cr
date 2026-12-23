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
  # HTTP/3 Connection
  #
  # Manages an HTTP/3 connection over a QUIC session.
  # Handles control streams, QPACK encoder/decoder streams, and request streams.
  #
  # RFC 9114 Section 3: Connection Setup
  class Connection
    Log = ::Log.for(self)

    # Type alias for stream types - supports both mock and real QUIC streams
    alias AnyStream = StreamProtocol | QUIC::Stream

    enum Role
      Client
      Server
    end

    # QUIC session - accepts both SessionProtocol (for testing) and QUIC::Session (for production)
    # Uses duck typing to work with any object that responds to open_stream, close, etc.
    getter quic_session : SessionProtocol | QUIC::Session
    getter role : Role
    getter qpack_encoder : QPACK::Encoder
    getter qpack_decoder : QPACK::Decoder
    getter streams : Hash(UInt64, Stream)

    # Stream scheduler for priority-based scheduling (RFC 9218)
    getter scheduler : Scheduler

    # Server push manager for automatic resource pushing
    getter push_manager : ServerPushManager

    # Extended CONNECT handler for WebSocket and WebTransport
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

    # Our settings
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

    # Ensure HTTP/3 streams are initialized (public entry point after handshake)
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

    # Handle a new QUIC stream opened by peer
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
      when 0x01 # Push stream (RFC 9114 Section 4.6)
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

    # Close the connection gracefully with GOAWAY
    #
    # Sends GOAWAY frame, waits for drain period, then closes QUIC session
    #
    # @param error_code HTTP/3 error code (default: NO_ERROR)
    # @param last_stream_id ID of last stream to be accepted (default: 0)
    # @param drain_timeout Time to wait for in-flight requests to complete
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

    # Close the connection immediately
    #
    # @param error_code HTTP/3 error code (default: NO_ERROR)
    # @param last_stream_id ID of last stream to be accepted (default: 0)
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

    # Close the connection with an error
    def close_with_error(error : Error, message : String? = nil)
      Log.error { "Closing connection due to error: #{error} - #{message}" }
      close(error)
    end

    # Callback for when new streams are opened
    def on_stream(&block : Stream ->)
      @on_stream = block
    end

    # Get the next stream from the scheduler based on priority
    # Returns nil if no streams are available
    def next_prioritized_stream : Stream?
      @scheduler.dequeue
    end

    # Configure server push rules
    # Example:
    #   connection.configure_push do |config|
    #     config.on("/") do |path_config|
    #       path_config.push "/style.css", content_type: "text/css"
    #       path_config.push "/app.js", content_type: "application/javascript"
    #     end
    #   end
    def configure_push(& : ServerPushConfig ->)
      config = ServerPushConfig.new
      yield config
      @push_manager = config.manager
    end

    # Register an extended CONNECT protocol handler
    # Example:
    #   connection.register_protocol(ExtendedConnectHandler::Protocol::WebTransport) do |stream, headers|
    #     session = WebTransportSession.new(stream, headers[":path"])
    #     session.accept
    #     # Handle WebTransport session...
    #   end
    def register_protocol(protocol : ExtendedConnectHandler::Protocol, &handler : Stream, HTTP::Headers ->)
      @extended_connect_handler.register(protocol, &handler)
    end

    # Get the last error that occurred (for testing)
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

    ERROR_PRIORITIES = {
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

    # Check if an error has occurred
    def error? : Bool
      @error_mutex.synchronize { !@last_error.nil? }
    end

    # Test helper: Simulate receiving MAX_PUSH_ID from peer
    # Only for use in tests to set up push scenarios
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
