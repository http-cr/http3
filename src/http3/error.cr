module HTTP3
  # HTTP/3 error codes defined in RFC 9114 Section 8.1 and RFC 9204 Section 6.
  #
  # These error codes are carried in QUIC `CONNECTION_CLOSE`, `RESET_STREAM`,
  # and `STOP_SENDING` frames to signal the reason for terminating a connection
  # or stream. HTTP/3 errors occupy `0x0100..0x01FF`, and QPACK errors occupy
  # `0x0200..0x02FF`.
  #
  # ```
  # err = HTTP3::Error::FRAME_UNEXPECTED
  # err.to_u64        # => 0x0105_u64
  # err.to_s          # => "H3_FRAME_UNEXPECTED"
  # err.description   # => "Frame received in unexpected state"
  # err.stream_error? # => false
  # ```
  enum Error : UInt64
    # `H3_NO_ERROR` (`0x0100`): No error. Used when the connection or stream
    # needs to be closed without signaling a failure.
    NO_ERROR = 0x0100

    # `H3_GENERAL_PROTOCOL_ERROR` (`0x0101`): Peer violated protocol requirements
    # in a way that does not match a more specific error code.
    GENERAL_PROTOCOL_ERROR = 0x0101

    # `H3_INTERNAL_ERROR` (`0x0102`): An internal error occurred in the HTTP stack.
    INTERNAL_ERROR = 0x0102

    # `H3_STREAM_CREATION_ERROR` (`0x0103`): The endpoint detected that its peer
    # created a stream that it will not accept.
    STREAM_CREATION_ERROR = 0x0103

    # `H3_CLOSED_CRITICAL_STREAM` (`0x0104`): A stream required by the connection
    # (such as the control stream or a QPACK stream) was closed or reset.
    CLOSED_CRITICAL_STREAM = 0x0104

    # `H3_FRAME_UNEXPECTED` (`0x0105`): A frame was received that is not permitted
    # in the current state or on the current stream.
    FRAME_UNEXPECTED = 0x0105

    # `H3_FRAME_ERROR` (`0x0106`): A frame failed to satisfy layout requirements
    # or had an invalid size.
    FRAME_ERROR = 0x0106

    # `H3_EXCESSIVE_LOAD` (`0x0107`): The endpoint detected that its peer is
    # exhibiting behavior that might generate excessive load.
    EXCESSIVE_LOAD = 0x0107

    # `H3_ID_ERROR` (`0x0108`): A Stream ID or Push ID was used incorrectly,
    # such as exceeding a limit, reducing a limit, or being reused.
    ID_ERROR = 0x0108

    # `H3_SETTINGS_ERROR` (`0x0109`): An endpoint detected an error in the
    # payload of a `SETTINGS` frame.
    SETTINGS_ERROR = 0x0109

    # `H3_MISSING_SETTINGS` (`0x010a`): No `SETTINGS` frame was received at the
    # beginning of the control stream.
    MISSING_SETTINGS = 0x010a

    # `H3_REQUEST_REJECTED` (`0x010b`): A server rejected a request without
    # performing any application processing.
    REQUEST_REJECTED = 0x010b

    # `H3_REQUEST_CANCELLED` (`0x010c`): The request or its response was cancelled.
    REQUEST_CANCELLED = 0x010c

    # `H3_REQUEST_INCOMPLETE` (`0x010d`): The client's stream terminated without
    # containing a fully-formed request.
    REQUEST_INCOMPLETE = 0x010d

    # `H3_MESSAGE_ERROR` (`0x010e`): An HTTP message was malformed and cannot
    # be processed.
    MESSAGE_ERROR = 0x010e

    # `H3_CONNECT_ERROR` (`0x010f`): The TCP connection established in response
    # to a `CONNECT` request was reset or abnormally closed.
    CONNECT_ERROR = 0x010f

    # `H3_VERSION_FALLBACK` (`0x0110`): The requested operation cannot be served
    # over HTTP/3; the peer should retry over HTTP/1.1.
    VERSION_FALLBACK = 0x0110

    # `QPACK_DECOMPRESSION_FAILED` (`0x0200`): The decoder failed to interpret
    # an encoded field section and cannot continue decoding it.
    QPACK_DECOMPRESSION_FAILED = 0x0200

    # `QPACK_ENCODER_STREAM_ERROR` (`0x0201`): The decoder failed to interpret
    # an encoder instruction received on the QPACK encoder stream.
    QPACK_ENCODER_STREAM_ERROR = 0x0201

    # `QPACK_DECODER_STREAM_ERROR` (`0x0202`): The encoder failed to interpret
    # a decoder instruction received on the QPACK decoder stream.
    QPACK_DECODER_STREAM_ERROR = 0x0202

    # Converts this error code to its underlying `UInt64` wire value.
    #
    # ```
    # HTTP3::Error::NO_ERROR.to_u64 # => 256_u64
    # ```
    def to_u64 : UInt64
      value.to_u64
    end

    # Returns the RFC wire name for this error code (e.g., `"H3_NO_ERROR"`).
    #
    # ```
    # HTTP3::Error::SETTINGS_ERROR.to_s # => "H3_SETTINGS_ERROR"
    # ```
    def to_s : String
      ERROR_NAMES.fetch(self) { "UNKNOWN_ERROR_0x#{value.to_s(16)}" }
    end

    # Returns `true` if this error should reset only the individual stream
    # rather than closing the entire HTTP/3 connection (RFC 9114 Section 8.1).
    #
    # Note: `MESSAGE_ERROR` is treated as a connection-level error for
    # conformance with `h3spec`.
    #
    # ```
    # HTTP3::Error::REQUEST_CANCELLED.stream_error? # => true
    # HTTP3::Error::FRAME_UNEXPECTED.stream_error?  # => false
    # ```
    def stream_error? : Bool
      case self
      when REQUEST_CANCELLED, REQUEST_REJECTED, REQUEST_INCOMPLETE
        true
      else
        false
      end
    end

    # Returns a human-readable description of this error code.
    #
    # ```
    # HTTP3::Error::MISSING_SETTINGS.description # => "Missing SETTINGS frame"
    # ```
    def description : String
      ERROR_DESCRIPTIONS.fetch(self, "Unknown error code")
    end
  end

  # Mapping from `HTTP3::Error` values to their canonical RFC wire names.
  #
  # ```
  # HTTP3::ERROR_NAMES[HTTP3::Error::NO_ERROR] # => "H3_NO_ERROR"
  # ```
  private ERROR_NAMES = {
    Error::NO_ERROR                   => "H3_NO_ERROR",
    Error::GENERAL_PROTOCOL_ERROR     => "H3_GENERAL_PROTOCOL_ERROR",
    Error::INTERNAL_ERROR             => "H3_INTERNAL_ERROR",
    Error::STREAM_CREATION_ERROR      => "H3_STREAM_CREATION_ERROR",
    Error::CLOSED_CRITICAL_STREAM     => "H3_CLOSED_CRITICAL_STREAM",
    Error::FRAME_UNEXPECTED           => "H3_FRAME_UNEXPECTED",
    Error::FRAME_ERROR                => "H3_FRAME_ERROR",
    Error::EXCESSIVE_LOAD             => "H3_EXCESSIVE_LOAD",
    Error::ID_ERROR                   => "H3_ID_ERROR",
    Error::SETTINGS_ERROR             => "H3_SETTINGS_ERROR",
    Error::MISSING_SETTINGS           => "H3_MISSING_SETTINGS",
    Error::REQUEST_REJECTED           => "H3_REQUEST_REJECTED",
    Error::REQUEST_CANCELLED          => "H3_REQUEST_CANCELLED",
    Error::REQUEST_INCOMPLETE         => "H3_REQUEST_INCOMPLETE",
    Error::MESSAGE_ERROR              => "H3_MESSAGE_ERROR",
    Error::CONNECT_ERROR              => "H3_CONNECT_ERROR",
    Error::VERSION_FALLBACK           => "H3_VERSION_FALLBACK",
    Error::QPACK_DECOMPRESSION_FAILED => "QPACK_DECOMPRESSION_FAILED",
    Error::QPACK_ENCODER_STREAM_ERROR => "QPACK_ENCODER_STREAM_ERROR",
    Error::QPACK_DECODER_STREAM_ERROR => "QPACK_DECODER_STREAM_ERROR",
  }

  # Mapping from `HTTP3::Error` values to short human-readable descriptions.
  #
  # ```
  # HTTP3::ERROR_DESCRIPTIONS[HTTP3::Error::FRAME_ERROR] # => "Frame layout or size error"
  # ```
  private ERROR_DESCRIPTIONS = {
    Error::NO_ERROR                   => "No error",
    Error::GENERAL_PROTOCOL_ERROR     => "General protocol error",
    Error::INTERNAL_ERROR             => "Internal error",
    Error::STREAM_CREATION_ERROR      => "Stream creation error",
    Error::CLOSED_CRITICAL_STREAM     => "Critical stream closed",
    Error::FRAME_UNEXPECTED           => "Frame received in unexpected state",
    Error::FRAME_ERROR                => "Frame layout or size error",
    Error::EXCESSIVE_LOAD             => "Excessive load detected",
    Error::ID_ERROR                   => "Stream ID or Push ID error",
    Error::SETTINGS_ERROR             => "SETTINGS frame error",
    Error::MISSING_SETTINGS           => "Missing SETTINGS frame",
    Error::REQUEST_REJECTED           => "Request rejected",
    Error::REQUEST_CANCELLED          => "Request cancelled",
    Error::REQUEST_INCOMPLETE         => "Request incomplete",
    Error::MESSAGE_ERROR              => "Malformed HTTP message",
    Error::CONNECT_ERROR              => "CONNECT request failed",
    Error::VERSION_FALLBACK           => "Version fallback required",
    Error::QPACK_DECOMPRESSION_FAILED => "QPACK decompression failed",
    Error::QPACK_ENCODER_STREAM_ERROR => "QPACK encoder stream error",
    Error::QPACK_DECODER_STREAM_ERROR => "QPACK decoder stream error",
  }

  # Exception raised when an HTTP/3 protocol error occurs.
  #
  # Carries an `HTTP3::Error` code indicating how the connection or stream
  # should be terminated at the QUIC layer.
  #
  # ```
  # ex = HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED, "DATA on control stream")
  # ex.error_code # => HTTP3::Error::FRAME_UNEXPECTED
  # ex.code       # => 0x0105_u64
  # ex.message    # => "DATA on control stream"
  # ```
  class Exception < ::Exception
    # The structured `HTTP3::Error` code associated with this exception.
    #
    # ```
    # ex = HTTP3::Exception.new(HTTP3::Error::ID_ERROR)
    # ex.error_code # => HTTP3::Error::ID_ERROR
    # ```
    getter error_code : Error

    # Creates a new `HTTP3::Exception` from an `Error` enum value and an
    # optional custom message (defaults to `error_code.description`).
    #
    # ```
    # ex = HTTP3::Exception.new(HTTP3::Error::SETTINGS_ERROR, "Duplicate setting")
    # ex.message # => "Duplicate setting"
    # ```
    def initialize(@error_code : Error, message : String? = nil)
      super(message || error_code.description)
    end

    # Creates a new `HTTP3::Exception` from a raw `UInt64` wire error code.
    # Unknown numeric codes fall back to `Error::GENERAL_PROTOCOL_ERROR`.
    #
    # ```
    # ex = HTTP3::Exception.new(0x0106_u64)
    # ex.error_code # => HTTP3::Error::FRAME_ERROR
    # ```
    def initialize(error_code : UInt64, message : String? = nil)
      @error_code = Error.from_value?(error_code) || Error::GENERAL_PROTOCOL_ERROR
      super(message || @error_code.description)
    end

    # Returns the raw `UInt64` wire error code for passing to the QUIC layer.
    #
    # ```
    # ex = HTTP3::Exception.new(HTTP3::Error::NO_ERROR)
    # ex.code # => 0x0100_u64
    # ```
    def code : UInt64
      @error_code.to_u64
    end
  end
end
