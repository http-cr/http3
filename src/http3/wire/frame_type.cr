module HTTP3
  # :nodoc:
  #
  # The types of frames (RFC 9114 section 7.2, RFC 9218 section 7.2).
  enum FrameType : UInt64
    Data        = 0x0
    Headers     = 0x1
    CancelPush  = 0x3
    Settings    = 0x4
    PushPromise = 0x5
    Goaway      = 0x7
    MaxPushId   = 0xd
    # Of HTTP/2, and never allowed.
    H2Priority           =     0x2
    H2Ping               =     0x6
    H2WindowUpdate       =     0x8
    H2Continuation       =     0x9
    PriorityUpdate       = 0xf0700
    PriorityUpdateOfPush = 0xf0701
  end
end
