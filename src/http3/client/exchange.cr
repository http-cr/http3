module HTTP3
  class Client
    # :nodoc:
    #
    # A request on its way, and its response.
    class Exchange
      # How many informational responses to skip.
      private MAX_INTERIM = 32
      # How long to wait for the source of a body that nobody wants any more.
      private UPLOAD_GRACE = 1.second
      # The size of bodies that a stream can always take at once.
      private SMALL_BODY = QUIC::Session::GUARANTEED_SEND_BUFFER // 2

      @message : MessageStream?
      @response : Response?
      @body_io : Body?
      # Nil unless a fiber sends the body.
      @upload : Channel(Nil)?
      @upload_state = Atomic(UploadState).new(UploadState::Sending)
      # Why the body could not be sent, if that is not the server's fault.
      @upload_error : Exception?
      @closed = false
      # Whether the request was sent as early data.
      @early : Bool
      # When the server should have begun to acknowledge the request.
      @sent_at : Time::Instant?

      # Where the fiber that sends the body is.
      private enum UploadState
        # Busy with the stream, which `MessageStream#reset` ends.
        Sending
        # Waits for its source, for however long.
        Reading
        # Does not have to go on.
        Cancelled
      end

      def initialize(@connection : ClientConnection, @request : HTTP::Request, @body : RequestBody, @decompress : Bool,
                     @read_timeout : Time::Span?, @write_timeout : Time::Span?, @connect_timeout : Time::Span? = nil)
        @early = !@connection.settled?
      end

      def response : Response
        @response.as(Response)
      end

      # Sends the request, and waits for the headers of the response.
      def start : Nil
        head = request_head
        open_timeout = @write_timeout || @read_timeout || @connect_timeout
        message = @message = @connection.open_request(open_timeout) || raise Error.new("The connection is going away")
        message.stream.write_timeout = @write_timeout
        message.reader.timeout = @read_timeout
        message.header_priority = Priority.parse(head.headers["Priority"])
        @sent_at = Time.instant
        send(message, head)
        @connection.wait_settled(@connect_timeout) if @early
        receive_response(message)
      rescue error : IO::Error
        raise upload_error || error
      end

      # Whether *error* is because the server has disappeared without a word.
      def server_lost?(error : IO::Error) : Bool
        sent_at = @sent_at
        error.is_a?(IO::TimeoutError) && !sent_at.nil? && @connection.session.silent_since?(sent_at)
      end

      # Whether the server does not handle the request because it was sent as early data
      # (RFC 8470 section 5.2). If it was early data for the caller too, that has to decide.
      def too_early? : Bool
        @early && response.status_code == 425 && !@request.headers.has_key?("Early-Data")
      end

      private def request_head : RequestHead
        raise ArgumentError.new("Use HTTP3::ClientConnection#connect for CONNECT") if @request.method == "CONNECT"
        headers = @request.headers.dup
        @request.@cookies.try(&.add_request_headers(headers))
        # Otherwise servers would send the responses one after the other (RFC 9218).
        headers["Priority"] ||= Priority::SHARED.to_s
        head = RequestHead.new(@request.method, authority: headers["Host"], path: @request.resource, scheme: "https", headers: headers)
        if (request = @request).is_a?(NeverIndexed)
          head.never_index(request.never_indexed)
        end
        head
      end

      private def send(message, head) : Nil
        fields = head.to_fields
        if @body.io.nil?
          message.write_head(fields)
          message.finish
        elsif @body.small?(SMALL_BODY)
          # Does not wait, because the buffer of the stream is empty.
          io = @body.io.as(IO::Memory)
          @body.touched = true
          content = io.to_slice + io.pos
          message.write_head(fields, content)
          io.pos = io.size
          message.finish
        else
          message.write_head(fields)
          start_upload(message)
        end
      rescue QUIC::StopSending
        # The response, or its absence, tells why.
      end

      private def start_upload(message) : Nil
        done = @upload = Channel(Nil).new
        # It is no use to wait for a response while the server waits for the request.
        ended_at = nil
        message.reader.waiting_since = -> do
          # Returns at once, but not before *ended_at* can be seen by all threads.
          done.receive? if ended = done.closed?
          (ended_at if ended) || Time.instant
        end
        spawn(name: "HTTP3 upload") do
          upload(message)
        ensure
          ended_at = Time.instant
          done.close
        end
      end

      private def upload(message) : Nil
        if (memory = @body.io).is_a?(IO::Memory)
          upload_memory(message, memory)
        else
          upload_io(message)
        end
      rescue error
        return if @closed
        @upload_error = error
        # Wakes up the other fiber.
        message.cancel(ErrorCode::RequestCancelled)
      end

      private def upload_memory(message, memory : IO::Memory) : Nil
        @body.touched = true
        remaining = memory.to_slice + memory.pos
        expected = @body.size
        if expected && remaining.size != expected
          raise ArgumentError.new("Content-Length is #{expected}, but the body has #{remaining.size} bytes")
        end
        unless remaining.empty?
          return unless write_body(message, remaining)
          memory.pos = memory.size
        end
        message.finish
      end

      private def upload_io(message) : Nil
        buffer = Bytes.new(IO::DEFAULT_BUFFER_SIZE)
        sent = 0_i64
        expected = @body.size
        while size = read_body(buffer)
          sent += size
          # The server would reject more than announced.
          break if size == 0 || (expected && sent > expected)
          return unless write_body(message, buffer[0, size])
        end
        return unless size
        if expected && sent != expected
          raise ArgumentError.new("Content-Length is #{expected}, but the body has #{"at least " if sent > expected}#{sent} bytes")
        end
        message.finish
      end

      # Returns nil if the upload was cancelled.
      private def read_body(buffer) : Int32?
        @body.touched = true
        return unless change_upload(:sending, to: :reading)
        size = @body.io.as(IO).read(buffer)
        size if change_upload(:reading, to: :sending)
      end

      # Returns false if the server does not want more. The response, or its absence,
      # tells why.
      private def write_body(message, content) : Bool
        message.write(content)
        true
      rescue error : IO::TimeoutError
        raise error
      rescue IO::Error
        false
      end

      # Returns false if the upload was cancelled.
      private def change_upload(from : UploadState, to : UploadState) : Bool
        @upload_state.compare_and_set(from, to)[1]
      end

      # Ends the fiber that sends the body, and waits for it, so that others can use the
      # body. If it is waiting for data to send, this could take forever, so it is left
      # alone after a while: it ends when there is some, or the source is closed.
      private def cancel_upload(message, upload) : Nil
        state = @upload_state.swap(UploadState::Cancelled)
        message.reset(ErrorCode::RequestCancelled)
        return upload.receive? unless state.reading? && @body.may_block?
        select
        when upload.receive?
        when timeout(UPLOAD_GRACE)
          Log.debug { "The body of a request is still being read" }
        end
      end

      # What the fiber that sends the body failed with, if it did.
      private def upload_error : Exception?
        @upload_error
      end

      private def receive_response(message) : Nil
        MAX_INTERIM.times do
          head = parse(message, message.read_head)
          next if head.status.informational?
          return @response = build_response(message, head)
        end
        message.cancel(ErrorCode::ExcessiveLoad)
        raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many informational responses")
      rescue error : QPACK::FieldSectionTooLargeError
        message.cancel(ErrorCode::ExcessiveLoad)
        raise StreamError.new(ErrorCode::ExcessiveLoad, "Too many headers", cause: error)
      end

      private def parse(message, fields) : ResponseHead
        head = ResponseHead.parse(fields)
        head.content_length
        head
      rescue error : StreamError
        message.cancel(error.code)
        raise error
      end

      private def build_response(message, head) : Response
        bodiless = @request.method == "HEAD" || !HTTP::Client::Response.mandatory_body?(head.status)
        message.begin_content(bodiless ? 0_u64 : head.content_length)
        body = @body_io = Body.new(message)
        return Response.new(message, head, nil) if bodiless
        headers = head.headers
        io = decompressed(body, headers)
        if limit = @connection.config.max_response_body_size
          io = LimitedBody.new(io, limit)
        end
        charset = headers["Content-Type"]?.try { |type| MIME::MediaType.parse?(type) }.try(&.["charset"]?)
        io.set_encoding(charset, invalid: :skip) if charset && charset.compare("utf-8", case_insensitive: true) != 0
        Response.new(message, head, io)
      end

      private def decompressed(body, headers) : IO
        return body unless @decompress
        # An empty body is not compressed, whatever the headers say.
        encoding = headers["Content-Encoding"]?
        return body if !encoding.in?("gzip", "x-gzip", "deflate") || body.peek.empty?
        headers.delete("Content-Encoding")
        headers.delete("Content-Length")
        encoding == "deflate" ? Compress::Zlib::Reader.new(body) : Compress::Gzip::Reader.new(body)
      end

      # Makes sure that nothing is wrong with what the caller has not looked at.
      def finish : Nil
        # There may be trailers, or nothing at all.
        if (message = @message) && !message.ended? && (body = @body_io) && !body.closed? && response.body_io?.nil?
          body.skip_to_end
        end
        upload_error.try { |error| raise error }
      end

      # Whether the request can be sent again after it failed with *error*, given
      # that its body can.
      def repeatable?(error : IO::Error) : Bool
        return false if @upload_error || error.is_a?(IO::TimeoutError)
        # Nothing was sent.
        return true unless message = @message
        return true if @connection.unprocessed?(message.id)
        return true if rejected?(error) || error.is_a?(QUIC::EarlyDataRejected)
        error.is_a?(QUIC::ConnectionError) && @request.replayable? && !error.reason.kind.local?
      end

      # Whether *error* is that the server did not want to look at the request.
      def rejected?(error : IO::Error) : Bool
        case error
        when QUIC::StreamReset, QUIC::StopSending then error.code == ErrorCode::RequestRejected.value
        else                                           false
        end
      end

      # Releases everything. What is still in progress is cancelled.
      def close : Nil
        return if @closed
        @closed = true
        return unless message = @message
        if (upload = @upload) && !upload.closed?
          cancel_upload(message, upload)
        end
        message.cancel(ErrorCode::RequestCancelled) unless message.ended?
        @connection.close_request(message)
      end
    end
  end
end
