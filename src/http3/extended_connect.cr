require "http/headers"
require "./web_transport_session"

module HTTP3
  # Extended CONNECT Protocol Handler (RFC 9220)
  #
  # Handles extended CONNECT requests with :protocol pseudo-header.
  # Supports WebSocket, WebTransport, and other protocols.
  #
  # RFC 9220 Requirements:
  # - Both peers must send SETTINGS_ENABLE_CONNECT_PROTOCOL = 1
  # - :protocol pseudo-header must be present
  # - :authority pseudo-header must be present
  # - :path pseudo-header must be present for some protocols
  class ExtendedConnectHandler
    Log = ::Log.for(self)

    # Supported protocols
    enum Protocol
      WebSocket
      WebTransport
      Unknown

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

    # Callback type for handling extended CONNECT requests
    alias ProtocolHandler = Proc(Stream, HTTP::Headers, Nil)

    # Protocol handlers
    @handlers : Hash(Protocol, ProtocolHandler)

    def initialize
      @handlers = Hash(Protocol, ProtocolHandler).new
    end

    # Register a handler for a specific protocol
    def register(protocol : Protocol, &handler : Stream, HTTP::Headers ->)
      @handlers[protocol] = handler
    end

    # Handle an extended CONNECT request
    # Returns true if handled, false if no handler registered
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

    # Helper: Send a successful extended CONNECT response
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

    # Helper: Send an error response for extended CONNECT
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
