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

    private enum Frame
      None
      Ignored
      Headers
      Data
    end

    getter stream : QUIC::Stream
    getter connection : Connection
    getter trailers : HTTP::Headers?
    getter reader : FrameReader

    @priority_mutex = Sync::Mutex.new
    # From the headers of the request.
    @header_priority : Priority = Priority::SHARED
    # From a PRIORITY_UPDATE frame, which has precedence.
    @updated_priority : Priority?
    # From the handler, whatever the client says.
    @chosen_priority : Priority?

    @phase = Phase::Head
    # What is being read. If a timeout interrupts it, the next call goes on with it.
    @frame = Frame::None
    # Whether something of the headers was sent, so that the peer may refer to it.
    @head_sent = false
    @failure : Exception?
    @ignored = 0_u64
    # The size of the content that was announced, and that was received.
    @expected : UInt64?
    @received = 0_u64
    @decode_mutex = Sync::Mutex.new
    @decoding_cancelled = false
    @write_mutex = Sync::Mutex.new
    # Tracks the byte range of the current outgoing frame, so `finish`/`close`
    # resets instead of sending FIN on a truncated frame.
    @frame_start = 0_i64
    @frame_end = 0_i64
    @writing = 0
    @write_broken = false
    @finishing = false

    # *type* is that of the first frame, if it was read already.
    def initialize(@connection, @stream, @reader = FrameReader.new(stream), @type : UInt64? = nil)
    end

    # How urgent the response is to the client.
    def client_priority : Priority
      @priority_mutex.synchronize { @updated_priority || @header_priority }
    end

    # Applies the `Priority` header of the request.
    def header_priority=(priority : Priority) : Nil
      prioritize { @header_priority = priority }
    end

    # Applies a PRIORITY_UPDATE frame.
    def updated_priority=(priority : Priority) : Nil
      prioritize { @updated_priority = priority }
    end

    # Applies what the handler wants.
    def chosen_priority=(priority : Priority) : Nil
      prioritize { @chosen_priority = priority }
    end

    private def prioritize(&) : Nil
      @priority_mutex.synchronize do
        yield
        @stream.priority = (@chosen_priority || @updated_priority || @header_priority).to_quic
      end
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
        unless @frame.headers?
          type = next_frame || raise StreamError.new(missing_head, "Stream without headers")
          raise @connection.unexpected(type) unless type.headers?
          @frame = Frame::Headers
        end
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
        finish_reading if @phase.content? && @type.nil? && @reader.ended?
        @phase.done?
      end
    end

    private def next_content : Bool
      until @frame.data? && @reader.remaining > 0
        return false if @phase.done?
        if @frame.headers?
          read_trailers
          next
        end
        type = next_frame
        case type
        when Nil
          finish_reading
        when .headers?
          raise @connection.unexpected(type) if @phase.trailers?
          @frame = Frame::Headers
        else
          raise @connection.unexpected(type) if @phase.trailers?
          begin_data
        end
      end
      true
    end

    private def read_trailers : Nil
      @trailers = Fields.parse_trailers(read_fields(nil))
      @phase = Phase::Trailers
    rescue error : QPACK::FieldSectionTooLargeError
      raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many trailers", cause: error)
    end

    private def begin_data : Nil
      length = @reader.remaining
      return ignore(0) if length == 0
      @frame = Frame::Data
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
        @reader.skip if @frame.ignored?
        @frame = Frame::None
        type = @type ||= @reader.type?
        return unless type
        if code = @connection.misplaced_frame_error?(type)
          raise ConnectionError.new(code, "Frame 0x#{type.to_s(16)} is not the first of its stream")
        end
        length = @reader.length
        @type = nil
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
      # Is skipped before the next one.
      @frame = Frame::Ignored
    end

    private def read_fields(deadline) : QPACK::Headers
      # Compression may not make it much larger.
      if @reader.remaining > @connection.config.max_header_size + 64
        raise QPACK::FieldSectionTooLargeError.new("HEADERS frame of #{@reader.remaining} bytes")
      end
      section = @reader.payload(Int32::MAX)
      @frame = Frame::None
      result = begin
        @decode_mutex.synchronize do
          raise Error.new("The stream was abandoned") if @decoding_cancelled
          @connection.start_decode(id, section)
        end
      rescue error : QPACK::FieldSectionTooLargeError
        @connection.flush_decoder_instructions
        raise error
      end
      begin
        finish_decode(result, deadline)
      rescue error : IO::TimeoutError
        # There is no second chance.
        @failure = error
        raise error
      end
    end

    private def finish_decode(result : QPACK::Headers | QPACK::BlockedSection, deadline : Time::Instant?) : QPACK::Headers
      return @connection.finish_decode(result, deadline) if deadline
      hard = Time.instant + @connection.config.header_timeout
      unless read_timeout = @reader.timeout
        return @connection.finish_decode(result, hard)
      end
      loop do
        target = @reader.waiting_since.try { |since| since.call + read_timeout } || (Time.instant + read_timeout)
        wait_until = Math.min(target, hard)
        begin
          return @connection.finish_decode(result, wait_until)
        rescue error : IO::TimeoutError
          # If an upload is still running, waiting_since advanced; keep waiting up to header_timeout.
          next_target = @reader.waiting_since.try { |since| since.call + read_timeout }
          raise error unless next_target && next_target > wait_until && Time.instant < hard
        end
      end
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
      should_flush = @decode_mutex.synchronize do
        next false if @phase.done? || @decoding_cancelled
        @decoding_cancelled = true
        # After early data was rejected, the ID can be that of another request.
        next false if @stream.rejected?
        @connection.cancel_decoding_state(id)
        true
      end
      @connection.flush_decoder_instructions if should_flush
    end

    # Sends headers, and *content* right after them.
    def write_head(fields : QPACK::Headers, content : Bytes = Bytes.empty) : Nil
      check_writable
      # Not worth the trouble if nobody wants it.
      @stream.stop_code.try { |code| raise QUIC::StopSending.new(code) }
      section = @connection.encode(id, fields)
      buffer = IO::Memory.new(section.size + 32 + Math.min(content.size, COPY_SIZE))
      Connection.write_frame(buffer, FrameType::Headers, section)
      before = @stream.bytes_written
      complete_at = before + buffer.size
      begin
        if content.empty?
          write_frame_bytes(buffer.to_slice, Bytes.empty)
        else
          write_data(buffer, content)
        end
      ensure
        written = @stream.bytes_written
        if written >= complete_at
          @head_sent = true
        elsif !@head_sent && written == before
          # Nothing was sent, not even in part, so nobody can reference these entries.
          @connection.cancel_encoding(id) unless @stream.rejected?
        elsif @head_sent && written == before
          # Earlier headers were sent, so the stream cannot cancel its encoding without
          # dropping their references; mark the write side broken so the stream resets.
          @write_mutex.synchronize { @write_broken = true }
        end
      end
    end

    # Sends content.
    def write(content : Bytes) : Nil
      return if content.empty?
      check_writable
      write_data(IO::Memory.new(16 + Math.min(content.size, COPY_SIZE)), content)
    end

    private def check_writable : Nil
      @write_mutex.synchronize do
        raise_interrupted if @write_broken || @finishing
      end
    end

    # Prefers to say what the peer, or the connection, did.
    private def raise_interrupted : NoReturn
      @stream.stop_code.try { |code| raise QUIC::StopSending.new(code) }
      @connection.session.close_reason.try { |reason| raise QUIC::ConnectionError.new(reason) }
      raise IO::Error.new("Stream frame was interrupted")
    end

    private def write_data(buffer, content) : Nil
      Varint.write(buffer, FrameType::Data.value)
      Varint.write(buffer, content.size)
      copied = content[0, Math.min(content.size, COPY_SIZE)]
      buffer.write(copied)
      write_frame_bytes(buffer.to_slice, content + copied.size)
    end

    private def write_frame_bytes(head : Bytes, tail : Bytes) : Nil
      total = head.size + tail.size
      start = @write_mutex.synchronize do
        raise_interrupted if @write_broken || @finishing
        pos = @stream.bytes_written
        @frame_start = pos
        @frame_end = pos + total
        @writing += 1
        pos
      end
      begin
        @stream.write(head) unless head.empty?
        @stream.write(tail) unless tail.empty?
      rescue error
        @write_mutex.synchronize do
          written = @stream.bytes_written
          if written == start
            @frame_end = start
          elsif written < @frame_end
            @write_broken = true
          end
        end
        raise error
      ensure
        @write_mutex.synchronize { @writing -= 1 }
      end
    end

    private def incomplete_frame? : Bool
      written = @stream.bytes_written
      @write_broken || (written > @frame_start && written < @frame_end)
    end

    private def unfinished_write? : Bool
      incomplete_frame? || (@writing > 0 && @stream.bytes_written < @frame_end)
    end

    # Ends what is sent.
    def finish : Nil
      should_reset = @write_mutex.synchronize do
        @finishing = true
        if unfinished_write?
          @write_broken = true
          true
        else
          false
        end
      end
      if should_reset
        @stream.reset(ErrorCode::RequestCancelled.value)
      else
        @stream.close_write
      end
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
      should_reset = @write_mutex.synchronize do
        @finishing = true
        unfinished_write?
      end
      @stream.reset(ErrorCode::RequestCancelled.value) if should_reset
      @stream.close
    end
  end
end
