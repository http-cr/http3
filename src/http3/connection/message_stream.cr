module HTTP3
  # :nodoc:
  #
  # A stream with a request and its response, seen from either side: headers,
  # content, and maybe trailers.
  #
  # One fiber may read while another writes. Violations of the protocol take effect
  # when they are found, whatever the caller does with the exception.
  class MessageStream
    # How many bytes of unknown and empty frames to accept without any content
    # in between.
    private MAX_IGNORED = 65_536
    # What an ignored frame costs at least.
    private FRAME_COST = 16
    # How much content to copy, in order to send it together with what precedes it.
    private COPY_SIZE = 4096

    private enum Phase
      Head
      Content
      Trailers
      Done
    end

    getter stream : QUIC::Stream
    getter connection : Connection
    getter trailers : HTTP::Headers?
    getter reader : FrameReader
    # From the headers of the request.
    property header_priority = Priority.new
    # From a PRIORITY_UPDATE frame, which has precedence.
    property updated_priority : Priority?

    @phase = Phase::Head
    @failure : Exception?
    @ignored = 0_u64
    # The size of the content that was announced, and that was received.
    @expected : UInt64?
    @received = 0_u64
    @decoding_cancelled = Atomic(Bool).new(false)

    # *type* is that of the first frame, if it was read already.
    def initialize(@connection, @stream, @reader = FrameReader.new(stream), @type : UInt64? = nil)
    end

    # How urgent the response is to the client.
    def client_priority : Priority
      @updated_priority || @header_priority
    end

    def id : UInt64
      @stream.id.to_u64
    end

    # Reads headers. They have to be complete before *deadline*, or the timeout of
    # the reader applies.
    #
    # Raises `QPACK::FieldSectionTooLargeError` if there are too many.
    def read_head(deadline : Time::Instant? = nil) : QPACK::Headers
      protect do
        @reader.deadline = deadline
        type = next_frame || raise StreamError.new(missing_head, "Stream without headers")
        raise @connection.unexpected(type) unless type.headers?
        fields = read_fields(deadline)
        @reader.deadline = nil
        fields
      end
    end

    private def missing_head : ErrorCode
      @connection.server? ? ErrorCode::RequestIncomplete : ErrorCode::MessageError
    end

    # Declares that content comes next, whose size is *expected* if known.
    def begin_content(@expected : UInt64?) : Nil
      @phase = Phase::Content
    end

    # Waits for content. Returns 0 at the end.
    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      protect do
        next 0 unless next_content
        size = @reader.read(slice)
        @received += size
        size
      end
    end

    # Waits for content, and returns it without removing it. Empty at the end.
    def peek : Bytes
      protect { next_content ? @reader.peek : Bytes.empty }
    end

    # Whether everything was read.
    def ended? : Bool
      @phase.done?
    end

    # Whether nothing comes after the headers, as far as is known without waiting.
    def empty? : Bool
      protect do
        finish_reading if @phase.content? && @reader.ended?
        @phase.done?
      end
    end

    private def next_content : Bool
      while @reader.remaining == 0
        return false if @phase.done?
        type = next_frame
        case type
        when Nil
          finish_reading
        when .headers?
          raise @connection.unexpected(type) if @phase.trailers?
          @trailers = begin
            Fields.parse_trailers(read_fields(nil))
          rescue error : QPACK::FieldSectionTooLargeError
            raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many trailers", cause: error)
          end
          @phase = Phase::Trailers
        else
          raise @connection.unexpected(type) if @phase.trailers?
          begin_data
        end
      end
      true
    end

    private def begin_data : Nil
      length = @reader.remaining
      return ignore(0) if length == 0
      @ignored = 0
      if (expected = @expected) && length > expected - @received
        raise StreamError.new(ErrorCode::MessageError, "More content than announced")
      end
    end

    private def finish_reading : Nil
      @phase = Phase::Done
      if (expected = @expected) && @received < expected
        raise StreamError.new(ErrorCode::MessageError, "Less content than announced")
      end
    end

    # Reads the head of the next DATA or HEADERS frame. Returns nil at the end of
    # the stream.
    private def next_frame : FrameType?
      loop do
        type = @type || @reader.type?
        @type = nil
        return unless type
        if @connection.frame_handler?(type)
          raise ConnectionError.new(ErrorCode::FrameError, "Frame 0x#{type.to_s(16)} is not the first of its stream")
        end
        length = @reader.length
        case kind = FrameType.from_value?(type)
        when Nil               then ignore(length)
        when .data?, .headers? then return kind
        when .push_promise?
          raise @connection.unexpected(kind) if @connection.server?
          raise ConnectionError.new(ErrorCode::IdError, "Push without permission")
        else raise @connection.unexpected(kind)
        end
      end
    end

    private def ignore(length) : Nil
      # Huge lengths must not overflow.
      @ignored += Math.min(length, MAX_IGNORED) + FRAME_COST
      raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many frames without content") if @ignored > MAX_IGNORED
      @reader.skip
    end

    private def read_fields(deadline) : QPACK::Headers
      # Compression may not make it much larger.
      if @reader.remaining > @connection.config.max_header_size + 64
        raise QPACK::FieldSectionTooLargeError.new("HEADERS frame of #{@reader.remaining} bytes")
      end
      section = @reader.payload(Int32::MAX)
      @connection.decode(id, section, deadline || Time.instant + @connection.config.header_timeout)
    end

    # Applies what an error means.
    private def protect(&)
      if failure = @failure
        raise failure
      end
      begin
        yield
      rescue error : ConnectionError
        @failure = error
        @connection.close_with(error)
        raise error
      rescue error : StreamError
        @failure = error
        cancel(error.code)
        raise error
      rescue error : QUIC::StreamReset
        @failure = error
        cancel_decoding
        raise error
      end
    end

    private def cancel_decoding : Nil
      return if @phase.done? || @decoding_cancelled.swap(true)
      @connection.cancel_decoding(id)
    end

    # Sends headers, and *content* right after them.
    def write_head(fields : QPACK::Headers, content : Bytes = Bytes.empty) : Nil
      section = @connection.encode(id, fields)
      buffer = IO::Memory.new(section.size + 32 + Math.min(content.size, COPY_SIZE))
      Connection.write_frame(buffer, FrameType::Headers, section)
      content.empty? ? @stream.write(buffer.to_slice) : write_data(buffer, content)
    end

    # Sends content.
    def write(content : Bytes) : Nil
      return if content.empty?
      write_data(IO::Memory.new(16 + Math.min(content.size, COPY_SIZE)), content)
    end

    private def write_data(buffer, content) : Nil
      Varint.write(buffer, FrameType::Data.value)
      Varint.write(buffer, content.size)
      copied = content[0, Math.min(content.size, COPY_SIZE)]
      buffer.write(copied)
      @stream.write(buffer.to_slice)
      @stream.write(content + copied.size)
    end

    # Ends what is sent.
    def finish : Nil
      @stream.close_write
    end

    # Gives up sending, unless everything was sent.
    def reset(code : ErrorCode | UInt64) : Nil
      @stream.reset(code.to_u64)
    end

    # Gives up receiving, unless everything was received.
    def stop(code : ErrorCode | UInt64) : Nil
      cancel_decoding
      @stream.stop_sending(code.to_u64)
    end

    # Gives up.
    def cancel(code : ErrorCode | UInt64) : Nil
      reset(code)
      stop(code)
    end

    # Releases the stream. What was written is still sent.
    def close : Nil
      stop(ErrorCode::NoError) unless @phase.done?
      @stream.close
    end
  end
end
