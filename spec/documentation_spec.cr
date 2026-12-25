require "./spec_helper"

# Compiles all examples of the documentation, and checks what they claim.
private module Documentation
  ROOT = Path[__DIR__].parent

  # The code blocks of a Markdown file.
  def self.blocks(markdown : String, language = "crystal") : Array(String)
    markdown.scan(/^```#{language}\n(.*?)^```$/m).map(&.[1])
  end

  # The code blocks in the documentation comments of a source file.
  def self.comment_blocks(source : String) : Array(String)
    comments = source.lines.map { |line| line.lstrip.starts_with?('#') ? line.lstrip.lchop('#').lchop(' ') : "" }
    blocks(comments.join('\n'), language: "")
  end

  # Runs a program in the directory with the certificates.
  def self.run(program : String) : {Bool, String}
    file = File.tempfile("example", ".cr", &.puts(program))
    output = IO::Memory.new
    library_path = {ROOT / "src", ROOT / "lib", `crystal env CRYSTAL_PATH`.chomp}.join(Process::PATH_DELIMITER)
    status = Process.run("crystal", ["run", "--no-color", file.path], output: output, error: output,
      env: {"CRYSTAL_PATH" => library_path, "SSL_CERT_FILE" => (Path[Fixtures::DIRECTORY] / "ca.crt").to_s}, chdir: Fixtures::DIRECTORY)
    {status.success?, output.to_s}
  ensure
    file.try &.delete
  end

  # Turns an example into code that checks what it claims. Those that claim nothing
  # are only compiled.
  def self.check(io : IO, example : String, index : Int32) : Nil
    example = example.gsub("4433", "PORT")
    definitions, statements = example.lines.chunk_while { |_, line| !line.matches?(/\A(?!end|rescue|ensure|else)[\w#]/) }.partition do |lines|
      lines.any?(&.matches?(/\A(class|def) /))
    end
    io.puts definitions.flatten.join('\n')
    definitions.each do |lines|
      next unless definition = lines.find(&.starts_with?("def ")).try(&.match(/\Adef (\w+)\((.*?)\)(?: |$)/))
      arguments = definition[2].scan(/: ([\w:]+(?:\(\w+\))?)/).map { |type| "any(#{type[1]})" }
      io.puts "#{definition[1]}(#{arguments.join(", ")}) if ARGV.size > 100"
    end
    code = statements.flatten.join('\n')
    claims = code.includes?("# =>")
    code = code.gsub(/^( *)([^\n]+?) +# => ([^\n]*)$/m) { "#{$1}(#{$2}).inspect.should eq((#{$3}).inspect)" }
    io.puts "def example#{index}\n#{code}\nend"
    io.puts claims ? "example#{index}" : "example#{index} if ARGV.size > 100"
  end
end

# All examples, the program in the README first.
private def examples : Array(String)
  examples = Documentation.blocks(File.read(Documentation::ROOT / "README.md"))
  Dir.glob(Documentation::ROOT / "src" / "**" / "*.cr") do |file|
    examples.concat(Documentation.comment_blocks(File.read(file)))
  end
  examples
end

describe "documentation" do
  it "has no loops whose variable is shared by the fibers that they start" do
    examples.each do |example|
      example.should_not match /^( *)while \w+ = [^\n]*\n(?:\1 +[^\n]*\n)*?\1 +[^\n]*\bspawn\b/m
    end
  end

  it "has a server and a client that keep requests apart that come at the same time" do
    server = examples.first.lines.take_while { |line| !line.starts_with?("address = ") }.join('\n')
    client = examples.find!(&.starts_with?("def sizes("))
    success, output = Documentation.run(<<-CRYSTAL)
      #{server}
      port = server.bind("localhost", 0).port
      spawn { server.listen }
      #{client}
      client = HTTP3::Client.new("localhost", port)
      # Every response has another size.
      paths = Array.new(100) { |index| "/?name=\#{"x" * index}y" }
      puts sizes(client, paths) == Array.new(100) { |index| "Hello y, this is HTTP/3\\n".bytesize + index }
      client.close
      server.close
      CRYSTAL
    output.should eq "true\n"
    success.should be_true
  end

  it "has a program in the README that works" do
    readme = File.read(Documentation::ROOT / "README.md")
    program = Documentation.blocks(readme).first
    success, output = Documentation.run(program)
    output.should eq Documentation.blocks(readme, "text").first
    success.should be_true
  end

  it "has examples that work" do
    examples = examples().skip(1)
    examples.size.should be > 15

    program = String.build do |io|
      io.puts %(require "http3"\nrequire "spec"\nrequire "wait_group"
        def any(type : T.class) : T forall T
          value = uninitialized T
          value
        end
        # What the examples connect to.
        class Tunnels < HTTP3::Extension
          def protocols : Enumerable(String)
            {"echo"}
          end

          def attach(connection : HTTP3::Connection) : HTTP3::Extension::Handler
            Handler.new
          end

          class Handler < HTTP3::Extension::Handler
            def accept_connect(request : HTTP3::ConnectRequest) : Nil
              request.accept.wait_closed
            end
          end
        end
        CONTEXT = OpenSSL::SSL::Context::Server.new
        CONTEXT.certificate_chain = "server.crt"
        CONTEXT.private_key = "server.key"
        SERVER = HTTP3::Server.new(CONTEXT, extensions: {Tunnels.new}, &.response.print("Hello"))
        PORT = SERVER.bind("localhost", 0).port
        spawn { SERVER.listen })
      examples.each_with_index { |example, index| Documentation.check(io, example, index) }
      io.puts %(puts "done")
    end
    _, output = Documentation.run(program)
    output.lines.first?.should eq("done"), output
  end
end
