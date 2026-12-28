# frozen_string_literal: true

require_relative "test_helper"

class SessionTest < Minitest::Test
  def test_handshake_breakpoints_and_state_machine
    session, adapter = session_for
    breakpoint = Megrez::SourceBreakpoint.new(
      line: 4, column: 2, condition: "ready?", hit_condition: "3", log_message: "hit"
    )

    assert_equal :initialized, session.state
    assert_equal({}, session.capabilities)
    [-> { session.launch({}) }, -> { session.request("a") }].each do |call|
      assert_match(/not started/, assert_raises(Megrez::Error) { call.call }.message)
    end
    capabilities = session.start(adapter_id: "fake")
    assert capabilities.frozen?
    assert_equal({
      "clientID" => "megrez", "clientName" => "Megrez", "adapterID" => "fake", "linesStartAt1" => true, "columnsStartAt1" => true,
      "pathFormat" => "path", "supportsVariableType" => true, "supportsVariablePaging" => true, "supportsProgressReporting" => true,
      "supportsRunInTerminalRequest" => false, "supportsStartDebuggingRequest" => false
    }, adapter.messages.first["arguments"])
    assert_raises(Megrez::Error) { session.start(adapter_id: "fake") }
    assert_equal({}, session.launch("program" => "app.rb").await(timeout: 1))
    assert_equal :configuring, session.state

    result = session.set_breakpoints("app.rb", [breakpoint]).await(timeout: 1)
    assert_equal [4], result.map(&:line)
    assert result.first.verified
    assert result.first.frozen?
    assert_equal({"source" => {"path" => "app.rb"}, "breakpoints" => [
      {"line" => 4, "column" => 2, "condition" => "ready?", "hitCondition" => "3", "logMessage" => "hit"}
    ]}, adapter.messages.last["arguments"])
    assert_equal 1, session.set_function_breakpoints(["main"]).await(timeout: 1).length
    assert_equal 1, session.set_exception_breakpoints(["raised"]).await(timeout: 1).length
    assert_equal 1, session.set_data_breakpoints([{dataId: "object.value"}]).await(timeout: 1).length

    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    assert_equal 1, session.generation
    commands = adapter.messages.select { |message| message["type"] == "request" }.map { |message| message["command"] }
    assert_equal %w[initialize launch setBreakpoints setFunctionBreakpoints setExceptionBreakpoints setDataBreakpoints configurationDone], commands
    assert_raises(Megrez::Error) { session.configuration_done }
  ensure
    session&.close
  end

  def test_launch_response_may_wait_for_configuration_done
    launch_request = nil
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      "launch" => lambda do |_arguments, request|
        launch_request = request
        [{"seq" => 800, "type" => "event", "event" => "initialized", "body" => {}}]
      end,
      "configurationDone" => lambda do |_arguments, request|
        [
          {"seq" => 801, "type" => "response", "request_seq" => request["seq"],
           "success" => true, "command" => "configurationDone", "body" => {}},
          {"seq" => 802, "type" => "response", "request_seq" => launch_request["seq"],
           "success" => true, "command" => "launch", "body" => {}}
        ]
      end
    })
    session, = session_for(adapter)
    initialized = Queue.new
    session.on(:initialized) { initialized << true }
    session.start(adapter_id: "fake")

    launch = session.launch("program" => "app.rb")
    wait_until { !initialized.empty? }
    refute launch.done?
    assert_equal({}, session.configuration_done.await(timeout: 1))
    assert_equal({}, launch.await(timeout: 1))
  ensure
    session&.close
  end

  def test_stack_variables_evaluation_and_stale_generation
    session, adapter = stopped_session(variable_count: 3)

    assert_equal [Megrez::ThreadInfo.new(id: 1, name: "main")], session.threads.await(timeout: 1)
    frame = session.stack_trace(1).await(timeout: 1).first
    assert_equal "main", frame.name
    assert_equal({"path" => "app.rb"}, frame.source)
    assert frame.source["path"].frozen?
    scope = session.scopes(frame.id).await(timeout: 1).first
    variables = session.variables(scope.variables_reference, start: 0, count: 3, filter: :named).await(timeout: 1)
    assert_equal %w[value0 value1 value2], variables.map(&:name)
    assert_equal ["Integer", 0], [variables.first.type, variables.first.variables_reference]
    assert_equal({"variablesReference" => 1, "start" => 0, "count" => 3, "filter" => "named"}, adapter.messages.last["arguments"])
    assert_equal "changed", session.set_variable(scope.variables_reference, "value0", "changed").await(timeout: 1).value
    assert_equal "changed", session.set_expression("value0", "changed", frame_id: frame.id).await(timeout: 1).value
    assert_equal "42", session.evaluate("6 * 7", frame_id: frame.id).await(timeout: 1).value
    assert_equal "value", session.completions("val", 3, frame_id: frame.id).await(timeout: 1).first["label"]
    assert_equal "puts :ok\n", session.source(1).await(timeout: 1)["content"]

    adapter.emit("stopped", "reason" => "step", "threadId" => 1)
    wait_until { session.generation == 2 }
    error = assert_raises(Megrez::Error) { session.variables(scope.variables_reference) }
    assert_match(/stale/, error.message)
  ensure
    session&.close
  end

  def test_execution_control_and_event_order
    dispatch = ->(&block) { Thread.new { sleep 0.001; block.call } }
    session, adapter = stopped_session(dispatch: dispatch)
    events = []
    %i[continued stopped output terminated].each do |event|
      session.on(event) { |body| events << [event, body] }
    end

    session.step_over(1, granularity: :line).await(timeout: 1)
    wait_until { session.state == :stopped && session.generation == 2 }
    assert_equal %i[continued stopped], events.map(&:first)

    session.continue(1, all: true).await(timeout: 1)
    wait_until { session.state == :running }
    adapter.emit("output", "category" => "stdout", "output" => "one")
    adapter.emit("stopped", "reason" => "pause", "threadId" => 1)
    adapter.emit("output", "category" => "stdout", "output" => "two")
    wait_until { events.length >= 6 }
    assert_equal %i[continued stopped continued output stopped output], events.map(&:first)
    assert_raises(Megrez::Error) { session.pause(1) }
    session.continue(1).await(timeout: 1)
    wait_until { session.state == :running }
    session.pause(1).await(timeout: 1)
    wait_until { session.state == :stopped }
  ensure
    session&.close
  end

  def test_exception_breakpoints_may_be_missing_from_the_response
    [nil, {}, {"breakpoints" => nil}].each do |body|
      adapter = Megrez::Testing::FakeAdapter.new(responses: {"setExceptionBreakpoints" => body})
      session, = session_for(adapter)
      session.start(adapter_id: "fake")
      session.launch({}).await(timeout: 1)
      assert_equal [], session.set_exception_breakpoints(["raised"]).await(timeout: 1)
    ensure
      session&.close
    end
  end

  def test_evaluate_while_running_gives_a_value_that_cannot_be_expanded
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"evaluate" => {"result" => "[1]", "variablesReference" => 5}})
    session, = session_for(adapter)
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    session.continue(1).await(timeout: 1)
    wait_until { session.state == :running }

    result = session.evaluate("list").await(timeout: 1)
    assert_equal "[1]", result.value
    session.pause(1).await(timeout: 1)
    wait_until { session.state == :stopped }
    assert_raises(Megrez::Error) { session.variables(result.variables_reference) }
  ensure
    session&.close
  end

  def test_step_in_targets
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"stepInTargets" => {"targets" => [{"id" => 3, "label" => "parse(line)"}]}})
    session, = session_for(adapter)
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }

    target = session.step_in_targets(10).await(timeout: 1).first
    assert_equal [3, "parse(line)"], target.values_at("id", "label")
    session.step_in(1, target_id: target.fetch("id")).await(timeout: 1)
    assert_equal 3, adapter.messages.last.dig("arguments", "targetId")
  ensure
    session&.close
  end

  def test_cancellation_is_local_for_adapters_without_cancel
    session, adapter = session_for(Megrez::Testing::FakeAdapter.new(capabilities: {}))
    session.start(adapter_id: "fake")
    request = session.request("never")
    assert request.cancel
    session.send(:enqueue, {
      "seq" => 999, "type" => "response", "request_seq" => request.id, "success" => true, "command" => "never", "body" => {}
    }, nil)
    assert_empty session.errors
    assert_equal %w[initialize never], adapter.messages.map { |message| message["command"] }
  ensure
    session&.close
  end

  def test_request_cancellation_and_timeout_send_cancel
    session, adapter = session_for
    session.start(adapter_id: "fake")

    future = session.request("never")
    assert future.cancel
    assert_raises(Megrez::Cancelled) { future.await }
    wait_until { adapter.messages.any? { |message| message["command"] == "cancel" } }

    timed = session.request("never")
    assert_raises(Megrez::Timeout) { timed.await(timeout: 0.001) }
    wait_until { adapter.messages.count { |message| message["command"] == "cancel" } == 2 }

    request = adapter.messages.find { |message| message["command"] == "never" }
    session.send(:enqueue, {
      "seq" => 999, "type" => "response", "request_seq" => request["seq"],
      "success" => true, "command" => "never", "body" => {}
    }, nil)
    assert_empty session.errors
  ensure
    session&.close
  end

  def test_event_handler_can_await_a_follow_up_request
    session, adapter = stopped_session
    result = Queue.new
    session.on(:stopped) do
      frame = session.stack_trace(1).await(timeout: 1).first
      result << frame.name
    end

    adapter.emit("stopped", "reason" => "step", "threadId" => 1)

    wait_until { !result.empty? }
    assert_equal "main", result.pop
  ensure
    session&.close
  end

  def test_queued_event_is_ignored_after_close
    callbacks = Queue.new
    session, adapter = session_for(dispatch: ->(&block) { callbacks << block })
    called = false
    session.on(:stopped) { called = true }
    adapter.emit("stopped", "reason" => "pause", "threadId" => 1)
    wait_until { !callbacks.empty? }

    session.close
    callbacks.pop.call

    assert_equal :terminated, session.state
    refute called
  ensure
    session&.close
  end

  def test_unhandled_event_names_are_not_retained
    session, adapter = session_for
    received = Queue.new
    session.on(:marker) { received << true }
    100.times { |index| adapter.emit("unknown#{index}") }
    adapter.emit("marker")
    wait_until { !received.empty? }

    assert_equal [:marker], session.instance_variable_get(:@handlers).keys
  ensure
    session&.close
  end

  def test_close_during_a_write_still_reports_a_session_error
    entered = Queue.new
    release = Queue.new
    transport_class = Class.new do
      define_method(:initialize) do |entered_queue, release_queue|
        @entered = entered_queue
        @release = release_queue
      end
      define_method(:listen) { |&_receive| self }
      define_method(:write) do |_message|
        @entered << true
        @release.pop
        raise Megrez::Error, "write failed"
      end
      define_method(:close) { @release << true }
    end
    session = Megrez::Session.new(transport_class.new(entered, release))
    failure = Queue.new
    worker = Thread.new do
      session.start(adapter_id: "fake")
    rescue StandardError => error
      failure << error
    end
    entered.pop

    session.close
    worker.join

    assert_kind_of Megrez::Error, failure.pop
  ensure
    session&.close
    worker&.kill
    worker&.join
  end

  def test_close_does_not_restore_a_pending_disconnect_state
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"disconnect" => ->(*) { [] }})
    session, = session_for(adapter)
    session.start(adapter_id: "fake")
    disconnect = session.disconnect

    session.close

    assert_equal :terminated, session.state
    assert_raises(Megrez::Error) { disconnect.await }
  ensure
    session&.close
  end

  def test_adapter_errors_and_invalid_results_reject_only_the_request
    failed_response = lambda do |_arguments, request|
      [{"seq" => 900, "type" => "response", "request_seq" => request["seq"], "success" => false,
        "command" => request["command"], "message" => "denied", "body" => {"error" => {"id" => 1}}}]
    end
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      "fail" => failed_response,
      "threads" => {"threads" => "invalid"}
    })
    session, = session_for(adapter)
    session.start(adapter_id: "fake")

    error = assert_raises(Megrez::AdapterError) { session.request("fail").await(timeout: 1) }
    assert_equal "fail", error.command
    assert_equal "denied", error.message
    assert_equal({"error" => {"id" => 1}}, error.body)
    assert error.body["error"].frozen?
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    assert_raises(Megrez::Error) { session.threads.await(timeout: 1) }
    assert_equal :stopped, session.state
  ensure
    session&.close
  end

  def test_rejected_transition_restores_the_previous_state
    failed_launch = lambda do |_arguments, request|
      [{"seq" => 901, "type" => "response", "request_seq" => request["seq"], "success" => false,
        "command" => "launch", "message" => "invalid configuration"}]
    end
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"launch" => failed_launch})
    session, = session_for(adapter)
    session.start(adapter_id: "fake")

    assert_raises(Megrez::AdapterError) { session.launch({}).await(timeout: 1) }
    assert_equal :initialized, session.state
  ensure
    session&.close
  end

  def test_adapter_reverse_requests_are_answered
    session, adapter = session_for
    received = []
    session.on_request("startDebugging") do |arguments|
      received << arguments
      {accepted: true}
    end
    session.start(adapter_id: "fake")

    initialize_request = adapter.messages.find { |message| message["command"] == "initialize" }
    assert initialize_request.dig("arguments", "supportsStartDebuggingRequest")
    refute initialize_request.dig("arguments", "supportsRunInTerminalRequest")

    request = adapter.request_client("startDebugging", "configuration" => {"name" => "child"})
    wait_until do
      adapter.messages.any? { |message| message["type"] == "response" && message["request_seq"] == request["seq"] }
    end
    response = adapter.messages.find { |message| message["type"] == "response" && message["request_seq"] == request["seq"] }
    assert response["success"]
    assert_equal({"accepted" => true}, response["body"])
    assert_equal({"configuration" => {"name" => "child"}}, received.first)
    assert received.first.frozen?

    unknown = adapter.request_client("runInTerminal", {})
    wait_until do
      adapter.messages.any? { |message| message["type"] == "response" && message["request_seq"] == unknown["seq"] }
    end
    response = adapter.messages.find { |message| message["type"] == "response" && message["request_seq"] == unknown["seq"] }
    refute response["success"]
    assert_equal "unsupported adapter request: runInTerminal", response["message"]
    assert_equal ["unsupported adapter request: runInTerminal"], session.errors.map(&:message)
  ensure
    session&.close
  end

  def test_adapter_that_numbers_every_message_zero_and_sends_null_bodies
    zero = lambda do |body, *events|
      lambda do |_arguments, request|
        [{"seq" => 0, "type" => "response", "request_seq" => request["seq"], "success" => true,
          "command" => request["command"], "body" => body},
         *events.map { |event| {"seq" => 0, "type" => "event", "event" => event, "body" => nil} }]
      end
    end
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      "initialize" => zero.call({"supportsConfigurationDoneRequest" => true}),
      "launch" => zero.call(nil, "initialized"),
      "configurationDone" => zero.call(nil, "stopped")
    })
    session, = session_for(adapter)
    session.start(adapter_id: "lldb-dap")

    assert_equal({}, session.launch({}).await(timeout: 1))
    assert_equal({}, session.configuration_done.await(timeout: 1))
    wait_until { session.state == :stopped }
    assert_empty session.errors
  ensure
    session&.close
  end

  def test_configuration_done_is_not_sent_to_an_adapter_without_support
    session, adapter = session_for(Megrez::Testing::FakeAdapter.new(capabilities: {}))
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)

    assert_equal({}, session.configuration_done.await(timeout: 1))
    assert_equal :running, session.state
    refute_includes adapter.messages.map { |message| message["command"] }, "configurationDone"
    assert_raises(Megrez::Error) { session.configuration_done }
  ensure
    session&.close
  end

  def test_initialized_handler_sees_the_capabilities
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      "initialize" => lambda do |_arguments, request|
        [{"seq" => 1, "type" => "response", "request_seq" => request["seq"], "success" => true,
          "command" => "initialize", "body" => {"supportsStepBack" => true}},
         {"seq" => 2, "type" => "event", "event" => "initialized"}]
      end
    })
    session, = session_for(adapter)
    seen = Queue.new
    session.on(:initialized) { seen << session.capabilities }
    session.start(adapter_id: "fake")

    wait_until { !seen.empty? }
    assert_equal({"supportsStepBack" => true}, seen.pop)
  ensure
    session&.close
  end

  def test_disconnect_after_the_debuggee_terminated
    session, adapter = stopped_session
    adapter.emit("terminated")
    wait_until { session.state == :terminated }
    assert_equal 2, session.generation

    session.disconnect.await(timeout: 1)
    assert_equal "disconnect", adapter.messages.last["command"]
  ensure
    session&.close
  end

  def test_invalid_messages_do_not_end_the_session
    adapter_input, output = IO.pipe
    input, adapter_output = IO.pipe
    [adapter_input, output, input, adapter_output].each(&:binmode)
    server = Thread.new do
      while (request = Megrez::Transport.read_message(adapter_input))
        body = request["command"] == "bad" ? [] : {}
        messages = [{seq: 1, type: "event", event: "output", body: []},
          {seq: 2, type: "response", request_seq: request["seq"], success: true, command: request["command"], body: body}]
        messages.each do |message|
          json = JSON.generate(message)
          adapter_output.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
        end
      end
    end
    session = Megrez::Session.new(Megrez::Transport.new(input, output))
    session.start(adapter_id: "fake")

    assert_match(/must be an object/, assert_raises(Megrez::Error) { session.request("bad").await(timeout: 1) }.message)
    assert_equal({}, session.request("good").await(timeout: 1))
    assert_equal :initialized, session.state
    assert_equal ["DAP event body must be an object"], session.errors.map(&:message).uniq
    assert_instance_of Megrez::Error, session.errors.first
  ensure
    session&.close
    server&.kill
    server&.join
    [adapter_input, output, input, adapter_output].each { |io| io&.close }
  end

  def test_exception_info_data_breakpoint_info_and_reverse_execution
    adapter = Megrez::Testing::FakeAdapter.new(responses: {
      "exceptionInfo" => {"exceptionId" => "RuntimeError", "breakMode" => "always", "details" => {"message" => "boom"}},
      "dataBreakpointInfo" => {"dataId" => nil, "description" => "not available"}
    })
    session, = session_for(adapter)
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }

    assert_equal "RuntimeError", session.exception_info(1).await(timeout: 1)["exceptionId"]
    scope = session.scopes(10).await(timeout: 1).first
    info = session.data_breakpoint_info("value0", reference: scope.variables_reference).await(timeout: 1)
    assert_equal "not available", info["description"]
    assert_equal({"name" => "value0", "variablesReference" => 1}, adapter.messages.last["arguments"])

    session.step_back(1, granularity: :line).await(timeout: 1)
    assert_equal({"threadId" => 1, "granularity" => "line"}, adapter.messages.last["arguments"])
    wait_until { session.generation == 2 }
    session.reverse_continue(1).await(timeout: 1)
    assert_equal ["reverseContinue", true], [adapter.messages.last["command"], adapter.messages.last.dig("arguments", "singleThread")]
  ensure
    session&.close
  end

  def test_invalid_arguments_are_rejected_before_anything_is_sent
    session, adapter = stopped_session
    scope = session.scopes(10).await(timeout: 1).first.variables_reference
    sent = adapter.messages.length
    [
      -> { session.scopes("1") }, -> { session.stack_trace("1") }, -> { session.stack_trace(1, levels: -1) },
      -> { session.variables(scope, start: -1) }, -> { session.variables(scope, count: "1") }, -> { session.variables(scope, filter: :all) },
      -> { session.variables(0) }, -> { session.set_variable(scope, 1, "x") }, -> { session.set_variable(scope, "a", 1) },
      -> { session.set_expression("", "1") }, -> { session.set_expression("a", 1) }, -> { session.set_expression("a", "1", frame_id: "1") },
      -> { session.evaluate(1) }, -> { session.evaluate("a", context: "") }, -> { session.evaluate("a", frame_id: "1") },
      -> { session.completions("a", -1) }, -> { session.exception_info("1") }, -> { session.source(-1) },
      -> { session.continue("1") }, -> { session.step_over(1, granularity: :word) }, -> { session.restart_frame("1") },
      -> { session.set_function_breakpoints([""]) }, -> { session.set_breakpoints("a.rb", [{line: 1}]) },
      -> { session.request("") }, -> { session.request("a", {1 => 2}) }, -> { session.request("a", {a: Float::NAN}) },
      -> { session.request("a", {a: Object.new}) }, -> { session.stack_trace(1, start: -1) }, -> { session.completions(1, 1) },
      -> { session.completions("a", 1, frame_id: "1") }, -> { session.step_in(1, target_id: "1") }, -> { session.step_in_targets("1") },
      -> { session.continue(1, all: 1) }, -> { session.reverse_continue(1, all: nil) }, -> { session.disconnect(terminate: 1) },
      -> { session.disconnect(restart: "x") }, -> { session.set_breakpoints("", []) }, -> { session.set_breakpoints("a.rb", "1") },
      -> { session.set_exception_breakpoints([""]) }, -> { session.set_exception_breakpoints(["a"], options: [1]) },
      -> { session.set_data_breakpoints([{}]) }, -> { session.set_data_breakpoints([{dataId: ""}]) },
      -> { session.variables("1") }, -> { session.request("a", []) }, -> { session.request("x" * 257) },
      -> { session.request("a", 64.times.reduce(1) { |value, _| {x: value} }.then { |value| {x: value} }) },
      -> { session.continue({}) }, -> { session.restart(1) }, -> { session.data_breakpoint_info("") }, -> { session.data_breakpoint_info("a", frame_id: "1") }, -> { session.data_breakpoint_info("a", reference: 0) }
    ].each_with_index do |call, index|
      assert_raises(Megrez::Error, ArgumentError, "call #{index}") { call.call }
    end

    assert_equal sent, adapter.messages.length
    assert_equal :stopped, session.state
  ensure
    session&.close
  end

  def test_malformed_response_bodies_fail_their_request
    {
      "threads" => [{"threads" => [1]}, {"threads" => [{"id" => "1", "name" => "x"}]}],
      "stackTrace" => [{}, {"stackFrames" => [{"id" => 1, "name" => "x", "line" => -1, "column" => 0}]},
        {"stackFrames" => [{"id" => 1, "name" => "x", "line" => 1, "column" => 0, "source" => {"path" => 1}}]},
        {"stackFrames" => [{"id" => 1, "name" => "x", "line" => 1, "column" => 0, "source" => {"name" => 1}}]},
        {"stackFrames" => [{"id" => 1, "name" => "x", "line" => 1, "column" => 0, "source" => {"sourceReference" => -1}}]}, {"stackFrames" => [1]},
        {"stackFrames" => [{"id" => 1, "name" => "x", "line" => 1, "column" => 0, "source" => 1}]}],
      "setBreakpoints" => [{"breakpoints" => [1]}],
      "variables" => [{"variables" => [1]}],
      "scopes" => [{"scopes" => [1]}, {"scopes" => [{"name" => "x", "variablesReference" => "1", "expensive" => false}]}, {"scopes" => [{"name" => "x", "variablesReference" => 1}]}, {"scopes" => [{"name" => 1, "variablesReference" => 1, "expensive" => false}]}],
      "evaluate" => [{}, {"result" => "1", "variablesReference" => 1 << 31}, {"result" => "1", "type" => 1}],
      "completions" => [{"targets" => [1]}, {"targets" => [{}]}, {"targets" => [{"label" => "x", "text" => 1}]}, {"targets" => [{"label" => "x", "start" => -1}]}],
      "stepInTargets" => [{"targets" => [1]}, {"targets" => [{"id" => "1", "label" => "x"}]}, {"targets" => [{"id" => 1}]}],
      "exceptionInfo" => [{"breakMode" => "always"}, {"exceptionId" => "E"}, {"exceptionId" => "E", "breakMode" => "always", "details" => 1},
        {"exceptionId" => "E", "breakMode" => "always", "description" => 1}],
      "dataBreakpointInfo" => [{"dataId" => nil}, {"dataId" => 1, "description" => "x"}, {"description" => "x", "accessTypes" => "read"}],
      "source" => [{}, {"content" => "x", "mimeType" => 1}]
    }.each do |command, bodies|
      bodies.each do |body|
        adapter = Megrez::Testing::FakeAdapter.new(responses: {command => body})
        session = stopped_session(adapter: adapter).first
        future = case command
                 when "threads" then session.threads
                 when "stackTrace" then session.stack_trace(1)
                 when "setBreakpoints" then session.set_breakpoints("a.rb", [])
                 when "variables" then session.variables((1 << 32) | 1)
                 when "scopes" then session.scopes(1)
                 when "evaluate" then session.evaluate("a")
                 when "completions" then session.completions("a", 1)
                 when "stepInTargets" then session.step_in_targets(1)
                 when "exceptionInfo" then session.exception_info(1)
                 when "dataBreakpointInfo" then session.data_breakpoint_info("a")
                 when "source" then session.source(1)
                 end
        assert_raises(Megrez::Error, "#{command} #{body}") { future.await(timeout: 5) }
        assert_equal :stopped, session.state
      ensure
        session&.close
      end
    end
  end

  def test_attach_step_out_and_restart
    session, adapter = session_for
    session.start(adapter_id: "fake")
    session.attach("port" => 1).await(timeout: 1)
    assert_equal :configuring, session.state
    session.configuration_done.await(timeout: 1)

    {
      -> { session.step_out(1) } => ["stepOut", {"threadId" => 1}],
      -> { session.restart_frame(10) } => ["restartFrame", {"frameId" => 10}],
      -> { session.restart("x" => 1) } => ["restart", {"x" => 1}]
    }.each do |call, request|
      wait_until { session.state == :stopped }
      assert_equal({}, call.call.await(timeout: 1))
      assert_equal request, adapter.messages.last.values_at("command", "arguments")
    end
  ensure
    session&.close
  end

  def test_constructor_checks_its_arguments
    [%i[write close], %i[listen close], %i[listen write]].each do |methods|
      transport = Class.new { methods.each { |name| define_method(name) { |*, &_block| nil } } }.new
      assert_raises(ArgumentError, methods.inspect) { Megrez::Session.new(transport) }
    end
    assert_raises(ArgumentError) { Megrez::Session.new(Megrez::Testing::FakeAdapter.new.transport, dispatch: nil) }

    closed = 0
    transport = Class.new do
      define_method(:listen) { |&_receive| raise Megrez::Error, "no connection" }
      define_method(:write) { |_message| nil }
      define_method(:close) { closed += 1 }
    end.new
    assert_equal "no connection", assert_raises(Megrez::Error) { Megrez::Session.new(transport) }.message
    assert_equal 1, closed
  end

  def test_start_checks_its_arguments_and_closes_the_session_when_the_adapter_fails
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"initialize" => ->(*) { raise Megrez::AdapterError.new("initialize", "denied") }})
    session, = session_for(adapter)
    [{adapter_id: ""}, {adapter_id: "x" * 257}, {lines_start_at_1: nil}, {columns_start_at_1: 1}, {path_format: "url"}].each do |options|
      assert_raises(Megrez::Error, ArgumentError, options.inspect) { session.start(**{adapter_id: "x"}.merge(options)) }
    end
    assert_empty adapter.messages
    assert_equal :initialized, session.state

    assert_equal "denied", assert_raises(Megrez::AdapterError) { session.start(adapter_id: "x" * 256) }.message
    assert_equal [:terminated, false], [session.state, session.transport.alive?]
    [-> { session.launch({}) }, -> { session.request("a") }].each do |call|
      assert_match(/closed/, assert_raises(Megrez::Error) { call.call }.message)
    end
  ensure
    session&.close
  end

  def test_handlers_need_a_block_and_a_name
    session, = session_for
    handler = -> {}
    assert_same handler, session.on(:stopped, &handler)
    assert_same handler, session.on_request("x" * 256, &handler)
    [-> { session.on(:stopped) }, -> { session.on_request("a") }].each { |call| assert_raises(ArgumentError) { call.call } }
    ["", "x" * 257].each { |name| assert_raises(Megrez::Error) { session.on_request(name) { nil } } }
  ensure
    session&.close
  end

  def test_invalid_calls_leave_the_state_alone
    session, = session_for
    session.start(adapter_id: "fake")
    assert_raises(Megrez::Error) { session.launch(1) }
    assert_equal :initialized, session.state
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    session.continue(1).await(timeout: 1)
    wait_until { session.state == :running }
    assert_match(/invalid while running/, assert_raises(Megrez::Error) { session.continue(1) }.message)
    assert_raises(Megrez::Error) { session.pause("1") }
    assert_equal :running, session.state
  ensure
    session&.close
  end

  def test_too_many_pending_requests
    session, adapter = session_for
    session.start(adapter_id: "fake")
    futures = Array.new(1024) { session.request("never") }
    assert_match(/too many/, assert_raises(Megrez::Error) { session.request("never") }.message)
    assert_equal (1..1025).to_a, adapter.messages.map { |message| message["seq"] }

    session.close
    assert(futures.all? { |future| assert_raises(Megrez::Error) { future.await(timeout: 1) }.message.include?("closed") })
  ensure
    session&.close
  end

  def test_failed_writes_fail_their_request_only
    adapter = Megrez::Testing::FakeAdapter.new(responses: {"broken" => ->(*) { raise Megrez::Error, "write failed" }})
    session, = session_for(adapter)
    session.start(adapter_id: "fake")
    1025.times do
      future = session.request("broken")
      assert future.done?
      assert_equal "write failed", assert_raises(Megrez::Error) { future.await }.message
    end
    assert_equal({}, session.request("x" * 256).await(timeout: 1))
  ensure
    session&.close
  end

  def test_results_that_arrive_after_the_debuggee_moved_on_are_rejected
    {
      "scopes" => ->(session, _reference) { session.scopes(10) }, "variables" => ->(session, reference) { session.variables(reference) },
      "setVariable" => ->(session, reference) { session.set_variable(reference, "a", "1") },
      "setExpression" => ->(session, _reference) { session.set_expression("a", "1") }, "evaluate" => ->(session, _reference) { session.evaluate("a") }
    }.each do |command, call|
      body = {"scopes" => [], "variables" => [], "value" => "1", "result" => "1"}
      {"stopped" => :stopped, "continued" => :running}.each do |event, state|
        held = nil
        adapter = Megrez::Testing::FakeAdapter.new(responses: {command => ->(_arguments, request) { held = request; [] }})
        session, = stopped_session(adapter: adapter)
        generation = session.generation
        future = call.call(session, (generation << 32) | 1)
        adapter.emit(event, "threadId" => 1)
        wait_until { session.state == state && session.generation == (event == "stopped" ? generation + 1 : generation) }
        respond(session, held, body)
        assert_match(/resumed/, assert_raises(Megrez::Error, command) { future.await(timeout: 1) }.message)
      ensure
        session&.close
      end
    end
  end

  def test_references_and_optional_values
    bodies = {
      "evaluate" => {"result" => "x"}, "setExpression" => {"value" => "x", "variablesReference" => 0x7fff_ffff},
      "setBreakpoints" => {"breakpoints" => [{"id" => 3, "verified" => false, "message" => "no code", "line" => 4, "column" => 2}]}
    }
    session, adapter = stopped_session(adapter: Megrez::Testing::FakeAdapter.new(responses: bodies))
    result = session.evaluate("x").await(timeout: 1)
    assert_equal [nil, 0], [result.type, result.variables_reference]
    assert_match(/not expandable/, assert_raises(Megrez::Error) { session.variables(result.variables_reference) }.message)
    reference = session.set_expression("x", "x").await(timeout: 1).variables_reference
    session.set_variable(reference, "a", "1").await(timeout: 1)
    assert_equal({"variablesReference" => 0x7fff_ffff, "name" => "a", "value" => "1"}, adapter.messages.last["arguments"])
    breakpoint = session.set_breakpoints("a.rb", []).await(timeout: 1).first
    assert_equal [3, false, "no code", 4, 2, nil], [breakpoint.id, breakpoint.verified, breakpoint.message, breakpoint.line, breakpoint.column, breakpoint.source]
  ensure
    session&.close
  end

  def test_unexpected_responses
    session, = session_for
    session.start(adapter_id: "fake")
    respond(session, {"seq" => 77, "command" => "never"})
    assert_equal ["unsolicited DAP response"], session.errors.map(&:message)
    future = session.request("never", 63.times.reduce(1) { |value, _| {x: value} }.then { |value| {x: value} })
    respond(session, {"seq" => future.id, "command" => "other"})
    assert_match(/mismatched/, assert_raises(Megrez::Error) { future.await(timeout: 1) }.message)

    cancelled = session.request("never")
    cancelled.cancel
    received = {"type" => "response", "request_seq" => cancelled.id}
    session.send(:enqueue, nil, Megrez::Transport::InvalidMessage.new("bad body", received))
    assert_equal 1, session.errors.length
    session.send(:enqueue, {"seq" => 1, "type" => "unknown"}, nil)
    wait_until { session.errors.length == 2 }

    session.close
    respond(session, {"seq" => 78, "command" => "never"})
    assert_equal 2, session.errors.length
  ensure
    session&.close
  end

  def test_errors_are_kept_short
    session, adapter = session_for
    messages = [["RuntimeError: ", RuntimeError.new("ab" * 3000)], ["", Megrez::Error.new("a#{"b" * 4096}")], ["", Megrez::AdapterError.new("broken", "last")]]
    queue = messages.map(&:last)
    session.on(:broken) { raise queue.shift }
    3.times { adapter.emit("broken") }
    wait_until { session.errors.length == 3 }
    assert_equal messages.map { |prefix, error| "#{prefix}#{error.message}"[0, 4096] }, session.errors.map(&:message)
    assert_same messages.last.last, session.errors.last

    session.on(:counted) { |body| raise body["number"].to_s }
    105.times { |number| adapter.emit("counted", "number" => number) }
    wait_until { session.errors.last.message == "RuntimeError: 104" }
    assert_equal (5..104).map { |number| "RuntimeError: #{number}" }, session.errors.map(&:message)
  ensure
    session&.close
  end

  def test_failing_reverse_requests_are_answered_with_the_reason
    session, adapter = session_for
    results = {"number" => 5, "object" => {a: Object.new}, "nothing" => nil}
    results.each { |name, value| session.on_request(name.to_sym) { value } }
    session.on_request("long") { raise "ab" * 3000 }
    {
      "number" => [false, "adapter request result must be an object"], "object" => [false, "unsupported DAP value: Object"],
      "long" => [false, ("ab" * 3000)[0, 4096]], "nothing" => [true, nil]
    }.each do |name, expected|
      request = adapter.request_client(name)
      answer = nil
      wait_until { answer = adapter.messages.find { |message| message["request_seq"] == request["seq"] } }
      assert_equal expected, answer.values_at("success", "message"), name
    end
    assert_equal 3, session.errors.length
  ensure
    session&.close
  end

  def test_handlers_may_close_the_session
    %w[event request].each do |kind|
      session, adapter = session_for
      results = Queue.new
      close = lambda do |_body|
        results << [session.close, session.state]
        {}
      end
      kind == "event" ? session.on(:stopped, &close) : session.on_request("stopped", &close)
      kind == "event" ? adapter.emit("stopped") : adapter.request_client("stopped")

      assert_equal [nil, :terminated], results.pop
      wait_until { !session.instance_variable_get(:@dispatcher).alive? }
      assert_empty session.errors
      assert_empty adapter.messages
    ensure
      session&.close
    end
  end

  def test_close_with_a_full_event_queue
    release = Queue.new
    session, adapter = session_for(dispatch: ->(&block) { release.pop; block.call })
    1030.times { adapter.emit("output") }
    wait_until { session.instance_variable_get(:@inbound).size == 1024 }
    worker = Thread.new { session.close }
    release.close

    assert worker.join(10), "close did not return"
  ensure
    worker&.kill
    release&.close
  end

  def test_a_handler_may_close_the_session_with_a_full_event_queue
    session, adapter = session_for
    closed = Queue.new
    session.on(:output) do
      wait_until { session.instance_variable_get(:@inbound).size == 1024 }
      closed << session.close
    end
    1030.times { adapter.emit("output") }
    worker = Thread.new { closed.pop }

    assert worker.join(10), "close did not return"
    assert_empty closed
  ensure
    worker&.kill
  end

  def test_a_lost_connection_ends_the_session
    adapter_input, output = IO.pipe
    input, adapter_output = IO.pipe
    [adapter_input, output, input, adapter_output].each(&:binmode)
    session = Megrez::Session.new(Megrez::Transport.new(input, output))
    server = Thread.new do
      request = Megrez::Transport.read_message(adapter_input)
      adapter_output.write(Megrez::Transport.frame({seq: 1, type: "response", request_seq: request["seq"], success: true, command: "initialize", body: {}}))
      Megrez::Transport.read_message(adapter_input)
      adapter_output.close
    end
    session.start(adapter_id: "fake")
    error = assert_raises(Megrez::Error) { session.request("a").await(timeout: 5) }

    assert_equal "debug adapter closed its connection", error.message
    assert_equal [:terminated, 1, ["debug adapter closed its connection"]], [session.state, session.generation, session.errors.map(&:message)]
  ensure
    session&.close
    server&.join(1)
    [adapter_input, output, input, adapter_output].each { |io| io&.close }
  end

  private

  def respond(session, request, body = {})
    session.send(:enqueue, {
      "seq" => 999, "type" => "response", "request_seq" => request["seq"], "success" => true, "command" => request["command"], "body" => body
    }, nil)
  end

  def stopped_session(variable_count: 3, adapter: Megrez::Testing::FakeAdapter.new(variable_count: variable_count), **options)
    session, = session_for(adapter, **options)
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    [session, adapter]
  end
end
