# frozen_string_literal: true

require_relative "test_helper"

class SessionTest < Minitest::Test
  def test_handshake_breakpoints_and_state_machine
    session, adapter = session_for
    breakpoint = Megrez::SourceBreakpoint.new(
      line: 4, column: 2, condition: "ready?", hit_condition: "3", log_message: "hit"
    )

    assert_equal :initialized, session.state
    assert_raises(Megrez::Error) { session.launch({}) }
    capabilities = session.start(adapter_id: "fake")
    assert capabilities.frozen?
    assert_raises(Megrez::Error) { session.start(adapter_id: "fake") }
    assert_equal({}, session.launch("program" => "app.rb").await(timeout: 1))
    assert_equal :configuring, session.state

    result = session.set_breakpoints("app.rb", [breakpoint]).await(timeout: 1)
    assert_equal [4], result.map(&:line)
    assert result.first.verified
    assert result.first.frozen?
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
    scope = session.scopes(frame.id).await(timeout: 1).first
    variables = session.variables(scope.variables_reference, start: 0, count: 3, filter: :named).await(timeout: 1)
    assert_equal %w[value0 value1 value2], variables.map(&:name)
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
    assert received.first.frozen?

    unknown = adapter.request_client("runInTerminal", {})
    wait_until do
      adapter.messages.any? { |message| message["type"] == "response" && message["request_seq"] == unknown["seq"] }
    end
    response = adapter.messages.find { |message| message["type"] == "response" && message["request_seq"] == unknown["seq"] }
    refute response["success"]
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

    assert_raises(Megrez::Error) { session.request("bad").await(timeout: 1) }
    assert_equal({}, session.request("good").await(timeout: 1))
    assert_equal :initialized, session.state
    assert_equal ["DAP event body must be an object"], session.errors.map(&:message).uniq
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
      -> { session.data_breakpoint_info("") }, -> { session.data_breakpoint_info("a", frame_id: "1") }, -> { session.data_breakpoint_info("a", reference: 0) }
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
        {"stackFrames" => [{"id" => 1, "name" => "x", "line" => 1, "column" => 0, "source" => {"sourceReference" => -1}}]}, {"stackFrames" => [1]}],
      "scopes" => [{"scopes" => [{"name" => "x", "variablesReference" => 1}]}, {"scopes" => [{"name" => 1, "variablesReference" => 1, "expensive" => false}]}],
      "evaluate" => [{}, {"result" => "1", "variablesReference" => 1 << 31}, {"result" => "1", "type" => 1}],
      "completions" => [{"targets" => [{}]}, {"targets" => [{"label" => "x", "text" => 1}]}, {"targets" => [{"label" => "x", "start" => -1}]}],
      "stepInTargets" => [{"targets" => [{"id" => "1", "label" => "x"}]}, {"targets" => [{"id" => 1}]}],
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

  private

  def stopped_session(variable_count: 3, adapter: Megrez::Testing::FakeAdapter.new(variable_count: variable_count), **options)
    session, = session_for(adapter, **options)
    session.start(adapter_id: "fake")
    session.launch({}).await(timeout: 1)
    session.configuration_done.await(timeout: 1)
    wait_until { session.state == :stopped }
    [session, adapter]
  end
end
