require "../../spec/support/network"
require "./measure"

# Replaces a server by another again and again, on a network that loses and reorders
# packets, while clients keep sending requests. Each request must be processed exactly
# once, and get its response.
class Handover
  CLIENTS             = 8
  REQUESTS_PER_CLIENT = 4

  # How many requests were answered.
  getter answered = Atomic(Int32).new(0)

  @processed = {} of String => Int32
  @processed_mutex = Sync::Mutex.new
  @sent = Atomic(Int32).new(0)
  @network : Network
  @server : HTTP3::Server

  def initialize
    @server = start
    @network = Network.new(@server.addresses[0].port, seed: 1)
    @network.loss = 0.02
    @network.reordering = 0.05
  end

  private def start : HTTP3::Server
    server = HTTP3::Server.new(Fixtures.server_context) do |context|
      id = context.request.path
      @processed_mutex.synchronize { @processed[id] = @processed.fetch(id, 0) + 1 }
      # So that some are always in progress.
      sleep Random.rand(10).milliseconds
      context.request.body.try(&.skip_to_end)
      context.response.print id
    end
    server.bind("127.0.0.1", 0)
    spawn { server.listen }
    server
  end

  # Replaces the server *times* times.
  def run(times : Int32) : Nil
    finished = Atomic(Bool).new(false)
    failures = Channel(String).new(CLIENTS * REQUESTS_PER_CLIENT)
    group = WaitGroup.new(CLIENTS * REQUESTS_PER_CLIENT)
    clients = Array.new(CLIENTS) { Tools.client(@network.port) }
    clients.each do |client|
      REQUESTS_PER_CLIENT.times do
        spawn do
          until finished.get
            request(client)
          end
        rescue error
          failures.send(error.inspect_with_backtrace)
        ensure
          group.done
        end
      end
    end
    times.times do
      sleep 50.milliseconds
      replace
    end
    finished.set(true)
    group.wait
    clients.each(&.close)
    @network.close
    @server.close
    select
    when failure = failures.receive
      abort "FAILED: a request got no response: #{failure}"
    else
    end
    check
  end

  private def request(client) : Nil
    id = "/#{@sent.add(1)}"
    raise "Wrong response" unless post(client, id).body == id
    @answered.add(1)
  end

  # Clients do not notice that a server is gone if the packet that says so is lost while
  # they connect.
  private def post(client, id) : HTTP::Client::Response
    loop do
      return client.post(id, body: "x" * 1000)
    rescue error : QUIC::ConnectionError
      raise error unless error.reason.kind.handshake_timeout?
    end
  end

  private def replace : Nil
    old, @server = @server, start
    @network.server_port = @server.addresses[0].port
    old.close
  end

  private def check : Nil
    abort "FAILED: #{@processed.size} requests were processed, but #{@answered.get} answered" if @processed.size != @answered.get
    repeated = @processed.count { |_, count| count > 1 }
    abort "FAILED: #{repeated} requests were processed more than once" if repeated > 0
    abort "FAILED: no packets were lost" if @network.dropped == 0
  end
end
