require "../spec_helper"

private alias Code = HTTP3::ErrorCode

private HELLO = handler do |context|
  context.request.body.try(&.skip_to_end)
  context.response << "hello"
end

# What must happen when a client sends *content* on a request stream: the stream is
# reset, and the connection goes on.
private def expect_stream_error(content : Bytes, code : HTTP3::ErrorCode, handler = HELLO, file = __FILE__, line = __LINE__)
  with_server(handler) do |port|
    RawClient.open(port) do |client|
      Raw.reset_code(client.send(content)).should eq(code.value), file: file, line: line
      client.request(Raw.get("/")).body.should eq("hello"), file: file, line: line
    end
  end
end

private def expect_connection_error(code : HTTP3::ErrorCode, control : Bytes? = Raw.settings, file = __FILE__, line = __LINE__, & : RawClient ->)
  with_server(HELLO) do |port|
    RawClient.open(port, control: control) do |client|
      yield client
      client.close_code.should eq(code.value), file: file, line: line
    end
    # Other connections do not notice.
    RawClient.open(port, &.request(Raw.get("/")).body.should(eq("hello")))
  end
end

private def without(name)
  Raw.request(changed: {name => nil.as(String?)})
end

private def changed(name, value)
  Raw.request(changed: {name => value.as(String?)})
end

describe HTTP3::ServerConnection do
  describe "malformed requests, which are stream errors" do
    {
      "no :method"                        => without(":method"),
      "no :scheme"                        => without(":scheme"),
      "no :path"                          => without(":path"),
      "neither :authority nor host"       => without(":authority"),
      "an empty :authority"               => changed(":authority", ""),
      "userinfo in :authority"            => changed(":authority", "user@localhost"),
      "an empty :path"                    => changed(":path", ""),
      "a :path of another :scheme"        => Raw.request(changed: {":scheme" => "ftp".as(String?), ":path" => "../../x".as(String?)}),
      "a :path that is none"              => changed(":path", "example.com"),
      "a space in :path"                  => changed(":path", "/a b"),
      "a line break in :path"             => changed(":path", "/a\r\nb: c"),
      "* for GET"                         => changed(":path", "*"),
      "an invalid :method"                => changed(":method", "GE T"),
      "an empty :method"                  => changed(":method", ""),
      "only :status"                      => Raw.headers([{":status", "200"}]),
      ":status too"                       => Raw.headers(Raw::REQUEST + [{":status", "200"}]),
      "nothing"                           => Raw.headers([] of {String, String}),
      "an unknown pseudo-header"          => Raw.headers(Raw::REQUEST + [{":unknown", "1"}]),
      "a pseudo-header twice"             => Raw.headers(Raw::REQUEST + [{":path", "/"}]),
      "a pseudo-header after another"     => Raw.headers([{"a", "b"}] + Raw::REQUEST),
      ":protocol without support"         => Raw.headers(Raw::REQUEST + [{":protocol", "websocket"}]),
      "CONNECT with :path"                => changed(":method", "CONNECT"),
      "a host that differs"               => Raw.request({"host", "other"}),
      "two hosts"                         => Raw.request({"host", "localhost"}, {"host", "localhost"}),
      "an upper case name"                => Raw.request({"X-A", "1"}),
      "an empty name"                     => Raw.request({"", "1"}),
      "an invalid name"                   => Raw.request({"a b", "1"}),
      "a line break in a value"           => Raw.request({"a", "b\r\nc: d"}),
      "NUL in a value"                    => Raw.request({"a", "b\0c"}),
      "a value that begins with a space"  => Raw.request({"a", " b"}),
      "a value that ends with a tab"      => Raw.request({"a", "b\t"}),
      "connection"                        => Raw.request({"connection", "close"}),
      "transfer-encoding"                 => Raw.request({"transfer-encoding", "chunked"}),
      "transfer_encoding"                 => Raw.request({"transfer_encoding", "chunked"}),
      "upgrade"                           => Raw.request({"upgrade", "websocket"}),
      "keep-alive"                        => Raw.request({"keep-alive", "1"}),
      "proxy-connection"                  => Raw.request({"proxy-connection", "1"}),
      "te other than trailers"            => Raw.request({"te", "gzip"}),
      "transfer-encoding without :method" => Raw.headers([{":scheme", "https"}, {":authority", "a"}, {":path", "/"}, {"transfer-encoding", "chunked"}]),
      "a content-length with sign"        => Raw.request({"content-length", "+3"}),
      "an empty content-length"           => Raw.request({"content-length", ""}),
      "a content-length too large to be"  => Raw.request({"content-length", "99999999999999999999"}),
      "a content-length that differs"     => Raw.request({"content-length", "0"}, {"content-length", "1"}),
      "content-lengths that differ"       => Raw.request({"content-length", "1"}, {"content-length", "2"}),
      "a content-length without content"  => Raw.request({"content-length", "3"}),
    }.each do |name, content|
      it "detects #{name}" do
        expect_stream_error(content, :message_error, handler { |context|
          raise "It was handled" if context.request.resource != "/" || context.request.headers.has_key?("content-length")
          context.response << "hello"
        })
      end
    end

    it "detects a stream without headers" do
      expect_stream_error(Bytes.empty, :request_incomplete)
      expect_stream_error(Raw.frame(0x21, "grease"), :request_incomplete)
    end

    it "detects content that is not as long as announced" do
      expect_stream_error(Raw.join(Raw.post({"content-length", "3"}), Raw.data("ab")), :message_error)
      expect_stream_error(Raw.join(Raw.post({"content-length", "3"}), Raw.data("ab"), Raw.data("cd")), :message_error)
    end

    it "detects invalid trailers" do
      [{":path", "/"}, {"connection", "close"}, {"Upper", "case"}].each do |field|
        expect_stream_error(Raw.join(Raw.post, Raw.data("ab"), Raw.headers([field])), :message_error)
      end
    end

    it "tells handlers, if the headers were fine" do
      error = Channel(Exception?).new(1)
      careless = handler do |context|
        context.request.body.try(&.skip_to_end)
        error.send(nil)
      rescue exception
        error.send(exception)
        # Handlers may be careless.
        context.response << "All good"
      end
      with_server(careless) do |port|
        RawClient.open(port) do |client|
          stream = client.send(Raw.join(Raw.post({"content-length", "9"}), Raw.data("ab")))
          receive(error).as(HTTP3::StreamError).code.should eq Code::MessageError.value
          Raw.reset_code(stream).should eq Code::MessageError.value
        end
      end
    end

    it "accepts equal content-lengths, empty values, and unusual names" do
      with_server(handler { |context| context.response << context.request.headers["x!#$%&'*+.^_`|~1"].inspect }) do |port|
        RawClient.open(port) do |client|
          client.request(Raw.join(Raw.post({"content-length", "2"}, {"content-length", "2"}, {"x!#$%&'*+.^_`|~1", ""}), Raw.data("ab"))).body.should eq %("")
        end
      end
    end
  end

  describe "frames" do
    it "ignores unknown ones anywhere" do
      with_server(handler { |context| context.response << context.request.body.try(&.gets_to_end) }) do |port|
        RawClient.open(port) do |client|
          grease = Raw.frame(0x21 + 0x1f * 1000, "x" * 100)
          content = Raw.join(grease, Raw.frame(0x21), Raw.post, grease, Raw.data("ab"), grease, Raw.data(""), Raw.data("cd"), grease, Raw.headers([{"a", "b"}]), grease)
          client.request(content).body.should eq "abcd"
        end
      end
    end

    it "accepts any way to split them" do
      with_server(handler { |context| context.response << context.request.headers["a"] << context.request.body.try(&.gets_to_end) }) do |port|
        RawClient.open(port) do |client|
          stream = client.send(Bytes.empty, fin: false)
          Raw.join(Raw.frame(0x4021, "xy"), Raw.post({"a", "b" * 100}), Raw.data("cd")).each do |byte|
            stream.write_byte(byte)
            # So that each is a packet of its own.
            client.session.drain(LIMIT)
          end
          stream.close_write
          Raw.read(stream).body.should eq "b" * 100 + "cd"
        end
      end
    end

    it "goes on after a timeout, wherever it was" do
      patient = handler do |context|
        body = context.request.body.as(HTTP3::Body)
        body.read_timeout = 1.millisecond
        content = IO::Memory.new
        buffer = Bytes.new(100)
        timeouts = 0
        loop do
          size = body.read(buffer)
          break if size == 0
          content.write(buffer[0, size])
        rescue IO::TimeoutError
          timeouts += 1
        end
        context.response << content << ' ' << body.trailers.try(&.["a"]?) << ' ' << (timeouts > 10)
      end
      with_server(patient) do |port|
        RawClient.open(port) do |client|
          # Numbers of several bytes, an unknown frame, and trailers.
          content = Raw.join(Bytes[0x40, 0, 0x40, 2], "ab".to_slice, Bytes[0x40, 0x21, 0x40, 3], "xyz".to_slice, Raw.data("cd"), Raw.headers([{"a", "b"}]))
          stream = client.send(Raw.post, fin: false)
          content.each do |byte|
            stream.write_byte(byte)
            sleep 3.milliseconds
          end
          stream.close_write
          Raw.read(stream).body.should eq "abcd b true"
        end
      end
    end

    it "accepts the longest encodings of numbers" do
      with_server(HELLO) do |port|
        RawClient.open(port) do |client|
          content = Raw.get("/")
          client.request(Raw.join(Bytes[0xc0, 0, 0, 0, 0, 0, 0, 1, 0x40], content + 1)).body.should eq "hello"
        end
      end
    end

    it "does not hold data of large ones" do
      with_server(handler { |context|
        body = context.request.body.should_not be_nil
        context.response << body.read_string(3)
      }) do |port|
        RawClient.open(port) do |client|
          # Announces 4 EiB, and sends 3 bytes.
          stream = client.send(Raw.join(Raw.post, Raw.varint(0), Raw.varint((1_u64 << 62) - 1), "abc".to_slice), fin: false)
          Raw.read(stream).body.should eq "abc"
        end
      end
    end

    it "closes the connection if one ends early" do
      expect_connection_error(:frame_error, &.send(Bytes[1]))
      expect_connection_error(:frame_error, &.send(Bytes[0x40]))
      expect_connection_error(:frame_error, &.send(Bytes[1, 0x20]))
      expect_connection_error(:frame_error, &.send(Raw.get("/")[0..-2]))
      expect_connection_error(:frame_error, &.send(Raw.join(Raw.post, Raw.data("abc")[0..-2])))
      expect_connection_error(:frame_error, &.send(Raw.join(Raw.post, Raw.frame(0x21, "abc")[0..-2])))
    end

    it "closes the connection if one is not allowed there" do
      expect_connection_error(:frame_unexpected, &.send(Raw.data("abc")))
      expect_connection_error(:frame_unexpected, &.send(Raw.join(Raw.post, Raw.headers([{"a", "b"}]), Raw.data("abc"))))
      expect_connection_error(:frame_unexpected, &.send(Raw.join(Raw.post, Raw.headers([{"a", "b"}]), Raw.headers([{"a", "b"}]))))
      # Of HTTP/2, of the control stream, or of servers.
      {0x2, 0x3, 0x4, 0x5, 0x6, 0x7, 0x8, 0x9, 0xd, 0xf0700}.each do |type|
        expect_connection_error(:frame_unexpected, &.send(Raw.join(Raw.post, Raw.frame(type, "\0"))))
        expect_connection_error(:frame_unexpected, &.send(Raw.frame(type, "\0")))
      end
    end

    it "does not wait for content without end that is only overhead" do
      [Raw.frame(0x21, "x" * 1000), Raw.data(""), Raw.frame(0x21)].each do |frame|
        with_server(HELLO) do |port|
          RawClient.open(port) do |client|
            stream = client.send(Raw.post, fin: false)
            begin
              loop { stream.write(Raw.join(frame, frame, frame, frame)) }
            rescue error : QUIC::StopSending
              error.code.should eq Code::ExcessiveLoad.value
            end
            client.request(Raw.get("/")).body.should eq "hello"
          end
        end
      end
    end
  end

  describe "the control stream" do
    it "has to begin with settings" do
      expect_connection_error(:missing_settings, control: Raw.frame(0x7, "\0")) { }
      expect_connection_error(:missing_settings, control: Raw.frame(0x21)) { }
    end

    it "must not have invalid or more settings" do
      expect_connection_error(:frame_unexpected, control: Raw.join(Raw.settings, Raw.settings)) { }
      expect_connection_error(:settings_error, control: Raw.settings({2 => 1})) { }
      expect_connection_error(:settings_error, control: Raw.frame(4, Bytes[6, 1, 6, 1])) { }
      expect_connection_error(:settings_error, control: Raw.settings({8 => 2})) { }
      expect_connection_error(:settings_error, control: Raw.settings({0x33 => 2})) { }
      expect_connection_error(:frame_error, control: Raw.frame(4, Bytes[6])) { }
      expect_connection_error(:excessive_load, control: Raw.frame(4, "\x3f\0" * 10_000)) { }
    end

    it "must not end" do
      expect_connection_error(:closed_critical_stream, &.control.close_write)
      expect_connection_error(:closed_critical_stream) do |client|
        client.session.drain(LIMIT)
        client.control.reset(0)
      end
      # Before it has begun.
      expect_connection_error(:closed_critical_stream, control: Bytes.empty, &.control.close_write)
      {2, 3}.each do |type|
        expect_connection_error(:closed_critical_stream) { |client| Raw.open(client.session, type).close_write }
      end
    end

    it "must not have frames of requests" do
      {0x0, 0x1, 0x5, 0x2, 0x6, 0x8, 0x9}.each do |type|
        expect_connection_error(:frame_unexpected, &.control.write(Raw.frame(type, "\0")))
      end
    end

    it "accepts frames in parts, and unknown ones" do
      with_server(HELLO) do |port, server|
        RawClient.open(port, control: nil) do |client|
          control = Raw.open(client.session, 0)
          update = Raw.frame(0xf0700, Raw.join(Raw.varint(0), "u=1".to_slice))
          Raw.join(Raw.settings({6 => 1000, 0x21 => 5}), Raw.frame(0x21, "abc"), Raw.frame(0xd, Raw.varint(1000)), update, Raw.frame(0x7, Raw.varint(1000))).each do |byte|
            control.write_byte(byte)
            client.session.drain(LIMIT)
          end
          client.request(Raw.get("/")).body.should eq "hello"
          settings = server.connections[0].peer_settings
          settings.max_field_section_size.should eq 1000
          settings[0x21]?.should eq 5
        end
      end
    end

    it "bounds unknown frames" do
      expect_connection_error(:excessive_load) { |client| client.control.write(Raw.join(Raw.varint(0x21), Raw.varint(1 << 30))) }
    end

    it "requires that numbers fill their frames" do
      {0x3, 0x7, 0xd}.each do |type|
        expect_connection_error(:frame_error, &.control.write(Raw.frame(type)))
        expect_connection_error(:frame_error, &.control.write(Raw.frame(type, "\0\0")))
        expect_connection_error(:frame_error, &.control.write(Raw.frame(type, "\x40")))
      end
    end

    it "understands the ID of GOAWAY as that of a push" do
      requested = Channel(Nil).new
      release = Channel(Nil).new
      with_server(handler { |context|
        requested.send(nil)
        release.receive
        context.response << "done"
      }) do |port|
        RawClient.open(port) do |client|
          stream = client.send(Raw.get("/"))
          receive(requested)
          client.control.write(Raw.frame(0x7, "\0"))
          client.session.drain(LIMIT)
          release.send(nil)
          Raw.read(stream).body.should eq "done"
        end
      end
      expect_connection_error(:id_error, &.control.write(Raw.join(Raw.frame(0x7, "\x01"), Raw.frame(0x7, "\x02"))))
    end

    it "never promises pushes" do
      expect_connection_error(:id_error, &.control.write(Raw.join(Raw.frame(0xd, "\x05"), Raw.frame(0xd, "\x04"))))
      expect_connection_error(:id_error, &.control.write(Raw.join(Raw.frame(0xd, "\x05"), Raw.frame(0x3, "\x05"))))
      expect_connection_error(:id_error, &.control.write(Raw.frame(0xf0701, "\0u=1")))
    end

    it "checks PRIORITY_UPDATE" do
      expect_connection_error(:frame_error, &.control.write(Raw.frame(0xf0700)))
      expect_connection_error(:id_error, &.control.write(Raw.frame(0xf0700, "\x02u=1")))
      expect_connection_error(:excessive_load, &.control.write(Raw.frame(0xf0700, "\0" + "a" * 5000)))
    end

    it "goes on after a PRIORITY_UPDATE that is not valid UTF-8" do
      expect_connection_error(:frame_unexpected) do |client|
        client.control.write(Raw.frame(0xf0700, Bytes[0, 0xff, 0x75]))
        client.request(Raw.get("/", {"priority", String.new(Bytes[0xff, 0x75])})).body.should eq "hello"
        client.control.write(Raw.data("x"))
      end
    end
  end

  describe "other streams" do
    it "refuses second critical streams, and pushes" do
      expect_connection_error(:stream_creation_error) { |client| Raw.open(client.session, 0, Raw.settings) }
      expect_connection_error(:stream_creation_error) { |client| Raw.open(client.session, 1) }
      {2, 3}.each do |type|
        expect_connection_error(:stream_creation_error) { |client| 2.times { Raw.open(client.session, type) } }
      end
    end

    it "asks to stop unknown ones, any number of times" do
      with_server(HELLO) do |port|
        RawClient.open(port) do |client|
          100.times do
            stream = Raw.open(client.session, 0x21, Bytes.new(100))
            eventually { stream.stop_code == Code::StreamCreationError.value }
            stream.close
          end
          client.request(Raw.get("/")).body.should eq "hello"
        end
      end
    end

    it "accepts ones that end before their type" do
      with_server(HELLO) do |port|
        RawClient.open(port) do |client|
          [Bytes.empty, Bytes[0x40]].each do |content|
            2.times do
              stream = client.session.open_stream(:unidirectional)
              stream.write(content)
              stream.close_write
            end
          end
          client.request(Raw.get("/")).body.should eq "hello"
        end
      end
    end
  end

  describe "header compression" do
    it "closes the connection if it is wrong" do
      # A reference to an entry that does not exist.
      expect_connection_error(:qpack_decompression_failed, &.send(Raw.frame(1, Bytes[0, 0, 0xff, 0xff, 0x7f])))
      expect_connection_error(:qpack_encoder_stream_error) { |client| Raw.open(client.session, 2, Bytes[0x3f, 0xff, 0xff, 0xff, 0x7f]) }
      # Acknowledges what was not sent.
      expect_connection_error(:qpack_decoder_stream_error) { |client| Raw.open(client.session, 3, Bytes[0x80]) }
      expect_connection_error(:qpack_decoder_stream_error) { |client| Raw.open(client.session, 3, Bytes[0x3f, 0xff, 0x7f]) }
    end

    it "uses the dynamic table, in both directions, and acknowledges" do
      with_server(handler { |context|
        context.response.headers["X-Reply"] = context.request.headers["x-custom"]
      }) do |port|
        RawClient.open(port, control: Raw.settings({1 => 4096, 7 => 16})) do |client|
          encoder = QPACK::Encoder.new(capacity: 4096)
          encoder.apply_settings(4096, 16)
          decoder = QPACK::Decoder.new(4096, 16)
          instructions = Raw.open(client.session, 2)
          acknowledgements = Raw.open(client.session, 3)
          received = {} of UInt64 => QUIC::Stream
          3.times do
            stream = client.session.accept_stream.should_not be_nil
            stream.read_timeout = LIMIT
            received[HTTP3::Varint.read(stream)] = stream
          end
          process = ->(type : Int32, consume : Bytes ->) {
            spawn do
              buffer = Bytes.new(100)
              while (size = received[type.to_u64].read(buffer)) > 0
                consume.call(buffer[0, size])
              end
            rescue QUIC::ConnectionError
            end
          }
          process.call(2, ->(data : Bytes) {
            decoder.process_encoder_instructions(data)
            decoder.write_instructions(acknowledgements)
          })
          acknowledged = Set(UInt64).new
          process.call(3, ->(data : Bytes) do
            encoder.process_decoder_instructions(data)
            data.each { |byte| acknowledged << (byte & 0x7f).to_u64 if byte.bit(7) == 1 }
          end)

          sizes = (0...4).map do
            stream = client.session.open_stream
            fields = QPACK::Headers.new
            Raw::REQUEST.each { |name, value| fields.add(name, value) }
            fields.add("x-custom", "value" * 20)
            section = encoder.encode(stream.id.to_u64, fields)
            # The headers arrive before what they need, so the server has to wait.
            stream.write(Raw.frame(1, section))
            stream.close_write
            client.session.drain(LIMIT)
            encoder.write_instructions(instructions)

            stream.read_timeout = LIMIT
            HTTP3::Varint.read(stream).should eq 1
            reply = Bytes.new(HTTP3::Varint.read(stream))
            stream.read_fully(reply)
            result = decoder.decode(stream.id.to_u64, reply)
            result = result.wait(LIMIT) if result.is_a?(QPACK::BlockedSection)
            decoder.write_instructions(acknowledgements)
            result["x-reply"].should eq "value" * 20
            stream.close
            client.session.drain(LIMIT)
            {section.size, reply.size}
          end
          sizes.last[0].should be < 30
          sizes.last[1].should be < 30
          # The server has acknowledged both the headers and what they needed.
          eventually { acknowledged == Set{0_u64, 4_u64, 8_u64, 12_u64} }
          eventually { encoder.known_received_count == encoder.insert_count }
        end
      end
    end

    it "acknowledges entries that no headers have used yet" do
      with_server(HELLO) do |port|
        RawClient.open(port) do |client|
          acknowledgements = client.stream(3)
          # Allows 4096 bytes, and inserts "a: b".
          instructions = Raw.open(client.session, 2, Bytes[0x3f, 0xe1, 0x1f, 0x41, 0x61, 0x01, 0x62])
          acknowledgements.read_byte.should eq 1
          2.times { instructions.write(Bytes[0x41, 0x61, 0x01, 0x62]) }
          sum = 0
          while sum < 2
            sum += acknowledgements.read_byte.should_not be_nil
          end
          sum.should eq 2
        end
      end
    end

    it "tells when it gives up a stream" do
      with_server(handler { |context| context.response << "x" unless context.request.method == "POST" }) do |port|
        RawClient.open(port) do |client|
          acknowledgements = client.stream(3)
          # Its body is not read, so that there could be trailers.
          client.send(Raw.post, fin: false)
          acknowledgements.read_byte.should eq 0x40
          # There cannot be anything else.
          client.request(Raw.get("/")).body.should eq "x"
          client.session.drain(LIMIT)
          # Malformed ones are given up too.
          client.send(Raw.join(Raw.post, Raw.headers([{"A", "b"}])), fin: false)
          acknowledgements.read_byte.should eq 0x40 | 8
        end
      end
    end

    it "gives up headers that wait for what does not arrive" do
      config = HTTP3::Config.new
      config.header_timeout = 100.milliseconds
      with_server(HELLO, config) do |port|
        RawClient.open(port) do |client|
          # Needs the first entry of the dynamic table.
          stream = client.send(Raw.frame(1, Bytes[2, 0, 0x80]))
          Raw.reset_code(stream).should eq Code::RequestRejected.value
          client.request(Raw.get("/")).body.should eq "hello"
        end
      end
    end
  end

  it "answers requests with too many headers with status 431" do
    config = HTTP3::Config.new
    config.max_header_size = 1000
    with_server(HELLO, config) do |port|
      RawClient.open(port) do |client|
        client.request(Raw.request({"a", "b" * 900})).status.should eq "431"
        client.request(Raw.request({"a", "b" * 100_000})).status.should eq "431"
        # Small, but much larger when decompressed.
        client.request(Raw.frame(1, Raw.join(Bytes[0, 0], Bytes.new(40, 0xc0_u8 | 31)))).status.should eq "431"
        client.request(Raw.get("/")).status.should eq "200"
      end
    end
  end

  it "accepts all ports and versions of settings" do
    # Without a control stream the server knows nothing about the client, and waits for nothing.
    with_server(HELLO) do |port|
      RawClient.open(port, control: nil, &.request(Raw.get("/")).body.should(eq("hello")))
    end
  end

  it "tells its own settings" do
    config = HTTP3::Config.new
    config.max_header_size = 5000
    config.blocked_streams = 7
    with_server(HELLO, config) do |port|
      RawClient.open(port) do |client|
        types = (0...3).map do
          stream = client.session.accept_stream.should_not be_nil
          stream.read_timeout = LIMIT
          type = HTTP3::Varint.read(stream)
          if type == 0
            HTTP3::Varint.read(stream).should eq 4
            payload = Bytes.new(HTTP3::Varint.read(stream))
            stream.read_fully(payload)
            settings = HTTP3::Settings.parse(payload)
            settings.max_field_section_size.should eq 5000
            settings.qpack_blocked_streams.should eq 7
            settings.qpack_max_table_capacity.should eq 4096
            settings.connect_protocol?.should be_false
            settings.datagrams?.should be_false
          end
          type
        end
        types.sort.should eq [0, 2, 3]
      end
    end
  end
end
