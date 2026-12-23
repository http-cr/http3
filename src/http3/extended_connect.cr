require "http/headers"
require "./web_transport_session"

module HTTP3
  # Extended CONNECT protocol dispatcher (RFC 9220).
  #
  # Dispatches HTTP/3 `CONNECT` requests carrying a `:protocol` pseudo-header
  # (such as `"websocket"` or `"webtransport"`) to registered protocol handlers.
  #
  # ```
  # handler = HTTP3::ExtendedConnectHandler.new
  # handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebTransport) do |stream, headers|
  #   session = HTTP3::WebTransportSession.new(stream, headers[":path"], headers)
  #   session.accept
  # end
  # ```
  class ExtendedConnectHandler
    # :nodoc:
    # Structured logger for Extended CONNECT dispatch.
    #
    # ```
    # HTTP3::ExtendedConnectHandler::Log.info { "Extended CONNECT registered" }
    # ```
    Log = ::Log.for(self)

    # Recognized `:protocol` pseudo-header values for Extended CONNECT (RFC 9220).
    #
    # ```
    # proto = HTTP3::ExtendedConnectHandler::Protocol.from_string("webtransport")
    # proto.to_s # => "webtransport"
    # ```
    enum Protocol
      # WebSocket over HTTP/3 (`:protocol = "websocket"`, RFC 9220).
      WebSocket

      # WebTransport over HTTP/3 (`:protocol = "webtransport"`, `draft-ietf-webtrans-http3`).
      WebTransport

      # Unrecognized `:protocol` value.
      Unknown

      # Parses a `:protocol` header string (case-insensitively) into a `Protocol` enum value.
      #
      # ```
      # HTTP3::ExtendedConnectHandler::Protocol.from_string("websocket") # => HTTP3::ExtendedConnectHandler::Protocol::WebSocket
      # ```
      def self.from_string(value : String) : Protocol
        case value.downcase
        when "websocket"
          WebSocket
        when "webtransport"
          WebTransport
        else
          Unknown
        end
      end

      # Returns the canonical lowercase `:protocol` string for this value.
      #
      # ```
      # HTTP3::ExtendedConnectHandler::Protocol::WebTransport.to_s # => "webtransport"
      # ```
      def to_s : String
        case self
        when WebSocket
          "websocket"
        when WebTransport
          "webtransport"
        else
          "unknown"
        end
      end
    end

    # Callback proc type invoked for a matched Extended CONNECT request.
    #
    # ```
    # cb : HTTP3::ExtendedConnectHandler::ProtocolHandler = ->(stream : HTTP3::Stream, headers : HTTP::Headers) { nil }
    # ```
    alias ProtocolHandler = Proc(Stream, HTTP::Headers, Nil)

    # Protocol handlers
    @handlers : Hash(Protocol, ProtocolHandler)

    # Creates an empty `ExtendedConnectHandler` with no registered protocols.
    #
    # ```
    # handler = HTTP3::ExtendedConnectHandler.new
    # ```
    def initialize
      @handlers = Hash(Protocol, ProtocolHandler).new
    end

    # Registers a handler block for the given `protocol`.
    #
    # ```
    # handler = HTTP3::ExtendedConnectHandler.new
    # handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebSocket) do |stream, headers|
    #   HTTP3::ExtendedConnectHandler.send_success_response(stream)
    # end
    # ```
    def register(protocol : Protocol, &handler : Stream, HTTP::Headers ->)
      @handlers[protocol] = handler
    end

    # Validates and dispatches an Extended CONNECT request on `stream`.
    #
    # Returns `true` if a handler was registered for the requested `:protocol`
    # and invoked, or `false` if no handler is registered. Raises
    # `HTTP3::Exception` (`Error::MESSAGE_ERROR`) if required pseudo-headers are missing.
    #
    # ```
    # handled = handler.handle(stream, headers)
    # ```
    def handle(stream : Stream, headers : HTTP::Headers) : Bool
      # Validate that this is an extended CONNECT request
      unless headers[":method"]? == "CONNECT"
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Extended CONNECT handler called for non-CONNECT request"
        )
      end

      # Get :protocol pseudo-header
      protocol_value = headers[":protocol"]?
      unless protocol_value
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "CONNECT request missing :protocol pseudo-header"
        )
      end

      protocol = Protocol.from_string(protocol_value)

      # Check if we have a handler for this protocol
      handler = @handlers[protocol]?
      unless handler
        Log.warn { "No handler registered for protocol: #{protocol_value}" }
        return false
      end

      # Validate required pseudo-headers
      validate_extended_connect_headers(headers, protocol)

      # Call the protocol handler
      Log.info { "Handling extended CONNECT for protocol: #{protocol_value}" }
      handler.call(stream, headers)

      true
    end

    # Validate extended CONNECT headers (RFC 9220 Section 5)
    private def validate_extended_connect_headers(headers : HTTP::Headers, protocol : Protocol)
      # :authority must be present
      unless headers.has_key?(":authority")
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Extended CONNECT missing :authority pseudo-header"
        )
      end

      # :scheme MUST be present for Extended CONNECT (RFC 9220 Section 5)
      unless headers.has_key?(":scheme")
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Extended CONNECT missing :scheme pseudo-header"
        )
      end

      # :path is protocol-specific
      case protocol
      when Protocol::WebSocket
        # WebSocket requires :path
        unless headers.has_key?(":path")
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "WebSocket CONNECT missing :path pseudo-header"
          )
        end
      when Protocol::WebTransport
        # WebTransport requires :path
        unless headers.has_key?(":path")
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "WebTransport CONNECT missing :path pseudo-header"
          )
        end
      end
    end

    # Sends a `200` response on `stream` accepting the Extended CONNECT request,
    # merging any `additional_headers` (such as `sec-websocket-accept`).
    #
    # ```
    # HTTP3::ExtendedConnectHandler.send_success_response(stream)
    # ```
    def self.send_success_response(stream : Stream, additional_headers : HTTP::Headers? = nil)
      headers = HTTP::Headers.new
      headers[":status"] = "200"

      # Add any additional headers (e.g., sec-websocket-accept)
      if additional_headers
        additional_headers.each do |key, values|
          values.each { |value| headers.add(key, value) }
        end
      end

      stream.send_headers(headers)
    end

    # Sends an error HTTP response with `status` and optional plain-text `reason`,
    # then finishes `stream`.
    #
    # ```
    # HTTP3::ExtendedConnectHandler.send_error_response(stream, 403, "Forbidden")
    # ```
    def self.send_error_response(stream : Stream, status : Int32, reason : String? = nil)
      headers = HTTP::Headers.new
      headers[":status"] = status.to_s
      headers["content-type"] = "text/plain" if reason

      stream.send_headers(headers)

      if reason
        stream.send_data(reason.to_slice)
      end

      stream.finish
    end
  end
end
