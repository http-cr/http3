module HTTP3
  # A connection from the side of the server. See `Server#connections`, and
  # `Extension`.
  class ServerConnection < Connection
    # An ID that is larger than those of all requests (RFC 9114 section 5.2).
    private MAX_REQUEST_ID = Varint::MAX - 3

    # How many priorities to keep for requests that have not arrived.
    private MAX_EARLY_PRIORITIES = 128

    # The requests that have arrived.
    @streams = StreamLog.new
    @max_stream_id_seen : UInt64?
    # The first request that will not be handled, as the client was told.
    @goaway_id : UInt64?
    @shutdown_started = false
    @goaway_sent = Channel(Nil).new
    @requests = {} of UInt64 => MessageStream
    @early_priorities = {} of UInt64 => Priority
    @client_goaway_id : UInt64?
    @max_push_id : UInt64?
    @slots : Slots

    # :nodoc:
    def initialize(session, config, settings, @processor : Server::RequestProcessor)
      super(session, config, settings)
      @slots = Slots.new(config.max_concurrent_requests)
    end

    private def ready : Nil
      expect_streams(@slots)
    end

    private def finish : Nil
      super
      @slots.close
    end

    private def accept_bidirectional(stream) : Nil
      id = stream.id.to_u64
      after_goaway = false
      accepted = @mutex.synchronize do
        @max_stream_id_seen = Math.max(@max_stream_id_seen || 0_u64, id)
        if (goaway_id = @goaway_id) && id >= goaway_id
          next false if @frame_handlers.empty?
          after_goaway = true
          next true
        end
        @active += 1
        @streams.add(id)
        true
      end
      return refuse(stream) unless accepted
      taken = @slots.take do
        serve(stream, after_goaway: after_goaway)
      ensure
        leave unless after_goaway
      end
      unless taken
        refuse(stream)
        leave unless after_goaway
      end
    end

    # Clients may send the request again, whatever it is.
    private def refuse(stream) : Nil
      id = stream.id.to_u64
      stream.reset(ErrorCode::RequestRejected.value)
      stream.stop_sending(ErrorCode::RequestRejected.value)
      cancel_decoding(id)
      close_datagrams(id)
      stream.close
    end

    private def serve(stream, *, after_goaway : Bool = false) : Nil
      id = stream.id.to_u64
      message = nil
      handler = nil
      begin
        reader = FrameReader.new(stream)
        reader.deadline = deadline = Time.instant + @config.header_timeout
        type = reader.type?
        handler = frame_handler?(type) if type
        stream.release unless handler.try(&.holds_streams?)
        if type && handler
          ignore_datagrams(id)
          stream.read_timeout = nil
          return take_over(handler, type, stream)
        end
        return refuse(stream) if after_goaway
        message = MessageStream.new(self, stream, reader, type)
        receive_request(message, deadline)
      rescue error
        cancel_decoding(id) unless message || handler
        abandon(stream, error)
      ensure
        finish_serve(id, message)
      end
    end

    private def finish_serve(id : UInt64, message : MessageStream?) : Nil
      close_datagrams(id)
      return unless message
      message.close
      @mutex.synchronize { @requests.delete(message.id) }
    end

    # Tells the client that there is no answer, unless it knows.
    private def abandon(stream, error) : Nil
      code = ErrorCode::InternalError
      case error
      when ConnectionError   then return close_with(error)
      when QUIC::StreamReset then code = ErrorCode::RequestCancelled
      when IO::TimeoutError  then code = ErrorCode::RequestRejected
      when IO::Error         then Log.debug(exception: error) { "Request of #{@session.remote_address} failed" }
      else                        Log.error(exception: error) { "Request of #{@session.remote_address} failed" }
      end
      stream.reset(code.value)
      stream.stop_sending(code.value)
      stream.close
    end

    private def receive_request(message, deadline) : Nil
      @mutex.synchronize { @requests[message.id] = message }
      begin
        fields = message.read_head(deadline)
        head = RequestHead.parse(fields, extended_connect: !@protocol_handlers.empty?)
        # Raises if it is invalid.
        head.content_length
      rescue error : StreamError
        message.cancel(error.code)
        raise error
      rescue error : IO::TimeoutError
        # The client may try again.
        message.cancel(ErrorCode::RequestRejected)
        raise error
      rescue QPACK::FieldSectionTooLargeError
        message.write_head(ResponseHead.new(:request_header_fields_too_large).to_fields)
        return message.finish
      end
      # An attacker could send early data again.
      @session.wait_established unless head.safe?
      message.stream.write_timeout = @config.write_timeout
      message.reader.timeout = @config.read_timeout
      prioritize(message, head)
      if protocol = head.protocol
        connect(message, open_datagrams(message.id), head, protocol)
      else
        ignore_datagrams(message.id)
        @processor.process(message, head)
      end
    end

    # Starts another protocol.
    private def connect(message, datagrams, head, protocol) : Nil
      unless handler = @protocol_handlers[protocol]?
        message.write_head(ResponseHead.new(:not_implemented).to_fields)
        return message.finish
      end
      request = ConnectRequest.new(self, message, head, datagrams)
      begin
        handler.accept_connect(request)
      rescue error
        give_up(handler, message.stream, error)
      else
        request.finish
      end
    end

    # Priorities (RFC 9218).

    private def prioritize(message, head) : Nil
      @mutex.synchronize do
        message.header_priority = head.headers["priority"]?.try { |value| Priority.parse(value) } || Priority::SHARED
        @early_priorities.delete(message.id).try { |priority| message.updated_priority = priority }
      end
    end

    private def receive_priority_update(type, reader) : Nil
      io = IO::Memory.new(reader.payload(1024), writable: false)
      id = begin
        Varint.read(io)
      rescue error : IO::EOFError
        raise ConnectionError.new(ErrorCode::FrameError, "PRIORITY_UPDATE frame without ID", cause: error)
      end
      raise ConnectionError.new(ErrorCode::IdError, "PRIORITY_UPDATE for a push that was not promised") if type.priority_update_of_push?
      raise ConnectionError.new(ErrorCode::IdError, "PRIORITY_UPDATE for something that is no request") unless id % 4 == 0
      priority = Priority.parse(io.gets_to_end)
      @mutex.synchronize do
        next_seen = @max_stream_id_seen.try(&.+(4_u64)) || 0_u64
        base_id = Math.max(@streams.next_id, next_seen)
        limit_id = base_id + @config.quic.max_streams_bidi.to_u64 * 4
        raise ConnectionError.new(ErrorCode::IdError, "PRIORITY_UPDATE for stream #{id} beyond stream limit") if id >= limit_id
        if request = @requests[id]?
          request.updated_priority = priority
        elsif @streams.expected?(id) || @active > @requests.size
          # It may have been overtaken by this frame.
          @early_priorities.shift if @early_priorities.size >= MAX_EARLY_PRIORITIES
          @early_priorities[id] = priority
        end
      end
    end

    # Going away.

    # Requests that the client sent, but that are delayed, count too: it will not
    # repeat them after GOAWAY.
    private def idle? : Bool
      super && @streams.complete?
    end

    private def receive_goaway(id) : Nil
      # An ID of a push.
      if (last = @client_goaway_id) && id > last
        raise ConnectionError.new(ErrorCode::IdError, "The ID of GOAWAY increased")
      end
      @client_goaway_id = id
    end

    # :nodoc:
    def shutdown(timeout : Time::Span?) : Nil
      deadline = timeout.try { |span| Time.instant + span }
      if (timeout.nil? || timeout.positive?) && !closed?
        send_goaway_once(deadline)
        wait_server_drained(deadline)
      end
      drain = deadline ? Math.min(left(deadline), @config.quic.drain_timeout) : @config.quic.drain_timeout
      @session.close(ErrorCode::NoError.value, drain: drain)
    rescue QUIC::ConnectionError
      # Over already.
    end

    private def send_goaway_once(deadline : Time::Instant?) : Nil
      first = @mutex.synchronize do
        next false if @shutdown_started
        @shutdown_started = true
        @ending = true
        true
      end
      if first
        begin
          @extensions.each { |handler| notify(handler, &.going_away) }
          # The client may be about to send requests. Lets those pass that it sends
          # before it knows.
          write_control(:goaway, MAX_REQUEST_ID)
          round_trip = @session.stats.try(&.smoothed_rtt) || Time::Span::ZERO
          sleep (round_trip * 1.5).clamp(1.millisecond, 1.second)
          id = @mutex.synchronize { @goaway_id = @streams.next_id }
          write_control(:goaway, id)
        ensure
          @goaway_sent.close
        end
      elsif deadline
        select
        when @goaway_sent.receive?
        when timeout(left(deadline))
        end
      else
        @goaway_sent.receive?
      end
    end

    private def wait_server_drained(deadline : Time::Instant?) : Nil
      return wait_drained(left(deadline)) if deadline
      missing_deadline : Time::Instant? = nil
      loop do
        drained, active = @mutex.synchronize do
          return if idle? || closed?
          {@drained ||= Channel(Nil).new, @active}
        end
        if active > 0
          missing_deadline = nil
          drained.receive?
        else
          missing_deadline ||= Time.instant + @config.header_timeout
          remaining = left(missing_deadline)
          return if remaining <= Time::Span::ZERO
          select
          when drained.receive?
          when timeout(remaining)
            return if @mutex.synchronize { @active == 0 }
          end
        end
      end
    end

    private def left(deadline) : Time::Span
      Math.max(deadline - Time.instant, Time::Span::ZERO)
    end

    # Pushes. This server has none, and need not say so: clients have to allow them,
    # not to expect them.

    private def receive_max_push_id(id) : Nil
      if (last = @max_push_id) && id < last
        raise ConnectionError.new(ErrorCode::IdError, "The maximum push ID decreased")
      end
      @max_push_id = id
    end

    private def receive_cancel_push(id) : Nil
      raise ConnectionError.new(ErrorCode::IdError, "CANCEL_PUSH for a push that was not promised")
    end

    private def push_stream_error : ConnectionError
      ConnectionError.new(ErrorCode::StreamCreationError, "Clients cannot push")
    end
  end
end
