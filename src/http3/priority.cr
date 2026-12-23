module HTTP3
  # HTTP/3 Priority (RFC 9218)
  #
  # Represents the priority of an HTTP/3 request stream.
  # Priority is expressed using two parameters:
  # - urgency: 0-7, where 0 is highest priority and 7 is lowest (default: 3)
  # - incremental: whether the resource should be delivered incrementally (default: false)
  struct Priority
    # Urgency level (0-7)
    # 0 = highest priority, 7 = lowest priority, 3 = default
    property urgency : UInt8

    # Whether the resource should be delivered incrementally
    # ameba:disable Naming/QueryBoolMethods
    property incremental : Bool

    def initialize(@urgency : UInt8 = 3_u8, @incremental : Bool = false)
      # Validate urgency is in range 0-7
      if @urgency > 7
        raise ArgumentError.new("Urgency must be between 0 and 7, got #{@urgency}")
      end
    end

    # Parse priority from a Priority header field value
    # Format: "u=<urgency>, i" or "u=<urgency>" or "i"
    # Examples:
    #   "u=0"       -> urgency=0, incremental=false
    #   "u=5, i"    -> urgency=5, incremental=true
    #   "i"         -> urgency=3, incremental=true
    #   "u=2, i=?1" -> urgency=2, incremental=true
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

    # Convert priority to header field value format
    def to_s : String
      parts = [] of String
      parts << "u=#{@urgency}"
      parts << "i" if @incremental
      parts.join(", ")
    end
  end
end
