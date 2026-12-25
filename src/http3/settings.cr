module HTTP3
  # What a side of a connection announces about itself (RFC 9114 section 7.2.4),
  # including settings that this shard does not know.
  #
  # ```
  # settings = HTTP3::Settings.new({0x2b603742_u64 => 1_u64})
  # settings[0x2b603742]?           # => 1
  # settings.max_field_section_size # => nil
  # ```
  class Settings
    include Enumerable({UInt64, UInt64})

    QPACK_MAX_TABLE_CAPACITY = 0x01_u64
    MAX_FIELD_SECTION_SIZE   = 0x06_u64
    QPACK_BLOCKED_STREAMS    = 0x07_u64
    ENABLE_CONNECT_PROTOCOL  = 0x08_u64
    H3_DATAGRAM              = 0x33_u64

    # Settings of HTTP/2 that must not be used.
    private FORBIDDEN = {0x00_u64, 0x02_u64, 0x03_u64, 0x04_u64, 0x05_u64}

    # :nodoc:
    MAX_SIZE = 16_384

    @values : Hash(UInt64, UInt64)

    def initialize(values : Hash(UInt64, UInt64) = {} of UInt64 => UInt64)
      @values = values.dup
    end

    # Parses the payload of a SETTINGS frame. Raises `ConnectionError` if it is
    # invalid.
    #
    # :nodoc:
    def self.parse(payload : Bytes) : Settings
      io = IO::Memory.new(payload, writable: false)
      values = {} of UInt64 => UInt64
      begin
        while id = Varint.read?(io)
          value = Varint.read(io)
          raise ConnectionError.new(ErrorCode::SettingsError, "Setting 0x#{id.to_s(16)} is of HTTP/2") if FORBIDDEN.includes?(id)
          raise ConnectionError.new(ErrorCode::SettingsError, "Setting 0x#{id.to_s(16)} is given twice") if values.has_key?(id)
          values[id] = value
        end
      rescue error : IO::EOFError
        raise ConnectionError.new(ErrorCode::FrameError, "Truncated SETTINGS frame", cause: error)
      end
      {ENABLE_CONNECT_PROTOCOL, H3_DATAGRAM}.each do |flag|
        value = values[flag]? || 0_u64
        raise ConnectionError.new(ErrorCode::SettingsError, "Setting 0x#{flag.to_s(16)} is #{value}") if value > 1
      end
      new(values)
    end

    # :nodoc:
    def to_io(io : IO) : Nil
      @values.each do |id, value|
        Varint.write(io, id)
        Varint.write(io, value)
      end
    end

    # The value of the setting *id*, or nil if it was not given.
    def []?(id : Int) : UInt64?
      @values[id.to_u64]?
    end

    # Yields each setting and its value.
    def each(& : {UInt64, UInt64} ->) : Nil
      @values.each { |id, value| yield({id, value}) }
    end

    def qpack_max_table_capacity : UInt64
      @values[QPACK_MAX_TABLE_CAPACITY]? || 0_u64
    end

    def qpack_blocked_streams : UInt64
      @values[QPACK_BLOCKED_STREAMS]? || 0_u64
    end

    # The largest headers that this side accepts, as counted by RFC 9114 section
    # 4.2.2. Nil if there is no limit.
    def max_field_section_size : UInt64?
      @values[MAX_FIELD_SECTION_SIZE]?
    end

    # Whether a server supports extended CONNECT (RFC 9220).
    def connect_protocol? : Bool
      @values[ENABLE_CONNECT_PROTOCOL]? == 1
    end

    # Whether this side supports HTTP datagrams (RFC 9297).
    def datagrams? : Bool
      @values[H3_DATAGRAM]? == 1
    end

    def_equals_and_hash @values

    def inspect(io : IO) : Nil
      io << "#<HTTP3::Settings "
      @values.join(io, ", ") { |(id, value), _| io << "0x" << id.to_s(16) << '=' << value }
      io << '>'
    end
  end
end
