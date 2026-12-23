module HTTP3
  # :nodoc:
  # An `IO` wrapper that replays a pre-read byte buffer before delegating
  # subsequent reads to an underlying `IO`.
  #
  # Used internally when inspecting the leading bytes of a QUIC stream (for
  # example, pre-validating the first frame on a control stream) without losing
  # those bytes for downstream frame decoders.
  #
  # ```
  # underlying = IO::Memory.new("world")
  # stream = HTTP3::BufferedStream.new(underlying, "hello ".to_slice)
  # stream.gets_to_end # => "hello world"
  # ```
  class BufferedStream < IO
    # The underlying `IO` wrapped by this buffered stream.
    #
    # ```
    # underlying = IO::Memory.new("body")
    # stream = HTTP3::BufferedStream.new(underlying, Bytes.empty)
    # stream.underlying # => underlying
    # ```
    getter underlying : IO
    @buffer : Bytes
    @buffer_pos : Int32 = 0

    # Creates a new `BufferedStream` that yields `buffer` first, then reads
    # from `underlying`.
    #
    # ```
    # stream = HTTP3::BufferedStream.new(IO::Memory.new("def"), "abc".to_slice)
    # ```
    def initialize(@underlying : IO, @buffer : Bytes)
    end

    # Reads bytes into `slice`, draining the pre-read buffer before reading
    # from `#underlying`.
    #
    # ```
    # stream = HTTP3::BufferedStream.new(IO::Memory.new("34"), "12".to_slice)
    # buf = Bytes.new(4)
    # stream.read(buf) # => 4
    # String.new(buf)  # => "1234"
    # ```
    def read(slice : Bytes) : Int32
      # First, read from buffer if we have data
      if @buffer_pos < @buffer.size
        bytes_from_buffer = Math.min(slice.size, @buffer.size - @buffer_pos)
        slice.copy_from(@buffer[@buffer_pos, bytes_from_buffer])
        @buffer_pos += bytes_from_buffer

        # If we filled the slice from buffer, return
        return bytes_from_buffer if bytes_from_buffer == slice.size

        # Otherwise, read remaining from underlying stream
        bytes_from_stream = @underlying.read(slice[bytes_from_buffer, slice.size - bytes_from_buffer])
        bytes_from_buffer + bytes_from_stream
      else
        # Buffer exhausted, read directly from underlying
        @underlying.read(slice)
      end
    end

    # Writes `slice` directly to `#underlying`.
    #
    # ```
    # io = IO::Memory.new
    # stream = HTTP3::BufferedStream.new(io, Bytes.empty)
    # stream.write("ok".to_slice)
    # io.to_s # => "ok"
    # ```
    def write(slice : Bytes) : Nil
      @underlying.write(slice)
    end

    # Closes `#underlying`.
    #
    # ```
    # stream = HTTP3::BufferedStream.new(IO::Memory.new, Bytes.empty)
    # stream.close
    # ```
    def close : Nil
      @underlying.close
    end

    # Returns the stream ID of `#underlying` if it responds to `#id`, or `0_u64` otherwise.
    #
    # ```
    # stream = HTTP3::BufferedStream.new(IO::Memory.new, Bytes.empty)
    # stream.id # => 0_u64
    # ```
    def id : UInt64
      if @underlying.responds_to?(:id)
        @underlying.id
      else
        0_u64
      end
    end
  end
end
