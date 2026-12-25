module HTTP3
  class Client
    # A request for `Client#exec` that can do more than `HTTP::Request`, which is good
    # enough otherwise.
    #
    # ```
    # request = HTTP3::Client::Request.new("GET", "/", HTTP::Headers{"X-Token" => "secret"})
    # request.never_index("X-Token")
    # client = HTTP3::Client.new("localhost", 4433)
    # client.exec(request).status_code
    # client.close
    # ```
    class Request < HTTP::Request
      include NeverIndexed
    end
  end
end
