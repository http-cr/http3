module HTTP3
  # A connection, from either side. For an `Extension`, which can use it for more
  # than requests.
  #
  # All methods can be called from any fiber.
  abstract class Connection
    # How much of an unknown frame to skip on the control stream.
    private MAX_IGNORED_FRAME = 1_048_576

    # The connection of the transport. Its `QUIC::Session#close_reason` tells why
    # it is over. Use `#open_stream` to open streams, and leave accepting streams
    # and receiving datagrams to this class.
    getter session : QUIC::Session

    # :nodoc:
    getter config : Config

    # Guards everything that changes, and is never held while waiting.
    @mutex = Sync::Mutex.new

    @control : QUIC::Stream
    @control_mutex = Sync::Mutex.new
    @encoder : QPACK::Encoder
    @encoder_stream : QUIC::Stream
    @decoder : QPACK::Decoder
    @decoder_stream : QUIC::Stream

    @peer_settings : Settings?
    @peer_settings_known = Channel(Nil).new
    @peer_streams = Set(StreamType).new
    @unidirectional = 0
    # Closed when nothing more will be read from the control stream.
    @control_ended = Channel(Nil).new

    @extensions = [] of Extension::Handler
    @stream_handlers = {} of UInt64 => Extension::Handler
    @frame_handlers = {} of UInt64 => Extension::Handler
    @protocol_handlers = {} of String => Extension::Handler
    # Nil if datagrams are not enabled.
    @datagrams : DatagramRouter?
    # Streams of the peer with instructions for compressing headers. `#run` reads them.
    @qpack_streams = {} of Int64 => StreamType

    # Requests in progress.
    @active = 0
    @last_active = Time.instant
    @drained : Channel(Nil)?
    @ending = false

    # :nodoc:
    #
    # Sends the settings.
    def initialize(@session, @config, local_settings : Settings)
      @encoder = QPACK::Encoder.new(capacity: @config.encoder_table_capacity.to_u64)
      @decoder = QPACK::Decoder.new(@config.decoder_table_capacity.to_u64, @config.blocked_streams.to_u64,
        max_field_section_size: @config.max_header_size.to_u64)
      @control = Connection.open_control(@session, @config, local_settings)
      @encoder_stream = Connection.open(@session, @config, StreamType::QpackEncoder)
      @decoder_stream = Connection.open(@session, @config, StreamType::QpackDecoder)
    end

    protected def self.open_control(session, config, settings) : QUIC::Stream
      open(session, config, StreamType::Control) do |io|
        payload = IO::Memory.new
        settings.to_io(payload)
        write_frame(io, FrameType::Settings, payload.to_slice)
      end
    end

    # :nodoc:
    #
    # The settings to announce with *extensions*.
    def self.settings(config : Config, extensions : Enumerable(Extension), *, server : Bool) : Settings
      values = {
        Settings::QPACK_MAX_TABLE_CAPACITY => config.decoder_table_capacity.to_u64,
        Settings::QPACK_BLOCKED_STREAMS    => config.blocked_streams.to_u64,
        Settings::MAX_FIELD_SECTION_SIZE   => config.max_header_size.to_u64,
        # One without meaning, to keep others from relying on knowing them all (RFC
        # 9114 section 7.2.4.1).
        0x1f_u64 * Random.rand(0x1000_0000) + 0x21 => Random.rand(0x4000).to_u64,
      }
      values[Settings::H3_DATAGRAM] = 1_u64 if extensions.any?(&.datagrams?)
      values[Settings::ENABLE_CONNECT_PROTOCOL] = 1_u64 if server && extensions.any? { |extension| !extension.protocols.empty? }
      extensions.each do |extension|
        extension.settings.each do |id, value|
          raise ArgumentError.new("Conflicting values for setting 0x#{id.to_s(16)}") if values.fetch(id, value) != value
          values[id] = value
        end
      end
      Settings.new(values)
    end

    # Streams without which the connection cannot go on.
    protected def self.open(session, config, type : StreamType) : QUIC::Stream
      open(session, config, type) { }
    end

    protected def self.open(session, config, type : StreamType, & : IO ->) : QUIC::Stream
      buffer = IO::Memory.new
      Varint.write(buffer, type.value)
      yield buffer
      loop do
        return open(session, config, buffer.to_slice)
      rescue QUIC::EarlyDataRejected
        # Just now. It does not happen twice.
      end
    end

    private def self.open(session, config, content : Bytes) : QUIC::Stream
      stream = session.open_stream(:unidirectional, timeout: config.header_timeout)
      # Everything else depends on them.
      stream.priority = QUIC::Priority.new(0)
      stream.write_timeout = config.header_timeout
      stream.write(content)
      stream
    end

    protected def self.write_frame(io : IO, type : FrameType, payload : Bytes) : Nil
      Varint.write(io, type.value)
      Varint.write(io, payload.size)
      io.write(payload)
    end

    # Whether this is the side of the server.
    def server? : Bool
      @session.server?
    end

    # Whether the connection is over.
    def closed? : Bool
      @session.closed?
    end

    # Whether no new requests are possible.
    def going_away? : Bool
      @mutex.synchronize { @ending } || closed?
    end

    # What the peer announced. Nil if that has not arrived yet.
    def peer_settings? : Settings?
      @mutex.synchronize { @peer_settings }
    end

    # What to go by until the settings of the peer arrive.
    private def known_settings? : Settings?
      peer_settings?
    end

    # Waits for the settings of the peer. Raises `IO::TimeoutError` if they do not
    # arrive within *timeout*, by default `Config#header_timeout`, and
    # `QUIC::ConnectionError` if the connection is over before.
    def peer_settings(timeout : Time::Span = config.header_timeout) : Settings
      select
      when @peer_settings_known.receive?
      when timeout(timeout)
        raise IO::TimeoutError.new("The peer sent no settings")
      end
      peer_settings? || raise QUIC::ConnectionError.new(@session.wait_closed)
    end

    # The part of an extension that handles this connection. Raises `KeyError` if
    # there is no *type*.
    def extension(type : T.class) : T forall T
      @extensions.each do |handler|
        return handler if handler.is_a?(T)
      end
      raise KeyError.new("The connection has no #{type}")
    end

    # Opens a stream for an extension, and writes *type*, which is that of the
    # stream or, if it is bidirectional, of its first frame. The caller has to
    # close it.
    #
    # Waits while the peer does not allow another stream, but not longer than
    # *timeout*.
    def open_stream(kind : QUIC::StreamKind, type : UInt64, *, timeout : Time::Span? = nil) : QUIC::Stream
      stream = @session.open_stream(kind, timeout: timeout)
      Varint.write(stream, type)
      stream
    end

    # Closes the connection at once. Requests in progress fail.
    def close(code : ErrorCode | UInt64 = ErrorCode::NoError, reason : String = "") : Nil
      @session.close(code.to_u64, reason)
    end

    # Waits until the connection is over, and returns why.
    def wait_closed(timeout : Time::Span? = nil) : QUIC::CloseReason
      @session.wait_closed(timeout)
    end

    def inspect(io : IO) : Nil
      io << "#<" << self.class << ' ' << @session.remote_address << '>'
    end

    # Handles what the peer does until the connection is over.
    #
    # :nodoc:
    def run(extensions : Enumerable(Extension)) : Nil
      attach(extensions)
      while arrival = next_arrival
        case arrival
        in Bytes        then route_datagram(arrival)
        in QUIC::Stream then handle_stream(arrival)
        end
      end
    ensure
      finish
    end

    private def attach(extensions) : Nil
      @datagrams = DatagramRouter.new(@config.datagram_queue, early: server?) if extensions.any?(&.datagrams?)
      extensions.each do |extension|
        handler = extension.attach(self)
        handler.holds_streams = extension.hold_streams?
        @hold_streams ||= extension.hold_streams?
        @extensions << handler
        extension.stream_types.each { |type| @stream_handlers[type] = handler }
        extension.frame_types.each { |type| @frame_handlers[type] = handler }
        extension.protocols.each { |protocol| @protocol_handlers[protocol] = handler }
      end
      ready
    end

    # Whether streams have to count until an extension releases them.
    @hold_streams = false

    # A new stream, or one with instructions.
    private def handle_stream(stream) : Nil
      if type = @mutex.synchronize { @qpack_streams[stream.id]? }
        return critical(type) { receive_instructions(stream, type) }
      end
      stream.bidirectional? ? accept_bidirectional(stream) : accept_unidirectional(stream)
    end

    # Streams for extensions need a slot for a moment. None is refused only because the
    # peer opens as many at once as it may.
    protected def expect_streams(slots : Slots) : Nil
      return if @frame_handlers.empty?
      slots.waiting_limit = Math.max(slots.waiting_limit, @config.quic.max_streams_bidi)
    end

    # Called when requests are possible.
    private def ready : Nil
    end

    # Ends the connection if nothing happens for too long.
    private def next_arrival : QUIC::Stream | Bytes | Nil
      loop do
        return @session.next_arrival(idle_time_left, hold: @hold_streams)
      rescue IO::TimeoutError
        end_idle
      end
    end

    private def idle_time_left : Time::Span?
      return unless limit = @config.idle_timeout
      @mutex.synchronize do
        return if @ending
        return limit if @active > 0
        Math.max(limit - (Time.instant - @last_active), Time::Span::ZERO)
      end
    end

    private def end_idle : Nil
      return unless limit = @config.idle_timeout
      start = @mutex.synchronize do
        next false if @ending || @active > 0
        next false if Time.instant - @last_active < limit
        @ending = true
        true
      end
      spawn(name: "HTTP3 shutdown") { shutdown(nil) } if start
    end

    private def finish : Nil
      @peer_settings_known.close
      @control_ended.close unless @mutex.synchronize { @peer_streams.includes?(StreamType::Control) }
      @decoder.close
      @datagrams.try(&.close)
      # The session can be open still if something failed.
      close(ErrorCode::InternalError) unless closed?
      drained = @mutex.synchronize { @drained.tap { @drained = nil } }
      drained.try(&.close)
      return if @extensions.empty?
      reason = @session.wait_closed
      @extensions.each { |handler| notify(handler, &.connection_closed(reason)) }
    end

    # Tells an extension something that it may ignore.
    private def notify(handler, &block : Extension::Handler ->) : Nil
      spawn(name: "HTTP3 extension") do
        block.call(handler)
      rescue error
        Log.error(exception: error) { "Unhandled exception in #{handler.class}" }
      end
    end

    # Closes the connection because of *error*.
    #
    # :nodoc:
    def close_with(error : ConnectionError) : Nil
      Log.debug(exception: error) { "Closing connection with #{@session.remote_address}" } unless closed?
      close(error.code, (error.message || "").byte_slice(0, 200).scrub)
    end

    # Requests.

    # Counts a request, unless the connection is going away.
    protected def enter : Bool
      @mutex.synchronize { enter? }
    end

    # Same, but called with the lock held.
    private def enter? : Bool
      return false if @ending
      @active += 1
      true
    end

    protected def leave : Nil
      drained = @mutex.synchronize do
        @active -= 1
        @last_active = Time.instant
        # Whoever waits looks again whether it is `idle?`.
        next unless @active == 0
        channel = @drained
        @drained = nil
        channel
      end
      drained.try(&.close)
    end

    # Whether there are no requests. Called with the lock held.
    private def idle? : Bool
      @active == 0
    end

    # Waits until there are no requests. Returns false if there still are after
    # *timeout* (or waits without a deadline if *timeout* is nil).
    protected def wait_drained(timeout : Time::Span?) : Bool
      deadline = timeout.try { |span| Time.instant + span }
      loop do
        drained = @mutex.synchronize do
          return true if idle? || closed?
          @drained ||= Channel(Nil).new
        end
        unless deadline
          drained.receive?
          next
        end
        select
        when drained.receive?
        when timeout(Math.max(deadline - Time.instant, Time::Span::ZERO))
          return false
        end
      end
    end

    # Compresses *fields* for the stream *id*, on which the result has to be sent.
    # Raises `Error` if the peer does not accept that many.
    #
    # :nodoc:
    def encode(id : UInt64, fields : QPACK::Headers) : Bytes
      if (limit = known_settings?.try(&.max_field_section_size)) && (size = fields.field_section_size) > limit
        raise Error.new("The peer accepts only #{limit} bytes of headers, not #{size}")
      end
      section = @encoder.encode(id, fields)
      write_critical { @encoder.write_instructions(@encoder_stream) }
      section
    end

    # Decompresses the headers received on the stream *id*. Waits for the
    # instructions they depend on until *deadline*.
    #
    # :nodoc:
    def decode(id : UInt64, section : Bytes, deadline : Time::Instant) : QPACK::Headers
      finish_decode(start_decode(id, section), deadline)
    end

    # :nodoc:
    def start_decode(id : UInt64, section : Bytes) : QPACK::Headers | QPACK::BlockedSection
      @decoder.decode(id, section)
    rescue error : QPACK::ConnectionError
      raise ConnectionError.new(error.code, error.message || "", cause: error)
    rescue error : QPACK::StreamCancelledError
      raise QUIC::ConnectionError.new(@session.wait_closed) if closed?
      raise Error.new("The stream was abandoned", cause: error)
    end

    # :nodoc:
    def finish_decode(result : QPACK::Headers | QPACK::BlockedSection, deadline : Time::Instant) : QPACK::Headers
      case result
      in QPACK::Headers        then result
      in QPACK::BlockedSection then result.wait(Math.max(deadline - Time.instant, Time::Span::ZERO))
      end
    rescue error : QPACK::ConnectionError
      raise ConnectionError.new(error.code, error.message || "", cause: error)
    rescue error : QPACK::StreamCancelledError
      raise QUIC::ConnectionError.new(@session.wait_closed) if closed?
      raise Error.new("The stream was abandoned", cause: error)
    ensure
      acknowledge
    end

    private def acknowledge : Nil
      write_critical { @decoder.write_instructions(@decoder_stream) }
    rescue QUIC::ConnectionError | QUIC::EarlyDataRejected
      # Nobody has to know any more. What was received still counts.
    end

    # Tells the peer that headers on the stream *id* may not have been
    # decompressed.
    #
    # :nodoc:
    def cancel_decoding(id : UInt64) : Nil
      cancel_decoding_state(id)
      flush_decoder_instructions
    end

    # :nodoc:
    def cancel_decoding_state(id : UInt64) : Nil
      @decoder.cancel_stream(id)
    end

    # :nodoc:
    def flush_decoder_instructions : Nil
      acknowledge
    end

    private def write_critical(&) : Nil
      yield
    rescue error : IO::TimeoutError | QUIC::StopSending
      code = error.is_a?(QUIC::StopSending) ? ErrorCode::ClosedCriticalStream : ErrorCode::ExcessiveLoad
      close_with(ConnectionError.new(code, "The peer does not read a critical stream", cause: error))
    end

    protected def write_control(type : FrameType, value : UInt64) : Nil
      frame, payload = IO::Memory.new, IO::Memory.new
      Varint.write(payload, value)
      Connection.write_frame(frame, type, payload.to_slice)
      write_critical { @control_mutex.synchronize { @control.write(frame.to_slice) } }
    end

    # Forgets headers for the stream *id* that were compressed but not sent.
    #
    # :nodoc:
    def cancel_encoding(id : UInt64) : Nil
      @encoder.cancel_stream(id, sent: false)
    end

    # :nodoc:
    def frame_handler?(type : UInt64) : Extension::Handler?
      @frame_handlers[type]?
    end

    # What to close the connection with if a frame of an extension is not the first of
    # its stream. Nil for other frames.
    #
    # :nodoc:
    def misplaced_frame_error?(type : UInt64) : ErrorCode | UInt64 | Nil
      @frame_handlers[type]?.try(&.misplaced_frame_error)
    end

    # Gives a stream to an extension.
    protected def take_over(handler : Extension::Handler, type : UInt64, stream : QUIC::Stream) : Nil
      # Extensions need not care about replays of early data.
      @session.wait_established
      handler.accept_stream(type, stream)
    rescue error
      give_up(handler, stream, error)
      stream.close
    end

    # Resets a stream because an extension raised *error*.
    protected def give_up(handler : Extension::Handler, stream : QUIC::Stream, error : Exception) : Nil
      code = ErrorCode::InternalError.value
      case error
      when ConnectionError then return close_with(error)
      when StreamError     then code = error.code
      else
        if ended_with?(stream, error)
          Log.debug(exception: error) { "#{handler.class} gives up on a stream" }
        else
          Log.error(exception: error) { "Unhandled exception in #{handler.class}" }
        end
      end
      stream.reset(code) if stream.writable?
      stream.stop_sending(code) if stream.readable?
    end

    # Whether *error* says no more than that the peer gave up on *stream*, or that the
    # connection is over. An extension can use others, which may fail as well.
    private def ended_with?(stream, error) : Bool
      case error
      when QUIC::StreamReset     then stream.reset_code == error.code
      when QUIC::StopSending     then stream.stop_code == error.code
      when QUIC::ConnectionError then closed?
      else                            false
      end
    end

    # Streams of the peer.

    private abstract def accept_bidirectional(stream : QUIC::Stream) : Nil

    private def accept_unidirectional(stream) : Nil
      allowed = @mutex.synchronize do
        # Streams that were reset make room for others before we are done with them.
        next false if @unidirectional >= Math.max(@config.quic.max_streams_uni, 3)
        @unidirectional += 1
        true
      end
      unless allowed
        stream.stop_sending(ErrorCode::ExcessiveLoad.value)
        return stream.close
      end
      spawn(name: "HTTP3 stream") do
        receive_unidirectional(stream)
      ensure
        @mutex.synchronize { @unidirectional -= 1 }
      end
    end

    private def receive_unidirectional(stream) : Nil
      reader = FrameReader.new(stream)
      return stream.close unless type = stream_type?(reader)
      stream.read_timeout = nil
      handler = @stream_handlers[type]?
      stream.release unless handler.try(&.holds_streams?)
      return take_over(handler, type, stream) if handler
      case kind = StreamType.from_value?(type)
      when Nil       then stream.stop_sending(ErrorCode::StreamCreationError.value)
      when .control? then critical(kind) { claim(kind); control_stream(reader) }
      when .push?    then close_with(push_stream_error)
      else                return critical(kind) { claim(kind); watch(stream, kind) }
      end
      stream.close
    end

    # There can be only one stream of each type.
    private def claim(type : StreamType) : Nil
      return if @mutex.synchronize { @peer_streams.add?(type) }
      raise ConnectionError.new(ErrorCode::StreamCreationError, "Second #{type} stream")
    end

    # Leaves *stream* to `#run`, to save a fiber.
    private def watch(stream, type) : Nil
      @mutex.synchronize { @qpack_streams[stream.id] = type }
      @session.watch(stream)
    end

    # Streams may end before it is clear what they are for.
    private def stream_type?(reader) : UInt64?
      reader.deadline = Time.instant + @config.header_timeout
      type = reader.type?
      reader.deadline = nil
      type
    rescue IO::Error
    end

    # Runs the block, which handles a stream that must not end.
    private def critical(type : StreamType, &) : Nil
      yield
    rescue error : ConnectionError
      close_with(error)
    rescue error : QPACK::ConnectionError
      close_with(ConnectionError.new(error.code, error.message || "", cause: error))
    rescue error : QUIC::StreamReset
      close_with(ConnectionError.new(ErrorCode::ClosedCriticalStream, "The #{type} stream was reset", cause: error))
    rescue QUIC::ConnectionError | QPACK::StreamCancelledError
      # The connection is over.
    end

    private def ended(type : StreamType) : ConnectionError
      ConnectionError.new(ErrorCode::ClosedCriticalStream, "The #{type} stream ended")
    end

    # Handles the instructions that have arrived. Does not wait for more.
    private def receive_instructions(stream, type) : Nil
      buffer = uninitialized UInt8[4096]
      size = stream.read(buffer.to_slice)
      raise ended(type) if size == 0
      instructions = buffer.to_slice[0, size]
      if type.qpack_encoder?
        ready = @decoder.process_encoder_instructions(instructions)
        acknowledge
        # Whoever waited for it may have given up.
        ready.each { |section| section.error.as?(QPACK::DecompressionError).try { |error| raise error } }
      else
        @encoder.process_decoder_instructions(instructions)
      end
    end

    private def control_stream(reader) : Nil
      receive_control(reader)
    ensure
      @control_ended.close
    end

    private def receive_control(reader) : Nil
      type = reader.type? || raise ended(:control)
      raise ConnectionError.new(ErrorCode::MissingSettings, "The control stream begins with frame 0x#{type.to_s(16)}") unless type == FrameType::Settings.value
      reader.length
      apply(Settings.parse(reader.payload(Settings::MAX_SIZE)))
      while type = reader.type?
        length = reader.length
        case kind = FrameType.from_value?(type)
        when Nil
          raise ConnectionError.new(ErrorCode::ExcessiveLoad, "Unknown frame of #{length} bytes") if length > MAX_IGNORED_FRAME
          reader.skip
        when .goaway?                                     then receive_goaway(control_value(reader))
        when .cancel_push?                                then receive_cancel_push(control_value(reader))
        when .max_push_id?                                then receive_max_push_id(control_value(reader))
        when .priority_update?, .priority_update_of_push? then receive_priority_update(kind, reader)
        else                                                   raise unexpected(kind)
        end
      end
      raise ended(:control)
    end

    private def apply(settings) : Nil
      @encoder.apply_settings(settings.qpack_max_table_capacity, settings.qpack_blocked_streams)
      @mutex.synchronize { @peer_settings = settings }
      @peer_settings_known.close
    end

    # The payload of frames that consist of one number.
    private def control_value(reader) : UInt64
      io = IO::Memory.new(reader.payload(8), writable: false)
      value = Varint.read?(io)
      return value if value && io.pos == io.size
      raise ConnectionError.new(ErrorCode::FrameError, "Invalid length of a frame")
    rescue error : IO::EOFError
      raise ConnectionError.new(ErrorCode::FrameError, "Invalid length of a frame", cause: error)
    end

    protected def unexpected(type : FrameType) : ConnectionError
      ConnectionError.new(ErrorCode::FrameUnexpected, "Unexpected #{type} frame")
    end

    private abstract def receive_goaway(id : UInt64) : Nil
    private abstract def receive_cancel_push(id : UInt64) : Nil
    private abstract def receive_max_push_id(id : UInt64) : Nil
    private abstract def receive_priority_update(type : FrameType, reader : FrameReader) : Nil
    private abstract def push_stream_error : ConnectionError

    # Closes the connection as soon as all requests are done, or after *timeout*
    # (nil waits for accepted requests without a shutdown deadline).
    #
    # :nodoc:
    abstract def shutdown(timeout : Time::Span?) : Nil

    # Datagrams.

    # How many datagrams that belong to requests (RFC 9297) were received and dropped:
    # because they were not taken in time, came long before their request, or after its
    # end. See also `Tunnel#dropped_datagrams`.
    def dropped_datagrams : UInt64
      @session.dropped_datagrams + (@datagrams.try(&.dropped) || 0_u64)
    end

    private def route_datagram(data) : Nil
      @datagrams.try(&.route(data))
    rescue error : ConnectionError
      close_with(error)
    end

    # Starts to keep the datagrams for the request *id*. Nil if datagrams are not
    # enabled.
    #
    # :nodoc:
    def open_datagrams(id : UInt64) : DatagramQueue?
      @datagrams.try(&.open(id))
    end

    # :nodoc:
    def redirect_datagrams(queue : DatagramQueue, sink : Bytes ->) : Nil
      @datagrams.try(&.redirect(queue, sink))
    end

    # :nodoc:
    def ignore_datagrams(id : UInt64) : Nil
      @datagrams.try(&.ignore(id))
    end

    # :nodoc:
    def close_datagrams(id : UInt64) : Nil
      @datagrams.try(&.close(id))
    end
  end
end

require "./connection/*"
