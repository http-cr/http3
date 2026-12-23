module HTTP3
  class Connection
    private def handle_peer_qpack_encoder_stream(quic_stream : AnyStream)
      if @peer_encoder_stream_id
        error = HTTP3::Exception.new(HTTP3::Error::STREAM_CREATION_ERROR, "Duplicate QPACK encoder stream")
        set_error(error)
        close(error.error_code)
        return
      end

      @peer_encoder_stream_id = quic_stream.id
      spawn process_qpack_encoder_stream(quic_stream)
    end

    private def handle_peer_qpack_decoder_stream(quic_stream : AnyStream)
      if @peer_decoder_stream_id
        error = HTTP3::Exception.new(HTTP3::Error::STREAM_CREATION_ERROR, "Duplicate QPACK decoder stream")
        set_error(error)
        close(error.error_code)
        return
      end

      @peer_decoder_stream_id = quic_stream.id
      spawn process_qpack_decoder_stream(quic_stream)
    end

    # Pre-validate first QPACK encoder instruction synchronously
    # RFC 9204 Section 4.1.3: Set Dynamic Table Capacity must not exceed limit
    # Consumes and validates the first instruction if present
    private def peek_and_validate_first_encoder_instruction(quic_stream : AnyStream)
      # Read first byte to determine instruction type
      first_byte_buffer = Bytes.new(1)
      bytes_read = quic_stream.read(first_byte_buffer)

      # If no data yet, that's fine - encoder stream might not have data immediately
      return if bytes_read == 0

      first_byte = first_byte_buffer[0]

      # Check if this is Set Dynamic Table Capacity (001xxxxx)
      if (first_byte & 0xE0) == 0x20
        # Pattern: 001 Capacity(5+)
        # Decode the capacity value
        mask = (1_u8 << 5) - 1
        value = first_byte.to_u64 & mask

        # Check if we need to read more bytes for the integer
        if value == mask
          # Multi-byte varint
          more_bytes = Bytes.new(8)
          bytes_read = quic_stream.read(more_bytes)

          io = IO::Memory.new
          io.write_byte(first_byte)
          io.write(more_bytes[0, bytes_read])
          io.rewind
          capacity = decode_prefixed_integer(io, first_byte, 5)
        else
          # Single byte varint
          capacity = value
        end

        # RFC 9204 Section 4.1.3: Capacity must not exceed the value of SETTINGS_QPACK_MAX_TABLE_CAPACITY
        max_capacity = @settings.qpack_max_table_capacity
        if capacity > max_capacity
          error = HTTP3::Exception.new(HTTP3::Error::QPACK_ENCODER_STREAM_ERROR,
            "Set Dynamic Table Capacity (#{capacity}) exceeds limit (#{max_capacity})")
          set_error(error)
          raise error
        end

        Log.debug { "Pre-validated QPACK encoder instruction: Set Dynamic Table Capacity = #{capacity}" }
      end

      # Instruction validated (or is other instruction type which will be validated by decoder)
    end

    # Pre-validate first QPACK decoder instruction synchronously
    # RFC 9204 Section 4.4.3: Insert Count Increment MUST NOT be 0
    # Consumes and validates the first instruction, fiber will process remaining
    private def peek_and_validate_first_decoder_instruction(quic_stream : AnyStream)
      # Read first byte to determine instruction type
      first_byte_buffer = Bytes.new(1)
      bytes_read = quic_stream.read(first_byte_buffer)

      # If no data yet, that's fine - decoder stream might not have data immediately
      return if bytes_read == 0

      first_byte = first_byte_buffer[0]

      # Check if this is Insert Count Increment (00xxxxxx)
      if (first_byte & 0xC0) == 0x00
        # Pattern: 00 Increment(6+)
        # Need to decode prefixed integer
        mask = (1_u8 << 6) - 1
        value = first_byte.to_u64 & mask

        # Check if we need to read more bytes for the integer
        if value == mask
          # Multi-byte varint, need to read continuation bytes
          # Read enough bytes to handle the varint
          more_bytes = Bytes.new(8)
          bytes_read = quic_stream.read(more_bytes)

          # Decode the full integer
          io = IO::Memory.new
          io.write_byte(first_byte)
          io.write(more_bytes[0, bytes_read])
          io.rewind
          increment = decode_prefixed_integer(io, first_byte, 6)
        else
          # Single byte varint
          increment = value
        end

        # RFC 9204 Section 4.4.3: Insert Count Increment of 0 is invalid
        if increment == 0
          error = HTTP3::Exception.new(HTTP3::Error::QPACK_DECODER_STREAM_ERROR,
            "Insert Count Increment cannot be zero")
          set_error(error)
          raise error
        end

        Log.debug { "Pre-validated QPACK decoder instruction: Insert Count Increment = #{increment}" }
      end

      # Instruction validated (or is Section Ack/Stream Cancellation which are always valid)
      # Fiber will continue processing from current stream position
    end

    private def process_qpack_encoder_stream(quic_stream : AnyStream)
      buffer = Bytes.new(16384)
      loop do
        break if @closing
        bytes_read = quic_stream.read(buffer)

        if bytes_read == 0
          unless quic_stream.finished_reading?
            sleep 1.millisecond
            next
          end
          raise_critical_stream_closed("QPACK encoder stream closed")
        end

        @qpack_decoder.process_encoder_instructions(buffer[0, bytes_read])
      end
    rescue ex : HTTP3::Exception
      Log.error(exception: ex) { "Error processing QPACK encoder stream" }
      handle_critical_stream_http3_error(ex)
    rescue ex : QPACK::EncoderStreamError | OverflowError | ArgumentError
      Log.error(exception: ex) { "QPACK encoder stream error" }
      error = if quic_stream.finished_reading? && ex.cause.is_a?(IO::EOFError)
                HTTP3::Exception.new(HTTP3::Error::CLOSED_CRITICAL_STREAM, "QPACK encoder stream closed mid-instruction")
              else
                HTTP3::Exception.new(HTTP3::Error::QPACK_ENCODER_STREAM_ERROR, ex.message || "QPACK encoder stream error")
              end
      set_error(error)
      close(error.error_code)
    rescue ex
      Log.error(exception: ex) { "Error processing QPACK encoder stream" }
      check_and_close_on_critical_stream_error(quic_stream.id)
    end

    private def process_qpack_decoder_stream(quic_stream : AnyStream)
      buffer = Bytes.new(16384)
      loop do
        break if @closing
        bytes_read = quic_stream.read(buffer)

        if bytes_read == 0
          unless quic_stream.finished_reading?
            sleep 1.millisecond
            next
          end
          raise_critical_stream_closed("QPACK decoder stream closed")
        end

        process_decoder_instructions(buffer[0, bytes_read])
      end
    rescue ex : HTTP3::Exception
      Log.error(exception: ex) { "Error processing QPACK decoder stream" }
      handle_critical_stream_http3_error(ex)
    rescue ex : OverflowError | ArgumentError
      Log.error(exception: ex) { "QPACK decoder stream error (invalid data)" }
      error = HTTP3::Exception.new(HTTP3::Error::QPACK_DECODER_STREAM_ERROR, ex.message || "Invalid decoder instruction")
      set_error(error)
      close(error.error_code)
    rescue ex
      Log.error(exception: ex) { "Error processing QPACK decoder stream" }
      check_and_close_on_critical_stream_error(quic_stream.id)
    end

    # Process decoder instructions from peer
    # RFC 9204 Section 4.4: Decoder Instructions
    #
    # These instructions inform our encoder about the peer decoder's state:
    # - Section Acknowledgment: Peer successfully decoded a header section
    # - Stream Cancellation: Peer cancelled a stream, can release references
    # - Insert Count Increment: Peer acknowledged dynamic table entries
    private def process_decoder_instructions(data : Bytes)
      io = IO::Memory.new(data, writable: false)

      while io.pos < io.size
        # Peek at first byte to determine instruction type
        first_byte = io.read_byte
        return unless first_byte # End of stream

        case first_byte & 0xC0 # Check top 2 bits
        when 0x80              # 10xxxxxx - Section Acknowledgment (RFC 9204 Section 4.4.1)
          # Pattern: 1 StreamID(7+)
          # This instruction tells us the peer successfully decoded a header section
          stream_id = decode_prefixed_integer(io, first_byte, 7)

          @qpack_encoder.acknowledge_stream(stream_id)
          Log.debug { "Received Section Acknowledgment for stream #{stream_id}" }
        when 0x40 # 01xxxxxx - Stream Cancellation (RFC 9204 Section 4.4.2)
          # Pattern: 01 StreamID(6+)
          # This instruction tells us a stream was cancelled, so we can release references
          stream_id = decode_prefixed_integer(io, first_byte, 6)

          @qpack_encoder.cancel_stream(stream_id)
          Log.debug { "Received Stream Cancellation for stream #{stream_id}" }
        when 0x00 # 00xxxxxx - Insert Count Increment (RFC 9204 Section 4.4.3)
          # Pattern: 00 Increment(6+)
          # This instruction tells us the peer has processed dynamic table entries
          increment = decode_prefixed_integer(io, first_byte, 6)

          # RFC 9204 Section 4.4.3: Insert Count Increment of 0 is invalid
          if increment == 0
            error = HTTP3::Exception.new(HTTP3::Error::QPACK_DECODER_STREAM_ERROR,
              "Insert Count Increment cannot be zero")
            set_error(error) # Set BEFORE raise to mark as first error
            raise error
          end

          @qpack_encoder.update_known_received_count(@qpack_encoder.known_received_count + increment)
          Log.debug { "Received Insert Count Increment: #{increment} (peer acknowledged more entries)" }
        else
          # Unknown instruction type - log warning but continue processing
          # This allows forward compatibility with future QPACK extensions
          Log.warn { "Unknown decoder instruction type: 0x#{first_byte.to_s(16)}, skipping" }
        end
      end
    rescue ex
      # Log errors but don't crash the connection
      Log.error(exception: ex) { "Error processing decoder instructions" }
      # Re-raise if this is a critical HTTP/3 error
      raise ex if ex.is_a?(HTTP3::Exception)
    end

    # Decode prefixed integer from QPACK stream (RFC 9204 Section 3.1.1)
    private def decode_prefixed_integer(io : IO, first_byte : UInt8, prefix_bits : Int32) : UInt64
      mask = (1_u8 << prefix_bits) - 1
      value = (first_byte & mask).to_u64

      # If all prefix bits are set, continue reading
      if value == mask.to_u64
        m = 0
        loop do
          byte = io.read_byte
          raise "Unexpected end of stream" unless byte

          value += ((byte & 0x7F).to_u64 << m)
          m += 7

          break if (byte & 0x80) == 0
        end
      end

      value
    end

    # :nodoc:
    # Sends a QPACK Insert Count Increment instruction on the local decoder
    # stream if new dynamic table insertions have been acknowledged since the
    # last increment (RFC 9204 Section 4.4.3).
    #
    # ```
    # conn.send_insert_count_increment_if_needed
    # ```
    def send_insert_count_increment_if_needed
      current_known = @qpack_decoder.known_received_count
      increment = current_known - @last_sent_known_received_count

      # Only send if there's a meaningful increment (>0)
      if increment > 0
        instruction = @qpack_decoder.insert_count_increment(increment)

        if decoder_stream = @decoder_stream
          decoder_stream.write(instruction)
          @last_sent_known_received_count = current_known
          Log.debug { "Sent Insert Count Increment: #{increment} (total: #{current_known})" }
        end
      end
    end
  end
end
