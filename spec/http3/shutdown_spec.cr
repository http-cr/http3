require "../spec_helper"

private alias Code = HTTP3::ErrorCode

# The IDs of all GOAWAY frames of the server, until it closes the connection.
private def goaways(client : RawClient) : Channel(Array(UInt64) | Exception)
  in_fiber do
    ids = [] of UInt64
    while stream = client.session.accept_stream
      next unless HTTP3::Varint.read(stream) == 0
      begin
        while type = HTTP3::Varint.read?(stream)
          payload = Bytes.new(HTTP3::Varint.read(stream))
          stream.read_fully(payload)
          ids << HTTP3::Varint.read(IO::Memory.new(payload)) if type == 7
        end
      rescue QUIC::ConnectionError
      end
      break
    end
    ids
  end
end

# Passes a network that delays all but the first packet of the client until the channel
# is closed, so that no handshake completes.
private def hold_handshake(port, & : Network, Channel(Nil) ->) : Nil
  Network.open(port) do |network|
    release = Channel(Nil).new
    network.drop = ->(from_client : Bool, _data : Bytes) do
      release.receive? if from_client && network.forwarded > 0
      false
    end
    yield network, release
  ensure
    release.try(&.close)
  end
end

describe "HTTP3::Server#close" do
  it "completes requests in progress, and refuses others in a way that clients can repeat them" do
    requested = Channel(Nil).new
    release = Channel(Nil).new
    slow = handler do |context|
      requested.send(nil)
      release.receive
      context.response << "done"
    end
    with_server(slow) do |port, server|
      RawClient.open(port) do |client|
        ids = goaways(client)
        first = client.send(Raw.get("/"))
        receive(requested)
        closing = in_fiber { server.close }
        # Two GOAWAY frames, after which the ID is known.
        eventually { server.connections[0].going_away? }
        sleep 50.milliseconds
        late = client.send(Raw.get("/late"))
        Raw.reset_code(late).should eq Code::RequestRejected.value
        # New connections are refused too.
        expect_raises(QUIC::ConnectionError) { RawClient.open(port) { } }
        release.send(nil)
        Raw.read(first).body.should eq "done"
        receive(closing).should be_nil
        client.close_code.should eq Code::NoError.value
        receive(ids).should eq [(1_u64 << 62) - 4, 4]
      end
    end
  end

  it "does not disown requests that overtook others, and waits for those that are late" do
    requested = Channel(String).new
    release = Channel(Nil).new
    slow = handler do |context|
      requested.send(context.request.path)
      release.receive?
      context.response << context.request.path
    end
    with_server(slow) do |port, server|
      RawClient.open(port) do |client|
        ids = goaways(client)
        late, first, second = Array.new(3) { client.session.open_stream }
        # The last arrives first.
        {first => "/first", second => "/second"}.to_a.reverse_each do |stream, path|
          stream.write(Raw.get(path))
          stream.close_write
          receive(requested).should eq path
        end
        closing = in_fiber { server.close }
        eventually { server.connections[0].@goaway_id != nil }
        release.close
        Raw.read(first).body.should eq "/first"
        Raw.read(second).body.should eq "/second"
        late.write(Raw.get("/late"))
        late.close_write
        receive(requested).should eq "/late"
        Raw.read(late).body.should eq "/late"
        receive(closing).should be_nil
        receive(ids).should eq [(1_u64 << 62) - 4, 12]
      end
    end
  end

  it "does not cut off requests when called again, unless that has less time" do
    requested = Channel(Nil).new
    release = Channel(Nil).new
    slow = handler do |context|
      requested.send(nil)
      release.receive?
      context.response << "done"
    end
    with_client(slow) do |client, server|
      response = in_fiber { client.get("/").body }
      receive(requested)
      closing = in_fiber { server.close }
      eventually { server.closed? }
      again = in_fiber { server.close }
      # It would have closed the sockets by now.
      sleep 50.milliseconds
      release.send(nil)
      receive(response).should eq "done"
      receive(closing).should be_nil
      receive(again).should be_nil
    end
    with_client(slow) do |client, server|
      response = in_fiber { client.get("/").body }
      receive(requested)
      closing = in_fiber { server.close }
      eventually { server.closed? }
      server.close(10.milliseconds)
      receive(response).should be_a IO::Error
      receive(closing).should be_nil
      release.close
    end
  end

  it "says that no request was processed if there was none" do
    with_server(handler { }) do |port, server|
      RawClient.open(port) do |client|
        ids = goaways(client)
        eventually { server.connections.size == 1 }
        server.close
        receive(ids).should eq [(1_u64 << 62) - 4, 0]
      end
    end
  end

  it "does not wait longer than told" do
    release = Channel(Nil).new
    requested = Channel(Nil).new
    with_client(handler { |_|
      requested.send(nil)
      release.receive?
    }) do |client, server|
      response = in_fiber { client.post("/") }
      receive(requested)
      server.close(20.milliseconds)
      server.closed?.should be_true
      error = receive(response).as(QUIC::ConnectionError)
      error.reason.code.should eq Code::NoError.value
      release.close
    end
  end

  it "delivers responses that were just written" do
    data = random_bytes(3_000_000)
    with_client(handler(&.response.write(data))) do |client, server|
      client.get("/") do |response|
        closing = in_fiber { server.close }
        response.body_io.getb_to_end.should eq data
        receive(closing).should be_nil
      end
    end
  end

  it "lets clients go on with another server" do
    # As when a server is replaced by a new version.
    with_client(handler(&.response.print("old"))) do |client, server|
      client.get("/").body.should eq "old"
      port = client.port
      server.close
      replacement = HTTP3::Server.new(Fixtures.server_context, handler(&.response.print("new")))
      replacement.bind("127.0.0.1", port)
      spawn { replacement.listen }
      client.get("/").body.should eq "new"
      client.close
      replacement.close
    end
  end

  it "waits for handshakes, and tells those clients too that nothing was processed" do
    with_server(handler { }) do |port, server|
      hold_handshake(port) do |network, release|
        opened = in_fiber { RawClient.new(network.port, Raw.settings) }
        eventually { network.forwarded > 1 }
        closing = in_fiber { server.close }
        eventually { server.closed? }
        release.close
        client = receive(opened).as(RawClient)
        receive(goaways(client)).should eq [(1_u64 << 62) - 4, 0]
        client.close_code.should eq Code::NoError.value
        receive(closing).should be_nil
      end
    end
  end

  it "lets clients go on that are about to connect" do
    with_server(handler(&.response.print("old"))) do |port, server|
      hold_handshake(port) do |network, release|
        client = new_client(network.port)
        response = in_fiber { client.post("/", body: "x").body }
        eventually { network.forwarded > 1 }
        replacement = HTTP3::Server.new(Fixtures.server_context, handler(&.response.print("new")))
        network.server_port = replacement.bind("127.0.0.1", 0).port
        spawn { replacement.listen }
        server.close(Time::Span::ZERO)
        release.close
        receive(response).should eq "new"
        client.close
        replacement.close
      end
    end
  end

  it "does nothing the second time, and ends #listen" do
    server = HTTP3::Server.new(Fixtures.server_context, handler { })
    server.bind("127.0.0.1", 0)
    server.listening?.should be_false
    listening = in_fiber { server.listen }
    eventually { server.listening? }
    server.close
    server.close
    receive(listening).should be_nil
    server.listening?.should be_false
    expect_raises(QUIC::Error) { server.listen }
  end

  it "leaves no fibers" do
    with_server(handler { }) do |port, server|
      clients = Array.new(20) { new_client(port).tap(&.get("/")) }
      server.connections.size.should eq 20
      server.close
      server.connections.should be_empty
      clients.each(&.close)
    end
    expect_no_fibers
  end
end
