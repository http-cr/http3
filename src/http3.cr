require "http"
require "log"
require "qpack"
require "quic"
require "wait_group"

# HTTP/3 (RFC 9114) for Crystal.
#
# `HTTP3::Server` runs the same handlers as `HTTP::Server`, and `HTTP3::Client`
# is an `HTTP::Client`:
#
# ```
# server = HTTP3::Server.new(OpenSSL::SSL::Context::Server.new) do |context|
#   context.response.print "Hello #{context.request.path}"
# end
# server.bind("localhost", 443)
# server.listen
# ```
#
# ```
# HTTP3::Client.new("localhost", 4433) do |client|
#   client.get("/").body
# end
# ```
#
# `HTTP3::Extension` is for protocols on top of HTTP/3, like WebTransport.
module HTTP3
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.find(&.starts_with?("version:")).split(":")[1].strip }}

  # The name of the protocol in TLS (ALPN).
  ALPN = "h3"

  Log = ::Log.for("http3")
end

require "./http3/error_code"
require "./http3/errors/*"
require "./http3/varint"
require "./http3/capsule"
require "./http3/priority"
require "./http3/settings"
require "./http3/config"
require "./http3/wire/*"
require "./http3/never_indexed"
require "./http3/request_head"
require "./http3/response_head"
require "./http3/extension"
require "./http3/connection"
require "./http3/body"
require "./http3/tunnel"
require "./http3/connect_request"
require "./http3/alt_svc_handler"
require "./http3/server"
require "./http3/client"
