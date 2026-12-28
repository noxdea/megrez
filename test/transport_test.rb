# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "tmpdir"

class TransportTest < Minitest::Test
  def test_frame_round_trip
    message = {seq: 1, type: "event", event: "output", body: {output: "hello 日本語\n"}}
    frame = Megrez::Transport.frame(message)

    assert_equal JSON.parse(JSON.generate(message)), Megrez::Transport.read_message(StringIO.new(frame))
  end

  def test_rejects_invalid_headers_and_bodies
    valid = '{"seq":1,"type":"event","event":"stopped"}'
    length = "Content-Length: #{valid.bytesize}\r\n"
    read = ->(frame) { Megrez::Transport.read_message(StringIO.new(frame.b)) }
    {
      "Content-Type: application/json\r\n\r\n#{valid}" => /Content-Length/,
      "Content-Length: x\r\n\r\n#{valid}" => /Content-Length/,
      "#{length}content-length: #{valid.bytesize}\r\n\r\n#{valid}" => /duplicate/,
      "Content-Length: 0\r\n\r\n#{valid}" => /oversized DAP message/,
      "Content-Length: #{(32 << 20) + 1}\r\n\r\n#{valid}" => /oversized DAP message/,
      "Content-Length: 200\r\n\r\n#{valid}" => /truncated DAP body/,
      length => /truncated or oversized DAP header/,
      "#{length.chomp}\n\n#{valid}" => /truncated or oversized DAP header/,
      "#{length}A: #{"x" * 8192}\r\n\r\n#{valid}" => /oversized DAP header/,
      "#{length}#{("A".."C").map { |name| "#{name}: #{"x" * 8000}\r\n" }.join}\r\n#{valid}" => /oversized DAP headers/,
      "#{length}A: \u00e9\r\n\r\n#{valid}" => /non-ASCII/,
      "#{length}A B: c\r\n\r\n#{valid}" => /invalid DAP header/,
      "#{length}A\r\n\r\n#{valid}" => /invalid DAP header/,
      "#{length}Content-Type: application/json; charset=latin1\r\n\r\n#{valid}" => /character encoding/,
      "Content-Length: 2\r\n\r\n[]" => /must be an object/,
      "Content-Length: 1\r\n\r\n{" => /invalid DAP JSON/,
      "Content-Length: 3\r\n\r\n\"\xFF\"" => /UTF-8/
    }.each do |frame, message|
      assert_match message, assert_raises(Megrez::Error, frame[0, 60]) { read.call(frame) }.message
    end

    assert_nil read.call("")
    ["#{length}\r\n", "content-length:#{valid.bytesize}\r\nContent-Type: application/json; charset=\"UTF-8\"\r\nX-A: b:c\r\n\r\n"].each do |headers|
      assert_equal JSON.parse(valid), read.call(headers + valid)
    end
  end

  def test_rejects_malformed_messages_and_resource_exhaustion
    invalid = [
      {seq: -1, type: "event", event: "stopped"},
      {seq: 1, type: "unknown"},
      {seq: 1, type: "request", command: ""},
      {seq: 1, type: "response", request_seq: 1, success: "yes", command: "x"},
      {seq: 1, type: "event", event: "x", body: []},
      {seq: 1, type: "event", event: "x", body: {items: Array.new(100_001)}}
    ]
    invalid.each { |message| assert_raises(Megrez::Error) { Megrez::Transport.frame(message) } }

    huge = {seq: 1, type: "event", event: "output", body: {output: "x" * (33 << 20)}}
    assert_raises(Megrez::Error) { Megrez::Transport.frame(huge) }
    assert_raises(Megrez::Error) { Megrez::Results.encode_reference(0x8000_0000, 1) }
  end

  def test_accepts_zero_sequence_numbers_and_null_bodies
    [
      {"seq" => 0, "type" => "event", "event" => "initialized", "body" => nil},
      {"seq" => 0, "type" => "response", "request_seq" => 1, "success" => true, "command" => "launch", "body" => nil},
      {"seq" => 0, "type" => "request", "command" => "runInTerminal", "arguments" => nil}
    ].each do |message|
      assert_equal message, Megrez::Transport.read_message(StringIO.new(Megrez::Transport.frame(message)))
    end
  end

  def test_stdio_transport_uses_an_argument_array
    session = Megrez::Session.stdio(command: Megrez::Testing::FakeAdapter.command)

    assert session.start(adapter_id: "fake")["supportsCancelRequest"]
    assert_equal({}, session.request("echo", value: 1).await(timeout: 1))
    assert session.transport.pid
    assert session.transport.stderr_lines.all? { |line| line.bytesize <= Megrez::Transport::MAX_HEADER_LINE }
  ensure
    session&.close
  end

  def test_stdio_command_without_arguments_is_no_shell_command
    error = assert_raises(Megrez::Error) { Megrez::Transport.stdio(command: ["#{RbConfig.ruby} -v"]) }

    assert_match(/spawn failed/, error.message)
  end

  def test_tcp_transport_round_trip
    adapter = Megrez::Testing::FakeAdapter.new
    server = TCPServer.new("127.0.0.1", 0)
    worker = Thread.new do
      socket = server.accept
      adapter.serve(socket)
      socket.close
    end
    session = Megrez::Session.tcp(host: "127.0.0.1", port: server.local_address.ip_port)

    assert_equal adapter.instance_variable_get(:@capabilities), session.start(adapter_id: "fake")
  ensure
    session&.close
    server&.close
    if worker && !worker.join(1)
      worker.kill
      worker.join
    end
  end

  def test_transport_factory_validates_process_boundaries
    invalid_commands = ["ruby", [], ["ruby", "bad\0arg"]]
    invalid_commands.each do |command|
      assert_raises(ArgumentError) { Megrez::Transport.stdio(command: command) }
    end
    [{"BAD=KEY" => "x"}, {"" => "x"}, {"A" => 1}, {"A" => "x\0"}, []].each do |env|
      assert_raises(ArgumentError, env.inspect) { Megrez::Transport.stdio(command: ["ruby"], env: env) }
    end
    assert_raises(ArgumentError) { Megrez::Transport.stdio(command: ["ruby"], cwd: "x\0") }
    assert_raises(ArgumentError) { Megrez::Transport.tcp(host: "", port: 1) }
    assert_raises(ArgumentError) { Megrez::Transport.tcp(host: "localhost", port: 0) }
  end

  def test_windows_process_shutdown_skips_unsupported_term_signal
    process = Struct.new(:pid, :joins) do
      def join(_timeout) = joins.shift
    end.new(123, [false, true])
    transport = Megrez::Transport.allocate
    transport.instance_variable_set(:@process, process)
    signals = []

    Gem.stub(:win_platform?, true) do
      Process.stub(:kill, ->(signal, pid) { signals << [signal, pid] }) do
        transport.send(:stop_process)
      end
    end

    assert_equal [["KILL", 123]], signals
    assert_empty process.joins
  end

  def test_unix_process_shutdown_keeps_term_then_kill_fallback
    process = Struct.new(:pid, :joins) do
      def join(_timeout) = joins.shift
    end.new(456, [false, false, true])
    transport = Megrez::Transport.allocate
    transport.instance_variable_set(:@process, process)
    signals = []

    Gem.stub(:win_platform?, false) do
      Process.stub(:kill, ->(signal, pid) { signals << [signal, pid] }) do
        transport.send(:stop_process)
      end
    end

    assert_equal [["TERM", 456], ["KILL", 456]], signals
    assert_empty process.joins
  end


  def test_limits_of_message_fields
    nested = ->(depth, &wrap) { depth.times.reduce(1) { |value, _| wrap.call(value) } }
    hashes = ->(depth) { {"x" => nested.call(depth - 1) { |value| {"x" => value} }} }
    arrays = ->(depth) { {"x" => nested.call(depth - 1) { |value| [value] }} }
    request = {"seq" => 1, "type" => "request", "command" => "x"}
    response = {"seq" => 1, "type" => "response", "request_seq" => 1, "success" => true, "command" => "x"}
    event = {"seq" => 1, "type" => "event", "event" => "x"}
    long = "é" * 128
    [
      request.merge("command" => long), response.merge("command" => long), event.merge("event" => long),
      response.merge("message" => "x" * 4096), event.merge("body" => {"k" * 1024 => 1}), event.merge("body" => {"x" => Array.new(100_000)}),
      *[hashes, arrays].flat_map { |deep| [request.merge("arguments" => deep.call(64)), response.merge("body" => deep.call(64)), event.merge("body" => deep.call(64))] }
    ].each { |message| assert_equal message, Megrez::Transport.read_message(StringIO.new(Megrez::Transport.frame(message))) }
    [
      request.merge("command" => "#{long}x"), response.merge("command" => "#{long}x"), event.merge("event" => "#{long}x"), response.merge("command" => ""), event.merge("event" => ""),
      response.merge("command" => 1), event.merge("event" => 1), response.merge("message" => "x" * 4097), response.merge("message" => 1), response.merge("request_seq" => -1), response.merge("request_seq" => "1"),
      request.merge("seq" => "1"), request.merge("arguments" => []), response.merge("body" => []), event.merge("body" => {"k" * 1025 => 1}), event.merge("body" => {"" => 1}),
      *[hashes, arrays].flat_map { |deep| [request.merge("arguments" => deep.call(65)), response.merge("body" => deep.call(65)), event.merge("body" => deep.call(65))] },
      event.merge("body" => {"x" => ["x" * (1 << 20)] * 33})
    ].each_with_index { |message, index| assert_raises(Megrez::Error, "message #{index}") { Megrez::Transport.frame(message) } }
  end

  def test_limits_of_headers
    valid = '{"seq":1,"type":"event","event":"stopped"}'
    length = "Content-Length: #{valid.bytesize}\r\n"
    read = ->(headers, body = valid) { Megrez::Transport.read_message(StringIO.new("#{headers}\r\n#{body}".b)) }
    padded = ->(name, bytes) { "#{name}: #{"x" * (bytes - name.length - 4)}\r\n" }
    rest = 16_384 - 8192 - length.bytesize
    ["Content-Length: 0#{valid.bytesize}\r\n", length + padded.call("A", 8192), length + padded.call("A", 8192) + padded.call("B", rest)].each do |headers|
      assert_equal "stopped", read.call(headers)["event"]
    end
    {
      length + padded.call("A", 8193) => /truncated or oversized/, length + padded.call("A", 8192) + padded.call("B", rest + 1) => /oversized DAP headers/,
      "#{length}Content-Type: application/json; a=\"b:c\"; charset=latin1\r\n" => /character encoding/
    }.each { |headers, message| assert_match message, assert_raises(Megrez::Error) { read.call(headers) }.message }

    invalid = "{\"a\": nope}"
    original = assert_raises(JSON::ParserError) { JSON.parse(invalid) }.message
    assert_equal "invalid DAP JSON: #{original}"[0, 200], assert_raises(Megrez::Error) { read.call("Content-Length: #{invalid.bytesize}\r\n", invalid) }.message[0, 200]
    original = assert_raises(JSON::GeneratorError) { JSON.generate({"a" => Float::NAN}) }.message
    assert_equal "invalid DAP JSON: #{original}"[0, 200], assert_raises(Megrez::Error) { Megrez::Transport.frame({"a" => Float::NAN}) }.message[0, 200]
  end

  def test_only_events_and_responses_to_a_request_can_be_skipped
    {
      {seq: 1, type: "event", event: 1} => Megrez::Transport::InvalidMessage,
      {seq: 1, type: "response", request_seq: 1, success: 1, command: "x"} => Megrez::Transport::InvalidMessage,
      {seq: 1, type: "response", success: true, command: "x"} => Megrez::Error,
      {seq: 1, type: "request", request_seq: 1, command: "x"} => Megrez::Error
    }.each do |message, error|
      json = JSON.generate(message)
      raised = assert_raises(Megrez::Error) { Megrez::Transport.read_message(StringIO.new("Content-Length: #{json.bytesize}\r\n\r\n#{json}")) }
      assert_instance_of error, raised, json
    end
  end

  def test_receivers_and_closing
    with_pipes do |input, adapter_output, adapter_input, output|
      received = Queue.new
      transport = Megrez::Transport.new(input, output, closeables: [input])
      assert transport.alive?
      assert_raises(ArgumentError) { transport.listen }
      assert_same transport, transport.listen { |message, error| received << (message || error) }
      assert_raises(Megrez::Error) { transport.listen { nil } }
      adapter_output.write(Megrez::Transport.frame({"seq" => 1, "type" => "event", "event" => "a"}))
      assert_equal "a", received.pop["event"]

      assert_nil transport.close
      assert_nil transport.close
      assert_equal [true, true, false], [input.closed?, output.closed?, transport.alive?]
      assert_nil adapter_input.read(1)
      assert_empty received
      assert_raises(Megrez::Error) { transport.write({"seq" => 1, "type" => "event", "event" => "a"}) }
      assert_match(/closed/, assert_raises(Megrez::Error) { transport.listen { nil } }.message)
    end
  end

  def test_receivers_learn_once_that_the_connection_ended
    {"" => /closed its connection/, "x\r\n\r\n" => /invalid DAP header/}.each do |bytes, message|
      with_pipes do |input, adapter_output, _adapter_input, output|
        received = Queue.new
        transport = Megrez::Transport.new(input, output).listen { |*values| received << values }
        adapter_output.write(bytes)
        adapter_output.close
        content, error = received.pop
        assert_nil content
        assert_match message, error.message
        sleep 0.01
        assert_empty received
        input.close
        refute transport.alive?
      ensure
        transport&.close
      end
    end
  end

  def test_receivers_may_close_the_transport
    with_pipes do |input, adapter_output, _adapter_input, output|
      results = Queue.new
      transport = Megrez::Transport.new(input, output, closeables: [input, output])
      transport.listen do |_message, error|
        results << [error, transport.close]
      rescue StandardError => failure
        results << failure
      end
      adapter_output.write(Megrez::Transport.frame({"seq" => 1, "type" => "event", "event" => "a"}))

      assert_equal [nil, nil], results.pop
      sleep 0.01
      assert_empty results
    end
  end

  def test_stdio_command_gets_its_arguments_environment_and_directory
    script = <<~RUBY
      [$stdout, $stderr].each(&:binmode)
      205.times { |index| warn "line \#{index}" }
      body = JSON.generate({seq: 1, type: "event", event: "output", body: {values: [File.realpath(Dir.pwd), ENV["MEGREZ_A"], ENV["MEGREZ_B"], *ARGV]}})
      print "Content-Length: \#{body.bytesize}\\r\\n\\r\\n\#{body}"
    RUBY
    ENV["MEGREZ_B"] = "inherited"
    Dir.mktmpdir do |dir|
      received = Queue.new
      transport = Megrez::Transport.stdio(command: [RbConfig.ruby, "-rjson", "-e", script, "one", "two"], env: {"MEGREZ_A" => "set", "MEGREZ_B" => nil}, cwd: dir)
      transport.listen { |message, _error| received << message }

      assert_equal [File.realpath(dir), "set", nil, "one", "two"], received.pop.dig("body", "values")
      wait_until(timeout: 10) { transport.stderr_lines.last == "line 204\n" && !transport.alive? }
      assert_equal (5..204).map { |index| "line #{index}\n" }, transport.stderr_lines
    ensure
      transport&.close
    end
  ensure
    ENV.delete("MEGREZ_B")
  end

  def test_factories_reject_invalid_arguments_by_name
    [["ruby", ""], [:ruby], ["ruby", nil]].each do |command|
      assert_match(/command/, assert_raises(ArgumentError, command.inspect) { Megrez::Transport.stdio(command: command) }.message)
    end
    ["x\0", 1].each { |cwd| assert_match(/cwd/, assert_raises(ArgumentError) { Megrez::Transport.stdio(command: ["ruby"], cwd: cwd) }.message) }
    refused = ->(*, **) { raise Errno::ECONNREFUSED }
    Socket.stub(:tcp, refused) do
      ["1", 0, -1, Float::INFINITY, Float::NAN].each do |timeout|
        assert_raises(ArgumentError, timeout.inspect) { Megrez::Transport.tcp(host: "localhost", port: 1, connect_timeout: timeout) }
      end
      [65_536, "1"].each { |port| assert_raises(ArgumentError) { Megrez::Transport.tcp(host: "localhost", port: port) } }
      [1, 65_535].each { |port| assert_match(/connection failed/, assert_raises(Megrez::Error) { Megrez::Transport.tcp(host: "localhost", port: port) }.message) }
    end
  end

  private

  def with_pipes
    input, adapter_output = IO.pipe
    adapter_input, output = IO.pipe
    [input, adapter_output, adapter_input, output].each(&:binmode)
    yield input, adapter_output, adapter_input, output
  ensure
    [input, adapter_output, adapter_input, output].each { |io| io&.close }
  end
end
