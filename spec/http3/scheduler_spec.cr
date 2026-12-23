require "../spec_helper"
require "../support/mock_quic"

describe HTTP3::Scheduler do
  it "enqueues and dequeues streams" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    # Create a stream
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    # Enqueue
    scheduler.enqueue(stream)
    scheduler.size.should eq(1)

    # Dequeue
    dequeued = scheduler.dequeue
    dequeued.should eq(stream)
    scheduler.size.should eq(0)
  end

  it "prioritizes streams by urgency" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    # Create streams with different priorities
    stream_low = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream_low.priority = HTTP3::Priority.new(urgency: 7_u8) # Low priority

    stream_high = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream_high.priority = HTTP3::Priority.new(urgency: 0_u8) # High priority

    stream_medium = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream_medium.priority = HTTP3::Priority.new(urgency: 3_u8) # Medium priority

    # Enqueue in non-priority order
    scheduler.enqueue(stream_low)
    scheduler.enqueue(stream_high)
    scheduler.enqueue(stream_medium)

    # Dequeue should return in priority order (high, medium, low)
    scheduler.dequeue.should eq(stream_high)
    scheduler.dequeue.should eq(stream_medium)
    scheduler.dequeue.should eq(stream_low)
  end

  it "handles FIFO within same priority" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    # Create multiple streams with same priority
    stream1 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream2 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream3 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))

    # All have default priority (urgency 3)
    scheduler.enqueue(stream1)
    scheduler.enqueue(stream2)
    scheduler.enqueue(stream3)

    # Should dequeue in FIFO order
    scheduler.dequeue.should eq(stream1)
    scheduler.dequeue.should eq(stream2)
    scheduler.dequeue.should eq(stream3)
  end

  it "updates stream priority" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    stream1 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream1.priority = HTTP3::Priority.new(urgency: 5_u8)

    stream2 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream2.priority = HTTP3::Priority.new(urgency: 3_u8)

    scheduler.enqueue(stream1)
    scheduler.enqueue(stream2)

    # Update stream1 to higher priority
    new_priority = HTTP3::Priority.new(urgency: 1_u8)
    scheduler.update_priority(stream1, new_priority)

    # stream1 should now be dequeued first
    scheduler.dequeue.should eq(stream1)
    stream1.priority.urgency.should eq(1_u8)
  end

  it "removes streams" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    stream = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))

    scheduler.enqueue(stream)
    scheduler.size.should eq(1)

    scheduler.remove(stream)
    scheduler.size.should eq(0)

    scheduler.dequeue.should be_nil
  end

  it "peeks without removing" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    stream = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))

    scheduler.enqueue(stream)

    # Peek should return the stream without removing it
    scheduler.peek.should eq(stream)
    scheduler.size.should eq(1)

    # Dequeue should still return the same stream
    scheduler.dequeue.should eq(stream)
    scheduler.size.should eq(0)
  end

  it "returns nil when empty" do
    scheduler = HTTP3::Scheduler.new

    scheduler.dequeue.should be_nil
    scheduler.peek.should be_nil
    scheduler.empty?.should be_true
  end

  it "clears all streams" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    3.times do
      stream = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
      scheduler.enqueue(stream)
    end

    scheduler.size.should eq(3)

    scheduler.clear
    scheduler.size.should eq(0)
    scheduler.empty?.should be_true
  end

  it "gets streams at specific urgency level" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    stream_urgent = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream_urgent.priority = HTTP3::Priority.new(urgency: 0_u8)

    stream_normal = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream_normal.priority = HTTP3::Priority.new(urgency: 3_u8)

    scheduler.enqueue(stream_urgent)
    scheduler.enqueue(stream_normal)

    urgent_streams = scheduler.streams_at_urgency(0_u8)
    urgent_streams.size.should eq(1)
    urgent_streams.first.should eq(stream_urgent)

    normal_streams = scheduler.streams_at_urgency(3_u8)
    normal_streams.size.should eq(1)
    normal_streams.first.should eq(stream_normal)
  end

  it "handles incremental streams with interleaving" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    scheduler = HTTP3::Scheduler.new

    stream1 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream1.priority = HTTP3::Priority.new(urgency: 3_u8, incremental: true)

    stream2 = HTTP3::Stream.new(connection, mock_quic.open_stream(:bidirectional))
    stream2.priority = HTTP3::Priority.new(urgency: 3_u8, incremental: true)

    scheduler.enqueue(stream1)
    scheduler.enqueue(stream2)

    # Dequeue with interleaving should return first incremental stream
    dequeued = scheduler.dequeue_with_interleaving
    dequeued.should eq(stream1)
  end
end
