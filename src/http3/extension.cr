module HTTP3
  # A protocol that shares connections with HTTP/3, like WebTransport. Give it to
  # a `Server` or `Client` when creating them.
  #
  # An extension says what it needs of every connection. For what it does there, it
  # creates a `Handler` per connection.
  #
  # ```
  # # Counts the streams of type 0x2a.
  # class Counter < HTTP3::Extension
  #   def stream_types : Enumerable(UInt64)
  #     {0x2a_u64}
  #   end
  #
  #   def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
  #     Handler.new
  #   end
  #
  #   class Handler < HTTP3::Extension::Handler
  #     getter count = Atomic(Int32).new(0)
  #
  #     def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
  #       @count.add(1)
  #       stream.close
  #     end
  #   end
  # end
  #
  # client = HTTP3::Client.new("localhost", 4433, extensions: {Counter.new})
  # client.connection.extension(Counter::Handler).count.get # => 0
  # client.close
  # ```
  abstract class Extension
    # Settings to announce to the peer, by ID.
    def settings : Hash(UInt64, UInt64)
      {} of UInt64 => UInt64
    end

    # Whether to enable HTTP datagrams (RFC 9297), for `Tunnel#receive_datagram`
    # and `Tunnel#send_datagram`.
    def datagrams? : Bool
      false
    end

    # For servers: the names of the protocols that clients can start with extended
    # CONNECT (RFC 9220), as passed to `Handler#accept_connect`.
    def protocols : Enumerable(String)
      [] of String
    end

    # The types of the unidirectional streams passed to `Handler#accept_stream`.
    def stream_types : Enumerable(UInt64)
      [] of UInt64
    end

    # The types of frames that turn a bidirectional stream they are the first of
    # into one passed to `Handler#accept_stream`.
    def frame_types : Enumerable(UInt64)
      [] of UInt64
    end

    # Whether the streams passed to `Handler#accept_stream` count against the limit of the
    # peer until `QUIC::Stream#release` or `QUIC::Stream#close`, even if they are over
    # before. Return true if the handler queues streams for somebody who takes them later:
    # then no more can wait than the peer may have open.
    def hold_streams? : Bool
      false
    end

    # What to close the connection with if one of the `#frame_types` appears later in a
    # stream.
    def misplaced_frame_error : ErrorCode | UInt64
      ErrorCode::FrameUnexpected
    end

    # Creates what handles this extension on *connection*. Called before anything
    # of the peer is looked at.
    abstract def attach(connection : Connection) : Handler
  end
end

require "./extension/handler"
