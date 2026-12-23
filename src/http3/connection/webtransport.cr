module HTTP3
  class Connection
    # :nodoc:
    # Registers an active `WebTransportSession` on this connection so incoming
    # WebTransport bidirectional/unidirectional streams can be routed to it.
    #
    # ```
    # conn.register_webtransport_session(session)
    # ```
    def register_webtransport_session(session : WebTransportSession) : Nil
      @webtransport_sessions[session.session_id] = session
    end

    # :nodoc:
    # Unregisters the `WebTransportSession` identified by `session_id`.
    #
    # ```
    # conn.unregister_webtransport_session(session.session_id)
    # ```
    def unregister_webtransport_session(session_id : UInt64) : Nil
      @webtransport_sessions.delete(session_id)
    end

    # Looks up an active `WebTransportSession` by `session_id`, returning `nil`
    # if no session is registered for that ID.
    #
    # ```
    # if wt = conn.webtransport_session?(0_u64)
    #   wt.send_datagram("hello".to_slice)
    # end
    # ```
    def webtransport_session?(session_id : UInt64) : WebTransportSession?
      @webtransport_sessions[session_id]?
    end

    # Returns peeked bytes to prepend to a normal HTTP/3 request stream,
    # or nil if the stream was dispatched as a WebTransport bidirectional stream.
    private def peek_webtransport_bidi_stream(quic_stream : AnyStream) : Bytes?
      return Bytes.empty if @webtransport_sessions.empty?

      first_byte_buf = Bytes.new(1)
      return Bytes.empty unless quic_stream.read(first_byte_buf) == 1

      first_byte = first_byte_buf[0]
      total_len = varint_byte_length(first_byte)
      raw = Bytes.new(total_len)
      raw[0] = first_byte
      peeked_bytes = if total_len > 1
                       rem = quic_stream.read(raw[1, total_len - 1])
                       raw[0, 1 + rem]
                     else
                       raw
                     end

      return peeked_bytes unless peeked_bytes.size == total_len && VarInt.decode(peeked_bytes) == 0x41_u64

      dispatch_webtransport_bidi_stream(quic_stream)
      nil
    end

    private def varint_byte_length(first_byte : UInt8) : Int32
      case (first_byte >> 6) & 0x03
      when 0 then 1
      when 1 then 2
      when 2 then 4
      else        8
      end
    end

    private def dispatch_webtransport_bidi_stream(quic_stream : AnyStream) : Nil
      session_id = read_stream_type(quic_stream)
      if wt = @webtransport_sessions[session_id]?
        if quic_stream.is_a?(QUIC::Stream)
          spawn { wt.handle_incoming_bidi_stream(quic_stream) }
        end
      else
        Log.warn { "WebTransport bidi stream #{quic_stream.id} for unknown session #{session_id}" }
      end
    end

    private def handle_webtransport_uni_stream(quic_stream : AnyStream)
      session_id = read_stream_type(quic_stream)
      if wt = @webtransport_sessions[session_id]?
        if quic_stream.is_a?(QUIC::Stream)
          spawn { wt.handle_incoming_uni_stream(quic_stream) }
        end
      else
        Log.warn { "WebTransport uni stream #{quic_stream.id} for unknown session #{session_id}" }
      end
    end

    # Encodes and sends an HTTP/3 datagram (RFC 9297) associated with `stream_id`.
    #
    # Raises `HTTP3::Exception` (`Error::GENERAL_PROTOCOL_ERROR`) if HTTP/3
    # datagrams have not been negotiated via `SETTINGS_H3_DATAGRAM`.
    #
    # ```
    # conn.send_datagram(stream.quic_stream.id, "ping".to_slice)
    # ```
    def send_datagram(stream_id : UInt64, payload : Bytes)
      unless @datagram_enabled
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "HTTP/3 datagrams are not enabled on this connection")
      end

      datagram = Datagram.for_stream(stream_id, payload)
      @quic_session.send_datagram(datagram.encode)

      Log.debug { "Sent datagram for stream #{stream_id}, payload size: #{payload.size}" }
    end

    # Decodes an incoming QUIC `DATAGRAM` payload as an HTTP/3 `Datagram`
    # (RFC 9297) and delivers it to the matching stream in `#streams`.
    #
    # ```
    # conn.handle_datagram(raw_datagram_bytes)
    # ```
    def handle_datagram(data : Bytes)
      datagram = Datagram.decode(data)
      stream_id = datagram.stream_id

      # Find the stream and deliver the datagram
      if stream = @streams[stream_id]?
        stream.receive_datagram(datagram.payload)
      else
        Log.warn { "Received datagram for unknown stream #{stream_id}, ignoring" }
      end
    rescue ex
      Log.error(exception: ex) { "Error handling datagram" }
    end
  end
end
