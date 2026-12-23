require "./http3/core_ext/http_headers"
require "./http3/varint"
require "./http3/error"
require "./http3/frame"
require "./http3/settings"
require "./http3/priority"
require "./http3/datagram"
require "./http3/capsule"
require "./http3/stream_protocol"
require "./http3/header_validator"
require "./http3/stream"
require "./http3/scheduler"
require "./http3/server_push"
require "./http3/extended_connect"
require "./http3/connection"
require "./http3/client"

# HTTP/3 (RFC 9114) implementation for Crystal over QUIC (RFC 9000).
#
# Provides both an HTTP/3 client (`HTTP3::Client`), an HTTP/3 server
# (`HTTP3::Server`), and extensions to Crystal's standard `HTTP::Server`
# (via `require "http3/server"`) for seamless dual-stack HTTP/1.1, HTTP/2,
# and HTTP/3 support.
#
# ## Server Usage
#
# Require `"http3/server"` to add `HTTP::Server#bind_quic` to any standard
# `HTTP::Server`:
#
# ```
# require "http3/server"
#
# server = HTTP::Server.new do |context|
#   context.response.content_type = "text/plain"
#   context.response.print "Hello from HTTP/#{context.request.version}!"
# end
#
# # Bind TCP for HTTP/1.1 and HTTP/2
# server.bind_tcp("0.0.0.0", 8080)
#
# # Bind UDP for HTTP/3
# server.bind_quic("0.0.0.0", 8080)
#
# server.listen
# ```
#
# ## Client Usage
#
# ```
# require "http3"
#
# HTTP3::Client.new("example.com", 443) do |client|
#   response = client.get("/")
#   puts response.body
# end
# ```
#
# ## Protocol Details
#
# HTTP/3 runs over QUIC (RFC 9000) instead of TCP, using UDP.
# Key features include:
# - 0-RTT connection establishment
# - Stream multiplexing without head-of-line blocking
# - Built-in encryption (TLS 1.3)
# - QPACK header compression (RFC 9204)
# - HTTP/3 Datagrams (RFC 9297), Extended CONNECT (RFC 9220), and WebTransport
#
# Clients discover HTTP/3 availability via the `Alt-Svc` header in HTTP/1.1
# and HTTP/2 responses.
module HTTP3
  # The current version of the `http3` shard.
  #
  # ```
  # HTTP3::VERSION # => "1.0.0"
  # ```
  VERSION = "1.0.0"
end
