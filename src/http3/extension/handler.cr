module HTTP3
  abstract class Extension
    # What an `Extension` does on one connection. `Connection#extension` finds it.
    #
    # Each method is called on a fiber of its own, and may wait. If it raises
    # `StreamError`, the stream is reset, and with `ConnectionError`, the
    # connection is closed; with their codes. Other errors are logged, and reset the
    # stream too.
    abstract class Handler
      # Takes over a stream of one of the `Extension#stream_types` or
      # `Extension#frame_types`. The type has been read, and nothing after it: the
      # stream begins with whatever the extension defines to come next. It has to
      # be closed at some time, in or after this method.
      #
      # Such a stream can arrive before the CONNECT request that it belongs to.
      # Return as soon as possible, because while this method runs, bidirectional
      # streams count for `Config#max_concurrent_requests`.
      def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
        stream.close
      end

      # What to close the connection with if one of the `Extension#frame_types` appears in
      # a stream, but is not the first frame of it.
      def misplaced_frame_error : ErrorCode | UInt64
        ErrorCode::FrameUnexpected
      end

      # See `Extension#hold_streams?`.
      #
      # :nodoc:
      property? holds_streams = false

      # For servers: answers a request for one of the `Extension#protocols`, with
      # `ConnectRequest#accept` or `ConnectRequest#refuse`. When this method
      # returns, the tunnel is closed.
      def accept_connect(request : ConnectRequest) : Nil
      end

      # Either side wants to close the connection when all requests are done, and
      # no new ones are possible (GOAWAY).
      def going_away : Nil
      end

      # The connection is over.
      def connection_closed(reason : QUIC::CloseReason) : Nil
      end
    end
  end
end
