module HTTP3
  # :nodoc:
  #
  # Reads the frames of a stream as they arrive, without reading ahead.
  class FrameReader
    # What of the payload of the current frame was not read yet.
    getter remaining = 0_u64

    # Until when everything has to arrive. Has precedence over `#timeout`.
    property deadline : Time::Instant?

    # How long to wait for anything.
    property timeout : Time::Span?

    # If set, waiting goes on after `#timeout` while this returns true.
    property patience : (-> Bool)?

    def initialize(@stream : QUIC::Stream)
    end

    # Reads the type of the next frame, or of the stream. Nil at the end of the
    # stream.
    def type? : UInt64?
      raise "BUG: unread payload" if @remaining > 0
      return unless first = wait { @stream.read_byte }
      size = 1 << (first >> 6)
      value = (first & 0x3f).to_u64
      return value if size == 1
      buffer = uninitialized UInt8[7]
      rest = buffer.to_slice[0, size - 1]
      fill(rest)
      rest.each { |byte| value = value << 8 | byte }
      value
    end

    # Reads the length that follows a type, and returns it.
    def length : UInt64
      @remaining = type? || raise truncated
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

    # Reads the rest of the payload, which has to have at most *limit* bytes.
    def payload(limit : Int) : Bytes
      raise ConnectionError.new(ErrorCode::ExcessiveLoad, "Frame of #{@remaining} bytes") if @remaining > limit
      buffer = Bytes.new(@remaining)
      fill(buffer)
      @remaining = 0
      buffer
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
      return false if @remaining > 0
      @stream.read_timeout = Time::Span::ZERO
      @stream.peek.empty?
    rescue IO::TimeoutError
      false
    end

    private def fill(slice : Bytes) : Nil
      until slice.empty?
        size = wait { @stream.read(slice) }
        raise truncated if size == 0
        slice += size
      end
    end

    private def wait(&)
      loop do
        @stream.read_timeout = time_left
        begin
          return yield
        rescue error : IO::TimeoutError
          raise error unless @deadline.nil? && @patience.try(&.call)
        end
      end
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
