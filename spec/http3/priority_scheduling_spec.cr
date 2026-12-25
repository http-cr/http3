require "../spec_helper"

private SIZE = 3_000_000

# Requests "/low" and "/high", whose response has *size* bytes. Both wait until the block
# returns. Then returns how much of the first has arrived when the second is complete.
private def overtaken(low = Raw.get("/low"), high = Raw.get("/high"), handler = handler { }, *, size = SIZE, & : RawClient ->) : Int32
  arrived = Channel(Nil).new
  release = Channel(Nil).new
  both = handler do |context|
    handler.call(context)
    arrived.send(nil)
    release.receive?
    context.response.write(Bytes.new(context.request.path == "/high" ? size : SIZE))
  end
  with_server(both) do |port|
    config = QUIC::Config.new
    # Nothing but the server decides about the order.
    config.stream_window = config.max_stream_window = SIZE + 100_000
    config.connection_window = config.max_connection_window = SIZE * 2 + 200_000
    RawClient.open(port, config: config) do |client|
      streams = {low, high}.map { |content| client.send(content).tap { receive(arrived) } }
      yield client
      release.close
      count = Atomic(Int32).new(0)
      reading = in_fiber do
        buffer = Bytes.new(65_536)
        while (read = streams[0].read(buffer)) > 0
          count.add(read)
        end
      end
      Raw.read(streams[1]).body.bytesize.should eq size
      result = count.get
      receive(reading).should be_nil
      count.get.should be >= SIZE
      return result
    end
  end
  raise "BUG: unreachable"
end

private def prioritized(path, priority)
  Raw.get(path, {"priority", priority})
end

describe "Priorities of responses" do
  it "are those of the Priority header of the request" do
    overtaken(prioritized("/low", "u=5"), prioritized("/high", "u=1")) { }.should be < SIZE // 3
    overtaken(prioritized("/low", "u=1"), prioritized("/high", "u=5")) { }.should be > SIZE // 3 * 2
  end

  it "are shared evenly if the client says nothing" do
    overtaken(size: SIZE // 3) { }.should be_close(SIZE // 3, SIZE // 6)
  end

  it "are shared evenly if both are incremental" do
    overtaken(prioritized("/low", "i"), prioritized("/high", "i"), size: SIZE // 3) { }.should be_close(SIZE // 3, SIZE // 6)
  end

  it "can be changed by PRIORITY_UPDATE frames" do
    result = overtaken(prioritized("/low", "u=1"), prioritized("/high", "u=5")) do |client|
      client.control.write(Raw.frame(0xf0700, "\x04u=0"))
      client.session.drain(LIMIT)
      # Meanwhile the server has looked at it.
      sleep 20.milliseconds
    end
    result.should be < SIZE // 3
  end

  it "are kept if PRIORITY_UPDATE comes before the request" do
    seen = Channel(Int32).new(1)
    with_server(handler { |context| seen.send(context.request.as(HTTP3::Server::Request).priority.urgency) }) do |port|
      RawClient.open(port) do |client|
        client.control.write(Raw.frame(0xf0700, "\0u=6"))
        client.session.drain(LIMIT)
        sleep 20.milliseconds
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
    overtaken(handler: decide) { }.should be < SIZE // 3
  end
end
