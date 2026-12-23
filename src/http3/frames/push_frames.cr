require "./frame"

module HTTP3
  # CANCEL_PUSH frame (RFC 9114 Section 7.2.3)
  # Cancels a server push
  class CancelPushFrame < Frame
    getter push_id : UInt64

    def initialize(@push_id : UInt64)
    end

    def type : FrameType
      FrameType::CANCEL_PUSH
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
    end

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

  # PUSH_PROMISE frame (RFC 9114 Section 7.2.5)
  # Notifies the peer of a server push
  class PushPromiseFrame < Frame
    getter push_id : UInt64
    getter encoded_headers : Bytes

    def initialize(@push_id : UInt64, @encoded_headers : Bytes)
    end

    def type : FrameType
      FrameType::PUSH_PROMISE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
      io.write(@encoded_headers)
    end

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

  # MAX_PUSH_ID frame (RFC 9114 Section 7.2.7)
  # Informs the peer of the maximum push ID that can be used
  class MaxPushIdFrame < Frame
    getter push_id : UInt64

    def initialize(@push_id : UInt64)
    end

    def type : FrameType
      FrameType::MAX_PUSH_ID
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
    end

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
