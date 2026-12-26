require "../spec_helper"

private def early_config : HTTP3::Config
  config = HTTP3::Config.new
  config.early_data = true
  config
end

# Whether requests were early data when their handlers began: `GET /a true`.
private class Recorder
  include HTTP::Handler

  getter seen = Channel(String).new(100)

  def initialize(&@respond : HTTP::Server::Context ->)
  end

  def self.new : self
    new { }
  end

  def call(context : HTTP::Server::Context) : Nil
    request = context.request.as(HTTP3::Server::Request)
    @seen.send("#{request.method} #{request.path} #{request.early_data?}")
    context.response.headers["X-Early"] = request.early_data?.to_s
    @respond.call(context)
  end
end

# Runs the block with a server at a certain *port*, unless it is 0.
private def serve(handler, config = early_config, *, port = 0, context = Fixtures.server_context, extensions = NO_EXTENSIONS, &)
  server = HTTP3::Server.new(context, handler, config: config, extensions: extensions)
  port = server.bind("127.0.0.1", port).port
  listening = in_fiber { server.listen }
  eventually { server.listening? }
  begin
    yield port, server
  ensure
    server.close(Time::Span::ZERO)
    receive(listening)
  end
end

# Connects, and closes the connection when there is a ticket for the next.
private def visit(client : HTTP3::Client) : Nil
  session = client.connection.session
  client.connection.peer_settings
  session.wait_session_ticket(LIMIT)
  client.close
end

# Runs the block with a client that was connected before, over a network that lets
# nothing of the server pass until `hold.close` is called.
private def with_held_client(handler, client_config = early_config, *, extensions = NO_EXTENSIONS, &)
  serve(handler, extensions: extensions) do |port|
    Network.open(port) do |network|
      client = new_client(network.port, config: client_config, extensions: extensions)
      visit(client)
      hold = Channel(Nil).new
      network.drop = ->(from_client : Bool, _data : Bytes) { !from_client && !hold.closed? }
      begin
        yield client, hold, network
      ensure
        client.close
      end
    end
  end
end

# The same without a client that knows what it may send: a session for early data.
private def with_held_session(handler, *, extensions = NO_EXTENSIONS, &)
  serve(handler, extensions: extensions) do |port|
    Network.open(port) do |network|
      config = QUIC::Config.new
      config.datagrams = true
      client = QUIC::Client.new(alpn: {"h3"}, tls: Fixtures.client_context, config: config)
      client.connect("127.0.0.1", network.port, &.wait_session_ticket(LIMIT))
      hold = Channel(Nil).new
      network.drop = ->(from_client : Bool, _data : Bytes) { !from_client && !hold.closed? }
      session = client.connect("127.0.0.1", network.port, early_data: true)
      begin
        session.established?.should be_false
        Raw.open(session, 0, Raw.settings({0x33 => 1}))
        yield session, hold
      ensure
        session.close
      end
    end
  end
end

private def send(session, content : Bytes) : QUIC::Stream
  stream = session.open_stream
  stream.write(content)
  stream.close_write
  stream
end

private def expect_nothing(channel, file = __FILE__, line = __LINE__) : Nil
  select
  when value = channel.receive
    fail "Unexpected: #{value}", file, line
  when timeout(50.milliseconds)
  end
end

describe "early data" do
  describe HTTP3::Client do
    it "sends safe requests before the handshake" do
      recorder = Recorder.new { |context| context.response.print context.request.query }
      with_held_client(recorder) do |client, hold|
        answers = {"GET", "HEAD", "OPTIONS"}.map { |method| in_fiber { client.exec(method, "/?#{method}") } }
        # They are handled although the client has got nothing yet.
        Array.new(3) { receive(recorder.seen) }.sort!.should eq ["GET / true", "HEAD / true", "OPTIONS / true"]
        hold.close
        answers.map { |answer| receive(answer).as(HTTP::Client::Response).body }.to_a.should eq ["GET", "", "OPTIONS"]
        client.connection.session.early_data_status.accepted?.should be_true
        client.get("/").headers["X-Early"].should eq "false"
        receive(recorder.seen).should eq "GET / false"
      end
    end

    it "sends other requests after the handshake" do
      recorder = Recorder.new
      with_held_client(recorder) do |client, hold|
        early = in_fiber { client.get("/early") }
        receive(recorder.seen).should eq "GET /early true"
        # On the same connection.
        others = [in_fiber { client.post("/", body: "x") }, in_fiber { client.delete("/") }, in_fiber { client.get("/", body: "x") }]
        expect_nothing(recorder.seen)
        hold.close
        Array.new(3) { receive(recorder.seen) }.sort!.should eq ["DELETE / false", "GET / false", "POST / false"]
        others.each { |answer| receive(answer).should be_a(HTTP::Client::Response) }
        receive(early).should be_a(HTTP::Client::Response)
      end
    end

    it "sends no early data unless it is configured" do
      recorder = Recorder.new
      with_held_client(recorder, HTTP3::Config.new) do |client, hold|
        answer = in_fiber { client.get("/") }
        expect_nothing(recorder.seen)
        hold.close
        receive(answer).as(HTTP::Client::Response).headers["X-Early"].should eq "false"
      end
    end

    it "does without if the server does not allow it" do
      recorder = Recorder.new
      serve(recorder, HTTP3::Config.new) do |port|
        client = new_client(port, config: early_config)
        visit(client)
        client.get("/").headers["X-Early"].should eq "false"
        client.connection.session.early_data_status.not_offered?.should be_true
        client.close
      end
    end

    it "sends requests again if the server rejects early data" do
      recorder = Recorder.new(&.response.print("." * 3000))
      # Another process, that does not have the keys of the first.
      port = serve(recorder, &.itself)
      client = new_client(port, config: early_config)
      5.times do
        serve(recorder, port: port) do
          answers = Array.new(4) { |i| in_fiber { client.get("/#{i}", HTTP::Headers{"X-Some" => "header"}) } }
          answers.each { |answer| receive(answer).as(HTTP::Client::Response).body.size.should eq 3000 }
          Array.new(4) { receive(recorder.seen) }.sort!.should eq Array.new(4) { |i| "GET /#{i} false" }
          # The connection works, with everything that depends on other streams.
          3.times { client.post("/", HTTP::Headers{"X-Some" => "header"}, body: "x").status_code.should eq 200 }
          3.times { receive(recorder.seen) }
          connection = client.connection
          connection.peer_settings.max_field_section_size.should_not be_nil
          connection.session.wait_session_ticket(LIMIT)
          expect_nothing(recorder.seen)
        end
      end
      client.close
    end

    it "does not confuse rejected requests with later ones that have the same ID" do
      recorder = Recorder.new { |context| context.response.headers["X-Some"] = "header" }
      port = serve(recorder, &.itself)
      client = new_client(port, config: early_config)
      serve(recorder, port: port) { visit(client) }
      serve(recorder, port: port) do
        connection = client.@connector.connection(LIMIT, early: true)
        rejected = connection.open_request(LIMIT).should_not be_nil
        connection.wait_settled(LIMIT)
        rejected.stream.rejected?.should be_true
        # Now there are dynamic tables.
        connection.peer_settings
        fields = HTTP3::RequestHead.new("GET", authority: "localhost", path: "/", scheme: "https", headers: HTTP::Headers{"X-Some" => "header"}).to_fields
        message = connection.open_request(LIMIT).should_not be_nil
        message.id.should eq rejected.id
        message.write_head(fields)
        message.finish
        receive(recorder.seen)
        # The response is on its way.
        rejected.cancel(HTTP3::ErrorCode::RequestCancelled)
        connection.close_request(rejected)
        connection.@requests[message.id].should be message
        HTTP3::ResponseHead.parse(message.read_head).status.code.should eq 200
        connection.close_request(message)
        3.times { client.get("/").status_code.should eq 200 }
        connection.closed?.should be_false
      end
      client.close
    end

    it "sends requests again if early data is rejected because the settings changed" do
      context = Fixtures.server_context
      recorder = Recorder.new
      client = nil
      port = 0
      statuses = {5000, 6000, 6000}.map do |size|
        config = early_config
        config.max_header_size = size
        serve(recorder, config, port: port, context: context) do |actual|
          port = actual
          client ||= new_client(port, config: early_config)
          client.get("/").status_code.should eq 200
          status = client.connection.session.early_data_status
          visit(client)
          status.to_s
        end
      end
      statuses.should eq({"NotOffered", "Rejected", "Accepted"})
      client.try(&.close)
    end

    it "sends requests again after the handshake if the server says that it is too early" do
      recorder = Recorder.new do |context|
        context.response.respond_with_status(425, "Too Early") if context.request.as(HTTP3::Server::Request).early_data?
      end
      with_held_client(recorder) do |client, hold|
        answer = in_fiber { client.get("/") }
        receive(recorder.seen).should eq "GET / true"
        hold.close
        receive(answer).as(HTTP::Client::Response).status_code.should eq 200
        receive(recorder.seen).should eq "GET / false"
      end
    end

    it "leaves that to the caller if it was early data for them, too" do
      recorder = Recorder.new(&.response.respond_with_status(425, "Too Early"))
      with_held_client(recorder) do |client, hold|
        answer = in_fiber { client.get("/", HTTP::Headers{"Early-Data" => "1"}) }
        receive(recorder.seen).should eq "GET / true"
        hold.close
        receive(answer).as(HTTP::Client::Response).status_code.should eq 425
        # Not early, so it is the last word.
        client.get("/").status_code.should eq 425
        receive(recorder.seen).should eq "GET / false"
        expect_nothing(recorder.seen)
      end
    end

    it "gives up after the connect timeout" do
      recorder = Recorder.new
      with_held_client(recorder) do |client, _hold|
        client.connect_timeout = 30.milliseconds
        expect_raises(IO::TimeoutError, "Connect timed out") { client.get("/") }
        expect_raises(IO::TimeoutError, "Connect timed out") { client.post("/", body: "x") }
      end
    end

    it "connects again if the server is gone" do
      recorder = Recorder.new
      port = serve(recorder, &.itself)
      config = early_config
      config.quic.handshake_timeout = 200.milliseconds
      client = new_client(port, config: config)
      serve(recorder, port: port) { visit(client) }
      # Fails twice: with early data, and without.
      expect_raises(QUIC::ConnectionError) { client.get("/") }
      serve(recorder, port: port) { client.get("/").status_code.should eq 200 }
      client.close
    end

    it "keeps to the limits that the server announced in the last connection" do
      config = early_config
      config.max_header_size = 1000
      recorder = Recorder.new
      serve(recorder, config) do |port|
        Network.open(port) do |network|
          client = new_client(network.port, config: early_config)
          visit(client)
          network.drop = ->(from_client : Bool, _data : Bytes) { !from_client }
          expect_raises(HTTP3::Error, "The peer accepts only 1000 bytes of headers") do
            client.get("/", HTTP::Headers{"X-Large" => "x" * 1000})
          end
          client.close
        end
      end
    end

    it "opens tunnels after the handshake" do
      toy = Toy.new
      with_held_client(Recorder.new, extensions: {toy}) do |client, hold|
        early = in_fiber { client.get("/") }
        connection = client.@connector.connection(LIMIT, early: true)
        connection.settled?.should be_false
        tunnel = in_fiber { connection.connect("toy", authority: "localhost", path: "/", check_settings: false) }
        stream = in_fiber { connection.open_stream(:unidirectional, Toy::STREAM_TYPE, timeout: LIMIT) }
        expect_nothing(tunnel)
        expect_nothing(stream)
        hold.close
        receive(tunnel).as(HTTP3::Tunnel).close
        receive(stream).as(QUIC::Stream).reset(0)
        receive(early)
      end
    end

    it "closes connections to servers that reduce their settings after they accepted early data" do
      first = true
      handler = ->(session : QUIC::Session) do
        Raw.open(session, 0, Raw.settings({0x06 => first ? 5000 : 4999}))
        first = false
        serve_raw(session, ->(_path : String) { Raw.headers({ {":status", "200"} }) }, true)
        session.wait_closed
        nil
      end
      config = QUIC::Config.new
      config.early_data = true
      server = QUIC::Server.new(Fixtures.server_context, config)
      server.handle("h3", &handler)
      port = server.bind("127.0.0.1", 0).port
      spawn { server.listen }
      client = new_client(port, config: early_config)
      visit(client)
      # Whether the response is read before the settings does not matter.
      in_fiber { client.get("/") }.receive
      client.@connector.@connection.should_not(be_nil).wait_closed(LIMIT).code.should eq HTTP3::ErrorCode::SettingsError.value
      client.close
      server.close
    end
  end

  describe HTTP3::Server do
    it "handles only safe requests before the handshake" do
      recorder = Recorder.new
      with_held_session(recorder) do |session, hold|
        post = send(session, Raw.post(path: "/post"))
        get = send(session, Raw.get("/get"))
        receive(recorder.seen).should eq "GET /get true"
        expect_nothing(recorder.seen)
        hold.close
        receive(recorder.seen).should eq "POST /post false"
        Raw.read(get)["x-early"]?.should eq "true"
        Raw.read(post)["x-early"]?.should eq "false"
      end
    end

    it "lets handlers wait until a request is certainly no replay" do
      recorder = Recorder.new do |context|
        request = context.request.as(HTTP3::Server::Request)
        request.wait_established
        context.response.print request.early_data?
      end
      with_held_session(recorder) do |session, hold|
        stream = send(session, Raw.get("/"))
        receive(recorder.seen).should eq "GET / true"
        hold.close
        Raw.read(stream).body.should eq "false"
        # Does not wait.
        Raw.read(send(session, Raw.get("/"))).body.should eq "false"
      end
    end

    it "gives nothing to extensions before the handshake" do
      toy = Toy.new
      with_held_session(Recorder.new, extensions: {toy}) do |session, hold|
        send(session, Raw.request({":protocol", "toy"}, changed: {":method" => "CONNECT".as(String?)}))
        send(session, Raw.join(Raw.varint(Toy::FRAME_TYPE), Raw.varint(0), "x".to_slice))
        Raw.open(session, Toy::STREAM_TYPE.to_i, Raw.varint(0))
        expect_nothing(toy.tunnels)
        expect_nothing(toy.streams)
        hold.close
        receive(toy.tunnels)
        Array.new(2) { receive(toy.streams)[0] }.sort!.should eq [Toy::FRAME_TYPE, Toy::STREAM_TYPE]
      end
    end

    it "does not accept early data by default" do
      HTTP3::Config.new.early_data?.should be_false
      serve(Recorder.new, HTTP3::Config.new) do |port|
        client = QUIC::Client.new(alpn: {"h3"}, tls: Fixtures.client_context)
        client.connect("127.0.0.1", port, &.wait_session_ticket(LIMIT).early_data?.should(be_false))
      end
    end
  end
end
