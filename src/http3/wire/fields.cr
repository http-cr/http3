module HTTP3
  # :nodoc:
  #
  # Converts between the fields of a HEADERS frame and `HTTP::Headers`, and checks
  # them. Everything that is wrong with a message is a `StreamError`.
  module Fields
    # Fields about an HTTP/1.1 connection (RFC 9114 section 4.2).
    CONNECTION_SPECIFIC = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade"}

    # Names that decide where messages end or go. `HTTP::Headers` does not
    # distinguish `_` from `-`, so there must be no other way to write them.
    private AMBIGUOUS = CONNECTION_SPECIFIC.to_a.select(&.includes?('-')).map(&.tr("-", "_")) << "content_length"

    # Returns the headers without the pseudo-headers, which are passed to the
    # block.
    def self.parse(fields : QPACK::Headers, & : String, String ->) : HTTP::Headers
      headers = HTTP::Headers.new
      cookies = nil
      regular = false
      fields.each do |name, value|
        if name.starts_with?(':')
          raise malformed("Pseudo-header #{name} after other headers") if regular
          raise malformed("Invalid value of #{name}") unless headers.valid_value?(value)
          yield name, value
          next
        end
        regular = true
        check(headers, name, value)
        if name == "cookie"
          # Clients may split it for better compression.
          cookies = cookies ? "#{cookies}; #{value}" : value
        else
          headers.add(name, value)
        end
      end
      headers["cookie"] = cookies if cookies
      headers
    end

    # Returns the headers, which must not contain pseudo-headers.
    def self.parse_trailers(fields : QPACK::Headers) : HTTP::Headers
      parse(fields) { |name, _| raise malformed("Pseudo-header #{name} in trailers") }
    end

    private def self.check(headers, name, value) : Nil
      raise malformed("Invalid header name #{name.inspect}") if !headers.valid_name?(name) || name.each_byte.any? { |byte| 0x41 <= byte <= 0x5a }
      raise malformed("Invalid value of header #{name}") if !headers.valid_value?(value) || padded?(value)
      raise malformed("Forbidden header #{name}") if name.in?(CONNECTION_SPECIFIC) || name.in?(AMBIGUOUS)
      raise malformed("Invalid value of header te") if name == "te" && value.compare("trailers", case_insensitive: true) != 0
    end

    private def self.padded?(value) : Bool
      return false if value.empty?
      value.byte_at(0).unsafe_chr.in?(' ', '\t') || value.byte_at(value.bytesize - 1).unsafe_chr.in?(' ', '\t')
    end

    # The size of the content that the headers announce.
    def self.content_length(headers : HTTP::Headers) : UInt64?
      return unless values = headers.get?("content-length")
      value = values[0]
      size = value.to_u64? if value.each_byte.all? { |byte| 0x30 <= byte <= 0x39 }
      raise malformed("Invalid content-length: #{value.inspect}") if size.nil? || size > Int64::MAX || values.any? { |other| other != value }
      size
    end

    # The names of fields that must not be put into any table.
    def self.never_indexed(fields : QPACK::Headers) : Array(String)
      names = [] of String
      fields.each_field { |field| names << field.name if field.never_index? }
      names
    end

    # Adds *headers*, except those that only make sense for HTTP/1.1, and *except*.
    # Raises `ArgumentError` if there are others that cannot be sent.
    def self.append(fields : QPACK::Headers, headers : HTTP::Headers, *, except : String? = nil,
                    never_indexed : Set(String) = Set(String).new) : Nil
      headers.each do |name, values|
        name = name.downcase
        next if name.in?(CONNECTION_SPECIFIC) || name == except
        next if name == "te" && values != ["trailers"]
        raise ArgumentError.new("Invalid header name: #{name.inspect}") unless headers.valid_name?(name)
        never_index = never_indexed.includes?(name)
        values.each { |value| fields.add(name, value.strip(" \t"), never_index: never_index) }
      end
    end

    def self.malformed(message : String) : StreamError
      StreamError.new(ErrorCode::MessageError, message)
    end
  end
end
