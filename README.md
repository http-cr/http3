# HTTP/3 for Crystal

HTTP/3 (RFC 9114) server and client implementation for Crystal over QUIC, with QPACK header compression (RFC 9204), HTTP Datagrams (RFC 9297), Extended CONNECT (RFC 9220), Priority updates (RFC 9218), and WebTransport over HTTP/3 support.

## Features

- **HTTP/3 Protocol (RFC 9114)**
  - Variable-length integer encoding (RFC 9000 Section 16)
  - Frame types: `DATA`, `HEADERS`, `SETTINGS`, `GOAWAY`, `CANCEL_PUSH`, `PUSH_PROMISE`, `MAX_PUSH_ID`, `ORIGIN` (RFC 9412), `PRIORITY_UPDATE` / `PUSH_PRIORITY_UPDATE` (RFC 9218)
  - Stream multiplexing without head-of-line blocking
  - Full RFC 9114 error code handling and header validation
- **QPACK Header Compression (RFC 9204)**
  - Integrated via [`http-cr/qpack`](https://github.com/http-cr/qpack)
  - Encoder/decoder unidirectional stream management and section acknowledgments
- **Extended CONNECT, Datagrams & WebTransport**
  - Extended CONNECT (RFC 9220)
  - HTTP/3 Datagrams and Capsules (RFC 9297)
  - WebTransport session support (`HTTP3::WebTransportSession`, bidi/uni streams, datagrams, `CLOSE`/`DRAIN` capsules)
- **Server & Client**
  - `HTTP3::MultiSessionServer` for multi-client QUIC/HTTP/3 servers
  - `HTTP::Server#bind_quic` integration with `Alt-Svc` header injection
  - `HTTP3::Client` for HTTP/3 requests (`get`, `post`, `put`, `delete`, `head`, `options`, `patch`, `connect_webtransport`)

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     http3:
       github: http-cr/http3
   ```

2. Run `shards install`

## Usage

### Server (`HTTP::Server` integration)

```crystal
require "http3/server"

ssl_ctx = OpenSSL::SSL::Context::Server.new
ssl_ctx.certificate_chain = "server.crt"
ssl_ctx.private_key = "server.key"

server = HTTP::Server.new do |context|
  context.response.content_type = "text/plain"
  context.response.print "Hello from #{context.request.version}!"
end

# Bind TCP for HTTP/1.1 (and HTTP/2 if loaded)
server.bind_tcp("0.0.0.0", 8080)

# Bind UDP for HTTP/3 with TLS 1.3
server.bind_quic("0.0.0.0", 8443, ssl_ctx)

server.listen
```

The server automatically injects the `Alt-Svc: h3=":8443"` header in HTTP/1.1 responses so clients can discover HTTP/3 availability.

### Multi-Session HTTP/3 Server

```crystal
require "http3/server"

ssl_ctx = OpenSSL::SSL::Context::Server.new
ssl_ctx.certificate_chain = "server.crt"
ssl_ctx.private_key = "server.key"

handler = ->(ctx : HTTP::Server::Context) do
  ctx.response.content_type = "text/plain"
  ctx.response.print "Hello over HTTP/3!"
end

server = HTTP3::MultiSessionServer.new(
  host: "0.0.0.0",
  port: 4433,
  ssl_context: ssl_ctx,
  handler: handler
)

server.listen
```

### Client

```crystal
require "http3"

HTTP3::Client.new("127.0.0.1", 4433) do |client|
  response = client.get("/")
  puts response.status_code
  puts response.body
end
```

### TLS Certificate Setup (Development)

HTTP/3 requires TLS 1.3. For local development, generate self-signed certificates:

```bash
openssl req -x509 -newkey rsa:2048 \
  -keyout server.key -out server.crt \
  -days 365 -nodes \
  -subj "/CN=localhost"
```

## Architecture

- **`HTTP3::VarInt`** - Variable-length integer codec (RFC 9000 Section 16)
- **`HTTP3::Frame`** - HTTP/3 frame types and encoding/decoding
- **`HTTP3::Capsule`** - Capsule protocol (RFC 9297) and WebTransport capsules
- **`HTTP3::Datagram`** - HTTP/3 datagrams (RFC 9297)
- **`HTTP3::Stream`** - Stream abstraction with `HEADERS`, `DATA`, and trailer handling
- **`HTTP3::Connection`** - HTTP/3 connection over a QUIC session (control, QPACK, request, push, WebTransport streams)
- **`HTTP3::MultiSessionServer`** - Concurrent multi-client HTTP/3 server over `QUIC::Endpoint`
- **`HTTP3::Client`** - HTTP/3 and WebTransport client
- **`HTTP3::StreamProtocol` / `HTTP3::SessionProtocol`** - Duck-typed interfaces for testing with `MockQUIC`

## Dependencies

- [`http-cr/quic`](https://github.com/http-cr/quic) - QUIC transport implementation
- [`http-cr/ngtcp2`](https://github.com/http-cr/ngtcp2) - ngtcp2 bindings
- [`http-cr/qpack`](https://github.com/http-cr/qpack) - QPACK header compression

## Development

```bash
# Install dependencies
shards install

# Run tests
crystal spec

# Check formatting
crystal tool format --check

# Run linter
ameba
```

## Contributing

1. Fork it (<https://github.com/http-cr/http3/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## References

- [RFC 9114 - HTTP/3](https://www.rfc-editor.org/rfc/rfc9114.html)
- [RFC 9204 - QPACK](https://www.rfc-editor.org/rfc/rfc9204.html)
- [RFC 9218 - Extensible Prioritization Scheme for HTTP](https://www.rfc-editor.org/rfc/rfc9218.html)
- [RFC 9220 - Bootstrapping WebSockets with HTTP/3](https://www.rfc-editor.org/rfc/rfc9220.html)
- [RFC 9297 - HTTP Datagrams and the Capsule Protocol](https://www.rfc-editor.org/rfc/rfc9297.html)
- [RFC 9412 - The ORIGIN HTTP/3 Frame](https://www.rfc-editor.org/rfc/rfc9412.html)
- [RFC 9000 - QUIC](https://www.rfc-editor.org/rfc/rfc9000.html)

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer

## License

MIT License - see [LICENSE](LICENSE) file for details.
