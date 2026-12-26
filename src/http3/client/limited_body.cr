module HTTP3
  class Client
    # :nodoc:
    #
    # The body of a response after decompression, as far as
    # `Config#max_response_body_size` allows.
    class LimitedBody < IO
      @size = 0_i64

      def initialize(@io : IO, @limit : Int64)
      end

      def read(slice : Bytes) : Int32
        size = @io.read(slice)
        @size += size
        raise BodyTooLargeError.new(@limit) if @size > @limit
        size
      end

      def peek : Bytes?
        @io.peek
      end

      def write(slice : Bytes) : NoReturn
        raise IO::Error.new("Can't write to HTTP3::Client::LimitedBody")
      end

      def close : Nil
        @io.close
      end

      def closed? : Bool
        @io.closed?
      end
    end
  end
end
