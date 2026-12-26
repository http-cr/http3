require "../spec_helper"

private def describe_request(context) : Nil
  request = context.request
  context.response << request.method << ' ' << request.resource << ' ' << request.version << ' ' << request.hostname
end

describe HTTP3::Server do
  it "gives handlers a genuine request" do
    seen = Channel(HTTP::Server::Context).new(1)
    with_client(handler { |context|
      describe_request(context)
      seen.send(context)
    }) do |client, server|
      client.get("/a/b?c=d", HTTP::Headers{"X-Custom" => ["1", "2"]}).body.should eq "GET /a/b?c=d HTTP/3 127.0.0.1"
      context = receive(seen)
      context.should be_a HTTP::Server::Context
      request = context.request
      request.path.should eq "/a/b"
      request.query_params["c"].should eq "d"
      request.headers.get("x-custom").should eq ["1", "2"]
      request.headers["host"].should eq "127.0.0.1:#{client.port}"
      request.body.should be_nil
      context.remote_address.as(Socket::IPAddress).address.should eq "127.0.0.1"
      context.local_address.as(Socket::IPAddress).port.should eq server.addresses[0].port
      http3 = request.as(HTTP3::Server::Request)
      http3.stream_id.should eq 0
      http3.head.scheme.should eq "https"
      server.connections.should eq [http3.connection]
    end
  end

  it "joins cookies that were split, and does not confuse underscores with dashes" do
    with_server(handler { |context| context.response << context.request.headers["Cookie"] << context.request.cookies["b"].value }) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.request({"cookie", "a=1"}, {"cookie", "b=2; c=3"})).body.should eq "a=1; b=2; c=32"
      end
    end
  end

  it "takes the host from the authority, or the other way around" do
    with_server(handler { |context| context.response << context.request.headers["Host"] << ' ' << context.request.as(HTTP3::Server::Request).head.authority }) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.request(changed: {":authority" => "a:1".as(String?)})).body.should eq "a:1 a:1"
        client.request(Raw.request({"host", "b"}, changed: {":authority" => nil})).body.should eq "b b"
        client.request(Raw.request({"host", "localhost"})).body.should eq "localhost localhost"
      end
    end
  end

  it "passes CONNECT and OPTIONS * to handlers" do
    with_server(handler { |context| describe_request(context) }) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.headers([{":method", "CONNECT"}, {":authority", "example.com:22"}])).body.should eq "CONNECT example.com:22 HTTP/3 example.com"
        client.request(Raw.request(changed: {":method" => "OPTIONS".as(String?), ":path" => "*".as(String?)})).body.should start_with "OPTIONS * "
      end
    end
  end

  it "streams request bodies as they arrive" do
    arrived = Channel(String).new
    with_client(handler { |context|
      body = context.request.body.should_not be_nil
      3.times { arrived.send(body.gets.to_s) }
      arrived.send(body.gets.inspect)
    }) do |client|
      lines = Channel(Bytes).new
      result = in_fiber { client.post("/", body: ProducerIO.new { lines.receive }).status_code }
      %w(one two three).each do |line|
        lines.send("#{line}\n".to_slice)
        receive(arrived).should eq line
      end
      lines.send(Bytes.empty)
      receive(arrived).should eq "nil"
      receive(result).should eq 200
    end
  end

  it "streams responses, starting with #flush" do
    lines = Channel(String?).new
    with_client(handler { |context|
      context.response.headers["X"] = "y"
      context.response.flush
      while line = lines.receive
        context.response.puts line
        context.response.flush
      end
    }) do |client|
      client.get("/") do |response|
        response.headers["x"].should eq "y"
        response.headers["content-length"]?.should be_nil
        %w(one two).each do |line|
          lines.send(line)
          response.body_io.gets.should eq line
        end
        lines.send(nil)
        response.body_io.gets.should be_nil
      end
    end
  end

  it "sends the size of short responses, and cookies" do
    with_client(handler { |context|
      context.response.cookies << HTTP::Cookie.new("a", "1")
      context.response.cookies << HTTP::Cookie.new("b", "2")
      context.response << "hello"
    }) do |client|
      response = client.get("/")
      response.headers["content-length"].should eq "5"
      response.cookies["a"].value.should eq "1"
      response.cookies["b"].value.should eq "2"
      response.version.should eq "HTTP/3"
    end
  end

  it "replies to HEAD, and with 204 and 304, without a body" do
    with_server(handler { |context|
      case context.request.path
      when "/204" then context.response.status = :no_content
      when "/304"
        context.response.status = :not_modified
        context.response.content_length = 5
      end
      context.response.print "hello"
    }) do |port|
      RawClient.open(port) do |client|
        head = client.request(Raw.request(changed: {":method" => "HEAD".as(String?)}))
        head.headers.should eq [{":status", "200"}, {"content-length", "5"}]
        head.body.should eq ""
        empty = client.request(Raw.get("/204"))
        empty.headers.should eq [{":status", "204"}]
        empty.body.should eq ""
        unchanged = client.request(Raw.get("/304"))
        unchanged.headers.should eq [{":status", "304"}, {"content-length", "5"}]
        unchanged.body.should eq ""
      end
    end
  end

  it "does not send headers about HTTP/1.1 connections" do
    with_server(handler { |context|
      {"Connection" => "close", "Keep-Alive" => "1", "Transfer-Encoding" => "chunked", "Upgrade" => "x", "Proxy-Connection" => "x", "X-Y" => " z "}
        .each { |name, value| context.response.headers[name] = value }
    }) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.get("/")).headers.should eq [{":status", "200"}, {"x-y", "z"}, {"content-length", "0"}]
      end
    end
  end

  it "sends informational responses and trailers" do
    with_server(handler { |context|
      response = context.response.as(HTTP3::Server::Response)
      response.inform(:early_hints, HTTP::Headers{"Link" => "</a>"})
      response.trailers["X-Checksum"] = "1"
      response.print "body"
      response.flush
      expect_raises(IO::Error, "Headers already sent") { response.inform(:early_hints) }
      response.trailers["X-Late"] = "2"
    }) do |port|
      RawClient.open(port) do |client|
        message = client.request(Raw.get("/"))
        message.interim.should eq 1
        message.status.should eq "200"
        message.body.should eq "body"
        message.trailers.should eq [{"x-checksum", "1"}, {"x-late", "2"}]
      end
    end
  end

  it "gives handlers the trailers of the request" do
    with_server(handler { |context|
      request = context.request.as(HTTP3::Server::Request)
      request.trailers.should be_nil
      context.response << request.body.try(&.gets_to_end) << request.trailers.try(&.["x-t"])
    }) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.join(Raw.post, Raw.data("abc"), Raw.headers([{"x-t", "1"}]), Raw.frame(0x21))).body.should eq "abc1"
      end
    end
  end

  it "tells clients that expect it to send the body, when a handler reads it" do
    with_server(handler { |context|
      context.response << context.request.body.try(&.gets_to_end) unless context.request.path == "/no"
    }) do |port|
      RawClient.open(port) do |client|
        stream = client.send(Raw.post({"expect", "100-continue"}), fin: false)
        stream.read_timeout = LIMIT
        HTTP3::Varint.read(stream).should eq 1
        section = Bytes.new(HTTP3::Varint.read(stream))
        stream.read_fully(section)
        QPACK::Decoder.new.decode(0, section).as(QPACK::Headers).to_a.should eq [{":status", "100"}]
        stream.write(Raw.data("abc"))
        stream.close_write
        Raw.read(stream).body.should eq "abc"

        stream = client.send(Raw.post({"expect", "100-continue"}, path: "/no"), fin: false)
        message = Raw.read(stream)
        message.interim.should eq 0
        message.status.should eq "200"
      end
    end
  end

  describe "with handlers of the standard library" do
    it "sends errors and redirections" do
      with_client(handler { |context|
        context.response.headers["X-Lost"] = "1"
        context.request.path == "/old" ? context.response.redirect("/new") : context.response.respond_with_status(:not_found)
      }) do |client|
        response = client.get("/")
        response.status_code.should eq 404
        response.body.should eq "404 Not Found\n"
        response.headers["x-lost"]?.should be_nil
        client.get("/old").headers["location"].should eq "/new"
      end
    end

    it "compresses with HTTP::CompressHandler" do
      handlers = chain(HTTP::CompressHandler.new) { |context| context.response.print "z" * 100_000 }
      with_client(handlers) do |client|
        client.compress = false
        client.get("/").body.bytesize.should eq 100_000
        response = client.get("/", HTTP::Headers{"Accept-Encoding" => "gzip"})
        response.headers["content-encoding"].should eq "gzip"
        response.body.bytesize.should be < 1000
        Compress::Gzip::Reader.open(IO::Memory.new(response.body), &.gets_to_end).should eq "z" * 100_000
        client.compress = true
        client.get("/").body.should eq "z" * 100_000
      end
    end

    it "serves files, parts of them, and says that they did not change" do
      handlers = HTTP::Server.build_middleware([HTTP::StaticFileHandler.new(Fixtures::DIRECTORY, directory_listing: true)])
      content = File.read("#{Fixtures::DIRECTORY}/ca.crt")
      with_client(handlers) do |client|
        response = client.get("/ca.crt")
        response.body.should eq content
        client.get("/ca.crt", HTTP::Headers{"Range" => "bytes=10-19"}).body.should eq content[10, 10]
        client.get("/ca.crt", HTTP::Headers{"If-None-Match" => response.headers["etag"]}).status_code.should eq 304
        client.head("/ca.crt").headers["content-length"].should eq content.bytesize.to_s
        client.get("/").body.should contain "server.crt"
        client.get("/missing").status_code.should eq 404
      end
    end

    it "logs with HTTP::LogHandler" do
      Log.capture("http.server") do |logs|
        handlers = chain(HTTP::LogHandler.new) { |context| context.response.status = :created }
        with_client(handlers, &.get("/x"))
        logs.check(:info, %r(\A127\.0\.0\.1 - GET /x HTTP/3 - 201))
      end
    end

    it "answers with ErrorHandler when a handler raises" do
      handlers = chain(HTTP::ErrorHandler.new(verbose: true)) { |_| raise "boom" }
      with_client(handlers) do |client|
        response = client.get("/")
        response.status_code.should eq 500
        response.body.should start_with "ERROR: boom"
      end
    end

    it "refuses to upgrade to WebSocket" do
      upgrade = handler do |context|
        # As if headers of HTTP/1.1 had made it here.
        context.request.headers.merge!({"Upgrade" => "websocket", "Connection" => "Upgrade", "Sec-WebSocket-Version" => "13", "Sec-WebSocket-Key" => "x"})
        next context.response.upgrade { fail "upgraded" } if context.request.path == "/force"
        HTTP::WebSocketHandler.new { fail "upgraded" }.call(context)
      end
      with_client(upgrade) do |client|
        client.get("/").status_code.should eq 400
        client.get("/force").status_code.should eq 501
      end
    end
  end

  describe "when a handler raises" do
    it "answers with status 500 before the response has begun, and forgets what was buffered" do
      with_client(handler { |context|
        context.response.headers["X-Lost"] = "1"
        context.response.print "secret"
        raise "boom"
      }) do |client|
        response = client.get("/")
        response.status_code.should eq 500
        response.body.should eq "500 Internal Server Error\n"
        response.headers["x-lost"]?.should be_nil
      end
    end

    it "resets the stream after the response has begun" do
      with_client(handler { |context|
        context.response.print "part"
        context.response.flush
        raise "boom" unless context.request.path == "/ok"
      }) do |client|
        error = expect_raises(QUIC::StreamReset) { client.get("/") }
        error.code.should eq HTTP3::ErrorCode::InternalError.value
        client.get("/ok").body.should eq "part"
      end
    end

    it "does not matter after the response is complete" do
      with_client(handler { |context|
        context.response.print "all"
        context.response.close
        raise "boom"
      }) do |client|
        client.get("/").body.should eq "all"
      end
    end
  end

  it "does not send less or more than announced as if it was complete" do
    with_client(handler { |context|
      context.response.content_length = 10
      context.response.print context.request.path == "/less" ? "less" : "more than ten"
    }) do |client|
      # Nothing was sent yet.
      client.get("/less").status_code.should eq 500
      client.get("/more").status_code.should eq 500
    end
    with_client(handler { |context|
      context.response.content_length = 10
      context.response.print "less"
      context.response.flush
      context.response.print " and more" if context.request.path == "/more"
    }) do |client|
      expect_raises(QUIC::StreamReset) { client.get("/less") }
      expect_raises(QUIC::StreamReset) { client.get("/more") }
    end
  end

  it "does not blame the client for errors of what a handler uses" do
    errors = {
      "/upstream" => QUIC::StreamReset.new(0x10c),
      "/upload"   => HTTP3::StreamError.new(HTTP3::ErrorCode::MessageError, "malformed"),
      "/large"    => HTTP3::BodyTooLargeError.new(10),
      "/database" => IO::TimeoutError.new("database"),
    }
    with_client(handler { |context|
      # Even if it has read the request.
      context.request.body.try(&.skip_to_end)
      raise errors[context.request.path]
    }) do |client|
      errors.each_key do |path|
        Log.capture("http3") do |logs|
          client.post(path, body: "x").status_code.should eq 500
          logs.check(:error, /Unhandled exception/)
        end
      end
    end
  end

  it "answers with the status for errors of the body, also if a handler wraps them" do
    config = HTTP3::Config.new
    config.max_request_body_size = 5
    with_client(handler { |context|
      begin
        context.request.body.try(&.skip_to_end)
      rescue error
        raise Exception.new("Cannot parse", cause: error)
      end
    }, config) do |client|
      client.post("/", body: ProducerIO.new { Bytes.new(10) }).status_code.should eq 413
    end
  end

  it "does not hold on to compressed headers of requests that were cancelled" do
    gate = Channel(Nil).new(1)
    with_client(handler { |context|
      gate.receive if context.request.path == "/cancelled"
      context.response.headers["X-Region"] = "europe-west-1"
    }) do |client, server|
      3.times { client.get("/") }
      encoder = server.connections[0].@encoder
      eventually { encoder.outstanding_section_count == 0 }
      5.times do
        request = client.connection.open_request(LIMIT).should_not be_nil
        head = HTTP3::RequestHead.new("GET", authority: "localhost", path: "/cancelled", scheme: "https")
        request.write_head(head.to_fields)
        request.finish
        eventually { server.connections[0].@requests.has_key?(request.id) }
        request.cancel(HTTP3::ErrorCode::RequestCancelled)
        client.connection.close_request(request)
        client.connection.session.drain(LIMIT)
        # The server knows.
        eventually { server.connections[0].@requests[request.id]?.try(&.stream.stop_code) != nil }
        gate.send(nil)
        eventually { !server.connections[0].@requests.has_key?(request.id) }
      end
      client.get("/")
      eventually { encoder.outstanding_section_count == 0 }
    end
  end

  it "releases unsent headers immediately and waits for Stream Cancellation after partial writes" do
    config = HTTP3::Config.new
    config.write_timeout = 20.milliseconds
    failed = Channel(HTTP::Server::ClientError).new(1)
    # More than the stream's send buffer takes, so HEADERS is only partially written.
    large = handler do |context|
      context.response.headers["X-New"] = "value"
      context.response.headers["X-Large"] = "x" * 500_000
      context.response.flush
    rescue error : HTTP::Server::ClientError
      failed.send(error)
      raise error
    end
    with_server(large, config) do |port, server|
      # The client does not read.
      RawClient.open(port, control: Raw.settings({1 => 4096, 7 => 16})) do |client|
        decoder_stream = Raw.open(client.session, 3)
        client.send(Raw.get("/"))
        receive(failed).cause.should be_a IO::TimeoutError
        encoder = server.connections[0].@encoder
        encoder.insert_count.should be > 0
        # Part of the HEADERS frame was written, so references stay pinned until
        # the peer cancels stream 0 on its QPACK decoder stream (RFC 9204 §2.2.2.2).
        encoder.outstanding_section_count.should eq 1
        decoder_stream.write(Bytes[0x40])
        eventually { encoder.outstanding_section_count == 0 }
      end
    end
  end

  it "keeps the mark of headers that must not be indexed" do
    marked = Channel(Set(String)).new(1)
    with_client(handler { |context|
      request = context.request.as(HTTP3::Server::Request)
      marked.send(request.never_indexed)
      response = context.response.as(HTTP3::Server::Response)
      response.headers["X-Token"] = "secret"
      response.headers["X-Other"] = "public"
      response.never_index("X-Token")
    }) do |client|
      request = HTTP3::Client::Request.new("GET", "/", HTTP::Headers{"X-Secret" => "1", "X-Public" => "2"})
      request.never_index({"X-Secret"})
      request.never_index?("x-secret").should be_true
      response = client.exec(request).as(HTTP3::Client::Response)
      receive(marked).should eq Set{"x-secret"}
      response.never_indexed.should eq Set{"x-token"}
      response.headers["x-token"].should eq "secret"
      # Others know nothing about it.
      client.get("/")
      receive(marked).should be_empty
    end
  end

  it "answers with status 500 if headers cannot be sent" do
    with_client(handler { |context| context.response.status_code = context.request.path[1..].to_i }) do |client|
      client.get("/101").status_code.should eq 500
      client.get("/600").status_code.should eq 500
      client.get("/103").status_code.should eq 500
      client.get("/299").status_code.should eq 299
    end
  end

  it "does not send more headers than the client accepts" do
    client_config = HTTP3::Config.new
    client_config.max_header_size = 300
    with_client(handler { |context| context.response.headers["X"] = "x" * context.request.path[1..].to_i }, client_config: client_config) do |client|
      # The server may not know before.
      client.connection.peer_settings
      client.get("/10").status_code.should eq 200
      client.get("/1000").status_code.should eq 500
    end
  end

  it "does not let a slow handler delay others of the same connection" do
    release = Channel(Nil).new
    with_client(handler { |context| release.receive if context.request.path == "/slow" }) do |client|
      slow = in_fiber { client.get("/slow").status_code }
      20.times { client.get("/").status_code.should eq 200 }
      release.send(nil)
      receive(slow).should eq 200
    end
  end

  it "ends requests of clients that go away" do
    started = Channel(String?).new(2)
    errors = Channel(Exception).new(2)
    with_server(handler { |context|
      begin
        body = context.request.body.should_not be_nil
        started.send(body.read_string(3))
        body.gets_to_end
      rescue error
        errors.send(error)
        raise error
      end
    }) do |port|
      RawClient.open(port) do |client|
        stream = client.send(Raw.join(Raw.post, Raw.data("abc")), fin: false)
        receive(started).should eq "abc"
        stream.reset(0x10c)
        receive(errors).as(QUIC::StreamReset).code.should eq 0x10c
        Raw.reset_code(stream).should eq HTTP3::ErrorCode::RequestCancelled.value
        client.send(Raw.join(Raw.post, Raw.data("abc")), fin: false)
        receive(started).should eq "abc"
      end
      receive(errors).should be_a QUIC::ConnectionError
    end
  end

  it "stops handlers from writing responses that nobody wants" do
    result = Channel(Exception).new(1)
    with_client(handler { |context|
      begin
        loop { context.response.write(Bytes.new(100_000)) }
      rescue error
        result.send(error)
        raise error
      end
    }) do |client|
      client.get("/", &.body_io.skip(10))
      receive(result).should be_a HTTP::Server::ClientError
      client.get("/", &.status_code).should eq 200
    end
  end

  it "asks clients to stop sending what the handler does not read" do
    with_server(handler(&.response.print("enough"))) do |port|
      RawClient.open(port) do |client|
        stream = client.send(Raw.join(Raw.post, Raw.data("abc")), fin: false)
        Raw.read(stream).body.should eq "enough"
        eventually { stream.stop_code == HTTP3::ErrorCode::NoError.value }
      end
    end
  end

  it "has certificates for several hosts" do
    server = HTTP3::Server.new(Fixtures.server_context) { |context| context.response.print context.request.hostname }
    server.add_host("other.example", Fixtures.server_context("other"))
    port = server.bind("127.0.0.1", 0).port
    spawn { server.listen }
    session = QUIC::Client.new(alpn: {"h3"}, tls: Fixtures.client_context).connect("127.0.0.1", port, server_name: "other.example")
    session.peer_certificate.should eq QUIC::Certificate.new(Base64.decode(File.read("#{Fixtures::DIRECTORY}/other.crt").lines.reject(&.starts_with?("-----")).join))
    session.close
    server.close
  end
end
