require "../src/http3/server"

# Simple HTTP/3 server with TLS
#
# This example demonstrates a minimal HTTP/3 server with TLS support.
#
# Prerequisites:
#   1. Generate test certificates:
#      openssl req -x509 -newkey rsa:2048 \
#        -keyout server.key -out server.crt \
#        -days 365 -nodes \
#        -subj "/CN=localhost"
#
# Usage:
#   crystal run examples/tls_server.cr
#
# Test:
#   Open https://localhost:8443 in a browser
#   (Accept the self-signed certificate warning)

# Set up logging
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

# Create TLS context for QUIC
tls_ctx = OpenSSL::SSL::Context::Server.new
tls_ctx.certificate_chain = cert_file
tls_ctx.private_key = key_file

# Set ALPN protocol to "h3" for HTTP/3
tls_ctx.alpn_protocols = ["h3"]

# Create HTTP server
server = HTTP::Server.new do |context|
  context.response.content_type = "text/html"
  context.response.print <<-HTML
    <!DOCTYPE html>
    <html>
    <head>
      <title>HTTP/3 Server</title>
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
          background: #28a745;
        }
        pre {
          background: #f5f5f5;
          padding: 15px;
          border-radius: 4px;
          overflow-x: auto;
        }
      </style>
    </head>
    <body>
      <h1>🚀 HTTP/3 Server Running!</h1>

      <p>
        Protocol: <span class="protocol">#{context.request.version}</span>
      </p>

      <p>
        Time: #{Time.local}<br>
        Remote: #{context.request.remote_address}
      </p>

      <h2>Request Headers</h2>
      <pre>#{context.request.headers.map { |k, v| "#{k}: #{v.join(", ")}" }.join("\n")}</pre>

      <h2>Features</h2>
      <ul>
        <li>✅ HTTP/3 over QUIC (RFC 9114)</li>
        <li>✅ TLS 1.3</li>
        <li>✅ QPACK header compression (RFC 9204)</li>
        <li>✅ Stream multiplexing</li>
        <li>✅ 0-RTT connection resumption</li>
      </ul>
    </body>
    </html>
    HTML
end

# Bind TCP for initial HTTP/1.1 connection (advertises HTTP/3 via Alt-Svc)
server.bind_tcp("0.0.0.0", 8080)
puts "✓ HTTP/1.1 bound to http://0.0.0.0:8080"

# Bind QUIC/UDP for HTTP/3 with TLS
server.bind_quic("0.0.0.0", 8443, tls_ctx)
puts "✓ HTTP/3 bound to https://0.0.0.0:8443"

puts ""
puts "Server ready!"
puts "  1. Visit http://localhost:8080 (HTTP/1.1 + Alt-Svc header)"
puts "  2. Browser will automatically upgrade to HTTP/3 on port 8443"
puts "  3. Or directly visit https://localhost:8443"
puts ""
puts "Press Ctrl+C to stop"

# Start server
server.listen
