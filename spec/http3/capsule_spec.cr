require "../spec_helper"

describe HTTP3::Capsule do
  describe "DatagramCapsule" do
    it "encodes and decodes correctly" do
      payload = "Hello, WebTransport!".to_slice
      capsule = HTTP3::Capsule::DatagramCapsule.new(payload)

      # Encode
      encoded = capsule.encode

      # Decode
      io = IO::Memory.new(encoded, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::DatagramCapsule)
      decoded_capsule = decoded.as(HTTP3::Capsule::DatagramCapsule)
      decoded_capsule.payload.should eq(payload)
    end

    it "has correct type" do
      capsule = HTTP3::Capsule::DatagramCapsule.new(Bytes.empty)
      capsule.type.should eq(HTTP3::Capsule::Type::DATAGRAM)
    end

    it "handles empty payload" do
      capsule = HTTP3::Capsule::DatagramCapsule.new(Bytes.empty)
      encoded = capsule.encode

      io = IO::Memory.new(encoded, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::DatagramCapsule)
      decoded_capsule = decoded.as(HTTP3::Capsule::DatagramCapsule)
      decoded_capsule.payload.should be_empty
    end
  end

  describe "CloseWebTransportSessionCapsule" do
    it "encodes and decodes correctly" do
      error_code = 1234_u32
      error_message = "Session closed"
      capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(error_code, error_message)

      # Encode
      encoded = capsule.encode

      # Decode
      io = IO::Memory.new(encoded, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      decoded_capsule = decoded.as(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      decoded_capsule.error_code.should eq(error_code)
      decoded_capsule.error_message.should eq(error_message)
    end

    it "handles empty error message" do
      error_code = 0_u32
      capsule = HTTP3::Capsule::CloseWebTransportSessionCapsule.new(error_code, "")

      encoded = capsule.encode

      io = IO::Memory.new(encoded, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      decoded_capsule = decoded.as(HTTP3::Capsule::CloseWebTransportSessionCapsule)
      decoded_capsule.error_code.should eq(error_code)
      decoded_capsule.error_message.should be_empty
    end
  end

  describe "UnknownCapsule" do
    it "preserves unknown capsule types" do
      unknown_type = 0x12345_u64
      payload = "unknown data".to_slice
      capsule = HTTP3::Capsule::UnknownCapsule.new(unknown_type, payload)

      # Encode
      encoded = capsule.encode

      # Decode
      io = IO::Memory.new(encoded, writable: false)
      decoded = HTTP3::Capsule.decode(io)

      decoded.should be_a(HTTP3::Capsule::UnknownCapsule)
      decoded_capsule = decoded.as(HTTP3::Capsule::UnknownCapsule)
      decoded_capsule.capsule_type.should eq(unknown_type)
      decoded_capsule.payload.should eq(payload)
    end
  end

  describe "decode" do
    it "handles multiple capsules in sequence" do
      # Create multiple capsules
      capsule1 = HTTP3::Capsule::DatagramCapsule.new("first".to_slice)
      capsule2 = HTTP3::Capsule::DatagramCapsule.new("second".to_slice)

      # Encode both
      io = IO::Memory.new
      capsule1.encode(io)
      capsule2.encode(io)

      # Decode both
      io.rewind
      decoded1 = HTTP3::Capsule.decode(io)
      decoded2 = HTTP3::Capsule.decode(io)

      decoded1.should be_a(HTTP3::Capsule::DatagramCapsule)
      decoded2.should be_a(HTTP3::Capsule::DatagramCapsule)

      decoded1.as(HTTP3::Capsule::DatagramCapsule).payload.should eq("first".to_slice)
      decoded2.as(HTTP3::Capsule::DatagramCapsule).payload.should eq("second".to_slice)
    end
  end
end
