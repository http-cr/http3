module HTTP3
  # Frame type codes defined in RFC 9114 Section 7.2
  enum FrameType : UInt64
    DATA                 = 0x00
    HEADERS              = 0x01
    CANCEL_PUSH          = 0x03
    SETTINGS             = 0x04
    PUSH_PROMISE         = 0x05
    GOAWAY               = 0x07
    ORIGIN               = 0x0C # RFC 9412
    MAX_PUSH_ID          = 0x0D
    PRIORITY_UPDATE      = 0x0F # RFC 9218
    PUSH_PRIORITY_UPDATE = 0x10 # RFC 9218

    # Reserved frame types (MUST be ignored)
    # 0x02 (PRIORITY from HTTP/2 - deprecated)
    # 0x06 (PING from HTTP/2 - not used in HTTP/3)
    # 0x08 (WINDOW_UPDATE from HTTP/2 - not used in HTTP/3)
    # 0x09 (CONTINUATION from HTTP/2 - not used in HTTP/3)

    def to_u64 : UInt64
      value.to_u64
    end
  end
end
