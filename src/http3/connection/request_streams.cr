module HTTP3
  class Connection
    private def handle_request_stream(quic_stream : AnyStream)
      # Check for incoming WebTransport bidirectional stream (draft-ietf-webtrans-http3: signal 0x41 + session_id)
      peeked_bytes = peek_webtransport_bidi_stream(quic_stream)
      return unless peeked_bytes

      stream = Stream.new(self, quic_stream)
      stream.prepend_buffer(peeked_bytes) unless peeked_bytes.empty?
      @streams[quic_stream.id] = stream

      Log.debug { "New request stream #{quic_stream.id}" }

      headers = read_initial_request_headers(stream, quic_stream.id)
      return unless headers

      # Headers validated successfully - add to scheduler
      @scheduler.enqueue(stream)

      # Notify callback if set
      @on_stream.try &.call(stream)

      # If we have a handler (server mode), process the request
      if handler = @handler
        spawn_request_handler(stream, headers, handler, quic_stream.id)
      end
    end

    private def read_initial_request_headers(stream : Stream, stream_id : UInt64) : HTTP::Headers?
      Log.debug { "About to read and validate headers for stream #{stream_id}" }
      result = stream.read_headers
      Log.debug { "Headers validated successfully for stream #{stream_id}: #{result.inspect}" }
      result
    rescue ex : HTTP3::Exception
      Log.error(exception: ex) { "Header validation failed on stream #{stream_id}: #{ex.error_code} (0x#{ex.error_code.to_u64.to_s(16)})" }
      set_error(ex)
      close(ex.error_code)
      nil
    rescue ex : Exception
      Log.error(exception: ex) { "Error reading headers on stream #{stream_id}: #{ex.class} - #{ex.message}" }
      http3_ex = HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, ex.message || "Unknown error during header read")
      set_error(http3_ex)
      close(http3_ex.error_code)
      nil
    end

    private def spawn_request_handler(stream : Stream, headers : HTTP::Headers, handler : HTTP::Server::Context ->, stream_id : UInt64) : Nil
      spawn do
        begin
          process_request_with_headers(stream, headers, handler)
        rescue ex : HTTP3::Exception
          Log.error(exception: ex) { "Connection error from request stream #{stream_id}: #{ex.error_code} (0x#{ex.error_code.to_u64.to_s(16)})" }
          Log.debug { "Setting error and closing connection from request stream fiber" }
          set_error(ex)
          close(ex.error_code)
        rescue ex : Exception
          Log.error(exception: ex) { "Unexpected error from request stream #{stream_id}" }
          http3_ex = HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, ex.message || "Unknown error in request stream")
          Log.debug { "Converting unexpected error to INTERNAL_ERROR and closing connection" }
          set_error(http3_ex)
          close(http3_ex.error_code)
        end
      end
    end

    # Process an HTTP request (server mode)
    private def process_request_with_headers(stream : Stream, headers : HTTP::Headers, handler : HTTP::Server::Context ->)
      send_insert_count_increment_if_needed

      method = headers[":method"]? || "GET"
      path = headers[":path"]? || "/"
      protocol = headers[":protocol"]?

      if method == "CONNECT" && protocol
        handle_extended_connect_request(stream, headers, protocol)
        return
      end

      @push_manager.auto_push(self, stream, path) if @role == Role::Server

      %w(:method :path :scheme :authority).each { |key| headers.delete(key) }
      body_io = read_request_body(stream, method)
      request = HTTP::Request.new(method, path, headers, body: body_io, version: "HTTP/3")

      body_out = IO::Memory.new
      response = HTTP::Server::Response.new(IO::Memory.new, version: "HTTP/3")
      response.output = body_out

      handler.call(HTTP::Server::Context.new(request, response))
      send_http_response(stream, method, response, body_out.to_slice)

      @push_manager.clear_stream(stream.quic_stream.id)
      @scheduler.remove(stream)
      @streams.delete(stream.quic_stream.id)
    rescue ex : HTTP3::Exception
      Log.error(exception: ex) { "HTTP/3 error processing request on stream #{stream.quic_stream.id}" }

      if ex.error_code.stream_error?
        stream.close_with_error(ex.error_code)
      else
        raise ex
      end
    rescue ex
      Log.error(exception: ex) { "Error processing request on stream #{stream.quic_stream.id}" }
    end

    private def handle_extended_connect_request(stream : Stream, headers : HTTP::Headers, protocol : String) : Nil
      unless @settings.enable_connect_protocol || @peer_settings.try(&.enable_connect_protocol)
        raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR,
          "Extended CONNECT not enabled but :protocol pseudo-header present")
      end

      return if @extended_connect_handler.handle(stream, headers)

      error_headers = HTTP::Headers.new
      error_headers[":status"] = "501"
      error_headers["content-type"] = "text/plain"
      stream.send_headers(error_headers)
      stream.send_data("Unsupported protocol: #{protocol}".to_slice)
      stream.finish
    end

    private def read_request_body(stream : Stream, method : String) : IO::Memory?
      return nil if method == "GET" || method == "HEAD"

      mem = IO::Memory.new
      begin
        loop do
          chunk = stream.read_data
          break if chunk.nil?
          mem.write(chunk) unless chunk.empty?
        end
      rescue IO::EOFError
      end
      return nil unless mem.size > 0

      mem.rewind
      mem
    end

    private def send_http_response(stream : Stream, method : String, response : HTTP::Server::Response, body_bytes : Bytes) : Nil
      resp_headers = HTTP::Headers.new
      resp_headers[":status"] = response.status_code.to_s
      response.headers.each do |name, values|
        lower = name.downcase
        next if HeaderValidator::CONNECTION_SPECIFIC_HEADERS.includes?(lower)
        values.each { |value| resp_headers.add(lower, value) }
      end
      if !resp_headers.has_key?("content-length") && response.status_code != 204 && response.status_code != 304
        resp_headers["content-length"] = body_bytes.size.to_s
      end

      stream.send_headers(resp_headers)
      stream.send_data(body_bytes) if body_bytes.size > 0 && method != "HEAD"
      stream.finish
    end

    # Opens a new client-initiated bidirectional HTTP/3 request stream.
    #
    # Raises `HTTP3::Exception` (`Error::REQUEST_REJECTED`) if a `GOAWAY` frame
    # has already been received, or `Error::STREAM_CREATION_ERROR` if the QUIC
    # peer stream limit is exceeded.
    #
    # ```
    # stream = conn.create_request_stream
    # stream.send_headers(HTTP::Headers{
    #   ":method"    => "GET",
    #   ":scheme"    => "https",
    #   ":authority" => "example.com",
    #   ":path"      => "/",
    # })
    # stream.finish
    # ```
    def create_request_stream : Stream
      # RFC 9114 Section 5.2: Cannot create new requests after receiving GOAWAY
      if @received_goaway_stream_id
        raise HTTP3::Exception.new(HTTP3::Error::REQUEST_REJECTED,
          "Cannot create new request after GOAWAY")
      end

      # QUIC::Session.open_stream will enforce stream limits and raise StreamLimitExceeded
      # if the limit is reached (assuming QUIC shard has this implemented)
      begin
        quic_stream = @quic_session.open_stream(:bidirectional)
        stream = Stream.new(self, quic_stream)
        @streams[quic_stream.id] = stream
        stream
      rescue ex : QUIC::StreamLimitExceeded
        # Convert to HTTP/3 error
        raise HTTP3::Exception.new(
          HTTP3::Error::STREAM_CREATION_ERROR,
          "Stream limit exceeded: #{ex.message}"
        )
      end
    end

    # Convenience helper (client mode) that opens a new request stream, sends
    # `HEADERS` (with `:method`, `:scheme = "https"`, `:path`, plus `headers`),
    # optionally sends `body` in a `DATA` frame, finishes the stream, and
    # returns the `Stream` for reading the response.
    #
    # ```
    # stream = conn.send_request("POST", "/echo", HTTP::Headers{":authority" => "example.com"}, "hello")
    # response_headers = stream.read_headers
    # ```
    def send_request(method : String, path : String, headers : HTTP::Headers, body : String | Bytes | IO | Nil = nil) : Stream
      stream = create_request_stream

      # Add pseudo-headers
      request_headers = HTTP::Headers.new
      request_headers[":method"] = method
      request_headers[":scheme"] = "https" # HTTP/3 always uses TLS
      request_headers[":path"] = path
      # :authority should be set by caller in headers

      # Merge other headers
      headers.each do |key, values|
        values.each { |value| request_headers.add(key, value) }
      end

      # Send HEADERS frame
      stream.send_headers(request_headers)

      # Send body if present
      if body
        case body
        when String
          stream.send_data(body.to_slice)
        when Bytes
          stream.send_data(body)
        when IO
          # Read entire IO into memory and send as DATA frame
          data = body.gets_to_end
          stream.send_data(data.to_slice)
        end
      end

      # Finish stream
      stream.finish

      stream
    end
  end
end
