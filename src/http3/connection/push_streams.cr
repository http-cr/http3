module HTTP3
  class Connection
    # Process a push stream (RFC 9114 Section 4.6)
    private def process_push_stream(quic_stream : AnyStream)
      # Read Push ID from stream
      push_id = read_push_id(quic_stream)

      # RFC 9114 Section 4.6: Clients MUST reject pushes with IDs greater than advertised MAX_PUSH_ID
      # (Only relevant when we're a client receiving pushes)
      if @role == Role::Client && @received_max_push_id && push_id > @max_push_id
        error = HTTP3::Exception.new(HTTP3::Error::ID_ERROR,
          "Received push ID #{push_id} exceeds advertised MAX_PUSH_ID (#{@max_push_id})")
        set_error(error)
        raise error
      end

      # Check if this push was cancelled
      if @cancelled_push_ids.includes?(push_id)
        Log.debug { "Push stream #{quic_stream.id} for cancelled push ID #{push_id}, closing" }
        quic_stream.close(error_code: HTTP3::Error::REQUEST_CANCELLED.to_u64)
        return
      end

      # Check for duplicate push ID
      if @push_streams.has_key?(push_id)
        error = HTTP3::Exception.new(HTTP3::Error::ID_ERROR,
          "Duplicate push ID #{push_id}")
        set_error(error)
        raise error
      end

      # Create stream wrapper
      stream = Stream.new(self, quic_stream)
      @push_streams[push_id] = stream

      Log.debug { "Processing push stream #{quic_stream.id} for push ID #{push_id}" }

      # Read push response (HEADERS and DATA frames)
      # Application can process these via callbacks or by reading the stream
      @on_stream.try &.call(stream)
    rescue ex
      Log.error(exception: ex) { "Error processing push stream" }
    end

    # Read Push ID from a push stream
    private def read_push_id(quic_stream : AnyStream) : UInt64
      # Read first bytes to get the Push ID (varint)
      first_byte_buffer = Bytes.new(1)
      bytes_read = quic_stream.read(first_byte_buffer)

      if bytes_read == 0
        raise "Stream closed before Push ID could be read"
      end

      first_byte = first_byte_buffer[0]
      length_prefix = (first_byte >> 6) & 0x03

      # Determine how many additional bytes we need
      total_bytes_needed = case length_prefix
                           when 0x00 then 1 # 1 byte total
                           when 0x01 then 2 # 2 bytes total
                           when 0x02 then 4 # 4 bytes total
                           when 0x03 then 8 # 8 bytes total
                           else           raise "Invalid varint length prefix"
                           end

      # Read remaining bytes if needed
      if total_bytes_needed > 1
        remaining_bytes = Bytes.new(total_bytes_needed - 1)
        bytes_read = quic_stream.read(remaining_bytes)
        raise "Stream closed before Push ID could be read" if bytes_read < remaining_bytes.size

        # Combine bytes and decode
        all_bytes = Bytes.new(total_bytes_needed)
        all_bytes[0] = first_byte
        remaining_bytes.copy_to(all_bytes[1, remaining_bytes.size])
        VarInt.decode(all_bytes)
      else
        # Single byte varint
        (first_byte & 0x3F).to_u64
      end
    end

    # Handle MAX_PUSH_ID frame (RFC 9114 Section 7.2.7)
    private def handle_max_push_id(frame : MaxPushIdFrame)
      # RFC 9114 Section 7.2.7: MAX_PUSH_ID must not decrease
      if @received_max_push_id && frame.push_id < @max_push_id
        error = HTTP3::Exception.new(HTTP3::Error::ID_ERROR,
          "MAX_PUSH_ID decreased from #{@max_push_id} to #{frame.push_id}")
        set_error(error)
        raise error
      end

      @max_push_id = frame.push_id
      @received_max_push_id = true
      Log.debug { "Received MAX_PUSH_ID: #{frame.push_id}" }
    end

    # Handle CANCEL_PUSH frame (RFC 9114 Section 7.2.3)
    private def handle_cancel_push(frame : CancelPushFrame)
      push_id = frame.push_id

      # RFC 9114 Section 7.2.3: Server MUST treat CANCEL_PUSH referencing a push ID
      # greater than or equal to MAX_PUSH_ID (or when no MAX_PUSH_ID was received) as H3_ID_ERROR.
      if @role == Role::Server && (!@received_max_push_id || push_id >= @max_push_id)
        error = HTTP3::Exception.new(HTTP3::Error::ID_ERROR,
          "CANCEL_PUSH references disallowed push ID #{push_id}")
        set_error(error)
        raise error
      end

      # Mark this push ID as cancelled
      @cancelled_push_ids.add(push_id)

      # If we have a push stream for this push ID, close it
      if push_stream = @push_streams[push_id]?
        push_stream.close_with_error(HTTP3::Error::REQUEST_CANCELLED)
        @push_streams.delete(push_id)
        Log.debug { "Cancelled push stream for push ID #{push_id}" }
      else
        Log.debug { "Received CANCEL_PUSH for push ID #{push_id} (no stream yet)" }
      end
    end

    # Handle PUSH_PRIORITY_UPDATE frame (RFC 9218 Section 7.1)
    private def handle_push_priority_update(frame : PushPriorityUpdateFrame)
      # Update priority for the specified push stream
      push_id = frame.push_id
      if push_stream = @push_streams[push_id]?
        begin
          push_stream.priority = Priority.parse(frame.priority_field_value)
          Log.debug { "Updated priority for push stream #{push_id}: #{push_stream.priority}" }
        rescue ArgumentError
          Log.warn { "Invalid priority field value: #{frame.priority_field_value}" }
        end
      else
        # RFC 9218 Section 7.1: PUSH_PRIORITY_UPDATE for unknown push is ignored
        Log.debug { "Received PUSH_PRIORITY_UPDATE for unknown push #{push_id}" }
      end
    end

    # Sends a `PUSH_PROMISE` frame on `request_stream` with the promised
    # request `headers` and opens the corresponding unidirectional push stream
    # (server only, RFC 9114 Section 4.6).
    #
    # Returns the newly opened push `Stream`, or `nil` if the client has not
    # sent `MAX_PUSH_ID`, the push limit has been reached, or the push ID was
    # already cancelled.
    #
    # ```
    # push_headers = HTTP::Headers{
    #   ":method"    => "GET",
    #   ":scheme"    => "https",
    #   ":authority" => "example.com",
    #   ":path"      => "/style.css",
    # }
    # if push_stream = conn.push_promise(request_stream, push_headers)
    #   push_stream.send_headers(HTTP::Headers{":status" => "200"})
    #   push_stream.send_data("body{}".to_slice, fin: true)
    # end
    # ```
    def push_promise(request_stream : Stream, headers : HTTP::Headers) : Stream?
      # Only servers can push
      unless @role == Role::Server
        raise HTTP3::Exception.new(HTTP3::Error::GENERAL_PROTOCOL_ERROR,
          "Only servers can send push promises")
      end

      # RFC 9114 Section 4.6: Server MUST NOT send push promises until it receives MAX_PUSH_ID
      unless @received_max_push_id
        Log.warn { "Cannot push: client has not sent MAX_PUSH_ID frame" }
        return
      end

      # Check if we've exceeded the push limit advertised by client
      if @next_push_id > @max_push_id
        Log.warn { "Cannot push: push ID #{@next_push_id} exceeds MAX_PUSH_ID (#{@max_push_id})" }
        return
      end

      push_id = @next_push_id
      @next_push_id += 1

      # Check if this push was already cancelled
      if @cancelled_push_ids.includes?(push_id)
        Log.debug { "Push ID #{push_id} was pre-cancelled" }
        return
      end

      # Encode the push promise headers
      encoded_headers, encoder_instructions, _required_insert_count, _blocks = @qpack_encoder.encode(headers, request_stream.quic_stream.id)

      # Send encoder instructions if any
      unless encoder_instructions.empty?
        if encoder_stream = @encoder_stream
          encoder_stream.write(encoder_instructions)
        end
      end

      # Send PUSH_PROMISE frame on the request stream
      push_promise_frame = PushPromiseFrame.new(push_id, encoded_headers)
      request_stream.quic_stream.write(push_promise_frame.encode)

      Log.debug { "Sent PUSH_PROMISE with push ID #{push_id} on stream #{request_stream.quic_stream.id}" }

      # Open a unidirectional push stream
      quic_stream = @quic_session.open_stream(:unidirectional)

      # Write the push stream type (0x01) and push ID
      quic_stream.write(VarInt.encode(0x01_u64))
      quic_stream.write(VarInt.encode(push_id))

      # Create the push stream
      push_stream = Stream.new(self, quic_stream)
      @push_streams[push_id] = push_stream

      push_stream
    end
  end
end
