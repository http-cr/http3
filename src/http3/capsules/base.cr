require "../varint"
require "./type"

module HTTP3
  module Capsule
    MAX_CAPSULE_LENGTH = 1_048_576_u64 # 1 MiB safety cap

    # Base class for all capsules
    abstract class Base
      abstract def type : Type | UInt64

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

      def encode : Bytes
        io = IO::Memory.new
        encode(io)
        io.to_slice
      end

      def self.validate_length(length : UInt64) : Nil
        if length > MAX_CAPSULE_LENGTH
          raise HTTP3::Exception.new(
            HTTP3::Error::EXCESSIVE_LOAD,
            "Capsule length #{length} exceeds maximum #{MAX_CAPSULE_LENGTH}"
          )
        end
      end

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
