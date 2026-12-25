module HTTP3
  # The limits and timeouts of a `Client` or `Server`, which copies them when it is
  # created.
  #
  # ```
  # config = HTTP3::Config.new
  # config.max_request_body_size = 10_000_000
  # config.quic.max_connections = 50_000
  # ```
  #
  # Values out of range raise `ArgumentError`.
  class Config
    private macro setting(name, type, default, condition)
      getter {{ name }} : {{ type }} = {{ default }}

      def {{ name }}=(value : {{ type }})
        raise ArgumentError.new("{{ name }} out of range: #{value}") unless {{ condition }}
        @{{ name }} = value
      end
    end

    # The settings of the transport. Its `idle_timeout` is how long until a peer
    # that vanished is noticed, because connections are kept alive while they are
    # idle; see `#idle_timeout` for ending them.
    #
    # `datagrams` depends on whether an `Extension` needs them, whatever is set
    # here, and `early_data` is not supported.
    getter quic : QUIC::Config

    # The largest headers to accept: the sum of the sizes of all names and
    # values, and 32 bytes for each (RFC 9114 section 4.2.2). Servers answer
    # requests that have more with status 431.
    setting max_header_size, Int32, HTTP::MAX_HEADERS_SIZE, value.positive?

    # How many bytes the body of a request may have before reading it raises
    # `BodyTooLargeError`. Requests that announce more get status 413. Nil, the
    # default, means that there is no limit; bodies are not held in memory, unless the
    # handler does so.
    setting max_request_body_size, Int64?, nil, value.nil? || !value.negative?

    # For clients: how many bytes the body of a response may have, after decompression,
    # before reading it raises `BodyTooLargeError`. Nil, the default, means that there
    # is no limit. Set one if a server that you do not trust could exhaust the memory,
    # because methods without a block return the whole body as a `String`.
    setting max_response_body_size, Int64?, nil, value.nil? || !value.negative?

    # How many requests of a connection a server handles at a time. As many can
    # wait; more are rejected, in a way that clients can try again.
    setting max_concurrent_requests, Int32, 128, value.positive?

    # How long the headers of a request may take to arrive. A peer that does not read
    # the streams that others depend on for so long is disconnected.
    setting header_timeout, Time::Span, 10.seconds, value.positive?

    # How long a handler waits for data of the request body, before it gets an
    # `IO::TimeoutError`. A `Client` has its own.
    setting read_timeout, Time::Span?, 1.minute, value.nil? || value.positive?

    # How long a handler waits until the client is ready to receive more of the
    # response. A `Client` has its own.
    setting write_timeout, Time::Span?, 1.minute, value.nil? || value.positive?

    # Connections without requests for this long are closed. Nil means never.
    setting idle_timeout, Time::Span?, 1.minute, value.nil? || value.positive?

    # How long `Server#close` waits for requests to end.
    setting drain_timeout, Time::Span, 30.seconds, !value.negative?

    # How much memory, in bytes, the peer may use for compressing headers, per
    # connection.
    setting decoder_table_capacity, Int32, 4096, 0 <= value <= 1 << 30

    # How much memory, in bytes, to use for compressing headers, per connection,
    # if the peer allows it.
    setting encoder_table_capacity, Int32, 4096, 0 <= value <= 1 << 30

    # How many streams may wait for what they need to decompress their headers.
    setting blocked_streams, Int32, 32, !value.negative?

    # How many datagrams of a `Tunnel` wait to be received, before the oldest are
    # dropped.
    setting datagram_queue, Int32, 128, value.positive?

    def initialize
      @quic = QUIC::Config.new
      @quic.max_streams_uni = 16
      @quic.keep_alive_interval = 10.seconds
      @quic.datagrams = false
    end

    # Copies the configuration, including that of the transport.
    def dup : self
      copy = super
      copy.quic = @quic.dup
      copy
    end

    protected setter quic
  end
end
