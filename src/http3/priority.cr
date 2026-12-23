module HTTP3
  # HTTP/3 Extensible Priority parameters (RFC 9218).
  #
  # Represents the priority of an HTTP/3 request or push stream using two
  # parameters:
  # - `urgency`: `0..7`, where `0` is highest priority and `7` is lowest (default: `3`).
  # - `incremental`: whether the resource can be processed incrementally as bytes arrive (default: `false`).
  #
  # ```
  # priority = HTTP3::Priority.new(urgency: 1_u8, incremental: true)
  # priority.to_s # => "u=1, i"
  #
  # parsed = HTTP3::Priority.parse("u=5, i")
  # parsed.urgency     # => 5_u8
  # parsed.incremental # => true
  # ```
  struct Priority
    # Urgency level in the range `0..7` (`0` = highest, `7` = lowest, `3` = default).
    #
    # ```
    # priority = HTTP3::Priority.new
    # priority.urgency # => 3_u8
    # ```
    property urgency : UInt8

    # Whether the resource should be delivered incrementally.
    #
    # ```
    # priority = HTTP3::Priority.new(incremental: true)
    # priority.incremental # => true
    # ```
    # ameba:disable Naming/QueryBoolMethods
    property incremental : Bool

    # Creates a new `Priority` with the given `urgency` (`0..7`) and `incremental` flag.
    #
    # Raises `ArgumentError` if `urgency` is greater than `7`.
    #
    # ```
    # priority = HTTP3::Priority.new(0_u8, true)
    # priority.urgency # => 0_u8
    # ```
    def initialize(@urgency : UInt8 = 3_u8, @incremental : Bool = false)
      # Validate urgency is in range 0-7
      if @urgency > 7
        raise ArgumentError.new("Urgency must be between 0 and 7, got #{@urgency}")
      end
    end

    # Parses an RFC 9218 `Priority` HTTP header field value into a `Priority`.
    #
    # Supports `u=<0..7>`, `i`, `i=?1`, and `i=?0`. Raises `ArgumentError` if
    # the urgency value is outside `0..7`.
    #
    # ```
    # HTTP3::Priority.parse("u=0")       # => HTTP3::Priority(@urgency=0, @incremental=false)
    # HTTP3::Priority.parse("u=5, i")    # => HTTP3::Priority(@urgency=5, @incremental=true)
    # HTTP3::Priority.parse("i")         # => HTTP3::Priority(@urgency=3, @incremental=true)
    # HTTP3::Priority.parse("u=2, i=?1") # => HTTP3::Priority(@urgency=2, @incremental=true)
    # ```
    def self.parse(field_value : String) : Priority
      urgency = 3_u8
      incremental = false

      # Parse parameters
      field_value.split(',').each do |param|
        param = param.strip

        # Parse u=N (urgency)
        if match = param.match(/^u=(\d)$/)
          urgency_val = match[1].to_u8
          if urgency_val > 7
            raise ArgumentError.new("Urgency must be between 0 and 7, got #{urgency_val}")
          end
          urgency = urgency_val
          # Parse i, i=?1, or i=?0 (RFC 9218 Structured Field boolean)
        elsif param == "i" || param == "i=?1"
          incremental = true
        elsif param == "i=?0"
          incremental = false
        end
      end

      Priority.new(urgency, incremental)
    end

    # Serializes this priority to an RFC 9218 `Priority` header field value.
    #
    # ```
    # HTTP3::Priority.new(2_u8, true).to_s  # => "u=2, i"
    # HTTP3::Priority.new(3_u8, false).to_s # => "u=3"
    # ```
    def to_s : String
      parts = [] of String
      parts << "u=#{@urgency}"
      parts << "i" if @incremental
      parts.join(", ")
    end
  end
end
