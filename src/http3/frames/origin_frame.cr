require "./frame"

module HTTP3
  # HTTP/3 `ORIGIN` frame (RFC 9412).
  #
  # Sent by a server on the control stream to advertise the set of origins for
  # which it is authoritative on this connection, enabling connection coalescing.
  #
  # ```
  # frame = HTTP3::OriginFrame.new(["https://example.com", "https://api.example.com"])
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::OriginFrame.decode(payload_io, len)
  # decoded.origins # => ["https://example.com", "https://api.example.com"]
  # ```
  class OriginFrame < Frame
    # The list of ASCII-serialized origins advertised by this frame.
    #
    # ```
    # frame = HTTP3::OriginFrame.new(["https://example.com"])
    # frame.origins # => ["https://example.com"]
    # ```
    getter origins : Array(String)

    # Creates a new `OriginFrame` advertising `origins`.
    #
    # ```
    # frame = HTTP3::OriginFrame.new(["https://example.com"])
    # ```
    def initialize(@origins : Array(String))
    end

    # Returns `FrameType::ORIGIN`.
    #
    # ```
    # HTTP3::OriginFrame.new([] of String).type # => HTTP3::FrameType::ORIGIN
    # ```
    def type : FrameType
      FrameType::ORIGIN
    end

    protected def encode_payload(io : IO) : Nil
      @origins.each do |origin|
        # Each origin is encoded as length (varint) followed by the ASCII origin
        origin_bytes = origin.to_slice
        VarInt.encode(io, origin_bytes.size.to_u64)
        io.write(origin_bytes)
      end
    end

    # Decodes an `OriginFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if an individual origin
    # length exceeds the remaining frame payload.
    #
    # ```
    # wire = HTTP3::OriginFrame.new(["https://example.com"]).encode
    # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # HTTP3::OriginFrame.decode(payload_io, len).origins # => ["https://example.com"]
    # ```
    def self.decode(payload_io : IO, length : UInt64) : OriginFrame
      Frame.validate_length(length)
      origins = [] of String
      end_pos = payload_io.pos + length

      while payload_io.pos < end_pos
        # Read origin length
        origin_length = VarInt.decode(payload_io)
        remaining = end_pos - payload_io.pos
        if origin_length > remaining.to_u64
          raise HTTP3::Exception.new(
            HTTP3::Error::FRAME_ERROR,
            "Origin length #{origin_length} exceeds remaining frame payload (#{remaining})"
          )
        end

        # Read origin string
        origin_bytes = Bytes.new(origin_length.to_i32)
        payload_io.read_fully(origin_bytes) if origin_length > 0
        origins << String.new(origin_bytes)
      end

      OriginFrame.new(origins)
    end
  end
end
