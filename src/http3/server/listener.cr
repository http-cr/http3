module HTTP3
  class Server
    # :nodoc:
    #
    # Makes a `Server` look like a socket that never accepts anything.
    class Listener
      include Socket::Server

      def initialize(@server : HTTP3::Server)
        @closed = Channel(Nil).new
        @failed = false
      end

      # Runs the server, and returns when all requests are done after `#close`.
      def accept? : IO?
        return if @failed
        begin
          @server.listen
        rescue error
          # `HTTP::Server` would call this again and again, and never let anybody else
          # run.
          unless @server.closed?
            # Before anything else can fail.
            @failed = true
            Log.error(exception: error) { "The HTTP/3 server cannot run" }
            return
          end
        end
        @closed.receive?
        nil
      end

      def accept : IO
        accept? || raise IO::Error.new("Closed")
      end

      def local_address : Socket::IPAddress
        @server.addresses.first
      end

      def close : Nil
        spawn(name: "HTTP3 shutdown") do
          @server.close
        ensure
          @closed.close
        end
      end

      def closed? : Bool
        @closed.closed?
      end
    end
  end
end
