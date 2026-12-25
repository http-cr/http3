# Measures requests per second, latency, throughput, memory and idle CPU time over
# the loopback interface:
#
#     crystal build --release tools/benchmark.cr && ./benchmark [--smoke]
#
# Client and server share one thread, so each does about half of the work. With
# --smoke, everything is done once and briefly, to see that it works.
require "wait_group"
require "./support/service"
require "./support/measure"

module Benchmark
  SMOKE = !ARGV.delete("--smoke").nil?

  def self.report(name : String, value : String) : Nil
    puts "#{name.ljust(42)} #{value}"
  end

  # Makes *count* small requests, *concurrency* at a time on each connection.
  def self.requests(port, connections, concurrency, count = SMOKE ? 500 : 30_000) : Nil
    clients = Array.new(connections) { Tools.client(port).tap(&.connection) }
    best, cost = 0.0, 0.0
    (SMOKE ? 1 : 3).times do
      remaining = Atomic(Int32).new(count)
      cpu, start = Tools.cpu_time, Time.instant
      WaitGroup.wait do |group|
        clients.each do |client|
          concurrency.times do
            group.spawn do
              while remaining.sub(1) > 0
                raise "Failed request" unless client.get("/bytes/100").body.bytesize == 100
              end
            end
          end
        end
      end
      rate = count / (Time.instant - start).total_seconds
      best, cost = rate, (Tools.cpu_time - cpu).total_microseconds / count if rate > best
    end
    report "requests, #{connections} x #{concurrency} at a time", "#{best.round.to_i}/s, #{cost.round.to_i} us of CPU time for both sides"
    clients.each(&.close)
  end

  def self.latency(port, name) : Nil
    client = Tools.client(port)
    client.get("/bytes/100")
    times = Array.new(SMOKE ? 50 : 5000) { Time.measure { client.get("/bytes/100") } }
    times.sort!
    report "latency #{name}", "p50 #{times[times.size // 2].total_microseconds.round.to_i} us, p99 #{times[times.size * 99 // 100].total_microseconds.round.to_i} us"
    client.close
  end

  def self.throughput(port) : Nil
    total = SMOKE ? 20_000_000_i64 : 1_000_000_000_i64
    client = Tools.client(port)
    buffer = Bytes.new(65_536)
    {"download", "upload"}.each do |direction|
      best, cost = 0.0, 0.0
      (SMOKE ? 1 : 3).times do
        cpu, start = Tools.cpu_time, Time.instant
        if direction == "download"
          received = 0_i64
          client.get("/bytes/#{total}") do |response|
            while (size = response.body_io.read(buffer)) > 0
              received += size
            end
          end
          raise "Lost data" unless received == total
        else
          raise "Lost data" unless client.post("/size", body: Service::Content.new(total)).body == total.to_s
        end
        rate = total / (Time.instant - start).total_seconds
        best, cost = rate, total / (Tools.cpu_time - cpu).total_seconds if rate > best
      end
      report direction, "#{(best / 1_000_000).round.to_i} MB/s, #{(cost / 1_000_000).round.to_i} MB per second of CPU time"
    end
    client.close
  end

  # Both ends of idle connections, but not the TLS contexts of the clients, which hold
  # the certificates of all authorities that the system knows.
  def self.idle(port) : Nil
    Tools.wait_until("fibers end") { Tools.fibers == 1 }
    targets = SMOKE ? {1, 10} : {1, 100, 500}
    unconnected = Array.new(targets.last) { Tools.client(port) }
    resident = Tools.resident
    native, collected = Tools.memory
    clients = [] of HTTP3::Client
    targets.each do |target|
      (target - clients.size).times { clients << unconnected.pop.tap(&.get("/bytes/100")) }
      sleep 1.second
      cpu = Tools.cpu_time
      seconds = SMOKE ? 1 : 5
      sleep seconds.seconds
      report "CPU time beside #{target} idle", "#{((Tools.cpu_time - cpu).total_seconds / seconds * 100).round(2)}%"
      latency(port, "beside #{target} idle")
    end
    native_after, collected_after = Tools.memory
    report "memory per connection, both sides",
      "#{(native_after - native) // clients.size // 1000} KB of C heap, #{(collected_after - collected) // clients.size // 1000} KB of garbage collected heap, " \
      "#{(Tools.resident - resident) // clients.size // 1000} KB resident"
    clients.each(&.close)
  end
end

# Like `/digest`, but does not measure SHA-256.
class Size
  include HTTP::Handler

  def call(context : HTTP::Server::Context) : Nil
    return call_next(context) unless context.request.path == "/size"
    size = 0_i64
    if body = context.request.body
      buffer = Bytes.new(65_536)
      while (count = body.read(buffer)) > 0
        size += count
      end
    end
    context.response.print size
  end
end

server = HTTP3::Server.new(Fixtures.server_context, [Size.new, Service.new])
port = server.bind("127.0.0.1", 0).port
spawn { server.listen }

puts "Crystal #{Crystal::VERSION}, ngtcp2 #{Ngtcp2.library_version}"
Benchmark.requests(port, 1, 1)
Benchmark.requests(port, 1, 45)
Benchmark.requests(port, 10, 10)
Benchmark.throughput(port)
Benchmark.idle(port)
server.close
