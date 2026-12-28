# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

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
end
