require "../spec_helper"

private def parse(*pairs : {Int32, Int32})
  HTTP3::Settings.parse(IO::Memory.new.tap { |io| pairs.each(&.each { |number| HTTP3::Varint.write(io, number) }) }.to_slice)
end

private def error_code(payload : Bytes)
  expect_raises(HTTP3::ConnectionError) { HTTP3::Settings.parse(payload) }.code
end

describe HTTP3::Settings do
  it "parses settings, known or not" do
    settings = parse({1, 4096}, {6, 16_384}, {7, 100}, {8, 1}, {0x33, 1}, {0x2b60, 5})
    settings.qpack_max_table_capacity.should eq 4096
    settings.max_field_section_size.should eq 16_384
    settings.qpack_blocked_streams.should eq 100
    settings.connect_protocol?.should be_true
    settings.datagrams?.should be_true
    settings[0x2b60]?.should eq 5
    settings[0x2b61]?.should be_nil
    settings.to_a.should contain({0x2b60, 5})
  end

  it "has the defaults of the RFCs" do
    settings = HTTP3::Settings.new
    settings.qpack_max_table_capacity.should eq 0
    settings.max_field_section_size.should be_nil
    settings.qpack_blocked_streams.should eq 0
    settings.connect_protocol?.should be_false
    settings.datagrams?.should be_false
  end

  it "writes what it parses" do
    settings = HTTP3::Settings.new({6_u64 => 100_u64, 0x4242_u64 => HTTP3::Varint::MAX})
    HTTP3::Settings.parse(IO::Memory.new.tap { |io| settings.to_io(io) }.to_slice).should eq settings
  end

  it "rejects settings given twice, of HTTP/2, and flags that are neither 0 nor 1" do
    settings_error = HTTP3::ErrorCode::SettingsError.value
    error_code(Bytes[0x21, 1, 0x21, 1]).should eq settings_error
    {0, 2, 3, 4, 5}.each { |id| error_code(Bytes[id, 0]).should eq settings_error }
    error_code(Bytes[8, 2]).should eq settings_error
    error_code(Bytes[0x33, 2]).should eq settings_error
  end

  it "rejects incomplete settings" do
    error_code(Bytes[6]).should eq HTTP3::ErrorCode::FrameError.value
    error_code(Bytes[6, 0x40]).should eq HTTP3::ErrorCode::FrameError.value
  end
end
