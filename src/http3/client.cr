module HTTP3
  # An HTTP/3 client. It is an `HTTP::Client`, with all of its methods, but several
  # fibers can use it at the same time.
  #
  # ```
  # client = HTTP3::Client.new("localhost", 4433)
  # client.get("/").status_code # => 200
  #
  # client.post("/upload", body: File.open("ca.crt")) do |response|
  #   response.body_io.gets_to_end
  # end
  # client.close
  # ```
  #
  # The client connects when it has to, and keeps the connection for further
  # requests, all of which share it. If the server closes it or goes away, the next
  # request makes a new one. That a server has disappeared without a word is noticed after
  # `QUIC::Config#idle_timeout`, or when a request exceeds its `#read_timeout`.
  #
  # By default the certificate of the server has to be for the host, and issued by
  # an authority that the system trusts. To trust another one, pass a TLS context,
  # which can have other uses too, but must not be changed while it is in use. To
  # decide yourself, pass *verify_certificate*:
  #
  # ```
  # trusted = Bytes.new(32)
  # HTTP3::Client.new("localhost", 4433, verify_certificate: ->(certificate : QUIC::Certificate) {
  #   certificate.fingerprint == trusted
  # })
  # ```
  #
  # ### Differences to `HTTP::Client`
  #
  # * It is for `https` only, and does not fall back to HTTP/1.1.
  # * There is no `Connection` header, and no `dns_timeout`.
  # * If the response has begun before the request body was sent, it is available at
  #   once. The rest of the body is sent meanwhile, by another fiber, which has ended
  #   when the method returns, so that you can use the body for something else. Only if
  #   the server does not want the rest, and the fiber waits for more than a second for
  #   an `IO` like a socket or pipe to provide more, does it go on until that has some,
  #   or is closed.
  # * Requests ask the server to share the connection fairly among responses, with the
  #   header `Priority: i`. Set another one (see `Priority`) to change that.
  # * With `Config#early_data?`, requests without side effects can be sent before the
  #   handshake is complete, when the client connects again.
  # * Requests that the server has certainly not processed are sent again on a new
  #   connection, if their body can be read again.
  class Client < HTTP::Client
    # How often to send a request that the server refuses to look at.
    private MAX_ATTEMPTS = 3

    getter config : Config

    @quic : QUIC::Client
    @extensions : Array(Extension)
    @settings : Settings
    @connector : Connector

    # Raises `ArgumentError` if *host* is more than that, or *tls* is false.
    def initialize(host : String, port : Int? = nil, tls : TLSContext = true, *, config : Config = Config.new,
                   extensions : Enumerable(Extension) = [] of Extension, verify_certificate : (QUIC::Certificate -> Bool)? = nil)
      raise ArgumentError.new("HTTP/3 always uses TLS") if tls == false
      super(host, port, tls || true)
      @config = config.dup
      @extensions = extensions.map(&.as(Extension)).to_a
      @config.quic.datagrams = @extensions.any?(&.datagrams?)
      @settings = Connection.settings(@config, @extensions, server: false)
      @quic = QUIC::Client.new(alpn: {ALPN}, tls: @tls.as(OpenSSL::SSL::Context::Client), config: @config.quic, verify_certificate: verify_certificate)
      name = host.starts_with?('[') ? host[1..-2] : host.rchop('.')
      @connector = Connector.new(@quic, name, @port, @config, @settings, @extensions)
    end

    # Same, for the host and port of *uri*.
    def self.new(uri : URI, tls : TLSContext = true, *, config : Config = Config.new,
                 extensions : Enumerable(Extension) = [] of Extension, verify_certificate : (QUIC::Certificate -> Bool)? = nil) : self
      raise ArgumentError.new("Unsupported scheme: #{uri.scheme.inspect}") unless uri.scheme == "https"
      new(validate_host(uri), uri.port, tls, config: config, extensions: extensions, verify_certificate: verify_certificate)
    end

    # Same as the others, but passes the client to the block, and closes it at the
    # end.
    def self.new(host_or_uri : String | URI, port : Int? = nil, tls : TLSContext = true, *, config : Config = Config.new,
                 extensions : Enumerable(Extension) = [] of Extension, verify_certificate : (QUIC::Certificate -> Bool)? = nil, &)
      client =
        if host_or_uri.is_a?(URI)
          new(host_or_uri, tls, config: config, extensions: extensions, verify_certificate: verify_certificate)
        else
          new(host_or_uri, port, tls, config: config, extensions: extensions, verify_certificate: verify_certificate)
        end
      begin
        yield client
      ensure
        client.close
      end
    end

    # The connection to the server, which is made if there is none that can be used.
    # For extensions.
    def connection : ClientConnection
      @connector.connection(@connect_timeout)
    end

    # Closes the connection. Requests in progress fail, and whoever waits for them
    # wakes up. The client can be used again after that.
    def close : Nil
      @connector.close
    end

    # Executes a request, and returns the response with its body.
    #
    # Raises an `IO::Error` if there is no response, or only part of one: see
    # `Error`.
    def exec(request : HTTP::Request) : HTTP::Client::Response
      exec(request) do |response|
        response.consume_body_io
        response
      end
    end

    # Executes a request, and passes the response to the block. Its body can be
    # read while it arrives, with `HTTP::Client::Response#body_io`. What the block
    # does not read is not transferred.
    def exec(request : HTTP::Request, &)
      around_exec(request) do
        perform(request) { |response| yield response }
      end
    end

    private def perform(request, &)
      decompress = @compress && !request.headers.has_key?("Accept-Encoding")
      request.headers["Accept-Encoding"] = "gzip, deflate" if decompress
      request.headers["Host"] ||= host_header
      request.headers["User-Agent"] ||= "Crystal"
      @before_request.try &.each &.call(request)

      exchange = start(request, decompress)
      begin
        result = yield exchange.response
        exchange.finish
        result
      ensure
        exchange.close
      end
    end

    # Whether *request* may be handled twice, because an attacker sends it again.
    private def early_data?(request, body) : Bool
      @config.early_data? && body.io.nil? && RequestHead.safe?(request.method)
    end

    # Sends the request, and waits for the beginning of the response.
    private def start(request, decompress) : Exchange
      body = RequestBody.new(request)
      generation = @connector.close_generation
      attempt = 0
      loop do
        attempt += 1
        early = attempt == 1 && early_data?(request, body)
        connection = @connector.connection(@connect_timeout, early: early, generation: generation)
        exchange = Exchange.new(connection, request, body, decompress, @read_timeout, @write_timeout, @connect_timeout)
        begin
          exchange.start
          return exchange unless exchange.too_early?
          exchange.close
          Log.debug { "Trying again after the handshake: #{request.method} #{request.resource}" }
        rescue error : IO::Error
          exchange.close
          # The next request should not have to wait, too.
          connection.retire if exchange.server_lost?(error)
          raise error unless @connector.close_generation == generation && attempt < MAX_ATTEMPTS && exchange.repeatable?(error) && body.rewind
          # GOAWAY may be on its way.
          connection.retire if exchange.rejected?(error)
          Log.debug(exception: error) { "Trying again: #{request.method} #{request.resource}" }
        rescue error
          exchange.close
          raise error
        end
      end
    end
  end
end

require "./client/*"
