require "./base"

module HTTP3
  module Capsule
    # DATAGRAM capsule (RFC 9297 Section 3.5)
    class DatagramCapsule < Base
      getter payload : Bytes

      def initialize(@payload : Bytes)
      end

      def type : Type
        Type::DATAGRAM
      end

      def encode(io : IO) : Nil
        VarInt.encode(io, Type::DATAGRAM.to_u64)
        VarInt.encode(io, @payload.size.to_u64)
        io.write(@payload)
      end

      protected def encode_payload(io : IO) : Nil
        io.write(@payload)
      end

      def self.decode(payload_io : IO, length : UInt64) : DatagramCapsule
        Base.validate_length(length)
        payload = Bytes.new(length.to_i32)
        payload_io.read_fully(payload) if length > 0
        DatagramCapsule.new(payload)
      end
    end
  end
end
