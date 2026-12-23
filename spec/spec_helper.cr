require "spec"
require "./support/mock_quic"

# Require http3 after mock is loaded
require "../src/http3"
require "../src/http3/server" # For HTTP::Server extensions

# Make MockQUIC classes implement HTTP3 protocols
module MockQUIC
  class Session
    include HTTP3::SessionProtocol
  end

  class Stream
    include HTTP3::StreamProtocol
  end
end
