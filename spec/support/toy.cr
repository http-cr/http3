# An extension that uses everything that extensions can: a chat between two sides,
# whose sessions begin with a CONNECT request and may have streams and datagrams,
# much like WebTransport.
#
# Every stream of a session begins with the ID of the session.
class Toy < HTTP3::Extension
  VERSION     = 0x7a7a_u64
  STREAM_TYPE =   0x54_u64
  FRAME_TYPE  =   0x41_u64

  # What happened, on all connections.
  getter events = Channel(String).new(100)
  # The streams that belong to sessions, and their type, after the ID was read.
  getter streams = Channel({UInt64, UInt64, QUIC::Stream}).new(100)
  getter tunnels = Channel(HTTP3::Tunnel).new(100)
  getter? datagrams : Bool

  def initialize(*, @datagrams = true, @hold_streams = false, @respond : (HTTP3::ConnectRequest, Toy) -> = ->(request : HTTP3::ConnectRequest, toy : Toy) { toy.echo(request) })
  end

  def settings : Hash(UInt64, UInt64)
    {VERSION => 3_u64}
  end

  def protocols : Enumerable(String)
    {"toy"}
  end

  def stream_types : Enumerable(UInt64)
    {STREAM_TYPE}
  end

  def frame_types : Enumerable(UInt64)
    {FRAME_TYPE}
  end

  def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
    Handler.new(self, connection)
  end

  def hold_streams? : Bool
    @hold_streams
  end

  # Accepts, and sends back everything.
  def echo(request : HTTP3::ConnectRequest) : Nil
    tunnel = request.accept(HTTP::Headers{"X-Path" => request.head.path.to_s})
    tunnels.send(tunnel)
    spawn do
      while data = tunnel.receive_datagram
        tunnel.send_datagram(data)
      end
    rescue QUIC::DatagramError
    end
    IO.copy(tunnel, tunnel)
  end

  def respond(request) : Nil
    @respond.call(request, self)
  end

  class Handler < HTTP3::Extension::Handler
    getter connection : HTTP3::Connection

    def initialize(@toy : Toy, @connection)
    end

    def accept_stream(type : UInt64, stream : QUIC::Stream) : Nil
      @toy.streams.send({type, HTTP3::Varint.read(stream), stream})
    end

    def accept_connect(request : HTTP3::ConnectRequest) : Nil
      @toy.respond(request)
    end

    def going_away : Nil
      @toy.events.send("going away")
    end

    def connection_closed(reason : QUIC::CloseReason) : Nil
      @toy.events.send("closed #{reason.code}")
    end
  end
end
