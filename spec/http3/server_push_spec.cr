require "../spec_helper"
require "../support/mock_quic"

describe HTTP3::ServerPushManager do
  it "registers push rules" do
    manager = HTTP3::ServerPushManager.new
    manager.register_push("/", ["/style.css", "/app.js"])

    # Can't directly test internal state, but can test auto_push behavior
  end

  it "auto-pushes registered resources" do
    # Create a mock QUIC session
    mock_quic = MockQUIC::Session.new

    # Create connection
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)

    # Simulate receiving MAX_PUSH_ID from client to allow pushes
    connection.test_set_max_push_id(10_u64)

    # Configure push manager
    connection.push_manager.register_push("/", ["/style.css"])

    # Create a request stream
    quic_stream = mock_quic.open_stream(:bidirectional)
    request_stream = HTTP3::Stream.new(connection, quic_stream)

    # Auto-push for "/"
    pushed_count = connection.push_manager.auto_push(connection, request_stream, "/")

    # Should have pushed one resource
    pushed_count.should eq(1)
  end

  it "doesn't push the same resource twice on the same stream" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)

    # Simulate receiving MAX_PUSH_ID from client to allow pushes
    connection.test_set_max_push_id(10_u64)

    connection.push_manager.register_push("/", ["/style.css"])

    quic_stream = mock_quic.open_stream(:bidirectional)
    request_stream = HTTP3::Stream.new(connection, quic_stream)

    # First push
    pushed_count1 = connection.push_manager.auto_push(connection, request_stream, "/")
    pushed_count1.should eq(1)

    # Second push attempt (should be skipped)
    pushed_count2 = connection.push_manager.auto_push(connection, request_stream, "/")
    pushed_count2.should eq(0)
  end

  it "clears stream state and allows re-push" do
    manager = HTTP3::ServerPushManager.new
    manager.register_push("/", ["/style.css"])

    # Simulate pushing (without actual Connection.push_promise)
    # This test focuses on the ServerPushManager state management only

    stream_id = 123_u64

    # First, manually track a push
    manager.@pushed_per_stream[stream_id] ||= Set(String).new
    manager.@pushed_per_stream[stream_id].add("/style.css")

    # Verify it won't push again (duplicate check)
    manager.@pushed_per_stream[stream_id].includes?("/style.css").should be_true

    # Clear the stream state
    manager.clear_stream(stream_id)

    # Verify stream state is cleared
    manager.@pushed_per_stream.has_key?(stream_id).should be_false
  end
end

describe HTTP3::ServerPushConfig do
  it "provides DSL for configuring pushes" do
    config = HTTP3::ServerPushConfig.new

    config.on("/") do |path_config|
      path_config.push "/style.css", content_type: "text/css"
      path_config.push "/app.js", content_type: "application/javascript"
    end

    # Config should have rules registered
    config.manager.should be_a(HTTP3::ServerPushManager)
  end
end

describe HTTP3::PushResource do
  it "builds default headers" do
    resource = HTTP3::PushResource.new("/style.css")
    headers = resource.build_headers

    headers[":method"].should eq("GET")
    headers[":scheme"].should eq("https")
    headers[":path"].should eq("/style.css")
    headers.has_key?(":authority").should be_true
  end

  it "uses custom headers callback" do
    callback = ->(path : String) {
      headers = HTTP::Headers.new
      headers[":method"] = "GET"
      headers[":scheme"] = "https"
      headers[":path"] = path
      headers[":authority"] = "example.com"
      headers["custom"] = "header"
      headers
    }

    resource = HTTP3::PushResource.new("/style.css", callback)
    headers = resource.build_headers

    headers[":authority"].should eq("example.com")
    headers["custom"].should eq("header")
  end
end
