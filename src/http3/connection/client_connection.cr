module HTTP3
  # A connection from the side of the client. See `Client#connection`.
  class ClientConnection < Connection
    @requests = {} of UInt64 => MessageStream
    # The first request that the server does not handle, if it told.
    @goaway_id : UInt64?
    @goaway_cancel = Channel(Nil).new
    @ready = Channel(Nil).new
    @slots : Slots

    # Closed when requests need not be early data, and this side of the connection is set
    # up for them.
    @settled = Channel(Nil).new
    # For early data: what the server announced in the connection before.
    @remembered : Settings?

    # :nodoc:
    #
    # With *remembered*, the handshake may not be complete, and everything sent until
    # then is early data.
    def initialize(session, config, settings, @remembered = nil)
      super(session, config, settings)
      @slots = Slots.new(config.max_concurrent_requests)
      if @remembered
        spawn(name: "HTTP3 early data") { settle(settings) }
      else
        @settled.close
      end
    end

    # :nodoc:
    #
    # Creates a connection that handles what the server does in a fiber.
    def self.start(session : QUIC::Session, config : Config, settings : Settings, extensions : Enumerable(Extension),
                   remembered : Settings? = nil) : self
      connection = new(session, config, settings, remembered)
      spawn(name: "HTTP3 connection") do
        connection.run(extensions)
      rescue error
        Log.error(exception: error) { "Unhandled exception of an extension" }
      end
      connection.wait_ready
      connection
    end

    # Waits until it is known what became of early data. If the server rejected it, the
    # streams that were opened so far are gone, including those for control.
    private def settle(settings) : Nil
      @session.wait_established
      # Some may have been opened right after that.
      @control = Connection.open_control(@session, @config, settings) if @control.rejected?
      @encoder_stream = Connection.open(@session, @config, StreamType::QpackEncoder) if @encoder_stream.rejected?
      @decoder_stream = Connection.open(@session, @config, StreamType::QpackDecoder) if @decoder_stream.rejected?
    rescue QUIC::ConnectionError
      # Whoever waits looks for that.
    rescue error : IO::TimeoutError
      close(ErrorCode::GeneralProtocolError, error.message || "")
    ensure
      @settled.close
    end

    # Whether what is sent from now on is not early data.
    #
    # :nodoc:
    def settled? : Bool
      @settled.closed?
    end

    # Waits until then. Raises `IO::TimeoutError` after *timeout*, and
    # `QUIC::ConnectionError` if there is no connection.
    #
    # :nodoc:
    def wait_settled(timeout : Time::Span?) : Nil
      return if settled?
      if timeout
        select
        when @settled.receive?
        when timeout(Math.max(timeout, Time::Span::ZERO))
          raise IO::TimeoutError.new("Connect timed out")
        end
      else
        @settled.receive?
      end
      @session.close_reason.try { |reason| raise QUIC::ConnectionError.new(reason) }
    end

    # Headers are compressed only from then on, so instructions for that never are early
    # data.
    private def apply(settings) : Nil
      @settled.receive?
      if (remembered = @remembered) && @session.early_data_status.accepted?
        settings.check_kept(remembered)
      end
      super
    end

    private def known_settings? : Settings?
      peer_settings? || @remembered
    end

    # Same as `Connection#open_stream`. Never sends early data.
    def open_stream(kind : QUIC::StreamKind, type : UInt64, *, timeout : Time::Span? = nil) : QUIC::Stream
      deadline = Time.instant + timeout if timeout
      wait_settled(timeout)
      super(kind, type, timeout: deadline.try { |limit| Math.max(limit - Time.instant, Time::Span::ZERO) })
    end

    # Waits until extensions are attached.
    protected def wait_ready : Nil
      @ready.receive?
      reason = @session.close_reason
      raise QUIC::ConnectionError.new(reason) if reason
    end

    private def ready : Nil
      expect_streams(@slots)
      @ready.close
    end

    private def finish : Nil
      # In case an extension failed.
      @ready.close
      @goaway_cancel.close
      super
    end

    # Starts another protocol on a stream: extended CONNECT (RFC 9220). Returns when
    # the request is sent; `Tunnel#wait_accepted` tells whether the server accepts.
    # Close the tunnel in any case.
    #
    # Waits for the settings of the server. Raises `Error` if it does not support
    # this, or no new requests. Some protocols have their own way to tell that a server
    # supports them, for example early drafts of WebTransport. With *check_settings*
    # false, look at `#peer_settings` for that, and nothing is checked here.
    #
    # Waits while the server does not allow another request, but not longer than
    # *timeout*, after which it raises `IO::TimeoutError`.
    #
    # ```
    # client = HTTP3::Client.new("localhost", 4433)
    # tunnel = client.connection.connect("echo", authority: "localhost", path: "/chat")
    # tunnel.wait_accepted
    # tunnel << "Hello"
    # tunnel.close
    # client.close
    # ```
    def connect(protocol : String, *, authority : String, path : String, scheme : String = "https",
                headers : HTTP::Headers = HTTP::Headers.new, check_settings : Bool = true,
                timeout : Time::Span = config.header_timeout) : Tunnel
      deadline = Time.instant + timeout
      wait_settled(timeout)
      if check_settings
        remaining = deadline - Time.instant
        raise IO::TimeoutError.new("The peer sent no settings") unless remaining.positive?
        raise Error.new("The server does not support extended CONNECT") unless peer_settings(remaining).connect_protocol?
      end
      remaining = deadline - Time.instant
      raise IO::TimeoutError.new("Timed out opening tunnel") unless remaining.positive?
      head = RequestHead.new("CONNECT", authority: authority, path: path, scheme: scheme, protocol: protocol, headers: headers)
      message = open_request(remaining) || raise Error.new("The connection is going away")
      begin
        message.stream.priority = Priority.new(incremental: true).to_quic
        # Before the server can send any.
        datagrams = open_datagrams(message.id)
        message.write_head(head.to_fields)
      rescue error
        message.cancel(ErrorCode::RequestCancelled)
        close_datagrams(message.id)
        close_request(message)
        raise error
      end
      Tunnel.new(self, message, datagrams) { finish_request(message) }
    end

    # Opens a stream for a request, which `#close_request` has to release. Returns
    # nil if the server does not accept any more. Raises `IO::TimeoutError` if it
    # does not allow another within *timeout*.
    #
    # :nodoc:
    def open_request(timeout : Time::Span?) : MessageStream?
      return unless enter
      begin
        stream = @session.open_stream(timeout: timeout, cancel: @goaway_cancel)
      rescue QUIC::Cancelled
        finish_leaving
        return
      rescue error
        finish_leaving
        raise error
      end
      message = MessageStream.new(self, stream)
      return message if register(message)
      stream.reset(ErrorCode::RequestCancelled.value)
      stream.close
      finish_leaving
      nil
    end

    private def register(message) : Bool
      @mutex.synchronize do
        # The server may have said so while we waited.
        next false if refused?(message.id)
        @requests[message.id] = message
        true
      end
    end

    # :nodoc:
    def close_request(message : MessageStream) : Nil
      message.close
      finish_request(message)
    end

    private def finish_request(message) : Nil
      # After early data was rejected, there can be another one with the same ID.
      @mutex.synchronize { @requests.delete(message.id) if @requests[message.id]?.same?(message) }
      finish_leaving
    end

    # Uses the connection for no more requests, and closes it after the last.
    #
    # :nodoc:
    def retire : Nil
      @mutex.synchronize { @ending = true }
      @goaway_cancel.close
      close_drained
    end

    # Closes the connection after the last request, if there will be no more.
    private def finish_leaving : Nil
      leave
      close_drained if @mutex.synchronize { @ending }
    end

    private def close_drained : Nil
      return unless @mutex.synchronize { @active == 0 }
      spawn(name: "HTTP3 shutdown") { close }
    end

    # Whether the server has not looked at the request *id*, and never will, so that
    # it can be sent again elsewhere (RFC 9114 section 5.2).
    #
    # :nodoc:
    def unprocessed?(id : UInt64) : Bool
      # If the connection is over, GOAWAY may have arrived just before, and not have been
      # read yet.
      @control_ended.receive? if closed?
      @mutex.synchronize { refused?(id) }
    end

    private def refused?(id) : Bool
      goaway_id = @goaway_id
      !goaway_id.nil? && id >= goaway_id
    end

    private def receive_goaway(id) : Nil
      raise ConnectionError.new(ErrorCode::IdError, "GOAWAY with the ID #{id}, which is no request") unless id % 4 == 0
      first = false
      refused = @mutex.synchronize do
        first = @goaway_id.nil?
        if (last = @goaway_id) && id > last
          raise ConnectionError.new(ErrorCode::IdError, "The ID of GOAWAY increased")
        end
        @ending = true
        @goaway_id = id
        @requests.values.select { |message| message.id >= id }
      end
      @goaway_cancel.close
      # Wakes up whoever waits for the response.
      refused.each(&.cancel(ErrorCode::RequestCancelled))
      # Servers say it twice, see `ServerConnection#shutdown`.
      @extensions.each { |handler| notify(handler, &.going_away) } if first
      close_drained
    end

    # :nodoc:
    def shutdown(timeout : Time::Span?) : Nil
      @mutex.synchronize { @ending = true }
      @goaway_cancel.close
      wait_drained(timeout)
      close
    end

    # Only extensions allow servers to open bidirectional streams.
    private def accept_bidirectional(stream) : Nil
      return close_with(unexpected_stream) if @frame_handlers.empty?
      return if @slots.take { receive_bidirectional(stream) }
      stream.reset(ErrorCode::RequestRejected.value)
      stream.stop_sending(ErrorCode::RequestRejected.value)
      stream.close
    end

    private def receive_bidirectional(stream) : Nil
      return stream.close unless type = stream_type?(FrameReader.new(stream))
      stream.read_timeout = nil
      handler = frame_handler?(type)
      stream.release unless handler.try(&.holds_streams?)
      handler ? take_over(handler, type, stream) : close_with(unexpected_stream)
    end

    private def unexpected_stream : ConnectionError
      ConnectionError.new(ErrorCode::StreamCreationError, "The server opened a bidirectional stream")
    end

    # This client does not allow pushes, so none has a valid ID.

    private def receive_cancel_push(id) : Nil
      raise ConnectionError.new(ErrorCode::IdError, "CANCEL_PUSH without permission to push")
    end

    private def push_stream_error : ConnectionError
      ConnectionError.new(ErrorCode::IdError, "Push without permission")
    end

    # Only clients send these.

    private def receive_max_push_id(id) : Nil
      raise unexpected(:max_push_id)
    end

    private def receive_priority_update(type, reader) : Nil
      raise unexpected(type)
    end
  end
end
