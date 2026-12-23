#!/usr/bin/env crystal

# h3spec Test Server
#
# A minimal HTTP/3 server designed for h3spec conformance testing.
# This server implements all required HTTP/3 features and proper error handling.

require "../src/http3/server"
require "log"

# Configure logging level based on environment variable
log_level_str = ENV.fetch("LOG_LEVEL", "INFO").upcase
log_level = Log::Severity.parse(log_level_str)
Log.setup(log_level)

# Server configuration
HOST = ENV.fetch("H3SPEC_HOST", "127.0.0.1")
PORT = ENV.fetch("H3SPEC_PORT", "4433").to_i
CERT = ENV.fetch("H3SPEC_CERT", "localhost.crt")
KEY  = ENV.fetch("H3SPEC_KEY", "localhost.key")

# Create TLS context for HTTP/3
puts "Loading TLS certificate: #{CERT}"
puts "Loading TLS key: #{KEY}"

begin
  tls_ctx = OpenSSL::SSL::Context::Server.new
  tls_ctx.certificate_chain = CERT
  tls_ctx.private_key = KEY

  # Set ALPN protocols for HTTP/3
  tls_ctx.alpn_protocols = ["h3"]
rescue ex
  STDERR.puts "Error: Failed to load TLS credentials"
  STDERR.puts "  #{ex.message}"
  STDERR.puts ""
  STDERR.puts "Please generate test certificates first:"
  STDERR.puts "  cd tools && ./generate_certs.sh"
  exit 1
end

def handle_h3spec_route(request : HTTP::Request, response : HTTP::Server::Response) : Nil
  case request.path
  when "/"
    render_root(request, response)
  when "/echo"
    render_echo(request, response)
  when "/large"
    response.status = HTTP::Status::OK
    response.content_type = "text/plain"
    response.print "x" * 100_000
  when "/headers"
    response.status = HTTP::Status::OK
    response.content_type = "text/plain"
    response.headers["X-Custom-Header"] = "test-value"
    response.headers["X-Multiple-Values"] = ["value1", "value2"]
    response.print "Headers test"
  when "/trailers"
    response.status = HTTP::Status::OK
    response.content_type = "text/plain"
    response.print "Response with trailers\n"
  when "/redirect"
    response.status = HTTP::Status::MOVED_PERMANENTLY
    response.headers["Location"] = "/"
    response.print "Redirecting..."
  else
    handle_h3spec_secondary_route(request, response)
  end
end

def handle_h3spec_secondary_route(request : HTTP::Request, response : HTTP::Server::Response) : Nil
  case request.path
  when "/404"
    response.status = HTTP::Status::NOT_FOUND
    response.content_type = "text/plain"
    response.print "Not Found"
  when "/500"
    response.status = HTTP::Status::INTERNAL_SERVER_ERROR
    response.content_type = "text/plain"
    response.print "Internal Server Error"
  when "/slow"
    sleep 500.milliseconds
    response.status = HTTP::Status::OK
    response.content_type = "text/plain"
    response.print "Slow response"
  when "/empty"
    response.status = HTTP::Status::NO_CONTENT
  when "/post"
    handle_post_route(request, response)
  when "/health"
    response.status = HTTP::Status::OK
    response.content_type = "application/json"
    response.print %({"status":"ok","protocol":"HTTP/3"})
  else
    response.status = HTTP::Status::NOT_FOUND
    response.content_type = "text/plain"
    response.print "Path not found: #{request.path}"
  end
end

def render_root(request : HTTP::Request, response : HTTP::Server::Response) : Nil
  response.status = HTTP::Status::OK
  response.content_type = "text/html"
  response.print <<-HTML
    <!DOCTYPE html>
    <html>
    <head><title>h3spec Test Server</title></head>
    <body>
      <h1>HTTP/3 Test Server</h1>
      <p>This server is running for h3spec conformance testing.</p>
      <p>Protocol: #{request.version}</p>
    </body>
    </html>
    HTML
end

def render_echo(request : HTTP::Request, response : HTTP::Server::Response) : Nil
  response.status = HTTP::Status::OK
  response.content_type = "text/plain"
  response.puts "Method: #{request.method}"
  response.puts "Path: #{request.path}"
  response.puts "Version: #{request.version}"
  response.puts "\nHeaders:"
  request.headers.each do |name, values|
    values.each do |value|
      response.puts "  #{name}: #{value}"
    end
  end

  body_content = request.body.try(&.gets_to_end) || ""
  unless body_content.empty?
    response.puts "\nBody:"
    response.puts body_content
  end
end

def handle_post_route(request : HTTP::Request, response : HTTP::Server::Response) : Nil
  if request.method == "POST"
    body = request.body.try(&.gets_to_end) || ""
    response.status = HTTP::Status::OK
    response.content_type = "text/plain"
    response.print "Received #{body.bytesize} bytes"
  else
    response.status = HTTP::Status::METHOD_NOT_ALLOWED
    response.headers["Allow"] = "POST"
    response.print "Method Not Allowed"
  end
end

# Create request handler with comprehensive request handling
handler = ->(context : HTTP::Server::Context) do
  request = context.request
  response = context.response

  # Log request for debugging
  puts "[#{Time.local}] #{request.method} #{request.path} HTTP/#{request.version}"
  handle_h3spec_route(request, response)
rescue ex
  # Handle any errors gracefully
  STDERR.puts "Error processing request: #{ex.message}"
  STDERR.puts ex.backtrace.join("\n") if ENV["DEBUG"]?

  # Try to send an error response
  begin
    context.response.status = HTTP::Status::INTERNAL_SERVER_ERROR
    context.response.content_type = "text/plain"
    context.response.print "Internal Server Error\n"
  rescue
    # If we can't even send an error response, just log it
    STDERR.puts "Failed to send error response"
  end
end

# Create HTTP/3 server
puts "Starting h3spec test server..."
puts "  Host: #{HOST}"
puts "  Port: #{PORT}"
puts ""
puts "h3spec will test against: #{HOST}:#{PORT}"
puts ""

begin
  server = HTTP3::MultiSessionServer.new(
    host: HOST,
    port: PORT,
    ssl_context: tls_ctx,
    handler: handler
  )
rescue ex
  STDERR.puts "Error: Failed to create server on #{HOST}:#{PORT}"
  STDERR.puts "  #{ex.message}"
  STDERR.puts ""
  STDERR.puts "Make sure:"
  STDERR.puts "  - Port #{PORT} is not in use"
  STDERR.puts "  - You have permission to bind to port #{PORT}"
  STDERR.puts "  - The QUIC library is properly installed"
  exit 1
end

# Handle shutdown signals
Signal::INT.trap do
  puts "\nShutting down server..."
  server.stop
  exit 0
end

Signal::TERM.trap do
  puts "\nShutting down server..."
  server.stop
  exit 0
end

puts "Server ready! Waiting for h3spec tests..."
puts "Press Ctrl+C to stop"
puts ""

# Start the server
begin
  server.listen
rescue ex
  STDERR.puts "Server error: #{ex.message}"
  STDERR.puts ex.backtrace.join("\n") if ENV["DEBUG"]?
  exit 1
end
