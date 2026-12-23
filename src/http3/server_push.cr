require "http/headers"

module HTTP3
  # Manages automatic HTTP/3 Server Push rules (RFC 9114 Section 4.6).
  #
  # Maps request paths to dependent resources (`PushResource`) and tracks
  # which resources have already been pushed per request stream to prevent
  # duplicate pushes.
  #
  # ```
  # push_manager = HTTP3::ServerPushManager.new
  # push_manager.register_push("/", ["/style.css", "/app.js"])
  # pushed = push_manager.auto_push(connection, request_stream, "/")
  # ```
  class ServerPushManager
    # :nodoc:
    # Structured logger for server push activity.
    #
    # ```
    # HTTP3::ServerPushManager::Log.debug { "Pushing resource" }
    # ```
    Log = ::Log.for(self)

    # Map of request path to list of resources to push
    @push_rules : Hash(String, Array(PushResource))

    # Track what we've already pushed on each stream to avoid duplicates
    @pushed_per_stream : Hash(UInt64, Set(String))

    # Creates an empty `ServerPushManager` with no registered push rules.
    #
    # ```
    # manager = HTTP3::ServerPushManager.new
    # ```
    def initialize
      @push_rules = Hash(String, Array(PushResource)).new
      @pushed_per_stream = Hash(UInt64, Set(String)).new
    end

    # Registers a push rule associating `path` with a list of resource paths
    # and an optional `headers_callback` to construct promised request headers.
    #
    # ```
    # manager = HTTP3::ServerPushManager.new
    # manager.register_push("/", ["/style.css", "/app.js"])
    # ```
    def register_push(path : String, resources : Array(String), headers_callback : (String -> HTTP::Headers)? = nil)
      @push_rules[path] ||= [] of PushResource
      resources.each do |resource_path|
        @push_rules[path] << PushResource.new(resource_path, headers_callback)
      end
    end

    # Registers a single `PushResource` to be pushed when `path` is requested.
    #
    # ```
    # manager = HTTP3::ServerPushManager.new
    # resource = HTTP3::PushResource.new("/style.css")
    # manager.register_push("/", resource)
    # ```
    def register_push(path : String, resource : PushResource)
      @push_rules[path] ||= [] of PushResource
      @push_rules[path] << resource
    end

    # Automatically initiates `PUSH_PROMISE` frames and invokes send callbacks
    # for all resources registered for `request_path` on `request_stream`.
    #
    # Returns the number of resources successfully pushed.
    #
    # ```
    # count = manager.auto_push(connection, request_stream, "/")
    # ```
    def auto_push(connection : Connection, request_stream : Stream, request_path : String) : Int32
      return 0 unless @push_rules.has_key?(request_path)

      # Get or create the set of already-pushed resources for this stream
      stream_id = request_stream.quic_stream.id
      @pushed_per_stream[stream_id] ||= Set(String).new

      pushed_count = 0
      @push_rules[request_path].each do |push_resource|
        # Skip if we've already pushed this resource on this stream
        next if @pushed_per_stream[stream_id].includes?(push_resource.path)

        # Build headers for push promise
        headers = push_resource.build_headers

        # Attempt to push
        if push_stream = connection.push_promise(request_stream, headers)
          # Mark as pushed
          @pushed_per_stream[stream_id].add(push_resource.path)
          pushed_count += 1

          Log.debug { "Auto-pushed #{push_resource.path} for request #{request_path}" }

          # Allow callback to send the push response
          push_resource.send_callback.try &.call(push_stream)
        else
          Log.debug { "Failed to push #{push_resource.path} (limit or cancelled)" }
        end
      end

      pushed_count
    end

    # Clears duplicate-push tracking state for `stream_id`. Call when the
    # associated request stream closes.
    #
    # ```
    # manager.clear_stream(0_u64)
    # ```
    def clear_stream(stream_id : UInt64)
      @pushed_per_stream.delete(stream_id)
    end

    # Removes all registered push rules.
    #
    # ```
    # manager.clear_rules
    # ```
    def clear_rules
      @push_rules.clear
    end
  end

  # Describes a resource to be pushed by `ServerPushManager`.
  #
  # ```
  # resource = HTTP3::PushResource.new("/style.css")
  # headers = resource.build_headers
  # headers[":path"] # => "/style.css"
  # ```
  struct PushResource
    # The URI path of the resource to push.
    #
    # ```
    # HTTP3::PushResource.new("/app.js").path # => "/app.js"
    # ```
    getter path : String

    # Optional callback that builds the promised request `HTTP::Headers` for `#path`.
    #
    # ```
    # resource = HTTP3::PushResource.new("/app.js")
    # resource.headers_callback # => nil
    # ```
    getter headers_callback : (String -> HTTP::Headers)?

    # Optional callback invoked with the newly opened push `Stream` to send the response.
    #
    # ```
    # resource = HTTP3::PushResource.new("/app.js")
    # resource.send_callback # => nil
    # ```
    getter send_callback : (Stream -> Nil)?

    # Creates a new `PushResource` for `path`, with optional `headers_callback`
    # and `send_callback`.
    #
    # ```
    # resource = HTTP3::PushResource.new("/style.css")
    # ```
    def initialize(
      @path : String,
      @headers_callback : (String -> HTTP::Headers)? = nil,
      @send_callback : (Stream -> Nil)? = nil,
    )
    end

    # Builds the promised request `HTTP::Headers` using `#headers_callback` if
    # provided, or default `GET https://localhost<path>` pseudo-headers otherwise.
    #
    # ```
    # headers = HTTP3::PushResource.new("/style.css").build_headers
    # headers[":method"] # => "GET"
    # headers[":path"]   # => "/style.css"
    # ```
    def build_headers : HTTP::Headers
      if callback = @headers_callback
        callback.call(@path)
      else
        # Default headers
        headers = HTTP::Headers.new
        headers[":method"] = "GET"
        headers[":scheme"] = "https"
        headers[":path"] = @path
        headers[":authority"] = "localhost" # Should be overridden
        headers
      end
    end
  end

  # Declarative DSL for configuring HTTP/3 Server Push rules.
  #
  # ```
  # push_config = HTTP3::ServerPushConfig.new
  # push_config.on("/") do |config|
  #   config.push "/style.css", content_type: "text/css"
  #   config.push "/app.js", content_type: "application/javascript"
  # end
  # manager = push_config.manager
  # ```
  class ServerPushConfig
    @manager : ServerPushManager

    # Creates a new `ServerPushConfig` backed by a fresh `ServerPushManager`.
    #
    # ```
    # config = HTTP3::ServerPushConfig.new
    # ```
    def initialize
      @manager = ServerPushManager.new
    end

    # Yields a `PushPathConfig` to register pushed resources for `path`.
    #
    # ```
    # push_config = HTTP3::ServerPushConfig.new
    # push_config.on("/") do |config|
    #   config.push "/style.css", content_type: "text/css"
    # end
    # ```
    def on(path : String, & : PushPathConfig ->)
      config = PushPathConfig.new(path, @manager)
      yield config
    end

    # Returns the underlying `ServerPushManager` populated by this config.
    #
    # ```
    # manager = HTTP3::ServerPushConfig.new.manager
    # ```
    def manager : ServerPushManager
      @manager
    end
  end

  # DSL helper yielded by `ServerPushConfig#on` to register pushed resources
  # for a specific request path.
  #
  # ```
  # manager = HTTP3::ServerPushManager.new
  # path_cfg = HTTP3::PushPathConfig.new("/", manager)
  # path_cfg.push("/style.css", content_type: "text/css", authority: "example.com")
  # ```
  class PushPathConfig
    # Creates a `PushPathConfig` targeting `path` on `manager`.
    #
    # ```
    # path_cfg = HTTP3::PushPathConfig.new("/", HTTP3::ServerPushManager.new)
    # ```
    def initialize(@path : String, @manager : ServerPushManager)
    end

    # Registers `resource_path` to be pushed with a `send_callback` block that
    # writes the pushed response to the push `Stream`.
    #
    # ```
    # push_config = HTTP3::ServerPushConfig.new
    # push_config.on("/") do |config|
    #   config.push("/style.css", content_type: "text/css") do |push_stream|
    #     push_stream.send_headers(HTTP::Headers{":status" => "200"})
    #     push_stream.send_data("body{}".to_slice, fin: true)
    #   end
    # end
    # ```
    def push(
      resource_path : String,
      content_type : String? = nil,
      authority : String? = nil,
      &send_callback : Stream -> Nil
    )
      headers_callback = ->(path : String) {
        headers = HTTP::Headers.new
        headers[":method"] = "GET"
        headers[":scheme"] = "https"
        headers[":path"] = path
        headers[":authority"] = authority || "localhost"
        headers["content-type"] = content_type if content_type
        headers
      }

      resource = PushResource.new(resource_path, headers_callback, send_callback)
      @manager.register_push(@path, resource)
    end

    # Registers `resource_path` to be pushed without a send callback.
    #
    # ```
    # push_config = HTTP3::ServerPushConfig.new
    # push_config.on("/") do |config|
    #   config.push("/app.js", content_type: "application/javascript")
    # end
    # ```
    def push(resource_path : String, content_type : String? = nil, authority : String? = nil)
      headers_callback = ->(path : String) {
        headers = HTTP::Headers.new
        headers[":method"] = "GET"
        headers[":scheme"] = "https"
        headers[":path"] = path
        headers[":authority"] = authority || "localhost"
        headers["content-type"] = content_type if content_type
        headers
      }

      resource = PushResource.new(resource_path, headers_callback, nil)
      @manager.register_push(@path, resource)
    end
  end
end
