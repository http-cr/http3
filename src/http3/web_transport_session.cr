require "http/headers"
require "quic"
require "./capsule"
require "./varint"

module HTTP3
  # WebTransport Session (HTTP/3-specific parts)
  #
  # Full WebTransport implementation should live in ../web-transport
  # This handles the HTTP/3 CONNECT handshake and stream/datagram routing
  class WebTransportSession
    Log = ::Log.for(self)

    getter stream : Stream
    getter path : String
    getter connection : Connection
    getter request_headers : HTTP::Headers

    # Bidirectional streams associated with this WebTransport session
    @associated_streams : Set(UInt64)
    property on_bidi_stream : Proc(QUIC::Stream, Nil)?
    property on_uni_stream : Proc(QUIC::Stream, Nil)?

    def initialize(@stream : Stream, @path : String, @request_headers : HTTP::Headers = HTTP::Headers.new)
      @connection = stream.connection
      @associated_streams = Set(UInt64).new
      @connection.register_webtransport_session(self)
    end

    # Dispatch an incoming WebTransport bidirectional stream (prefix 0x41 + session_id already consumed)
    def handle_incoming_bidi_stream(quic_stream : QUIC::Stream) : Nil
      associate_stream(quic_stream.id)
      @on_bidi_stream.try(&.call(quic_stream))
    end

    # Dispatch an incoming WebTransport unidirectional stream (prefix 0x54 + session_id already consumed)
    def handle_incoming_uni_stream(quic_stream : QUIC::Stream) : Nil
      associate_stream(quic_stream.id)
      @on_uni_stream.try(&.call(quic_stream))
    end

    # Read the next RFC 9297 Capsule from the WebTransport CONNECT stream's DATA frames
    def read_capsule : Capsule::Base?
      data = @stream.read_data
      return nil if data.nil? || data.empty?
      io = IO::Memory.new(data, writable: false)
      Capsule.decode(io)
    rescue IO::EOFError
      nil
    end

    # Accept the WebTransport session
    # Sends a 200 OK response to complete the handshake
    def accept(additional_headers : HTTP::Headers? = nil)
      ExtendedConnectHandler.send_success_response(@stream, additional_headers)
      Log.info { "Accepted WebTransport session for path: #{@path}" }
    end

    # Reject the WebTransport session
    def reject(status : Int32 = 404, reason : String? = nil)
      ExtendedConnectHandler.send_error_response(@stream, status, reason)
      Log.info { "Rejected WebTransport session for path: #{@path}" }
    end

    # Send a datagram on this WebTransport session
    def send_datagram(payload : Bytes)
      @stream.send_datagram(payload)
    end

    # Read a datagram from this WebTransport session
    def read_datagram : Bytes?
      @stream.read_datagram
    end

    # Associate a bidirectional stream with this WebTransport session
    def associate_stream(stream_id : UInt64)
      @associated_streams.add(stream_id)
    end

    # Disassociate a stream from this WebTransport session
    def disassociate_stream(stream_id : UInt64)
      @associated_streams.delete(stream_id)
    end

    # Get all associated streams
    def associated_streams : Set(UInt64)
      @associated_streams.dup
    end

    # WebTransport session ID (the QUIC stream ID of the CONNECT request stream)
    def session_id : UInt64
      @stream.quic_stream.id
    end

    # Open a bidirectional WebTransport stream associated with this session (draft-ietf-webtrans-http3)
    # Prefix format: varint(0x41) + varint(session_id)
    def open_bidi_stream : QUIC::Stream
      quic_session = @connection.quic_session
      raise HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "No QUIC session available") unless quic_session.is_a?(QUIC::Session)
      qs = quic_session.open_stream(QUIC::Stream::Kind::Bidirectional)
      prefix = IO::Memory.new
      VarInt.encode(prefix, 0x41_u64)
      VarInt.encode(prefix, session_id)
      qs.write(prefix.to_slice)
      associate_stream(qs.id)
      qs
    end

    # Open a unidirectional WebTransport stream associated with this session (draft-ietf-webtrans-http3)
    # Prefix format: varint(0x54) + varint(session_id)
    def open_uni_stream : QUIC::Stream
      quic_session = @connection.quic_session
      raise HTTP3::Exception.new(HTTP3::Error::INTERNAL_ERROR, "No QUIC session available") unless quic_session.is_a?(QUIC::Session)
      qs = quic_session.open_stream(QUIC::Stream::Kind::Unidirectional)
      prefix = IO::Memory.new
      VarInt.encode(prefix, 0x54_u64)
      VarInt.encode(prefix, session_id)
      qs.write(prefix.to_slice)
      associate_stream(qs.id)
      qs
    end

    # Send DRAIN_WEBTRANSPORT_SESSION capsule (0x78ae) wrapped in an HTTP/3 DATA frame
    def drain : Nil
      capsule = Capsule::DrainWebTransportSessionCapsule.new
      @stream.send_data(capsule.encode)
      Log.info { "Sent DRAIN_WEBTRANSPORT_SESSION for path: #{@path}" }
    end

    # Close the WebTransport session
    def close(error_code : UInt32 = 0, error_message : String = "")
      # Send CLOSE_WEBTRANSPORT_SESSION capsule (0x2843) wrapped in an HTTP/3 DATA frame (RFC 9297 §3.2)
      capsule = Capsule::CloseWebTransportSessionCapsule.new(error_code, error_message)
      @stream.send_data(capsule.encode, fin: true)
      @connection.unregister_webtransport_session(session_id)

      Log.info { "Closed WebTransport session for path: #{@path}" }
    end
  end
end
