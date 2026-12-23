require "http/headers"

module HTTP3
  class Stream
    # ResponseOutput adapts Stream for use as HTTP::Server::Response output
    class ResponseOutput < IO
      getter stream : Stream

      def initialize(@stream : Stream)
        @headers_sent = false
        @closed = false
      end

      def write(slice : Bytes) : Nil
        raise "Stream closed" if @closed

        # Write as DATA frame
        @stream.send_data(slice) unless slice.empty?
      end

      def close
        return if @closed
        @closed = true
        @stream.finish
      end

      def closed? : Bool
        @closed
      end

      def read(slice : Bytes)
        raise IO::Error.new("Can't read from response output")
      end

      # Methods required by HTTP::Server::Response::Output
      def write_headers(headers : HTTP::Headers)
        return if @headers_sent
        @headers_sent = true
        @stream.send_headers(headers)
      end
    end
  end
end
