require "./frame"

module HTTP3
  # DATA frame (RFC 9114 Section 7.2.1)
  # Carries HTTP request/response body
  class DataFrame < Frame
    getter data : Bytes

    def initialize(@data : Bytes)
    end

    def type : FrameType
      FrameType::DATA
    end

    def encode(io : IO) : Nil
      VarInt.encode(io, FrameType::DATA.to_u64)
      VarInt.encode(io, @data.size.to_u64)
      io.write(@data)
    end

    protected def encode_payload(io : IO) : Nil
      io.write(@data)
    end

    def self.decode(payload_io : IO, length : UInt64) : DataFrame
      Frame.validate_length(length)
      data = Bytes.new(length.to_i32)
      payload_io.read_fully(data) if length > 0
      DataFrame.new(data)
    end
  end
end
