module HTTP3
  # Base class of the errors of this shard.
  #
  # Those of the transport are not wrapped: `QUIC::StreamReset` and
  # `QUIC::StopSending` when the peer gives up on a request, and
  # `QUIC::ConnectionError` when there is no connection (any more). All of them
  # are `IO::Error`s.
  class Error < IO::Error
  end
end
