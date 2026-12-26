module HTTP3
  class Server
    # The request that handlers get.
    #
    # ```
    # server = HTTP3::Server.new(OpenSSL::SSL::Context::Server.new) do |context|
    #   if request = context.request.as?(HTTP3::Server::Request)
    #     context.response.print request.priority
    #   end
    # end
    # ```
    class Request < HTTP::Request
      include NeverIndexed

      # What the request began with.
      getter head : RequestHead
      # The ID of the stream.
      getter stream_id : UInt64
      getter connection : ServerConnection

      @message : MessageStream

      # :nodoc:
      def initialize(@head, @message : MessageStream, body : IO?)
        @connection = @message.connection.as(ServerConnection)
        @stream_id = @message.id
        @never_indexed = @head.never_indexed
        super(@head.method, @head.path || @head.authority, @head.headers, body, internal: nil)
      end

      # Always `HTTP/3`.
      def version : String
        "HTTP/3"
      end

      # Whether an attacker may have sent this request, which they recorded before. That is
      # so if it arrived as early data (0-RTT), and until the handshake is complete; see
      # `Config#early_data?`. Only requests whose method is safe are handled before.
      #
      # Who forwards such a request to another server should tell it with the header
      # `Early-Data: 1`, and pass an answer with status 425 on (RFC 8470 section 5).
      def early_data? : Bool
        @message.stream.early_data? && !@connection.session.established?
      end

      # Waits until it is certain that this request is no replay. Returns at once if it was
      # not sent as early data. Raises `QUIC::ConnectionError` if it turns out to be one, or
      # if the connection fails for another reason.
      #
      # ```
      # server = HTTP3::Server.new(OpenSSL::SSL::Context::Server.new) do |context|
      #   request = context.request.as(HTTP3::Server::Request)
      #   # A GET request, but counting it twice would be wrong.
      #   request.wait_established if request.path == "/vote"
      # end
      # ```
      def wait_established : Nil
        @connection.session.wait_established
      end

      # How urgent the response is to the client. If it did not say, responses take
      # turns (`Priority#incremental?`).
      def priority : Priority
        @message.client_priority
      end

      # The headers after the body. Nil if there were none, or as long as the body
      # was not read to its end.
      def trailers : HTTP::Headers?
        @message.trailers
      end
    end
  end
end
