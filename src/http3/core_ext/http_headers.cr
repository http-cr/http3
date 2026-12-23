require "http/common"
require "http/headers"

module HTTP
  def self.validate_version(version : String) : String
    return version if version == "HTTP/3" || version == "HTTP/3.0"
    previous_def
  end
end

struct HTTP::Headers
  private def check_invalid_header_name(key)
    previous_def unless key.starts_with?(':')
  end
end
