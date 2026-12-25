module HTTP3
  # A request to speak another protocol on a stream: extended CONNECT (RFC 9220).
  # Given to `Extension::Handler#accept_connect`.
  class ConnectRequest
    getter connection : ServerConnection
    getter head : RequestHead
    # The response, if there was one.
    getter response : ResponseHead?

    # :nodoc:
    def initialize(@connection, @message : MessageStream, @head, @datagrams : Channel(Bytes)?)
    end

    # The ID of the stream, which other streams and datagrams refer to.
    def id : UInt64
      @message.id
    end

    # The name of the protocol.
    def protocol : String
      @head.protocol.as(String)
    end

    def headers : HTTP::Headers
      @head.headers
    end

    def remote_address : Socket::IPAddress
      @connection.session.remote_address
    end

    # Accepts the request. Raises `ArgumentError` if *status* is not a successful
    # one, and `Error` if the request was answered already.
    def accept(headers : HTTP::Headers = HTTP::Headers.new, status : HTTP::Status = HTTP::Status::OK) : Tunnel
      raise ArgumentError.new("Not successful: #{status}") unless status.success?
      response = respond(status, headers)
      @message.begin_content(nil)
      @tunnel = Tunnel.new(@connection, @message, @datagrams, response) { }
    end

    # Refuses the request, with *message* as the body of the response.
    def refuse(status : HTTP::Status, headers : HTTP::Headers = HTTP::Headers.new, message : String = "") : Nil
      raise ArgumentError.new("Neither an error nor a redirection: #{status}") if status.success? || status.informational?
      respond(status, headers, message.to_slice)
      @message.finish
    end

    private def respond(status, headers, body = Bytes.empty) : ResponseHead
      raise Error.new("The request was answered already") if @response
      response = ResponseHead.new(status, headers)
      @message.write_head(response.to_fields, body)
      @response = response
    end

    # Ends what is left when the handler has returned.
    #
    # :nodoc:
    def finish : Nil
      refuse(:not_implemented) unless @response
      @tunnel.try(&.close)
    end

    @tunnel : Tunnel?
  end
end
