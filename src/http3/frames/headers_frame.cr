require "./frame"

module HTTP3
  # HEADERS frame (RFC 9114 Section 7.2.2)
  # Carries compressed HTTP headers
  class HeadersFrame < Frame
    getter encoded_headers : Bytes

    def initialize(@encoded_headers : Bytes)
    end

    def type : FrameType
      FrameType::HEADERS
    end

    def encode(io : IO) : Nil
      VarInt.encode(io, FrameType::HEADERS.to_u64)
      VarInt.encode(io, @encoded_headers.size.to_u64)
      io.write(@encoded_headers)
    end

    protected def encode_payload(io : IO) : Nil
      io.write(@encoded_headers)
    end

    def self.decode(payload_io : IO, length : UInt64) : HeadersFrame
      Frame.validate_length(length)
      encoded_headers = Bytes.new(length.to_i32)
      payload_io.read_fully(encoded_headers) if length > 0
      HeadersFrame.new(encoded_headers)
    end
  end
end
