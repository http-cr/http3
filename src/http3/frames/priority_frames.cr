require "./frame"

module HTTP3
  # HTTP/3 `PRIORITY_UPDATE` frame (`0x0F`, RFC 9218 Section 7.1).
  #
  # Sent by a client on the control stream to reprioritize a request stream
  # identified by `element_id`.
  #
  # ```
  # frame = HTTP3::PriorityUpdateFrame.new(4_u64, "u=1, i")
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::PriorityUpdateFrame.decode(payload_io, len)
  # decoded.element_id           # => 4_u64
  # decoded.priority_field_value # => "u=1, i"
  # ```
  class PriorityUpdateFrame < Frame
    # The prioritized request stream ID.
    #
    # ```
    # HTTP3::PriorityUpdateFrame.new(4_u64, "u=0").element_id # => 4_u64
    # ```
    getter element_id : UInt64

    # The RFC 9218 Structured Field `Priority` value (e.g., `"u=1, i"`).
    #
    # ```
    # HTTP3::PriorityUpdateFrame.new(4_u64, "u=1, i").priority_field_value # => "u=1, i"
    # ```
    getter priority_field_value : String

    # Creates a new `PriorityUpdateFrame` for `element_id` with `priority_field_value`.
    #
    # ```
    # frame = HTTP3::PriorityUpdateFrame.new(0_u64, "u=2")
    # ```
    def initialize(@element_id : UInt64, @priority_field_value : String)
    end

    # Returns `FrameType::PRIORITY_UPDATE`.
    #
    # ```
    # HTTP3::PriorityUpdateFrame.new(0_u64, "u=3").type # => HTTP3::FrameType::PRIORITY_UPDATE
    # ```
    def type : FrameType
      FrameType::PRIORITY_UPDATE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @element_id)
      io.write(@priority_field_value.to_slice)
    end

    # Decodes a `PriorityUpdateFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if `length` is smaller
    # than the encoded `element_id`.
    #
    # ```
    # wire = HTTP3::PriorityUpdateFrame.new(4_u64, "u=0").encode
    # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # frame = HTTP3::PriorityUpdateFrame.decode(payload_io, len)
    # frame.priority_field_value # => "u=0"
    # ```
    def self.decode(payload_io : IO, length : UInt64) : PriorityUpdateFrame
      Frame.validate_length(length)
      element_id = VarInt.decode(payload_io)

      # Remaining bytes are the priority field value
      element_id_size = VarInt.size(element_id).to_u64
      if length < element_id_size
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR, "PRIORITY_UPDATE frame length smaller than element ID")
      end
      priority_field_size = (length - element_id_size).to_i32
      priority_field_bytes = Bytes.new(priority_field_size)
      payload_io.read_fully(priority_field_bytes) if priority_field_size > 0
      priority_field_value = String.new(priority_field_bytes)

      PriorityUpdateFrame.new(element_id, priority_field_value)
    end
  end

  # HTTP/3 `PUSH_PRIORITY_UPDATE` frame (`0x10`, RFC 9218 Section 7.1).
  #
  # Sent by a client on the control stream to reprioritize a server push
  # identified by `push_id`.
  #
  # ```
  # frame = HTTP3::PushPriorityUpdateFrame.new(0_u64, "u=5, i")
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::PushPriorityUpdateFrame.decode(payload_io, len)
  # decoded.push_id              # => 0_u64
  # decoded.priority_field_value # => "u=5, i"
  # ```
  class PushPriorityUpdateFrame < Frame
    # The prioritized push ID.
    #
    # ```
    # HTTP3::PushPriorityUpdateFrame.new(2_u64, "u=4").push_id # => 2_u64
    # ```
    getter push_id : UInt64

    # The RFC 9218 Structured Field `Priority` value (e.g., `"u=5, i"`).
    #
    # ```
    # HTTP3::PushPriorityUpdateFrame.new(2_u64, "u=4").priority_field_value # => "u=4"
    # ```
    getter priority_field_value : String

    # Creates a new `PushPriorityUpdateFrame` for `push_id` with `priority_field_value`.
    #
    # ```
    # frame = HTTP3::PushPriorityUpdateFrame.new(1_u64, "u=2, i")
    # ```
    def initialize(@push_id : UInt64, @priority_field_value : String)
    end

    # Returns `FrameType::PUSH_PRIORITY_UPDATE`.
    #
    # ```
    # HTTP3::PushPriorityUpdateFrame.new(0_u64, "u=3").type # => HTTP3::FrameType::PUSH_PRIORITY_UPDATE
    # ```
    def type : FrameType
      FrameType::PUSH_PRIORITY_UPDATE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
      io.write(@priority_field_value.to_slice)
    end

    # Decodes a `PushPriorityUpdateFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::FRAME_ERROR`) if `length` is smaller
    # than the encoded `push_id`.
    #
    # ```
    # wire = HTTP3::PushPriorityUpdateFrame.new(1_u64, "i").encode
    # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # frame = HTTP3::PushPriorityUpdateFrame.decode(payload_io, len)
    # frame.push_id # => 1_u64
    # ```
    def self.decode(payload_io : IO, length : UInt64) : PushPriorityUpdateFrame
      Frame.validate_length(length)
      push_id = VarInt.decode(payload_io)

      # Remaining bytes are the priority field value
      push_id_size = VarInt.size(push_id).to_u64
      if length < push_id_size
        raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR, "PUSH_PRIORITY_UPDATE frame length smaller than push ID")
      end
      priority_field_size = (length - push_id_size).to_i32
      priority_field_bytes = Bytes.new(priority_field_size)
      payload_io.read_fully(priority_field_bytes) if priority_field_size > 0
      priority_field_value = String.new(priority_field_bytes)

      PushPriorityUpdateFrame.new(push_id, priority_field_value)
    end
  end
end
