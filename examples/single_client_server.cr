require "../src/http3"
require "quic"

# Single-Client HTTP/3 Server Example
#
# This example demonstrates HTTP/3 protocol working with a single QUIC session.
# It shows the complete flow: QUIC session → HTTP/3 connection → request handling.
#
# NOTE: This is for demonstration/testing only. A production server needs
# multi-client session management (see docs/SESSION_MANAGEMENT.md).
#
# Usage:
#   1. Generate test certificates (see below)
#   2. Run: crystal run examples/single_client_server.cr
#   3. Connect with HTTP/3-enabled curl or browser
#
# Certificate Generation:
#   openssl req -x509 -newkey rsa:2048 \
#     -keyout server.key -out server.crt \
#     -days 365 -nodes \
#     -subj "/CN=localhost"

Log.setup(:debug)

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
  exit 1
end

# Create TLS context
tls_ctx = OpenSSL::SSL::Context::Server.new
tls_ctx.certificate_chain = cert_file
tls_ctx.private_key = key_file
tls_ctx.alpn_protocols = ["h3"]

# Create QUIC endpoint
endpoint = QUIC::Endpoint.new(host: "0.0.0.0", port: 4433)
endpoint.start

puts "HTTP/3 server listening on UDP port 4433"
puts "Waiting for client connection..."
puts ""
puts "Test with:"
puts "  curl --http3 https://localhost:4433 --insecure"
puts ""
puts "Press Ctrl+C to stop"

# HTTP request handler
handler = ->(context : HTTP::Server::Context) do
  puts "Received request: #{context.request.method} #{context.request.path}"

  context.response.content_type = "text/plain"
  context.response.print "Hello from HTTP/3!\n"
  context.response.print "Protocol: #{context.request.version}\n"
  context.response.print "Method: #{context.request.method}\n"
  context.response.print "Path: #{context.request.path}\n"
end

# Main event loop
session : QUIC::Session? = nil
http3_conn : HTTP3::Connection? = nil
transport_loop : QUIC::TransportLoop? = nil

# Handle Ctrl+C gracefully
Process.on_terminate do
  puts "\nShutting down..."
  if conn = http3_conn
    conn.close
  end
  if sess = session
    sess.close
  end
  endpoint.close
  exit 0
end

loop do
  # Receive datagram
  datagram = endpoint.receive_datagram
  next unless datagram

  # First datagram from a client - create session
  if session.nil?
    puts "New client connection from #{datagram.remote}"

    # Create QUIC configuration
    config = QUIC::Config.new(role: QUIC::Session::Role::Server)

    # Create QUIC session
    sess = QUIC::Session.new(
      endpoint: endpoint,
      remote_address: datagram.remote,
      config: config,
      ssl_context: tls_ctx,
      auto_start_transport: false
    )

    # Create HTTP/3 connection
    conn = HTTP3::Connection.new(
      sess,
      HTTP3::Connection::Role::Server,
      handler: handler
    )

    # Create transport loop
    loop = QUIC::TransportLoop.new(endpoint, sess)

    session = sess
    http3_conn = conn
    transport_loop = loop

    puts "HTTP/3 connection established"
  end

  # Process datagram in existing session
  if sess = session
    sess.receive_datagram(datagram.payload, datagram.remote)

    # Tick transport loop to process any pending work
    if loop = transport_loop
      now = QUIC.now_ns
      loop.tick(now)
    end
  end

  # Handle streams (simplified - in real server this would be event-driven)
  if sess = session
    sess.streams.each do |_stream_id, _stream|
      # Note: Stream processing happens via callbacks in the real implementation
      # This is a simplified demonstration
    end
  end
end
