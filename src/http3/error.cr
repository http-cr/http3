module HTTP3
  # HTTP/3 Error Codes (RFC 9114 Section 8.1)
  #
  # These error codes are used in CONNECTION_CLOSE frames to indicate
  # the reason for closing a connection or resetting a stream.
  #
  # HTTP/3 error codes use the range 0x0100-0x01FF for HTTP/3 specific errors,
  # and 0x0200-0x02FF for QPACK errors.
  enum Error : UInt64
    # H3_NO_ERROR (0x0100)
    # No error. This is used when the connection or stream needs to be closed,
    # but there is no error to signal.
    NO_ERROR = 0x0100

    # H3_GENERAL_PROTOCOL_ERROR (0x0101)
    # Peer violated protocol requirements in a way that does not match
    # a more specific error code.
    GENERAL_PROTOCOL_ERROR = 0x0101

    # H3_INTERNAL_ERROR (0x0102)
    # An internal error has occurred in the HTTP stack.
    INTERNAL_ERROR = 0x0102

    # H3_STREAM_CREATION_ERROR (0x0103)
    # The endpoint detected that its peer created a stream that it will not accept.
    STREAM_CREATION_ERROR = 0x0103

    # H3_CLOSED_CRITICAL_STREAM (0x0104)
    # A stream required by the connection was closed or reset.
    CLOSED_CRITICAL_STREAM = 0x0104

    # H3_FRAME_UNEXPECTED (0x0105)
    # A frame was received that was not permitted in the current state or
    # on the current stream.
    FRAME_UNEXPECTED = 0x0105

    # H3_FRAME_ERROR (0x0106)
    # A frame that fails to satisfy layout requirements or with an invalid size.
    FRAME_ERROR = 0x0106

    # H3_EXCESSIVE_LOAD (0x0107)
    # The endpoint detected that its peer is exhibiting a behavior that might
    # be generating excessive load.
    EXCESSIVE_LOAD = 0x0107

    # H3_ID_ERROR (0x0108)
    # A Stream ID or Push ID was used incorrectly, such as exceeding a limit,
    # reducing a limit, or being reused.
    ID_ERROR = 0x0108

    # H3_SETTINGS_ERROR (0x0109)
    # An endpoint detected an error in the payload of a SETTINGS frame.
    SETTINGS_ERROR = 0x0109

    # H3_MISSING_SETTINGS (0x010a)
    # No SETTINGS frame was received at the beginning of the control stream.
    MISSING_SETTINGS = 0x010a

    # H3_REQUEST_REJECTED (0x010b)
    # A server rejected a request without performing any application processing.
    REQUEST_REJECTED = 0x010b

    # H3_REQUEST_CANCELLED (0x010c)
    # The request or its response is cancelled.
    REQUEST_CANCELLED = 0x010c

    # H3_REQUEST_INCOMPLETE (0x010d)
    # The client's stream terminated without containing a fully-formed request.
    REQUEST_INCOMPLETE = 0x010d

    # H3_MESSAGE_ERROR (0x010e)
    # An HTTP message was malformed and cannot be processed.
    MESSAGE_ERROR = 0x010e

    # H3_CONNECT_ERROR (0x010f)
    # The TCP connection established in response to a CONNECT request was
    # reset or abnormally closed.
    CONNECT_ERROR = 0x010f

    # H3_VERSION_FALLBACK (0x0110)
    # The requested operation cannot be served over HTTP/3.
    # The peer should retry over HTTP/1.1.
    VERSION_FALLBACK = 0x0110

    # QPACK_DECOMPRESSION_FAILED (0x0200)
    # The decoder failed to interpret an encoded field section and is not able
    # to continue decoding that field section.
    QPACK_DECOMPRESSION_FAILED = 0x0200

    # QPACK_ENCODER_STREAM_ERROR (0x0201)
    # The decoder failed to interpret an encoder instruction received on the
    # encoder stream.
    QPACK_ENCODER_STREAM_ERROR = 0x0201

    # QPACK_DECODER_STREAM_ERROR (0x0202)
    # The encoder failed to interpret a decoder instruction received on the
    # decoder stream.
    QPACK_DECODER_STREAM_ERROR = 0x0202

    # Convert error code to UInt64
    def to_u64 : UInt64
      value.to_u64
    end

    # Get error name as string
    def to_s : String
      ERROR_NAMES.fetch(self) { "UNKNOWN_ERROR_0x#{value.to_s(16)}" }
    end

    # Check if this error should reset only the stream (not the connection)
    # RFC 9114 Section 8.1: Some errors are stream-level errors
    # Note: h3spec expects MESSAGE_ERROR to close the connection, not just the stream
    def stream_error? : Bool
      case self
      when REQUEST_CANCELLED, REQUEST_REJECTED, REQUEST_INCOMPLETE
        true
      else
        false
      end
    end

    # Get human-readable description
    def description : String
      ERROR_DESCRIPTIONS.fetch(self, "Unknown error code")
    end
  end

  ERROR_NAMES = {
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

  ERROR_DESCRIPTIONS = {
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

  # HTTP/3 Exception
  #
  # Represents an HTTP/3 protocol error that should result in
  # connection or stream termination.
  class Exception < ::Exception
    getter error_code : Error

    def initialize(@error_code : Error, message : String? = nil)
      super(message || error_code.description)
    end

    def initialize(error_code : UInt64, message : String? = nil)
      @error_code = Error.from_value?(error_code) || Error::GENERAL_PROTOCOL_ERROR
      super(message || @error_code.description)
    end

    # Get error code as UInt64 for QUIC layer
    def code : UInt64
      @error_code.to_u64
    end
  end
end
