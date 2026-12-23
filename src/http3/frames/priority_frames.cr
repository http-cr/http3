require "./frame"

module HTTP3
  # PRIORITY_UPDATE frame (RFC 9218 Section 7.1)
  # Updates the priority of a request stream or push stream
  class PriorityUpdateFrame < Frame
    getter element_id : UInt64
    getter priority_field_value : String

    def initialize(@element_id : UInt64, @priority_field_value : String)
    end

    def type : FrameType
      FrameType::PRIORITY_UPDATE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @element_id)
      io.write(@priority_field_value.to_slice)
    end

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

  # PUSH_PRIORITY_UPDATE frame (RFC 9218 Section 7.1)
  # Updates the priority of a push stream
  # Identical to PRIORITY_UPDATE but uses a different frame type
  class PushPriorityUpdateFrame < Frame
    getter push_id : UInt64
    getter priority_field_value : String

    def initialize(@push_id : UInt64, @priority_field_value : String)
    end

    def type : FrameType
      FrameType::PUSH_PRIORITY_UPDATE
    end

    protected def encode_payload(io : IO) : Nil
      VarInt.encode(io, @push_id)
      io.write(@priority_field_value.to_slice)
    end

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
