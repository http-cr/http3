module HTTP3
  class Client
    # :nodoc:
    #
    # A request on its way, and its response.
    class Exchange
      # How many informational responses to skip.
      private MAX_INTERIM = 32

      @message : MessageStream?
      @response : Response?
      @body_io : Body?
      # Nil unless a fiber sends the body.
      @upload : Channel(Nil)?
      # Why the body could not be sent, if that is not the server's fault.
      @upload_error : Exception?
      @closed = false

      def initialize(@connection : ClientConnection, @request : HTTP::Request, @body : RequestBody, @decompress : Bool,
                     @read_timeout : Time::Span?, @write_timeout : Time::Span?)
      end

      def response : Response
        @response.as(Response)
      end

      # Sends the request, and waits for the headers of the response.
      def start : Nil
        head = request_head
        message = @message = @connection.open_request(@write_timeout) || raise Error.new("The connection is going away")
        message.stream.write_timeout = @write_timeout
        message.reader.timeout = @read_timeout
        if priority = head.headers["Priority"]?
          message.stream.priority = Priority.parse(priority).to_quic
        end
        send(message, head)
        receive_response(message)
      rescue error : IO::Error
        raise upload_error || error
      end

      private def request_head : RequestHead
        raise ArgumentError.new("Use HTTP3::ClientConnection#connect for CONNECT") if @request.method == "CONNECT"
        headers = @request.headers.dup
        @request.@cookies.try(&.add_request_headers(headers))
        authority = headers["Host"]
        RequestHead.new(@request.method, authority: authority, path: @request.resource, scheme: "https", headers: headers)
      end

      private def send(message, head) : Nil
        fields = head.to_fields
        if @body.io.nil?
          message.write_head(fields)
          message.finish
        elsif @body.small?(@connection.config.quic.send_buffer_size // 2)
          # Never waits, because the buffer of the stream is empty.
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
      end

      private def start_upload(message) : Nil
        done = @upload = Channel(Nil).new
        # It is no use to wait for a response while the server waits for the request.
        message.reader.patience = -> { !done.closed? }
        spawn(name: "HTTP3 upload") do
          upload(message)
        ensure
          done.close
        end
      end

      private def upload(message) : Nil
        io = @body.io.as(IO)
        buffer = Bytes.new(IO::DEFAULT_BUFFER_SIZE)
        sent = 0_i64
        loop do
          @body.touched = true
          size = io.read(buffer)
          break if size == 0
          sent += size
          begin
            message.write(buffer[0, size])
          rescue error : IO::TimeoutError
            raise error
          rescue IO::Error
            # The response, or its absence, tells why.
            return
          end
        end
        if (expected = @body.size) && sent != expected
          raise ArgumentError.new("Content-Length is #{expected}, but the body has #{sent} bytes")
        end
        message.finish
      rescue error
        return if @closed
        @upload_error = error
        # Wakes up the other fiber.
        message.cancel(ErrorCode::RequestCancelled)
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
        headers = head.headers
        bodiless = @request.method == "HEAD" || !HTTP::Client::Response.mandatory_body?(head.status)
        message.begin_content(bodiless ? 0_u64 : head.content_length)
        body = @body_io = Body.new(message)
        return Response.new(message, head.status, headers, nil) if bodiless
        io = decompressed(body, headers)
        charset = headers["Content-Type"]?.try { |type| MIME::MediaType.parse?(type) }.try(&.["charset"]?)
        io.set_encoding(charset, invalid: :skip) if charset && charset.compare("utf-8", case_insensitive: true) != 0
        Response.new(message, head.status, headers, io)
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
        code = ErrorCode::RequestRejected.value
        case error
        when QUIC::StreamReset, QUIC::StopSending then error.code == code
        when QUIC::ConnectionError                then @request.replayable? && error.reason.kind != QUIC::CloseReason::Kind::Local
        else                                           false
        end
      end

      # Releases everything. What is still in progress is cancelled.
      def close : Nil
        return if @closed
        @closed = true
        return unless message = @message
        if (upload = @upload) && !upload.closed?
          message.reset(ErrorCode::RequestCancelled)
          # Others may use the body from now on.
          upload.receive?
        end
        message.cancel(ErrorCode::RequestCancelled) unless message.ended?
        @connection.close_request(message)
      end
    end
  end
end
