require "./error"

module HTTP3
  # The server did not accept an extended CONNECT request. See
  # `Tunnel#wait_accepted`.
  class TunnelRefusedError < Error
    getter response : ResponseHead

    def initialize(@response : ResponseHead)
      super("The server refused with status #{@response.status.code}")
    end
  end
end
