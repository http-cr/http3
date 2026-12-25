require "./error"

module HTTP3
  # The peer violated the protocol, and the connection is closed with `#code`.
  #
  # If an `Extension` raises it, the connection is closed too.
  class ConnectionError < Error
    # An `ErrorCode`, or one of an extension.
    getter code : UInt64

    def initialize(code : ErrorCode | UInt64, message : String, cause : Exception? = nil)
      @code = code.to_u64
      super(message, cause: cause)
    end
  end
end
