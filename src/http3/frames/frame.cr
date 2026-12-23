require "../varint"
require "./frame_type"

module HTTP3
  Log = ::Log.for(self)

  # Base class for all HTTP/3 frames
  abstract class Frame
    # Frame type identifier
    abstract def type : FrameType

    # Encode the frame to an IO
    def encode(io : IO) : Nil
      # Write frame type
      VarInt.encode(io, type.to_u64)

      # Write frame payload to a buffer to determine length
      payload_io = IO::Memory.new
      encode_payload(payload_io)
      payload = payload_io.to_slice

      # Write frame length
      VarInt.encode(io, payload.size.to_u64)

      # Write frame payload
      io.write(payload)
    end

    # Encode just the frame payload (called by encode)
    protected abstract def encode_payload(io : IO) : Nil

    # Encode the frame to Bytes
    def encode : Bytes
      io = IO::Memory.new
      encode(io)
      io.to_slice
    end

    MAX_FRAME_LENGTH = 16_777_216_u64 # 16 MiB safety cap

    def self.validate_length(length : UInt64) : Nil
      if length > MAX_FRAME_LENGTH
        raise HTTP3::Exception.new(
          HTTP3::Error::EXCESSIVE_LOAD,
          "Frame length #{length} exceeds maximum #{MAX_FRAME_LENGTH}"
        )
      end
    end

    # Decode a frame from an IO
    # Returns the frame type (as UInt64), length, and payload IO for further processing
    # Unknown frame types return their raw value and should be ignored per RFC 9114 Section 9
    def self.decode_header(io : IO) : {UInt64, UInt64, IO}
      frame_type_value = VarInt.decode(io)
      frame_length = VarInt.decode(io)

      validate_length(frame_length)

      # Read the frame payload
      payload = Bytes.new(frame_length.to_i32)
      io.read_fully(payload) if frame_length > 0
      payload_io = IO::Memory.new(payload, writable: false)

      {frame_type_value, frame_length, payload_io}
    end
  end
end
