require "../spec_helper"

describe HTTP3::VarInt do
  describe ".encode" do
    it "encodes 1-byte values (0-63)" do
      HTTP3::VarInt.encode(0_u64).should eq(Bytes[0x00])
      HTTP3::VarInt.encode(1_u64).should eq(Bytes[0x01])
      HTTP3::VarInt.encode(37_u64).should eq(Bytes[0x25])
      HTTP3::VarInt.encode(63_u64).should eq(Bytes[0x3F])
    end

    it "encodes 2-byte values (64-16383)" do
      HTTP3::VarInt.encode(64_u64).should eq(Bytes[0x40, 0x40])
      HTTP3::VarInt.encode(151_u64).should eq(Bytes[0x40, 0x97])
      HTTP3::VarInt.encode(16_383_u64).should eq(Bytes[0x7F, 0xFF])
    end

    it "encodes 4-byte values (16384-1073741823)" do
      HTTP3::VarInt.encode(16_384_u64).should eq(Bytes[0x80, 0x00, 0x40, 0x00])
      HTTP3::VarInt.encode(1_073_741_823_u64).should eq(Bytes[0xBF, 0xFF, 0xFF, 0xFF])
    end

    it "encodes 8-byte values (1073741824-4611686018427387903)" do
      HTTP3::VarInt.encode(1_073_741_824_u64).should eq(
        Bytes[0xC0, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00]
      )
      HTTP3::VarInt.encode(4_611_686_018_427_387_903_u64).should eq(
        Bytes[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
      )
    end

    it "encodes to IO" do
      io = IO::Memory.new
      HTTP3::VarInt.encode(io, 151_u64)
      io.to_slice.should eq(Bytes[0x40, 0x97])
    end

    it "raises on values exceeding maximum" do
      expect_raises(ArgumentError, /exceeds maximum/) do
        HTTP3::VarInt.encode(HTTP3::VarInt::MAX_VALUE + 1)
      end
    end
  end

  describe ".decode" do
    it "decodes 1-byte values" do
      HTTP3::VarInt.decode(Bytes[0x00]).should eq(0)
      HTTP3::VarInt.decode(Bytes[0x01]).should eq(1)
      HTTP3::VarInt.decode(Bytes[0x25]).should eq(37)
      HTTP3::VarInt.decode(Bytes[0x3F]).should eq(63)
    end

    it "decodes 2-byte values" do
      HTTP3::VarInt.decode(Bytes[0x40, 0x40]).should eq(64)
      HTTP3::VarInt.decode(Bytes[0x40, 0x97]).should eq(151)
      HTTP3::VarInt.decode(Bytes[0x7F, 0xFF]).should eq(16_383)
    end

    it "decodes 4-byte values" do
      HTTP3::VarInt.decode(Bytes[0x80, 0x00, 0x40, 0x00]).should eq(16_384)
      HTTP3::VarInt.decode(Bytes[0xBF, 0xFF, 0xFF, 0xFF]).should eq(1_073_741_823)
    end

    it "decodes 8-byte values" do
      HTTP3::VarInt.decode(
        Bytes[0xC0, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00]
      ).should eq(1_073_741_824)

      HTTP3::VarInt.decode(
        Bytes[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
      ).should eq(4_611_686_018_427_387_903)
    end

    it "decodes from IO" do
      io = IO::Memory.new(Bytes[0x40, 0x97])
      HTTP3::VarInt.decode(io).should eq(151)
    end

    it "raises on unexpected end of stream" do
      expect_raises(IO::EOFError) do
        HTTP3::VarInt.decode(Bytes[0x40]) # 2-byte varint with only 1 byte
      end

      expect_raises(IO::EOFError) do
        HTTP3::VarInt.decode(Bytes[0x80, 0x00]) # 4-byte varint with only 2 bytes
      end

      expect_raises(IO::EOFError) do
        HTTP3::VarInt.decode(Bytes[0xC0, 0x00, 0x00, 0x00]) # 8-byte varint with only 4 bytes
      end
    end

    it "raises on empty stream" do
      expect_raises(IO::EOFError) do
        HTTP3::VarInt.decode(Bytes.empty)
      end
    end
  end

  describe "round-trip encoding" do
    it "correctly encodes and decodes boundary values" do
      # Boundary values for each encoding size
      [
        0_u64,
        63_u64,                        # Max 1-byte
        64_u64,                        # Min 2-byte
        16_383_u64,                    # Max 2-byte
        16_384_u64,                    # Min 4-byte
        1_073_741_823_u64,             # Max 4-byte
        1_073_741_824_u64,             # Min 8-byte
        4_611_686_018_427_387_903_u64, # Max value
      ].each do |value|
        encoded = HTTP3::VarInt.encode(value)
        decoded = HTTP3::VarInt.decode(encoded)
        decoded.should eq(value), "Failed round-trip for value #{value}"
      end
    end

    it "correctly encodes and decodes random values" do
      [
        42_u64,
        1_000_u64,
        100_000_u64,
        10_000_000_u64,
        1_000_000_000_u64,
      ].each do |value|
        encoded = HTTP3::VarInt.encode(value)
        decoded = HTTP3::VarInt.decode(encoded)
        decoded.should eq(value)
      end
    end
  end

  describe ".size" do
    it "returns correct size for 1-byte values" do
      HTTP3::VarInt.size(0_u64).should eq(1)
      HTTP3::VarInt.size(63_u64).should eq(1)
    end

    it "returns correct size for 2-byte values" do
      HTTP3::VarInt.size(64_u64).should eq(2)
      HTTP3::VarInt.size(16_383_u64).should eq(2)
    end

    it "returns correct size for 4-byte values" do
      HTTP3::VarInt.size(16_384_u64).should eq(4)
      HTTP3::VarInt.size(1_073_741_823_u64).should eq(4)
    end

    it "returns correct size for 8-byte values" do
      HTTP3::VarInt.size(1_073_741_824_u64).should eq(8)
      HTTP3::VarInt.size(4_611_686_018_427_387_903_u64).should eq(8)
    end

    it "raises on values exceeding maximum" do
      expect_raises(ArgumentError, /exceeds maximum/) do
        HTTP3::VarInt.size(HTTP3::VarInt::MAX_VALUE + 1)
      end
    end
  end

  describe ".peek_size" do
    it "returns size without consuming from IO" do
      io = IO::Memory.new(Bytes[0x40, 0x97, 0xFF])

      HTTP3::VarInt.peek_size(io).should eq(2)
      io.pos.should eq(0) # Position unchanged

      # Now actually decode
      HTTP3::VarInt.decode(io).should eq(151)
      io.pos.should eq(2)
    end

    it "correctly identifies all sizes" do
      {
        Bytes[0x00]                                           => 1,
        Bytes[0x40, 0x00]                                     => 2,
        Bytes[0x80, 0x00, 0x00, 0x00]                         => 4,
        Bytes[0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00] => 8,
      }.each do |bytes, expected_size|
        io = IO::Memory.new(bytes)
        HTTP3::VarInt.peek_size(io).should eq(expected_size)
      end
    end
  end
end
