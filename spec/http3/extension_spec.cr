require "../spec_helper"

private NOTHING = handler { }

# Has no use for any stream.
private class Picky < HTTP3::Extension
  def settings : Hash(UInt64, UInt64)
    {Toy::VERSION => 4_u64}
  end

  def frame_types : Enumerable(UInt64)
    {Toy::FRAME_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new
  end

  class Handler < HTTP3::Extension::Handler
    def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
      case stream.read_char
      when '1' then raise HTTP3::StreamError.new(0x1234_u64, "Not this one")
      when '2' then raise "Oops"
      else          raise HTTP3::ConnectionError.new(0x4321_u64, "Not at all")
      end
    end
  end
end

# Fails with *error*, or with what reading the stream raises.
private class Failing < HTTP3::Extension
  property error : Exception?
  # The streams that it reads.
  getter reading = Channel(Nil).new(1)

  def frame_types : Enumerable(UInt64)
    {Toy::FRAME_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new(self)
  end

  class Handler < HTTP3::Extension::Handler
    def initialize(@owner : Failing)
    end

    def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
      @owner.error.try { |error| raise error }
      @owner.reading.send(nil)
      stream.read_byte
    end
  end
end

# Shares connections with another.
private class Neighbour < Toy
  STREAM_TYPE = 0x55_u64
  FRAME_TYPE  = 0x42_u64

  def protocols : Enumerable(String)
    {"neighbour"}
  end

  def stream_types : Enumerable(UInt64)
    {STREAM_TYPE}
  end

  def frame_types : Enumerable(UInt64)
    {FRAME_TYPE}
  end
end

# Has a code of its own for frames in the wrong place.
private class Strict < HTTP3::Extension
  def frame_types : Enumerable(UInt64)
    {Toy::FRAME_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new
  end

  class Handler < HTTP3::Extension::Handler
    def misplaced_frame_error : HTTP3::ErrorCode | UInt64
      0x5678_u64
    end
  end
end

# Holds every stream until *release* is closed.
private class Busy < HTTP3::Extension
  getter started = Atomic(Int32).new(0)

  def initialize(@release : Channel(Nil))
  end

  def stream_types : Enumerable(UInt64)
    {Toy::STREAM_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new(self)
  end

  def hold(stream) : Nil
    @started.add(1)
    @release.receive?
    stream.close
  end

  class Handler < HTTP3::Extension::Handler
    def initialize(@busy : Busy)
    end

    def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
      @busy.hold(stream)
    end
  end
end

# Runs the block with a connection between extensions of both sides.
private def with_toys(server_toy = Toy.new, client_toy = Toy.new, handler = NOTHING, config = HTTP3::Config.new, client_config = HTTP3::Config.new, &)
  with_server(handler, config, extensions: {server_toy}) do |port, server|
    client = new_client(port, config: client_config, extensions: {client_toy})
    begin
      yield client, server
    ensure
      client.close
    end
  end
end

private def connect(client, path = "/", headers = HTTP::Headers.new) : HTTP3::Tunnel
  client.connection.connect("toy", authority: "localhost", path: path, headers: headers)
end

describe HTTP3::Extension do
  it "announces settings, and learns those of the peer" do
    with_toys do |client, server|
      settings = client.connection.peer_settings
      settings[Toy::VERSION]?.should eq 3
      settings.datagrams?.should be_true
      settings.connect_protocol?.should be_true
      settings = server.connections[0].peer_settings
      settings[Toy::VERSION]?.should eq 3
      settings.datagrams?.should be_true
      # Only servers have to say that.
      settings.connect_protocol?.should be_false
    end
  end

  it "does not tolerate contradictions" do
    expect_raises(ArgumentError, "Conflicting values for setting 0x7a7a") do
      HTTP3::Server.new(Fixtures.server_context, NOTHING, extensions: {Toy.new, Picky.new})
    end
  end

  it "takes over streams of CONNECT requests" do
    server_toy = Toy.new
    with_toys(server_toy) do |client|
      tunnel = connect(client, "/chat?room=1", headers: HTTP::Headers{"X-A" => "b"})
      response = tunnel.wait_accepted
      response.status.should eq HTTP::Status::OK
      response.headers["x-path"].should eq "/chat?room=1"
      tunnel << "Hello"
      tunnel.read_string(5).should eq "Hello"
      data = random_bytes(1_000_000)
      sent = in_fiber { tunnel.write(data) }
      received = Bytes.new(data.size)
      tunnel.read_fully(received)
      received.should eq data
      receive(sent).should be_nil
      # Requests go on as usual.
      client.get("/").status_code.should eq 200
      tunnel.close_write
      tunnel.gets_to_end.should eq ""
      tunnel.close
      tunnel.closed?.should be_true
      expect_raises(IO::Error, "Closed stream") { tunnel << "x" }
      # So that nothing is left when it is over.
      receive(server_toy.tunnels).id.should eq tunnel.id
    end
  end

  it "wraps the data of tunnels into DATA frames" do
    toy = Toy.new
    with_server(NOTHING, extensions: {toy}) do |port|
      RawClient.open(port) do |client|
        connect = [{":method", "CONNECT"}, {":protocol", "toy"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}]
        content = Raw.join(Raw.headers(connect), Raw.data("ab"), Raw.frame(0x21, "grease"), Raw.data("cd"))
        message = client.request(content)
        message.status.should eq "200"
        message.body.should eq "abcd"
        # There are no trailers in tunnels.
        client.send(Raw.join(Raw.headers(connect), Raw.data("ab"), Raw.headers([{"a", "b"}])))
        client.close_code.should eq HTTP3::ErrorCode::FrameUnexpected.value
      end
    end
  end

  it "refuses requests" do
    refuse = ->(request : HTTP3::ConnectRequest, _toy : Toy) do
      case request.head.path
      when "/raise"  then raise "Oops"
      when "/reset"  then raise HTTP3::StreamError.new(0x1234_u64, "Go away")
      when "/ignore" then nil
      when "/twice"
        request.refuse(:forbidden)
        expect_raises(HTTP3::Error, "answered already") { request.accept }
      else request.refuse(:forbidden, HTTP::Headers{"X-Why" => "no"}, "Not you")
      end
      nil
    end
    with_toys(Toy.new(respond: refuse)) do |client, server|
      tunnel = connect(client)
      error = expect_raises(HTTP3::TunnelRefusedError) { tunnel.wait_accepted }
      error.response.status.should eq HTTP::Status::FORBIDDEN
      error.response.headers["x-why"].should eq "no"
      expect_raises(HTTP3::TunnelRefusedError) { tunnel.read_byte }
      tunnel.close

      connect(client, "/twice").tap { |other| expect_raises(HTTP3::TunnelRefusedError) { other.wait_accepted } }.close
      connect(client, "/ignore").tap do |other|
        expect_raises(HTTP3::TunnelRefusedError) { other.wait_accepted }.response.status.should eq HTTP::Status::NOT_IMPLEMENTED
      end.close
      connect(client, "/raise").tap do |other|
        expect_raises(QUIC::StreamReset) { other.wait_accepted }.code.should eq HTTP3::ErrorCode::InternalError.value
      end.close
      connect(client, "/reset").tap do |other|
        expect_raises(QUIC::StreamReset) { other.wait_accepted }.code.should eq 0x1234
      end.close
      client.get("/").status_code.should eq 200
      # Nothing waits for their datagrams.
      eventually { server.connections[0].@datagrams.as(HTTP3::DatagramRouter).@queues.empty? }
    end
  end

  it "answers requests for unknown protocols, and only if it can be asked" do
    with_toys do |client|
      tunnel = client.connection.connect("websocket", authority: "localhost", path: "/")
      expect_raises(HTTP3::TunnelRefusedError) { tunnel.wait_accepted }.response.status.should eq HTTP::Status::NOT_IMPLEMENTED
      tunnel.close
    end
    with_client(NOTHING) do |client|
      expect_raises(HTTP3::Error, "does not support") { client.connection.connect("toy", authority: "localhost", path: "/") }
    end
  end

  it "tells both sides how a tunnel ends" do
    server_toy = Toy.new(respond: ->(request : HTTP3::ConnectRequest, toy : Toy) do
      tunnel = request.accept
      toy.tunnels.send(tunnel)
      tunnel.wait_closed
    end)
    with_toys(server_toy) do |client|
      tunnel = connect(client)
      other = receive(server_toy.tunnels)
      tunnel.wait_accepted
      # Only one direction at a time.
      other.reset(0x11)
      expect_raises(QUIC::StreamReset) { tunnel.read_byte }.code.should eq 0x11
      tunnel.reset(0x22)
      tunnel.close

      tunnel = connect(client)
      other = receive(server_toy.tunnels)
      tunnel.wait_accepted
      other.stop_sending(0x33)
      error = expect_raises(QUIC::StopSending) { loop { tunnel << "x"; sleep 1.millisecond } }
      error.code.should eq 0x33
      tunnel.close
    end
  end

  it "passes datagrams to the tunnel they are for" do
    server_toy = Toy.new
    # Without probes for larger packets, which could change the size meanwhile.
    client_config = HTTP3::Config.new
    client_config.quic.max_udp_payload_size = 1200
    with_toys(server_toy, client_config: client_config) do |client|
      tunnels = Array.new(3) { connect(client).tap(&.wait_accepted) }
      size = tunnels[0].max_datagram_size.should_not be_nil
      tunnels.each_with_index do |tunnel, index|
        tunnel.send_datagram("for #{index}".to_slice)
        tunnel.send_datagram?(Bytes.new(size, index.to_u8)).should be_true
      end
      tunnels.each_with_index do |tunnel, index|
        tunnel.receive_datagram(LIMIT).should eq "for #{index}".to_slice
        tunnel.receive_datagram(LIMIT).should eq Bytes.new(size, index.to_u8)
      end
      expect_raises(QUIC::DatagramError) { tunnels[0].send_datagram(Bytes.new(size + 1)) }
      expect_raises(IO::TimeoutError) { tunnels[0].receive_datagram(1.millisecond) }
      # Only the datagrams end.
      tunnels[2].close_datagrams
      tunnels[2].receive_datagram.should be_nil
      expect_raises(IO::Error, "Closed stream") { tunnels[2].send_datagram(Bytes[1]) }
      tunnels[2] << "still open"
      tunnels[2].read_string(10).should eq "still open"
      waiting = in_fiber { tunnels[1].receive_datagram }
      Fiber.yield
      tunnels[1].close
      receive(waiting).should be_nil
      tunnels.each(&.close)
    end
  end

  it "does not wait for sending a datagram when the tunnel is closed" do
    with_server(NOTHING, extensions: {Toy.new}) do |port|
      network = Network.new(port)
      client = new_client(network.port, extensions: {Toy.new})
      tunnel = connect(client)
      tunnel.wait_accepted
      network.drop = ->(_from_client : Bool, _data : Bytes) { true }
      expect_raises(IO::TimeoutError) { loop { tunnel.send_datagram(Bytes.new(1000), timeout: 50.milliseconds) } }
      sender = in_fiber { loop { tunnel.send_datagram(Bytes.new(1000)) } }
      session = client.connection.session
      eventually { session.synchronize { !session.@datagram_senders.empty? } }
      tunnel.close
      receive(sender).should(be_a(IO::Error)).message.should eq "Closed stream"
      client.connection.closed?.should be_false
      network.close
      client.close
    end
  end

  it "can pass datagrams to a block" do
    server_toy = Toy.new
    with_toys(server_toy) do |client|
      tunnel = connect(client)
      tunnel.wait_accepted
      received = Channel(String).new(10)
      tunnel.send_datagram("1".to_slice)
      eventually { !tunnel.@datagrams.as(HTTP3::DatagramQueue).@channel.@queue.as(Deque(Bytes)).empty? }
      tunnel.on_datagram do |data|
        received.send(String.new(data))
        raise "Oops"
      end
      # The exception harms nobody.
      {"2", "3"}.each { |text| tunnel.send_datagram(text.to_slice) }
      Array.new(3) { receive(received) }.should eq %w(1 2 3)
      tunnel.close
    end
    with_toys(client_toy: Toy.new(datagrams: false)) do |client|
      tunnel = connect(client)
      expect_raises(QUIC::DatagramError) { tunnel.on_datagram { } }
      tunnel.close
    end
  end

  it "keeps datagrams that arrive before the request" do
    toy = Toy.new
    with_server(NOTHING, extensions: {toy}) do |port|
      config = QUIC::Config.new
      config.datagrams = true
      RawClient.open(port, control: Raw.settings({0x33 => 1}), config: config) do |client|
        client.session.send_datagram(Raw.join(Raw.varint(0), "early".to_slice))
        client.session.drain(LIMIT)
        connect = [{":method", "CONNECT"}, {":protocol", "toy"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}]
        stream = client.send(Raw.headers(connect), fin: false)
        client.session.receive_datagram(LIMIT).should eq Raw.join(Raw.varint(0), "early".to_slice)
        stream.close
        # One that is for nothing at all.
        client.session.send_datagram(Bytes.empty)
        client.close_code.should eq HTTP3::ErrorCode::DatagramError.value
      end
    end
  end

  it "does not have datagrams unless both sides want them" do
    with_toys(client_toy: Toy.new(datagrams: false)) do |client|
      tunnel = connect(client)
      tunnel.wait_accepted
      tunnel.max_datagram_size.should be_nil
      expect_raises(QUIC::DatagramError) { tunnel.send_datagram("x".to_slice) }
      expect_raises(QUIC::DatagramError) { tunnel.receive_datagram }
      tunnel.close
    end
  end

  it "gets streams of its types, from either side" do
    server_toy, client_toy = Toy.new, Toy.new
    with_toys(server_toy, client_toy) do |client, server|
      tunnel = connect(client)
      tunnel.wait_accepted
      {
        {client.connection, server_toy},
        {server.connections[0], client_toy},
      }.each do |connection, toy|
        { {QUIC::StreamKind::Unidirectional, Toy::STREAM_TYPE}, {QUIC::StreamKind::Bidirectional, Toy::FRAME_TYPE} }.each do |kind, type|
          stream = connection.open_stream(kind, type)
          HTTP3::Varint.write(stream, tunnel.id)
          stream << "raw"
          stream.close_write
          received_type, id, received = receive(toy.streams)
          received_type.should eq type
          id.should eq tunnel.id
          received.gets_to_end.should eq "raw"
          if kind.bidirectional?
            received << "answer"
            received.close
            stream.gets_to_end.should eq "answer"
          end
          received.close
          stream.close
        end
      end
      tunnel.close
      client.get("/").status_code.should eq 200
    end
  end

  it "closes streams that its handler fails for, and the connection if it says so" do
    with_server(NOTHING, extensions: {Picky.new}) do |port|
      RawClient.open(port) do |client|
        send = ->(content : String) { client.send(Raw.join(Raw.varint(Toy::FRAME_TYPE), content.to_slice), fin: false) }
        Raw.reset_code(send.call("1")).should eq 0x1234
        Raw.reset_code(send.call("2")).should eq HTTP3::ErrorCode::InternalError.value
        client.request(Raw.get("/")).status.should eq "200"
        send.call("3")
        client.close_code.should eq 0x4321
      end
    end
  end

  it "gets no more streams at a time than allowed, even if they are reset" do
    release = Channel(Nil).new
    extension = Busy.new(release)
    with_server(NOTHING, extensions: {extension}) do |port, server|
      RawClient.open(port) do |client|
        limit = server.config.quic.max_streams_uni
        streams = (0...limit * 2).map do |index|
          stream = Raw.open(client.session, Toy::STREAM_TYPE.to_i, "x".to_slice)
          client.session.drain(LIMIT)
          # Makes room, as far as the transport is concerned.
          stream.reset(0) if index < limit
          stream
        end
        eventually { streams.last.stop_code == HTTP3::ErrorCode::ExcessiveLoad.value }
        extension.started.get.should be <= limit
        release.close
        client.request(Raw.get("/")).status.should eq "200"
      end
    end
  end

  it "gets all streams that the peer opens at once, however few requests are handled at a time" do
    toy = Toy.new
    config = HTTP3::Config.new
    config.max_concurrent_requests = 2
    config.quic.max_streams_bidi = 50
    with_server(NOTHING, config, extensions: {toy}) do |port|
      RawClient.open(port) do |client|
        # Together, so that they arrive before any was looked at.
        streams = Array.new(50) { client.session.open_stream(timeout: LIMIT) }
        streams.each_with_index { |stream, index| stream.write(Raw.join(Raw.varint(Toy::FRAME_TYPE), Raw.varint(index))) }
        Array.new(50) { receive(toy.streams)[1] }.sort!.should eq (0_u64...50_u64).to_a
      end
    end
  end

  it "makes the peer wait until streams are released that are over, if it holds them" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 4
    # With the control stream.
    config.quic.max_streams_uni = 5
    {true, false}.each do |hold|
      toy = Toy.new(hold_streams: hold)
      with_server(NOTHING, config, extensions: {toy}) do |port|
        RawClient.open(port) do |client|
          { {QUIC::StreamKind::Bidirectional, Toy::FRAME_TYPE}, {QUIC::StreamKind::Unidirectional, Toy::STREAM_TYPE} }.each do |kind, type|
            taken = Array.new(4) do
              client.session.open_stream(kind, timeout: LIMIT) { |stream| stream.write(Raw.join(Raw.varint(type), Raw.varint(1))) }
              stream = receive(toy.streams)[2]
              stream.gets_to_end.should eq ""
              stream.close_write if kind.bidirectional?
              stream
            end
            eventually { taken.all?(&.@over) }
            if hold
              client.session.drain(LIMIT)
              client.session.open_stream?(kind).should be_nil
              taken.each(&.release)
            end
            client.session.open_stream(kind, timeout: LIMIT).close
          end
        end
      end
    end
  end

  it "holds no streams but its own" do
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 2
    config.quic.max_streams_uni = 4
    with_server(NOTHING, config, extensions: {Toy.new(hold_streams: true)}) do |port|
      RawClient.open(port) do |client|
        10.times do
          client.session.open_stream(timeout: LIMIT) do |stream|
            stream.write(Raw.get("/"))
            stream.close_write
            Raw.read(stream).status.should eq "200"
          end
          # Of an unknown type, and without one.
          client.session.open_stream(:unidirectional, timeout: LIMIT, &.write(Raw.varint(0x21)))
          client.session.open_stream(:unidirectional, timeout: LIMIT).close
        end
      end
    end
  end

  it "holds no streams of other extensions" do
    use = ->(session : QUIC::Session, neighbour : Neighbour, count : Int32) do
      { {QUIC::StreamKind::Bidirectional, Neighbour::FRAME_TYPE}, {QUIC::StreamKind::Unidirectional, Neighbour::STREAM_TYPE} }.each do |kind, type|
        count.times do
          session.open_stream(kind, timeout: LIMIT) { |stream| stream.write(Raw.join(Raw.varint(type), Raw.varint(1))) }
          stream = receive(neighbour.streams)[2]
          stream.gets_to_end.should eq ""
          # But it does not close it.
          stream.close_write if kind.bidirectional?
        end
      end
    end
    config = HTTP3::Config.new
    config.quic.max_streams_bidi = 2
    config.quic.max_streams_uni = 4
    neighbour = Neighbour.new
    with_server(NOTHING, config, extensions: {Toy.new(hold_streams: true), neighbour}) do |port|
      RawClient.open(port) { |client| use.call(client.session, neighbour, 10) }
    end
    # The same in a client, which has the default limits.
    sessions, neighbour = Channel(QUIC::Session).new(1), Neighbour.new
    with_raw_server(->(session : QUIC::Session) { sessions.send(session) }, extensions: {Toy.new(hold_streams: true), neighbour}) do |client|
      client.connection
      use.call(receive(sessions), neighbour, 150)
    end
  end

  it "learns only once that the connection goes away" do
    toy = Toy.new
    control = Raw.join(Raw.settings, Raw.frame(7, Raw.varint(8)), Raw.frame(7, Raw.varint(4)))
    with_raw_server(->(_session : QUIC::Session) { }, control: control, extensions: {toy}) do |client|
      client.connection
      receive(toy.events).should eq "going away"
      receive(toy.events).should eq "closed #{HTTP3::ErrorCode::NoError.value}"
    end
  end

  it "learns that the connection goes away and is over" do
    server_toy, client_toy = Toy.new, Toy.new
    with_toys(server_toy, client_toy) do |client, server|
      tunnel = connect(client)
      tunnel.wait_accepted
      closing = in_fiber { server.close(LIMIT) }
      receive(server_toy.events).should eq "going away"
      receive(client_toy.events).should eq "going away"
      # It still works.
      tunnel << "x"
      tunnel.read_byte.should eq 'x'.ord
      tunnel.close
      receive(closing).should be_nil
      receive(client_toy.events).should eq "closed #{HTTP3::ErrorCode::NoError.value}"
      receive(server_toy.events).should eq "closed #{HTTP3::ErrorCode::NoError.value}"
    end
  end

  it "finds the part of an extension that belongs to a connection" do
    with_toys do |client, server|
      connection = client.connection
      connection.extension(Toy::Handler).connection.should be connection
      client.get("/")
      server.connections[0].extension(Toy::Handler).connection.should be server.connections[0]
    end
    with_client(NOTHING) do |client|
      expect_raises(KeyError) { client.connection.extension(Toy::Handler) }
    end
  end

  it "does not find frames of its types anywhere but at the beginning" do
    with_server(handler(&.request.body.try(&.skip_to_end)), extensions: {Toy.new}) do |port|
      RawClient.open(port) do |client|
        client.send(Raw.join(Raw.post, Raw.frame(Toy::FRAME_TYPE.to_i, "x")))
        client.close_code.should eq HTTP3::ErrorCode::FrameUnexpected.value
      end
      # Unless the extension has other ideas.
      with_server(handler(&.request.body.try(&.skip_to_end)), extensions: {Strict.new}) do |other_port|
        RawClient.open(other_port) do |client|
          client.send(Raw.join(Raw.post, Raw.frame(Toy::FRAME_TYPE.to_i, "x")))
          client.close_code.should eq 0x5678
        end
      end
    end
  end

  it "decides itself what tells that a server supports it, if it wants to" do
    # The server does not announce the setting of RFC 8441.
    toy = Toy.new
    with_raw_server(->(session : QUIC::Session) {
      while stream = session.accept_stream
        next unless stream.bidirectional?
        stream.write(Raw.headers([{":status", "200"}]))
      end
    }, extensions: {toy}) do |client|
      expect_raises(HTTP3::Error, "does not support") { connect(client) }
      tunnel = client.connection.connect("toy", authority: "localhost", path: "/", check_settings: false)
      tunnel.wait_accepted.status.should eq HTTP::Status::OK
      tunnel.close
    end
  end

  it "counts datagrams that are dropped" do
    config = HTTP3::Config.new
    config.datagram_queue = 2
    toy = Toy.new(respond: ->(request : HTTP3::ConnectRequest, echo : Toy) do
      tunnel = request.accept
      echo.tunnels.send(tunnel)
      tunnel.wait_closed
    end)
    with_toys(toy, config: config) do |client, server|
      tunnel = connect(client)
      other = receive(toy.tunnels)
      5.times { tunnel.send_datagram("x".to_slice) }
      eventually { other.dropped_datagrams == 3 }
      server.connections[0].dropped_datagrams.should eq 3
      tunnel.dropped_datagrams.should eq 0
      tunnel.close
    end
  end

  it "logs errors that have nothing to do with its stream" do
    failing = Failing.new
    with_server(NOTHING, extensions: {failing}) do |port|
      RawClient.open(port) do |client|
        Log.capture("http3", :debug) do |logs|
          failing.error = QUIC::StreamReset.new(5)
          stream = client.send(Raw.varint(Toy::FRAME_TYPE), fin: false)
          Raw.reset_code(stream).should eq HTTP3::ErrorCode::InternalError.value
          logs.check(:error, /Unhandled exception in Failing/)
          # This one is about the stream.
          failing.error = nil
          stream = client.send(Raw.varint(Toy::FRAME_TYPE), fin: false)
          receive(failing.reading)
          stream.reset(5)
          stream.read_timeout = LIMIT
          expect_raises(QUIC::StreamReset) { stream.read_byte }
          logs.check(:debug, /gives up on a stream/)
        end
      end
    end
  end

  it "releases a tunnel once, however many fibers close it" do
    with_toys do |client|
      tunnel = connect(client)
      tunnel.wait_accepted
      WaitGroup.wait { |group| 10.times { group.spawn { tunnel.close } } }
      tunnel.closed?.should be_true
      client.connection.@active.should eq 0
    end
  end
end
