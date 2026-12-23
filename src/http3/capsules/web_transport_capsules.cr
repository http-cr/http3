require "./base"

module HTTP3
  module Capsule
    # `CLOSE_WEBTRANSPORT_SESSION` capsule (`0x2843`, `draft-ietf-webtrans-http3`).
    #
    # Sent on the WebTransport CONNECT stream to cleanly terminate a session
    # with a 32-bit application error code and an optional UTF-8 error message.
    #
    # ```
    # capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(0_u32, "goodbye")
    # wire = capsule.encode
    # decoded = HTTP3::Capsule.decode(IO::Memory.new(wire)).as(HTTP3::Capsule::CloseWebTransportSessionCapsule)
    # decoded.error_code    # => 0_u32
    # decoded.error_message # => "goodbye"
    # ```
    class CloseWebTransportSessionCapsule < Base
      # Application-defined 32-bit error code (`0` indicates normal closure).
      #
      # ```
      # capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(42_u32, "done")
      # capsule.error_code # => 42_u32
      # ```
      getter error_code : UInt32

      # Optional UTF-8 reason string explaining why the session was closed.
      #
      # ```
      # capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(0_u32, "shutdown")
      # capsule.error_message # => "shutdown"
      # ```
      getter error_message : String

      # Creates a new `CloseWebTransportSessionCapsule` with `error_code` and
      # an optional `error_message`.
      #
      # ```
      # capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(0_u32, "normal close")
      # ```
      def initialize(@error_code : UInt32, @error_message : String = "")
      end

      # Returns `Type::CLOSE_WEBTRANSPORT_SESSION.to_u64` (`0x2843_u64`).
      #
      # ```
      # HTTP3::Capsule::CloseWebTransportSessionCapsule.new(0_u32).type # => 0x2843_u64
      # ```
      def type : UInt64
        Type::CLOSE_WEBTRANSPORT_SESSION.to_u64
      end

      # Encodes this capsule directly into `io`.
      #
      # ```
      # io = IO::Memory.new
      # HTTP3::Capsule::CloseWebTransportSessionCapsule.new(0_u32, "bye").encode(io)
      # io.size > 0 # => true
      # ```
      def encode(io : IO) : Nil
        VarInt.encode(io, Type::CLOSE_WEBTRANSPORT_SESSION.to_u64)
        VarInt.encode(io, (4 + @error_message.bytesize).to_u64)
        encode_payload(io)
      end

      protected def encode_payload(io : IO) : Nil
        io.write_bytes(@error_code, IO::ByteFormat::BigEndian)
        io.write(@error_message.to_slice)
      end

      # Decodes a `CloseWebTransportSessionCapsule` of `length` bytes from `payload_io`.
      #
      # Raises `HTTP3::Exception` (`Error::MESSAGE_ERROR`) if `length < 4`.
      #
      # ```
      # io = IO::Memory.new
      # io.write_bytes(1_u32, IO::ByteFormat::BigEndian)
      # io.print("err")
      # io.rewind
      # capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.decode(io, 7_u64)
      # capsule.error_code    # => 1_u32
      # capsule.error_message # => "err"
      # ```
      def self.decode(payload_io : IO, length : UInt64) : CloseWebTransportSessionCapsule
        Base.validate_length(length)
        if length < 4
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "CLOSE_WEBTRANSPORT_SESSION capsule too short (#{length} < 4)")
        end

        error_code = payload_io.read_bytes(UInt32, IO::ByteFormat::BigEndian)
        message_size = (length - 4).to_i32
        error_message = message_size > 0 ? payload_io.read_string(message_size) : ""

        CloseWebTransportSessionCapsule.new(error_code, error_message)
      end
    end

    # `DRAIN_WEBTRANSPORT_SESSION` capsule (`0x78ae`, `draft-ietf-webtrans-http3`).
    #
    # Signals to the peer that the WebTransport session is draining and no new
    # streams should be opened. Carries an empty payload (`length == 0`).
    #
    # ```
    # capsule = HTTP3::Capsule::DrainWebTransportSessionCapsule.new
    # wire = capsule.encode
    # HTTP3::Capsule.decode(IO::Memory.new(wire)).is_a?(HTTP3::Capsule::DrainWebTransportSessionCapsule) # => true
    # ```
    class DrainWebTransportSessionCapsule < Base
      # Returns `Type::DRAIN_WEBTRANSPORT_SESSION.to_u64` (`0x78ae_u64`).
      #
      # ```
      # HTTP3::Capsule::DrainWebTransportSessionCapsule.new.type # => 0x78ae_u64
      # ```
      def type : UInt64
        Type::DRAIN_WEBTRANSPORT_SESSION.to_u64
      end

      # Encodes this zero-length capsule directly into `io`.
      #
      # ```
      # io = IO::Memory.new
      # HTTP3::Capsule::DrainWebTransportSessionCapsule.new.encode(io)
      # io.size > 0 # => true
      # ```
      def encode(io : IO) : Nil
        VarInt.encode(io, Type::DRAIN_WEBTRANSPORT_SESSION.to_u64)
        VarInt.encode(io, 0_u64)
      end

      protected def encode_payload(io : IO) : Nil
      end

      # Decodes a `DrainWebTransportSessionCapsule` from `payload_io`.
      #
      # Raises `HTTP3::Exception` (`Error::MESSAGE_ERROR`) if `length != 0`.
      #
      # ```
      # capsule = HTTP3::Capsule::DrainWebTransportSessionCapsule.decode(IO::Memory.new, 0_u64)
      # capsule.type # => 0x78ae_u64
      # ```
      def self.decode(payload_io : IO, length : UInt64) : DrainWebTransportSessionCapsule
        if length != 0
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "DRAIN_WEBTRANSPORT_SESSION capsule must have 0 length")
        end
        DrainWebTransportSessionCapsule.new
      end
    end
  end
end
