module HTTP3
  # :nodoc:
  # Abstract interface for QUIC-like streams usable by HTTP/3.
  #
  # Both `QUIC::Stream` and test doubles (such as mock streams) can include
  # this module to work with `HTTP3::Stream` and `HTTP3::Connection`.
  #
  # ```
  # class MyStream
  #   include HTTP3::StreamProtocol
  #
  #   def id
  #     0_u64
  #   end
  #
  #   def write(data : Bytes); end
  #
  #   def write(data : Bytes, fin : Bool); end
  #
  #   def read(buffer : Bytes)
  #     0
  #   end
  #
  #   def finish; end
  #
  #   def finished_writing?
  #     false
  #   end
  #
  #   def finished_reading?
  #     false
  #   end
  #
  #   def close(error_code : UInt64); end
  # end
  # ```
  module StreamProtocol
    # Returns the unique QUIC stream identifier.
    #
    # ```
    # stream.id # => 0_u64
    # ```
    abstract def id

    # Writes `data` to the stream without signaling FIN.
    #
    # ```
    # stream.write("hello".to_slice)
    # ```
    abstract def write(data : Bytes)

    # Writes `data` to the stream, optionally closing the write side if `fin` is `true`.
    #
    # ```
    # stream.write("hello".to_slice, fin: true)
    # ```
    abstract def write(data : Bytes, fin : Bool)

    # Reads up to `buffer.size` bytes from the stream, returning the number of bytes read.
    #
    # ```
    # buf = Bytes.new(1024)
    # n = stream.read(buf)
    # ```
    abstract def read(buffer : Bytes)

    # Signals that no more data will be written to this stream (sends FIN).
    #
    # ```
    # stream.finish
    # ```
    abstract def finish

    # Returns `true` if the write side of the stream has been finished.
    #
    # ```
    # stream.finished_writing? # => false
    # ```
    abstract def finished_writing?

    # Returns `true` if the peer has finished sending data on this stream.
    #
    # ```
    # stream.finished_reading? # => false
    # ```
    abstract def finished_reading?

    # Abruptly resets or closes the stream with the given application `error_code`.
    #
    # ```
    # stream.close(HTTP3::Error::REQUEST_CANCELLED.to_u64)
    # ```
    abstract def close(error_code : UInt64)
  end

  # :nodoc:
  # Abstract interface for QUIC-like sessions usable by HTTP/3.
  #
  # ```
  # class MySession
  #   include HTTP3::SessionProtocol
  #
  #   def open_stream(kind : Symbol); end
  #
  #   def close(error_code : UInt64 = 0_u64); end
  #
  #   def send_datagram(data : Bytes); end
  # end
  # ```
  module SessionProtocol
    # Opens a new QUIC stream of the specified `kind` (`:bidirectional` or `:unidirectional`).
    #
    # ```
    # stream = session.open_stream(:bidirectional)
    # ```
    abstract def open_stream(kind : Symbol)

    # Closes the session with the given application `error_code`.
    #
    # ```
    # session.close(HTTP3::Error::NO_ERROR.to_u64)
    # ```
    abstract def close(error_code : UInt64 = 0_u64)

    # Sends an unreliable QUIC DATAGRAM frame containing `data`.
    #
    # ```
    # session.send_datagram(Bytes[1, 2, 3])
    # ```
    abstract def send_datagram(data : Bytes)
  end
end
