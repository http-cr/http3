module HTTP3
  class SettingsFrame
    # Typed representation of decoded HTTP/3 connection settings.
    #
    # ```
    # settings = HTTP3::SettingsFrame::Settings.new(
    #   qpack_max_table_capacity: 4096_u64,
    #   enable_connect_protocol: true,
    #   h3_datagram: true
    # )
    # settings.qpack_max_table_capacity # => 4096_u64
    # ```
    class Settings
      # Maximum QPACK dynamic table capacity in bytes (`SETTINGS_QPACK_MAX_TABLE_CAPACITY`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(qpack_max_table_capacity: 4096_u64)
      # settings.qpack_max_table_capacity # => 4096_u64
      # ```
      property qpack_max_table_capacity : UInt64

      # Maximum size of an HTTP field section in bytes (`SETTINGS_MAX_FIELD_SECTION_SIZE`).
      # `0` indicates no explicit limit.
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(max_field_section_size: 16_384_u64)
      # settings.max_field_section_size # => 16_384_u64
      # ```
      property max_field_section_size : UInt64

      # Maximum number of streams that may be blocked waiting on QPACK updates (`SETTINGS_QPACK_BLOCKED_STREAMS`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(qpack_blocked_streams: 100_u64)
      # settings.qpack_blocked_streams # => 100_u64
      # ```
      property qpack_blocked_streams : UInt64

      # Whether Extended CONNECT (RFC 9220) is enabled (`SETTINGS_ENABLE_CONNECT_PROTOCOL`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(enable_connect_protocol: true)
      # settings.enable_connect_protocol # => true
      # ```
      # ameba:disable Naming/QueryBoolMethods
      property enable_connect_protocol : Bool

      # Whether HTTP/3 Datagrams (RFC 9297) are enabled (`SETTINGS_H3_DATAGRAM`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(h3_datagram: true)
      # settings.h3_datagram # => true
      # ```
      # ameba:disable Naming/QueryBoolMethods
      property h3_datagram : Bool

      # Whether WebTransport over HTTP/3 is enabled (`SETTINGS_ENABLE_WEBTRANSPORT`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(enable_webtransport: true)
      # settings.enable_webtransport # => true
      # ```
      # ameba:disable Naming/QueryBoolMethods
      property enable_webtransport : Bool

      # Maximum number of concurrent WebTransport sessions (`SETTINGS_WEBTRANSPORT_MAX_SESSIONS`).
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(webtransport_max_sessions: 4_u64)
      # settings.webtransport_max_sessions # => 4_u64
      # ```
      property webtransport_max_sessions : UInt64

      # Creates a new `Settings` instance with optional overrides for each HTTP/3 setting.
      #
      # ```
      # settings = HTTP3::SettingsFrame::Settings.new(h3_datagram: true)
      # settings.h3_datagram # => true
      # ```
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

    # Converts this `SettingsFrame`'s key-value pairs into a typed `Settings` object.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.h3_datagram = true
    # frame.as_settings.h3_datagram # => true
    # ```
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

    # Sets `SETTINGS_QPACK_MAX_TABLE_CAPACITY` on this frame.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.qpack_max_table_capacity = 4096_u64
    # ```
    def qpack_max_table_capacity=(value : UInt64)
      self[Identifier::QPACK_MAX_TABLE_CAPACITY] = value
    end

    # Sets `SETTINGS_MAX_FIELD_SECTION_SIZE` on this frame.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.max_field_section_size = 16_384_u64
    # ```
    def max_field_section_size=(value : UInt64)
      self[Identifier::MAX_FIELD_SECTION_SIZE] = value
    end

    # Sets `SETTINGS_QPACK_BLOCKED_STREAMS` on this frame.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.qpack_blocked_streams = 100_u64
    # ```
    def qpack_blocked_streams=(value : UInt64)
      self[Identifier::QPACK_BLOCKED_STREAMS] = value
    end

    # Enables or disables `SETTINGS_ENABLE_CONNECT_PROTOCOL` (`1` or `0`).
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.enable_connect_protocol = true
    # ```
    def enable_connect_protocol=(value : Bool)
      self[Identifier::ENABLE_CONNECT_PROTOCOL] = value ? 1_u64 : 0_u64
    end

    # Enables or disables `SETTINGS_H3_DATAGRAM` (`1` or `0`).
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.h3_datagram = true
    # ```
    def h3_datagram=(value : Bool)
      self[Identifier::H3_DATAGRAM] = value ? 1_u64 : 0_u64
    end

    # Enables or disables `SETTINGS_ENABLE_WEBTRANSPORT` (`1` or `0`).
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.enable_webtransport = true
    # ```
    def enable_webtransport=(value : Bool)
      self[Identifier::ENABLE_WEBTRANSPORT] = value ? 1_u64 : 0_u64
    end

    # Sets `SETTINGS_WEBTRANSPORT_MAX_SESSIONS` on this frame.
    #
    # ```
    # frame = HTTP3::SettingsFrame.new
    # frame.webtransport_max_sessions = 4_u64
    # ```
    def webtransport_max_sessions=(value : UInt64)
      self[Identifier::WEBTRANSPORT_MAX_SESSIONS] = value
    end
  end
end
