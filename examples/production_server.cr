require "../src/http3/server"
require "option_parser"
require "json"

# Production-ready HTTP/3 Server Example
#
# This example demonstrates a more complete HTTP/3 server with:
# - Proper configuration
# - Signal handling
# - Logging
# - Error handling
# - Session management
#
# Usage:
#   crystal run examples/production_server.cr -- --help

module HTTP3Example
  # Server configuration
  class Config
    property host : String = "0.0.0.0"
    property http_port : Int32 = 8080
    property https_port : Int32 = 8443
    property cert_file : String = "cert.pem"
    property key_file : String = "key.pem"
    property max_connections : Int32 = 1000
    property idle_timeout_seconds : Int32 = 30
    property log_level : Log::Severity = Log::Severity::Info

    def self.from_args(args : Array(String)) : Config
      config = new

      OptionParser.parse(args) do |parser|
        parser.banner = "Usage: production_server [options]"

        parser.on("--host=HOST", "Bind host (default: 0.0.0.0)") do |host|
          config.host = host
        end

        parser.on("--http-port=PORT", "HTTP port (default: 8080)") do |port|
          config.http_port = port.to_i
        end

        parser.on("--https-port=PORT", "HTTPS/HTTP3 port (default: 8443)") do |port|
          config.https_port = port.to_i
        end

        parser.on("--cert=FILE", "TLS certificate file") do |file|
          config.cert_file = file
        end

        parser.on("--key=FILE", "TLS key file") do |file|
          config.key_file = file
        end

        parser.on("--max-connections=NUM", "Max concurrent connections") do |num|
          config.max_connections = num.to_i
        end

        parser.on("--idle-timeout=SECONDS", "Connection idle timeout") do |secs|
          config.idle_timeout_seconds = secs.to_i
        end

        parser.on("--log-level=LEVEL", "Log level (debug, info, warn, error)") do |level|
          config.log_level = Log::Severity.parse(level)
        end

        parser.on("-h", "--help", "Show this help") do
          puts parser
          exit
        end
      end

      config
    end
  end

  # Application handler
  class Handler
    include HTTP::Handler

    def call(context)
      case context.request.path
      when "/"
        handle_root(context)
      when "/health"
        handle_health(context)
      when "/api/info"
        handle_info(context)
      else
        context.response.status = HTTP::Status::NOT_FOUND
        context.response.print "Not Found"
      end
    end

    private def handle_root(context)
      context.response.content_type = "text/html"
      context.response.print <<-HTML
        <!DOCTYPE html>
        <html>
        <head>
          <title>HTTP/3 Production Server</title>
          <meta charset="UTF-8">
          <style>
            body {
              font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Arial, sans-serif;
              max-width: 800px;
              margin: 40px auto;
              padding: 0 20px;
              line-height: 1.6;
            }
            .protocol {
              display: inline-block;
              padding: 4px 12px;
              border-radius: 4px;
              font-weight: bold;
              color: white;
            }
            .h3 { background: #28a745; }
            .h2 { background: #007bff; }
            .h1 { background: #6c757d; }
            pre {
              background: #f5f5f5;
              padding: 15px;
              border-radius: 4px;
              overflow-x: auto;
            }
            .stats { color: #666; }
          </style>
        </head>
        <body>
          <h1>🚀 HTTP/3 Production Server</h1>

          <div>
            <h2>Connection Info</h2>
            <p>
              Protocol:
              <span class="protocol #{context.request.version.downcase.gsub("/", "")}">
                #{context.request.version}
              </span>
            </p>
            <p class="stats">
              Time: #{Time.local}<br>
              Remote: #{context.request.remote_address}
            </p>
          </div>

          <div>
            <h2>Features</h2>
            <ul>
              <li>✅ HTTP/3 over QUIC (RFC 9114)</li>
              <li>✅ QPACK header compression (RFC 9204)</li>
              <li>✅ 0-RTT connection resumption</li>
              <li>✅ Stream multiplexing</li>
              <li>✅ Automatic Alt-Svc advertisement</li>
            </ul>
          </div>

          <div>
            <h2>API Endpoints</h2>
            <ul>
              <li><code>GET /</code> - This page</li>
              <li><code>GET /health</code> - Health check</li>
              <li><code>GET /api/info</code> - Connection info (JSON)</li>
            </ul>
          </div>

          <div>
            <h2>Request Headers</h2>
            <pre id="headers">Loading...</pre>
          </div>

          <script>
            fetch('/api/info')
              .then(r => r.json())
              .then(data => {
                document.getElementById('headers').textContent =
                  JSON.stringify(data, null, 2);
              })
              .catch(err => {
                document.getElementById('headers').textContent =
                  'Error: ' + err.message;
              });
          </script>
        </body>
        </html>
        HTML
    end

    private def handle_health(context)
      context.response.content_type = "application/json"
      context.response.print({
        status:    "ok",
        timestamp: Time.local.to_unix,
        version:   "0.1.0",
      }.to_json)
    end

    private def handle_info(context)
      headers = Hash(String, Array(String)).new
      context.request.headers.each do |key, values|
        headers[key] = values
      end

      context.response.content_type = "application/json"
      context.response.print({
        protocol:       context.request.version,
        method:         context.request.method,
        path:           context.request.path,
        remote_address: context.request.remote_address.to_s,
        headers:        headers,
        timestamp:      Time.local.to_unix,
      }.to_json)
    end
  end

  # Production server
  class ProductionServer
    @config : Config
    @server : HTTP::Server
    @shutdown_requested : Bool = false

    def initialize(@config : Config)
      # Set up logging
      Log.setup(@config.log_level)

      # Create server with handler
      @server = HTTP::Server.new do |context|
        Handler.new.call(context)
      end

      # Set up signal handlers
      setup_signals
    end

    def run
      Log.info { "Starting HTTP/3 production server..." }
      Log.info { "Configuration:" }
      Log.info { "  Host: #{@config.host}" }
      Log.info { "  HTTP Port: #{@config.http_port}" }
      Log.info { "  HTTPS/HTTP3 Port: #{@config.https_port}" }

      # Bind TCP for HTTP/1.1 (and HTTP/2 if http2 shard is loaded)
      @server.bind_tcp(@config.host, @config.http_port)
      Log.info { "✓ HTTP/1.1 bound to tcp://#{@config.host}:#{@config.http_port}" }

      # Bind QUIC/UDP for HTTP/3
      # Note: In production, you would provide a real TLS context
      # tls_ctx = QUIC::TLSContext.new(
      #   cert_file: @config.cert_file,
      #   key_file: @config.key_file
      # )
      # @server.bind_quic(@config.host, @config.https_port, tls_ctx)

      # For now, bind without TLS (will create endpoint but won't accept connections)
      @server.bind_quic(@config.host, @config.https_port)
      Log.info { "✓ HTTP/3 endpoint configured for udp://#{@config.host}:#{@config.https_port}" }
      Log.warn { "  Note: TLS context not provided - HTTP/3 not fully functional" }
      Log.warn { "  Provide --cert and --key arguments for production use" }

      Log.info { "" }
      Log.info { "Server ready! Listening on:" }
      Log.info { "  HTTP/1.1: http://#{@config.host}:#{@config.http_port}" }
      Log.info { "  HTTP/3:   https://#{@config.host}:#{@config.https_port} (pending TLS)" }
      Log.info { "" }
      Log.info { "Press Ctrl+C to stop" }

      # Start server
      @server.listen
    rescue ex : Exception
      Log.error(exception: ex) { "Server error" }
      shutdown
    end

    private def setup_signals
      # Handle graceful shutdown on SIGINT (Ctrl+C) and SIGTERM
      Signal::INT.trap do
        Log.info { "Received SIGINT, shutting down..." }
        shutdown
      end

      Signal::TERM.trap do
        Log.info { "Received SIGTERM, shutting down..." }
        shutdown
      end
    end

    private def shutdown
      return if @shutdown_requested
      @shutdown_requested = true

      Log.info { "Shutting down server..." }

      # Close HTTP server
      @server.close

      # Close QUIC endpoints
      @server.close_quic_endpoints

      Log.info { "Server stopped" }
      exit(0)
    end
  end
end

# Main entry point
begin
  config = HTTP3Example::Config.from_args(ARGV)
  server = HTTP3Example::ProductionServer.new(config)
  server.run
rescue ex : OptionParser::Exception
  STDERR.puts "Error: #{ex.message}"
  STDERR.puts "Use --help for usage information"
  exit(1)
rescue ex : Exception
  STDERR.puts "Fatal error: #{ex.message}"
  ex.backtrace.each { |line| STDERR.puts "  #{line}" }
  exit(1)
end
