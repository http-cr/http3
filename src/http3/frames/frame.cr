require "../varint"
require "./frame_type"

module HTTP3
  # :nodoc:
  # Structured logger for the `HTTP3` module.
  #
  # ```
  # HTTP3::Log.info { "HTTP/3 connection established" }
  # ```
  Log = ::Log.for(self)

  # Abstract base class for all HTTP/3 frames (RFC 9114 Section 7.1).
  #
  # Every HTTP/3 frame is encoded on the wire as:
  # - Frame Type (varint)
  # - Frame Length (varint)
  # - Frame Payload (variable-length bytes)
  #
  # ```
  # frame = HTTP3::DataFrame.new("hello".to_slice)
  # wire = frame.encode
  # type_val, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # type_val # => 0_u64
  # len      # => 5_u64
  # ```
  abstract class Frame
    # Returns the `FrameType` enum value identifying this frame.
    #
    # ```
    # HTTP3::DataFrame.new(Bytes.empty).type # => HTTP3::FrameType::DATA
    # ```
    abstract def type : FrameType

    # Encodes this frame (type, length, and payload) and writes it to `io`.
    #
    # ```
    # io = IO::Memory.new
    # HTTP3::GoawayFrame.new(4_u64).encode(io)
    # io.size > 0 # => true
    # ```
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

    # Encodes this frame and returns the serialized `Bytes`.
    #
    # ```
    # bytes = HTTP3::CancelPushFrame.new(0_u64).encode
    # bytes # => Bytes[0x03, 0x01, 0x00]
    # ```
    def encode : Bytes
      io = IO::Memory.new
      encode(io)
      io.to_slice
    end

    # Safety cap on decoded frame payload length (16 MiB) to prevent memory exhaustion.
    #
    # ```
    # HTTP3::Frame::MAX_FRAME_LENGTH # => 16_777_216_u64
    # ```
    MAX_FRAME_LENGTH = 16_777_216_u64 # 16 MiB safety cap

    # Validates that `length` does not exceed `MAX_FRAME_LENGTH`.
    #
    # Raises `HTTP3::Exception` (`Error::EXCESSIVE_LOAD`) if `length` exceeds the limit.
    #
    # ```
    # HTTP3::Frame.validate_length(4096_u64)
    # ```
    def self.validate_length(length : UInt64) : Nil
      if length > MAX_FRAME_LENGTH
        raise HTTP3::Exception.new(
          HTTP3::Error::EXCESSIVE_LOAD,
          "Frame length #{length} exceeds maximum #{MAX_FRAME_LENGTH}"
        )
      end
    end

    # Decodes the frame type, payload length, and bounded payload `IO` from `io`.
    #
    # Returns `{frame_type_value, frame_length, payload_io}`. Unknown frame
    # types return their raw `UInt64` identifier so callers can ignore them per
    # RFC 9114 Section 9.
    #
    # ```
    # wire = HTTP3::GoawayFrame.new(8_u64).encode
    # type_val, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # type_val # => HTTP3::FrameType::GOAWAY.to_u64
    # len      # => 1_u64
    # ```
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
