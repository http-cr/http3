# The other side of a connection that violates the protocol: everything is written
# byte by byte.
module Raw
  REQUEST = [{":method", "GET"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}]

  def self.varint(value : Int) : Bytes
    IO::Memory.new.tap { |io| HTTP3::Varint.write(io, value) }.to_slice
  end

  def self.join(*parts : Bytes) : Bytes
    IO::Memory.new.tap { |io| parts.each { |part| io.write(part) } }.to_slice
  end

  def self.frame(type : Int, payload : Bytes | String = "") : Bytes
    join(varint(type), varint(payload.bytesize), payload.to_slice)
  end

  def self.data(content : String | Bytes) : Bytes
    frame(0, content)
  end

  # Without the dynamic table.
  def self.headers(fields : Enumerable({String, String})) : Bytes
    # Not the encoder, which corrects names.
    io = IO::Memory.new
    io.write(Bytes[0, 0])
    fields.each do |name, value|
      QPACK::Wire.write_string(io, name, 3, 0x20_u8, false)
      QPACK::Wire.write_string(io, value, 7, 0x00_u8, false)
    end
    frame(1, io.to_slice)
  end

  # A request like `REQUEST`, but with the pseudo-headers of *changed*, or without
  # those that are nil, and with others.
  def self.request(*added, changed = {} of String => String?) : Bytes
    fields = REQUEST.compact_map do |name, value|
      value = changed.fetch(name, value)
      {name, value} if value
    end
    added.each { |field| fields << field }
    headers(fields)
  end

  def self.get(path : String, *added) : Bytes
    request(*added, changed: {":path" => path.as(String?)})
  end

  def self.post(*added, path = "/") : Bytes
    request(*added, changed: {":method" => "POST".as(String?), ":path" => path.as(String?)})
  end

  # A settings frame.
  def self.settings(pairs = {} of Int32 => Int32) : Bytes
    frame(4, IO::Memory.new.tap { |io| pairs.each { |pair| pair.each { |number| HTTP3::Varint.write(io, number) } } }.to_slice)
  end

  record Message, headers : Array({String, String}), body : String, trailers : Array({String, String})?, interim : Int32 do
    def status : String
      headers.find!(&.[0].==(":status"))[1]
    end

    def []?(name : String) : String?
      headers.find(&.[0].==(name)).try(&.[1])
    end
  end

  # Reads all frames of a stream to its end.
  def self.read(stream : QUIC::Stream) : Message
    stream.read_timeout = LIMIT
    sections = [] of Array({String, String})
    body = IO::Memory.new
    while type = HTTP3::Varint.read?(stream)
      payload = Bytes.new(HTTP3::Varint.read(stream))
      stream.read_fully(payload)
      case type
      when 0 then body.write(payload)
      when 1 then sections << QPACK::Decoder.new.decode(0, payload).as(QPACK::Headers).to_a
      end
    end
    interim = sections.index { |fields| fields.none? { |name, value| name == ":status" && value.starts_with?('1') } } || sections.size
    Message.new(sections[interim]? || [] of {String, String}, body.to_s, sections[interim + 1]?, interim)
  end

  # Waits until the peer resets *stream*, and returns the code.
  def self.reset_code(stream : QUIC::Stream) : UInt64
    stream.read_timeout = LIMIT
    stream.skip_to_end
    fail "The stream ended without an error"
  rescue error : QUIC::StreamReset
    error.code
  end

  def self.open(session, type : Int, content : Bytes = Bytes.empty) : QUIC::Stream
    stream = session.open_stream(:unidirectional)
    stream.write(join(varint(type), content))
    stream
  end
end

class RawClient
  getter session : QUIC::Session
  getter! control : QUIC::Stream?

  # *control* is what to send on the control stream, if anything.
  def self.open(port, *, control : Bytes? = Raw.settings, config = QUIC::Config.new, &)
    client = new(port, control, config)
    begin
      yield client
    ensure
      client.session.close(0x100)
    end
  end

  def initialize(port, control, config = QUIC::Config.new)
    @session = QUIC::Client.new(alpn: {"h3"}, tls: Fixtures.client_context, config: config).connect("127.0.0.1", port)
    @control = Raw.open(@session, 0, control) if control
  end

  def send(content : Bytes, *, fin = true) : QUIC::Stream
    stream = @session.open_stream
    stream.write(content)
    stream.close_write if fin
    stream
  end

  def request(content : Bytes) : Raw::Message
    stream = send(content)
    Raw.read(stream)
  ensure
    stream.try &.close
  end

  # The unidirectional stream of the server with this type.
  def stream(type : Int) : QUIC::Stream
    while stream = @session.accept_stream(LIMIT)
      stream.read_timeout = LIMIT
      return stream if HTTP3::Varint.read(stream) == type
    end
    fail "The server has no stream of type #{type}"
  end

  # The code with which the server closes the connection.
  def close_code : UInt64?
    @session.wait_closed(LIMIT).code
  end
end

# Runs the block with a client of a server that does whatever *handler* does with
# the connection.
def with_raw_server(handler : QUIC::Session ->, *, control : Bytes? = Raw.settings, extensions = NO_EXTENSIONS, &)
  server = QUIC::Server.new(Fixtures.server_context)
  server.handle("h3") do |session|
    Raw.open(session, 0, control) if control
    handler.call(session)
    session.wait_closed
  end
  port = server.bind("127.0.0.1", 0).port
  spawn { server.listen }
  client = new_client(port, extensions: extensions)
  begin
    yield client
  ensure
    client.close
    server.close
  end
end

# Same, but only answers requests with what the block of *respond* returns, given the
# path.
def with_raw_responses(respond : String -> Bytes, *, fin = true, &)
  with_raw_server(->(session : QUIC::Session) { serve_raw(session, respond, fin) }) { |client| yield client }
end

def serve_raw(session, respond, fin) : Nil
  while stream = session.accept_stream
    next unless stream.bidirectional?
    HTTP3::Varint.read(stream)
    payload = Bytes.new(HTTP3::Varint.read(stream))
    stream.read_fully(payload)
    fields = QPACK::Decoder.new.decode(0, payload).as(QPACK::Headers)
    stream.write(respond.call(fields[":path"]))
    stream.close_write if fin
  end
end
