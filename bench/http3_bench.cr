require "benchmark"
require "../src/http3"

payload_1kb = Bytes.new(1024, 0x42_u8)
data_frame = HTTP3::DataFrame.new(payload_1kb)
encoded_data_frame = data_frame.encode

settings_frame = HTTP3::SettingsFrame.new
settings_frame.qpack_max_table_capacity = 4096_u64
settings_frame.max_field_section_size = 16384_u64
settings_frame.enable_connect_protocol = true
settings_frame.h3_datagram = true
settings_frame.enable_webtransport = true
encoded_settings = settings_frame.encode

varint_bytes_1 = HTTP3::VarInt.encode(42_u64)
varint_bytes_4 = HTTP3::VarInt.encode(1_000_000_u64)
varint_bytes_8 = HTTP3::VarInt.encode(0x2b603742_u64)

dgram = HTTP3::Datagram.new(4_u64, payload_1kb)
encoded_dgram = dgram.encode

puts "=== HTTP/3 Microbenchmarks (Crystal --release) ==="
Benchmark.ips do |x|
  x.report("VarInt.decode (1-byte)") do
    HTTP3::VarInt.decode(varint_bytes_1)
  end

  x.report("VarInt.decode (4-byte)") do
    HTTP3::VarInt.decode(varint_bytes_4)
  end

  x.report("VarInt.decode (8-byte)") do
    HTTP3::VarInt.decode(varint_bytes_8)
  end

  x.report("DataFrame#encode (1KB)") do
    data_frame.encode
  end

  x.report("DataFrame.decode (1KB)") do
    io = IO::Memory.new(encoded_data_frame, writable: false)
    _t, len, pio = HTTP3::Frame.decode_header(io)
    HTTP3::DataFrame.decode(pio, len)
  end

  x.report("SettingsFrame.decode (5 settings)") do
    io = IO::Memory.new(encoded_settings, writable: false)
    _t, len, pio = HTTP3::Frame.decode_header(io)
    HTTP3::SettingsFrame.decode(pio, len)
  end

  x.report("Datagram#encode (1KB)") do
    dgram.encode
  end

  x.report("Datagram.decode (1KB)") do
    HTTP3::Datagram.decode(encoded_dgram)
  end
end
