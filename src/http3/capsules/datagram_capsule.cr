require "./base"

module HTTP3
  module Capsule
    # `DATAGRAM` capsule (`0x00`, RFC 9297 Section 3.5).
    #
    # Carries an HTTP Datagram payload over a reliable stream when QUIC
    # datagrams are not used or when proxying over HTTP/1.1 or HTTP/2.
    #
    # ```
    # capsule = HTTP3::Capsule::DatagramCapsule.new("payload".to_slice)
    # wire = capsule.encode
    # decoded = HTTP3::Capsule.decode(IO::Memory.new(wire)).as(HTTP3::Capsule::DatagramCapsule)
    # String.new(decoded.payload) # => "payload"
    # ```
    class DatagramCapsule < Base
      # The raw datagram payload bytes.
      #
      # ```
      # capsule = HTTP3::Capsule::DatagramCapsule.new("hi".to_slice)
      # String.new(capsule.payload) # => "hi"
      # ```
      getter payload : Bytes

      # Creates a new `DatagramCapsule` wrapping `payload`.
      #
      # ```
      # capsule = HTTP3::Capsule::DatagramCapsule.new(Bytes[1, 2, 3])
      # ```
      def initialize(@payload : Bytes)
      end

      # Returns `Type::DATAGRAM`.
      #
      # ```
      # HTTP3::Capsule::DatagramCapsule.new(Bytes.empty).type # => HTTP3::Capsule::Type::DATAGRAM
      # ```
      def type : Type
        Type::DATAGRAM
      end

      # Encodes this `DATAGRAM` capsule directly to `io`.
      #
      # ```
      # io = IO::Memory.new
      # HTTP3::Capsule::DatagramCapsule.new("a".to_slice).encode(io)
      # io.to_slice # => Bytes[0x00, 0x01, 0x61]
      # ```
      def encode(io : IO) : Nil
        VarInt.encode(io, Type::DATAGRAM.to_u64)
        VarInt.encode(io, @payload.size.to_u64)
        io.write(@payload)
      end

      protected def encode_payload(io : IO) : Nil
        io.write(@payload)
      end

      # Decodes a `DatagramCapsule` of `length` bytes from `payload_io`.
      #
      # ```
      # payload_io = IO::Memory.new("hi".to_slice)
      # capsule = HTTP3::Capsule::DatagramCapsule.decode(payload_io, 2_u64)
      # String.new(capsule.payload) # => "hi"
      # ```
      def self.decode(payload_io : IO, length : UInt64) : DatagramCapsule
        Base.validate_length(length)
        payload = Bytes.new(length.to_i32)
        payload_io.read_fully(payload) if length > 0
        DatagramCapsule.new(payload)
      end
    end
  end
end
