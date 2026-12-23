module HTTP3
  # Buffered stream wrapper that allows peeking at data before consuming
  # Used for pre-validation of control stream first frame
  class BufferedStream < IO
    getter underlying : IO
    @buffer : Bytes
    @buffer_pos : Int32 = 0

    def initialize(@underlying : IO, @buffer : Bytes)
    end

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

    def write(slice : Bytes) : Nil
      @underlying.write(slice)
    end

    def close : Nil
      @underlying.close
    end

    def id : UInt64
      if @underlying.responds_to?(:id)
        @underlying.id
      else
        0_u64
      end
    end
  end
end
