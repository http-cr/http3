require "../src/http3/server"
require "json"

# Multi-Client HTTP/3 Server Example
#
# This server handles multiple concurrent HTTP/3 clients properly.
# It routes datagrams based on QUIC connection IDs to the correct session.
#
# Usage:
#   1. Generate certificates: bash examples/generate_certs.sh
#   2. Run: crystal run examples/multi_client_server.cr
#   3. Test with multiple clients simultaneously
#
# Test with curl:
#   curl --http3 https://localhost:4433 --insecure
#   curl --http3 https://localhost:4433/api/info --insecure
#
# Or with browsers (Chrome, Firefox, Safari)

Log.setup(:info)

# Check for certificate files
cert_file = "server.crt"
key_file = "server.key"

unless File.exists?(cert_file) && File.exists?(key_file)
  STDERR.puts "Error: Certificate files not found!"
  STDERR.puts ""
  STDERR.puts "Please generate test certificates:"
  STDERR.puts "  openssl req -x509 -newkey rsa:2048 \\"
  STDERR.puts "    -keyout server.key -out server.crt \\"
  STDERR.puts "    -days 365 -nodes \\"
  STDERR.puts "    -subj \"/CN=localhost\""
  STDERR.puts ""
  exit 1
end

# Create TLS context
tls_ctx = OpenSSL::SSL::Context::Server.new
tls_ctx.certificate_chain = cert_file
tls_ctx.private_key = key_file
tls_ctx.alpn_protocols = ["h3"]

# HTTP request handler
handler = ->(context : HTTP::Server::Context) do
  case context.request.path
  when "/"
    context.response.content_type = "text/html"
    context.response.print <<-HTML
      <!DOCTYPE html>
      <html>
      <head>
        <title>HTTP/3 Multi-Client Server</title>
        <style>
          body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Arial, sans-serif;
            max-width: 800px;
            margin: 40px auto;
            padding: 0 20px;
          }
          .protocol {
            display: inline-block;
            padding: 4px 12px;
            border-radius: 4px;
            font-weight: bold;
            color: white;
            background: #28a745;
          }
          pre {
            background: #f5f5f5;
            padding: 15px;
            border-radius: 4px;
          }
        </style>
      </head>
      <body>
        <h1>🚀 HTTP/3 Multi-Client Server</h1>

        <p>Protocol: <span class="protocol">#{context.request.version}</span></p>
        <p>Time: #{Time.local}</p>
        <p>Remote: #{context.request.remote_address}</p>

        <h2>Endpoints</h2>
        <ul>
          <li><a href="/">/ (this page)</a></li>
          <li><a href="/api/info">/api/info (JSON)</a></li>
          <li><a href="/test">/test (plain text)</a></li>
        </ul>

        <h2>Features</h2>
        <ul>
          <li>✅ Multiple concurrent clients</li>
          <li>✅ Connection ID routing</li>
          <li>✅ HTTP/3 over QUIC (RFC 9114)</li>
          <li>✅ QPACK header compression</li>
          <li>✅ Stream multiplexing</li>
        </ul>
      </body>
      </html>
      HTML
  when "/api/info"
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
  when "/test"
    context.response.content_type = "text/plain"
    context.response.print "Hello from HTTP/#{context.request.version}!\n"
    context.response.print "This server supports multiple concurrent clients.\n"
    context.response.print "Time: #{Time.local}\n"
  else
    context.response.status = HTTP::Status::NOT_FOUND
    context.response.print "Not Found"
  end
end

# Create multi-session server
server = HTTP3::MultiSessionServer.new(
  host: "0.0.0.0",
  port: 4433,
  ssl_context: tls_ctx,
  handler: handler
)

# Handle Ctrl+C gracefully
Process.on_terminate do
  puts "\nShutting down..."
  server.stop
  exit 0
end

puts ""
puts "HTTP/3 Multi-Client Server"
puts "==========================="
puts ""
puts "Server ready at: https://localhost:4433"
puts ""
puts "Test with curl:"
puts "  curl --http3 https://localhost:4433 --insecure"
puts "  curl --http3 https://localhost:4433/api/info --insecure"
puts ""
puts "Or open https://localhost:4433 in your browser"
puts "(Accept the self-signed certificate warning)"
puts ""

# Start server
server.listen
