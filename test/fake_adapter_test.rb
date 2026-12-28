# frozen_string_literal: true

require_relative "test_helper"

class FakeAdapterTest < Minitest::Test
  STOPPED = ["stopped", {"reason" => "breakpoint", "threadId" => 1, "allThreadsStopped" => true}].freeze

  def test_default_answers
    {
      ["setBreakpoints", {"source" => {"path" => "a.rb"}, "breakpoints" => [{"line" => 3}, {"line" => 4, "column" => 2}]}] =>
        [{"breakpoints" => [{"id" => 1, "verified" => true, "source" => {"path" => "a.rb"}, "line" => 3},
          {"id" => 2, "verified" => true, "source" => {"path" => "a.rb"}, "line" => 4, "column" => 2}]}],
      ["setFunctionBreakpoints", {"breakpoints" => [{}, {}]}] => [{"breakpoints" => [{"id" => 1, "verified" => true}, {"id" => 2, "verified" => true}]}],
      ["setExceptionBreakpoints", {"filters" => %w[a b]}] => [{"breakpoints" => [{"id" => 1, "verified" => true}, {"id" => 2, "verified" => true}]}],
      ["stackTrace", {}] => [{"stackFrames" => [{"id" => 10, "name" => "main", "source" => {"path" => "app.rb"}, "line" => 1, "column" => 1}], "totalFrames" => 1}],
      ["scopes", {}] => [{"scopes" => [{"name" => "Locals", "variablesReference" => 1, "expensive" => false}]}],
      ["variables", {}] => [{"variables" => [{"name" => "value0", "value" => "0", "type" => "Integer", "variablesReference" => 0}]}],
      ["evaluate", {}] => [{"result" => "42", "type" => "Integer", "variablesReference" => 0}],
      ["setVariable", {"value" => "x"}] => [{"value" => "x", "type" => "String", "variablesReference" => 0}],
      ["completions", {"column" => 2}] => [{"targets" => [{"label" => "value", "text" => "value", "start" => 0, "length" => 2}]}],
      ["completions", {}] => [{"targets" => [{"label" => "value", "text" => "value", "start" => 0, "length" => 0}]}],
      ["next", {"threadId" => 7}] => [{}, ["continued", {"threadId" => 7}], STOPPED],
      ["next", {}] => [{}, ["continued", {"threadId" => 1}], STOPPED],
      ["restart", {}] => [{}, ["continued", {"threadId" => 1}], STOPPED],
      ["pause", {}] => [{}, STOPPED]
    }.each do |(command, arguments), expected|
      messages = Megrez::Testing::FakeAdapter.new(variable_count: 1).dispatch(request(command, arguments))
      assert_equal expected, [messages.first["body"], *messages.drop(1).map { |message| message.values_at("event", "body") }], command
      assert_equal (1..messages.length).to_a, messages.map { |message| message["seq"] }.sort
      assert_equal [5, true, command], messages.first.values_at("request_seq", "success", "command")
    end
  end

  def test_responses_can_be_computed
    seen = []
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      echo: ->(arguments, _request) { seen << arguments; [] },
      "fail" => ->(*) { raise Megrez::AdapterError.new("fail", "denied") }
    })
    assert_equal [], adapter.dispatch(request("echo", {"a" => 1}))
    assert_equal [], adapter.dispatch({"seq" => 1, "type" => "request", "command" => "echo"})
    assert_equal [{"a" => 1}, {}], seen
    assert_equal [false, "denied"], adapter.dispatch(request("fail", {})).first.values_at("success", "message")
    assert_equal [], adapter.dispatch({"seq" => 1, "type" => "response", "request_seq" => 1, "success" => true, "command" => "x"})
    assert_equal 4, adapter.messages.length
    assert_raises(Megrez::Error) { adapter.dispatch({}) }
  end

  def test_invalid_options
    [{responses: []}, {capabilities: []}, {variable_count: -1}, {variable_count: 1.5}, {variable_count: "1"}].each do |options|
      assert_raises(ArgumentError, options.inspect) { Megrez::Testing::FakeAdapter.new(**options) }
    end
    adapter = Megrez::Testing::FakeAdapter.new(variable_count: 0)
    assert_equal({"variables" => []}, adapter.dispatch(request("variables", {})).first["body"])
  end

  def test_attached_receivers_get_events_until_they_are_detached
    adapter = Megrez::Testing::FakeAdapter.new
    received = []
    sink = adapter.attach { |messages| received.concat(messages) }
    adapter.emit("output", "output" => "a")
    adapter.detach(sink)
    adapter.emit("output", "output" => "b")

    assert_equal [{"output" => "a"}], received.map { |message| message["body"] }
  end

  def test_serve_answers_each_request_at_once
    input, requests = IO.pipe
    answers, output = IO.pipe
    [requests, answers].each(&:binmode)
    output.sync = false
    worker = Thread.new { Megrez::Testing::FakeAdapter.new.serve(input, output) }
    2.times do
      requests.write(Megrez::Transport.frame(request("threads", {})))
      answer = Thread.new { Megrez::Transport.read_message(answers) }
      assert answer.join(5), "no answer"
      assert_equal [{"id" => 1, "name" => "main"}], answer.value.dig("body", "threads")
    end
    requests.close
    assert worker.join(5)
  ensure
    worker&.kill
    [input, requests, answers, output].each { |io| io&.close }
  end

  def test_transport_in_the_same_process
    received = Queue.new
    adapter = Megrez::Testing::FakeAdapter.new
    transport = adapter.transport
    assert_raises(ArgumentError) { transport.listen }
    assert_same transport, transport.listen { |message, error| received << [message, error] }
    assert_raises(Megrez::Error) { transport.listen { nil } }
    assert_equal [[], Process.pid, true], [transport.stderr_lines, transport.pid, transport.alive?]

    transport.write(request("threads", {}))
    assert_equal "threads", received.pop.first["command"]
    transport.close
    refute transport.alive?
    assert_raises(Megrez::Error) { transport.write(request("threads", {})) }
    assert_equal 1, adapter.messages.length
    assert_empty received
  end

  def test_transport_can_be_closed_by_its_receiver
    results = Queue.new
    transport = nil
    transport = Megrez::Testing::FakeAdapter.new.transport do |_message, error|
      results << [error, transport.close]
    rescue StandardError => failure
      results << failure
    end
    transport.write(request("threads", {}))

    assert_equal [nil, nil], results.pop
    assert_raises(Megrez::Error) { transport.listen { nil } }
  end

  def test_transport_reports_what_its_receiver_raises
    errors = Queue.new
    transport = Megrez::Testing::FakeAdapter.new.transport { |_message, error| error ? errors << error : raise("broken") }
    transport.write(request("threads", {}))

    assert_equal "broken", errors.pop.message
  ensure
    transport&.close
  end

  private

  def request(command, arguments) = {"seq" => 5, "type" => "request", "command" => command, "arguments" => arguments}
end
