require "./priority"

module HTTP3
  # Priority-based HTTP/3 stream scheduler (RFC 9218).
  #
  # Orders streams across 8 urgency levels (`0` = highest priority, `7` = lowest
  # priority), using FIFO within each urgency level or round-robin interleaving
  # for incremental streams via `#dequeue_with_interleaving`.
  #
  # ```
  # scheduler = HTTP3::Scheduler.new
  # scheduler.enqueue(stream)
  # next_stream = scheduler.dequeue
  # ```
  class Scheduler
    # :nodoc:
    # Structured logger for stream scheduling diagnostics.
    #
    # ```
    # HTTP3::Scheduler::Log.debug { "Scheduling streams" }
    # ```
    Log = ::Log.for(self)

    # Streams waiting to be processed, grouped by urgency
    @queues : Hash(UInt8, Array(Stream))

    # Track stream creation order for FIFO within same priority
    @stream_order : Hash(UInt64, Time::Instant)

    # Creates an empty `Scheduler` with queues initialized for urgency levels `0..7`.
    #
    # ```
    # scheduler = HTTP3::Scheduler.new
    # scheduler.empty? # => true
    # ```
    def initialize
      @queues = Hash(UInt8, Array(Stream)).new
      @stream_order = Hash(UInt64, Time::Instant).new

      # Initialize queues for each urgency level (0-7)
      8.times do |urgency|
        @queues[urgency.to_u8] = [] of Stream
      end
    end

    # Adds `stream` to the queue matching `stream.priority.urgency`.
    #
    # ```
    # scheduler.enqueue(stream)
    # scheduler.size # => 1
    # ```
    def enqueue(stream : Stream)
      urgency = stream.priority.urgency
      @queues[urgency] << stream
      @stream_order[stream.quic_stream.id] = Time.instant

      Log.debug { "Enqueued stream #{stream.quic_stream.id} with urgency #{urgency}" }
    end

    # Removes and returns the highest-priority stream in FIFO order, or `nil`
    # if the scheduler is empty.
    #
    # ```
    # if stream = scheduler.dequeue
    #   # write next chunk for stream
    # end
    # ```
    def dequeue : Stream?
      # Check queues in priority order (0 = highest priority)
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        queue = @queues[urgency_u8]

        next if queue.empty?

        # For incremental streams, may want to interleave
        # For now, simple FIFO within same priority
        stream = queue.shift
        @stream_order.delete(stream.quic_stream.id)

        Log.debug { "Dequeued stream #{stream.quic_stream.id} with urgency #{urgency}" }
        return stream
      end

      nil
    end

    # Returns the highest-priority stream without removing it, or `nil` if empty.
    #
    # ```
    # next_up = scheduler.peek
    # ```
    def peek : Stream?
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        queue = @queues[urgency_u8]
        return queue.first? unless queue.empty?
      end
      nil
    end

    # Removes `stream` from the scheduler (e.g., when cancelled or closed).
    #
    # ```
    # scheduler.remove(stream)
    # ```
    def remove(stream : Stream)
      urgency = stream.priority.urgency
      @queues[urgency].delete(stream)
      @stream_order.delete(stream.quic_stream.id)

      Log.debug { "Removed stream #{stream.quic_stream.id} from scheduler" }
    end

    # Updates `stream.priority` to `new_priority` and moves it to the
    # corresponding urgency queue.
    #
    # ```
    # scheduler.update_priority(stream, HTTP3::Priority.new(0_u8, true))
    # ```
    def update_priority(stream : Stream, new_priority : Priority)
      # Remove from old queue
      old_urgency = stream.priority.urgency
      @queues[old_urgency].delete(stream)

      # Update priority
      stream.priority = new_priority

      # Add to new queue
      new_urgency = new_priority.urgency
      @queues[new_urgency] << stream

      Log.debug { "Updated stream #{stream.quic_stream.id} priority from urgency #{old_urgency} to #{new_urgency}" }
    end

    # Returns the total number of streams currently queued across all urgency levels.
    #
    # ```
    # scheduler.size # => 0
    # ```
    def size : Int32
      @queues.values.sum(&.size)
    end

    # Returns `true` if no streams are currently queued.
    #
    # ```
    # scheduler.empty? # => true
    # ```
    def empty? : Bool
      @queues.values.all?(&.empty?)
    end

    # Returns a shallow copy of the queued streams at `urgency` (`0..7`).
    #
    # ```
    # urgent = scheduler.streams_at_urgency(0_u8)
    # ```
    def streams_at_urgency(urgency : UInt8) : Array(Stream)
      @queues[urgency].dup
    end

    # Returns all queued streams ordered from highest priority (`0`) to lowest (`7`).
    #
    # ```
    # ordered = scheduler.all_streams
    # ```
    def all_streams : Array(Stream)
      streams = [] of Stream
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        streams.concat(@queues[urgency_u8])
      end
      streams
    end

    # Removes all queued streams from the scheduler.
    #
    # ```
    # scheduler.clear
    # scheduler.empty? # => true
    # ```
    def clear
      @queues.each_value(&.clear)
      @stream_order.clear
    end

    # Removes and returns the next stream, preferring round-robin interleaving
    # among incremental streams when multiple incremental streams share the
    # highest active urgency level.
    #
    # Callers should re-enqueue the returned stream if it still has more data
    # to send.
    #
    # ```
    # if stream = scheduler.dequeue_with_interleaving
    #   # send one chunk, then re-enqueue if unfinished
    # end
    # ```
    def dequeue_with_interleaving : Stream?
      # Find the highest priority level with streams
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        queue = @queues[urgency_u8]

        next if queue.empty?

        # Check if we have incremental streams at this level
        incremental_streams = queue.select(&.priority.incremental)

        if incremental_streams.size > 1
          # Round-robin among incremental streams
          stream = incremental_streams.first
          queue.delete(stream)
          @stream_order.delete(stream.quic_stream.id)

          # Re-queue at the end if it's still active
          # (caller should re-enqueue if more data to send)

          Log.debug { "Dequeued incremental stream #{stream.quic_stream.id} with urgency #{urgency}" }
          return stream
        else
          # Simple FIFO
          stream = queue.shift
          @stream_order.delete(stream.quic_stream.id)

          Log.debug { "Dequeued stream #{stream.quic_stream.id} with urgency #{urgency}" }
          return stream
        end
      end

      nil
    end
  end
end
