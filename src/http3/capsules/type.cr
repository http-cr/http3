module HTTP3
  module Capsule
    # Capsule types defined in RFC 9297 and draft-ietf-webtrans-http3
    enum Type : UInt64
      DATAGRAM                     =   0x00
      REGISTER_DATAGRAM_NO_CONTEXT =   0x01 # Deprecated
      CLOSE_WEBTRANSPORT_SESSION   = 0x2843 # draft-ietf-webtrans-http3
      DRAIN_WEBTRANSPORT_SESSION   = 0x78ae # draft-ietf-webtrans-http3

      def to_u64 : UInt64
        value.to_u64
      end
    end
  end
end
