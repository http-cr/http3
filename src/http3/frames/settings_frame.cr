require "./frame"

module HTTP3
  # SETTINGS frame (RFC 9114 Section 7.2.4)
  # Conveys configuration parameters for the HTTP/3 connection
  class SettingsFrame < Frame
    # Settings identifiers defined in RFC 9114 Section 7.2.4.1, RFC 9220, RFC 9297, draft-ietf-webtrans-http3
    enum Identifier : UInt64
      QPACK_MAX_TABLE_CAPACITY  =       0x01
      MAX_FIELD_SECTION_SIZE    =       0x06
      QPACK_BLOCKED_STREAMS     =       0x07
      ENABLE_CONNECT_PROTOCOL   =       0x08 # RFC 9220
      H3_DATAGRAM               =       0x33 # RFC 9297
      ENABLE_WEBTRANSPORT       = 0x2b603742 # draft-ietf-webtrans-http3
      WEBTRANSPORT_MAX_SESSIONS = 0xc671706a # draft-ietf-webtrans-http3

      # Reserved settings that MUST NOT be sent
      # 0x00 (reserved)
      # 0x02, 0x03, 0x04, 0x05 (from HTTP/2, forbidden)

      def to_u64 : UInt64
        value.to_u64
      end
    end

    getter settings : Hash(UInt64, UInt64)

    def initialize(@settings = Hash(UInt64, UInt64).new)
    end

    def [](key : Identifier | UInt64) : UInt64?
      @settings[key.to_u64]?
    end

    def []=(key : Identifier | UInt64, value : UInt64)
      @settings[key.to_u64] = value
    end

    def type : FrameType
      FrameType::SETTINGS
    end

    protected def encode_payload(io : IO) : Nil
      @settings.each do |id, value|
        VarInt.encode(io, id)
        VarInt.encode(io, value)
      end
    end

    def self.decode(payload_io : IO, length : UInt64) : SettingsFrame
      settings = Hash(UInt64, UInt64).new
      end_pos = payload_io.pos + length

      while payload_io.pos < end_pos
        id = VarInt.decode(payload_io)
        value = VarInt.decode(payload_io)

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
    end
  end
end
