module HTTP3
  # :nodoc:
  #
  # Distributes datagrams among the requests that they belong to (RFC 9297 section
  # 2).
  class DatagramRouter
    # How many datagrams to keep for requests that have not arrived.
    MAX_EARLY = 64

    private MAX_QUARTER_ID = (1_u64 << 60) - 1

    @mutex = Sync::Mutex.new
    @queues = {} of UInt64 => DatagramQueue
    @early = Deque({UInt64, Bytes}).new
    @streams = StreamLog.new
    @dropped = 0_u64
    @closed = false

    # If *early*, datagrams for requests to come are kept.
    def initialize(@capacity : Int32, *, early : Bool)
      @early_allowed = early
    end

    # How many datagrams were dropped, for whatever reason.
    def dropped : UInt64
      @mutex.synchronize { @dropped }
    end

    # Raises `ConnectionError` if *data* does not say which request it is for.
    def route(data : Bytes) : Nil
      io = IO::Memory.new(data, writable: false)
      quarter = begin
        Varint.read(io)
      rescue error : IO::EOFError
        raise ConnectionError.new(ErrorCode::DatagramError, "Datagram without stream", cause: error)
      end
      raise ConnectionError.new(ErrorCode::DatagramError, "Datagram for an impossible stream") if quarter > MAX_QUARTER_ID
      id = quarter * 4
      payload = data[io.pos..]
      @mutex.synchronize do
        if queue = @queues[id]?
          push(queue, payload)
        elsif @early_allowed && @streams.expected?(id)
          drop_early if @early.size >= MAX_EARLY
          @early.push({id, payload})
        else
          @dropped += 1
        end
      end
    end

    private def push(queue, payload) : Nil
      @dropped += 1 if queue.push(payload)
    end

    private def drop_early : Nil
      @early.shift
      @dropped += 1
    end

    # Starts to keep the datagrams for the stream *id*. The queue is closed by
    # `#close`.
    def open(id : UInt64) : DatagramQueue
      @mutex.synchronize do
        queue = DatagramQueue.new(@capacity)
        if @closed
          queue.close
          return queue
        end
        @streams.add(id) if @early_allowed
        @queues[id] = queue
        if @early_allowed
          @early.reject! do |early_id, payload|
            push(queue, payload) if early_id == id
            early_id == id
          end
        end
        queue
      end
    end

    # Passes the datagrams of *queue*, which is from `#open`, to *sink* instead. It is
    # called with a lock held.
    def redirect(queue : DatagramQueue, sink : Bytes ->) : Nil
      @mutex.synchronize { queue.redirect(sink) }
    end

    # What `#open` returned for the stream *id*.
    def [](id : UInt64) : DatagramQueue
      @mutex.synchronize { @queues[id] }
    end

    # Records that stream *id* will never accept datagrams, dropping any early ones
    # without allocating a queue.
    def ignore(id : UInt64) : Nil
      return unless @early_allowed
      @mutex.synchronize { forget_stream(id) }
    end

    # Forgets datagrams for the stream *id*, now and later.
    def close(id : UInt64) : Nil
      queue = @mutex.synchronize do
        forget_stream(id) if @early_allowed
        @queues.delete(id)
      end
      queue.try(&.close)
    end

    private def forget_stream(id : UInt64) : Nil
      @streams.add(id)
      @early.reject! do |early_id, _|
        if early_id == id
          @dropped += 1
          true
        else
          false
        end
      end
    end

    # Forgets all.
    def close : Nil
      @mutex.synchronize do
        @closed = true
        @queues.each_value(&.close)
        @queues.clear
        @early.clear
      end
    end
  end
end
