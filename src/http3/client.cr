# HTTP/3 Client Support (RFC 9114 + RFC 9220 Extended CONNECT + WebTransport)
#
# Example:
#   require "http3"
#
#   HTTP3::Client.new("example.com", 443) do |client|
#     response = client.get("/")
#     puts response.body
#   end

require "http/client"
require "openssl"
require "quic"
require "./connection"
require "./stream"
require "./extended_connect"

module HTTP3
  class Client
    getter host : String
    getter port : Int32
    # ameba:disable Naming/QueryBoolMethods
    getter tls : Bool
    getter timeout : Time::Span

    @endpoint : QUIC::Endpoint?
    @quic_session : QUIC::Session?
    @connection : Connection?
    @ssl_context : OpenSSL::SSL::Context::Client?
    @verify_mode : OpenSSL::SSL::VerifyMode

    def self.new(
      host : String,
      port : Int32 = 443,
      tls : Bool = true,
      verify_mode : OpenSSL::SSL::VerifyMode = OpenSSL::SSL::VerifyMode::PEER,
      ssl_context : OpenSSL::SSL::Context::Client? = nil,
      timeout : Time::Span = 30.seconds,
      &
    )
      client = new(host, port, tls, verify_mode, ssl_context, timeout)
      begin
        yield client
      ensure
        client.close
      end
    end

    def initialize(
      @host : String,
      @port : Int32 = 443,
      @tls : Bool = true,
      @verify_mode : OpenSSL::SSL::VerifyMode = OpenSSL::SSL::VerifyMode::PEER,
      @ssl_context : OpenSSL::SSL::Context::Client? = nil,
      @timeout : Time::Span = 30.seconds,
    )
    end

    def get(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("GET", path, headers, nil)
    end

    def post(path : String, headers : HTTP::Headers? = nil, body : String | Bytes | IO | Nil = nil) : HTTP::Client::Response
      exec("POST", path, headers, body)
    end

    def put(path : String, headers : HTTP::Headers? = nil, body : String | Bytes | IO | Nil = nil) : HTTP::Client::Response
      exec("PUT", path, headers, body)
    end

    def delete(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("DELETE", path, headers, nil)
    end

    def head(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("HEAD", path, headers, nil)
    end

    def options(path : String, headers : HTTP::Headers? = nil) : HTTP::Client::Response
      exec("OPTIONS", path, headers, nil)
    end

    def patch(path : String, headers : HTTP::Headers? = nil, body : String | Bytes | IO | Nil = nil) : HTTP::Client::Response
      exec("PATCH", path, headers, body)
    end

    # Open a WebTransport session over HTTP/3 using RFC 9220 Extended CONNECT (draft-ietf-webtrans-http3).
    def connect_webtransport(path : String, headers : HTTP::Headers? = nil) : WebTransportSession
      connection = ensure_connection!
      stream = connection.create_request_stream

      req_headers = HTTP::Headers.new
      req_headers[":method"] = "CONNECT"
      req_headers[":protocol"] = "webtransport"
      req_headers[":scheme"] = @tls ? "https" : "http"
      req_headers[":authority"] = @port == 443 ? @host : "#{@host}:#{@port}"
      req_headers[":path"] = path

      if headers
        headers.each do |name, values|
          lower = name.downcase
          values.each { |v| req_headers.add(lower, v) }
        end
      end

      stream.send_headers(req_headers, validate: false)
      resp_headers = stream.read_headers
      status = resp_headers[":status"]?.try(&.to_i?) || 0
      unless status >= 200 && status < 300
        stream.finish
        raise HTTP3::Exception.new(
          HTTP3::Error::REQUEST_REJECTED,
          "WebTransport CONNECT rejected with HTTP status #{status}"
        )
      end

      WebTransportSession.new(stream, path, resp_headers)
    end

    # Execute an HTTP/3 request and return a standard `HTTP::Client::Response`.
    def exec(method : String, path : String, headers : HTTP::Headers? = nil, body : String | Bytes | IO | Nil = nil) : HTTP::Client::Response
      connection = ensure_connection!
      stream = connection.create_request_stream

      begin
        request_headers = HTTP::Headers.new
        request_headers[":method"] = method.upcase
        request_headers[":scheme"] = @tls ? "https" : "http"
        request_headers[":authority"] = @port == 443 ? @host : "#{@host}:#{@port}"
        request_headers[":path"] = path

        if headers
          headers.each do |name, values|
            lower = name.downcase
            values.each { |value| request_headers.add(lower, value) }
          end
        end

        body_bytes = case body
                     when String then body.to_slice
                     when Bytes  then body
                     when IO     then body.gets_to_end.to_slice
                     else             Bytes.empty
                     end

        request_headers["content-length"] = body_bytes.size.to_s unless body_bytes.empty?

        stream.send_headers(request_headers)
        stream.send_data(body_bytes) unless body_bytes.empty?
        stream.finish

        read_response(stream)
      rescue ex : HTTP3::Exception
        raise ex
      rescue ex
        raise HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "Request failed: #{ex.message}")
      end
    end

    private def read_response(stream : Stream) : HTTP::Client::Response
      response_headers = stream.read_headers

      status_str = response_headers[":status"]?
      unless status_str
        raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "Missing :status pseudo-header")
      end
      status_code = status_str.to_i
      response_headers.delete(":status")

      body_io = IO::Memory.new
      begin
        loop do
          data = stream.read_data
          break if data.nil?
          body_io.write(data) unless data.empty?
        end
      rescue IO::EOFError
      end

      if trailers = stream.read_trailers
        trailers.each do |name, values|
          values.each { |value| response_headers.add(name, value) }
        end
      end

      HTTP::Client::Response.new(
        status_code: status_code,
        body: body_io.to_s,
        headers: response_headers,
        version: "HTTP/3.0"
      )
    rescue ex : HTTP3::Exception
      raise ex
    rescue ex
      raise HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "Error reading response: #{ex.message}")
    end

    private def ensure_connection! : Connection
      if conn = @connection
        return conn
      end

      begin
        ssl_ctx = @ssl_context || begin
          ctx = OpenSSL::SSL::Context::Client.new
          ctx.verify_mode = @verify_mode
          ctx
        end
        ssl_ctx.alpn_protocols = ["h3"]

        endpoint = QUIC::Endpoint.new(host: "0.0.0.0", port: 0)
        endpoint.start

        config = QUIC::Config.new(
          role: QUIC::Session::Role::Client,
          datagram_enabled: true,
          max_datagram_frame_size: 1200_u64
        )

        remote = Socket::IPAddress.new(@host, @port)
        quic_session = QUIC::Session.new(
          endpoint: endpoint,
          remote_address: remote,
          config: config,
          ssl_context: ssl_ctx,
          timeout: @timeout,
          auto_start_transport: true
        )

        client_settings = SettingsFrame::Settings.new
        client_settings.qpack_max_table_capacity = 4096_u64
        client_settings.max_field_section_size = 16384_u64
        client_settings.qpack_blocked_streams = 100_u64
        client_settings.enable_connect_protocol = true
        client_settings.h3_datagram = true
        client_settings.enable_webtransport = true
        client_settings.webtransport_max_sessions = 10_u64

        conn = Connection.new(quic_session, Connection::Role::Client, settings: client_settings)
        @endpoint = endpoint
        @quic_session = quic_session
        @connection = conn

        quic_session.on_datagram = ->(data : Bytes) {
          conn.handle_datagram(data)
          nil
        }
        quic_session.handler = QUIC::SessionHandler.new(->(quic_ctx : QUIC::Context) {
          conn.handle_stream(quic_ctx.stream)
          nil
        })
        quic_session.wait_for_handshake
        conn.start_streams!
        conn
      rescue ex
        @quic_session.try(&.close)
        @endpoint.try(&.close)
        @quic_session = nil
        @endpoint = nil
        @connection = nil
        raise HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "Failed to establish connection: #{ex.message}")
      end
    end

    def close : Nil
      @connection.try(&.close)
      @quic_session.try(&.close)
      @endpoint.try(&.close)
      @connection = nil
      @quic_session = nil
      @endpoint = nil
    end
  end
end
