# A server for the tests against other implementations:
#
#     server HOST PORT CERTIFICATE KEY
#
# Serves what tools/support/service.cr describes over HTTP/3, and also over HTTPS at
# the same port of TCP, until its input ends or it is killed.
require "./support/service"

abort "usage: server HOST PORT CERTIFICATE KEY" unless ARGV.size == 4
host, port, certificate, key = ARGV
port = port.to_i
Log.setup(:warn)

tcp, udp = {1, 2}.map do
  context = OpenSSL::SSL::Context::Server.new
  context.certificate_chain = certificate
  context.private_key = key
  context
end
handler = HTTP::Server.build_middleware([HTTP3::AltSvcHandler.new(port), HTTP::CompressHandler.new, Service.new] of HTTP::Handler)

config = HTTP3::Config.new
config.early_data = true
http3 = HTTP3::Server.new(udp, handler, config: config, extensions: {Service::Echo.new})
http3.bind(host, port)
server = HTTP::Server.new(handler)
server.bind_tls(host, port, tcp)
server.bind(http3.listener)

Process.on_terminate do
  # Peers of these tests do not always say goodbye.
  http3.close(1.second)
  server.close
end
STDOUT.sync = true
puts "READY"
server.listen
puts "CLOSED"
