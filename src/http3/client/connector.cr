module HTTP3
  class Client
    # :nodoc:
    #
    # Provides the connection, and makes a new one when necessary. Any number of
    # fibers can wait for the same.
    class Connector
      # How often to try again when a server is closed at the wrong moment.
      private MAX_ATTEMPTS = 3

      # Error codes of QUIC (RFC 9000 section 20.1).
      private CONNECTION_REFUSED = 0x2_u64
      private APPLICATION_ERROR  = 0xc_u64

      # A connection that is being made.
      private class Attempt
        getter done = Channel(Nil).new
        property result : ClientConnection | Exception | Nil
      end

      @mutex = Sync::Mutex.new
      @connection : ClientConnection?
      @attempt : Attempt?

      def initialize(@client : QUIC::Client, @host : String, @port : Int32, @config : Config, @settings : Settings,
                     @extensions : Array(Extension))
      end

      # Raises `IO::TimeoutError` after *timeout*, and otherwise what prevents the
      # connection.
      def connection(timeout : Time::Span?) : ClientConnection
        deadline = Time.instant + timeout if timeout
        attempt = @mutex.synchronize do
          if (connection = @connection) && !connection.going_away?
            return connection
          end
          @connection = nil
          @attempt ||= start
        end
        wait(attempt, deadline)
        case result = attempt.result
        in Exception        then raise copy(result)
        in ClientConnection then result
        in Nil              then raise "BUG: no connection"
        end
      end

      private def wait(attempt, deadline) : Nil
        return attempt.done.receive? unless deadline
        select
        when attempt.done.receive?
        when timeout(Math.max(deadline - Time.instant, Time::Span::ZERO))
          raise IO::TimeoutError.new("Connect timed out")
        end
      end

      # Several fibers may raise it at the same time.
      private def copy(error : Exception) : Exception
        case error
        when QUIC::ConnectionError, Socket::Error, IO::TimeoutError then error.dup
        else                                                             error
        end
      end

      # In a fiber, so that those who wait can be woken.
      private def start : Attempt
        attempt = Attempt.new
        spawn(name: "HTTP3 connect") do
          complete(attempt, connect)
        rescue error
          complete(attempt, error)
        end
        attempt
      end

      # A server that is closed says so to clients that are about to connect. There may
      # be another in its place.
      private def connect : ClientConnection
        attempt = 0
        loop do
          attempt += 1
          return establish
        rescue error : QUIC::ConnectionError
          raise error unless attempt < MAX_ATTEMPTS && closing?(error.reason)
        end
      end

      # Whether the server has nothing against the connection, but does not want any.
      private def closing?(reason) : Bool
        return false unless reason.kind.remote?
        if reason.application?
          reason.code == ErrorCode::NoError.value
        else
          # The code of the application is not sent before the handshake is complete
          # (RFC 9000 section 10.2.3).
          reason.code.in?(CONNECTION_REFUSED, APPLICATION_ERROR)
        end
      end

      private def establish : ClientConnection
        session = @client.connect(@host, @port)
        begin
          ClientConnection.start(session, @config, @settings, @extensions)
        rescue error
          session.close(ErrorCode::InternalError.value)
          raise error
        end
      end

      private def complete(attempt, result) : Nil
        wanted = @mutex.synchronize do
          next false unless @attempt.same?(attempt)
          @attempt = nil
          @connection = result if result.is_a?(ClientConnection)
          attempt.result = result
          true
        end
        return attempt.done.close if wanted
        result.close if result.is_a?(ClientConnection)
      end

      def close : Nil
        connection, attempt = @mutex.synchronize do
          state = {@connection, @attempt}
          @connection = @attempt = nil
          state.tap { state[1].try(&.result=(Error.new("The client was closed"))) }
        end
        attempt.try(&.done.close)
        connection.try(&.close)
      end
    end
  end
end
