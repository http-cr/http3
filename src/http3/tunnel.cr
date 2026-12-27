module HTTP3
  # What a CONNECT request turns its stream into: an `IO` between both sides, for
  # whatever protocol they agreed on, together with datagrams.
  #
  # Servers get it from `ConnectRequest#accept`, clients from
  # `ClientConnection#connect`.
  #
  # Reading returns 0 when the peer has ended its side, and raises
  # `QUIC::StreamReset` if it gave up. Writing raises `QUIC::StopSending` if it does
  # not want to receive any more. All of it raises `QUIC::ConnectionError` when the
  # connection is over.
  class Tunnel < IO
    getter connection : Connection
    @closed = Atomic(Bool).new(false)
    @write_closed = Atomic(Bool).new(false)
    @response : ResponseHead?
    # Closed when no more datagrams can be sent or received.
    @datagrams_ended = Channel(Nil).new
    # Only one fiber may wait for the response.
    @response_mutex = Sync::Mutex.new

    # :nodoc:
    #
    # *datagrams* are nil if they are not enabled. The block is called at the end.
    def initialize(@connection, @message : MessageStream, @datagrams : DatagramQueue?, @response = nil, &@on_close : ->)
      @message.reader.timeout = nil
      @message.stream.write_timeout = nil
    end

    # The ID of the stream, which other streams and datagrams refer to.
    def id : UInt64
      @message.id
    end

    # How long to wait for data. Nil, the default, means forever.
    def read_timeout : Time::Span?
      @message.reader.timeout
    end

    # :ditto:
    def read_timeout=(timeout : Time::Span?) : Time::Span?
      @message.reader.timeout = timeout
    end

    # How long to wait until the peer is ready to receive more. Nil, the default,
    # means forever.
    #
    # If `#write` times out partway through a frame, sending on the tunnel is
    # permanently interrupted (later writes raise `IO::Error` and closing resets
    # the stream). A timeout before any bytes of the frame were buffered can still
    # be retried.
    def write_timeout : Time::Span?
      @message.stream.write_timeout
    end

    # :ditto:
    def write_timeout=(timeout : Time::Span?) : Time::Span?
      @message.stream.write_timeout = timeout
    end

    # Waits until the server has accepted, and returns its response. For servers,
    # this is what they accepted with. Reading does this too.
    #
    # Raises `TunnelRefusedError` if the server does not accept, and
    # `IO::TimeoutError` after *timeout*.
    def wait_accepted(timeout : Time::Span = @connection.config.header_timeout) : ResponseHead
      @response_mutex.synchronize do
        response = @response ||= receive_response(timeout)
        raise TunnelRefusedError.new(response) unless response.status.success?
        response
      end
    end

    private def receive_response(timeout) : ResponseHead
      deadline = Time.instant + timeout
      loop do
        fields = begin
          @message.read_head(deadline)
        rescue error : QPACK::FieldSectionTooLargeError
          @message.cancel(ErrorCode::ExcessiveLoad)
          raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many headers", cause: error)
        end
        response = begin
          ResponseHead.parse(fields)
        rescue error : StreamError
          @message.cancel(error.code)
          raise error
        end
        next if response.status.informational?
        @message.begin_content(nil)
        return response
      end
    end

    def read(slice : Bytes) : Int32
      prepare
      size = @message.read(slice)
      check_end
      @connection.close_datagrams(id) if size == 0 && !slice.empty?
      size
    rescue error : QUIC::StreamReset
      @connection.close_datagrams(id)
      raise error
    end

    def peek : Bytes
      prepare
      data = @message.peek
      check_end
      @connection.close_datagrams(id) if data.empty?
      data
    rescue error : QUIC::StreamReset
      @connection.close_datagrams(id)
      raise error
    end

    private def prepare : Nil
      check_open
      wait_accepted
    end

    # There is nothing but data in a tunnel (RFC 9114 section 4.4).
    private def check_end : Nil
      return unless @message.trailers
      error = ConnectionError.new(ErrorCode::FrameUnexpected, "Headers in a tunnel")
      @connection.close_with(error)
      raise error
    end

    # Sends *slice*. Clients can do so before the server has accepted.
    #
    # If a write fails or times out partway through a frame, the tunnel cannot
    # resume framing: later writes raise `IO::Error` (or the stream/connection
    # error) and closing resets the stream.
    def write(slice : Bytes) : Nil
      check_open
      @message.write(slice)
    end

    # Does nothing: what was written is sent without it.
    def flush : Nil
    end

    # Ends what this side sends. The other can go on.
    def close_write : Nil
      @write_closed.set(true)
      @datagrams_ended.close
      @message.finish
    end

    # Gives up sending. The peer gets *code*.
    def reset(code : ErrorCode | UInt64) : Nil
      @write_closed.set(true)
      @datagrams_ended.close
      @message.reset(code)
    end

    # Gives up receiving. The peer gets *code*.
    def stop_sending(code : ErrorCode | UInt64) : Nil
      @connection.close_datagrams(id)
      @message.stop(code)
    end

    # Ends both directions. What was written is still sent. Whoever waits for
    # something of the tunnel wakes up.
    def close : Nil
      return if @closed.swap(true)
      @write_closed.set(true)
      close_datagrams
      @message.close
      @on_close.call
    end

    def closed? : Bool
      @closed.get
    end

    # Changes how the tunnel shares the connection with other requests.
    def priority=(priority : Priority) : Priority
      @message.stream.priority = priority.to_quic
      priority
    end

    # The size of the largest datagram that can be sent. Nil if either side does not
    # support them, or as long as the peer has not told.
    def max_datagram_size : Int32?
      return unless @datagrams && @connection.peer_settings?.try(&.datagrams?)
      size = @connection.session.max_datagram_size
      size - Varint.size(id // 4) if size
    end

    # Sends a datagram, which may arrive or not. Waits while many others were not
    # sent yet.
    #
    # Raises `QUIC::DatagramError` if it is larger than `#max_datagram_size`, or if
    # datagrams are not supported, `IO::TimeoutError` if it has to wait for longer than
    # *timeout*, and `IO::Error` if the tunnel is closed.
    def send_datagram(data : Bytes, *, timeout : Time::Span? = nil) : Nil
      @connection.session.send_datagram(datagram(data), timeout: timeout, cancel: @datagrams_ended)
    rescue QUIC::Cancelled
      raise IO::Error.new("Closed stream")
    end

    # Same as `#send_datagram`, but returns false instead of waiting (including
    # while the peer's SETTINGS have not arrived yet).
    def send_datagram?(data : Bytes) : Bool
      return false unless frame = datagram?(data)
      @connection.session.send_datagram?(frame)
    end

    private def datagram(data) : Bytes
      check_open
      raise IO::Error.new("Closed stream") if @write_closed.get || @datagrams_ended.closed?
      unless @datagrams && @connection.peer_settings.datagrams?
        raise QUIC::DatagramError.new("HTTP datagrams are not enabled on both sides")
      end
      encode_datagram(data)
    end

    private def datagram?(data) : Bytes?
      check_open
      raise IO::Error.new("Closed stream") if @write_closed.get || @datagrams_ended.closed?
      raise QUIC::DatagramError.new("HTTP datagrams are not enabled on both sides") unless @datagrams
      unless settings = @connection.peer_settings?
        @connection.session.close_reason.try { |reason| raise QUIC::ConnectionError.new(reason) }
        return
      end
      raise QUIC::DatagramError.new("HTTP datagrams are not enabled on both sides") unless settings.datagrams?
      encode_datagram(data)
    end

    private def encode_datagram(data) : Bytes
      buffer = IO::Memory.new(data.size + 8)
      Varint.write(buffer, id // 4)
      buffer.write(data)
      buffer.to_slice
    end

    # Waits for a datagram. Returns nil when the tunnel is closed, or the connection
    # is over. Raises `IO::TimeoutError` if there is none within *timeout*, and
    # `QUIC::DatagramError` if this side has not enabled datagrams.
    #
    # If the application is too slow, the oldest are dropped, see
    # `Config#datagram_queue` and `#dropped_datagrams`.
    def receive_datagram(timeout : Time::Span? = nil) : Bytes?
      queue = @datagrams || raise QUIC::DatagramError.new("HTTP datagrams are not enabled")
      queue.shift?(timeout)
    end

    # Calls the block with every datagram from now on, beginning with those that wait
    # already, instead of keeping them for `#receive_datagram`. This saves a fiber.
    #
    # The block runs on the fiber that handles the connection. So it must not wait for
    # anything, nor use the tunnel, but put the datagram somewhere. Raises
    # `QUIC::DatagramError` if this side has not enabled datagrams.
    def on_datagram(&block : Bytes ->) : Nil
      queue = @datagrams || raise QUIC::DatagramError.new("HTTP datagrams are not enabled")
      sink = ->(data : Bytes) do
        block.call(data)
    rescue error
      Log.error(exception: error) { "Unhandled exception while receiving a datagram" }
      end
      @connection.redirect_datagrams(queue, sink)
    end

    # Ends sending and receiving datagrams, but not the tunnel. Whoever waits for either
    # wakes up. `#close` does this too.
    def close_datagrams : Nil
      @datagrams_ended.close
      @connection.close_datagrams(id)
    end

    # How many datagrams of this tunnel were received, but dropped because the
    # application did not take them in time. `Connection#dropped_datagrams` also
    # counts those that were lost otherwise.
    def dropped_datagrams : UInt64
      @datagrams.try(&.dropped) || 0_u64
    end

    # Waits until the peer has ended the tunnel in any way, or the connection is
    # over, while dropping data that arrives.
    def wait_closed : Nil
      skip_to_end
    rescue IO::Error
    end
  end
end
