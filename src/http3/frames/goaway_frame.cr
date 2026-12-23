require "./frame"

module HTTP3
  # GOAWAY frame (RFC 9114 Section 7.2.6)
  # Initiates graceful shutdown of a connection
  class GoawayFrame < Frame
    getter stream_id : UInt64

    def initialize(@stream_id : UInt64)
    end

    def type : FrameType
      FrameType::GOAWAY
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @stream_id)
    end

    def self.decode(payload_io : IO, length : UInt64) : GoawayFrame
      stream_id = VarInt.decode(payload_io)

      # RFC 9114 Section 7.2.6: GOAWAY frame must contain exactly one varint
      varint_size = VarInt.size(stream_id)
      if length != varint_size.to_u64
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR,
          "GOAWAY frame has incorrect length (expected #{varint_size}, got #{length})")
      end

      GoawayFrame.new(stream_id)
    end
  end
end
