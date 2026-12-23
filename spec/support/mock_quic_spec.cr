require "../spec_helper"

describe MockQUIC::Session do
  describe "#open_stream" do
    it "creates bidirectional streams with correct IDs for client" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      stream1 = session.open_stream(:bidirectional)
      stream1.id.should eq(0)

      stream2 = session.open_stream(:bidirectional)
      stream2.id.should eq(4)

      stream3 = session.open_stream(:bidirectional)
      stream3.id.should eq(8)
    end

    it "creates bidirectional streams with correct IDs for server" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)
      session.start

      stream1 = session.open_stream(:bidirectional)
      stream1.id.should eq(1)

      stream2 = session.open_stream(:bidirectional)
      stream2.id.should eq(5)
    end

    it "creates unidirectional streams with correct IDs" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Client)
      session.start

      stream1 = session.open_stream(:unidirectional)
      stream1.id.should eq(2)

      stream2 = session.open_stream(:unidirectional)
      stream2.id.should eq(6)
    end

    it "stores streams in session" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      session.stream?(stream.id).should eq(stream)
      session.streams.size.should eq(1)
    end

    it "calls on_stream_open callback" do
      session = MockQUIC::Session.new
      opened_stream_id = nil

      session.on_stream_open = ->(stream_id : UInt64) {
        opened_stream_id = stream_id
      }

      stream = session.open_stream(:bidirectional)
      opened_stream_id.should eq(stream.id)
    end
  end

  describe "#receive_stream" do
    it "simulates receiving a stream from peer" do
      session = MockQUIC::Session.new(role: MockQUIC::Session::Role::Server)

      # Client opens stream with ID 0 (client-initiated bidi)
      stream = session.receive_stream(0_u64, MockQUIC::Stream::Kind::Bidirectional)

      stream.id.should eq(0)
      session.stream?(0).should eq(stream)
    end
  end

  describe "#start" do
    it "calls handshake completion callback" do
      session = MockQUIC::Session.new
      handshake_completed = false

      session.on_handshake_completed = -> { handshake_completed = true }
      session.start

      handshake_completed.should be_true
      session.started?.should be_true
    end
  end
end

describe MockQUIC::Stream do
  describe "writing" do
    it "buffers written data" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      data = Bytes[1, 2, 3, 4, 5]
      stream.write(data)

      stream.written_data.should eq(data)
    end

    it "accumulates multiple writes" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.write(Bytes[1, 2, 3])
      stream.write(Bytes[4, 5, 6])

      stream.written_data.should eq(Bytes[1, 2, 3, 4, 5, 6])
    end

    it "marks stream as finished when finish is called" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.finished_writing?.should be_false
      stream.finish
      stream.finished_writing?.should be_true
    end

    it "marks stream as finished when writing with fin=true" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.write(Bytes[1, 2, 3], fin: true)
      stream.finished_writing?.should be_true
    end

    it "raises error when writing to finished stream" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.finish

      expect_raises(Exception, "Stream write finished") do
        stream.write(Bytes[1, 2, 3])
      end
    end
  end

  describe "reading" do
    it "reads injected data" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.inject_data(Bytes[1, 2, 3, 4, 5])

      buffer = Bytes.new(10)
      bytes_read = stream.read(buffer)

      bytes_read.should eq(5)
      buffer[0, 5].should eq(Bytes[1, 2, 3, 4, 5])
    end

    it "tracks available data to read" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.inject_data(Bytes[1, 2, 3, 4, 5])
      stream.available_to_read.should eq(5)

      buffer = Bytes.new(3)
      stream.read(buffer)
      stream.available_to_read.should eq(2)
    end

    it "handles multiple injections" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.inject_data(Bytes[1, 2, 3])
      stream.inject_data(Bytes[4, 5, 6])

      buffer = Bytes.new(10)
      bytes_read = stream.read(buffer)

      bytes_read.should eq(6)
      buffer[0, 6].should eq(Bytes[1, 2, 3, 4, 5, 6])
    end

    it "detects when finished reading" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      stream.inject_data(Bytes[1, 2, 3], fin: true)

      stream.finished_reading?.should be_false

      buffer = Bytes.new(10)
      stream.read(buffer)

      stream.finished_reading?.should be_true
    end
  end

  describe "bidirectional communication" do
    it "supports both reading and writing" do
      session = MockQUIC::Session.new
      stream = session.open_stream(:bidirectional)

      # Write data
      stream.write(Bytes[10, 20, 30])

      # Inject received data
      stream.inject_data(Bytes[40, 50, 60])

      # Verify written data
      stream.written_data.should eq(Bytes[10, 20, 30])

      # Read received data
      buffer = Bytes.new(10)
      bytes_read = stream.read(buffer)
      bytes_read.should eq(3)
      buffer[0, 3].should eq(Bytes[40, 50, 60])
    end
  end
end
