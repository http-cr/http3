module HTTP3
  # The error codes of HTTP/3 (RFC 9114 section 8.1), QPACK (RFC 9204 section 6)
  # and HTTP datagrams (RFC 9297 section 5.2), which reset streams and close
  # connections.
  enum ErrorCode : UInt64
    DatagramError            =  0x33
    NoError                  = 0x100
    GeneralProtocolError     = 0x101
    InternalError            = 0x102
    StreamCreationError      = 0x103
    ClosedCriticalStream     = 0x104
    FrameUnexpected          = 0x105
    FrameError               = 0x106
    ExcessiveLoad            = 0x107
    IdError                  = 0x108
    SettingsError            = 0x109
    MissingSettings          = 0x10a
    RequestRejected          = 0x10b
    RequestCancelled         = 0x10c
    RequestIncomplete        = 0x10d
    MessageError             = 0x10e
    ConnectError             = 0x10f
    VersionFallback          = 0x110
    QpackDecompressionFailed = 0x200
    QpackEncoderStreamError  = 0x201
    QpackDecoderStreamError  = 0x202
  end
end
