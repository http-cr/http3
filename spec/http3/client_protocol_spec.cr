require "../spec_helper"

private alias Code = HTTP3::ErrorCode

private def response(*fields, status = "200") : Bytes
  list = [{":status", status}]
  fields.each { |field| list << field }
  Raw.headers(list)
end

private OK = Raw.join(response, Raw.data("hello"))

# What must happen when a server answers with *content*: the request fails, and
# others of the same connection do not.
private def expect_stream_error(content : Bytes, code : HTTP3::ErrorCode, file = __FILE__, line = __LINE__)
  with_raw_responses(->(path : String) { path == "/" ? OK : content }) do |client|
    connection = client.connection
    error = expect_raises(HTTP3::StreamError, file: file, line: line) { client.get("/bad") }
    error.code.should eq(code.value), file: file, line: line
    client.get("/").body.should eq("hello"), file: file, line: line
    client.connection.should be(connection), file: file, line: line
  end
end

private def expect_connection_error(code : HTTP3::ErrorCode, content : Bytes, file = __FILE__, line = __LINE__)
  with_raw_responses(->(_path : String) { content }) do |client|
    connection = client.connection
    expect_raises(HTTP3::ConnectionError, file: file, line: line) { client.get("/") }
    connection.wait_closed(LIMIT).code.should eq(code.value), file: file, line: line
  end
end

# Same, for what a server does on other streams.
private def expect_connection_error(code : HTTP3::ErrorCode, *, control : Bytes? = Raw.settings, file = __FILE__, line = __LINE__, &act : QUIC::Session ->)
  with_raw_server(act, control: control) do |client|
    client.connection.wait_closed(LIMIT).code.should eq(code.value), file: file, line: line
  rescue error : QUIC::ConnectionError
    # It was closed before anybody could use it.
    error.reason.code.should eq(code.value), file: file, line: line
  end
end

describe HTTP3::ClientConnection do
  it "knows which responses have no body" do
    responses = {
      "/304" => response({"content-length", "5"}, status: "304"),
      "/204" => response(status: "204"),
      "/200" => response({"content-length", "5"}),
    }
    with_raw_responses(->(path : String) { responses[path] }) do |client|
      head = client.head("/200")
      head.headers["content-length"].should eq "5"
      head.body.should eq ""
      client.get("/304").status_code.should eq 304
      client.get("/204").body?.should be_nil
      # Where a body has to be, it is missed.
      expect_raises(HTTP3::StreamError, "Less content") { client.get("/200") }
    end
  end

  it "skips informational responses" do
    content = Raw.join(response(status: "100"), response({"link", "</a>"}, status: "103"), Raw.frame(0x21, "x"), OK)
    with_raw_responses(->(_path : String) { content }) do |client|
      client.get("/").body.should eq "hello"
    end
  end

  it "does not skip them forever" do
    expect_stream_error(Array.new(100) { response(status: "103") }.reduce { |all, one| Raw.join(all, one) }, :excessive_load)
  end

  it "ignores unknown frames, and accepts any way to split others" do
    grease = Raw.frame(0x21 + 0x1f * 7, "x" * 50)
    content = Raw.join(grease, response({"content-length", "4"}), grease, Raw.data("ab"), grease, Raw.data(""), Raw.data("cd"), grease, Raw.headers([{"a", "b"}]), grease)
    act = ->(session : QUIC::Session) do
      2.times do |index|
        stream = session.accept_stream || break
        while !stream.bidirectional?
          stream = session.accept_stream.as(QUIC::Stream)
        end
        if index == 0
          stream.write(content)
        else
          content.each do |byte|
            stream.write_byte(byte)
            session.drain(LIMIT)
          end
        end
        stream.close_write
      end
    end
    with_raw_server(act) do |client|
      2.times do
        response = client.get("/").as(HTTP3::Client::Response)
        response.body.should eq "abcd"
        response.trailers.should eq HTTP::Headers{"a" => "b"}
      end
    end
  end

  it "accepts frames of any size" do
    size = 20_000_000
    act = ->(session : QUIC::Session) do
      while stream = session.accept_stream
        next unless stream.bidirectional?
        stream.write(Raw.join(response, Raw.varint(0), Raw.varint(size)))
        200.times { stream.write(Bytes.new(size // 200, 1)) }
        stream.close_write
      end
    end
    with_raw_server(act) do |client|
      total = 0
      client.get("/") do |response|
        buffer = Bytes.new(100_000)
        while (count = response.body_io.read(buffer)) > 0
          total += count
        end
      end
      total.should eq size
    end
  end

  describe "malformed responses" do
    {
      "no :status"             => Raw.headers([{"a", "b"}]),
      "an invalid :status"     => response(status: "20"),
      "a :status out of range" => response(status: "700"),
      "status 101"             => response(status: "101"),
      "two :status"            => response({":status", "200"}),
      "a request"              => Raw.headers(Raw::REQUEST),
      "an upper case name"     => response({"A", "b"}),
      "transfer-encoding"      => response({"transfer-encoding", "chunked"}),
      "an invalid length"      => response({"content-length", "x"}),
      "nothing"                => Bytes.empty,
      "less than announced"    => Raw.join(response({"content-length", "5"}), Raw.data("abc")),
      "more than announced"    => Raw.join(response({"content-length", "2"}), Raw.data("abc")),
      "content for 204"        => Raw.join(response(status: "204"), Raw.data("abc")),
      "invalid trailers"       => Raw.join(OK, response),
    }.each do |name, content|
      it("detects #{name}") { expect_stream_error(content, :message_error) }
    end

    it "detects too many headers" do
      expect_stream_error(response({"a", "b" * 20_000}), :excessive_load)
      expect_stream_error(Raw.join(OK, Raw.headers([{"a", "b" * 20_000}])), :excessive_load)
    end
  end

  it "does not take a response for complete that was reset, or cut off" do
    act = ->(session : QUIC::Session) do
      while stream = session.accept_stream
        next unless stream.bidirectional?
        stream.write(Raw.join(response, Raw.data("part")))
        session.drain(LIMIT)
        stream.reset(0x102)
      end
    end
    with_raw_server(act) do |client|
      expect_raises(QUIC::StreamReset) { client.get("/") }.code.should eq 0x102
      client.get("/") do |response|
        response.body_io.read_string(4).should eq "part"
        expect_raises(QUIC::StreamReset) { response.body_io.read_byte }
      end
    end
    expect_connection_error(:frame_error, Raw.join(response, Raw.data("abc")[0..-2]))
    expect_connection_error(:frame_error, response[0..-2])
  end

  it "closes the connection because of frames that are not allowed" do
    expect_connection_error(:frame_unexpected, Raw.data("abc"))
    expect_connection_error(:frame_unexpected, Raw.join(OK, Raw.headers([{"a", "b"}]), Raw.data("abc")))
    {0x3, 0x4, 0x7, 0xd, 0x2, 0xf0700}.each do |type|
      expect_connection_error(:frame_unexpected, Raw.join(response, Raw.frame(type, "\0")))
    end
  end

  it "does not allow pushes" do
    expect_connection_error(:id_error, Raw.join(Raw.frame(0x5, "\0\0\0"), OK))
    expect_connection_error(:id_error) { |session| Raw.open(session, 1, Bytes[0]) }
    expect_connection_error(:id_error, control: Raw.join(Raw.settings, Raw.frame(0x3, "\0"))) { }
  end

  it "checks the control stream" do
    expect_connection_error(:missing_settings, control: Raw.frame(0x7, "\0")) { }
    expect_connection_error(:frame_unexpected, control: Raw.join(Raw.settings, Raw.frame(0xd, "\0"))) { }
    expect_connection_error(:frame_unexpected, control: Raw.join(Raw.settings, Raw.frame(0xf0700, "\0u=1"))) { }
    expect_connection_error(:id_error, control: Raw.join(Raw.settings, Raw.frame(0x7, "\x01"))) { }
    expect_connection_error(:closed_critical_stream, control: nil) { |session| Raw.open(session, 0, Raw.settings).close_write }
    expect_connection_error(:stream_creation_error) { |session| Raw.open(session, 0, Raw.settings) }
  end

  it "does not let the ID of GOAWAY increase" do
    # While there is a request, because without one the first is enough to close the connection.
    act = ->(session : QUIC::Session) do
      control = Raw.open(session, 0, Raw.settings)
      while stream = session.accept_stream
        next unless stream.bidirectional?
        control.write(Raw.join(Raw.frame(0x7, "\x04"), Raw.frame(0x7, "\x08")))
      end
    end
    with_raw_server(act, control: nil) do |client|
      connection = client.connection
      expect_raises(QUIC::ConnectionError, "increased") { client.get("/") }
      connection.wait_closed(LIMIT).code.should eq Code::IdError.value
    end
  end

  it "does not accept bidirectional streams" do
    expect_connection_error(:stream_creation_error) { |session| session.open_stream.write(Raw.get("/")) }
  end

  it "receives everything that arrives together with the handshake" do
    # All of it is sent before the client can do anything with the connection.
    encoder = QPACK::Encoder.new(capacity: 4096)
    encoder.apply_settings(4096, 0)
    act = ->(session : QUIC::Session) do
      instructions = Raw.open(session, 2)
      while stream = session.accept_stream
        next unless stream.bidirectional?
        fields = QPACK::Headers.new
        fields.add(":status", "200")
        fields.add("x-custom", "value")
        section = encoder.encode(stream.id.to_u64, fields)
        encoder.write_instructions(instructions)
        stream.write(Raw.frame(1, section))
        stream.close_write
      end
    end
    with_raw_server(act, control: Raw.settings({0x21 => 7})) do |client|
      client.connection.peer_settings[0x21]?.should eq 7
      3.times { client.get("/").headers["x-custom"].should eq "value" }
    end
  end

  it "asks the server to stop unknown streams" do
    code = Channel(UInt64?).new(1)
    act = ->(session : QUIC::Session) do
      stream = Raw.open(session, 0x21, Bytes.new(100))
      eventually { !stream.stop_code.nil? }
      code.send(stream.stop_code)
    end
    with_raw_server(act) do |client|
      client.connection
      receive(code).should eq Code::StreamCreationError.value
    end
  end

  describe "when the server goes away" do
    it "fails when the connection is lost, without waiting" do
      kill = ->(session : QUIC::Session) do
        session.accept_stream
        session.close(0x102)
      end
      with_raw_server(kill) do |client|
        error = expect_raises(QUIC::ConnectionError) { client.post("/", body: "abc") }
        error.reason.code.should eq 0x102
      end
    end

    it "repeats a request whose stream is above the ID of GOAWAY" do
      connections = 0
      bodies = [] of String
      act = ->(session : QUIC::Session) do
        first = (connections += 1) == 1
        control = Raw.open(session, 0, Raw.settings)
        while stream = session.accept_stream
          next unless stream.bidirectional?
          next control.write(Raw.frame(0x7, "\0")) if first
          bodies << Raw.read(stream).body
          stream.write(OK)
          stream.close_write
        end
      end
      with_raw_server(act, control: nil) do |client|
        # Even though part of the body was sent.
        body = "0123456789" * 30_000
        client.post("/", body: body).body.should eq "hello"
        bodies.should eq [body]
        connections.should eq 2
        # What was not a rewindable body cannot be sent again.
        connections = 0
        client.close
        expect_raises(IO::Error) { client.post("/", body: ProducerIO.new { Bytes.new(1000) }) }
        connections.should eq 1
      end
    end

    it "repeats it although the connection was closed right after GOAWAY" do
      connections = 0
      act = ->(session : QUIC::Session) do
        first = (connections += 1).odd?
        control = Raw.open(session, 0, Raw.settings)
        while stream = session.accept_stream
          next unless stream.bidirectional?
          if first
            # Takes a while to read.
            200.times { control.write(Raw.frame(0x21, "x")) }
            control.write(Raw.frame(0x7, "\0"))
            session.close(Code::NoError.value, drain: LIMIT)
          else
            stream.write(OK)
            stream.close_write
          end
        end
      end
      with_raw_server(act, control: nil) do |client|
        10.times do
          client.post("/", body: "abc").body.should eq "hello"
          client.close
        end
        connections.should eq 20
      end
    end

    it "lets requests below the ID of GOAWAY complete, and then closes the connection" do
      act = ->(session : QUIC::Session) do
        control = Raw.open(session, 0, Raw.settings)
        while stream = session.accept_stream
          next unless stream.bidirectional?
          control.write(Raw.frame(0x7, Raw.varint(stream.id + 4)))
          session.drain(LIMIT)
          stream.write(OK)
          stream.close_write
        end
      end
      with_raw_server(act, control: nil) do |client|
        3.times do
          connection = client.connection
          client.get("/").body.should eq "hello"
          connection.wait_closed(LIMIT).code.should eq Code::NoError.value
        end
      end
    end

    it "repeats rejected requests, but not for long" do
      attempts = 0
      act = ->(session : QUIC::Session) do
        while stream = session.accept_stream
          next unless stream.bidirectional?
          attempts += 1
          stream.reset(Code::RequestRejected.value)
          stream.stop_sending(Code::RequestRejected.value)
        end
      end
      with_raw_server(act) do |client|
        expect_raises(QUIC::Error) { client.post("/", body: "abc") }
        attempts.should eq 3
      end
    end

    it "repeats a rejected request elsewhere, as GOAWAY may be late" do
      connections = 0
      rejected = 0
      act = ->(session : QUIC::Session) do
        old = (connections += 1) == 1
        while stream = session.accept_stream
          next unless stream.bidirectional?
          if old
            rejected += 1
            stream.reset(Code::RequestRejected.value)
            stream.stop_sending(Code::RequestRejected.value)
          else
            stream.write(OK)
            stream.close_write
          end
        end
      end
      with_raw_server(act) do |client|
        client.post("/", body: "abc").body.should eq "hello"
        rejected.should eq 1
        connections.should eq 2
      end
    end

    it "does not repeat what may have been processed" do
      attempts = 0
      act = ->(session : QUIC::Session) do
        while stream = session.accept_stream
          next unless stream.bidirectional?
          attempts += 1
          stream.reset(Code::InternalError.value)
        end
      end
      with_raw_server(act) do |client|
        expect_raises(QUIC::StreamReset) { client.get("/") }
        attempts.should eq 1
      end
      attempts = 0
      close = ->(session : QUIC::Session) do
        while stream = session.accept_stream
          next unless stream.bidirectional?
          attempts += 1
          break session.close(Code::NoError.value)
        end
      end
      with_raw_server(close) do |client|
        expect_raises(QUIC::ConnectionError) { client.post("/", body: "abc") }
        attempts.should eq 1
      end
    end
  end

  it "waits when the server allows no more requests" do
    config = QUIC::Config.new
    config.max_streams_bidi = 2
    release = Channel(Nil).new
    answer = ->(stream : QUIC::Stream) do
      release.receive
      stream.write(OK)
      stream.close
    end
    server = QUIC::Server.new(Fixtures.server_context, config)
    server.handle("h3") do |session|
      Raw.open(session, 0, Raw.settings)
      while stream = session.accept_stream
        next unless stream.bidirectional?
        spawn(answer.call(stream))
      end
    end
    port = server.bind("127.0.0.1", 0).port
    spawn { server.listen }
    client = new_client(port)
    client.connection
    results = (0...10).map { in_fiber { client.get("/").body } }
    started = Atomic(Int32).new(0)
    client.before_request { started.add(1) }
    eventually { started.get == 10 }
    client.write_timeout = 50.milliseconds
    expect_raises(IO::TimeoutError) { client.get("/") }
    10.times { release.send(nil) }
    results.each { |result| receive(result).should eq "hello" }
    client.close
    server.close
  end

  it "does not send more headers than the server accepts" do
    with_raw_server(->(session : QUIC::Session) { serve_raw(session, ->(_path : String) { OK }, true) }, control: Raw.settings({6 => 500})) do |client|
      client.connection.peer_settings
      expect_raises(HTTP3::Error, "only 500 bytes") { client.get("/", HTTP::Headers{"X-A" => "b" * 500}) }
      client.get("/").body.should eq "hello"
    end
  end
end
