module HTTP3
  class Server
    # :nodoc:
    #
    # Runs the handlers for a request, like `HTTP::Server::RequestProcessor`.
    class RequestProcessor
      def initialize(@handler : HTTP::Handler | HTTP::Handler::HandlerProc, @config : Config)
      end

      def process(message : MessageStream, head : RequestHead) : Nil
        length = head.content_length
        response = Response.new(message, head_only: head.method == "HEAD")
        message.begin_content(length)
        limit = @config.max_request_body_size
        if limit && length && length > limit
          return respond(response, message) { response.respond_with_status(:payload_too_large) }
        end
        unless message.empty?
          body = Body.new(message, limit) { send_continue(head, response) }
        end
        request = Request.new(head, message, body)
        context = HTTP::Server::Context.new(request, response,
          remote_address: message.connection.session.remote_address, local_address: message.connection.session.local_address)
        respond(response, message) { @handler.call(context) }
      end

      # Clients may wait for this before they send the body.
      private def send_continue(head, response) : Nil
        return if response.headers_sent? || !HTTP.expect_continue?(head.headers)
        response.inform(:continue)
      end

      # Runs the block, and sees to it that there is a response, or that the client
      # knows that there is none.
      private def respond(response, message, &) : Nil
        code = ErrorCode::InternalError
        Log.with_context do
          begin
            yield
            # Compresses what is left, for example, if it was changed.
            response.output.close
          rescue error : HTTP::Server::ClientError
            Log.debug(exception: error.cause) { error.message }
          rescue error
            code = ErrorCode::RequestCancelled if error.is_a?(QUIC::StreamReset)
            fail(response, error)
          end
        end
      ensure
        message.reset(code || ErrorCode::InternalError) unless response.complete?
      end

      private def fail(response, error) : Nil
        case error
        when StreamError, QUIC::Error
          # The client is to blame, or gone.
          return Log.debug(exception: error) { "Request failed" }
        when BodyTooLargeError then status = HTTP::Status::PAYLOAD_TOO_LARGE
        when IO::TimeoutError  then status = HTTP::Status::REQUEST_TIMEOUT
        else
          status = HTTP::Status::INTERNAL_SERVER_ERROR
          Log.error(exception: error) { "Unhandled exception on HTTP::Handler" }
        end
        return if response.closed? || response.headers_sent?
        begin
          response.respond_with_status(status)
        rescue error : HTTP::Server::ClientError
          Log.debug(exception: error.cause) { error.message }
        end
      end
    end
  end
end
