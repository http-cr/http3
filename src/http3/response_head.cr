module HTTP3
  # What a response begins with.
  class ResponseHead
    include NeverIndexed

    getter status : HTTP::Status
    getter headers : HTTP::Headers

    def initialize(@status : HTTP::Status, @headers : HTTP::Headers = HTTP::Headers.new)
    end

    # Raises `StreamError` if the response is malformed (RFC 9114 section 4.3.2).
    #
    # :nodoc:
    def self.parse(fields : QPACK::Headers) : ResponseHead
      status = nil
      headers = Fields.parse(fields) do |name, value|
        raise Fields.malformed("Unknown pseudo-header #{name}") unless name == ":status"
        raise Fields.malformed("Pseudo-header :status is given twice") if status
        status = value
      end
      code = status.to_i? if status && status.bytesize == 3 && status.each_char.all?(&.ascii_number?)
      # There is no way to switch protocols (RFC 9114 section 4.5).
      raise Fields.malformed("Invalid :status: #{status.inspect}") unless code && 100 <= code <= 599 && code != 101
      head = new(HTTP::Status.new(code), headers)
      head.never_index(Fields.never_indexed(fields))
      head
    end

    # :nodoc:
    def to_fields : QPACK::Headers
      code = @status.code
      raise ArgumentError.new("Status #{code} cannot be sent") unless 100 <= code <= 599 && code != 101
      fields = QPACK::Headers.new
      fields.add(":status", code.to_s)
      # RFC 9110 section 8.6.
      except = "content-length" if @status.informational? || @status.no_content?
      Fields.append(fields, @headers, except: except, never_indexed: never_indexed)
      fields
    end

    # The size of the body, if the server announced it.
    def content_length : UInt64?
      Fields.content_length(@headers)
    end
  end
end
