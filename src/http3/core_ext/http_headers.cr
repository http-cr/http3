require "http/common"
require "http/headers"

# Core `HTTP` extensions enabling HTTP/3 version strings and pseudo-headers.
#
# ```
# HTTP.validate_version("HTTP/3") # => "HTTP/3"
# ```
module HTTP
  # Extends `HTTP.validate_version` to accept `"HTTP/3"` and `"HTTP/3.0"` in
  # addition to standard HTTP/1.x and HTTP/2 versions.
  #
  # ```
  # HTTP.validate_version("HTTP/3")   # => "HTTP/3"
  # HTTP.validate_version("HTTP/3.0") # => "HTTP/3.0"
  # ```
  def self.validate_version(version : String) : String
    return version if version == "HTTP/3" || version == "HTTP/3.0"
    previous_def
  end
end

# Extends `HTTP::Headers` to permit HTTP/3 pseudo-header names starting with
# `':'` (such as `:method`, `:path`, `:scheme`, `:authority`, `:status`, and
# `:protocol`).
#
# ```
# headers = HTTP::Headers{":method" => "GET", ":path" => "/"}
# headers[":method"] # => "GET"
# ```
struct HTTP::Headers
  private def check_invalid_header_name(key)
    previous_def unless key.starts_with?(':')
  end
end
