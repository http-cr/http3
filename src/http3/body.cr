module HTTP3
  # The body of a request, for handlers, or of a response, for clients, while it
  # arrives. The peer cannot send much more than what is read.
  #
  # Reading raises `StreamError` if the message turns out to be malformed, for
  # example because its size is not that of its `Content-Length`,
  # `QUIC::StreamReset` if the peer gives up, and `IO::TimeoutError`. So reading to
  # the end without an error means that the body is complete.
  class Body < IO
    @size = 0_i64
    @closed = false

    # :nodoc:
    #
    # Runs the block before anything is read.
    def initialize(@message : MessageStream, @limit : Int64? = nil, &@before_reading : ->)
    end

    # :nodoc:
    def self.new(message : MessageStream) : self
      new(message) { }
    end

    # How long to wait for data. Nil means forever.
    def read_timeout : Time::Span?
      @message.reader.timeout
    end

    # :ditto:
    def read_timeout=(timeout : Time::Span?) : Time::Span?
      @message.reader.timeout = timeout
    end

    # The headers after the body. Nil if there were none, or the body was not read
    # to the end.
    def trailers : HTTP::Headers?
      @message.trailers
    end

    def read(slice : Bytes) : Int32
      watch do
        prepare
        size = @message.read(slice)
        count(size)
        size
      end
    end

    def peek : Bytes
      watch do
        prepare
        @message.peek
      end
    end

    # The last error that reading raised.
    #
    # :nodoc:
    getter failure : Exception?

    # Whether *error* is that, or was raised because of it.
    #
    # :nodoc:
    def caused?(error : Exception) : Bool
      return false unless failure = @failure
      cause = error
      while cause
        return true if cause.same?(failure)
        cause = cause.cause
      end
      false
    end

    private def watch(&)
      yield
    rescue error : IO::Error
      @failure = error
      raise error
    end

    private def prepare : Nil
      check_open
      return unless callback = @before_reading
      @before_reading = nil
      callback.call
    end

    @before_reading : (->)?

    private def count(size) : Nil
      @size += size
      return unless (limit = @limit) && @size > limit
      raise BodyTooLargeError.new(limit)
    end

    def write(slice : Bytes) : NoReturn
      raise IO::Error.new("Can't write to HTTP3::Body")
    end

    # Tells the peer that the rest is not needed.
    def close : Nil
      return if @closed
      @closed = true
      @message.stop(@message.connection.server? ? ErrorCode::NoError : ErrorCode::RequestCancelled) unless @message.ended?
    end

    def closed? : Bool
      @closed
    end
  end
end
