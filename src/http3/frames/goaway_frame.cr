require "./frame"

module HTTP3
  # HTTP/3 `GOAWAY` frame (RFC 9114 Section 7.2.6).
  #
  # Sent on the control stream to initiate graceful shutdown of an HTTP/3
  # connection. Carries a stream ID (from a server) or push ID (from a client)
  # indicating the boundary beyond which new requests or pushes will not be processed.
  #
  # ```
  # frame = HTTP3::GoawayFrame.new(12_u64)
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::GoawayFrame.decode(payload_io, len)
  # decoded.stream_id # => 12_u64
  # ```
  class GoawayFrame < Frame
    # The stream ID (server-sent) or push ID (client-sent) carried in the `GOAWAY` frame.
    #
    # ```
    # HTTP3::GoawayFrame.new(4_u64).stream_id # => 4_u64
    # ```
    getter stream_id : UInt64

    # Creates a new `GoawayFrame` with the given `stream_id`.
    #
    # ```
    # frame = HTTP3::GoawayFrame.new(0_u64)
    # ```
    def initialize(@stream_id : UInt64)
    end

    # Returns `FrameType::GOAWAY`.
    #
    # ```
    # HTTP3::GoawayFrame.new(0_u64).type # => HTTP3::FrameType::GOAWAY
    # ```
    def type : FrameType
      FrameType::GOAWAY
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @stream_id)
    end

    # Decodes a `GoawayFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if the payload does not
    # contain exactly one variable-length integer.
    #
    # ```
    # payload_io = IO::Memory.new(HTTP3::VarInt.encode(8_u64))
    # frame = HTTP3::GoawayFrame.decode(payload_io, 1_u64)
    # frame.stream_id # => 8_u64
    # ```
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
