require "./priority"

module HTTP3
  # Stream Scheduler
  #
  # Schedules streams based on priority (RFC 9218).
  # Lower urgency values = higher priority (0 is highest, 7 is lowest).
  # Incremental streams may be interleaved with other streams.
  class Scheduler
    Log = ::Log.for(self)

    # Streams waiting to be processed, grouped by urgency
    @queues : Hash(UInt8, Array(Stream))

    # Track stream creation order for FIFO within same priority
    @stream_order : Hash(UInt64, Time::Instant)

    def initialize
      @queues = Hash(UInt8, Array(Stream)).new
      @stream_order = Hash(UInt64, Time::Instant).new

      # Initialize queues for each urgency level (0-7)
      8.times do |urgency|
        @queues[urgency.to_u8] = [] of Stream
      end
    end

    # Add a stream to the scheduler
    def enqueue(stream : Stream)
      urgency = stream.priority.urgency
      @queues[urgency] << stream
      @stream_order[stream.quic_stream.id] = Time.instant

      Log.debug { "Enqueued stream #{stream.quic_stream.id} with urgency #{urgency}" }
    end

    # Get the next stream to process based on priority
    # Returns nil if no streams are available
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

    # Peek at the next stream without removing it
    def peek : Stream?
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        queue = @queues[urgency_u8]
        return queue.first? unless queue.empty?
      end
      nil
    end

    # Remove a stream from the scheduler (e.g., when it's cancelled)
    def remove(stream : Stream)
      urgency = stream.priority.urgency
      @queues[urgency].delete(stream)
      @stream_order.delete(stream.quic_stream.id)

      Log.debug { "Removed stream #{stream.quic_stream.id} from scheduler" }
    end

    # Update a stream's priority and re-queue it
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

    # Get the number of streams in the scheduler
    def size : Int32
      @queues.values.sum(&.size)
    end

    # Check if the scheduler is empty
    def empty? : Bool
      @queues.values.all?(&.empty?)
    end

    # Get streams at a specific urgency level
    def streams_at_urgency(urgency : UInt8) : Array(Stream)
      @queues[urgency].dup
    end

    # Get all streams sorted by priority (highest first)
    def all_streams : Array(Stream)
      streams = [] of Stream
      8.times do |urgency|
        urgency_u8 = urgency.to_u8
        streams.concat(@queues[urgency_u8])
      end
      streams
    end

    # Clear all streams from the scheduler
    def clear
      @queues.each_value(&.clear)
      @stream_order.clear
    end

    # Round-robin scheduling for incremental streams
    # This allows interleaving of incremental streams at the same priority level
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
