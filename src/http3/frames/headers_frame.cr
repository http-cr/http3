require "./frame"

module HTTP3
  # HTTP/3 `HEADERS` frame (RFC 9114 Section 7.2.2).
  #
  # Carries a QPACK-encoded HTTP field section (request headers, response
  # headers, informational 1xx headers, or trailers).
  #
  # ```
  # frame = HTTP3::HeadersFrame.new(Bytes[0x00, 0x00, 0xd1])
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::HeadersFrame.decode(payload_io, len)
  # decoded.encoded_headers # => Bytes[0x00, 0x00, 0xd1]
  # ```
  class HeadersFrame < Frame
    # The QPACK-encoded field section bytes.
    #
    # ```
    # frame = HTTP3::HeadersFrame.new(Bytes[0x00, 0x00])
    # frame.encoded_headers # => Bytes[0x00, 0x00]
    # ```
    getter encoded_headers : Bytes

    # Creates a new `HeadersFrame` wrapping `encoded_headers`.
    #
    # ```
    # frame = HTTP3::HeadersFrame.new(Bytes[0x00, 0x00, 0xd1])
    # ```
    def initialize(@encoded_headers : Bytes)
    end

    # Returns `FrameType::HEADERS`.
    #
    # ```
    # HTTP3::HeadersFrame.new(Bytes.empty).type # => HTTP3::FrameType::HEADERS
    # ```
    def type : FrameType
      FrameType::HEADERS
    end

    # Encodes this `HEADERS` frame directly into `io`.
    #
    # ```
    # io = IO::Memory.new
    # HTTP3::HeadersFrame.new(Bytes[0x00, 0x00]).encode(io)
    # io.to_slice # => Bytes[0x01, 0x02, 0x00, 0x00]
    # ```
    def encode(io : IO) : Nil
      VarInt.encode(io, FrameType::HEADERS.to_u64)
      VarInt.encode(io, @encoded_headers.size.to_u64)
      io.write(@encoded_headers)
    end

    protected def encode_payload(io : IO) : Nil
      io.write(@encoded_headers)
    end

    # Decodes a `HeadersFrame` of `length` bytes from `payload_io`.
    #
    # ```
    # frame = HTTP3::HeadersFrame.decode(IO::Memory.new(Bytes[0x00, 0x00]), 2_u64)
    # frame.encoded_headers # => Bytes[0x00, 0x00]
    # ```
    def self.decode(payload_io : IO, length : UInt64) : HeadersFrame
      Frame.validate_length(length)
      encoded_headers = Bytes.new(length.to_i32)
      payload_io.read_fully(encoded_headers) if length > 0
      HeadersFrame.new(encoded_headers)
    end
  end
end
