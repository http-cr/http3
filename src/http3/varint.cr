module HTTP3
  # The variable-length integers of QUIC (RFC 9000 section 16), which HTTP/3 uses
  # everywhere.
  #
  # ```
  # io = IO::Memory.new
  # HTTP3::Varint.write(io, 15293)
  # io.rewind
  # HTTP3::Varint.read(io) # => 15293
  # ```
  module Varint
    # The largest value.
    MAX = 0x3fff_ffff_ffff_ffff_u64

    # Reads a number, and not a byte more. Returns nil at the end of *io*, and
    # raises `IO::EOFError` if it ends within the number.
    def self.read?(io : IO) : UInt64?
      return unless first = io.read_byte
      size = 1 << (first >> 6)
      value = (first & 0x3f).to_u64
      return value if size == 1
      buffer = uninitialized UInt8[7]
      rest = buffer.to_slice[0, size - 1]
      io.read_fully(rest)
      rest.each { |byte| value = value << 8 | byte }
      value
    end

    # Reads a number. Raises `IO::EOFError` at the end of *io*.
    def self.read(io : IO) : UInt64
      read?(io) || raise IO::EOFError.new
    end

    # Writes *value* in as few bytes as possible. Raises `ArgumentError` if it is
    # negative or larger than `MAX`.
    def self.write(io : IO, value : Int) : Nil
      raise ArgumentError.new("Out of range: #{value}") unless 0 <= value <= MAX
      size = size(value)
      tagged = value.to_u64 | (size.trailing_zeros_count.to_u64 << (size * 8 - 2))
      buffer = uninitialized UInt8[8]
      size.times { |index| buffer[index] = (tagged >> (size - 1 - index) * 8).to_u8! }
      io.write(buffer.to_slice[0, size])
    end

    # How many bytes `#write` needs for *value*.
    def self.size(value : Int) : Int32
      case value
      when .< 0x40        then 1
      when .< 0x4000      then 2
      when .< 0x4000_0000 then 4
      else                     8
      end
    end
  end
end
