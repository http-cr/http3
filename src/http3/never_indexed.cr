module HTTP3
  # Requests and responses whose headers may contain secrets that no table of the
  # header compression must hold, here or at any proxy on the way (RFC 9204 section
  # 7.1.3). `HTTP::Headers` has no place for this.
  #
  # The names of headers that a peer marked are known after receiving, and proxies have
  # to mark them again:
  #
  # ```
  # def forward(request : HTTP3::Server::Request, client : HTTP3::Client) : HTTP::Client::Response
  #   copy = HTTP3::Client::Request.new(request.method, request.resource, request.headers.dup, request.body)
  #   copy.never_index(request.never_indexed)
  #   client.exec(copy)
  # end
  # ```
  module NeverIndexed
    @never_indexed = Set(String).new

    # The names of the headers, in lower case.
    def never_indexed : Set(String)
      @never_indexed
    end

    # Marks the header *name*, whether it exists already or not.
    def never_index(name : String) : Nil
      @never_indexed << name.downcase
    end

    # Marks the headers with these *names*.
    def never_index(names : Enumerable(String)) : Nil
      names.each { |name| never_index(name) }
    end

    # Whether the header *name* is marked.
    def never_index?(name : String) : Bool
      @never_indexed.includes?(name.downcase)
    end
  end
end
