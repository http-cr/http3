# How long anything in a spec may take. Only failing specs wait that long.
LIMIT = 20.seconds

NO_EXTENSIONS = [] of HTTP3::Extension

# Runs the block with a server that calls *handler*.
def with_server(handler : HTTP::Handler | HTTP::Handler::HandlerProc, config = HTTP3::Config.new, *, extensions = NO_EXTENSIONS, &)
  server = HTTP3::Server.new(Fixtures.server_context, handler, config: config, extensions: extensions)
  port = server.bind("127.0.0.1", 0).port
  listening = Channel(Nil).new
  spawn do
    server.listen
  ensure
    listening.close
  end
  begin
    yield port, server
  ensure
    server.close(Time::Span::ZERO)
    listening.receive?
  end
end

def new_client(port, *, host = "127.0.0.1", config = HTTP3::Config.new, extensions = NO_EXTENSIONS) : HTTP3::Client
  client = HTTP3::Client.new(host, port, Fixtures.client_context, config: config, extensions: extensions)
  client.read_timeout = LIMIT
  client.write_timeout = LIMIT
  client.connect_timeout = LIMIT
  client
end

# Runs the block with a client of a server that calls *handler*.
def with_client(handler : HTTP::Handler | HTTP::Handler::HandlerProc, config = HTTP3::Config.new, *, client_config = HTTP3::Config.new, &)
  with_server(handler, config) do |port, server|
    client = new_client(port, config: client_config)
    begin
      yield client, server
    ensure
      client.close
    end
  end
end

# A handler from a block, for `with_server` and `with_client`.
def handler(&block : HTTP::Server::Context ->) : HTTP::Handler::HandlerProc
  block
end

# The *handlers*, and then the block.
def chain(*handlers : HTTP::Handler, &block : HTTP::Server::Context ->) : HTTP::Handler
  HTTP::Server.build_middleware(handlers.to_a.map(&.as(HTTP::Handler)), block)
end

# Receives from *channel*, but not forever.
def receive(channel : Channel(T), file = __FILE__, line = __LINE__) : T forall T
  select
  when value = channel.receive
    value
  when timeout(LIMIT)
    fail "Nothing happened", file, line
  end
end

# Waits until *channel* is closed.
def wait(channel : Channel, file = __FILE__, line = __LINE__) : Nil
  select
  when channel.receive?
  when timeout(LIMIT)
    fail "Nothing happened", file, line
  end
end

# Runs the block in a fiber, and returns a channel with what it returns or raises.
def in_fiber(&block : -> T) forall T
  channel = Channel(T | Exception).new(1)
  spawn do
    channel.send(block.call)
  rescue error
    channel.send(error)
  end
  channel
end

# Waits for something that no event tells.
def eventually(limit = LIMIT, file = __FILE__, line = __LINE__, & : -> Bool) : Nil
  deadline = Time.instant + limit
  until yield
    fail("It did not happen", file, line) if Time.instant > deadline
    sleep 2.milliseconds
  end
end

# The names of the fibers that belong to connections, clients and servers.
def http3_fibers : Array(String)
  names = [] of String
  Fiber.each { |fiber| fiber.name.try { |name| names << name if name.starts_with?("QUIC::") || name.starts_with?("HTTP3") } }
  names
end

# Waits until none of them is left.
def expect_no_fibers(file = __FILE__, line = __LINE__) : Nil
  deadline = Time.instant + LIMIT
  until (names = http3_fibers).empty?
    fail("Still running: #{names.tally}", file, line) if Time.instant > deadline
    sleep 2.milliseconds
  end
end

# Data that is different at every position.
def random_bytes(size : Int, seed = 1) : Bytes
  Random.new(seed).random_bytes(size)
end

# An IO that yields to a block for data. Empty means the end.
class ProducerIO < IO
  def initialize(&@produce : -> Bytes)
    @rest = Bytes.empty
  end

  def read(slice : Bytes) : Int32
    @rest = @produce.call if @rest.empty?
    size = Math.min(slice.size, @rest.size)
    @rest[0, size].copy_to(slice)
    @rest += size
    size
  end

  def write(slice : Bytes) : NoReturn
    raise IO::Error.new("Read only")
  end
end
