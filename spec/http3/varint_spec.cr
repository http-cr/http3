require "../spec_helper"

describe HTTP3::Varint do
  # RFC 9000 appendix A.1, and the limits of each size.
  {
    "00"               => 0_u64,
    "25"               => 37_u64,
    "3f"               => 63_u64,
    "4040"             => 64_u64,
    "7bbd"             => 15_293_u64,
    "7fff"             => 16_383_u64,
    "80004000"         => 16_384_u64,
    "9d7f3e7d"         => 494_878_333_u64,
    "bfffffff"         => 1_073_741_823_u64,
    "c000000040000000" => 1_073_741_824_u64,
    "c2197c5eff14e88c" => 151_288_809_941_952_652_u64,
    "ffffffffffffffff" => HTTP3::Varint::MAX,
  }.each do |hex, value|
    it "reads and writes #{value}" do
      io = IO::Memory.new
      HTTP3::Varint.write(io, value)
      io.to_slice.hexstring.should eq hex
      HTTP3::Varint.size(value).should eq hex.size // 2
      io.rewind
      HTTP3::Varint.read(io).should eq value
      HTTP3::Varint.read?(io).should be_nil
    end
  end

  it "reads numbers that are longer than necessary, and nothing after them" do
    io = IO::Memory.new(Bytes[0x40, 0x25, 0x01])
    HTTP3::Varint.read(io).should eq 37
    io.pos.should eq 2
  end

  it "raises if the number is cut off" do
    expect_raises(IO::EOFError) { HTTP3::Varint.read?(IO::Memory.new(Bytes[0x80, 0, 0])) }
    expect_raises(IO::EOFError) { HTTP3::Varint.read(IO::Memory.new) }
  end

  it "raises if the number is out of range" do
    expect_raises(ArgumentError) { HTTP3::Varint.write(IO::Memory.new, -1) }
    expect_raises(ArgumentError) { HTTP3::Varint.write(IO::Memory.new, HTTP3::Varint::MAX + 1) }
  end
end
