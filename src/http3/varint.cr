module HTTP3
  # Variable-length integer encoding and decoding as defined in RFC 9000 Section 16.
  #
  # QUIC variable-length integers represent unsigned values from `0` to `2^62 - 1`
  # using the two most-significant bits of the first byte to indicate total width:
  #
  # - `00xxxxxx` -> 1 byte  (6 bits,  max `63`)
  # - `01xxxxxx` -> 2 bytes (14 bits, max `16_383`)
  # - `10xxxxxx` -> 4 bytes (30 bits, max `1_073_741_823`)
  # - `11xxxxxx` -> 8 bytes (62 bits, max `4_611_686_018_427_387_903`)
  #
  # ```
  # bytes = HTTP3::VarInt.encode(15_293_u64)
  # HTTP3::VarInt.decode(bytes)    # => 15_293_u64
  # HTTP3::VarInt.size(15_293_u64) # => 2
  # ```
  module VarInt
    # Maximum value that can be encoded as a QUIC variable-length integer (`2^62 - 1`).
    #
    # ```
    # HTTP3::VarInt::MAX_VALUE # => 4_611_686_018_427_387_903_u64
    # ```
    MAX_VALUE = 4_611_686_018_427_387_903_u64

    # Encodes a `UInt64` variable-length integer and writes it to `io`.
    #
    # Raises `ArgumentError` if `value` exceeds `MAX_VALUE`.
    #
    # ```
    # io = IO::Memory.new
    # HTTP3::VarInt.encode(io, 37_u64)
    # io.to_slice # => Bytes[0x25]
    # ```
    def self.encode(io : IO, value : UInt64) : Nil
      raise ArgumentError.new("Value #{value} exceeds maximum #{MAX_VALUE}") if value > MAX_VALUE

      if value <= 63
        # 1 byte: 00xxxxxx
        io.write_byte(value.to_u8)
      elsif value <= 16_383
        # 2 bytes: 01xxxxxx xxxxxxxx
        io.write_byte(0x40_u8 | ((value >> 8) & 0x3F).to_u8)
        io.write_byte((value & 0xFF).to_u8)
      elsif value <= 1_073_741_823
        # 4 bytes: 10xxxxxx xxxxxxxx xxxxxxxx xxxxxxxx
        io.write_byte(0x80_u8 | ((value >> 24) & 0x3F).to_u8)
        io.write_byte(((value >> 16) & 0xFF).to_u8)
        io.write_byte(((value >> 8) & 0xFF).to_u8)
        io.write_byte((value & 0xFF).to_u8)
      else
        # 8 bytes: 11xxxxxx xxxxxxxx xxxxxxxx xxxxxxxx xxxxxxxx xxxxxxxx xxxxxxxx xxxxxxxx
        io.write_byte(0xC0_u8 | ((value >> 56) & 0x3F).to_u8)
        io.write_byte(((value >> 48) & 0xFF).to_u8)
        io.write_byte(((value >> 40) & 0xFF).to_u8)
        io.write_byte(((value >> 32) & 0xFF).to_u8)
        io.write_byte(((value >> 24) & 0xFF).to_u8)
        io.write_byte(((value >> 16) & 0xFF).to_u8)
        io.write_byte(((value >> 8) & 0xFF).to_u8)
        io.write_byte((value & 0xFF).to_u8)
      end
    end

    # Encodes a `UInt64` variable-length integer and returns the resulting `Bytes`.
    #
    # Raises `ArgumentError` if `value` exceeds `MAX_VALUE`.
    #
    # ```
    # HTTP3::VarInt.encode(494_878_333_u64) # => Bytes[0x9d, 0x7f, 0x3e, 0x7d]
    # ```
    def self.encode(value : UInt64) : Bytes
      io = IO::Memory.new
      encode(io, value)
      io.to_slice
    end

    # Decodes a variable-length integer from `bytes`.
    #
    # Raises `IO::EOFError` if `bytes` does not contain enough data.
    #
    # ```
    # HTTP3::VarInt.decode(Bytes[0x7b, 0xbd]) # => 15_293_u64
    # ```
    def self.decode(bytes : Bytes) : UInt64
      io = IO::Memory.new(bytes, writable: false)
      decode(io)
    end

    # Decodes a variable-length integer from an `IO` or stream-like object.
    #
    # Raises `IO::EOFError` if the stream ends before all required bytes are read.
    #
    # ```
    # io = IO::Memory.new(Bytes[0x25])
    # HTTP3::VarInt.decode(io) # => 37_u64
    # ```
    def self.decode(io) : UInt64
      first_byte = io.read_byte
      raise IO::EOFError.new("Unexpected end of stream") if first_byte.nil?

      # Check the first two bits to determine length
      length_prefix = (first_byte >> 6) & 0x03

      case length_prefix
      when 0x00 # 1 byte
        first_byte.to_u64 & 0x3F
      when 0x01 # 2 bytes
        second_byte = io.read_byte
        raise IO::EOFError.new("Unexpected end of stream") if second_byte.nil?

        value = ((first_byte.to_u64 & 0x3F) << 8) | second_byte.to_u64
        value
      when 0x02 # 4 bytes
        buf3 = uninitialized StaticArray(UInt8, 3)
        io.read_fully(buf3.to_slice)

        ((first_byte.to_u64 & 0x3F) << 24) |
          (buf3[0].to_u64 << 16) |
          (buf3[1].to_u64 << 8) |
          buf3[2].to_u64
      when 0x03 # 8 bytes
        buf7 = uninitialized StaticArray(UInt8, 7)
        io.read_fully(buf7.to_slice)

        ((first_byte.to_u64 & 0x3F) << 56) |
          (buf7[0].to_u64 << 48) |
          (buf7[1].to_u64 << 40) |
          (buf7[2].to_u64 << 32) |
          (buf7[3].to_u64 << 24) |
          (buf7[4].to_u64 << 16) |
          (buf7[5].to_u64 << 8) |
          buf7[6].to_u64
      else
        raise "Invalid length prefix: #{length_prefix}"
      end
    end

    # Returns the encoded byte length (`1`, `2`, `4`, or `8`) of `value`
    # without allocating or writing bytes.
    #
    # Raises `ArgumentError` if `value` exceeds `MAX_VALUE`.
    #
    # ```
    # HTTP3::VarInt.size(63_u64) # => 1
    # HTTP3::VarInt.size(64_u64) # => 2
    # ```
    def self.size(value : UInt64) : Int32
      raise ArgumentError.new("Value #{value} exceeds maximum #{MAX_VALUE}") if value > MAX_VALUE

      if value <= 63
        1
      elsif value <= 16_383
        2
      elsif value <= 1_073_741_823
        4
      else
        8
      end
    end

    # Peeks at the next variable-length integer in a seekable `io` and returns
    # its encoded byte length (`1`, `2`, `4`, `8`, or `0` on EOF) without
    # advancing `io.pos`.
    #
    # Raises if `io` is not seekable (`pos` / `pos=`).
    #
    # ```
    # io = IO::Memory.new(Bytes[0x7b, 0xbd])
    # HTTP3::VarInt.peek_size(io) # => 2
    # io.pos                      # => 0
    # ```
    def self.peek_size(io : IO) : Int32
      first_byte = io.read_byte
      return 0 if first_byte.nil?

      # Put the byte back
      if io.responds_to?(:pos) && io.responds_to?(:pos=)
        io.pos = io.pos - 1
      else
        raise "Cannot peek on non-seekable IO"
      end

      length_prefix = (first_byte >> 6) & 0x03
      case length_prefix
      when 0x00 then 1
      when 0x01 then 2
      when 0x02 then 4
      when 0x03 then 8
      else           0
      end
    end
  end
end
