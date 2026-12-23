require "../src/http3/server"

# Example HTTP/3 server
#
# This demonstrates how to create a server that supports:
# - HTTP/1.1 on TCP
# - HTTP/2 on TCP (if http2 shard is also required)
# - HTTP/3 on UDP
#
# All three protocols can coexist on the same port number,
# with TCP and UDP being separate transports.

server = HTTP::Server.new do |context|
  context.response.content_type = "text/plain"

  # Show which protocol version is being used
  version = context.request.version
  context.response.print "Hello from HTTP/#{version}!\n"
  context.response.print "\n"
  context.response.print "Request headers:\n"

  context.request.headers.each do |key, values|
    values.each do |value|
      context.response.print "  #{key}: #{value}\n"
    end
  end
end

# Bind TCP for HTTP/1.1 (and HTTP/2 if http2 shard is loaded)
tcp_address = server.bind_tcp("0.0.0.0", 8080)
puts "TCP bound to #{tcp_address}"

# Bind UDP for HTTP/3
quic_address = server.bind_quic("0.0.0.0", 8080)
puts "UDP/QUIC bound to #{quic_address}"

puts ""
puts "Server listening on port 8080"
puts "  HTTP/1.1: http://localhost:8080"
puts "  HTTP/3:   Available via Alt-Svc header"
puts ""
puts "Alt-Svc header will advertise: #{HTTP::Server::Response.http3_alt_svc}"
puts ""
puts "Press Ctrl+C to stop"

server.listen
