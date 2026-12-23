require "./base"

module HTTP3
  module Capsule
    # CLOSE_WEBTRANSPORT_SESSION capsule (0x2843, draft-ietf-webtrans-http3)
    class CloseWebTransportSessionCapsule < Base
      getter error_code : UInt32
      getter error_message : String

      def initialize(@error_code : UInt32, @error_message : String = "")
      end

      def type : UInt64
        Type::CLOSE_WEBTRANSPORT_SESSION.to_u64
      end

      def encode(io : IO) : Nil
        VarInt.encode(io, Type::CLOSE_WEBTRANSPORT_SESSION.to_u64)
        VarInt.encode(io, (4 + @error_message.bytesize).to_u64)
        encode_payload(io)
      end

      protected def encode_payload(io : IO) : Nil
        io.write_bytes(@error_code, IO::ByteFormat::BigEndian)
        io.write(@error_message.to_slice)
      end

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

    # DRAIN_WEBTRANSPORT_SESSION capsule (0x78ae, draft-ietf-webtrans-http3)
    class DrainWebTransportSessionCapsule < Base
      def type : UInt64
        Type::DRAIN_WEBTRANSPORT_SESSION.to_u64
      end

      def encode(io : IO) : Nil
        VarInt.encode(io, Type::DRAIN_WEBTRANSPORT_SESSION.to_u64)
        VarInt.encode(io, 0_u64)
      end

      protected def encode_payload(io : IO) : Nil
      end

      def self.decode(payload_io : IO, length : UInt64) : DrainWebTransportSessionCapsule
        if length != 0
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "DRAIN_WEBTRANSPORT_SESSION capsule must have 0 length")
        end
        DrainWebTransportSessionCapsule.new
      end
    end
  end
end
