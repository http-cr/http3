module HTTP3
  # :nodoc:
  #
  # The types of unidirectional streams (RFC 9114 section 6.2, RFC 9204 section
  # 4.2).
  enum StreamType : UInt64
    Control      = 0x0
    Push         = 0x1
    QpackEncoder = 0x2
    QpackDecoder = 0x3
  end
end
