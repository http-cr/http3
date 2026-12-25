module HTTP3
  # :nodoc:
  #
  # Knows which of the peer's bidirectional streams have arrived. If packets are lost,
  # a stream can arrive after others that were opened later.
  class StreamLog
    # The first stream that was not opened yet, as far as is known.
    getter next_id = 0_u64

    # Streams before it that have not arrived. There are not more than the peer may
    # have open.
    @missing = Set(UInt64).new

    # Remembers that the stream *id* has arrived.
    def add(id : UInt64) : Nil
      if id >= @next_id
        @next_id.step(to: id, by: 4, exclusive: true) { |missing| @missing << missing }
        @next_id = id + 4
      else
        @missing.delete(id)
      end
    end

    # Whether the stream *id* has yet to arrive.
    def expected?(id : UInt64) : Bool
      id >= @next_id || @missing.includes?(id)
    end

    # Whether all streams that the peer has opened have arrived, as far as is known.
    def complete? : Bool
      @missing.empty?
    end
  end
end
