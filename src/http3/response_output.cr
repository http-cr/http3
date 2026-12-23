require "http/headers"

module HTTP3
  class Stream
    # :nodoc:
    # Write-only `IO` adapter that wraps an `HTTP3::Stream` as the output sink
    # for `HTTP::Server::Response`, translating writes into HTTP/3 `DATA` frames
    # and `#close` into stream FIN.
    #
    # ```
    # output = HTTP3::Stream::ResponseOutput.new(stream)
    # output.write_headers(HTTP::Headers{":status" => "200"})
    # output.print("Hello HTTP/3")
    # output.close
    # ```
    class ResponseOutput < IO
      # The underlying `HTTP3::Stream` backing this response output.
      #
      # ```
      # output = HTTP3::Stream::ResponseOutput.new(stream)
      # output.stream # => stream
      # ```
      getter stream : Stream

      # Creates a new `ResponseOutput` writing to `stream`.
      #
      # ```
      # output = HTTP3::Stream::ResponseOutput.new(stream)
      # ```
      def initialize(@stream : Stream)
        @headers_sent = false
        @closed = false
      end

      # Writes `slice` as an HTTP/3 `DATA` frame on `#stream`.
      #
      # Raises if the output has already been closed.
      #
      # ```
      # output.write("chunk".to_slice)
      # ```
      def write(slice : Bytes) : Nil
        raise "Stream closed" if @closed

        # Write as DATA frame
        @stream.send_data(slice) unless slice.empty?
      end

      # Marks the output as closed and finishes `#stream` (sends FIN).
      #
      # ```
      # output.close
      # output.closed? # => true
      # ```
      def close
        return if @closed
        @closed = true
        @stream.finish
      end

      # Returns `true` if `#close` has been called.
      #
      # ```
      # output.closed? # => false
      # ```
      def closed? : Bool
        @closed
      end

      # Always raises `IO::Error` because `ResponseOutput` is write-only.
      #
      # ```
      # output.read(Bytes.new(16)) # raises IO::Error
      # ```
      def read(slice : Bytes)
        raise IO::Error.new("Can't read from response output")
      end

      # Sends `headers` as an HTTP/3 `HEADERS` frame on `#stream` (idempotent;
      # subsequent calls are ignored).
      #
      # ```
      # output.write_headers(HTTP::Headers{":status" => "200", "content-type" => "text/plain"})
      # ```
      def write_headers(headers : HTTP::Headers)
        return if @headers_sent
        @headers_sent = true
        @stream.send_headers(headers)
      end
    end
  end
end
