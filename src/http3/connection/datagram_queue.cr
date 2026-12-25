module HTTP3
  # :nodoc:
  #
  # The datagrams that arrived for a request. If there are too many, the oldest are
  # dropped.
  class DatagramQueue
    @channel : Channel(Bytes)
    @dropped = Atomic(UInt64).new(0)
    @sink : (Bytes ->)?

    def initialize(capacity : Int32)
      @channel = Channel(Bytes).new(capacity)
    end

    # How many were dropped.
    def dropped : UInt64
      @dropped.get
    end

    # Adds *data*, and returns whether another had to be dropped for it. Not to be
    # called by several fibers at a time.
    def push(data : Bytes) : Bool
      if sink = @sink
        sink.call(data)
        return false
      end
      full = false
      loop do
        select
        when @channel.send(data)
          return full
        else
        end
        select
        when @channel.receive?
          @dropped.add(1)
          full = true
        else
        end
      end
    end

    # Passes all datagrams to *sink*, including those that wait. Not to be called
    # together with `#push`.
    def redirect(sink : Bytes ->) : Nil
      loop do
        select
        when data = @channel.receive?
          break unless data
          sink.call(data)
        else
          break
        end
      end
      @sink = sink
    end

    # Waits for the oldest. Nil after `#close`. Raises `IO::TimeoutError` after
    # *timeout*.
    def shift?(timeout : Time::Span?) : Bytes?
      return @channel.receive? unless timeout
      select
      when data = @channel.receive?
        data
      when timeout(timeout)
        raise IO::TimeoutError.new("No datagram arrived")
      end
    end

    def close : Nil
      @channel.close
    end

    def closed? : Bool
      @channel.closed?
    end
  end
end
