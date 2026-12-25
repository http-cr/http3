require "../spec_helper"

describe HTTP3::Config do
  it "rejects values that make no sense" do
    config = HTTP3::Config.new
    expect_raises(ArgumentError, "max_header_size") { config.max_header_size = 0 }
    expect_raises(ArgumentError) { config.max_request_body_size = -1_i64 }
    expect_raises(ArgumentError) { config.max_concurrent_requests = 0 }
    expect_raises(ArgumentError) { config.header_timeout = Time::Span::ZERO }
    config.idle_timeout = nil
    config.idle_timeout.should be_nil
  end

  it "is copied together with the settings of the transport" do
    config = HTTP3::Config.new
    copy = config.dup
    copy.max_header_size = 5
    copy.quic.max_connections = 5
    config.max_header_size.should_not eq 5
    config.quic.max_connections.should_not eq 5
  end
end
