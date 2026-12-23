module HTTP3
  class Connection
    private def handle_peer_control_stream(quic_stream : AnyStream)
      if @peer_control_stream_id
        error = HTTP3::Exception.new(HTTP3::Error::STREAM_CREATION_ERROR, "Duplicate control stream")
        set_error(error)
        close(error.error_code)
        return
      end

      begin
        stream_after_settings = peek_and_validate_first_control_frame(quic_stream)
      rescue ex : HTTP3::Exception
        close(ex.error_code)
        return
      end

      @peer_control_stream_id = quic_stream.id
      spawn process_control_stream(stream_after_settings)
    end

    # Read and validate the first frame on control stream is SETTINGS
    # Consumes the SETTINGS frame and applies settings synchronously
    # Returns the original stream (SETTINGS already consumed, not buffered)
    # RFC 9114 Section 6.2.1: First frame MUST be SETTINGS
    private def peek_and_validate_first_control_frame(quic_stream : AnyStream) : AnyStream
      # Read frame type varint
      frame_type_value = VarInt.decode(quic_stream)

      # Validate it's SETTINGS
      unless frame_type_value == FrameType::SETTINGS.value
        error = HTTP3::Exception.new(HTTP3::Error::MISSING_SETTINGS,
          "First frame on control stream must be SETTINGS, got 0x#{frame_type_value.to_s(16)}")
        set_error(error)
        raise error
      end

      # Read frame length varint
      frame_length = VarInt.decode(quic_stream)

      if frame_length > Frame::MAX_FRAME_LENGTH
        error = HTTP3::Exception.new(
          HTTP3::Error::EXCESSIVE_LOAD,
          "SETTINGS frame length #{frame_length} exceeds maximum #{Frame::MAX_FRAME_LENGTH}"
        )
        set_error(error)
        raise error
      end

      # Read exact payload bytes for SETTINGS frame
      payload_bytes = Bytes.new(frame_length.to_i32)
      bytes_read = quic_stream.read(payload_bytes)

      if bytes_read < frame_length
        error = HTTP3::Exception.new(HTTP3::Error::FRAME_ERROR,
          "Incomplete SETTINGS frame (expected #{frame_length} bytes, got #{bytes_read})")
        set_error(error)
        raise error
      end

      # Decode and validate SETTINGS frame payload (catches HTTP/2 settings, etc.)
      # This will raise SETTINGS_ERROR if HTTP/2 settings are present
      payload_io = IO::Memory.new(payload_bytes, writable: false)
      settings = SettingsFrame.decode(payload_io, frame_length)

      # Apply settings now (synchronously before spawning fiber)
      @peer_settings = settings.as_settings
      @peer_control_stream_settings_received = true
      Log.debug { "Pre-validated peer SETTINGS: #{settings.as_settings.inspect}" }

      # Apply settings to QPACK encoder/decoder
      peer_settings = settings.as_settings
      if capacity = peer_settings.qpack_max_table_capacity
        if capacity > 0
          cap_i32 = Math.min(capacity, 65536_u64).to_i32
          @qpack_encoder = QPACK::Encoder.new(max_table_size: cap_i32)
          instruction = @qpack_encoder.update_dynamic_table_size(cap_i32)
          if (enc_stream = @encoder_stream) && !instruction.empty?
            enc_stream.write(instruction)
          end
        end
        Log.debug { "Applied QPACK max table capacity: #{capacity}" }
      end

      # RFC 9297: Enable datagrams if both peers support it
      if peer_settings.h3_datagram && @settings.h3_datagram
        @datagram_enabled = true
        Log.debug { "HTTP/3 datagrams enabled" }
      end

      # Return original stream (SETTINGS frame consumed and validated)
      # Fiber will process subsequent frames (GOAWAY, DATA, HEADERS, etc.)
      # Those validations happen in process_control_stream() fiber
      quic_stream
    end

    private def process_control_stream(quic_stream : AnyStream)
      buffer = Bytes.new(16384)
      loop do
        break if @closing
        bytes_read = quic_stream.read(buffer)

        if bytes_read == 0
          unless quic_stream.finished_reading?
            sleep 1.millisecond
            next
          end
          raise_critical_stream_closed("Control stream closed")
        end

        io = IO::Memory.new(buffer[0, bytes_read], writable: false)
        while io.pos < io.size
          frame_type_value = VarInt.decode(io)
          frame_length = VarInt.decode(io)

          validate_control_frame_allowed(frame_type_value)

          if FrameType.from_value?(frame_type_value).nil?
            # RFC 9114 Section 7.2.8: Unknown frame types MUST be ignored, however long,
            # without buffering the payload.
            skip_unknown_frame_payload(io, quic_stream, frame_length, buffer)
            next
          end

          Frame.validate_length(frame_length)
          payload = Bytes.new(frame_length.to_i32)
          io.read_fully(payload) if frame_length > 0
          payload_io = IO::Memory.new(payload, writable: false)
          process_control_frame(frame_type_value, frame_length, payload_io)
        end
      end
    rescue ex : HTTP3::Exception
      Log.error(exception: ex) { "Error processing control stream: #{ex.error_code} (0x#{ex.error_code.to_u64.to_s(16)})" }
      handle_critical_stream_http3_error(ex)
    rescue ex
      Log.error(exception: ex) { "Error processing control stream" }
      check_and_close_on_critical_stream_error(quic_stream.id)
    end

    private def skip_unknown_frame_payload(io : IO::Memory, quic_stream : AnyStream, frame_length : UInt64, scratch : Bytes) : Nil
      remaining = frame_length
      buffered = (io.size - io.pos).to_u64
      if buffered > 0
        consume = Math.min(remaining, buffered)
        io.pos += consume.to_i32
        remaining -= consume
      end

      while remaining > 0 && !@closing
        to_read = Math.min(remaining, scratch.size.to_u64).to_i32
        read_bytes = quic_stream.read(scratch[0, to_read])
        if read_bytes == 0
          unless quic_stream.finished_reading?
            sleep 1.millisecond
            next
          end
          raise_critical_stream_closed("Control stream closed")
        end
        remaining -= read_bytes.to_u64
      end
    end

    private def process_control_frame(frame_type_value : UInt64, frame_length : UInt64, payload_io : IO)
      validate_control_frame_allowed(frame_type_value)

      case frame_type_value
      when FrameType::SETTINGS.value
        handle_control_settings_frame(payload_io, frame_length)
      when FrameType::GOAWAY.value
        handle_control_goaway_frame(payload_io, frame_length)
      when FrameType::PRIORITY_UPDATE.value
        handle_control_priority_update_frame(payload_io, frame_length)
      when FrameType::MAX_PUSH_ID.value
        handle_max_push_id(MaxPushIdFrame.decode(payload_io, frame_length))
      when FrameType::CANCEL_PUSH.value
        handle_cancel_push(CancelPushFrame.decode(payload_io, frame_length))
      when FrameType::ORIGIN.value
        handle_origin(OriginFrame.decode(payload_io, frame_length))
      when FrameType::PUSH_PRIORITY_UPDATE.value
        handle_push_priority_update(PushPriorityUpdateFrame.decode(payload_io, frame_length))
      else
        Log.warn { "Unexpected frame type 0x#{frame_type_value.to_s(16)} on control stream, ignoring" }
      end
    end

    private def validate_control_frame_allowed(frame_type_value : UInt64)
      unless @peer_control_stream_settings_received
        if frame_type_value != FrameType::SETTINGS.value
          error = HTTP3::Exception.new(HTTP3::Error::MISSING_SETTINGS,
            "First frame on control stream must be SETTINGS, got 0x#{frame_type_value.to_s(16)}")
          set_error(error)
          raise error
        end
      end

      if frame_type_value == FrameType::DATA.value ||
         frame_type_value == FrameType::HEADERS.value ||
         frame_type_value == FrameType::PUSH_PROMISE.value
        error = HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
          "Frame type 0x#{frame_type_value.to_s(16)} not allowed on control stream")
        set_error(error)
        raise error
      end

      if frame_type_value == 0x02 || frame_type_value == 0x06 || frame_type_value == 0x08 || frame_type_value == 0x09
        error = HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
          "Reserved HTTP/2 frame type 0x#{frame_type_value.to_s(16)} received")
        set_error(error)
        raise error
      end
    end

    private def handle_control_settings_frame(payload_io : IO, frame_length : UInt64)
      if @peer_control_stream_settings_received
        error = HTTP3::Exception.new(HTTP3::Error::FRAME_UNEXPECTED,
          "Duplicate SETTINGS frame on control stream")
        set_error(error)
        raise error
      end
      @peer_control_stream_settings_received = true
      settings = SettingsFrame.decode(payload_io, frame_length)
      peer_settings = settings.as_settings
      @peer_settings = peer_settings
      Log.debug { "Received peer SETTINGS: #{peer_settings.inspect}" }

      if capacity = peer_settings.qpack_max_table_capacity
        @qpack_encoder.dynamic_table.update_max_size(capacity.to_i32)
        Log.debug { "Applied QPACK max table capacity: #{capacity}" }
      end

      if peer_settings.h3_datagram && @settings.h3_datagram
        @datagram_enabled = true
        Log.debug { "HTTP/3 datagrams enabled" }
      end
    end

    private def handle_control_goaway_frame(payload_io : IO, frame_length : UInt64)
      goaway = GoawayFrame.decode(payload_io, frame_length)
      if (prev = @received_goaway_stream_id) && goaway.stream_id > prev
        error = HTTP3::Exception.new(HTTP3::Error::ID_ERROR,
          "GOAWAY stream ID increased from #{prev} to #{goaway.stream_id}")
        set_error(error)
        raise error
      end
      @received_goaway_stream_id = goaway.stream_id
      Log.info { "Received GOAWAY, stream_id=#{goaway.stream_id}" }

      @streams.each do |stream_id, stream|
        if stream_id >= goaway.stream_id
          stream.close_with_error(HTTP3::Error::REQUEST_CANCELLED)
          Log.debug { "Cancelled stream #{stream_id} due to GOAWAY" }
        end
      end
    end

    private def handle_control_priority_update_frame(payload_io : IO, frame_length : UInt64)
      priority_update = PriorityUpdateFrame.decode(payload_io, frame_length)
      if stream = @streams[priority_update.element_id]?
        begin
          new_priority = Priority.parse(priority_update.priority_field_value)
          @scheduler.update_priority(stream, new_priority)
          Log.debug { "Updated priority for stream #{priority_update.element_id}: #{new_priority}" }
        rescue ArgumentError
          Log.warn { "Invalid priority field value: #{priority_update.priority_field_value}" }
        end
      else
        Log.debug { "Received PRIORITY_UPDATE for unknown stream #{priority_update.element_id}" }
      end
    end

    # Handle ORIGIN frame (RFC 9412)
    private def handle_origin(frame : OriginFrame)
      # Store the list of origins this connection can serve
      # This enables connection coalescing for multiple origins
      Log.info { "Received ORIGIN frame with #{frame.origins.size} origins: #{frame.origins.inspect}" }
      # Applications can use this information to determine if requests
      # for different origins can be sent over this connection
    end
  end
end
