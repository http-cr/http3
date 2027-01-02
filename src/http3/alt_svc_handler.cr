module HTTP3
  # Tells clients of HTTP/1.1 and HTTP/2 that the server also speaks HTTP/3, by
  # means of the `Alt-Svc` header (RFC 7838). Most browsers do not try it
  # otherwise, unless an `HTTPS` record in DNS tells them.
  #
  # ```
  # handlers = [HTTP3::AltSvcHandler.new(443), HTTP::LogHandler.new] of HTTP::Handler
  # server = HTTP::Server.new(handlers) { |context| context.response.print "Hello" }
  # ```
  #
  # Responses for which handlers call `HTTP::Server::Response#respond_with_status`
  # do not have it, because that removes all headers.
  class AltSvcHandler
    include HTTP::Handler

    # The UDP port of the `Server`.
    property port : Int32

    # How long clients should remember.
    property max_age : Time::Span

    def initialize(@port : Int32, @max_age : Time::Span = 1.day)
    end

    def call(context : HTTP::Server::Context) : Nil
      context.response.headers["Alt-Svc"] = %(#{ALPN}=":#{@port}"; ma=#{@max_age.total_seconds.to_i})
      call_next(context)
    end
  end
end
