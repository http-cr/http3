require "../spec_helper"

describe HTTP3::DataFrame do
  it "encodes and decodes correctly" do
    data = Bytes[1, 2, 3, 4, 5]
    frame = HTTP3::DataFrame.new(data)

    frame.type.should eq(HTTP3::FrameType::DATA)
    frame.data.should eq(data)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::DATA.value)
    length.should eq(5)

    # Decode payload
    decoded = HTTP3::DataFrame.decode(payload_io, length)
    decoded.data.should eq(data)
  end

  it "handles empty data" do
    frame = HTTP3::DataFrame.new(Bytes.empty)
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    decoded = HTTP3::DataFrame.decode(payload_io, length)
    decoded.data.should eq(Bytes.empty)
  end
end

describe HTTP3::HeadersFrame do
  it "encodes and decodes correctly" do
    headers = Bytes[10, 20, 30, 40, 50]
    frame = HTTP3::HeadersFrame.new(headers)

    frame.type.should eq(HTTP3::FrameType::HEADERS)
    frame.encoded_headers.should eq(headers)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::HEADERS.value)

    # Decode payload
    decoded = HTTP3::HeadersFrame.decode(payload_io, length)
    decoded.encoded_headers.should eq(headers)
  end
end

describe HTTP3::SettingsFrame do
  it "encodes and decodes correctly" do
    frame = HTTP3::SettingsFrame.new
    frame[HTTP3::SettingsFrame::Identifier::QPACK_MAX_TABLE_CAPACITY] = 4096_u64
    frame[HTTP3::SettingsFrame::Identifier::MAX_FIELD_SECTION_SIZE] = 8192_u64
    frame[HTTP3::SettingsFrame::Identifier::QPACK_BLOCKED_STREAMS] = 100_u64

    frame.type.should eq(HTTP3::FrameType::SETTINGS)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::SETTINGS.value)

    # Decode payload
    decoded = HTTP3::SettingsFrame.decode(payload_io, length)
    decoded[HTTP3::SettingsFrame::Identifier::QPACK_MAX_TABLE_CAPACITY].should eq(4096)
    decoded[HTTP3::SettingsFrame::Identifier::MAX_FIELD_SECTION_SIZE].should eq(8192)
    decoded[HTTP3::SettingsFrame::Identifier::QPACK_BLOCKED_STREAMS].should eq(100)
  end

  it "handles empty settings" do
    frame = HTTP3::SettingsFrame.new
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    decoded = HTTP3::SettingsFrame.decode(payload_io, length)
    decoded.settings.size.should eq(0)
  end

  it "rejects forbidden HTTP/2 settings" do
    # Create a manually crafted settings frame with forbidden setting 0x02
    io = IO::Memory.new
    HTTP3::VarInt.encode(io, HTTP3::FrameType::SETTINGS.to_u64)

    # Payload: setting 0x02 with value 1
    payload_io = IO::Memory.new
    HTTP3::VarInt.encode(payload_io, 0x02_u64) # Forbidden HTTP/2 setting
    HTTP3::VarInt.encode(payload_io, 1_u64)
    payload = payload_io.to_slice

    HTTP3::VarInt.encode(io, payload.size.to_u64)
    io.write(payload)

    # Try to decode
    io.rewind
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    expect_raises(Exception, /Forbidden HTTP\/2 setting/) do
      HTTP3::SettingsFrame.decode(payload_io, length)
    end
  end

  it "allows custom settings identifiers" do
    frame = HTTP3::SettingsFrame.new
    frame[0xFF_u64] = 12345_u64

    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::SettingsFrame.decode(payload_io, length)

    decoded[0xFF_u64].should eq(12345)
  end
end

describe HTTP3::CancelPushFrame do
  it "encodes and decodes correctly" do
    frame = HTTP3::CancelPushFrame.new(42_u64)

    frame.type.should eq(HTTP3::FrameType::CANCEL_PUSH)
    frame.push_id.should eq(42)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::CANCEL_PUSH.value)

    # Decode payload
    decoded = HTTP3::CancelPushFrame.decode(payload_io, length)
    decoded.push_id.should eq(42)
  end
end

describe HTTP3::PushPromiseFrame do
  it "encodes and decodes correctly" do
    push_id = 123_u64
    headers = Bytes[1, 2, 3, 4, 5]
    frame = HTTP3::PushPromiseFrame.new(push_id, headers)

    frame.type.should eq(HTTP3::FrameType::PUSH_PROMISE)
    frame.push_id.should eq(push_id)
    frame.encoded_headers.should eq(headers)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::PUSH_PROMISE.value)

    # Decode payload
    decoded = HTTP3::PushPromiseFrame.decode(payload_io, length)
    decoded.push_id.should eq(push_id)
    decoded.encoded_headers.should eq(headers)
  end
end

describe HTTP3::GoawayFrame do
  it "encodes and decodes correctly" do
    frame = HTTP3::GoawayFrame.new(100_u64)

    frame.type.should eq(HTTP3::FrameType::GOAWAY)
    frame.stream_id.should eq(100)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::GOAWAY.value)

    # Decode payload
    decoded = HTTP3::GoawayFrame.decode(payload_io, length)
    decoded.stream_id.should eq(100)
  end
end

describe HTTP3::MaxPushIdFrame do
  it "encodes and decodes correctly" do
    frame = HTTP3::MaxPushIdFrame.new(255_u64)

    frame.type.should eq(HTTP3::FrameType::MAX_PUSH_ID)
    frame.push_id.should eq(255)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::MAX_PUSH_ID.value)

    # Decode payload
    decoded = HTTP3::MaxPushIdFrame.decode(payload_io, length)
    decoded.push_id.should eq(255)
  end
end

describe HTTP3::PriorityUpdateFrame do
  it "encodes and decodes correctly" do
    frame = HTTP3::PriorityUpdateFrame.new(42_u64, "u=5, i")

    frame.type.should eq(HTTP3::FrameType::PRIORITY_UPDATE)
    frame.element_id.should eq(42)
    frame.priority_field_value.should eq("u=5, i")

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::PRIORITY_UPDATE.value)

    # Decode payload
    decoded = HTTP3::PriorityUpdateFrame.decode(payload_io, length)
    decoded.element_id.should eq(42)
    decoded.priority_field_value.should eq("u=5, i")
  end

  it "handles empty priority field value" do
    frame = HTTP3::PriorityUpdateFrame.new(10_u64, "")

    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::PriorityUpdateFrame.decode(payload_io, length)

    decoded.element_id.should eq(10)
    decoded.priority_field_value.should eq("")
  end
end

describe "Frame encoding format" do
  it "uses correct varint encoding for frame type and length" do
    data = Bytes[1, 2, 3]
    frame = HTTP3::DataFrame.new(data)
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)

    # First varint should be frame type (0x00 for DATA)
    frame_type = HTTP3::VarInt.decode(io)
    frame_type.should eq(0)

    # Second varint should be frame length (3)
    frame_length = HTTP3::VarInt.decode(io)
    frame_length.should eq(3)

    # Remaining bytes should be payload
    payload = Bytes.new(3)
    io.read_fully(payload)
    payload.should eq(data)
  end
end

describe "Multiple frame encoding/decoding" do
  it "handles multiple frames in sequence" do
    io = IO::Memory.new

    # Write multiple frames
    HTTP3::DataFrame.new(Bytes[1, 2, 3]).encode(io)
    HTTP3::HeadersFrame.new(Bytes[4, 5, 6]).encode(io)
    HTTP3::GoawayFrame.new(42_u64).encode(io)

    # Read them back
    io.rewind

    # Frame 1: DATA
    type1, len1, payload1 = HTTP3::Frame.decode_header(io)
    type1.should eq(HTTP3::FrameType::DATA.value)
    frame1 = HTTP3::DataFrame.decode(payload1, len1)
    frame1.data.should eq(Bytes[1, 2, 3])

    # Frame 2: HEADERS
    type2, len2, payload2 = HTTP3::Frame.decode_header(io)
    type2.should eq(HTTP3::FrameType::HEADERS.value)
    frame2 = HTTP3::HeadersFrame.decode(payload2, len2)
    frame2.encoded_headers.should eq(Bytes[4, 5, 6])

    # Frame 3: GOAWAY
    type3, len3, payload3 = HTTP3::Frame.decode_header(io)
    type3.should eq(HTTP3::FrameType::GOAWAY.value)
    frame3 = HTTP3::GoawayFrame.decode(payload3, len3)
    frame3.stream_id.should eq(42)
  end

  it "handles unknown frame types gracefully" do
    io = IO::Memory.new

    # Manually encode an unknown frame type (e.g., 0xFF which is not defined)
    HTTP3::VarInt.encode(io, 0xFF_u64) # Unknown frame type
    HTTP3::VarInt.encode(io, 5_u64)    # Frame length
    io.write(Bytes[1, 2, 3, 4, 5])     # Frame payload

    # Decode should return the raw frame type value without raising
    io.rewind
    frame_type, length, payload_io = HTTP3::Frame.decode_header(io)

    # Should return raw value, not raise exception
    frame_type.should eq(0xFF_u64)
    length.should eq(5_u64)

    # Payload should be readable
    data = Bytes.new(5)
    payload_io.read_fully(data)
    data.should eq(Bytes[1, 2, 3, 4, 5])
  end
end

describe "RFC 9114 fixed-size frame validation" do
  it "rejects GOAWAY frame with extra bytes" do
    io = IO::Memory.new

    # Manually encode GOAWAY frame with extra bytes
    HTTP3::VarInt.encode(io, HTTP3::FrameType::GOAWAY.to_u64)

    # Encode payload: stream_id (1 byte varint) + extra bytes
    payload_io = IO::Memory.new
    HTTP3::VarInt.encode(payload_io, 42_u64) # Stream ID (1 byte)
    payload_io.write(Bytes[1, 2, 3])         # Extra bytes (not allowed)
    payload = payload_io.to_slice

    HTTP3::VarInt.encode(io, payload.size.to_u64)
    io.write(payload)

    # Try to decode
    io.rewind
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    expect_raises(HTTP3::Exception, /GOAWAY frame has incorrect length/) do
      HTTP3::GoawayFrame.decode(payload_io, length)
    end
  end

  it "rejects CANCEL_PUSH frame with extra bytes" do
    io = IO::Memory.new

    # Manually encode CANCEL_PUSH frame with extra bytes
    HTTP3::VarInt.encode(io, HTTP3::FrameType::CANCEL_PUSH.to_u64)

    # Encode payload: push_id (1 byte varint) + extra bytes
    payload_io = IO::Memory.new
    HTTP3::VarInt.encode(payload_io, 42_u64) # Push ID (1 byte)
    payload_io.write(Bytes[1, 2, 3])         # Extra bytes (not allowed)
    payload = payload_io.to_slice

    HTTP3::VarInt.encode(io, payload.size.to_u64)
    io.write(payload)

    # Try to decode
    io.rewind
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    expect_raises(HTTP3::Exception, /CANCEL_PUSH frame has incorrect length/) do
      HTTP3::CancelPushFrame.decode(payload_io, length)
    end
  end

  it "rejects MAX_PUSH_ID frame with extra bytes" do
    io = IO::Memory.new

    # Manually encode MAX_PUSH_ID frame with extra bytes
    HTTP3::VarInt.encode(io, HTTP3::FrameType::MAX_PUSH_ID.to_u64)

    # Encode payload: push_id (1 byte varint) + extra bytes
    payload_io = IO::Memory.new
    HTTP3::VarInt.encode(payload_io, 255_u64) # Push ID (1 byte)
    payload_io.write(Bytes[1, 2, 3])          # Extra bytes (not allowed)
    payload = payload_io.to_slice

    HTTP3::VarInt.encode(io, payload.size.to_u64)
    io.write(payload)

    # Try to decode
    io.rewind
    _type, length, payload_io = HTTP3::Frame.decode_header(io)

    expect_raises(HTTP3::Exception, /MAX_PUSH_ID frame has incorrect length/) do
      HTTP3::MaxPushIdFrame.decode(payload_io, length)
    end
  end

  it "accepts GOAWAY frame with correct size" do
    frame = HTTP3::GoawayFrame.new(100_u64)
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::GoawayFrame.decode(payload_io, length)

    decoded.stream_id.should eq(100)
  end

  it "accepts CANCEL_PUSH frame with correct size" do
    frame = HTTP3::CancelPushFrame.new(42_u64)
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::CancelPushFrame.decode(payload_io, length)

    decoded.push_id.should eq(42)
  end

  it "accepts MAX_PUSH_ID frame with correct size" do
    frame = HTTP3::MaxPushIdFrame.new(255_u64)
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::MaxPushIdFrame.decode(payload_io, length)

    decoded.push_id.should eq(255)
  end
end

describe HTTP3::OriginFrame do
  it "encodes and decodes correctly" do
    origins = ["https://example.com", "https://www.example.com"]
    frame = HTTP3::OriginFrame.new(origins)

    frame.type.should eq(HTTP3::FrameType::ORIGIN)
    frame.origins.should eq(origins)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::ORIGIN.value)

    # Decode payload
    decoded = HTTP3::OriginFrame.decode(payload_io, length)
    decoded.origins.should eq(origins)
  end

  it "handles single origin" do
    origins = ["https://example.com"]
    frame = HTTP3::OriginFrame.new(origins)
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)
    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::OriginFrame.decode(payload_io, length)

    decoded.origins.should eq(origins)
  end

  it "handles empty origin list" do
    origins = [] of String
    frame = HTTP3::OriginFrame.new(origins)
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)
    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::OriginFrame.decode(payload_io, length)

    decoded.origins.should eq(origins)
  end
end

describe HTTP3::PushPriorityUpdateFrame do
  it "encodes and decodes correctly" do
    push_id = 42_u64
    priority = "u=5, i"
    frame = HTTP3::PushPriorityUpdateFrame.new(push_id, priority)

    frame.type.should eq(HTTP3::FrameType::PUSH_PRIORITY_UPDATE)
    frame.push_id.should eq(push_id)
    frame.priority_field_value.should eq(priority)

    # Encode
    encoded = frame.encode
    io = IO::Memory.new(encoded, writable: false)

    # Decode header
    type, length, payload_io = HTTP3::Frame.decode_header(io)
    type.should eq(HTTP3::FrameType::PUSH_PRIORITY_UPDATE.value)

    # Decode payload
    decoded = HTTP3::PushPriorityUpdateFrame.decode(payload_io, length)
    decoded.push_id.should eq(push_id)
    decoded.priority_field_value.should eq(priority)
  end

  it "handles empty priority field value" do
    push_id = 123_u64
    priority = ""
    frame = HTTP3::PushPriorityUpdateFrame.new(push_id, priority)
    encoded = frame.encode

    io = IO::Memory.new(encoded, writable: false)
    _type, length, payload_io = HTTP3::Frame.decode_header(io)
    decoded = HTTP3::PushPriorityUpdateFrame.decode(payload_io, length)

    decoded.push_id.should eq(push_id)
    decoded.priority_field_value.should eq(priority)
  end
end
