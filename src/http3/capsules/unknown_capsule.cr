require "./base"

module HTTP3
  module Capsule
    # Represents an unrecognized capsule type (RFC 9297 Section 3.2).
    #
    # Per RFC 9297, endpoints MUST silently ignore capsules with unknown types.
    # `Capsule.decode` returns an `UnknownCapsule` preserving the raw type and
    # payload so callers can safely skip or inspect it.
    #
    # ```
    # capsule = HTTP3::Capsule::UnknownCapsule.new(0x9999_u64, "ext".to_slice)
    # capsule.type # => 0x9999_u64
    # ```
    class UnknownCapsule < Base
      # The raw unrecognized capsule type identifier.
      #
      # ```
      # capsule = HTTP3::Capsule::UnknownCapsule.new(0x1234_u64, Bytes.empty)
      # capsule.capsule_type # => 0x1234_u64
      # ```
      getter capsule_type : UInt64

      # The raw payload bytes of the unrecognized capsule.
      #
      # ```
      # capsule = HTTP3::Capsule::UnknownCapsule.new(0x1234_u64, Bytes[1, 2])
      # capsule.payload # => Bytes[1, 2]
      # ```
      getter payload : Bytes

      # Creates a new `UnknownCapsule` with the given `capsule_type` and `payload`.
      #
      # ```
      # capsule = HTTP3::Capsule::UnknownCapsule.new(0x99_u64, "raw".to_slice)
      # ```
      def initialize(@capsule_type : UInt64, @payload : Bytes)
      end

      # Returns the raw `UInt64` capsule type identifier.
      #
      # ```
      # HTTP3::Capsule::UnknownCapsule.new(0x99_u64, Bytes.empty).type # => 0x99_u64
      # ```
      def type : UInt64
        @capsule_type
      end

      protected def encode_payload(io : IO) : Nil
        io.write(@payload)
      end

      # Decodes an `UnknownCapsule` of `length` bytes with `capsule_type` from `payload_io`.
      #
      # ```
      # capsule = HTTP3::Capsule::UnknownCapsule.decode(0x99_u64, IO::Memory.new("ab".to_slice), 2_u64)
      # String.new(capsule.payload) # => "ab"
      # ```
      def self.decode(capsule_type : UInt64, payload_io : IO, length : UInt64) : UnknownCapsule
        Base.validate_length(length)
        payload = Bytes.new(length.to_i32)
        payload_io.read_fully(payload) if length > 0
        UnknownCapsule.new(capsule_type, payload)
      end
    end
  end
end
