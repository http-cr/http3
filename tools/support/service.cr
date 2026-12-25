require "digest/sha256"
require "../../src/http3"

# What the servers of all tools offer. The aioquic one in tools/interop_aioquic.py
# does the same.
#
# * `/` is a page for browsers
# * `/bytes/SIZE` has that many bytes, see `Service.content`
# * `/echo` sends back the body
# * `/digest` sends the size and digest of the body
# * `/headers` sends back all headers that begin with `x-`, and trailers
# * extended CONNECT with the protocol `echo` sends back data and datagrams
class Service
  include HTTP::Handler

  # A repeating block, whose size is odd so that nothing lines up with it.
  private BLOCK = Bytes.new(65_521) { |i| ((i &* 31) ^ (i >> 8)).to_u8! }

  PAGE = <<-HTML
    <!doctype html>
    <html>
      <head><title>waiting</title><link rel="icon" href="data:,"></head>
      <body>
        <p id="result">waiting</p>
        <script>
          (async () => {
            const digest = async (data) =>
              Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", data)), (b) => b.toString(16).padStart(2, "0")).join("");
            const results = await Promise.all(Array.from({length: 30}, async (_, index) => {
              const content = await (await fetch(`/bytes/${index * 10007}`)).arrayBuffer();
              const reply = await (await fetch("/digest", {method: "POST", body: content})).text();
              return reply === `${content.byteLength} ${await digest(content)}` && content.byteLength === index * 10007;
            }));
            const protocols = performance.getEntriesByType("resource").map((entry) => entry.nextHopProtocol);
            protocols.push(performance.getEntriesByType("navigation")[0].nextHopProtocol);
            const others = protocols.filter((protocol) => protocol !== "h3");
            const passed = results.every((result) => result) && protocols.length === 61 && others.length === 0;
            document.getElementById("result").textContent =
              passed ? "PASSED with 61 requests over h3" : `FAILED ${JSON.stringify({results, protocols})}`;
          })().catch((error) => { document.getElementById("result").textContent = `FAILED ${error}`; });
        </script>
      </body>
    </html>
    HTML

  # Yields the first *size* bytes of what `/bytes/SIZE` sends.
  def self.content(size : Int64, & : Bytes ->) : Nil
    while size > 0
      count = Math.min(size, BLOCK.size)
      yield BLOCK[0, count]
      size -= count
    end
  end

  # An IO with the same.
  class Content < IO
    def initialize(@size : Int64)
      @position = 0_i64
    end

    def read(slice : Bytes) : Int32
      offset = (@position % BLOCK.size).to_i
      count = Math.min(Math.min(slice.size, BLOCK.size - offset), @size - @position).to_i
      BLOCK[offset, count].copy_to(slice)
      @position += count
      count
    end

    def write(slice : Bytes) : NoReturn
      raise IO::Error.new("Read only")
    end
  end

  # The size and digest of what is left of *io*, as `/digest` sends them.
  def self.digest(io : IO) : String
    digest = Digest::SHA256.new
    size = 0_i64
    buffer = Bytes.new(65_536)
    while (count = io.read(buffer)) > 0
      digest.update(buffer[0, count])
      size += count
    end
    "#{size} #{digest.hexfinal}"
  end

  def call(context : HTTP::Server::Context) : Nil
    request, response = context.request, context.response
    case path = request.path
    when "/"
      response.content_type = "text/html; charset=utf-8"
      response.print PAGE
    when "/echo"    then request.body.try { |body| IO.copy(body, response) }
    when "/digest"  then response.print Service.digest(request.body || IO::Memory.new)
    when "/headers" then return_headers(request, response)
    when .starts_with?("/bytes/")
      size = path.lchop("/bytes/").to_i64? || return response.respond_with_status(:bad_request)
      response.content_length = size
      Service.content(size) { |slice| response.write(slice) }
    else response.respond_with_status(:not_found)
    end
  end

  private def return_headers(request, response) : Nil
    request.headers.each { |name, values| response.headers[name] = values if name.downcase.starts_with?("x-") }
    request.body.try(&.skip_to_end)
    if request.is_a?(HTTP3::Server::Request) && response.is_a?(HTTP3::Server::Response)
      request.trailers.try { |trailers| response.trailers.merge!(trailers.to_h) }
    end
    response.print "x"
  end

  class Echo < HTTP3::Extension
    def datagrams? : Bool
      true
    end

    def protocols : Enumerable(String)
      {"echo"}
    end

    def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
      Handler.new
    end

    class Handler < HTTP3::Extension::Handler
      def accept_connect(request : HTTP3::ConnectRequest) : Nil
        tunnel = request.accept
        spawn do
          while datagram = tunnel.receive_datagram
            tunnel.send_datagram(datagram)
          end
        rescue QUIC::Error
          # The connection is over, or the client has no datagrams.
        end
        IO.copy(tunnel, tunnel)
      end
    end
  end
end
