# Capsule Protocol (RFC 9297) & WebTransport Capsules (draft-ietf-webtrans-http3)
#
# Capsule Format:
#   Capsule Type (varint)
#   Capsule Length (varint)
#   Capsule Value (variable length)

require "./varint"
require "./capsules/type"
require "./capsules/base"
require "./capsules/datagram_capsule"
require "./capsules/web_transport_capsules"
require "./capsules/unknown_capsule"

module HTTP3
  module Capsule
    def self.decode(io : IO) : Base
      capsule_type_value, capsule_length, payload_io = Base.decode_header(io)

      case capsule_type_value
      when Type::DATAGRAM.value
        DatagramCapsule.decode(payload_io, capsule_length)
      when Type::CLOSE_WEBTRANSPORT_SESSION.value
        CloseWebTransportSessionCapsule.decode(payload_io, capsule_length)
      when Type::DRAIN_WEBTRANSPORT_SESSION.value
        DrainWebTransportSessionCapsule.decode(payload_io, capsule_length)
      else
        UnknownCapsule.decode(capsule_type_value, payload_io, capsule_length)
      end
    end
  end
end
