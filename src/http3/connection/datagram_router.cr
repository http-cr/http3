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
    @queues = {} of UInt64 => Channel(Bytes)
    @early = Deque({UInt64, Bytes}).new
    # The first stream that was not opened yet.
    @next_id = 0_u64
    @closed = false

    # If *early*, datagrams for requests to come are kept.
    def initialize(@capacity : Int32, *, early : Bool)
      @early_allowed = early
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
        elsif @early_allowed && id >= @next_id
          @early.shift if @early.size >= MAX_EARLY
          @early.push({id, payload})
        end
      end
    end

    # Starts to keep the datagrams for the stream *id*. The channel is closed by
    # `#close`.
    def open(id : UInt64) : Channel(Bytes)
      @mutex.synchronize do
        queue = Channel(Bytes).new(@capacity)
        if @closed
          queue.close
          return queue
        end
        @next_id = Math.max(@next_id, id + 4)
        @queues[id] = queue
        @early.reject! do |early_id, payload|
          push(queue, payload) if early_id == id
          early_id == id
        end
        queue
      end
    end

    # What `#open` returned for the stream *id*.
    def [](id : UInt64) : Channel(Bytes)
      @mutex.synchronize { @queues[id] }
    end

    # Drops the oldest if there are too many. Only called with the lock held, so
    # nobody else adds anything.
    private def push(queue, payload) : Nil
      loop do
        select
        when queue.send(payload)
          return
        else
        end
        select
        when queue.receive?
        else
        end
      end
    end

    # Forgets datagrams for the stream *id*, now and later.
    def close(id : UInt64) : Nil
      @mutex.synchronize { @queues.delete(id) }.try(&.close)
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
