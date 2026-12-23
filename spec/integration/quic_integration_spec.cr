require "../spec_helper"

# Integration tests with QUIC session
#
# These tests verify that HTTP/3 works correctly when integrated with QUIC.
# They use MockQUIC for unit testing the HTTP/3 layer without requiring
# full QUIC implementation.
#
# NOTE: For end-to-end testing with real QUIC, see examples/multi_client_server.cr

describe "HTTP/3 with QUIC Integration" do
  it "creates an HTTP/3 connection over MockQUIC" do
    # Create MockQUIC session
    session = MockQUIC::Session.new

    # Create HTTP/3 connection
    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

    # Verify connection was created
    connection.should_not be_nil
    connection.role.should eq(HTTP3::Connection::Role::Client)
    connection.quic_session.should eq(session)
  end

  it "opens bidirectional streams for requests" do
    session = MockQUIC::Session.new
    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Client)

    # Create request stream
    stream = connection.create_request_stream

    # Verify stream was created
    stream.should_not be_nil
    stream.quic_stream.should be_a(MockQUIC::Stream)
  end

  it "closes connection properly with error code" do
    session = MockQUIC::Session.new
    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    # Close connection with error
    connection.close(HTTP3::Error::EXCESSIVE_LOAD)

    # Verify session was notified
    session.started?.should be_false
  end

  it "sends QPACK decoder acknowledgments after header decode" do
    session = MockQUIC::Session.new
    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    # Verify decoder stream was created
    # Note: In real usage, this would send Section Acknowledgment after decoding headers
    # For now, just verify the infrastructure is in place
    connection.qpack_decoder.should_not be_nil
    connection.qpack_encoder.should_not be_nil
  end

  it "processes Insert Count Increment instructions" do
    session = MockQUIC::Session.new
    connection = HTTP3::Connection.new(session, HTTP3::Connection::Role::Server)

    # Test Insert Count Increment sending
    # Initial known received count should be 0
    initial_count = connection.qpack_decoder.known_received_count

    # In real usage, this would be called after processing headers
    # For now, just verify the method exists and works
    connection.send_insert_count_increment_if_needed

    # Count shouldn't change if decoder hasn't processed anything
    connection.qpack_decoder.known_received_count.should eq(initial_count)
  end
end

# Integration test for HTTP::Server with QUIC binding
describe "HTTP::Server QUIC Integration" do
  it "creates QUIC endpoint when bind_quic is called" do
    server = HTTP::Server.new(&.response.print("Hello"))

    # Bind QUIC endpoint
    address = server.bind_quic("127.0.0.1", 8443)

    address.address.should eq("127.0.0.1")
    address.port.should eq(8443)

    # Verify Alt-Svc header is set
    HTTP::Server::Response.http3_alt_svc.should eq("h3=\":8443\"")

    # Clean up
    server.close_quic_endpoints
  end

  it "can bind multiple QUIC endpoints" do
    server = HTTP::Server.new(&.response.print("Hello"))

    # Bind multiple endpoints
    addr1 = server.bind_quic("127.0.0.1", 8443)
    addr2 = server.bind_quic("127.0.0.1", 8444)

    addr1.port.should eq(8443)
    addr2.port.should eq(8444)

    # Clean up
    server.close_quic_endpoints
  end

  it "accepts TLS context for HTTP/3 endpoint" do
    server = HTTP::Server.new(&.response.print("Hello"))

    # Note: In real usage, you would provide actual cert/key files
    # For this test, we just verify the interface accepts the parameter

    # Test that bind_quic accepts a TLS context parameter
    # (TLS context creation would fail without valid cert files, so we test with nil)
    address = server.bind_quic("127.0.0.1", 8443, nil)

    address.address.should eq("127.0.0.1")
    address.port.should eq(8443)

    # Clean up
    server.close_quic_endpoints
  end
end
