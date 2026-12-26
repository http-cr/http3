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
      # so if it arrived as early data (0-RTT) directly on this connection, and until the
      # handshake is complete; see `Config#early_data?`. Only requests whose method is safe
      # are handled before.
      #
      # If the server sits behind a proxy that accepts 0-RTT and forwards requests with
      # `Early-Data: 1`, check `#forwarded_early_data?` as well: waiting on this connection
      # cannot rule out a replay that happened at the proxy, so reply with status 425 if a
      # replay would do harm (RFC 8470 section 5).
      def early_data? : Bool
        @message.stream.early_data? && !@connection.session.established?
      end

      # Whether an intermediary indicated with an `Early-Data: 1` header (RFC 8470)
      # that this request arrived in 0-RTT on an earlier hop. Unlike `#early_data?`,
      # `#wait_established` cannot protect against replays here; reject unsafe actions
      # with `425 Too Early`.
      def forwarded_early_data? : Bool
        @headers.get?("Early-Data").try(&.any?(&.==("1"))) || false
      end

      # Waits until it is certain that direct 0-RTT on this connection is no replay.
      # Returns at once if it was not sent as early data on this connection (this does
      # not cover `#forwarded_early_data?`). Raises `QUIC::ConnectionError` if it turns
      # out to be a replay, or if the connection fails for another reason.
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
