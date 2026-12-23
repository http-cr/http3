require "http/headers"

module HTTP3
  # Server Push Manager
  #
  # Handles automatic server push of related resources.
  # RFC 9114 Section 4.6: Server Push
  #
  # Usage:
  #   push_manager = ServerPushManager.new
  #   push_manager.register_push("/", ["/style.css", "/app.js"])
  #   push_manager.auto_push(connection, request_stream, request_path)
  class ServerPushManager
    Log = ::Log.for(self)

    # Map of request path to list of resources to push
    @push_rules : Hash(String, Array(PushResource))

    # Track what we've already pushed on each stream to avoid duplicates
    @pushed_per_stream : Hash(UInt64, Set(String))

    def initialize
      @push_rules = Hash(String, Array(PushResource)).new
      @pushed_per_stream = Hash(UInt64, Set(String)).new
    end

    # Register a push rule: when path is requested, push the listed resources
    def register_push(path : String, resources : Array(String), headers_callback : (String -> HTTP::Headers)? = nil)
      @push_rules[path] ||= [] of PushResource
      resources.each do |resource_path|
        @push_rules[path] << PushResource.new(resource_path, headers_callback)
      end
    end

    # Register a push rule with a PushResource
    def register_push(path : String, resource : PushResource)
      @push_rules[path] ||= [] of PushResource
      @push_rules[path] << resource
    end

    # Automatically push resources for a given request
    # Returns the number of resources pushed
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

    # Clear pushed resources for a stream (call when stream closes)
    def clear_stream(stream_id : UInt64)
      @pushed_per_stream.delete(stream_id)
    end

    # Clear all push rules
    def clear_rules
      @push_rules.clear
    end
  end

  # Represents a resource to be pushed
  struct PushResource
    getter path : String
    getter headers_callback : (String -> HTTP::Headers)?
    getter send_callback : (Stream -> Nil)?

    def initialize(
      @path : String,
      @headers_callback : (String -> HTTP::Headers)? = nil,
      @send_callback : (Stream -> Nil)? = nil,
    )
    end

    # Build headers for this push resource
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

  # DSL for configuring server push
  #
  # Example:
  #   push_config = HTTP3::ServerPushConfig.new
  #   push_config.on("/") do |config|
  #     config.push "/style.css", content_type: "text/css"
  #     config.push "/app.js", content_type: "application/javascript"
  #   end
  class ServerPushConfig
    @manager : ServerPushManager

    def initialize
      @manager = ServerPushManager.new
    end

    # Configure pushes for a specific path
    def on(path : String, & : PushPathConfig ->)
      config = PushPathConfig.new(path, @manager)
      yield config
    end

    # Get the underlying push manager
    def manager : ServerPushManager
      @manager
    end
  end

  # Configuration for pushes on a specific path
  class PushPathConfig
    def initialize(@path : String, @manager : ServerPushManager)
    end

    # Add a resource to push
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

    # Add a resource to push without a send callback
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
