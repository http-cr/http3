require "../spec_helper"

private ECHO = handler do |context|
  request = context.request
  context.response.headers["X-Method"] = request.method
  context.response.headers["X-Length"] = request.headers["Content-Length"]? || "none"
  body = request.body
  IO.copy(body, context.response) if body
end

private CONNECTION = handler do |context|
  context.response << context.request.as(HTTP3::Server::Request).connection.object_id
end

describe HTTP3::Client do
  it "has the methods of HTTP::Client" do
    with_client(ECHO) do |client|
      client.should be_a HTTP::Client
      client.get("/").headers["x-method"].should eq "GET"
      client.delete("/").headers["x-method"].should eq "DELETE"
      client.options("/").headers["x-method"].should eq "OPTIONS"
      client.post("/", body: "abc").body.should eq "abc"
      client.put("/", body: "abc".to_slice).body.should eq "abc"
      client.patch("/", form: {"a" => "b c"}).body.should eq "a=b+c"
      client.exec("REPORT", "/", body: "abc") { |response| response.body_io.gets_to_end }.should eq "abc"
      client.exec(HTTP::Request.new("GET", "/")).success?.should be_true
      client.tls?.should be_a OpenSSL::SSL::Context::Client
    end
  end

  it "makes connections for single requests" do
    with_server(ECHO) do |port|
      tls = Fixtures.client_context
      HTTP3::Client.get("https://localhost:#{port}/", tls: tls).status_code.should eq 200
      HTTP3::Client.post("https://localhost:#{port}/", body: "abc", tls: tls, &.body_io.gets_to_end).should eq "abc"
      HTTP3::Client.new(URI.parse("https://localhost:#{port}"), tls: tls, &.get("/").status_code).should eq 200
      HTTP3::Client.new("localhost", port, tls, &.get("/").status_code).should eq 200
    end
    expect_raises(ArgumentError, "Unsupported scheme") { HTTP3::Client.new(URI.parse("http://localhost")) }
    expect_raises(ArgumentError, "always uses TLS") { HTTP3::Client.new("localhost", tls: false) }
  end

  it "sends defaults, basic authentication, cookies, and what #before_request adds" do
    seen = Channel(HTTP::Headers).new(1)
    with_client(handler { |context| seen.send(context.request.headers) }) do |client|
      client.basic_auth("user", "password")
      client.before_request { |request| request.headers["X-Added"] = "1" }
      request = HTTP::Request.new("GET", "/")
      request.cookies["a"] = "b"
      client.exec(request)
      headers = receive(seen)
      headers["host"].should eq "127.0.0.1:#{client.port}"
      headers["user-agent"].should eq "Crystal"
      headers["accept-encoding"].should eq "gzip, deflate"
      headers["authorization"].should start_with "Basic "
      headers["cookie"].should eq "a=b"
      headers["x-added"].should eq "1"
      headers["content-length"]?.should be_nil
    end
  end

  it "streams responses" do
    chunks = Channel(String?).new
    with_client(handler { |context|
      context.response.flush
      while chunk = chunks.receive
        context.response << chunk
        context.response.flush
      end
    }) do |client|
      client.get("/") do |response|
        chunks.send("one\n")
        response.body_io.gets.should eq "one"
        chunks.send("two\n")
        response.body_io.gets.should eq "two"
        chunks.send(nil)
        response.body_io.gets.should be_nil
      end
    end
  end

  it "sends and receives large bodies unharmed" do
    data = random_bytes(5_000_000)
    with_client(ECHO) do |client|
      # Its size is known, and it can be sent again.
      response = client.post("/", body: data)
      response.headers["x-length"].should eq "5000000"
      response.body.to_slice.should eq data
      # Its size is not.
      position = 0
      body = ProducerIO.new do
        chunk = data[position, Math.min(50_000, data.size - position)]
        position += chunk.size
        chunk
      end
      response = client.post("/", body: body)
      response.headers["x-length"].should eq "none"
      response.body.to_slice.should eq data
    end
  end

  it "sends bodies from files with their size, if it is given" do
    path = "#{Fixtures::DIRECTORY}/ca.crt"
    with_client(ECHO) do |client|
      File.open(path) do |file|
        response = client.post("/", body: file)
        response.headers["x-length"].should eq "none"
        response.body.should eq File.read(path)
        file.rewind
        response = client.post("/", HTTP::Headers{"Content-Length" => file.size.to_s}, file)
        response.headers["x-length"].should eq file.size.to_s
        file.rewind
        expect_raises(ArgumentError, "Content-Length is 5") { client.post("/", HTTP::Headers{"Content-Length" => "5"}, file) }
      end
      client.post("/").headers["x-length"].should eq "0"
      expect_raises(ArgumentError, "Content-Length is 5") { client.post("/", HTTP::Headers{"Content-Length" => "5"}, "abc") }
      client.get("/").status_code.should eq 200
    end
  end

  it "does not swallow what goes wrong while reading the body of a request" do
    with_client(ECHO) do |client|
      calls = 0
      body = ProducerIO.new do
        calls += 1
        raise ArgumentError.new("Broken disk") if calls > 2
        Bytes.new(10)
      end
      expect_raises(ArgumentError, "Broken disk") { client.post("/", body: body) }
      client.get("/").status_code.should eq 200
    end
  end

  it "has the response before the body of the request is sent" do
    with_client(handler { |context| context.response << "enough" }) do |client|
      busy = false
      body = ProducerIO.new do
        busy = true
        sleep 1.millisecond
        busy = false
        Bytes.new(1000)
      end
      10.times do
        client.post("/", body: body, &.body_io.gets_to_end).should eq "enough"
        # Nobody else uses the body any more.
        busy.should be_false
      end
    end
  end

  it "waits for the response as long as the request is being sent" do
    with_client(handler { |context|
      context.request.body.try(&.skip_to_end)
      context.response << "done"
    }) do |client|
      client.read_timeout = 500.milliseconds
      remaining = 10
      body = ProducerIO.new do
        sleep 70.milliseconds
        (remaining -= 1) < 0 ? Bytes.empty : Bytes.new(10)
      end
      client.post("/", body: body).body.should eq "done"
    end
  end

  it "decompresses gzip and deflate, unless told not to" do
    with_client(chain(HTTP::CompressHandler.new) { |context| context.response << "a" * 1000 }) do |client|
      response = client.get("/")
      response.body.should eq "a" * 1000
      response.headers["content-encoding"]?.should be_nil
      client.get("/", HTTP::Headers{"Accept-Encoding" => "deflate"}).headers["content-encoding"].should eq "deflate"
      client.head("/").status_code.should eq 200
      client.compress = false
      client.get("/").headers["content-encoding"]?.should be_nil
    end
  end

  it "decodes the charset of the body" do
    with_client(handler { |context|
      context.response.content_type = "text/plain; charset=ISO-8859-1"
      context.response.write(Bytes[0xe9])
    }) do |client|
      client.get("/").body.should eq "é"
    end
  end

  it "handles many requests at once on one connection" do
    with_client(handler { |context|
      sleep 20.milliseconds
      context.response << context.request.path
    }) do |client, server|
      results = (0...200).map { |index| in_fiber { client.get("/#{index}").body } }
      results.map { |result| receive(result) }.should eq (0...200).map { |index| "/#{index}" }
      server.connections.size.should eq 1
    end
  end

  it "makes any number of requests on one connection" do
    with_client(CONNECTION) do |client, server|
      connection = client.get("/").body
      1500.times { client.get("/").body.should eq connection }
      # Which keep nothing about them.
      client.connection.@requests.should be_empty
      eventually { server.connections[0].@requests.empty? }
    end
  end

  it "verifies that the certificate is for the host" do
    with_server(ECHO) do |port|
      new_client(port, host: "localhost").get("/").status_code.should eq 200
      new_client(port, host: "localhost.").get("/").status_code.should eq 200
      new_client(port, host: "127.0.0.1").get("/").status_code.should eq 200
      # Not signed by an authority that the system knows.
      expect_raises(QUIC::CertificateError) { HTTP3::Client.new("localhost", port).get("/") }
      # Unless we say so.
      client = HTTP3::Client.new("localhost", port, verify_certificate: ->(certificate : QUIC::Certificate) { !certificate.fingerprint.empty? })
      client.get("/").status_code.should eq 200
      client.close
    end

    server = HTTP3::Server.new(Fixtures.server_context("other"), ECHO)
    port = server.bind("127.0.0.1", 0).port
    spawn { server.listen }
    begin
      expect_raises(QUIC::CertificateError) { new_client(port, host: "localhost").get("/") }
      expect_raises(QUIC::CertificateError) { new_client(port, host: "127.0.0.1").get("/") }
    ensure
      server.close
    end
  end

  it "connects over IPv6" do
    server = HTTP3::Server.new(Fixtures.server_context, ECHO)
    port = server.bind("::1", 0).port
    spawn { server.listen }
    client = new_client(port, host: "[::1]")
    client.get("/").status_code.should eq 200
    client.close
    server.close
  end

  it "reports that the host does not exist, or does not answer" do
    expect_raises(Socket::Addrinfo::Error) { new_client(1, host: "does-not-exist.invalid").get("/") }
    socket = UDPSocket.new
    socket.bind("127.0.0.1", 0)
    client = new_client(socket.local_address.port)
    client.connect_timeout = 50.milliseconds
    expect_raises(IO::TimeoutError) { client.get("/") }
    client.close
    socket.close
  end

  it "stops waiting for a response after #read_timeout" do
    release = Channel(Nil).new
    with_client(handler { |context|
      context.response.flush if context.request.path == "/body"
      release.receive? unless context.request.path == "/"
    }) do |client|
      client.read_timeout = 50.milliseconds
      expect_raises(IO::TimeoutError) { client.get("/headers") }
      expect_raises(IO::TimeoutError) { client.get("/body") }
      # The connection is fine.
      client.get("/").status_code.should eq 200
      release.close
    end
  end

  it "stops waiting to send after #write_timeout" do
    release = Channel(Nil).new
    config = HTTP3::Config.new
    with_client(handler { |_| release.receive? }, config) do |client|
      client.write_timeout = 50.milliseconds
      expect_raises(IO::TimeoutError) { client.post("/", body: Bytes.new(20_000_000)) }
      release.close
      client.get("/").status_code.should eq 200
    end
  end

  it "can be closed while others wait, and used again" do
    requested = Channel(Nil).new
    with_client(handler { |context|
      next if context.request.path == "/"
      requested.send(nil)
      context.request.as(HTTP3::Server::Request).connection.wait_closed
    }) do |client|
      waiting = in_fiber { client.get("/wait") }
      receive(requested)
      client.close
      receive(waiting).should be_a QUIC::ConnectionError
      client.get("/").status_code.should eq 200
    end
  end

  it "can be closed while it connects" do
    socket = UDPSocket.new
    socket.bind("127.0.0.1", 0)
    client = new_client(socket.local_address.port)
    waiting = in_fiber { client.get("/") }
    socket.receive(Bytes.new(2000))
    client.close
    receive(waiting).should be_a HTTP3::Error
    socket.close
  end

  it "does not transfer what the block does not read" do
    result = Channel(Exception?).new(1)
    endless = handler do |context|
      next if context.request.path == "/"
      loop { context.response.write(Bytes.new(10_000)) }
    rescue error
      result.send(error)
    end
    with_client(endless) do |client|
      client.get("/endless", &.body_io.read_fully(Bytes.new(100_000)))
      receive(result).as(HTTP::Server::ClientError).cause.as(QUIC::StopSending).code.should eq HTTP3::ErrorCode::RequestCancelled.value
      client.get("/").status_code.should eq 200
    end
  end

  it "makes a new connection when the old one was closed" do
    with_client(CONNECTION) do |client, server|
      first = client.get("/").body
      server.connections[0].close
      client.connection.wait_closed(LIMIT)
      client.get("/").body.should_not eq first
      server.connections.size.should eq 1
    end
  end

  it "refuses what it cannot do" do
    with_client(ECHO) do |client|
      expect_raises(ArgumentError, "CONNECT") { client.exec("CONNECT", "/") }
      expect_raises(ArgumentError) { client.get("/", HTTP::Headers{"X-A" => "b"}.tap(&.add(":path", "/x"))) }
      client.get("/").status_code.should eq 200
    end
  end

  it "leaves nothing behind when it is closed" do
    with_server(ECHO) do |port, server|
      new_client(port).tap(&.get("/")).close
      eventually { http3_fibers.none?(&.starts_with?("HTTP3")) }
      server.connections.should be_empty
    end
    expect_no_fibers
  end
end
