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

  it "notices itself that a body is longer than announced" do
    received = Channel(Int32 | IO::Error).new(1)
    read = handler do |context|
      received.send(context.request.body.as(IO).getb_to_end.size)
    rescue error : IO::Error
      received.send(error)
    end
    with_client(read) do |client|
      first = true
      body = ProducerIO.new do
        # The server has the time to complain about it.
        sleep 50.milliseconds unless first
        first = false
        Bytes.new(1000)
      end
      expect_raises(ArgumentError, "Content-Length is 1500, but the body has at least 2000 bytes") do
        client.post("/", HTTP::Headers{"Content-Length" => "1500"}, body)
      end
      # The client gave up, instead of sending too much.
      receive(received).should be_a QUIC::StreamReset
    end
  end

  it "decompresses headers that arrived before the connection was closed" do
    with_client(handler { }) do |client|
      connection = client.connection
      connection.close
      connection.wait_closed(LIMIT)
      eventually { http3_fibers.none?("HTTP3 connection") }
      fields = connection.decode(0, Bytes[0, 0, 0xd1], Time.instant + LIMIT)
      fields.to_a.should eq [{":method", "GET"}]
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

  it "does not wait forever for a body that nobody wants" do
    with_client(handler(&.response.respond_with_status(:payload_too_large))) do |client|
      reader, writer = IO.pipe
      writer << "x"
      receive(in_fiber { client.post("/", body: reader).status_code }).should eq 413
      # The fiber ends with its source.
      http3_fibers.count("HTTP3 upload").should eq 1
      writer.close
      eventually { http3_fibers.none?("HTTP3 upload") }
      reader.close

      # One that never ends is no problem.
      client.post("/", body: ProducerIO.new { Bytes.new(1000) }).status_code.should eq 413
      http3_fibers.none?("HTTP3 upload").should be_true
      # Files need no more time than they take.
      File.open(__FILE__) { |file| client.post("/", body: file).status_code.should eq 413 }
      client.get("/").status_code.should eq 413
    end
  end

  it "asks for a fair share of the connection, unless told otherwise" do
    with_client(handler { |context| context.response << context.request.headers["Priority"]? }) do |client|
      headers = HTTP::Headers{"X-Own" => "1"}
      client.get("/", headers).body.should eq "i"
      headers.has_key?("Priority").should be_false
      client.get("/", HTTP::Headers{"Priority" => "u=1"}).body.should eq "u=1"
    end
  end

  it "is not held up by responses that are not read" do
    with_client(handler { |context|
      context.response.write(context.request.path == "/large" ? Bytes.new(2_000_000) : "small".to_slice)
    }) do |client|
      release = Channel(Nil).new
      started = Channel(Nil).new
      large = Array.new(20) do
        in_fiber do
          client.get("/large") do |response|
            started.send(nil)
            release.receive?
            response.body_io.getb_to_end.size
          end
        end
      end
      20.times { receive(started) }
      client.get("/").body.should eq "small"
      release.close
      large.each { |result| receive(result).should eq 2_000_000 }
    end
  end

  it "is not held up by request bodies that are not read" do
    release = Channel(Nil).new
    with_client(handler { |context|
      release.receive? if context.request.path == "/slow"
      context.response << context.request.body.try(&.getb_to_end.size)
    }) do |client, server|
      slow = Array.new(20) { in_fiber { client.post("/slow", body: "x" * 600_000).body } }
      eventually { server.connections[0]?.try { |connection| connection.session.buffered_bytes >= 20 * 260_000 } || false }
      client.post("/", body: "x" * 300_000).body.should eq "300000"
      release.close
      slow.each { |result| receive(result).should eq "600000" }
    end
  end

  it "stops reading responses that are larger than allowed" do
    config = HTTP3::Config.new
    config.max_response_body_size = 10_000
    zeros = chain(HTTP::CompressHandler.new) { |context| context.response.write(Bytes.new(context.request.path[1..].to_i)) }
    with_client(zeros, client_config: config) do |client|
      {true, false}.each do |compress|
        client.compress = compress
        client.get("/10000").body.bytesize.should eq 10_000
        # What counts is the size after decompression.
        expect_raises(HTTP3::BodyTooLargeError, "exceeds 10000 bytes") { client.get("/10001") }
        expect_raises(HTTP3::BodyTooLargeError) { client.get("/5000000", &.body_io.skip_to_end) }
      end
      client.get("/1").body.should eq "\0"
    end
  end

  it "gives everyone who waits for a connection an error of their own" do
    config = HTTP3::Config.new
    config.quic.handshake_timeout = 100.milliseconds
    socket = UDPSocket.new
    socket.bind("127.0.0.1", 0)
    client = new_client(socket.local_address.port, config: config)
    waiting = Array.new(2) { in_fiber { client.get("/") } }
    first, second = waiting.map { |result| receive(result).should be_a QUIC::ConnectionError }
    first.message.should eq second.message
    # Raising changes the backtrace.
    first.should_not be second
    socket.close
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

  it "gives the server all of #read_timeout after the request was sent" do
    release = Channel(Nil).new
    with_client(handler { |context|
      context.request.body.try(&.skip_to_end)
      context.request.path == "/never" ? release.receive? : sleep(400.milliseconds)
      context.response << "done"
    }) do |client|
      body = ->(duration : Time::Span) do
        ended = false
        ProducerIO.new do
          next Bytes.empty if ended
          sleep duration
          ended = true
          Bytes.new(10)
        end
      end
      client.read_timeout = 1.second
      client.post("/", body: body.call(900.milliseconds)).body.should eq "done"
      # But not more.
      client.read_timeout = 200.milliseconds
      started = Time.instant
      expect_raises(IO::TimeoutError) { client.post("/never", body: body.call(100.milliseconds)) }
      (Time.instant - started).should be >= 300.milliseconds
      release.close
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

  it "does not use a connection again whose server has disappeared" do
    gate = Channel(Nil).new
    slow = handler { |context| context.request.path == "/slow" ? gate.receive? : context.response.print("Hello") }
    with_server(slow) do |port, server|
      with_server(handler(&.response.print("New"))) do |other_port, _|
        network = Network.new(port)
        client = new_client(network.port)
        client.get("/").body.should eq "Hello"
        connection = client.connection
        # Slow, but alive.
        client.read_timeout = 50.milliseconds
        expect_raises(IO::TimeoutError) { client.get("/slow") }
        client.connection.should be connection
        gate.close
        # What the server still has to say must not look like a sign of life later.
        eventually { server.connections[0].@active == 0 }
        server.connections[0].session.drain(LIMIT)
        connection.session.drain(LIMIT)
        sleep 50.milliseconds
        # It is replaced by one that knows nothing of the connection.
        network.server_port = other_port
        network.rebind
        client.read_timeout = 500.milliseconds
        expect_raises(IO::TimeoutError) { client.get("/") }
        # Once is enough, unless the network was so slow that this says little. The idle
        # timeout would take longer than this may.
        eventually do
          client.get("/").body == "New"
        rescue IO::TimeoutError
          false
        end
        client.close
        network.close
      end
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
      # Later it could be the new one already.
      connection = client.connection
      server.connections[0].close
      connection.wait_closed(LIMIT)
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
