require "http/server"
require "quic"
require "../connection"
require "../multi_session_server"

# HTTP::Server extension for HTTP/3 support
#
# This adds the ability for HTTP::Server to bind to UDP and serve HTTP/3
# alongside HTTP/1.1 and HTTP/2 on TCP.
#
# ## Example
#
# ```
# require "http3/server"
#
# ssl_ctx = OpenSSL::SSL::Context::Server.new
# ssl_ctx.certificate_chain = "cert.pem"
# ssl_ctx.private_key = "key.pem"
#
# server = HTTP::Server.new { |context| context.response.print "Hello!" }
#
# # Bind TCP for HTTP/1.1 and HTTP/2
# server.bind_tcp("0.0.0.0", 8080)
#
# # Bind UDP for HTTP/3 with TLS
# server.bind_quic("0.0.0.0", 8443, ssl_ctx)
#
# server.listen
# ```

class HTTP::Server
  # Storage for HTTP/3 multi-session servers
  @http3_servers : Array(HTTP3::MultiSessionServer)?
  @http3_fibers : Array(Fiber)?

  # Bind a QUIC/UDP endpoint for HTTP/3
  #
  # This enables HTTP/3 support on the specified host and port.
  # The server will advertise HTTP/3 availability via Alt-Svc header
  # on HTTP/1.1 and HTTP/2 responses.
  #
  # ## Example with TLS
  #
  # ```
  # require "http3/server"
  #
  # # Create TLS context for server
  # ssl_ctx = OpenSSL::SSL::Context::Server.new
  # ssl_ctx.certificate_chain = "server.crt"
  # ssl_ctx.private_key = "server.key"
  #
  # server = HTTP::Server.new { |ctx| ctx.response.print "Hello" }
  # server.bind_quic("0.0.0.0", 443, ssl_ctx)
  # server.listen
  # ```
  # Bind a QUIC endpoint - for testing only (requires explicit handler)
  def bind_quic(host : String, port : Int32, tls_context : OpenSSL::SSL::Context::Server?, handler : HTTP::Handler::HandlerProc) : Socket::IPAddress
    bind_quic_impl(host, port, tls_context, handler)
  end

  # Bind a QUIC endpoint - tries to extract handler from server (may not work in all cases)
  def bind_quic(host : String, port : Int32, tls_context : OpenSSL::SSL::Context::Server? = nil) : Socket::IPAddress
    # Try to extract the handler from @processor
    # This is a workaround since @handler is private in RequestProcessor
    # We'll use Crystal's reflection capabilities
    proc = @processor.as(HTTP::Server::RequestProcessor)

    # Access the private @handler field using instance_variable_get
    handler = proc.@handler

    bind_quic_impl(host, port, tls_context, handler)
  end

  private def bind_quic_impl(host : String, port : Int32, tls_context : OpenSSL::SSL::Context::Server?, handler : HTTP::Handler | HTTP::Handler::HandlerProc) : Socket::IPAddress
    # Warn if TLS context is not provided (required for production)
    unless tls_context
      Log.warn { "HTTP/3 endpoint created without TLS context - this is only for testing" }
      Log.warn { "Production deployments MUST provide TLS context with cert and key" }
    end

    # Set Alt-Svc header for HTTP/1.1 and HTTP/2 responses
    HTTP::Server::Response.http3_alt_svc = "h3=\":#{port}\""

    # Convert Handler to HandlerProc if needed
    handler_proc = case handler
                   when HTTP::Handler::HandlerProc
                     handler
                   when HTTP::Handler
                     ->(context : HTTP::Server::Context) { handler.call(context) }
                   else
                     raise "Invalid handler type"
                   end

    # Create HTTP/3 multi-session server
    http3_server = HTTP3::MultiSessionServer.new(
      host: host,
      port: port,
      ssl_context: tls_context,
      handler: handler_proc
    )

    # Initialize servers array if needed
    (@http3_servers ||= [] of HTTP3::MultiSessionServer) << http3_server

    Log.info { "HTTP/3 endpoint bound to #{host}:#{port}" }

    Socket::IPAddress.new(host, port)
  end

  # Start HTTP/3 servers in background fibers
  #
  # Called when listen() is invoked to start processing HTTP/3 traffic
  # alongside HTTP/1.1 and HTTP/2.
  private def start_http3_servers
    servers = @http3_servers
    return unless servers

    fibers = (@http3_fibers ||= [] of Fiber)

    servers.each do |http3_server|
      # Spawn fiber for each HTTP/3 server endpoint
      fiber = spawn(name: "HTTP/3 Server #{http3_server.@endpoint.bound_address}") do
        begin
          http3_server.listen
        rescue ex
          Log.error(exception: ex) { "HTTP/3 server error" }
        end
      end

      fibers << fiber
    end

    Log.info { "Started #{servers.size} HTTP/3 server(s)" }
  end

  # Stop all HTTP/3 servers gracefully
  #
  # Sends GOAWAY frames and waits for drain period before closing
  private def stop_http3_servers(drain_timeout : Time::Span = 5.seconds)
    servers = @http3_servers
    return unless servers

    Log.info { "Stopping HTTP/3 servers..." }

    servers.each do |http3_server|
      http3_server.stop
    end

    # Give servers time to drain
    sleep drain_timeout

    Log.info { "HTTP/3 servers stopped" }
  end

  # Close all QUIC endpoints immediately
  #
  # Called when the server shuts down to clean up QUIC resources
  def close_quic_endpoints
    stop_http3_servers

    @http3_servers = nil
    @http3_fibers = nil
  end

  # Override listen to start HTTP/3 servers
  #
  # Starts HTTP/3 servers in background, then proceeds with normal TCP listen
  def listen : Nil
    # Start HTTP/3 servers if any are bound
    start_http3_servers

    # Call original listen implementation
    previous_def
  end

  # Override close to clean up HTTP/3 resources
  def close : Nil
    close_quic_endpoints
    previous_def
  end
end
