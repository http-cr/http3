# Opens, uses and closes thousands of connections, moves large bodies, and replaces
# servers while clients are at work on a bad network. Fails if data is damaged, memory,
# fibers or sockets are not returned, or requests are lost or processed twice:
#
#     soak [CONNECTIONS [THREADS [CONCURRENCY]]]
#
# With more than one thread this also looks for races.
require "wait_group"
require "./support/service"
require "./support/measure"
require "./support/handover"

connections = (ARGV[0]? || 2000).to_i
threads = (ARGV[1]? || 4).to_i
concurrency = (ARGV[2]? || 50).to_i
unless connections >= 1000 && threads > 0 && concurrency > 0
  abort "usage: soak [CONNECTIONS [THREADS [CONCURRENCY]]]"
end

class Soak
  LARGE  = 100_000_000_i64
  SMALL  =     200_000_i64
  DIGEST = Service.digest(Service::Content.new(SMALL))

  # Lets clients wait before it looks at the body of requests that ask for it.
  private class Hesitant
    include HTTP::Handler

    def call(context : HTTP::Server::Context) : Nil
      sleep 50.milliseconds if context.request.headers["X-Hesitate"]?
      call_next(context)
    end
  end

  # How often each kind of use was completed.
  getter counts = Array(Int32).new(9, 0)
  @counts_mutex = Sync::Mutex.new
  @port : Int32

  def initialize
    handlers = {Hesitant.new, Service.new}.map(&.as(HTTP::Handler)).to_a
    @server = HTTP3::Server.new(Fixtures.server_context, handlers, extensions: {Service::Echo.new})
    @port = @server.bind("127.0.0.1", 0).port
    # Clients with contexts of their own would hold all authorities of the system.
    @quic = QUIC::Client.new(alpn: {HTTP3::ALPN}, tls: Fixtures.client_context)
    spawn { @server.listen }
  end

  private def client : HTTP3::Client
    HTTP3::Client.new("127.0.0.1", @port, Fixtures.client_context, extensions: {Service::Echo.new}).tap do |client|
      client.connect_timeout = client.read_timeout = client.write_timeout = 1.minute
      client.compress = false
    end
  end

  private def check(what, passed) : Nil
    raise "Wrong result: #{what}" unless passed
  end

  # Connects, again if necessary: on Linux the buffers of sockets are so small that many
  # packets are lost, and sometimes all of a handshake.
  private def persist(&)
    attempts = 0
    loop do
      return yield
    rescue error : QUIC::ConnectionError
      raise error unless error.reason.kind.handshake_timeout? && (attempts += 1) < 5
    end
  end

  # Uses a connection in a way that depends on *kind*.
  private def use(client, kind) : Nil
    persist { client.connection }
    check "GET", client.get("/bytes/1000").body.bytesize == 1000
    case kind
    when 0 then check "download", client.get("/bytes/#{SMALL}") { |response| Service.digest(response.body_io) } == DIGEST
    when 1 then check "upload", client.post("/digest", body: Service::Content.new(SMALL)).body == DIGEST
    when 2 then parallel(client)
    when 3
      # Leaves in the middle of a response.
      client.get("/bytes/10000000", &.body_io.read_byte)
    when 4 then give_up(client)
    when 5 then tunnel(client)
    when 6 then abuse
    when 7 then close_early(client)
    when 8 then ignore_bodies(client)
    end
    @counts_mutex.synchronize { @counts[kind] += 1 }
  end

  # Notices halfway that a request was wrong.
  private def give_up(client) : Nil
    client.post("/digest", HTTP::Headers{"Content-Length" => "5"}, Service::Content.new(SMALL))
    raise "It worked"
  rescue ArgumentError
  end

  # Closes the client while others are at work.
  private def close_early(client) : Nil
    group = WaitGroup.new(5)
    5.times do
      spawn do
        client.get("/bytes/1000000")
      rescue IO::Error
      ensure
        group.done
      end
    end
    Fiber.yield
    client.close
    group.wait
  end

  # Neither responses that this side does not read, nor requests that the server does
  # not read, may hold up others.
  private def ignore_bodies(client) : Nil
    release = Channel(Nil).new
    begun = WaitGroup.new(6)
    finished = WaitGroup.new(12)
    failures = Atomic(Int32).new(0)
    6.times do
      spawn do
        passed = client.get("/bytes/#{SMALL * 2}") do |response|
          begun.done
          release.receive?
          Service.digest(response.body_io).starts_with?("#{SMALL * 2} ")
        end
        failures.add(1) unless passed
      rescue IO::Error
        failures.add(1)
      ensure
        finished.done
      end
      spawn do
        reply = client.post("/digest", HTTP::Headers{"X-Hesitate" => "1"}, Service::Content.new(SMALL * 2)).body
        failures.add(1) unless reply.starts_with?("#{SMALL * 2} ")
      rescue IO::Error
        failures.add(1)
      ensure
        finished.done
      end
    end
    begun.wait
    check "GET next to unread bodies", client.get("/bytes/#{SMALL}").body.bytesize == SMALL
    release.close
    finished.wait
    check "unread bodies", failures.get == 0
  end

  private def parallel(client) : Nil
    failures = Atomic(Int32).new(0)
    WaitGroup.wait do |group|
      20.times do |index|
        group.spawn do
          reply = client.post("/echo", HTTP::Headers{"X-Index" => index.to_s}, "#{index}" * 1000).body
          failures.add(1) unless reply == "#{index}" * 1000
        rescue IO::Error
          failures.add(1)
        end
      end
    end
    check "parallel requests", failures.get == 0
  end

  private def tunnel(client) : Nil
    tunnel = client.connection.connect("echo", authority: "localhost", path: "/")
    tunnel << "hello"
    tunnel.send_datagram?("x".to_slice)
    check "tunnel", tunnel.read_string(5) == "hello"
  ensure
    tunnel.try(&.close)
  end

  # Resets requests, sends incomplete ones, and disappears.
  private def abuse : Nil
    session = persist { @quic.connect("127.0.0.1", @port) }
    50.times do |index|
      stream = session.open_stream(timeout: 1.minute)
      stream.write(Bytes[1, 0x20, 0, 0])
      stream.reset(0x10c) if index.even?
      stream.close if index % 4 == 0
    rescue QUIC::StopSending
    end
  ensure
    session.try(&.close)
  end

  # Makes *count* connections, *concurrency* at a time.
  def run(count : Int32, concurrency : Int32, clients : Channel(HTTP3::Client)) : Nil
    used = Atomic(Int32).new(0)
    errors = Channel(Exception).new(concurrency)
    WaitGroup.wait do |group|
      concurrency.times do
        group.spawn do
          while (index = used.add(1)) < count
            client = clients.receive
            use(client, index % 9)
            client.close
            clients.send(client)
          end
        rescue error
          errors.send(error)
        end
      end
    end
    select
    when error = errors.receive
      raise error
    else
    end
    settle
  end

  # Clients that can connect any number of times.
  def clients(count : Int32) : Channel(HTTP3::Client)
    Channel(HTTP3::Client).new(count).tap { |clients| count.times { clients.send(client) } }
  end

  # Moves a large body in both directions, and returns how much the resident memory
  # grew meanwhile.
  def large : Int64
    before = most = Tools.resident
    finished = Channel(Nil).new
    client = self.client
    spawn do
      until finished.closed?
        most = Math.max(most, Tools.resident)
        sleep 20.milliseconds
      end
    end
    digest = Service.digest(Service::Content.new(LARGE))
    check "large upload", client.post("/digest", body: Service::Content.new(LARGE)).body == digest
    check "large download", client.get("/bytes/#{LARGE}") { |response| Service.digest(response.body_io) } == digest
    finished.close
    client.close
    settle
    most - before
  end

  # Waits until nothing is left of the connections.
  private def settle : Nil
    Tools.wait_until("connections of the server end") { @server.connections.empty? }
    Tools.wait_until("fibers end") { Tools.fibers == 1 }
    used = @server.@quic.@endpoint.try(&.budget.used)
    abort "FAILED: #{used} bytes of the shared memory are taken" unless used == 0
  end

  def close : Nil
    @server.close
  end
end

Log.setup(:error)
Tools.use_threads(threads)

handover = Handover.new
handover.run(connections // 50)
puts "#{connections // 50} servers replaced: #{handover.answered.get} requests, each processed once"
Tools.wait_until("fibers of the servers end") { Tools.fibers == 0 }

soak = Soak.new
growth = soak.large
puts "#{Soak::LARGE // 1_000_000} MB up and down: resident memory grew by #{growth // 1_000_000} MB"
abort "FAILED: large bodies are held in memory" if growth > Soak::LARGE // 2

clients = soak.clients(concurrency)
# Fills caches, and lets the pools of fiber stacks grow.
soak.run(connections // 2, concurrency, clients)
native, collected = Tools.memory
resident, sockets = Tools.resident, Tools.sockets
start = Time.instant
soak.run(connections, concurrency, clients)
elapsed = Time.instant - start
native_after, collected_after = Tools.memory
resident_after, sockets_after = Tools.resident, Tools.sockets

native_growth = (native_after - native) // connections
collected_growth = (collected_after - collected) // connections
puts "#{connections} connections, #{concurrency} at a time in #{threads} threads, in #{elapsed.total_seconds.round(1)} s"
puts "uses of each kind: #{soak.counts.join(", ")}"
puts "growth per connection: #{native_growth} bytes of C heap, #{collected_growth} bytes of garbage collected heap"
puts "resident memory: #{resident // 1_000_000} MB before, #{resident_after // 1_000_000} MB after"
puts "sockets: #{sockets} before, #{sockets_after} after"

abort "FAILED: some uses never happened" if soak.counts.any?(&.zero?)
abort "FAILED: sockets are left open" if sockets_after > sockets
# A leaked connection is more than 50 KB of C heap and 50 KB of garbage collected
# heap. The latter also has pools of packet buffers, and is so large that its size varies
# by some megabytes.
abort "FAILED: memory grows" if native_growth > 1000 || collected_growth > 1000 + 15_000_000 // connections
soak.close
Tools.wait_until("all fibers end") { Tools.fibers == 0 }
puts "PASSED"
