require "../spec_helper"

# Returns one byte per read.
private class TrickleIO < IO
  def initialize(data : Bytes)
    @io = IO::Memory.new(data)
  end

  def read(slice : Bytes) : Int32
    @io.read(slice[0, Math.min(slice.size, 1)])
  end

  def write(slice : Bytes) : NoReturn
    raise "Read only"
  end
end

private def capsules(data, *types, max_size = 100)
  HTTP3::Capsule::Reader.new(TrickleIO.new(data), types: types.map(&.to_u64), max_size: max_size)
end

describe HTTP3::Capsule do
  it "is a type, a size and a value" do
    io = IO::Memory.new
    HTTP3::Capsule.new(0x2843, Bytes[1, 2, 3]).to_io(io)
    io.to_slice.should eq Bytes[0x68, 0x43, 3, 1, 2, 3]
  end
end

describe HTTP3::Capsule::Reader do
  it "reads capsules however they are split" do
    data = Raw.join(Raw.frame(0, "one"), Raw.frame(7, ""), Raw.frame(0, "two"))
    capsules(data, 0, 7).map { |capsule| {capsule.type, String.new(capsule.value)} }.to_a
      .should eq [{0, "one"}, {7, ""}, {0, "two"}]
  end

  it "skips capsules of other types, whatever their size" do
    data = Raw.join(Raw.frame(9, "x" * 10_000), Raw.frame(0, "one"))
    capsules(data, 0).map { |capsule| String.new(capsule.value) }.to_a.should eq ["one"]
  end

  it "raises if a capsule is cut off" do
    {Bytes[0], Bytes[0, 0x40], Bytes[0, 2, 1], Bytes[9, 2, 1], Bytes[0x80, 1]}.each do |data|
      error = expect_raises(HTTP3::StreamError) { capsules(data, 0).to_a }
      error.code.should eq HTTP3::ErrorCode::MessageError.value
    end
  end

  it "raises before it reads a capsule that is too large" do
    io = IO::Memory.new(Raw.join(Raw.varint(0), Raw.varint(101)))
    error = expect_raises(HTTP3::StreamError) { HTTP3::Capsule::Reader.new(io, types: {0_u64}, max_size: 100).next }
    error.code.should eq HTTP3::ErrorCode::ExcessiveLoad.value
  end
end
