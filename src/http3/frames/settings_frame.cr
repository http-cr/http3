require "./frame"

module HTTP3
  # HTTP/3 `SETTINGS` frame (RFC 9114 Section 7.2.4).
  #
  # Must be the first frame sent on each peer's control stream. Conveys
  # connection-level configuration parameters as identifier/value varint pairs.
  #
  # ```
  # frame = HTTP3::SettingsFrame.new
  # frame.qpack_max_table_capacity = 4096_u64
  # frame.h3_datagram = true
  #
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::SettingsFrame.decode(payload_io, len)
  # decoded.as_settings.h3_datagram # => true
  # ```
  class SettingsFrame < Frame
    # Known HTTP/3 setting identifiers defined in RFC 9114 Section 7.2.4.1,
    # RFC 9220, RFC 9297, and `draft-ietf-webtrans-http3`.
    #
    # Note: Identifiers `0x00` and `0x02..0x05` (reserved from HTTP/2) are
    # forbidden and trigger `Error::SETTINGS_ERROR` on decode.
    #
    # ```
    # HTTP3::SettingsFrame::Identifier::H3_DATAGRAM.to_u64 # => 0x33_u64
    # ```
    enum Identifier : UInt64
      # `SETTINGS_QPACK_MAX_TABLE_CAPACITY` (`0x01`, RFC 9204).
      QPACK_MAX_TABLE_CAPACITY = 0x01

      # `SETTINGS_MAX_FIELD_SECTION_SIZE` (`0x06`, RFC 9114).
      MAX_FIELD_SECTION_SIZE = 0x06

      # `SETTINGS_QPACK_BLOCKED_STREAMS` (`0x07`, RFC 9204).
      QPACK_BLOCKED_STREAMS = 0x07

      # `SETTINGS_ENABLE_CONNECT_PROTOCOL` (`0x08`, RFC 9220).
      ENABLE_CONNECT_PROTOCOL = 0x08

      # `SETTINGS_H3_DATAGRAM` (`0x33`, RFC 9297).
      H3_DATAGRAM = 0x33

      # `SETTINGS_ENABLE_WEBTRANSPORT` (`0x2b603742`, `draft-ietf-webtrans-http3`).
      ENABLE_WEBTRANSPORT = 0x2b603742

      # `SETTINGS_WEBTRANSPORT_MAX_SESSIONS` (`0xc671706a`, `draft-ietf-webtrans-http3`).
      WEBTRANSPORT_MAX_SESSIONS = 0xc671706a

      # Returns the underlying `UInt64` wire identifier.
      #
      # ```
      # HTTP3::SettingsFrame::Identifier::MAX_FIELD_SECTION_SIZE.to_u64 # => 0x06_u64
      # ```
      def to_u64 : UInt64
        value.to_u64
      end
    end

    # Raw map of setting identifier (`UInt64`) to setting value (`UInt64`).
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame[HTTP3::SettingsFrame::Identifier::H3_DATAGRAM] = 1_u64
    # frame.settings[0x33_u64] # => 1_u64
    # ```
    getter settings : Hash(UInt64, UInt64)

    # Creates a new `SettingsFrame`, optionally initialized with a hash of
    # raw setting identifier/value pairs.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new({0x06_u64 => 16_384_u64})
    # ```
    def initialize(@settings = Hash(UInt64, UInt64).new)
    end

    # Looks up the value for setting `key`, returning `nil` if not present.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame[HTTP3::SettingsFrame::Identifier::H3_DATAGRAM] # => nil
    # ```
    def [](key : Identifier | UInt64) : UInt64?
      @settings[key.to_u64]?
    end

    # Assigns `value` to setting `key`.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame[HTTP3::SettingsFrame::Identifier::QPACK_MAX_TABLE_CAPACITY] = 4096_u64
    # ```
    def []=(key : Identifier | UInt64, value : UInt64)
      @settings[key.to_u64] = value
    end

    # Returns `FrameType::SETTINGS`.
    #
    # ```
    # HTTP3::SettingsFrame.new.type # => HTTP3::FrameType::SETTINGS
    # ```
    def type : FrameType
      FrameType::SETTINGS
    end

    protected def encode_payload(io : IO) : Nil
      @settings.each do |id, value|
        VarInt.encode(io, id)
        VarInt.encode(io, value)
      end
    end

    # Decodes a `SettingsFrame` of `length` bytes from `payload_io`.
    #
    # Raises `HTTP3::Exception` (`Error::SETTINGS_ERROR`) if a forbidden HTTP/2
    # setting identifier (`0x00`, `0x02..0x05`) or a duplicate identifier is encountered.
    #
    # ```
    # wire = HTTP3::SettingsFrame.new({0x06_u64 => 8192_u64}).encode
    # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
    # decoded = HTTP3::SettingsFrame.decode(payload_io, len)
    # decoded[HTTP3::SettingsFrame::Identifier::MAX_FIELD_SECTION_SIZE] # => 8192_u64
    # ```
    def self.decode(payload_io : IO, length : UInt64) : SettingsFrame
      settings = Hash(UInt64, UInt64).new
      end_pos = payload_io.pos + length

      while payload_io.pos < end_pos
        id = VarInt.decode(payload_io)
        value = VarInt.decode(payload_io)

        if payload_io.pos > end_pos
          raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR, "SETTINGS frame truncated mid-parameter")
        end

        # Check for forbidden settings from HTTP/2
        if id == 0x00 || (id >= 0x02 && id <= 0x05)
          raise HTTP3::Exception.new(HTTP3::Error::SETTINGS_ERROR, "Forbidden HTTP/2 setting: 0x#{id.to_s(16)}")
        end

        # RFC 9114 Section 7.2.4: Duplicate setting identifiers MUST be treated as H3_SETTINGS_ERROR
        if settings.has_key?(id)
          raise HTTP3::Exception.new(HTTP3::Error::SETTINGS_ERROR, "Duplicate setting identifier: 0x#{id.to_s(16)}")
        end

        settings[id] = value
      end

      SettingsFrame.new(settings)
    rescue ex : IO::EOFError
      raise HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR, "SETTINGS frame truncated mid-parameter: #{ex.message}")
    end
  end
end
