require "http/headers"
require "quic"
require "./capsule"
require "./varint"

module HTTP3
  # HTTP/3-layer WebTransport session (`draft-ietf-webtrans-http3`).
  #
  # Wraps the Extended CONNECT `Stream` established with `:protocol = "webtransport"`
  # and manages session acceptance/rejection, RFC 9297 capsules (`CLOSE`, `DRAIN`),
  # HTTP/3 datagrams, and associated bidirectional/unidirectional QUIC streams.
  #
  # ```
  # session = HTTP3::WebTransportSession.new(stream, "/wt", headers)
  # session.accept
  # session.send_datagram("hello".to_slice)
  # session.close(0_u32, "done")
  # ```
  class WebTransportSession
    # :nodoc:
    # Structured logger for WebTransport session lifecycle events.
    #
    # ```
    # HTTP3::WebTransportSession::Log.info { "WebTransport session active" }
    # ```
    Log = ::Log.for(self)

    # The underlying HTTP/3 Extended CONNECT request `Stream`.
    #
    # ```
    # session.stream # => stream
    # ```
    getter stream : Stream

    # The `:path` requested when establishing this WebTransport session.
    #
    # ```
    # session.path # => "/wt"
    # ```
    getter path : String

    # The parent `HTTP3::Connection` owning this WebTransport session.
    #
    # ```
    # session.connection # => connection
    # ```
    getter connection : Connection

    # The HTTP headers exchanged during the WebTransport CONNECT handshake.
    #
    # ```
    # session.request_headers[":path"]? # => "/wt"
    # ```
    getter request_headers : HTTP::Headers

    # Bidirectional streams associated with this WebTransport session
    @associated_streams : Set(UInt64)

    # Callback invoked when the peer opens a bidirectional WebTransport stream
    # associated with this session.
    #
    # ```
    # session.on_bidi_stream = ->(qs : QUIC::Stream) { qs.write("pong".to_slice); nil }
    # ```
    property on_bidi_stream : Proc(QUIC::Stream, Nil)?

    # Callback invoked when the peer opens a unidirectional WebTransport stream
    # associated with this session.
    #
    # ```
    # session.on_uni_stream = ->(qs : QUIC::Stream) { nil }
    # ```
    property on_uni_stream : Proc(QUIC::Stream, Nil)?

    # Creates and registers a new `WebTransportSession` for `stream` and `path`.
    #
    # Automatically registers the session on `stream.connection` so incoming
    # WebTransport streams and datagrams are routed here.
    #
    # ```
    # session = HTTP3::WebTransportSession.new(stream, "/echo", headers)
    # ```
    def initialize(@stream : Stream, @path : String, @request_headers : HTTP::Headers = HTTP::Headers.new)
      @connection = stream.connection
      @associated_streams = Set(UInt64).new
      @connection.register_webtransport_session(self)
    end

    # :nodoc:
    # Dispatches an incoming peer-initiated bidirectional WebTransport stream
    # (after the `0x41` + `session_id` prefix has been consumed) to `#on_bidi_stream`.
    #
    # ```
    # session.handle_incoming_bidi_stream(quic_stream)
    # ```
    def handle_incoming_bidi_stream(quic_stream : QUIC::Stream) : Nil
      associate_stream(quic_stream.id)
      @on_bidi_stream.try(&.call(quic_stream))
    end

    # :nodoc:
    # Dispatches an incoming peer-initiated unidirectional WebTransport stream
    # (after the `0x54` + `session_id` prefix has been consumed) to `#on_uni_stream`.
    #
    # ```
    # session.handle_incoming_uni_stream(quic_stream)
    # ```
    def handle_incoming_uni_stream(quic_stream : QUIC::Stream) : Nil
      associate_stream(quic_stream.id)
      @on_uni_stream.try(&.call(quic_stream))
    end

    # Reads and decodes the next RFC 9297 `Capsule::Base` from the WebTransport
    # CONNECT stream's `DATA` frames, or returns `nil` on EOF / empty frame.
    #
    # ```
    # if capsule = session.read_capsule
    #   case capsule
    #   when HTTP3::Capsule::CloseWebTransportSessionCapsule
    #     puts "Closed: #{capsule.error_code} #{capsule.error_message}"
    #   end
    # end
    # ```
    def read_capsule : Capsule::Base?
      data = @stream.read_data
      return if data.nil? || data.empty?
      io = IO::Memory.new(data, writable: false)
      Capsule.decode(io)
    rescue IO::EOFError
      nil
    end

    # Accepts the incoming WebTransport session by sending a `200 OK` response
    # with optional `additional_headers`.
    #
    # ```
    # session.accept
    # ```
    def accept(additional_headers : HTTP::Headers? = nil)
      ExtendedConnectHandler.send_success_response(@stream, additional_headers)
      Log.info { "Accepted WebTransport session for path: #{@path}" }
    end

    # Rejects the incoming WebTransport session with an HTTP `status` (default `404`)
    # and optional plain-text `reason`.
    #
    # ```
    # session.reject(403, "Unauthorized")
    # ```
    def reject(status : Int32 = 404, reason : String? = nil)
      ExtendedConnectHandler.send_error_response(@stream, status, reason)
      Log.info { "Rejected WebTransport session for path: #{@path}" }
    end

    # Sends an unreliable HTTP/3 datagram `payload` associated with this session.
    #
    # ```
    # session.send_datagram("telemetry".to_slice)
    # ```
    def send_datagram(payload : Bytes)
      @stream.send_datagram(payload)
    end

    # Returns the next buffered datagram received for this session, or `nil` if none.
    #
    # ```
    # if data = session.read_datagram
    #   puts String.new(data)
    # end
    # ```
    def read_datagram : Bytes?
      @stream.read_datagram
    end

    # Records `stream_id` as associated with this WebTransport session.
    #
    # ```
    # session.associate_stream(8_u64)
    # ```
    def associate_stream(stream_id : UInt64)
      @associated_streams.add(stream_id)
    end

    # Removes `stream_id` from the set of streams associated with this session.
    #
    # ```
    # session.disassociate_stream(8_u64)
    # ```
    def disassociate_stream(stream_id : UInt64)
      @associated_streams.delete(stream_id)
    end

    # Returns a copy of the set of QUIC stream IDs associated with this session.
    #
    # ```
    # session.associated_streams # => Set(UInt64)
    # ```
    def associated_streams : Set(UInt64)
      @associated_streams.dup
    end

    # Returns the WebTransport session ID (equal to the QUIC stream ID of the
    # Extended CONNECT request stream).
    #
    # ```
    # session.session_id # => 0_u64
    # ```
    def session_id : UInt64
      @stream.quic_stream.id
    end

    # Opens a new bidirectional WebTransport stream associated with this session,
    # writing the required `0x41` + `session_id` varint prefix.
    #
    # ```
    # bidi = session.open_bidi_stream
    # bidi.write("hello".to_slice)
    # ```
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

    # Opens a new unidirectional WebTransport stream associated with this session,
    # writing the required `0x54` + `session_id` varint prefix.
    #
    # ```
    # uni = session.open_uni_stream
    # uni.write("one-way".to_slice)
    # uni.finish
    # ```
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

    # Sends a `DRAIN_WEBTRANSPORT_SESSION` capsule (`0x78ae`) on the CONNECT
    # stream to signal graceful session shutdown.
    #
    # ```
    # session.drain
    # ```
    def drain : Nil
      capsule = Capsule::DrainWebTransportSessionCapsule.new
      @stream.send_data(capsule.encode)
      Log.info { "Sent DRAIN_WEBTRANSPORT_SESSION for path: #{@path}" }
    end

    # Closes the WebTransport session by sending a `CLOSE_WEBTRANSPORT_SESSION`
    # capsule (`0x2843`) with FIN and unregistering the session from `#connection`.
    #
    # ```
    # session.close(0_u32, "normal shutdown")
    # ```
    def close(error_code : UInt32 = 0, error_message : String = "")
      # Send CLOSE_WEBTRANSPORT_SESSION capsule (0x2843) wrapped in an HTTP/3 DATA frame (RFC 9297 §3.2)
      capsule = Capsule::CloseWebTransportSessionCapsule.new(error_code, error_message)
      @stream.send_data(capsule.encode, fin: true)
      @connection.unregister_webtransport_session(session_id)

      Log.info { "Closed WebTransport session for path: #{@path}" }
    end
  end
end
