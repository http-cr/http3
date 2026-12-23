# HTTP/3 Server Support
#
# This module adds HTTP/3 support to Crystal's HTTP::Server.
# Simply require this file to enable HTTP/3 capabilities.
#
# Example:
#   require "http3/server"
#
#   server = HTTP::Server.new do |context|
#     context.response.content_type = "text/plain"
#     context.response.print "Hello from HTTP/#{context.request.version}!"
#   end
#
#   # Bind TCP for HTTP/1.1 and HTTP/2
#   server.bind_tcp("0.0.0.0", 8080)
#
#   # Bind UDP for HTTP/3
#   server.bind_quic("0.0.0.0", 8080)
#
#   puts "Listening on http://localhost:8080 (HTTP/1.1, HTTP/2, HTTP/3)"
#   server.listen

require "../http3"
require "./connection"
require "./stream"
require "./core_ext/http_server"
require "./core_ext/http_server_response"
