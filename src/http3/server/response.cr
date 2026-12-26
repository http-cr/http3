module HTTP3
  class Server
    # The response that handlers get.
    #
    # `#flush` sends the headers, even if there is no body yet.
    class Response < HTTP::Server::Response
      include NeverIndexed

      # Not used, because `Output` sends everything.
      private NOWHERE = IO::Memory.new(Bytes.empty, writable: false)

      # Headers to send after the body, as gRPC needs them. Can be changed until the
      # response is closed.
      getter trailers = HTTP::Headers.new

      @message : MessageStream
      @stream_output : Output

      # :nodoc:
      def initialize(@message, *, head_only : Bool, connect : Bool = false)
        super(NOWHERE, "HTTP/3")
        @original_output = @output = @stream_output = Output.new(NOWHERE, @message, head_only, connect)
        @stream_output.http3_response = self
      end

      # Sends headers ahead of the response, with one of the informational statuses,
      # for example `HTTP::Status::EARLY_HINTS`.
      def inform(status : HTTP::Status, headers : HTTP::Headers = HTTP::Headers.new) : Nil
        raise ArgumentError.new("Not informational: #{status}") unless status.informational?
        check_headers
        @message.write_head(ResponseHead.new(status, headers).to_fields)
      end

      # Tells how to share the connection with other responses, whatever the client
      # wants. A `Priority` header does the same.
      def priority=(priority : Priority) : Priority
        @message.chosen_priority = priority
        priority
      end

      # Answers with status 501: HTTP/3 has no way to switch protocols.
      def upgrade(&_block : IO ->) : Nil
        respond_with_status(:not_implemented)
      end

      # :nodoc:
      def headers_sent? : Bool
        wrote_headers?
      end

      # :nodoc:
      #
      # Whether the client got, or will get, all of the response.
      def complete? : Bool
        @stream_output.complete?
      end

      # :nodoc:
      #
      # The headers to send. Raises `ArgumentError` if some cannot be sent.
      def send_headers : QPACK::Headers
        raise ArgumentError.new("Status #{status.code} is no final one, see #inform") if status.informational?
        if cookies = @cookies
          cookies.add_response_headers(headers)
        end
        head = ResponseHead.new(status, headers)
        head.never_index(never_indexed)
        head.to_fields
      end

      # :nodoc:
      def headers_sent=(sent : Bool) : Bool
        @wrote_headers = sent
      end
    end
  end
end

require "./response/output"
