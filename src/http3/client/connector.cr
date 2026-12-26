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
      @close_generation = 0_u64
      # What early data of the next connection needs: a ticket, and what the server
      # announced in the connection that the ticket is from.
      @resumption : {QUIC::SessionTicket, Settings}?

      def initialize(@client : QUIC::Client, @host : String, @port : Int32, @config : Config, @settings : Settings,
                     @extensions : Array(Extension))
      end

      # Raises `IO::TimeoutError` after *timeout*, and otherwise what prevents the
      # connection.
      #
      # With *early*, the handshake may not be complete, so that a request can be sent as
      # early data. See `ClientConnection#wait_settled`.
      def connection(timeout : Time::Span?, *, early : Bool = false, generation : UInt64? = nil) : ClientConnection
        deadline = Time.instant + timeout if timeout
        connection = provide(deadline, early, generation)
        connection.wait_settled(deadline.try(&.-(Time.instant))) unless early
        connection
      end

      private def provide(deadline, early, generation) : ClientConnection
        attempt = @mutex.synchronize do
          raise Error.new("The client was closed") if generation && generation != @close_generation
          if (connection = @connection) && !connection.going_away?
            return connection
          end
          forget_connection
          @attempt ||= start(early ? take_resumption : nil)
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

      # Called with the lock held.
      private def forget_connection : Nil
        return unless connection = @connection
        @connection = nil
        return unless @config.early_data?
        ticket, settings = connection.session.session_ticket, connection.peer_settings?
        @resumption = {ticket, settings} if ticket && settings && ticket.early_data?
      end

      # A ticket should be used once.
      private def take_resumption
        resumption = @resumption
        @resumption = nil
        resumption
      end

      # Several fibers may raise it at the same time.
      private def copy(error : Exception) : Exception
        case error
        when QUIC::ConnectionError, Socket::Error, IO::TimeoutError then error.dup
        else                                                             error
        end
      end

      # In a fiber, so that those who wait can be woken.
      private def start(resumption) : Attempt
        attempt = Attempt.new
        spawn(name: "HTTP3 connect") do
          complete(attempt, resumption ? establish(*resumption) : connect)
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

      # With a *ticket* the handshake need not be complete.
      private def establish(ticket : QUIC::SessionTicket? = nil, remembered : Settings? = nil) : ClientConnection
        session = @client.connect(@host, @port, ticket: ticket, early_data: !ticket.nil?)
        begin
          ClientConnection.start(session, @config, @settings, @extensions, remembered)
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

      def close_generation : UInt64
        @mutex.synchronize { @close_generation }
      end

      def close : Nil
        connection, attempt = @mutex.synchronize do
          @close_generation += 1
          state = {@connection, @attempt}
          forget_connection
          @attempt = nil
          state.tap { state[1].try(&.result=(Error.new("The client was closed"))) }
        end
        attempt.try(&.done.close)
        connection.try(&.close)
      end
    end
  end
end
