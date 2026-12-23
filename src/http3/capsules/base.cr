require "../varint"
require "./type"

module HTTP3
  module Capsule
    # Safety cap on decoded capsule payload length (1 MiB) to prevent memory exhaustion.
    #
    # ```
    # HTTP3::Capsule::MAX_CAPSULE_LENGTH # => 1_048_576_u64
    # ```
    MAX_CAPSULE_LENGTH = 1_048_576_u64 # 1 MiB safety cap

    # Abstract base class for all HTTP/3 capsules (RFC 9297).
    #
    # Subclasses implement `#type` and `#encode_payload` to serialize their
    # capsule-specific payload.
    #
    # ```
    # capsule = HTTP3::Capsule::DatagramCapsule.new("hello".to_slice)
    # bytes = capsule.encode
    # decoded = HTTP3::Capsule.decode(IO::Memory.new(bytes))
    # ```
    abstract class Base
      # Returns the capsule type identifier (`Type` enum or raw `UInt64`).
      #
      # ```
      # HTTP3::Capsule::DatagramCapsule.new(Bytes.empty).type # => HTTP3::Capsule::Type::DATAGRAM
      # ```
      abstract def type : Type | UInt64

      # Encodes this capsule (type, length, and payload) into `io`.
      #
      # ```
      # io = IO::Memory.new
      # HTTP3::Capsule::DrainWebTransportSessionCapsule.new.encode(io)
      # io.size > 0 # => true
      # ```
      def encode(io : IO) : Nil
        type_value = self.type
        type_u64 = type_value.is_a?(Type) ? type_value.to_u64 : type_value.as(UInt64)
        VarInt.encode(io, type_u64)

        payload_io = IO::Memory.new
        encode_payload(payload_io)
        payload = payload_io.to_slice

        VarInt.encode(io, payload.size.to_u64)
        io.write(payload)
      end

      protected abstract def encode_payload(io : IO) : Nil

      # Encodes this capsule and returns the serialized `Bytes`.
      #
      # ```
      # bytes = HTTP3::Capsule::DatagramCapsule.new("ok".to_slice).encode
      # bytes.size # => 4
      # ```
      def encode : Bytes
        io = IO::Memory.new
        encode(io)
        io.to_slice
      end

      # Validates that `length` does not exceed `MAX_CAPSULE_LENGTH`.
      #
      # Raises `HTTP3::Exception` with `Error::EXCESSIVE_LOAD` if `length` is too large.
      #
      # ```
      # HTTP3::Capsule::Base.validate_length(1024_u64)
      # ```
      def self.validate_length(length : UInt64) : Nil
        if length > MAX_CAPSULE_LENGTH
          raise HTTP3::Exception.new(
            HTTP3::Error::EXCESSIVE_LOAD,
            "Capsule length #{length} exceeds maximum #{MAX_CAPSULE_LENGTH}"
          )
        end
      end

      # Reads a capsule header (type and length varints) and its bounded payload
      # from `io`, returning `{capsule_type_value, capsule_length, payload_io}`.
      #
      # Raises `HTTP3::Exception` (`Error::EXCESSIVE_LOAD`) if the length exceeds
      # `MAX_CAPSULE_LENGTH`, or `IO::EOFError` on truncated input.
      #
      # ```
      # wire = HTTP3::Capsule::DatagramCapsule.new("hi".to_slice).encode
      # type_val, len, payload_io = HTTP3::Capsule::Base.decode_header(IO::Memory.new(wire))
      # type_val # => 0_u64
      # len      # => 2_u64
      # ```
      def self.decode_header(io : IO) : {UInt64, UInt64, IO}
        capsule_type_value = VarInt.decode(io)
        capsule_length = VarInt.decode(io)

        validate_length(capsule_length)

        payload = Bytes.new(capsule_length.to_i32)
        io.read_fully(payload) if capsule_length > 0
        payload_io = IO::Memory.new(payload, writable: false)

        {capsule_type_value, capsule_length, payload_io}
      end
    end
  end
end
