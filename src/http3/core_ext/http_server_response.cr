require "http/server"

# HTTP::Server::Response extension for Alt-Svc header injection
#
# This automatically adds the Alt-Svc header to HTTP/1.1 and HTTP/2 responses
# to advertise HTTP/3 availability.
#
# The Alt-Svc header tells clients that the same service is available over HTTP/3
# on the specified port, allowing them to upgrade on subsequent connections.

class HTTP::Server::Response
  # Class variable to store the Alt-Svc value
  # Set by HTTP::Server#bind_quic when a QUIC endpoint is bound
  @@http3_alt_svc : String?

  # Set the Alt-Svc value to advertise HTTP/3
  def self.http3_alt_svc=(value : String)
    @@http3_alt_svc = value
  end

  # Get the current Alt-Svc value
  def self.http3_alt_svc : String?
    @@http3_alt_svc
  end

  # Override write_headers to inject Alt-Svc header
  #
  # This is called when headers are being written to the response.
  # We inject the Alt-Svc header here if:
  # 1. HTTP/3 is available (@@http3_alt_svc is set)
  # 2. The response doesn't already have an Alt-Svc header
  # 3. This is an HTTP/1.1 or HTTP/2 connection (not already HTTP/3)
  private def write_headers_to_io(io : IO, version : String?) : Nil
    # Inject Alt-Svc header if HTTP/3 is available
    if alt_svc = @@http3_alt_svc
      # Only add if not already set and not already using HTTP/3
      if !headers.has_key?("alt-svc") && version != "HTTP/3"
        headers["alt-svc"] = alt_svc
      end
    end

    # Call original method
    previous_def
  end
end
