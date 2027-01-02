# HTTP/3

HTTP/3 (RFC 9114) for Crystal: a server that runs the handlers of `HTTP::Server`, and
a client that is an `HTTP::Client`. Built on [quic](https://github.com/http-cr/quic)
and [qpack](https://github.com/http-cr/qpack).

- Handlers get a genuine `HTTP::Server::Context`: `HTTP::StaticFileHandler`,
  `HTTP::CompressHandler`, `HTTP::ErrorHandler`, `HTTP::LogHandler`, cookies and
  redirections work
- Bodies are streamed in both directions, with backpressure
- Runs next to HTTP/1.1 in the same `HTTP::Server`, and announces itself (`Alt-Svc`)
- Any number of requests at a time on one connection, which the client keeps, and
  replaces when necessary
- Trailers, informational responses (103 Early Hints), `Expect: 100-continue`
- Priorities (RFC 9218) that decide what is sent first, and responses that share the
  connection if the client has none
- Graceful shutdown that does not lose requests
- Early data (0-RTT, RFC 8470) for safe requests, if both sides turn it on
- Limits for what a peer can make this side hold or wait for
- Extended CONNECT (RFC 9220), HTTP datagrams and capsules (RFC 9297), and other
  hooks for protocols on top of HTTP/3, like WebTransport

## Installation

```yaml
dependencies:
  http3:
    github: http-cr/http3
    version: ~> 1.0
```

Requires Crystal 1.22.1 or later, Linux or macOS. `shards install` uses the system's
OpenSSL 3.5 or later and ngtcp2 if there are any, and builds them otherwise. It
needs `pkg-config` and a C compiler, and for building also curl, CMake, patch, Perl and
make. See the
[ngtcp2 shard](https://github.com/http-cr/ngtcp2#installation) for details.

## Usage

This program is a server and its client. It needs a certificate for `localhost`,
and that of the authority that issued it.

```crystal
require "http3"

context = OpenSSL::SSL::Context::Server.new
context.certificate_chain = "server.crt"
context.private_key = "server.key"

server = HTTP3::Server.new(context, [HTTP::ErrorHandler.new, HTTP::CompressHandler.new]) do |context|
  name = context.request.query_params["name"]? || "you"
  context.response.content_type = "text/plain"
  context.response.puts "Hello #{name}, this is #{context.request.version}"
end
address = server.bind("localhost", 0)
spawn { server.listen }

context = OpenSSL::SSL::Context::Client.new
context.ca_certificates = "ca.crt"

client = HTTP3::Client.new("localhost", address.port, context)
puts client.get("/?name=Crystal").body
client.close

server.close
```

It prints:

```text
Hello Crystal, this is HTTP/3
```

### Together with HTTP/1.1

Most browsers begin with TCP, and use HTTP/3 once a server told them that it is there,
or if an `HTTPS` record in DNS says so. `HTTP3::AltSvcHandler` tells them, and `HTTP3::Server#listener` makes an
`HTTP::Server` start and stop the other server too:

```crystal
def serve(certificate : String, key : String)
  # For both: what HTTP/3 needs is only set for its own connections.
  tls = OpenSSL::SSL::Context::Server.new
  tls.certificate_chain = certificate
  tls.private_key = key

  hello = ->(context : HTTP::Server::Context) { context.response.print "Hello" }
  handler = HTTP::Server.build_middleware([HTTP3::AltSvcHandler.new(443), HTTP::CompressHandler.new], hello)

  http3 = HTTP3::Server.new(tls, handler)
  http3.bind("0.0.0.0", 443)

  server = HTTP::Server.new(handler)
  server.bind_tls("0.0.0.0", 443, tls)
  server.bind(http3.listener)
  server.listen
end
```

### Handlers

Every request has a fiber of its own. The request is an `HTTP3::Server::Request`, and
the response an `HTTP3::Server::Response`, for what only HTTP/3 has:

```crystal
def upload(context : HTTP::Server::Context)
  # Waits for data as it arrives. An error means that the body is incomplete.
  if body = context.request.body
    size = File.open("upload", "w") { |file| IO.copy(body, file) }
  end

  response = context.response
  response.puts size || 0
  response.flush # The client has it now.

  if response.is_a?(HTTP3::Server::Response)
    response.priority = HTTP3::Priority.new(1)
    response.trailers["X-Status"] = "complete"
  end
end
```

If a handler raises, the client gets status 500, or a reset stream if part of the
response was sent already; it can always tell whether a response is complete. Only
errors of the body of the request itself are taken for the client's fault.

`HTTP3::Server#close` lets requests in progress complete for `HTTP3::Config#drain_timeout`,
and refuses others in a way that clients repeat them. When called again meanwhile, it
waits too, but not longer than it is told.

`HTTP::Server::Response#upgrade`, and so `HTTP::WebSocketHandler`, does not work: HTTP/3
has no such thing, and clients get an error.

### Client

`HTTP3::Client` has all methods of `HTTP::Client`, and any number of fibers can use
the same one at once:

```crystal
def sizes(client : HTTP3::Client, paths : Array(String)) : Array(Int64)
  results = Array.new(paths.size, 0_i64)
  WaitGroup.wait do |group|
    paths.each_with_index do |path, index|
      group.spawn do
        # With a block, the body is not held in memory.
        client.get(path) { |response| results[index] = IO.copy(response.body_io, IO::Memory.new) }
      end
    end
  end
  results
end
```

The certificate of the server has to be for the host, and issued by an authority that
the system, or the TLS context you pass, trusts.

```crystal
def careful(host : String, file : File) : String
  client = HTTP3::Client.new(host)
  client.connect_timeout = 5.seconds
  client.read_timeout = 30.seconds
  client.post("/", HTTP::Headers{"Content-Length" => file.size.to_s}, file).body
rescue error : IO::TimeoutError
  "It takes too long"
rescue error : QUIC::CertificateError
  "The server is not #{host}"
rescue error : QUIC::StreamReset
  "The server gave up: #{error.code}"
rescue error : IO::Error
  "No complete response: #{error.message}"
ensure
  client.try &.close
end
```

Requests at the same time get equal shares of the connection, so that a large download
does not hold up small ones. A `Priority` header says otherwise: `u=1` for what is
urgent, and `u=3` without `i` for what is of no use until it is complete.

Requests that the server has certainly not processed, because it is shutting down or
too busy, are sent again by themselves, up to twice, if their body is a `String` or
`Bytes`. So are requests without a body to a connection that breaks, if repeating
them is harmless, as with `GET`.

If the server disappears without a word, because its machine was restarted, for example,
its connection is given up as soon as a request exceeds `#read_timeout`, or else after
`config.quic.idle_timeout`, 30 seconds by default. So set a `#read_timeout`. A server that
has the same `config.quic.secret` as before tells its clients at once that their
connections are gone.

Proxies have to pass on headers that must not be compressed as such (RFC 9204 section
7.1.3). `HTTP3::Server::Request#never_index?` tells which these are, and
`HTTP3::Client::Request#never_index` marks them.

There is no fallback to HTTP/1.1, no proxy support, and no reading of `Alt-Svc`.

### Limits

```crystal
config = HTTP3::Config.new
config.max_request_body_size = 10_000_000 # else status 413; no limit by default
config.max_header_size = 32_768           # else status 431
config.max_concurrent_requests = 50       # per connection, and as many can wait
config.header_timeout = 5.seconds
config.read_timeout = 20.seconds          # for the next part of a request body
config.idle_timeout = 30.seconds          # without any request
config.max_response_body_size = 50_000_000 # for clients, decompressed; no limit by default
config.quic.max_connections = 50_000
config.quic.memory_limit = 1_000_000_000 # for the data of all connections
```

`HTTP3::Config#quic` is the
[configuration of the transport](https://github.com/http-cr/quic#configuration), with
the sizes of all buffers. A stream holds up to 256 KB that were received and not read,
and up to 128 KB that were written and not sent. All connections of a server together
hold no more than `memory_limit`, 512 MB by default, apart from a few KB per stream;
when that is used up, connections that hold much get slower. See
[quic](https://github.com/http-cr/quic#memory) for how this works.

### Early data

When a client comes back, it can send requests in its very first packet (0-RTT), which
saves a round trip. This is off by default, because **an attacker who records such a
packet can send it again**: they do not get to see the answer, but the server handles the
request twice. A server has to allow it:

```crystal
config = HTTP3::Config.new
config.early_data = true

server = HTTP3::Server.new(OpenSSL::SSL::Context::Server.new, config: config) do |context|
  request = context.request.as(HTTP3::Server::Request)
  # Only a GET request, but it must not count twice.
  request.wait_established if request.path == "/vote"
  context.response.print "Hello"
end
```

* Only requests whose method is safe (`GET`, `HEAD`, `OPTIONS` and `TRACE`) are handled at
  once. All others, and extensions like WebTransport, wait until the handshake is
  complete, which proves that they are no replay. Nothing is lost by that.
* So turn it on only if handling a safe request twice does no harm. Handlers for which that
  is not so can call `Server::Request#wait_established`, as above, or answer with status 425
  (Too Early). `Server::Request#early_data?` tells whether the request could be a replay.
* OpenSSL accepts the early data of each ticket only once, but that does not help if
  several processes have the same ticket keys, or after a restart.
* Proxies should tell the next server about such requests with the header `Early-Data: 1`.

`HTTP3::Client` has the same setting. It then uses early data for safe requests without a
body, when it has to connect to the server again. If the server rejects early data, or
answers with status 425, the client sends the request again by itself.

### Extensions

An `HTTP3::Extension` can announce settings, accept extended CONNECT requests, send and
receive datagrams, and take over streams of its own types, in servers and clients. If
those streams wait for somebody to take them, `Extension#hold_streams?` keeps the peer from
opening any number of them. This one echoes everything:

```crystal
class Echo < HTTP3::Extension
  def protocols : Enumerable(String)
    {"echo"}
  end

  def datagrams? : Bool
    true
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new
  end

  class Handler < HTTP3::Extension::Handler
    def accept_connect(request : HTTP3::ConnectRequest) : Nil
      tunnel = request.accept
      spawn do
        while datagram = tunnel.receive_datagram
          tunnel.send_datagram(datagram)
        end
      rescue error : QUIC::Error
        # The connection is over.
      end
      IO.copy(tunnel, tunnel)
    end
  end
end

def echo(context : OpenSSL::SSL::Context::Server) : HTTP3::Server
  HTTP3::Server.new(context, extensions: {Echo.new}, &.response.print("Try CONNECT"))
end

def shout(client : HTTP3::Client) : String?
  tunnel = client.connection.connect("echo", authority: "localhost", path: "/")
  tunnel.wait_accepted
  tunnel.puts "Is anybody there?"
  tunnel.gets
ensure
  tunnel.try &.close
end
```

## Concurrency

All methods can be called from any fiber, also in parallel, except that a request or a
response belongs to its handler: one fiber may read the request while another writes the
response, but not more. A handler that does not read a request, or a client that does
not read a response, holds up nobody else, also on the same connection. The exception is
when so many do this that they use up `QUIC::Config#memory_limit`: then the others get
slower. `Config#write_timeout` ends responses that nobody reads.

With several threads in the execution context, connections and handlers are spread over
them:

```crystal
Fiber::ExecutionContext.default.resize(System.cpu_count.to_i)
```

Set the environment variable `GC_MAXIMUM_HEAP_SIZE` for servers, for example to `4G`:
without a limit, the garbage collector of Crystal 1.22 can get stuck when a program that
has had thousands of fibers allocates a body of 8 megabytes or more in one piece. See
[quic](https://github.com/http-cr/quic#concurrency).

## Limitations

- No server push. Browsers have dropped it. The client does not allow it, as is its
  right, and `103 Early Hints` does most of what it was for.
- No `ORIGIN` frames, and no connections shared by several hosts in the client.
- No HTTP/1.1 upgrades, and no WebSockets over HTTP/3 (RFC 9220); the latter could be an
  extension.
- `HTTP::Server#max_headers_size` and the like do not apply: see `HTTP3::Config`.
- Those of [quic](https://github.com/http-cr/quic#limitations).

## Development

```sh
shards install
crystal spec
crystal tool format --check src spec tools
ameba src spec tools
```

The specs use UDP sockets of the loopback interface. Many of them use a peer that writes
every byte itself, to violate the protocol. They also run the examples in this file and
in the documentation.

| Tool | |
|---|---|
| `tools/h3spec.sh` | checks conformance with [h3spec](https://github.com/kazu-yamamoto/h3spec) |
| `tools/interop.sh` | tests against [aioquic](https://github.com/aiortc/aioquic) in both directions |
| `tools/browser.sh` | loads a page with a headless Chrome |
| `tools/soak.cr` | thousands of connections, large and unread bodies, and servers that are replaced on a bad network, looking for leaks, damaged data, and requests that are lost or processed twice |
| `tools/benchmark.cr` | measures requests per second, latency, throughput, memory and idle CPU time |

## Contributing

1. Fork it (<https://github.com/http-cr/http3/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes with specs (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new pull request

## Contributors

- [Stephen Belanger](https://github.com/Qard) - creator and maintainer

## License

MIT, see [LICENSE](LICENSE).
