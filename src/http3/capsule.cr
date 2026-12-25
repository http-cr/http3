module HTTP3
  # A message of the capsule protocol (RFC 9297 section 3), which protocols that
  # were started with extended CONNECT can speak on their `Tunnel`.
  #
  # ```
  # io = IO::Memory.new
  # HTTP3::Capsule.new(0x2843, "bye".to_slice).to_io(io)
  # io.rewind
  # HTTP3::Capsule::Reader.new(io, types: {0x2843_u64}).each do |capsule|
  #   String.new(capsule.value) # => "bye"
  # end
  # ```
  struct Capsule
    # The type of capsules that carry a datagram.
    DATAGRAM = 0_u64

    getter type : UInt64
    getter value : Bytes

    def initialize(type : Int, @value : Bytes)
      @type = type.to_u64
    end

    # Writes the capsule, at once.
    def to_io(io : IO) : Nil
      buffer = IO::Memory.new(@value.size + 16)
      Varint.write(buffer, @type)
      Varint.write(buffer, @value.size)
      buffer.write(@value)
      io.write(buffer.to_slice)
    end

    # Reads capsules, however they are split among frames and packets.
    #
    # Capsules of other than the given types are skipped, as the RFC demands,
    # whatever their size.
    #
    # `#next` raises `StreamError` if there is only part of a capsule, or one of
    # the given types has more than *max_size* bytes.
    class Reader
      include Iterator(Capsule)

      def initialize(@io : IO, *, types : Enumerable(UInt64), @max_size : Int32 = 65_536)
        @types = Set(UInt64).new
        @types.concat(types)
      end

      # Waits for the next capsule. Stops at the end of the stream.
      def next : Capsule | Stop
        while type = Varint.read?(@io)
          size = Varint.read(@io)
          if @types.includes?(type)
            raise StreamError.new(ErrorCode::ExcessiveLoad, "Capsule of #{size} bytes") if size > @max_size
            value = Bytes.new(size)
            @io.read_fully(value)
            return Capsule.new(type, value)
          end
          skip(size)
        end
        stop
      rescue error : IO::EOFError
        raise StreamError.new(ErrorCode::MessageError, "Truncated capsule", cause: error)
      end

      private def skip(size : UInt64) : Nil
        buffer = uninitialized UInt8[4096]
        while size > 0
          count = @io.read(buffer.to_slice[0, Math.min(size, buffer.size.to_u64)])
          raise IO::EOFError.new if count == 0
          size -= count
        end
      end
    end
  end
end
