module HTTP3
  class Server
    class Response
      # :nodoc:
      #
      # Sends the response on a stream. The first write sends the headers too.
      class Output < HTTP::Server::Response::Output
        property! http3_response : HTTP3::Server::Response

        def response : HTTP3::Server::Response
          http3_response
        end

        # Whether everything was sent.
        getter? complete = false

        @content_length : Int64?
        @sent = 0_i64
        # Whether the content is not sent.
        @bodiless = false

        def initialize(io : IO, @message : MessageStream, @head_only : Bool, @connect : Bool = false)
          super(io)
        end

        # Forgets a response of which nothing was sent.
        def reset : Nil
          super
          @content_length = nil
          @sent = 0_i64
          @bodiless = false
          response.trailers.clear
          response.never_indexed.clear
        end

        private def unbuffered_write(slice : Bytes) : Nil
          return if slice.empty?
          attempt { send(slice) }
        end

        private def unbuffered_flush : Nil
          attempt { send(Bytes.empty) }
        end

        # Not `Output#close`, which speaks HTTP/1.1.
        def close : Nil
          return if closed?
          begin
            announce_length
            check_length
            flush
            attempt { finish }
            unbuffered_close
          rescue error
            # Something else can be sent instead if nothing was sent yet.
            unbuffered_close if response.headers_sent?
            raise error
          end
        end

        # The size is known if everything fit into the buffer.
        private def announce_length : Nil
          return if response.headers_sent? || response.headers.has_key?("Content-Length")
          status = response.status
          # RFC 9110 section 9.3.6 forbids Content-Length on 2xx CONNECT responses.
          return if @connect && status.success?
          response.content_length = @out_count unless status.not_modified? || status.no_content? || status.informational?
        end

        # If everything fit into the buffer, it is not too late for another response.
        private def check_length : Nil
          return if response.headers_sent? || @head_only
          status = response.status
          return if status.not_modified? || status.no_content?
          expected = response.content_length
          raise wrong_length(expected, @out_count) if expected && expected != @out_count
        end

        private def wrong_length(expected, size) : HTTP3::Error
          HTTP3::Error.new("Content-Length is #{expected}, but the body has #{size} bytes")
        end

        private def finish : Nil
          if (expected = @content_length) && @sent != expected && !@bodiless
            raise wrong_length(expected, @sent)
          end
          unless response.trailers.empty? || @bodiless
            fields = QPACK::Headers.new
            Fields.append(fields, response.trailers)
            @message.write_head(fields)
          end
          @message.finish
          @complete = true
        end

        private def send(slice) : Nil
          first = !response.headers_sent?
          fields = begin_response if first
          size = @sent + slice.size
          if (expected = @content_length) && size > expected && !@bodiless
            raise HTTP3::Error.new("Content-Length is #{expected}, but the body has #{size} bytes or more")
          end
          slice = Bytes.empty if @bodiless
          if fields
            # Mark headers sent before writing so a concurrent body read cannot
            # emit 100 Continue while the initial HEADERS + DATA write blocks.
            before = @message.stream.bytes_written
            response.headers_sent = true
            begin
              @message.write_head(fields, slice)
            rescue error : HTTP3::Error
              response.headers_sent = false if @message.stream.bytes_written == before
              raise error
            end
          else
            @message.write(slice)
          end
          @sent = size
        end

        private def begin_response : QPACK::Headers
          fields = response.send_headers
          @content_length = response.content_length
          @bodiless = @head_only || response.status.no_content? || response.status.not_modified?
          if priority = response.headers["Priority"]?
            @message.chosen_priority = Priority.parse(priority, default: @message.client_priority)
          end
          fields
        end

        # Handlers know what `HTTP::Server::ClientError` means.
        private def attempt(&) : Nil
          yield
        rescue error : HTTP3::Error
          raise error
        rescue error : IO::Error
          unbuffered_close
          raise HTTP::Server::ClientError.new("Error while writing data to the client", error)
        end
      end
    end
  end
end
