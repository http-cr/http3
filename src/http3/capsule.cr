require "./varint"
require "./capsules/type"
require "./capsules/base"
require "./capsules/datagram_capsule"
require "./capsules/web_transport_capsules"
require "./capsules/unknown_capsule"

module HTTP3
  # HTTP Capsule Protocol (RFC 9297) and WebTransport Capsules (`draft-ietf-webtrans-http3`).
  #
  # Capsules are length-prefixed frames carried in the data stream of an
  # Extended CONNECT request (such as HTTP/3 Datagrams over TCP/streams or
  # WebTransport session control messages):
  #
  # - Capsule Type (varint)
  # - Capsule Length (varint)
  # - Capsule Value (variable-length bytes)
  #
  # ```
  # capsule = HTTP3::Capsule::DatagramCapsule.new("ping".to_slice)
  # wire = capsule.encode
  # decoded = HTTP3::Capsule.decode(IO::Memory.new(wire))
  # decoded.as(HTTP3::Capsule::DatagramCapsule).payload # => "ping".to_slice
  # ```
  module Capsule
    # Decodes the next capsule from `io`, returning a concrete `Base` subclass.
    #
    # Known capsule types (`DATAGRAM`, `CLOSE_WEBTRANSPORT_SESSION`,
    # `DRAIN_WEBTRANSPORT_SESSION`) are returned as their typed subclasses;
    # unrecognized types are returned as `UnknownCapsule` so callers can
    # silently ignore them per RFC 9297.
    #
    # ```
    # wire = HTTP3::Capsule::DrainWebTransportSessionCapsule.new.encode
    # capsule = HTTP3::Capsule.decode(IO::Memory.new(wire))
    # capsule.is_a?(HTTP3::Capsule::DrainWebTransportSessionCapsule) # => true
    # ```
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
