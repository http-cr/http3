# The client half of the interoperability test: makes all kinds of requests to
# *HOST*, which offers what tools/support/service.cr describes, and fails at the
# first that goes wrong.
#
#     interop_client HOST PORT CA_CERTIFICATE
require "wait_group"
require "./support/service"

abort "usage: interop_client HOST PORT CA_CERTIFICATE" unless ARGV.size == 3
host, port, authority = ARGV

class InteropClient
  @client : HTTP3::Client

  def initialize(host, port, authority)
    tls = OpenSSL::SSL::Context::Client.new
    tls.ca_certificates = authority
    config = HTTP3::Config.new
    config.early_data = true
    @client = HTTP3::Client.new(host, port, tls, config: config, extensions: {Service::Echo.new})
    @client.connect_timeout = @client.read_timeout = @client.write_timeout = 30.seconds
  end

  private def check(what : String, passed : Bool) : Nil
    abort "FAILED: #{what}" unless passed
    puts "ok: #{what}"
  end

  private def digest(size : Int64) : String
    Service.digest(Service::Content.new(size))
  end

  def run : Nil
    check "GET", @client.get("/bytes/5").body.bytesize == 5
    check "404", @client.get("/missing").status_code == 404
    head = @client.head("/bytes/1000", HTTP::Headers{"Accept-Encoding" => "identity"})
    check "HEAD", head.headers["content-length"] == "1000" && head.body.empty?
    check "POST", @client.post("/echo", body: "hello").body == "hello"
    size = 10_000_000_i64
    check "download of #{size} bytes", @client.get("/bytes/#{size}") { |response| Service.digest(response.body_io) } == digest(size)
    check "upload of #{size} bytes", @client.post("/digest", body: Service::Content.new(size)).body == digest(size)
    check "echo of 1000000 bytes", @client.post("/echo", body: Service::Content.new(1_000_000)) { |response| Service.digest(response.body_io) } == digest(1_000_000)
    check "300 requests with changing and repeated headers", (0...300).all? { |index| headers(index) }
    results = Array.new(100, false)
    WaitGroup.wait do |group|
      results.size.times { |index| group.spawn { results[index] = headers(index) && @client.get("/bytes/#{index * 100}").body.bytesize == index * 100 } }
    end
    check "100 requests at a time", results.all?
    tunnel
    early_data
  end

  # Connects again, with requests in the first packets.
  private def early_data : Nil
    @client.connection.session.wait_session_ticket(10.seconds)
    @client.close
    early = headers(1)
    check "early data", early && @client.connection.session.early_data_status.accepted?
    check "requests after that", headers(2) && @client.post("/echo", body: "hello").body == "hello"
  end

  private def headers(index) : Bool
    headers = HTTP::Headers{"X-Constant" => "constant" * 10, "X-Changing" => index.to_s, "X-Sometimes" => (index % 7).to_s * 30}
    response = @client.get("/headers", headers)
    headers.all? { |name, values| response.headers.get?(name) == values }
  end

  private def tunnel : Nil
    tunnel = @client.connection.connect("echo", authority: "localhost", path: "/")
    tunnel.wait_accepted
    tunnel << "hello"
    check "extended CONNECT", tunnel.read_string(5) == "hello"
    # They may get lost, though hardly all of them.
    10.times { tunnel.send_datagram("datagram".to_slice) }
    check "datagrams", tunnel.receive_datagram(10.seconds) == "datagram".to_slice
    tunnel.close_write
    check "end of the tunnel", tunnel.read_byte.nil?
    tunnel.close
  end

  def close : Nil
    @client.close
  end
end

client = InteropClient.new(host, port.to_i, authority)
client.run
client.close
puts "PASSED"
