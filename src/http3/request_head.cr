module HTTP3
  # What a request begins with. The parts that HTTP/3 sends as pseudo-headers,
  # like `:method`, are kept apart from the `#headers`.
  class RequestHead
    include NeverIndexed

    getter method : String
    # Nil only for CONNECT without `#protocol`.
    getter scheme : String?
    # The host and port the request is for.
    getter authority : String
    # The path and query. Nil only for CONNECT without `#protocol`.
    getter path : String?
    # What to speak on the stream, for extended CONNECT (RFC 9220).
    getter protocol : String?
    getter headers : HTTP::Headers

    def initialize(@method : String, *, @authority : String, @path : String? = nil, @scheme : String? = nil,
                   @protocol : String? = nil, @headers : HTTP::Headers = HTTP::Headers.new)
    end

    # Raises `StreamError` if the request is malformed (RFC 9114 section 4.3.1).
    #
    # :nodoc:
    def self.parse(fields : QPACK::Headers, *, extended_connect : Bool) : RequestHead
      method = scheme = authority = path = protocol = nil
      headers = Fields.parse(fields) do |name, value|
        {% for name in %w(method scheme authority path protocol) %}
          if name == {{ ":#{name.id}" }}{% if name == "protocol" %} && extended_connect{% end %}
            raise Fields.malformed("Pseudo-header #{name} is given twice") if {{ name.id }}
            next {{ name.id }} = value
          end
        {% end %}
        raise Fields.malformed("Unknown pseudo-header #{name}")
      end
      raise Fields.malformed("Request without valid :method") unless method && HTTP.valid_token?(method)

      if method == "CONNECT" && protocol.nil?
        raise Fields.malformed("CONNECT with :scheme or :path") if scheme || path
      else
        raise Fields.malformed("#{method} with :protocol") if protocol && method != "CONNECT"
        raise Fields.malformed("Request without valid :scheme") unless scheme && HTTP.valid_token?(scheme)
        raise Fields.malformed("Request without valid :path") unless path && valid_path?(path, method)
      end
      raise Fields.malformed("Invalid :protocol") if protocol && !HTTP.valid_token?(protocol)
      head = new(method, authority: complete_authority(authority, headers), path: path, scheme: scheme, protocol: protocol, headers: headers)
      head.never_index(Fields.never_indexed(fields))
      head
    end

    # Handlers do not look at the scheme, so there are no exceptions for others.
    private def self.valid_path?(path, method) : Bool
      return false if path.each_byte.any? { |byte| !(0x21 <= byte <= 0x7e) }
      path.starts_with?('/') || (path == "*" && method == "OPTIONS")
    end

    # Handlers expect the authority in the Host header.
    private def self.complete_authority(authority, headers) : String
      hosts = headers.get?("host")
      raise Fields.malformed("Several host headers") if hosts && hosts.size > 1
      host = hosts.try(&.first)
      raise Fields.malformed("Host differs from :authority") if host && authority && host != authority
      authority ||= host
      raise Fields.malformed("Request without valid authority") unless authority && valid_authority?(authority)
      headers["Host"] = authority unless host
      authority
    end

    private def self.valid_authority?(authority) : Bool
      !authority.empty? && authority.each_char.all? do |char|
        char.ascii_alphanumeric? || char.in?('-', '.', '_', '~', '%', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '[', ']')
      end
    end

    # :nodoc:
    def to_fields : QPACK::Headers
      fields = QPACK::Headers.new
      fields.add(":method", @method)
      @scheme.try { |scheme| fields.add(":scheme", scheme) }
      fields.add(":authority", @authority)
      @path.try { |path| fields.add(":path", path) }
      @protocol.try { |protocol| fields.add(":protocol", protocol) }
      Fields.append(fields, @headers, except: "host", never_indexed: never_indexed)
      fields
    end

    # Whether handling the request twice should do no harm (RFC 9110 section 9.2.1).
    def safe? : Bool
      RequestHead.safe?(@method)
    end

    # :nodoc:
    def self.safe?(method : String) : Bool
      method.in?("GET", "HEAD", "OPTIONS", "TRACE")
    end

    # The size of the body, if the client announced it.
    def content_length : UInt64?
      Fields.content_length(@headers)
    end
  end
end
