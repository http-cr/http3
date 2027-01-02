require "../spec_helper"

private def with_both(handler = handler { |context| context.response << context.request.version }, tls = Fixtures.server_context, http3_tls = Fixtures.server_context, &)
  http3 = HTTP3::Server.new(http3_tls, handler)
  udp = http3.bind("127.0.0.1", 0)
  server = HTTP::Server.new(handler)
  # As a server with HTTP/2 would do.
  tls.alpn_protocol = "h2"
  https = server.bind_tls("127.0.0.1", 0, tls)
  http = server.bind_tcp("127.0.0.1", 0)
  server.bind(http3.listener)
  finished = Channel(Nil).new
  spawn do
    server.listen
  ensure
    finished.close
  end
  eventually { http3.listening? }
  begin
    yield server, http3, {http: http.port, https: https.port, http3: udp.port}, finished
  ensure
    server.close unless server.closed?
    wait(finished)
  end
end

private def free?(port) : Bool
  socket = UDPSocket.new
  socket.bind("127.0.0.1", port)
  true
rescue Socket::BindError
  false
ensure
  socket.try(&.close)
end

private class BrokenLog < Log::Backend
  def initialize
    super(:direct)
  end

  def write(entry : Log::Entry) : NoReturn
    raise IO::Error.new("Disk full")
  end
end

describe "HTTP::Server together with HTTP3::Server" do
  it "serves all versions with the same handlers" do
    with_both do |server, _, ports|
      server.addresses.map(&.as(Socket::IPAddress).port).sort!.should eq ports.values.to_a.sort!
      HTTP::Client.get("http://127.0.0.1:#{ports[:http]}/").body.should eq "HTTP/1.1"
      HTTP::Client.get("https://127.0.0.1:#{ports[:https]}/", tls: Fixtures.client_context).body.should eq "HTTP/1.1"
      client = new_client(ports[:http3])
      client.get("/").body.should eq "HTTP/3"
      client.close
    end
  end

  it "does not change which protocol is negotiated over TCP" do
    with_both do |_, _, ports|
      tls = Fixtures.client_context
      tls.alpn_protocol = "h2"
      socket = TCPSocket.new("127.0.0.1", ports[:https])
      ssl = OpenSSL::SSL::Socket::Client.new(socket, tls, sync_close: true, hostname: "localhost")
      ssl.alpn_protocol.should eq "h2"
      ssl.close
    end
  end

  it "can use the same TLS context for both" do
    context = Fixtures.server_context
    with_both(tls: context, http3_tls: context) do |_, _, ports|
      tls = Fixtures.client_context
      tls.alpn_protocol = "h2"
      # In turns, as each of them could change the context for the other.
      3.times do
        client = new_client(ports[:http3])
        client.get("/").body.should eq "HTTP/3"
        HTTP::Client.get("https://127.0.0.1:#{ports[:https]}/", tls: Fixtures.client_context).body.should eq "HTTP/1.1"
        socket = TCPSocket.new("127.0.0.1", ports[:https])
        ssl = OpenSSL::SSL::Socket::Client.new(socket, tls, sync_close: true, hostname: "localhost")
        ssl.alpn_protocol.should eq "h2"
        ssl.close
        client.get("/").body.should eq "HTTP/3"
        client.close
      end
    end
  end

  it "waits for requests of HTTP/3 that are in progress when it is closed" do
    requested = Channel(Nil).new
    release = Channel(Nil).new
    slow = handler do |context|
      requested.send(nil)
      release.receive
      context.response << "done"
    end
    with_both(slow) do |server, http3, ports, finished|
      client = new_client(ports[:http3])
      response = in_fiber { client.get("/").body }
      receive(requested)
      server.close
      eventually { http3.closed? }
      finished.closed?.should be_false
      release.send(nil)
      receive(response).should eq "done"
      wait(finished)
      client.close
      free?(ports[:http3]).should be_true
    end
  end

  it "can be closed before it listens" do
    http3 = HTTP3::Server.new(Fixtures.server_context, handler { })
    port = http3.bind("127.0.0.1", 0).port
    server = HTTP::Server.new { }
    server.bind(http3.listener)
    server.close
    eventually { http3.closed? && free?(port) }
  end

  it "stops everything when the HTTP3::Server is closed" do
    with_both do |server, http3, ports|
      http3.close
      # Same as when one of several sockets is closed.
      HTTP::Client.get("http://127.0.0.1:#{ports[:http]}/").body.should eq "HTTP/1.1" unless server.closed?
    end
  end

  it "gives up if the HTTP3::Server cannot run" do
    http3 = HTTP3::Server.new(Fixtures.server_context, handler { })
    http3.bind("127.0.0.1", 0)
    spawn { http3.listen }
    eventually { http3.listening? }
    server = HTTP::Server.new { }
    server.bind(http3.listener)
    Log.capture("http3") do |logs|
      # Would never return, and never let another fiber run.
      server.listen
      logs.check(:error, /cannot run/)
    end
    http3.close
  end

  it "gives up even if that cannot be logged" do
    http3 = HTTP3::Server.new(Fixtures.server_context, handler { })
    http3.bind("127.0.0.1", 0)
    spawn { http3.listen }
    eventually { http3.listening? }
    server = HTTP::Server.new { }
    server.bind(http3.listener)
    Log.setup("http3", :error, BrokenLog.new)
    server.listen
    http3.close
  ensure
    Log.setup(:none)
  end

  it "needs an address" do
    expect_raises(HTTP3::Error, "not bound") { HTTP3::Server.new(Fixtures.server_context, handler { }).listener }
  end

  it "leaves the headers of the standard library as strict as they are" do
    expect_raises(ArgumentError) { HTTP::Headers{":x\r\nSet-Cookie" => "a"} }
    expect_raises(ArgumentError) { HTTP::Headers{":path" => "/"} }
  end
end

describe HTTP3::AltSvcHandler do
  it "announces HTTP/3 over HTTP/1.1" do
    alt_svc = HTTP3::AltSvcHandler.new(4433, max_age: 1.hour)
    server = HTTP::Server.new([alt_svc]) { |context| context.request.path == "/error" ? context.response.respond_with_status(500) : context.response.print("x") }
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    HTTP::Client.get("http://#{address}/").headers["Alt-Svc"].should eq %(h3=":4433"; ma=3600)
    HTTP::Client.get("http://#{address}/error").headers["Alt-Svc"]?.should be_nil
    server.close
  end
end
