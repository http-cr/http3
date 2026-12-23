# Variable-length integer encoding/decoding as defined in RFC 9000 Section 16
#
# QUIC variable-length integers can represent values from 0 to 2^62-1.
# The encoding uses the first two bits to indicate the total length:
#
# - 00xxxxxx -> 1 byte  (6 bits of data,  max:         63)
# - 01xxxxxx -> 2 bytes (14 bits of data, max:     16,383)
# - 10xxxxxx -> 4 bytes (30 bits of data, max:  1,073,741,823)
# - 11xxxxxx -> 8 bytes (62 bits of data, max:  4,611,686,018,427,387,903)

module HTTP3
  module VarInt
    # Maximum value that can be encoded (2^62 - 1)
    MAX_VALUE = 4_611_686_018_427_387_903_u64

    # Encode a variable-length integer to an IO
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

    # Encode a variable-length integer to a Bytes
    def self.encode(value : UInt64) : Bytes
      io = IO::Memory.new
      encode(io, value)
      io.to_slice
    end

    # Decode a variable-length integer from Bytes
    def self.decode(bytes : Bytes) : UInt64
      io = IO::Memory.new(bytes, writable: false)
      decode(io)
    end

    # Decode a variable-length integer from an IO or stream
    # Returns the decoded value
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

    # Calculate the encoded size of a value without actually encoding it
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

    # Read the size of the next varint without consuming it
    # Returns the number of bytes the varint will occupy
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
