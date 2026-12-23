require "./base"

module HTTP3
  module Capsule
    # Unknown capsule type (RFC 9297: MUST be silently ignored)
    class UnknownCapsule < Base
      getter capsule_type : UInt64
      getter payload : Bytes

      def initialize(@capsule_type : UInt64, @payload : Bytes)
      end

      def type : UInt64
        @capsule_type
      end

      protected def encode_payload(io : IO) : Nil
        io.write(@payload)
      end

      def self.decode(capsule_type : UInt64, payload_io : IO, length : UInt64) : UnknownCapsule
        Base.validate_length(length)
        payload = Bytes.new(length.to_i32)
        payload_io.read_fully(payload) if length > 0
        UnknownCapsule.new(capsule_type, payload)
      end
    end
  end
end
