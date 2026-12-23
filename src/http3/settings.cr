module HTTP3
  # HTTP/3 Settings (RFC 9114 Section 7.2.4, RFC 9220, RFC 9297, draft-ietf-webtrans-http3)
  class SettingsFrame
    class Settings
      property qpack_max_table_capacity : UInt64
      property max_field_section_size : UInt64
      property qpack_blocked_streams : UInt64
      # ameba:disable Naming/QueryBoolMethods
      property enable_connect_protocol : Bool
      # ameba:disable Naming/QueryBoolMethods
      property h3_datagram : Bool
      # ameba:disable Naming/QueryBoolMethods
      property enable_webtransport : Bool
      property webtransport_max_sessions : UInt64

      def initialize(
        @qpack_max_table_capacity : UInt64 = 0_u64,
        @max_field_section_size : UInt64 = 0_u64,
        @qpack_blocked_streams : UInt64 = 0_u64,
        @enable_connect_protocol : Bool = false,
        @h3_datagram : Bool = false,
        @enable_webtransport : Bool = false,
        @webtransport_max_sessions : UInt64 = 0_u64,
      )
      end
    end

    def as_settings : Settings
      Settings.new(
        qpack_max_table_capacity: self[Identifier::QPACK_MAX_TABLE_CAPACITY] || 0_u64,
        max_field_section_size: self[Identifier::MAX_FIELD_SECTION_SIZE] || 0_u64,
        qpack_blocked_streams: self[Identifier::QPACK_BLOCKED_STREAMS] || 0_u64,
        enable_connect_protocol: (self[Identifier::ENABLE_CONNECT_PROTOCOL] || 0_u64) == 1_u64,
        h3_datagram: (self[Identifier::H3_DATAGRAM] || 0_u64) == 1_u64,
        enable_webtransport: (self[Identifier::ENABLE_WEBTRANSPORT] || 0_u64) == 1_u64,
        webtransport_max_sessions: self[Identifier::WEBTRANSPORT_MAX_SESSIONS] || 0_u64
      )
    end

    def qpack_max_table_capacity=(value : UInt64)
      self[Identifier::QPACK_MAX_TABLE_CAPACITY] = value
    end

    def max_field_section_size=(value : UInt64)
      self[Identifier::MAX_FIELD_SECTION_SIZE] = value
    end

    def qpack_blocked_streams=(value : UInt64)
      self[Identifier::QPACK_BLOCKED_STREAMS] = value
    end

    def enable_connect_protocol=(value : Bool)
      self[Identifier::ENABLE_CONNECT_PROTOCOL] = value ? 1_u64 : 0_u64
    end

    def h3_datagram=(value : Bool)
      self[Identifier::H3_DATAGRAM] = value ? 1_u64 : 0_u64
    end

    def enable_webtransport=(value : Bool)
      self[Identifier::ENABLE_WEBTRANSPORT] = value ? 1_u64 : 0_u64
    end

    def webtransport_max_sessions=(value : UInt64)
      self[Identifier::WEBTRANSPORT_MAX_SESSIONS] = value
    end
  end
end
