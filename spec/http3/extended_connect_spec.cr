require "../spec_helper"
require "../support/mock_quic"

describe HTTP3::ExtendedConnectHandler do
  it "registers and handles protocols" do
    handler = HTTP3::ExtendedConnectHandler.new
    handled = false

    handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebSocket) do |_stream, _headers|
      handled = true
    end

    # Create a mock stream
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    # Create CONNECT request headers
    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "websocket"
    headers[":scheme"] = "https"
    headers[":authority"] = "example.com"
    headers[":path"] = "/ws"

    # Handle the request
    result = handler.handle(stream, headers)

    result.should be_true
    handled.should be_true
  end

  it "returns false for unregistered protocols" do
    handler = HTTP3::ExtendedConnectHandler.new

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "unknown-protocol"
    headers[":authority"] = "example.com"
    headers[":path"] = "/test"

    result = handler.handle(stream, headers)

    result.should be_false
  end

  it "raises on missing :protocol pseudo-header" do
    handler = HTTP3::ExtendedConnectHandler.new

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":authority"] = "example.com"

    expect_raises(HTTP3::Exception, /:protocol/) do
      handler.handle(stream, headers)
    end
  end

  it "raises on missing :authority pseudo-header" do
    handler = HTTP3::ExtendedConnectHandler.new
    handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebSocket) { |_stream, _headers| }

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "websocket"
    headers[":path"] = "/ws"

    expect_raises(HTTP3::Exception, /:authority/) do
      handler.handle(stream, headers)
    end
  end

  it "raises on missing :scheme pseudo-header (required by RFC 9220 Section 5)" do
    handler = HTTP3::ExtendedConnectHandler.new
    handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebSocket) { |_stream, _headers| }

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "websocket"
    headers[":authority"] = "example.com"
    headers[":path"] = "/ws"

    expect_raises(HTTP3::Exception, /:scheme/) do
      handler.handle(stream, headers)
    end
  end

  it "requires :path for WebSocket" do
    handler = HTTP3::ExtendedConnectHandler.new
    handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebSocket) { |_stream, _headers| }

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "websocket"
    headers[":scheme"] = "https"
    headers[":authority"] = "example.com"
    # Missing :path

    expect_raises(HTTP3::Exception, /:path/) do
      handler.handle(stream, headers)
    end
  end

  it "requires :path for WebTransport" do
    handler = HTTP3::ExtendedConnectHandler.new
    handler.register(HTTP3::ExtendedConnectHandler::Protocol::WebTransport) { |_stream, _headers| }

    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    headers = HTTP::Headers.new
    headers[":method"] = "CONNECT"
    headers[":protocol"] = "webtransport"
    headers[":scheme"] = "https"
    headers[":authority"] = "example.com"
    # Missing :path

    expect_raises(HTTP3::Exception, /:path/) do
      handler.handle(stream, headers)
    end
  end
end

describe HTTP3::ExtendedConnectHandler::Protocol do
  it "parses protocol from string" do
    HTTP3::ExtendedConnectHandler::Protocol.from_string("websocket").should eq(
      HTTP3::ExtendedConnectHandler::Protocol::WebSocket
    )

    HTTP3::ExtendedConnectHandler::Protocol.from_string("webtransport").should eq(
      HTTP3::ExtendedConnectHandler::Protocol::WebTransport
    )

    HTTP3::ExtendedConnectHandler::Protocol.from_string("unknown").should eq(
      HTTP3::ExtendedConnectHandler::Protocol::Unknown
    )
  end

  it "converts protocol to string" do
    HTTP3::ExtendedConnectHandler::Protocol::WebSocket.to_s.should eq("websocket")
    HTTP3::ExtendedConnectHandler::Protocol::WebTransport.to_s.should eq("webtransport")
  end
end

describe HTTP3::WebTransportSession do
  it "accepts a session" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    session = HTTP3::WebTransportSession.new(stream, "/webtransport")
    session.path.should eq("/webtransport")

    # Accept the session (should send 200 OK)
    session.accept

    # Verify response was written to stream
    output = quic_stream.written_data
    output.size.should be > 0
  end

  it "rejects a session" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    session = HTTP3::WebTransportSession.new(stream, "/webtransport")

    # Reject the session (should send 404)
    session.reject(404, "Not Found")

    # Verify response was written to stream
    output = quic_stream.written_data
    output.size.should be > 0
  end

  it "associates streams" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    session = HTTP3::WebTransportSession.new(stream, "/webtransport")

    session.associate_stream(123_u64)
    session.associated_streams.should contain(123_u64)

    session.disassociate_stream(123_u64)
    session.associated_streams.should_not contain(123_u64)
  end

  it "closes with error code and message" do
    mock_quic = MockQUIC::Session.new
    connection = HTTP3::Connection.new(mock_quic, HTTP3::Connection::Role::Server)
    quic_stream = mock_quic.open_stream(:bidirectional)
    stream = HTTP3::Stream.new(connection, quic_stream)

    session = HTTP3::WebTransportSession.new(stream, "/webtransport")
    session.close(error_code: 1234_u32, error_message: "Session ended")

    # Verify CLOSE_WEBTRANSPORT_SESSION capsule was sent
    output = quic_stream.written_data
    output.size.should be > 0
  end
end
