require "./varint"

module HTTP3
  # HTTP/3 Datagram (RFC 9297).
  #
  # HTTP/3 datagrams ride inside QUIC `DATAGRAM` frames and associate an
  # unreliable payload with a client-initiated bidirectional HTTP/3 stream via
  # a Quarter Stream ID (`stream_id // 4`).
  #
  # Wire format:
  # - Quarter Stream ID (variable-length integer)
  # - Payload (remaining bytes)
  #
  # ```
  # dgram = HTTP3::Datagram.for_stream(4_u64, "ping".to_slice)
  # wire = dgram.encode
  # decoded = HTTP3::Datagram.decode(wire)
  # decoded.stream_id           # => 4_u64
  # String.new(decoded.payload) # => "ping"
  # ```
  class Datagram
    # The Quarter Stream ID (`stream_id // 4`) identifying the associated stream.
    #
    # ```
    # dgram = HTTP3::Datagram.for_stream(8_u64, Bytes[1, 2])
    # dgram.quarter_stream_id # => 2_u64
    # ```
    getter quarter_stream_id : UInt64

    # The raw application payload carried by this datagram.
    #
    # ```
    # dgram = HTTP3::Datagram.new(0_u64, "hi".to_slice)
    # String.new(dgram.payload) # => "hi"
    # ```
    getter payload : Bytes

    # Creates a new `Datagram` from a `quarter_stream_id` and raw `payload`.
    #
    # ```
    # dgram = HTTP3::Datagram.new(1_u64, "hello".to_slice)
    # dgram.stream_id # => 4_u64
    # ```
    def initialize(@quarter_stream_id : UInt64, @payload : Bytes)
    end

    # Creates a `Datagram` for the given full QUIC `stream_id`, automatically
    # computing `quarter_stream_id = stream_id // 4`.
    #
    # ```
    # dgram = HTTP3::Datagram.for_stream(12_u64, "data".to_slice)
    # dgram.quarter_stream_id # => 3_u64
    # ```
    def self.for_stream(stream_id : UInt64, payload : Bytes) : Datagram
      quarter_stream_id = stream_id // 4
      new(quarter_stream_id, payload)
    end

    # Returns the full QUIC stream ID (`quarter_stream_id * 4`).
    #
    # ```
    # dgram = HTTP3::Datagram.new(2_u64, Bytes.empty)
    # dgram.stream_id # => 8_u64
    # ```
    def stream_id : UInt64
      @quarter_stream_id * 4
    end

    # Encodes this datagram (Quarter Stream ID varint + payload) into `Bytes`.
    #
    # ```
    # bytes = HTTP3::Datagram.for_stream(0_u64, "ok".to_slice).encode
    # bytes # => Bytes[0x00, 0x6f, 0x6b]
    # ```
    def encode : Bytes
      io = IO::Memory.new
      VarInt.encode(io, @quarter_stream_id)
      io.write(@payload)
      io.to_slice
    end

    # Decodes an HTTP/3 `Datagram` from raw QUIC datagram `data`.
    #
    # Raises `IO::EOFError` if `data` does not contain a valid Quarter Stream ID.
    #
    # ```
    # dgram = HTTP3::Datagram.decode(Bytes[0x01, 0x6f, 0x6b])
    # dgram.stream_id           # => 4_u64
    # String.new(dgram.payload) # => "ok"
    # ```
    def self.decode(data : Bytes) : Datagram
      io = IO::Memory.new(data, writable: false)

      # Decode quarter stream ID
      quarter_stream_id = VarInt.decode(io)

      # Remaining bytes are payload
      payload_size = data.size - io.pos
      payload = Bytes.new(payload_size)
      io.read_fully(payload)

      new(quarter_stream_id, payload)
    end
  end
end
