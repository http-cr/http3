require "./varint"

module HTTP3
  # HTTP/3 Datagram (RFC 9297)
  #
  # HTTP/3 datagrams use QUIC DATAGRAM frames to carry application data.
  # Each HTTP/3 datagram starts with a Quarter Stream ID followed by payload.
  #
  # Format:
  #   Quarter Stream ID (varint) - stream_id / 4
  #   Payload (remaining bytes)
  class Datagram
    # Quarter Stream ID (stream_id / 4)
    getter quarter_stream_id : UInt64

    # Payload data
    getter payload : Bytes

    def initialize(@quarter_stream_id : UInt64, @payload : Bytes)
    end

    # Create a datagram for a specific stream ID
    def self.for_stream(stream_id : UInt64, payload : Bytes) : Datagram
      quarter_stream_id = stream_id // 4
      new(quarter_stream_id, payload)
    end

    # Get the full stream ID from quarter stream ID
    def stream_id : UInt64
      @quarter_stream_id * 4
    end

    # Encode the datagram to bytes
    def encode : Bytes
      io = IO::Memory.new
      VarInt.encode(io, @quarter_stream_id)
      io.write(@payload)
      io.to_slice
    end

    # Decode a datagram from bytes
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
