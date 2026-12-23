require "./frame"

module HTTP3
  # ORIGIN frame (RFC 9412)
  # Indicates what origins are served on this connection
  # Used for connection coalescing
  class OriginFrame < Frame
    getter origins : Array(String)

    def initialize(@origins : Array(String))
    end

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
