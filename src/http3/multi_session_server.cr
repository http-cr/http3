require "./connection"
require "quic"

module HTTP3
  # Multi-client HTTP/3 Server over a single UDP socket (`QUIC::Endpoint`).
  #
  # Multiplexes incoming QUIC packets across multiple concurrent client
  # sessions using QUIC Connection IDs, drives HTTP/3 request handlers, and
  # optionally accepts WebTransport sessions via `#on_webtransport`.
  #
  # ```
  # ssl_ctx = OpenSSL::SSL::Context::Server.new
  # ssl_ctx.certificate_chain = "cert.pem"
  # ssl_ctx.private_key = "key.pem"
  # handler = ->(ctx : HTTP::Server::Context) { ctx.response.print "Hello!" }
  #
  # server = HTTP3::MultiSessionServer.new(
  #   host: "0.0.0.0",
  #   port: 4433,
  #   ssl_context: ssl_ctx,
  #   handler: handler
  # )
  #
  # server.listen
  # ```
  class MultiSessionServer
    # :nodoc:
    # Structured logger for multi-session server lifecycle and packet routing.
    #
    # ```
    # HTTP3::MultiSessionServer::Log.info { "Server ready" }
    # ```
    Log = ::Log.for(self)

    # :nodoc:
    # Per-client session state tracked by `MultiSessionServer`.
    #
    # ```
    # info = HTTP3::MultiSessionServer::SessionInfo.new(quic_session, http3_conn)
    # info.update_activity
    # ```
    struct SessionInfo
      # The underlying `QUIC::Session` for this client.
      #
      # ```
      # info.quic_session # => QUIC::Session
      # ```
      getter quic_session : QUIC::Session

      # The `HTTP3::Connection` layered on top of `#quic_session`.
      #
      # ```
      # info.http3_connection # => HTTP3::Connection
      # ```
      getter http3_connection : HTTP3::Connection

      # Timestamp of the most recent packet or activity on this session.
      #
      # ```
      # info.last_activity # => Time::Instant
      # ```
      getter last_activity : Time::Instant

      # Queue of newly opened peer `QUIC::Stream`s awaiting HTTP/3 dispatch.
      #
      # ```
      # info.pending_streams.size # => 0
      # ```
      getter pending_streams : Deque(QUIC::Stream)

      # Creates a new `SessionInfo` pairing `quic_session` and `http3_connection`.
      #
      # ```
      # info = HTTP3::MultiSessionServer::SessionInfo.new(quic_session, http3_conn)
      # ```
      def initialize(@quic_session, @http3_connection)
        @last_activity = Time.instant
        @pending_streams = Deque(QUIC::Stream).new
      end

      # Refreshes `#last_activity` to `Time.instant`.
      #
      # ```
      # info.update_activity
      # ```
      def update_activity
        @last_activity = Time.instant
      end
    end

    # The underlying `QUIC::Endpoint` UDP socket bound by this server.
    #
    # ```
    # server.endpoint.bound_address
    # ```
    getter endpoint : QUIC::Endpoint

    # Optional callback invoked for each incoming WebTransport session.
    # Setting this enables Extended CONNECT, HTTP/3 Datagrams, and WebTransport
    # in server `SETTINGS`.
    #
    # ```
    # server.on_webtransport = ->(session : HTTP3::WebTransportSession) {
    #   session.accept
    #   nil
    # }
    # ```
    property on_webtransport : Proc(WebTransportSession, Nil)?

    @ssl_context : OpenSSL::SSL::Context::Server?
    @handler : HTTP::Server::Context ->
    @sessions : Hash(Bytes, SessionInfo)
    @sessions_by_dcid : Hash(String, SessionInfo)
    @sessions_mutex : Mutex
    @running : Bool
    @session_timeout : Time::Span
    @cleanup_interval : Time::Span

    # Creates a new `MultiSessionServer` bound to `host` and `port` with the
    # given TLS `ssl_context` (ALPN `"h3"` is configured automatically) and
    # HTTP request `handler`.
    #
    # ```
    # server = HTTP3::MultiSessionServer.new(
    #   host: "127.0.0.1",
    #   port: 8443,
    #   ssl_context: ssl_ctx,
    #   handler: ->(ctx : HTTP::Server::Context) { ctx.response.print "ok" }
    # )
    # ```
    def initialize(host : String, port : Int32, @ssl_context : OpenSSL::SSL::Context::Server?, @handler : HTTP::Server::Context ->,
                   session_timeout : Time::Span = 30.seconds, cleanup_interval : Time::Span = 60.seconds)
      # Set ALPN for HTTP/3 if SSL context is provided
      if ssl_ctx = @ssl_context
        ssl_ctx.alpn_protocols = ["h3"]
        # Configure server-side ALPN selection (sends no_application_protocol if client doesn't offer h3)
        ssl_ctx.alpn_protocol = "h3"
      end

      # Create endpoint
      @endpoint = QUIC::Endpoint.new(host: host, port: port)

      # Session table: connection ID → session info
      @sessions = {} of Bytes => SessionInfo
      @sessions_by_dcid = {} of String => SessionInfo
      @sessions_mutex = Mutex.new(:reentrant)

      @running = false
      @session_timeout = session_timeout
      @cleanup_interval = cleanup_interval

      Log.info { "HTTP/3 server initialized on #{host}:#{port}" }
      Log.info { "Session timeout: #{@session_timeout}, cleanup interval: #{@cleanup_interval}" }
    end

    # Starts the UDP endpoint, spawns background idle-cleanup and session-flush
    # fibers, and enters the main datagram receive loop until `#stop` is called.
    #
    # ```
    # server.listen
    # ```
    def listen
      @endpoint.start
      @running = true

      Log.info { "HTTP/3 server listening on #{@endpoint.bound_address}" }
      Log.info { "Press Ctrl+C to stop" }

      # Spawn cleanup and async-flush fibers
      spawn_cleanup_fiber
      spawn_flush_fiber

      while @running
        process_datagram
      end
    ensure
      shutdown
    end

    # Periodically flush sessions so async handlers (WebTransport streams/datagrams,
    # slow HTTP handlers) transmit queued data promptly even when no new client packet arrives.
    private def spawn_flush_fiber
      spawn(name: "HTTP/3 Session Flush") do
        while @running
          sleep 5.milliseconds
          break unless @running
          sessions = @sessions_mutex.synchronize { @sessions_by_dcid.values.uniq!(&.http3_connection) }
          sessions.each do |info|
            next if info.quic_session.closing?
            flush_session(info, info.quic_session.remote_address)
          rescue
          end
        end
      end
    end

    # Spawn fiber to periodically clean up idle sessions
    private def spawn_cleanup_fiber
      spawn(name: "HTTP/3 Session Cleanup") do
        while @running
          sleep @cleanup_interval
          cleanup_idle_sessions
        end
      end
    end

    # Remove sessions that have been idle too long
    private def cleanup_idle_sessions
      now = Time.instant
      idle_threshold = now - @session_timeout

      expired = [] of SessionInfo
      removed_count = 0

      @sessions_mutex.synchronize do
        to_remove = [] of Bytes
        @sessions.each do |dcid, info|
          if info.last_activity < idle_threshold
            Log.debug { "Removing idle session (DCID: #{dcid.hexstring})" }
            to_remove << dcid
            expired << info
          end
        end

        to_remove.each { |dcid| @sessions.delete(dcid) }
        removed_count = to_remove.size

        unless expired.empty?
          expired_conns = expired.map(&.http3_connection).to_set
          @sessions_by_dcid.reject! { |_cid, info| expired_conns.includes?(info.http3_connection) }
        end
      end

      expired.uniq(&.http3_connection).each do |info|
        info.http3_connection.shutdown_gracefully(drain_timeout: 1.second)
      rescue ex
        Log.warn(exception: ex) { "Error during graceful shutdown of idle session" }
      end

      if removed_count > 0
        Log.debug { "Cleaned up #{removed_count} idle session(s)" }
      end
    end

    # Stops the main receive loop and closes the underlying UDP `#endpoint`.
    #
    # ```
    # server.stop
    # ```
    def stop
      @running = false
      @endpoint.close
    end

    # Fixed byte length of server-issued QUIC Source Connection IDs (`16` bytes)
    # used to decode short-header 1-RTT packet DCIDs.
    #
    # ```
    # HTTP3::MultiSessionServer::SERVER_SCID_LEN # => 16
    # ```
    private SERVER_SCID_LEN = 16

    private def process_datagram
      # Receive datagram from any client
      datagram = @endpoint.receive_datagram
      return unless datagram

      # Parse connection ID from datagram using our fixed SERVER_SCID_LEN for short headers
      version_cid = Ngtcp2::LibNgtcp2::VersionCID.new
      result = Ngtcp2::LibNgtcp2.ngtcp2_pkt_decode_version_cid(
        pointerof(version_cid),
        datagram.payload.to_unsafe,
        datagram.payload.size.to_u64,
        SERVER_SCID_LEN.to_u64
      )

      if result != 0
        Log.warn { "Failed to parse packet from #{datagram.remote}: error #{result}" }
        return
      end

      # Extract DCID (destination connection ID) - this identifies the session
      dcid = Slice.new(version_cid.dcid, version_cid.dcidlen.to_i).dup

      # Lookup or create session (only create new sessions for Long Header Initial packets)
      is_long_header = !datagram.payload.empty? && (datagram.payload[0] & 0x80) != 0
      session_info = get_or_create_session(dcid, version_cid, datagram.remote, is_long_header)
      return unless session_info

      # Route datagram to session
      session_info.quic_session.receive_datagram(datagram.payload, datagram.remote)
      session_info.update_activity

      # Process any stream data (HTTP/3 frames) and yield so spawned control/QPACK fibers run
      process_streams(session_info)
      Fiber.yield

      # Send responses
      flush_session(session_info, datagram.remote)

      # Handle timeouts
      handle_timeout(session_info)

      # Flush again in case timeout generated packets
      flush_session(session_info, datagram.remote)
    rescue ex : HTTP3::Exception
      # HTTP/3 protocol errors should close the connection
      Log.error(exception: ex) { "HTTP/3 protocol error: #{ex.error_code}" }
      # Connection should already be closed by the error handler, just flush to send CONNECTION_CLOSE
      if session_info
        remote = session_info.quic_session.remote_address
        flush_session(session_info, remote)
      end
    rescue ex
      Log.error(exception: ex) { "Error processing datagram" }
    end

    private def get_or_create_session(dcid : Bytes, version_cid : Ngtcp2::LibNgtcp2::VersionCID, remote : Socket::IPAddress, is_long_header : Bool) : SessionInfo?
      # Check if session exists by original DCID or issued server SCID
      existing = @sessions_mutex.synchronize do
        @sessions[dcid]? || @sessions_by_dcid[dcid.hexstring]?
      end
      return existing if existing

      # Never create a new session from a short-header packet
      return unless is_long_header

      # New connection - create session
      Log.debug { "New client connection from #{remote} (DCID: #{dcid.hexstring})" }

      # For server: client's SCID becomes our DCID; generate a fixed-length random server SCID
      # so short-header 1-RTT packets always carry a predictable DCID length (SERVER_SCID_LEN).
      server_dcid_bytes = if version_cid.scidlen > 0
                            Slice.new(version_cid.scid, version_cid.scidlen.to_i).dup
                          end
      original_dcid_bytes = dcid.dup
      server_scid_bytes = Random::Secure.random_bytes(SERVER_SCID_LEN)

      # Create config with swapped CIDs + datagrams enabled for HTTP/3 & WebTransport
      config = QUIC::Config.new(
        role: QUIC::Session::Role::Server,
        original_dcid: original_dcid_bytes,
        server_dcid: server_dcid_bytes,
        server_scid: server_scid_bytes,
        datagram_enabled: true,
        max_datagram_frame_size: 1200_u64
      )
      config.client_chosen_version = version_cid.version

      # Create session WITHOUT automatic transport (we drive it manually)
      quic_session = QUIC::Session.new(
        endpoint: @endpoint,
        remote_address: remote,
        config: config,
        ssl_context: @ssl_context,
        auto_start_transport: false
      )

      # Create HTTP/3 connection wrapper
      conn_settings = SettingsFrame::Settings.new
      conn_settings.qpack_max_table_capacity = 4096_u64
      conn_settings.max_field_section_size = 16384_u64
      conn_settings.qpack_blocked_streams = 100_u64
      if @on_webtransport
        conn_settings.enable_connect_protocol = true
        conn_settings.h3_datagram = true
        conn_settings.enable_webtransport = true
        conn_settings.webtransport_max_sessions = 10_u64
      end

      http3_conn = HTTP3::Connection.new(
        quic_session,
        HTTP3::Connection::Role::Server,
        handler: @handler,
        settings: conn_settings
      )

      if wt_callback = @on_webtransport
        http3_conn.extended_connect_handler.register(ExtendedConnectHandler::Protocol::WebTransport) do |stream, headers|
          wt_path = headers[":path"]? || "/"
          wt_session = WebTransportSession.new(stream, wt_path, headers)
          wt_callback.call(wt_session)
        end
      end

      # Wire QUIC DATAGRAM frames into HTTP/3 / WebTransport
      quic_session.on_datagram = ->(data : Bytes) {
        http3_conn.handle_datagram(data)
        nil
      }

      # Store in session table under both original DCID (for retransmitted Initials) and server SCID (for 1-RTT)
      info = SessionInfo.new(quic_session, http3_conn)
      quic_session.on_stream_opened = ->(stream : QUIC::Stream) {
        info.pending_streams << stream
        nil
      }
      @sessions_mutex.synchronize do
        @sessions[original_dcid_bytes] = info
        @sessions[server_scid_bytes] = info
        @sessions_by_dcid[server_scid_bytes.hexstring] = info
      end

      # Register callbacks for CID routing
      quic_session.on_new_connection_id = ->(cid_bytes : Bytes) {
        cid_key = cid_bytes.hexstring
        @sessions_mutex.synchronize { @sessions_by_dcid[cid_key] = info }
        nil
      }

      quic_session.on_remove_connection_id = ->(cid_bytes : Bytes) {
        cid_key = cid_bytes.hexstring
        @sessions_mutex.synchronize { @sessions_by_dcid.delete(cid_key) }
        nil
      }

      Log.debug { "HTTP/3 connection established for #{remote}" }

      info
    rescue ex : QUIC::StreamLimitExceeded
      Log.error(exception: ex) { "Failed to create HTTP/3 connection: peer stream limit too low" }
      # Close QUIC session with H3_INTERNAL_ERROR since we can't establish HTTP/3
      quic_session.try(&.close(0x0102_u64))
      nil
    rescue ex
      Log.error(exception: ex) { "Failed to create session" }
      # Try to close QUIC session if it exists
      quic_session.try(&.close(0x0102_u64))
      nil
    end

    private def process_streams(info : SessionInfo)
      # Dispatch each newly opened remote stream once (even if data + FIN arrived in the same packet)
      while quic_stream = info.pending_streams.shift?
        Log.debug { "Processing stream #{quic_stream.id} (#{quic_stream.available_to_read} bytes available)" }
        begin
          info.http3_connection.handle_stream(quic_stream)
        rescue ex
          Log.error(exception: ex) { "Error handling stream #{quic_stream.id}" }
          raise ex
        end
      end
    end

    private def flush_session(info : SessionInfo, remote : Socket::IPAddress)
      # Send any pending stream data
      info.quic_session.send_stream_data

      # Dequeue and send packets
      info.quic_session.dequeue_datagrams.each do |packet|
        @endpoint.send_datagram(packet, remote)
      end
    end

    private def handle_timeout(info : SessionInfo)
      info.quic_session.handle_timeout(QUIC.now_ns)
    end

    private def shutdown
      Log.info { "Shutting down HTTP/3 server" }

      # Close all sessions
      sessions = @sessions_mutex.synchronize do
        list = @sessions.values.uniq!(&.http3_connection)
        @sessions.clear
        @sessions_by_dcid.clear
        list
      end
      sessions.each do |info|
        info.http3_connection.close
        info.quic_session.close
      end

      # Close endpoint
      @endpoint.close

      Log.info { "Server stopped" }
    end
  end
end
