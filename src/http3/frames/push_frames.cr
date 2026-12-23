require "./frame"

module HTTP3
  # HTTP/3 `CANCEL_PUSH` frame (`0x03`, RFC 9114 Section 7.2.3).
  #
  # Sent on the control stream to request cancellation of a server push
  # before or while it is being transmitted.
  #
  # ```
  # frame = HTTP3::CancelPushFrame.new(2_u64)
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # HTTP3::CancelPushFrame.decode(payload_io, len).push_id # => 2_u64
  # ```
  class CancelPushFrame < Frame
    # The push ID being cancelled.
    #
    # ```
    # HTTP3::CancelPushFrame.new(5_u64).push_id # => 5_u64
    # ```
    getter push_id : UInt64

    # Creates a new `CancelPushFrame` for `push_id`.
    #
    # ```
    # frame = HTTP3::CancelPushFrame.new(0_u64)
    # ```
    def initialize(@push_id : UInt64)
    end

    # Returns `FrameType::CANCEL_PUSH`.
    #
    # ```
    # HTTP3::CancelPushFrame.new(0_u64).type # => HTTP3::FrameType::CANCEL_PUSH
    # ```
    def type : FrameType
      FrameType::CANCEL_PUSH
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
    end

    # Decodes a `CancelPushFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if the payload does not
    # contain exactly one variable-length integer.
    #
    # ```
    # payload_io = IO::Memory.new(HTTP3::VarInt.encode(3_u64))
    # HTTP3::CancelPushFrame.decode(payload_io, 1_u64).push_id # => 3_u64
    # ```
    def self.decode(payload_io : IO, length : UInt64) : CancelPushFrame
      push_id = VarInt.decode(payload_io)

      # RFC 9114 Section 7.2.3: CANCEL_PUSH frame must contain exactly one varint
      varint_size = VarInt.size(push_id)
      if length != varint_size.to_u64
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR,
          "CANCEL_PUSH frame has incorrect length (expected #{varint_size}, got #{length})")
      end

      CancelPushFrame.new(push_id)
    end
  end

  # HTTP/3 `PUSH_PROMISE` frame (`0x05`, RFC 9114 Section 7.2.5).
  #
  # Sent by a server on a request stream to announce a promised response
  # associated with `push_id` and its QPACK-encoded request headers.
  #
  # ```
  # frame = HTTP3::PushPromiseFrame.new(0_u64, Bytes[0x00, 0x00])
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::PushPromiseFrame.decode(payload_io, len)
  # decoded.push_id # => 0_u64
  # ```
  class PushPromiseFrame < Frame
    # The promised push ID.
    #
    # ```
    # HTTP3::PushPromiseFrame.new(1_u64, Bytes.empty).push_id # => 1_u64
    # ```
    getter push_id : UInt64

    # The QPACK-encoded promised request headers.
    #
    # ```
    # HTTP3::PushPromiseFrame.new(1_u64, Bytes[0x00, 0x00]).encoded_headers # => Bytes[0x00, 0x00]
    # ```
    getter encoded_headers : Bytes

    # Creates a new `PushPromiseFrame` for `push_id` and `encoded_headers`.
    #
    # ```
    # frame = HTTP3::PushPromiseFrame.new(0_u64, Bytes[0x00, 0x00])
    # ```
    def initialize(@push_id : UInt64, @encoded_headers : Bytes)
    end

    # Returns `FrameType::PUSH_PROMISE`.
    #
    # ```
    # HTTP3::PushPromiseFrame.new(0_u64, Bytes.empty).type # => HTTP3::FrameType::PUSH_PROMISE
    # ```
    def type : FrameType
      FrameType::PUSH_PROMISE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
      io.write(@encoded_headers)
    end

    # Decodes a `PushPromiseFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if `length` is smaller
    # than the encoded `push_id`.
    #
    # ```
    # wire = HTTP3::PushPromiseFrame.new(0_u64, Bytes[0x00, 0x00]).encode
    # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # frame = HTTP3::PushPromiseFrame.decode(payload_io, len)
    # frame.encoded_headers # => Bytes[0x00, 0x00]
    # ```
    def self.decode(payload_io : IO, length : UInt64) : PushPromiseFrame
      Frame.validate_length(length)
      push_id = VarInt.decode(payload_io)

      # Remaining bytes are encoded headers
      push_id_size = VarInt.size(push_id).to_u64
      if length < push_id_size
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR, "PUSH_PROMISE frame length smaller than push ID")
      end
      headers_size = (length - push_id_size).to_i32
      encoded_headers = Bytes.new(headers_size)
      payload_io.read_fully(encoded_headers) if headers_size > 0

      PushPromiseFrame.new(push_id, encoded_headers)
    end
  end

  # HTTP/3 `MAX_PUSH_ID` frame (`0x0D`, RFC 9114 Section 7.2.7).
  #
  # Sent by a client on the control stream to inform the server of the maximum
  # push ID that the server is permitted to use.
  #
  # ```
  # frame = HTTP3::MaxPushIdFrame.new(10_u64)
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # HTTP3::MaxPushIdFrame.decode(payload_io, len).push_id # => 10_u64
  # ```
  class MaxPushIdFrame < Frame
    # The maximum push ID permitted by the client.
    #
    # ```
    # HTTP3::MaxPushIdFrame.new(10_u64).push_id # => 10_u64
    # ```
    getter push_id : UInt64

    # Creates a new `MaxPushIdFrame` advertising `push_id`.
    #
    # ```
    # frame = HTTP3::MaxPushIdFrame.new(5_u64)
    # ```
    def initialize(@push_id : UInt64)
    end

    # Returns `FrameType::MAX_PUSH_ID`.
    #
    # ```
    # HTTP3::MaxPushIdFrame.new(5_u64).type # => HTTP3::FrameType::MAX_PUSH_ID
    # ```
    def type : FrameType
      FrameType::MAX_PUSH_ID
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
    end

    # Decodes a `MaxPushIdFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if the payload does not
    # contain exactly one variable-length integer.
    #
    # ```
    # payload_io = IO::Memory.new(HTTP3::VarInt.encode(10_u64))
    # HTTP3::MaxPushIdFrame.decode(payload_io, 1_u64).push_id # => 10_u64
    # ```
    def self.decode(payload_io : IO, length : UInt64) : MaxPushIdFrame
      push_id = VarInt.decode(payload_io)

      # RFC 9114 Section 7.2.7: MAX_PUSH_ID frame must contain exactly one varint
      varint_size = VarInt.size(push_id)
      if length != varint_size.to_u64
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR,
          "MAX_PUSH_ID frame has incorrect length (expected #{varint_size}, got #{length})")
      end

      MaxPushIdFrame.new(push_id)
    end
  end
end
