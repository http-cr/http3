module HTTP3
  # An HTTP/3 server. It runs the same handlers as `HTTP::Server`, with a
  # `HTTP::Server::Context` for every request.
  #
  # ```
  # context = OpenSSL::SSL::Context::Server.new
  # context.certificate_chain = "server.crt"
  # context.private_key = "server.key"
  #
  # handlers = [HTTP::ErrorHandler.new, HTTP::LogHandler.new, HTTP::CompressHandler.new]
  # server = HTTP3::Server.new(context, handlers) do |context|
  #   context.response.content_type = "text/plain"
  #   context.response.print "Hello from #{context.request.version}"
  # end
  #
  # server.bind("localhost", 443)
  # server.listen
  # ```
  #
  # Every request is handled in a fiber of its own. Request bodies and responses are
  # streamed. A handler that is slow, or waits for a slow client, does not hold up
  # others, not even those of the same connection.
  #
  # Browsers use HTTP/3 only after a server told them over HTTP/1.1 or HTTP/2, see
  # `AltSvcHandler`. To run both in one `HTTP::Server`, see `#listener`.
  #
  # ### What is different from HTTP/1.1
  #
  # * `HTTP::Request#version` is `HTTP/3`. The request is a `Server::Request`, and the
  #   response a `Server::Response`, which offer some more.
  # * Headers that are about HTTP/1.1 connections, like `Connection`, are not sent.
  # * Connections cannot be upgraded: `HTTP::Server::Response#upgrade` answers with
  #   status 501.
  # * If a handler raises after part of the response was sent, the stream is reset, so
  #   that the client does not take the response for complete.
  class Server
    # How long `#close` waits for connections that are being made.
    private HANDSHAKE_GRACE = 3.seconds

    getter config : Config

    @quic : QUIC::Server
    @processor : RequestProcessor
    @extensions : Array(Extension)
    @settings : Settings
    @connections = Set(ServerConnection).new
    @mutex = Sync::Mutex.new
    # Until when requests in progress have to be complete, once the server is closed.
    @deadline : Time::Instant?
    @closed = Channel(Nil).new

    # *context* has the certificate. It is changed for HTTP/3, so do not use it for
    # anything else, like HTTPS over TCP.
    #
    # Raises `ArgumentError` if `QUIC::Config#early_data?` is set, which is not
    # supported, or if extensions contradict each other.
    def initialize(context : OpenSSL::SSL::Context::Server, handler : HTTP::Handler | HTTP::Handler::HandlerProc, *,
                   config : Config = Config.new, extensions : Enumerable(Extension) = [] of Extension)
      @config = config.dup
      raise ArgumentError.new("Early data is not supported") if @config.quic.early_data?
      @extensions = extensions.map(&.as(Extension)).to_a
      @config.quic.datagrams = @extensions.any?(&.datagrams?)
      @settings = Connection.settings(@config, @extensions, server: true)
      @processor = RequestProcessor.new(handler, @config)
      @quic = QUIC::Server.new(context, @config.quic)
      @quic.handle(ALPN) { |session| handle(session) }
    end

    # Same, with the block as the handler.
    def self.new(context : OpenSSL::SSL::Context::Server, *, config : Config = Config.new,
                 extensions : Enumerable(Extension) = [] of Extension, &handler : HTTP::Handler::HandlerProc) : self
      new(context, handler, config: config, extensions: extensions)
    end

    # Same, with a chain of *handlers*, each of which can call the next.
    def self.new(context : OpenSSL::SSL::Context::Server, handlers : Indexable(HTTP::Handler), *, config : Config = Config.new,
                 extensions : Enumerable(Extension) = [] of Extension) : self
      new(context, HTTP::Server.build_middleware(handlers), config: config, extensions: extensions)
    end

    # Same, with the block at the end of the chain.
    def self.new(context : OpenSSL::SSL::Context::Server, handlers : Indexable(HTTP::Handler), *, config : Config = Config.new,
                 extensions : Enumerable(Extension) = [] of Extension, &handler : HTTP::Handler::HandlerProc) : self
      new(context, HTTP::Server.build_middleware(handlers, handler), config: config, extensions: extensions)
    end

    # Uses the certificate of *context* for clients that ask for *name*, which can be
    # a wildcard like `"*.example.com"`. Has to be called before `#listen`.
    def add_host(name : String, context : OpenSSL::SSL::Context::Server) : self
      @quic.add_host(name, context)
      self
    end

    # Receives connections at the UDP *port* of *host*, a name or an address, or at
    # any port if it is 0. Returns the address. Can be called several times.
    #
    # `"0.0.0.0"` stands for all IPv4 addresses, and `"::"` for all IPv6 addresses.
    def bind(host : String, port : Int32) : Socket::IPAddress
      @quic.bind(host, port)
    end

    # The addresses the server is bound to.
    def addresses : Array(Socket::IPAddress)
      @quic.addresses
    end

    # Handles requests until `#close` is called.
    def listen : Nil
      @quic.listen
    end

    def listening? : Bool
      @quic.listening?
    end

    # Whether `#close` was called.
    def closed? : Bool
      @mutex.synchronize { !@deadline.nil? }
    end

    # The connections that are not over.
    def connections : Array(ServerConnection)
      @mutex.synchronize { @connections.to_a }
    end

    # Stops the server. New requests are refused, in a way that clients can repeat
    # them elsewhere. Requests in progress have until *timeout*, by default
    # `Config#drain_timeout`, to complete. Returns when they have, and the sockets are
    # closed; so do not call it in a handler.
    #
    # If another fiber is closing the server already, waits for that, but not longer
    # than *timeout*, after which requests are cut off.
    def close(timeout : Time::Span = config.drain_timeout) : Nil
      deadline = Time.instant + timeout
      first = @mutex.synchronize { @deadline.nil?.tap { @deadline ||= deadline } }
      return hurry(timeout) unless first
      begin
        @quic.stop_accepting
        WaitGroup.wait do |group|
          connections.each { |connection| group.spawn { connection.shutdown(timeout) } }
        end
        # What was not a connection yet. Those clients have to be told too that their
        # requests were not processed.
        @quic.drain((deadline - Time.instant).clamp(Time::Span::ZERO, HANDSHAKE_GRACE))
      ensure
        close_sockets
        @closed.close
      end
    end

    # Helps another fiber that is closing the server.
    private def hurry(timeout) : Nil
      select
      when @closed.receive?
      when timeout(timeout)
        close_sockets
      end
    end

    private def close_sockets : Nil
      @quic.close(ErrorCode::NoError.value)
    end

    # What to give to `HTTP::Server#bind`, so that an `HTTP::Server` starts and stops
    # this server together with itself:
    #
    # ```
    # hello = ->(context : HTTP::Server::Context) { context.response.print "Hello" }
    # handler = HTTP::Server.build_middleware([HTTP3::AltSvcHandler.new(443), HTTP::CompressHandler.new], hello)
    #
    # http3 = HTTP3::Server.new(OpenSSL::SSL::Context::Server.new, handler)
    # http3.bind("0.0.0.0", 443)
    #
    # server = HTTP::Server.new(handler)
    # server.bind_tls("0.0.0.0", 443, OpenSSL::SSL::Context::Server.new)
    # server.bind(http3.listener)
    # server.listen
    # ```
    #
    # `HTTP::Server#close` does not wait for requests in progress, but
    # `HTTP::Server#listen` returns only when those of HTTP/3 are done.
    #
    # Has to be bound before.
    def listener : Socket::Server
      raise Error.new("The server is not bound to an address") if addresses.empty?
      Listener.new(self)
    end

    private def handle(session) : Nil
      connection = ServerConnection.new(session, @config, @settings, @processor)
      deadline = @mutex.synchronize do
        @connections << connection
        @deadline
      end
      begin
        spawn(name: "HTTP3 shutdown") { connection.shutdown(Math.max(deadline - Time.instant, Time::Span::ZERO)) } if deadline
        connection.run(@extensions)
      ensure
        @mutex.synchronize { @connections.delete(connection) }
      end
    rescue error : IO::TimeoutError
      # Not enough streams for a connection of HTTP/3.
      session.close(ErrorCode::GeneralProtocolError.value, error.message || "")
    end
  end
end

require "./server/*"
