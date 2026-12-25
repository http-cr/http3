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
