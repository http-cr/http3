require "../spec_helper"

describe HTTP3::HeaderValidator do
  describe ".validate_request_headers" do
    it "accepts valid request headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      headers["user-agent"] = "test"

      HTTP3::HeaderValidator.validate_request_headers(headers)
    end

    it "rejects uppercase field names" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers["User-Agent"] = "test"

      expect_raises(HTTP3::Exception, /must be lowercase/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects pseudo-headers after regular headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers["user-agent"] = "test"
      headers[":scheme"] = "https" # Pseudo-header after regular header
      headers[":path"] = "/"

      expect_raises(HTTP3::Exception, /must precede regular header/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "requires :method pseudo-header" do
      headers = HTTP::Headers.new
      headers[":scheme"] = "https"
      headers[":path"] = "/"

      expect_raises(HTTP3::Exception, /missing required :method/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "requires :scheme pseudo-header for non-CONNECT requests" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":path"] = "/"

      expect_raises(HTTP3::Exception, /missing required :scheme/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "requires :path pseudo-header for non-CONNECT requests" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"

      expect_raises(HTTP3::Exception, /missing required :path/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects empty :path" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = ""

      expect_raises(HTTP3::Exception, /:path.*must not be empty/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects connection-specific headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers["connection"] = "keep-alive"

      expect_raises(HTTP3::Exception, /Connection-specific header/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects transfer-encoding header" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers["transfer-encoding"] = "chunked"

      expect_raises(HTTP3::Exception, /Connection-specific header/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "allows TE: trailers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":authority"] = "example.com"
      headers[":path"] = "/"
      headers["te"] = "trailers"

      HTTP3::HeaderValidator.validate_request_headers(headers)
    end

    it "rejects TE with values other than trailers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers["te"] = "deflate"

      expect_raises(HTTP3::Exception, /TE.*may only contain 'trailers'/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    describe "CONNECT requests" do
      it "accepts valid CONNECT request" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":authority"] = "example.com:443"

        HTTP3::HeaderValidator.validate_request_headers(headers)
      end

      it "rejects CONNECT with :scheme" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":scheme"] = "https"
        headers[":authority"] = "example.com:443"

        expect_raises(HTTP3::Exception, /CONNECT.*must not include :scheme/) do
          HTTP3::HeaderValidator.validate_request_headers(headers)
        end
      end

      it "rejects CONNECT with :path" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":path"] = "/"
        headers[":authority"] = "example.com:443"

        expect_raises(HTTP3::Exception, /CONNECT.*must not include :path/) do
          HTTP3::HeaderValidator.validate_request_headers(headers)
        end
      end

      it "requires :authority for CONNECT" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"

        expect_raises(HTTP3::Exception, /CONNECT.*must include :authority/) do
          HTTP3::HeaderValidator.validate_request_headers(headers)
        end
      end
    end

    describe "Extended CONNECT (RFC 9220)" do
      it "accepts valid Extended CONNECT request when enabled" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":scheme"] = "https"
        headers[":path"] = "/ws"
        headers[":authority"] = "example.com"

        HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: true)
      end

      it "rejects Extended CONNECT when not enabled" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":scheme"] = "https"
        headers[":path"] = "/ws"
        headers[":authority"] = "example.com"

        expect_raises(HTTP3::Exception, /Extended CONNECT.*not enabled/) do
          HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: false)
        end
      end

      it "requires :scheme for Extended CONNECT" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":path"] = "/ws"
        headers[":authority"] = "example.com"

        expect_raises(HTTP3::Exception, /Extended CONNECT.*must include :scheme/) do
          HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: true)
        end
      end

      it "requires :path for Extended CONNECT" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":scheme"] = "https"
        headers[":authority"] = "example.com"

        expect_raises(HTTP3::Exception, /Extended CONNECT.*must include :path/) do
          HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: true)
        end
      end

      it "requires :authority for Extended CONNECT" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":scheme"] = "https"
        headers[":path"] = "/ws"

        expect_raises(HTTP3::Exception, /Extended CONNECT.*must include :authority/) do
          HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: true)
        end
      end

      it "rejects empty :path for Extended CONNECT" do
        headers = HTTP::Headers.new
        headers[":method"] = "CONNECT"
        headers[":protocol"] = "websocket"
        headers[":scheme"] = "https"
        headers[":path"] = ""
        headers[":authority"] = "example.com"

        expect_raises(HTTP3::Exception, /:path.*must not be empty/) do
          HTTP3::HeaderValidator.validate_request_headers(headers, enable_connect_protocol: true)
        end
      end
    end

    it "rejects unknown pseudo-headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":unknown"] = "value"

      expect_raises(HTTP3::Exception, /Unknown pseudo-header/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects multiple values for pseudo-headers" do
      headers = HTTP::Headers.new
      headers.add(":method", "GET")
      headers.add(":method", "POST")
      headers[":scheme"] = "https"
      headers[":path"] = "/"

      expect_raises(HTTP3::Exception, /multiple values/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "rejects mismatched :authority and Host headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      headers["host"] = "different.com"

      expect_raises(HTTP3::Exception, /:authority.*Host.*must match/) do
        HTTP3::HeaderValidator.validate_request_headers(headers)
      end
    end

    it "accepts matching :authority and Host headers" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"
      headers["host"] = "example.com"

      # Should not raise
      HTTP3::HeaderValidator.validate_request_headers(headers)
    end

    it "accepts :authority without Host header" do
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = "/"
      headers[":authority"] = "example.com"

      # Should not raise
      HTTP3::HeaderValidator.validate_request_headers(headers)
    end
  end

  describe ".validate_response_headers" do
    it "accepts valid response headers" do
      headers = HTTP::Headers.new
      headers[":status"] = "200"
      headers["content-type"] = "text/plain"

      HTTP3::HeaderValidator.validate_response_headers(headers)
    end

    it "rejects uppercase field names" do
      headers = HTTP::Headers.new
      headers[":status"] = "200"
      headers["Content-Type"] = "text/plain"

      expect_raises(HTTP3::Exception, /must be lowercase/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects pseudo-headers after regular headers" do
      headers = HTTP::Headers.new
      headers["content-type"] = "text/plain"
      headers[":status"] = "200" # Pseudo-header after regular header

      expect_raises(HTTP3::Exception, /must precede regular header/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "requires exactly one :status pseudo-header" do
      headers = HTTP::Headers.new
      headers["content-type"] = "text/plain"

      expect_raises(HTTP3::Exception, /must include exactly one :status/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects multiple :status pseudo-headers" do
      headers = HTTP::Headers.new
      headers.add(":status", "200")
      headers.add(":status", "404")

      expect_raises(HTTP3::Exception, /multiple values|must include exactly one :status/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects invalid status code format" do
      headers = HTTP::Headers.new
      headers[":status"] = "OK"

      expect_raises(HTTP3::Exception, /Invalid status code/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects non-3-digit status codes" do
      headers = HTTP::Headers.new
      headers[":status"] = "20"

      expect_raises(HTTP3::Exception, /Invalid status code/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects unknown pseudo-headers in responses" do
      headers = HTTP::Headers.new
      headers[":status"] = "200"
      headers[":method"] = "GET"

      expect_raises(HTTP3::Exception, /Unknown response pseudo-header/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end

    it "rejects connection-specific headers" do
      headers = HTTP::Headers.new
      headers[":status"] = "200"
      headers["connection"] = "close"

      expect_raises(HTTP3::Exception, /Connection-specific header/) do
        HTTP3::HeaderValidator.validate_response_headers(headers)
      end
    end
  end

  describe ".validate_content_length" do
    it "accepts matching Content-Length" do
      headers = HTTP::Headers.new
      headers["content-length"] = "5"

      HTTP3::HeaderValidator.validate_content_length(headers, 5_u64)
    end

    it "rejects mismatched Content-Length" do
      headers = HTTP::Headers.new
      headers["content-length"] = "10"

      expect_raises(HTTP3::Exception, /does not match actual size/) do
        HTTP3::HeaderValidator.validate_content_length(headers, 5_u64)
      end
    end

    it "accepts missing Content-Length" do
      headers = HTTP::Headers.new

      # Should not raise
      HTTP3::HeaderValidator.validate_content_length(headers, 5_u64)
    end

    it "rejects invalid Content-Length format" do
      headers = HTTP::Headers.new
      headers["content-length"] = "invalid"

      expect_raises(HTTP3::Exception, /Invalid Content-Length/) do
        HTTP3::HeaderValidator.validate_content_length(headers, 5_u64)
      end
    end
  end
end
