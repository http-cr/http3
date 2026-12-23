module HTTP3
  # HTTP/3 frame type identifiers defined in RFC 9114 Section 7.2, RFC 9218,
  # and RFC 9412.
  #
  # Reserved HTTP/2 frame types (`0x02`, `0x06`, `0x08`, `0x09`) are forbidden
  # in HTTP/3. Unknown extension frame types MUST be ignored per RFC 9114 Section 9.
  #
  # ```
  # HTTP3::FrameType::HEADERS.to_u64  # => 0x01_u64
  # HTTP3::FrameType::SETTINGS.to_u64 # => 0x04_u64
  # ```
  enum FrameType : UInt64
    # `DATA` frame (`0x00`, RFC 9114 Section 7.2.1): carries HTTP message body bytes.
    DATA = 0x00

    # `HEADERS` frame (`0x01`, RFC 9114 Section 7.2.2): carries a QPACK-encoded field section.
    HEADERS = 0x01

    # `CANCEL_PUSH` frame (`0x03`, RFC 9114 Section 7.2.3): requests cancellation of a server push.
    CANCEL_PUSH = 0x03

    # `SETTINGS` frame (`0x04`, RFC 9114 Section 7.2.4): conveys connection configuration parameters.
    SETTINGS = 0x04

    # `PUSH_PROMISE` frame (`0x05`, RFC 9114 Section 7.2.5): announces a promised server push.
    PUSH_PROMISE = 0x05

    # `GOAWAY` frame (`0x07`, RFC 9114 Section 7.2.6): initiates graceful connection shutdown.
    GOAWAY = 0x07

    # `ORIGIN` frame (`0x0C`, RFC 9412): advertises origins served by this connection.
    ORIGIN = 0x0C

    # `MAX_PUSH_ID` frame (`0x0D`, RFC 9114 Section 7.2.7): sets the maximum allowed push ID.
    MAX_PUSH_ID = 0x0D

    # `PRIORITY_UPDATE` frame (`0x0F`, RFC 9218 Section 7.1): updates request stream priority.
    PRIORITY_UPDATE = 0x0F

    # `PUSH_PRIORITY_UPDATE` frame (`0x10`, RFC 9218 Section 7.1): updates push stream priority.
    PUSH_PRIORITY_UPDATE = 0x10

    # Returns the underlying `UInt64` wire value of this frame type.
    #
    # ```
    # HTTP3::FrameType::GOAWAY.to_u64 # => 0x07_u64
    # ```
    def to_u64 : UInt64
      value.to_u64
    end
  end
end
