module HTTP3
  # How urgent a response is (RFC 9218). Clients say so in the `Priority` header,
  # and can change their mind later. The server sends more urgent responses first.
  #
  # ```
  # HTTP3::Priority.parse("u=1, i") # => HTTP3::Priority.new(1, incremental: true)
  # HTTP3::Priority.new(1).to_s     # => "u=1"
  # ```
  struct Priority
    # From 0, which goes first, to 7.
    getter urgency : Int32

    # Whether part of the response is of use, so that it should share the
    # connection with others of the same urgency. Otherwise they are sent one after
    # the other.
    getter? incremental : Bool

    def initialize(@urgency : Int32 = 3, *, @incremental : Bool = false)
      raise ArgumentError.new("Urgency out of range: #{@urgency}") unless 0 <= @urgency <= 7
    end

    # Parses the value of a `Priority` header. What is missing, or not
    # understood, is taken from *default*.
    def self.parse(value : String, default : Priority = Priority.new) : Priority
      urgency, incremental = default.urgency, default.incremental?
      value.split(',') do |member|
        case member.partition(';')[0].strip
        when /\Au=([0-7])\z/ then urgency = $1.to_i
        when "i", "i=?1"     then incremental = true
        when "i=?0"          then incremental = false
        end
      end
      new(urgency, incremental: incremental)
    end

    # The value for a `Priority` header, without defaults.
    def to_s(io : IO) : Nil
      io << "u=" << @urgency unless @urgency == 3
      return unless incremental?
      io << ", " unless @urgency == 3
      io << 'i'
    end

    # :nodoc:
    def to_quic : QUIC::Priority
      QUIC::Priority.new(@urgency, incremental: incremental?)
    end
  end
end
