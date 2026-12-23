module HTTP3
  # Protocol for QUIC-like streams that can be used with HTTP/3
  #
  # This module defines the minimal interface required for a stream to work
  # with HTTP/3. Both QUIC::Stream and MockQUIC::Stream should satisfy this protocol.
  module StreamProtocol
    abstract def id
    abstract def write(data : Bytes)
    abstract def write(data : Bytes, fin : Bool)
    abstract def read(buffer : Bytes)
    abstract def finish
    abstract def finished_writing?
    abstract def finished_reading?
    abstract def close(error_code : UInt64)
  end

  # Protocol for QUIC-like sessions
  module SessionProtocol
    abstract def open_stream(kind : Symbol)
    abstract def close(error_code : UInt64 = 0_u64)
    abstract def send_datagram(data : Bytes)
  end
end
