module HTTP3
  class Client
    # The response that `Client` returns, or passes to the block.
    #
    # ```
    # client = HTTP3::Client.new("localhost", 4433)
    # response = client.get("/").as(HTTP3::Client::Response)
    # response.trailers # => nil
    # client.close
    # ```
    class Response < HTTP::Client::Response
      include NeverIndexed

      # :nodoc:
      def initialize(@message : MessageStream, head : ResponseHead, body_io : IO?)
        @never_indexed = head.never_indexed
        super(head.status, nil, head.headers, nil, "HTTP/3", body_io)
      end

      # The headers after the body. Nil if there were none, or as long as the body
      # was not read to its end.
      def trailers : HTTP::Headers?
        @message.trailers
      end
    end
  end
end
