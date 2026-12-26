require "../spec_helper"

private alias Code = HTTP3::ErrorCode

# How many bytes the server may send at once.
private WINDOW = 1_000_000

private NOTHING = handler { }

# Requests "/low" and "/high", whose handlers wait until the block returns. Then returns
# which part of what the server sends first belongs to "/low".
#
# How fast the fibers of the handlers are does not matter: the server may not send anything
# until both responses are waiting to be sent.
private def share_of_low(low = Raw.get("/low"), high = Raw.get("/high"), handler = NOTHING, & : RawClient, HTTP3::Server ->) : Float64
  arrived, written = Channel(Nil).new, Channel(Nil).new
  release = Channel(Nil).new
  body = Bytes.new(WINDOW)
  both = handler do |context|
    if context.request.path == "/fill"
      2.times { context.response.write(body) }
      next
    end
    handler.call(context)
    arrived.send(nil)
    release.receive?
    context.response.write(body)
    context.response.flush
    written.send(nil)
  end
  server_config = HTTP3::Config.new
  server_config.quic.send_buffer_size = WINDOW * 2
  with_server(both, server_config) do |port, server|
    config = QUIC::Config.new
    config.stream_window = config.max_stream_window = WINDOW * 2
    config.connection_window = config.max_connection_window = WINDOW
    # So that nothing more may come before what is there was read.
    config.memory_limit = 0
    RawClient.open(port, config: config) do |client|
      fill = client.send(Raw.get("/fill"))
      eventually { client.session.synchronize { client.session.@promised == 0 } }
      streams = {low, high}.map { |content| client.send(content).tap { receive(arrived) } }
      yield client, server
      release.close
      2.times { receive(written) }
      # Makes room for others.
      fill.stop_sending(Code::RequestCancelled.value)
      sizes = {0_i64, 0_i64}
      eventually do
        sizes = client.session.synchronize { streams.map { |stream| stream.@incoming.bytesize } }
        sizes.sum > WINDOW - 10_000
      end
      return sizes[0] / sizes.sum
    end
  end
  raise "BUG: unreachable"
end

private def prioritized(path, priority)
  Raw.get(path, {"priority", priority})
end

describe "Priorities of responses" do
  it "are those of the Priority header of the request" do
    share_of_low(prioritized("/low", "u=5"), prioritized("/high", "u=1")) { }.should be < 0.05
    share_of_low(prioritized("/low", "u=1"), prioritized("/high", "u=5")) { }.should be > 0.95
  end

  it "are shared evenly if the client says nothing" do
    share_of_low { }.should be_close(0.5, 0.05)
  end

  it "are shared evenly if both are incremental" do
    share_of_low(prioritized("/low", "i"), prioritized("/high", "i")) { }.should be_close(0.5, 0.05)
  end

  it "can be changed by PRIORITY_UPDATE frames" do
    share = share_of_low(prioritized("/low", "u=1"), prioritized("/high", "u=5")) do |client, server|
      client.control.write(Raw.frame(0xf0700, "\x08u=0"))
      eventually { server.connections[0].@requests[8_u64].client_priority.urgency == 0 }
    end
    share.should be < 0.05
  end

  it "are kept if PRIORITY_UPDATE comes before the request" do
    seen = Channel(Int32).new(1)
    with_server(handler { |context| seen.send(context.request.as(HTTP3::Server::Request).priority.urgency) }) do |port, server|
      RawClient.open(port) do |client|
        client.control.write(Raw.frame(0xf0700, "\0u=6"))
        eventually { server.connections[0]?.try { |connection| connection.@early_priorities.has_key?(0_u64) } || false }
        client.request(Raw.get("/", {"priority", "u=2"}))
        receive(seen).should eq 6
        client.request(Raw.get("/", {"priority", "u=2"}))
        receive(seen).should eq 2
      end
    end
  end

  it "are up to the handler, whatever PRIORITY_UPDATE frames say" do
    decided, go = Channel(Nil).new, Channel(Nil).new
    results = Channel(QUIC::Priority).new(1)
    decide = handler do |context|
      response = context.response.as(HTTP3::Server::Response)
      response.priority = HTTP3::Priority.new(7)
      decided.send(nil)
      go.receive
      results.send(response.@message.stream.priority)
    end
    with_server(decide) do |port, server|
      RawClient.open(port) do |client|
        client.send(Raw.get("/"))
        receive(decided)
        client.control.write(Raw.frame(0xf0700, "\0u=0"))
        eventually { server.connections[0].@requests[0_u64].client_priority.urgency == 0 }
        go.send(nil)
        receive(results).should eq QUIC::Priority.new(7, incremental: false)
      end
    end
  end

  it "can be changed by handlers" do
    decide = handler do |context|
      response = context.response.as(HTTP3::Server::Response)
      if context.request.path == "/high"
        response.priority = HTTP3::Priority.new(0)
      else
        response.headers["Priority"] = "u=7"
      end
    end
    share_of_low(handler: decide) { }.should be < 0.05
  end
end
