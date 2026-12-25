require "./error"

module HTTP3
  # A request or response is malformed, and its stream is reset with `#code`.
  # Others of the connection are not affected.
  #
  # If an `Extension` raises it, the stream is reset too.
  class StreamError < Error
    # An `ErrorCode`, or one of an extension.
    getter code : UInt64

    def initialize(code : ErrorCode | UInt64, message : String, cause : Exception? = nil)
      @code = code.to_u64
      super(message, cause: cause)
    end
  end
end
