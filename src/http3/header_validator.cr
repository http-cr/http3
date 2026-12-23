require "http/headers"
require "log"

module HTTP3
  # Header Validator
  #
  # Validates HTTP headers according to RFC 9114 Section 4.1 and 4.2
  # Ensures compliance with HTTP/3 header field requirements
  module HeaderValidator
    Log = ::Log.for("http3.header_validator")

    # Connection-specific headers that MUST NOT be present in HTTP/3
    # RFC 9114 Section 4.2 - HTTP Fields
    CONNECTION_SPECIFIC_HEADERS = [
      "connection",
      "keep-alive",
      "proxy-connection",
      "transfer-encoding",
      "upgrade",
    ]

    # Valid characters in field names (RFC 9110 Section 5.1)
    # Field names in HTTP/3 must be lowercase (RFC 9114 Section 4.2)
    # tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*" / "+" / "-" / "." /
    #         "^" / "_" / "`" / "|" / "~" / DIGIT / ALPHA (lowercase in HTTP/3)
    VALID_FIELD_NAME_CHARS = /^[:a-z0-9!#$%&'*+\-.^_`|~]+$/

    VALID_REQUEST_PSEUDO_HEADERS = [":method", ":scheme", ":authority", ":path", ":protocol"]

    # Validate request headers
    # RFC 9114 Section 4.1.1 - Request Pseudo-Header Fields
    # RFC 9220 - Extended CONNECT support
    def self.validate_request_headers(headers : HTTP::Headers, enable_connect_protocol : Bool = false)
      validate_field_names(headers)
      pseudo_headers = extract_and_validate_request_fields(headers)
      validate_request_pseudo_headers(pseudo_headers, enable_connect_protocol)
      validate_authority_and_host(pseudo_headers, headers)
    end

    private def self.validate_field_names(headers : HTTP::Headers)
      headers.each do |name, _values|
        if name != name.downcase
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Field name must be lowercase: #{name}"
          )
        end

        unless name =~ VALID_FIELD_NAME_CHARS
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Field name contains invalid characters: #{name}"
          )
        end
      end
    end

    private def self.extract_and_validate_request_fields(headers : HTTP::Headers) : Hash(String, String)
      pseudo_headers = {} of String => String
      regular_headers_started = false

      headers.each do |name, values|
        if name.starts_with?(':')
          if regular_headers_started
            Log.debug { "MESSAGE_ERROR: Pseudo-header #{name} after regular headers" }
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Pseudo-header fields must precede regular header fields"
            )
          end

          if values.size > 1
            Log.debug { "MESSAGE_ERROR: Duplicate pseudo-header #{name} (#{values.size} values)" }
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Pseudo-header #{name} has multiple values"
            )
          end

          pseudo_headers[name] = values.first
        else
          regular_headers_started = true
          validate_regular_request_header(name, values)
        end
      end

      pseudo_headers
    end

    private def self.validate_regular_request_header(name : String, values : Array(String))
      if CONNECTION_SPECIFIC_HEADERS.includes?(name.downcase)
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Connection-specific header not allowed: #{name}"
        )
      end

      return unless name.downcase == "te"

      values.each do |value|
        unless value.downcase.strip == "trailers"
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "TE header field may only contain 'trailers'"
          )
        end
      end
    end

    private def self.validate_request_pseudo_headers(pseudo_headers : Hash(String, String), enable_connect_protocol : Bool)
      method = pseudo_headers[":method"]?
      unless method
        Log.debug { "MESSAGE_ERROR: Missing required :method pseudo-header" }
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Request missing required :method pseudo-header"
        )
      end

      if method.upcase == "CONNECT"
        validate_connect_pseudo_headers(pseudo_headers, enable_connect_protocol)
      else
        validate_non_connect_pseudo_headers(pseudo_headers)
      end

      pseudo_headers.each_key do |name|
        unless VALID_REQUEST_PSEUDO_HEADERS.includes?(name)
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Unknown pseudo-header field: #{name}"
          )
        end
      end
    end

    private def self.validate_connect_pseudo_headers(pseudo_headers : Hash(String, String), enable_connect_protocol : Bool)
      if pseudo_headers[":protocol"]?
        unless enable_connect_protocol
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Extended CONNECT (:protocol) not enabled on this connection"
          )
        end
        require_pseudo_header(pseudo_headers, ":scheme", "Extended CONNECT request must include :scheme pseudo-header")
        require_pseudo_header(pseudo_headers, ":path", "Extended CONNECT request must include :path pseudo-header")
        require_pseudo_header(pseudo_headers, ":authority", "Extended CONNECT request must include :authority pseudo-header")
        if pseudo_headers[":path"].empty?
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, ":path pseudo-header must not be empty")
        end
      else
        if pseudo_headers.has_key?(":scheme")
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "CONNECT request must not include :scheme pseudo-header")
        end
        if pseudo_headers.has_key?(":path")
          raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, "CONNECT request must not include :path pseudo-header")
        end
        require_pseudo_header(pseudo_headers, ":authority", "CONNECT request must include :authority pseudo-header")
      end
    end

    private def self.validate_non_connect_pseudo_headers(pseudo_headers : Hash(String, String))
      require_pseudo_header(pseudo_headers, ":scheme", "Request missing required :scheme pseudo-header")
      require_pseudo_header(pseudo_headers, ":path", "Request missing required :path pseudo-header")
      if pseudo_headers[":path"].empty?
        raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, ":path pseudo-header must not be empty")
      end
    end

    private def self.require_pseudo_header(pseudo_headers : Hash(String, String), name : String, message : String)
      unless pseudo_headers.has_key?(name)
        raise HTTP3::Exception.new(HTTP3::Error::MESSAGE_ERROR, message)
      end
    end

    private def self.validate_authority_and_host(pseudo_headers : Hash(String, String), headers : HTTP::Headers)
      if authority = pseudo_headers[":authority"]?
        if (host = headers["host"]?) && authority != host
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            ":authority (#{authority}) and Host (#{host}) header must match"
          )
        end
      end

      scheme = pseudo_headers[":scheme"]?
      if scheme && (scheme == "http" || scheme == "https")
        unless pseudo_headers.has_key?(":authority") || headers.has_key?("host")
          Log.debug { "MESSAGE_ERROR: Missing :authority pseudo-header and Host header for #{scheme} scheme" }
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Request with #{scheme} scheme must include either :authority pseudo-header or Host header"
          )
        end
      end
    end

    # Validate response headers
    # RFC 9114 Section 4.1.2 - Response Pseudo-Header Fields
    def self.validate_response_headers(headers : HTTP::Headers)
      # Check for uppercase field names (RFC 9114 Section 4.2)
      # and invalid characters (RFC 9110 Section 5.1)
      headers.each do |name, _values|
        if name != name.downcase
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Field name must be lowercase: #{name}"
          )
        end

        # Validate field name contains only valid characters
        unless name =~ VALID_FIELD_NAME_CHARS
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Field name contains invalid characters: #{name}"
          )
        end
      end

      # Collect pseudo-headers and regular headers
      pseudo_headers = {} of String => String
      regular_headers_started = false
      status_count = 0

      headers.each do |name, values|
        if name.starts_with?(':')
          # Pseudo-header
          if regular_headers_started
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Pseudo-header fields must precede regular header fields"
            )
          end

          # Only :status is allowed in responses
          unless name == ":status"
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Unknown response pseudo-header: #{name}"
            )
          end

          # Only one value allowed
          if values.size > 1
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Pseudo-header #{name} has multiple values"
            )
          end

          status_count += 1
          pseudo_headers[name] = values.first
        else
          regular_headers_started = true

          # Check for connection-specific headers
          if CONNECTION_SPECIFIC_HEADERS.includes?(name.downcase)
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Connection-specific header not allowed: #{name}"
            )
          end
        end
      end

      # Response MUST include exactly one :status pseudo-header
      if status_count != 1
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Response must include exactly one :status pseudo-header"
        )
      end

      # Validate status code is 3-digit number
      status = pseudo_headers[":status"]
      unless status =~ /^\d{3}$/
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Invalid status code: #{status}"
        )
      end
    end

    # Validate Content-Length against actual body size
    # RFC 9114 Section 4.1.2 - Content-Length must match DATA frame total
    def self.validate_content_length(headers : HTTP::Headers, actual_size : UInt64)
      content_length_values = headers.get?("Content-Length")
      return unless content_length_values

      # RFC 9110 Section 8.6: If multiple Content-Length headers are present,
      # they must all have the same value, otherwise it's a protocol error
      if content_length_values.size > 1
        first_value = content_length_values[0]
        content_length_values.each do |value|
          if value != first_value
            raise HTTP3::Exception.new(
              HTTP3::Error::MESSAGE_ERROR,
              "Multiple Content-Length headers with different values: #{content_length_values.inspect}"
            )
          end
        end
      end

      content_length_header = content_length_values[0]

      # Parse Content-Length
      begin
        content_length = content_length_header.to_u64
      rescue
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Invalid Content-Length: #{content_length_header}"
        )
      end

      # Verify it matches actual size
      if content_length != actual_size
        raise HTTP3::Exception.new(
          HTTP3::Error::MESSAGE_ERROR,
          "Content-Length (#{content_length}) does not match actual size (#{actual_size})"
        )
      end
    end

    # Validate trailer headers (HTTP/3 trailers)
    # RFC 9110 Section 6.5: Trailers are header fields sent after the message content
    # RFC 9114 Section 4.1: Trailers are sent in a HEADERS frame with END_STREAM flag
    def self.validate_trailer_headers(headers : HTTP::Headers)
      # Check for uppercase field names and invalid characters
      headers.each do |name, _values|
        if name != name.downcase
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Trailer field name must be lowercase: #{name}"
          )
        end

        # Validate field name contains only valid characters
        unless name =~ VALID_FIELD_NAME_CHARS
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Trailer field name contains invalid characters: #{name}"
          )
        end
      end

      # RFC 9110 Section 6.5.1: Trailers MUST NOT contain pseudo-headers
      headers.each do |name, _values|
        if name.starts_with?(':')
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Trailer section must not contain pseudo-headers: #{name}"
          )
        end
      end

      # RFC 9110 Section 6.5.1: Certain headers are forbidden in trailers
      forbidden_in_trailers = [
        "transfer-encoding",
        "content-length",
        "host",
        "cache-control",
        "max-forwards",
        "te",
        "authorization",
        "set-cookie",
        "content-encoding",
        "content-type",
        "content-range",
        "trailer",
      ]

      headers.each do |name, _values|
        if forbidden_in_trailers.includes?(name.downcase)
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Header field not allowed in trailers: #{name}"
          )
        end

        # Check for connection-specific headers (also forbidden in trailers)
        if CONNECTION_SPECIFIC_HEADERS.includes?(name.downcase)
          raise HTTP3::Exception.new(
            HTTP3::Error::MESSAGE_ERROR,
            "Connection-specific header not allowed in trailers: #{name}"
          )
        end
      end
    end
  end
end
