require "./frame"

module HTTP3
  # HTTP/3 `DATA` frame (RFC 9114 Section 7.2.1).
  #
  # Carries arbitrary HTTP request or response message body bytes on a
  # bidirectional request stream or unidirectional push stream.
  #
  # ```
  # frame = HTTP3::DataFrame.new("hello".to_slice)
  # wire = frame.encode
  # _, len, payload_io = HTTP3::Frame.decode_header(IO::Memory.new(wire))
  # decoded = HTTP3::DataFrame.decode(payload_io, len)
  # String.new(decoded.data) # => "hello"
  # ```
  class DataFrame < Frame
    # The raw HTTP message body bytes carried by this frame.
    #
    # ```
    # frame = HTTP3::DataFrame.new("body".to_slice)
    # String.new(frame.data) # => "body"
    # ```
    getter data : Bytes

    # Creates a new `DataFrame` containing `data`.
    #
    # ```
    # frame = HTTP3::DataFrame.new("chunk".to_slice)
    # ```
    def initialize(@data : Bytes)
    end

    # Returns `FrameType::DATA`.
    #
    # ```
    # HTTP3::DataFrame.new(Bytes.empty).type # => HTTP3::FrameType::DATA
    # ```
    def type : FrameType
      FrameType::DATA
    end

    # Encodes this `DATA` frame directly into `io`.
    #
    # ```
    # io = IO::Memory.new
    # HTTP3::DataFrame.new("hi".to_slice).encode(io)
    # io.to_slice # => Bytes[0x00, 0x02, 0x68, 0x69]
    # ```
    def encode(io : IO) : Nil
      VarInt.encode(io, FrameType::DATA.to_u64)
      VarInt.encode(io, @data.size.to_u64)
      io.write(@data)
    end

    protected def encode_payload(io : IO) : Nil
      io.write(@data)
    end

    # Decodes a `DataFrame` of `length` bytes from `payload_io`.
    #
    # ```
    # frame = HTTP3::DataFrame.decode(IO::Memory.new("ok".to_slice), 2_u64)
    # String.new(frame.data) # => "ok"
    # ```
    def self.decode(payload_io : IO, length : UInt64) : DataFrame
      Frame.validate_length(length)
      data = Bytes.new(length.to_i32)
      payload_io.read_fully(data) if length > 0
      DataFrame.new(data)
    end
  end
end
