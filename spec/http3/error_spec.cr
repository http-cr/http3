require "../spec_helper"

describe HTTP3::Error do
  it "has correct error code values" do
    HTTP3::Error::NO_ERROR.value.should eq(0x0100)
    HTTP3::Error::GENERAL_PROTOCOL_ERROR.value.should eq(0x0101)
    HTTP3::Error::INTERNAL_ERROR.value.should eq(0x0102)
    HTTP3::Error::STREAM_CREATION_ERROR.value.should eq(0x0103)
    HTTP3::Error::CLOSED_CRITICAL_STREAM.value.should eq(0x0104)
    HTTP3::Error::FRAME_UNEXPECTED.value.should eq(0x0105)
    HTTP3::Error::FRAME_ERROR.value.should eq(0x0106)
    HTTP3::Error::EXCESSIVE_LOAD.value.should eq(0x0107)
    HTTP3::Error::ID_ERROR.value.should eq(0x0108)
    HTTP3::Error::SETTINGS_ERROR.value.should eq(0x0109)
    HTTP3::Error::MISSING_SETTINGS.value.should eq(0x010a)
    HTTP3::Error::REQUEST_REJECTED.value.should eq(0x010b)
    HTTP3::Error::REQUEST_CANCELLED.value.should eq(0x010c)
    HTTP3::Error::REQUEST_INCOMPLETE.value.should eq(0x010d)
    HTTP3::Error::MESSAGE_ERROR.value.should eq(0x010e)
    HTTP3::Error::CONNECT_ERROR.value.should eq(0x010f)
    HTTP3::Error::VERSION_FALLBACK.value.should eq(0x0110)
    HTTP3::Error::QPACK_DECOMPRESSION_FAILED.value.should eq(0x0200)
    HTTP3::Error::QPACK_ENCODER_STREAM_ERROR.value.should eq(0x0201)
    HTTP3::Error::QPACK_DECODER_STREAM_ERROR.value.should eq(0x0202)
  end

  it "converts to UInt64" do
    HTTP3::Error::NO_ERROR.to_u64.should eq(0x0100_u64)
    HTTP3::Error::FRAME_ERROR.to_u64.should eq(0x0106_u64)
  end

  it "has proper string representation" do
    HTTP3::Error::NO_ERROR.to_s.should eq("H3_NO_ERROR")
    HTTP3::Error::GENERAL_PROTOCOL_ERROR.to_s.should eq("H3_GENERAL_PROTOCOL_ERROR")
    HTTP3::Error::QPACK_DECOMPRESSION_FAILED.to_s.should eq("QPACK_DECOMPRESSION_FAILED")
  end

  it "has human-readable descriptions" do
    HTTP3::Error::NO_ERROR.description.should eq("No error")
    HTTP3::Error::FRAME_ERROR.description.should eq("Frame layout or size error")
    HTTP3::Error::QPACK_DECOMPRESSION_FAILED.description.should eq("QPACK decompression failed")
  end

  describe "#stream_error?" do
    it "identifies stream-level errors" do
      HTTP3::Error::REQUEST_CANCELLED.stream_error?.should be_true
      HTTP3::Error::REQUEST_REJECTED.stream_error?.should be_true
      HTTP3::Error::REQUEST_INCOMPLETE.stream_error?.should be_true
    end

    it "identifies connection-level errors" do
      HTTP3::Error::NO_ERROR.stream_error?.should be_false
      HTTP3::Error::MESSAGE_ERROR.stream_error?.should be_false
      HTTP3::Error::GENERAL_PROTOCOL_ERROR.stream_error?.should be_false
      HTTP3::Error::INTERNAL_ERROR.stream_error?.should be_false
      HTTP3::Error::STREAM_CREATION_ERROR.stream_error?.should be_false
      HTTP3::Error::CLOSED_CRITICAL_STREAM.stream_error?.should be_false
      HTTP3::Error::FRAME_UNEXPECTED.stream_error?.should be_false
      HTTP3::Error::FRAME_ERROR.stream_error?.should be_false
      HTTP3::Error::EXCESSIVE_LOAD.stream_error?.should be_false
      HTTP3::Error::ID_ERROR.stream_error?.should be_false
      HTTP3::Error::SETTINGS_ERROR.stream_error?.should be_false
      HTTP3::Error::MISSING_SETTINGS.stream_error?.should be_false
      HTTP3::Error::CONNECT_ERROR.stream_error?.should be_false
      HTTP3::Error::VERSION_FALLBACK.stream_error?.should be_false
      HTTP3::Error::QPACK_DECOMPRESSION_FAILED.stream_error?.should be_false
      HTTP3::Error::QPACK_ENCODER_STREAM_ERROR.stream_error?.should be_false
      HTTP3::Error::QPACK_DECODER_STREAM_ERROR.stream_error?.should be_false
    end
  end
end

describe HTTP3::Exception do
  it "creates exception with error code" do
    ex = HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR)
    ex.error_code.should eq(HTTP3::Error::FRAME_ERROR)
    ex.code.should eq(0x0106_u64)
    ex.message.should eq("Frame layout or size error")
  end

  it "creates exception with custom message" do
    ex = HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "Custom error message")
    ex.error_code.should eq(HTTP3::Error::INTERNAL_ERROR)
    ex.message.should eq("Custom error message")
  end

  it "creates exception from UInt64 error code" do
    ex = HTTP3::Exception.new(0x0101_u64)
    ex.error_code.should eq(HTTP3::Error::GENERAL_PROTOCOL_ERROR)
    ex.code.should eq(0x0101_u64)
  end

  it "handles unknown error codes gracefully" do
    ex = HTTP3::Exception.new(0x9999_u64, "Unknown error")
    ex.error_code.should eq(HTTP3::Error::GENERAL_PROTOCOL_ERROR)
    ex.message.should eq("Unknown error")
  end

  it "can be raised and caught" do
    expect_raises(HTTP3::Exception, "Frame layout or size error") do
      raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR)
    end
  end

  it "provides error code in caught exception" do
    begin
      raise HTTP3::Exception.new(HTTP3::Error::SETTINGS_ERROR)
    rescue ex : HTTP3::Exception
      ex.error_code.should eq(HTTP3::Error::SETTINGS_ERROR)
      ex.code.should eq(0x0109_u64)
    end
  end
end
