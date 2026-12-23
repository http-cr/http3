require "../spec_helper"

describe HTTP3::Datagram do
  describe ".new" do
    it "creates a datagram with quarter stream ID and payload" do
      payload = Bytes[1, 2, 3, 4]
      datagram = HTTP3::Datagram.new(10_u64, payload)

      datagram.quarter_stream_id.should eq(10)
      datagram.payload.should eq(payload)
    end
  end

  describe ".for_stream" do
    it "creates a datagram from a stream ID" do
      payload = Bytes[5, 6, 7, 8]
      datagram = HTTP3::Datagram.for_stream(40_u64, payload)

      # stream_id / 4 = 40 / 4 = 10
      datagram.quarter_stream_id.should eq(10)
      datagram.payload.should eq(payload)
    end

    it "handles stream IDs that are not multiples of 4" do
      payload = Bytes[9, 10]
      datagram = HTTP3::Datagram.for_stream(42_u64, payload)

      # 42 / 4 = 10 (integer division)
      datagram.quarter_stream_id.should eq(10)
      datagram.payload.should eq(payload)
    end
  end

  describe "#stream_id" do
    it "returns the full stream ID from quarter stream ID" do
      datagram = HTTP3::Datagram.new(10_u64, Bytes[1, 2])
      datagram.stream_id.should eq(40)
    end
  end

  describe "#encode" do
    it "encodes quarter stream ID and payload" do
      payload = Bytes[1, 2, 3, 4]
      datagram = HTTP3::Datagram.new(10_u64, payload)

      encoded = datagram.encode

      # Decode to verify
      io = IO::Memory.new(encoded, writable: false)
      quarter_stream_id = HTTP3::VarInt.decode(io)
      quarter_stream_id.should eq(10)

      # Remaining bytes should be payload
      remaining = Bytes.new(4)
      io.read_fully(remaining)
      remaining.should eq(payload)
    end

    it "encodes empty payload" do
      datagram = HTTP3::Datagram.new(5_u64, Bytes.empty)

      encoded = datagram.encode

      # Should only contain the quarter stream ID
      io = IO::Memory.new(encoded, writable: false)
      quarter_stream_id = HTTP3::VarInt.decode(io)
      quarter_stream_id.should eq(5)
      io.pos.should eq(encoded.size)
    end
  end

  describe ".decode" do
    it "decodes quarter stream ID and payload" do
      # Encode
      io = IO::Memory.new
      HTTP3::VarInt.encode(io, 10_u64)
      io.write(Bytes[1, 2, 3, 4])
      encoded = io.to_slice

      # Decode
      datagram = HTTP3::Datagram.decode(encoded)
      datagram.quarter_stream_id.should eq(10)
      datagram.payload.should eq(Bytes[1, 2, 3, 4])
    end

    it "decodes empty payload" do
      # Encode just quarter stream ID
      io = IO::Memory.new
      HTTP3::VarInt.encode(io, 5_u64)
      encoded = io.to_slice

      # Decode
      datagram = HTTP3::Datagram.decode(encoded)
      datagram.quarter_stream_id.should eq(5)
      datagram.payload.size.should eq(0)
    end
  end

  describe "round-trip encoding/decoding" do
    it "preserves data through encode/decode cycle" do
      original_payload = Bytes[10, 20, 30, 40, 50]
      original_datagram = HTTP3::Datagram.new(100_u64, original_payload)

      encoded = original_datagram.encode
      decoded = HTTP3::Datagram.decode(encoded)

      decoded.quarter_stream_id.should eq(100)
      decoded.payload.should eq(original_payload)
    end
  end
end
