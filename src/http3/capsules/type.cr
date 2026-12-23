module HTTP3
  module Capsule
    # Registered Capsule type identifiers from RFC 9297 and `draft-ietf-webtrans-http3`.
    #
    # ```
    # HTTP3::Capsule::Type::DATAGRAM.to_u64                   # => 0x00_u64
    # HTTP3::Capsule::Type::CLOSE_WEBTRANSPORT_SESSION.to_u64 # => 0x2843_u64
    # ```
    enum Type : UInt64
      # `DATAGRAM` capsule (`0x00`, RFC 9297 Section 3.5).
      DATAGRAM = 0x00

      # Deprecated `REGISTER_DATAGRAM_NO_CONTEXT` capsule (`0x01`).
      REGISTER_DATAGRAM_NO_CONTEXT = 0x01

      # `CLOSE_WEBTRANSPORT_SESSION` capsule (`0x2843`, `draft-ietf-webtrans-http3`).
      CLOSE_WEBTRANSPORT_SESSION = 0x2843

      # `DRAIN_WEBTRANSPORT_SESSION` capsule (`0x78ae`, `draft-ietf-webtrans-http3`).
      DRAIN_WEBTRANSPORT_SESSION = 0x78ae

      # Returns the underlying `UInt64` wire value of this capsule type.
      #
      # ```
      # HTTP3::Capsule::Type::DRAIN_WEBTRANSPORT_SESSION.to_u64 # => 0x78ae_u64
      # ```
      def to_u64 : UInt64
        value.to_u64
      end
    end
  end
end
