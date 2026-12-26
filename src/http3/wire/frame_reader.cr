module HTTP3
  # :nodoc:
  #
  # Reads the frames of a stream as they arrive, without reading ahead.
  #
  # Every method can be called again after it raised `IO::TimeoutError`, and goes on
  # where it was.
  class FrameReader
    # What of the payload of the current frame was not read yet.
    getter remaining = 0_u64

    # Until when everything has to arrive. Has precedence over `#timeout`.
    property deadline : Time::Instant?

    # How long to wait for anything.
    property timeout : Time::Span?

    # If set, `#timeout` does not begin before the time that this returns.
    property waiting_since : (-> Time::Instant)?

    # The number that is being read, and how many of its bytes are missing.
    @number = 0_u64
    @number_left = 0
    # The payload that is being read, and how many of its bytes are there.
    @payload : Bytes?
    @payload_size = 0

    def initialize(@stream : QUIC::Stream)
    end

    # Reads the type of the next frame, or of the stream. Nil at the end of the
    # stream.
    def type? : UInt64?
      raise "BUG: unread payload" if @remaining > 0
      number?
    end

    # Reads the length that follows a type, and returns it.
    def length : UInt64
      @remaining = number? || raise truncated
    end

    private def number? : UInt64?
      if @number_left == 0
        return unless first = wait { @stream.read_byte }
        @number = (first & 0x3f).to_u64
        @number_left = (1 << (first >> 6)) - 1
      end
      buffer = uninitialized UInt8[7]
      while @number_left > 0
        size = wait { @stream.read(buffer.to_slice[0, @number_left]) }
        raise truncated if size == 0
        buffer.to_slice[0, size].each { |byte| @number = @number << 8 | byte }
        @number_left -= size
      end
      @number
    end

    # Reads part of the payload. Returns 0 only at its end.
    def read(slice : Bytes) : Int32
      return 0 if @remaining == 0 || slice.empty?
      slice = slice[0, Math.min(@remaining, slice.size.to_u64)]
      size = wait { @stream.read(slice) }
      raise truncated if size == 0
      @remaining -= size
      size
    end

    # Waits for part of the payload, and returns it without removing it. Empty only
    # at the end of the payload.
    def peek : Bytes
      return Bytes.empty if @remaining == 0
      data = wait { @stream.peek }
      raise truncated if data.empty?
      data[0, Math.min(@remaining, data.size.to_u64)]
    end

    # Reads the whole payload, which has to have at most *limit* bytes.
    def payload(limit : Int) : Bytes
      unless payload = @payload
        raise ConnectionError.new(ErrorCode::ExcessiveLoad, "Frame of #{@remaining} bytes") if @remaining > limit
        payload = @payload = Bytes.new(@remaining)
        @payload_size = 0
      end
      while @payload_size < payload.size
        @payload_size += read(payload + @payload_size)
      end
      @payload = nil
      payload
    end

    # Skips the rest of the payload.
    def skip : Nil
      buffer = uninitialized UInt8[4096]
      while @remaining > 0
        read(buffer.to_slice)
      end
    end

    # Whether it is known already that the stream has ended.
    def ended? : Bool
      return false if @remaining > 0 || @number_left > 0
      @stream.read_timeout = Time::Span::ZERO
      @stream.peek.empty?
    rescue IO::TimeoutError
      false
    end

    private def wait(&)
      left = time_left
      loop do
        @stream.read_timeout = left
        begin
          return yield
        rescue error : IO::TimeoutError
          left = extension
          raise error unless left && left.positive?
        end
      end
    end

    # How much longer to wait after `#timeout`, because it began later.
    private def extension : Time::Span?
      return if @deadline
      timeout, since = @timeout, @waiting_since
      since.call + timeout - Time.instant if timeout && since
    end

    private def time_left : Time::Span?
      return @timeout unless deadline = @deadline
      Math.max(deadline - Time.instant, Time::Span::ZERO)
    end

    private def truncated : ConnectionError
      ConnectionError.new(ErrorCode::FrameError, "Stream #{@stream.id} ends within a frame")
    end
  end
end
