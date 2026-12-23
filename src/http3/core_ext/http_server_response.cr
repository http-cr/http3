require "http/server"

# Extends `HTTP::Server::Response` to automatically inject an `Alt-Svc` header
# on HTTP/1.1 and HTTP/2 responses when an HTTP/3 endpoint is bound.
#
# ```
# HTTP::Server::Response.http3_alt_svc = "h3=\":443\"; ma=86400"
# HTTP::Server::Response.http3_alt_svc # => "h3=\":443\"; ma=86400"
# ```
class HTTP::Server::Response
  # Class variable to store the Alt-Svc value
  # Set by HTTP::Server#bind_quic when a QUIC endpoint is bound
  @@http3_alt_svc : String?

  # Sets the `Alt-Svc` header value advertised on non-HTTP/3 responses.
  #
  # Automatically configured by `HTTP::Server#bind_quic`.
  #
  # ```
  # HTTP::Server::Response.http3_alt_svc = "h3=\":8443\""
  # ```
  def self.http3_alt_svc=(value : String)
    @@http3_alt_svc = value
  end

  # Returns the configured `Alt-Svc` header value, or `nil` if HTTP/3
  # advertisement is not enabled.
  #
  # ```
  # HTTP::Server::Response.http3_alt_svc # => "h3=\":8443\""
  # ```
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
