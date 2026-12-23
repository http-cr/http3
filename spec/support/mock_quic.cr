# Mock QUIC implementation for testing HTTP/3 without a working QUIC layer
#
# This provides in-memory simulation of QUIC sessions and streams,
# allowing HTTP/3 development to proceed independently of QUIC completion.

require "../../src/http3/stream_protocol"

module MockQUIC
  # Mock QUIC Session that simulates connection management
  class Session
    include HTTP3::SessionProtocol
    enum Role
      Client
      Server
    end

    getter streams : Hash(UInt64, Stream)
    getter role : Role
    property on_stream_open : Proc(UInt64, Nil)?
    property on_handshake_completed : Proc(Nil)?

    @next_bidi_stream_id : UInt64
    @next_uni_stream_id : UInt64
    @started : Bool

    def initialize(@role : Role = Role::Server)
      @streams = {} of UInt64 => Stream
      @started = false

      # Stream IDs follow QUIC spec:
      # Client-initiated bidi: 0, 4, 8, ...
      # Server-initiated bidi: 1, 5, 9, ...
      # Client-initiated uni: 2, 6, 10, ...
      # Server-initiated uni: 3, 7, 11, ...
      if @role == Role::Client
        @next_bidi_stream_id = 0_u64
        @next_uni_stream_id = 2_u64
      else
        @next_bidi_stream_id = 1_u64
        @next_uni_stream_id = 3_u64
      end
    end

    def start
      @started = true
      @on_handshake_completed.try &.call
      self
    end

    def handshake_completed? : Bool
      @started
    end

    def started?
      @started
    end

    # Open a new stream (locally initiated)
    def open_stream(kind : Stream::Kind | Symbol = Stream::Kind::Bidirectional) : Stream
      stream_kind = case kind
                    when Stream::Kind
                      kind
                    when :bidirectional
                      Stream::Kind::Bidirectional
                    when :unidirectional
                      Stream::Kind::Unidirectional
                    else
                      raise ArgumentError.new("Invalid stream kind: #{kind}")
                    end

      stream_id = case stream_kind
                  when Stream::Kind::Bidirectional
                    id = @next_bidi_stream_id
                    @next_bidi_stream_id += 4
                    id
                  when Stream::Kind::Unidirectional
                    id = @next_uni_stream_id
                    @next_uni_stream_id += 4
                    id
                  else
                    raise "Unknown stream kind"
                  end

      stream = Stream.new(self, stream_id, stream_kind)
      @streams[stream_id] = stream

      @on_stream_open.try &.call(stream_id)
      stream
    end

    # Get an existing stream by ID
    def stream?(id : UInt64) : Stream?
      @streams[id]?
    end

    # Simulate receiving a stream from the peer
    # This is used in tests to inject streams as if they came from the remote
    def receive_stream(stream_id : UInt64, kind : Stream::Kind = Stream::Kind::Bidirectional)
      stream = Stream.new(self, stream_id, kind)
      @streams[stream_id] = stream
      @on_stream_open.try &.call(stream_id)
      stream
    end

    def close_stream(id : UInt64)
      @streams.delete(id)
    end

    # Send a QUIC datagram (for testing HTTP/3 datagrams)
    # In mock implementation, store for test verification
    @sent_datagrams : Array(Bytes) = [] of Bytes

    def send_datagram(data : Bytes)
      @sent_datagrams << data
    end

    # Get sent datagrams (for test verification)
    def sent_datagrams : Array(Bytes)
      @sent_datagrams
    end

    # Simulate receiving data from the network
    # In a real QUIC implementation, this would decrypt and process datagrams
    def receive_datagram(payload : Bytes)
      # For mocking, we don't actually process QUIC packets
      # Tests will directly inject data into streams instead
    end

    # Close the QUIC session with an optional error code
    def close(error_code : UInt64 = 0_u64)
      # In mock implementation, just clear all streams
      @streams.clear
      @started = false
    end

    # Gracefully shutdown the session
    def shutdown_gracefully(drain_timeout : Time::Span = 5.seconds, &) : Nil
      # Allow application to send shutdown frames (e.g., GOAWAY)
      yield
      # In mock implementation, just close immediately
      close
    end

    # Gracefully shutdown the session (overload without block)
    def shutdown_gracefully(drain_timeout : Time::Span = 5.seconds) : Nil
      # In mock implementation, just close immediately
      close
    end
  end

  # Mock QUIC Stream that provides in-memory I/O
  class Stream
    include HTTP3::StreamProtocol

    enum Kind
      Bidirectional
      Unidirectional
    end

    getter session : Session
    getter id : UInt64
    getter kind : Kind
    getter close_error_code : UInt64?

    # Buffers for simulating stream I/O
    @read_buffer : IO::Memory
    @write_buffer : IO::Memory
    @fin_received : Bool
    @fin_sent : Bool
    @close_error_code : UInt64?

    def initialize(@session : Session, @id : UInt64, @kind : Kind)
      @read_buffer = IO::Memory.new
      @write_buffer = IO::Memory.new
      @fin_received = false
      @fin_sent = false
      @close_error_code = nil
    end

    # === Writing to the stream (data flows to peer) ===

    # Write data to the stream
    def write(data : Bytes) : Int32
      raise "Stream write finished" if @fin_sent
      @write_buffer.write(data)
      data.size
    end

    def write(data : Bytes, fin : Bool) : Int32
      count = write(data)
      finish if fin
      count
    end

    # Mark stream as finished for writing
    def finish
      @fin_sent = true
    end

    def read_byte : UInt8?
      buf = uninitialized StaticArray(UInt8, 1)
      n = read(buf.to_slice)
      n == 0 ? nil : buf[0]
    end

    def read_fully(slice : Bytes) : Nil
      offset = 0
      while offset < slice.size
        n = read(slice[offset..])
        raise IO::EOFError.new("Unexpected EOF") if n == 0
        offset += n
      end
    end

    def finished_writing? : Bool
      @fin_sent
    end

    # Close the stream with an error code
    def close(error_code : UInt64)
      @close_error_code = error_code
      @fin_sent = true
      @fin_received = true
    end

    # Get data that was written (for test verification)
    def written_data : Bytes
      @write_buffer.to_slice
    end

    # Clear written data (for tests that want to check incremental writes)
    def clear_written_data
      @write_buffer.clear
      @write_buffer.rewind
    end

    # === Reading from the stream (data flows from peer) ===

    # Inject data into the stream (simulates receiving from peer)
    # This is the key testing method - allows tests to simulate incoming data
    def inject_data(data : Bytes, fin : Bool = false)
      unless data.empty?
        current_pos = @read_buffer.pos
        @read_buffer.seek(0, IO::Seek::End)
        @read_buffer.write(data)
        @read_buffer.pos = current_pos
      end
      @fin_received = fin if fin
    end

    # Read received data
    def read(buffer : Bytes) : Int32
      @read_buffer.read(buffer)
    end

    def available_to_read : Int32
      (@read_buffer.size - @read_buffer.pos).to_i
    end

    def finished_reading? : Bool
      @fin_received && available_to_read == 0
    end

    # Receive data (called by Session when processing datagrams)
    def receive_data(data : Bytes, fin : Bool)
      inject_data(data, fin)
    end
  end
end
