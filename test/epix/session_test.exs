defmodule Epix.SessionTest do
  use ExUnit.Case, async: true

  alias Epix.{Abort, Session}
  alias Epix.Loop.Turn
  alias ReqLLM.{Message, ToolCall}

  defp done_turn,
    do: %Turn{
      message: %Message{role: :assistant, content: []},
      text: "done",
      finish_reason: :stop
    }

  # A model that returns immediately.
  defp instant_model, do: fn _ctx, _cfg, _rctx -> {:ok, done_turn()} end

  # A model that signals it started, then blocks until the run is cancelled.
  defp blocking_model(test_pid) do
    fn _ctx, _cfg, rctx ->
      send(test_pid, :model_running)
      wait_for_cancel(rctx.abort)
    end
  end

  defp wait_for_cancel(abort) do
    if Abort.cancelled?(abort) do
      {:error, :cancelled}
    else
      Process.sleep(5)
      wait_for_cancel(abort)
    end
  end

  defp start(opts) do
    {:ok, session} = Session.start_link([api_key: "test"] ++ opts)
    session
  end

  test "parse_args takes JSON objects and names what is wrong with anything else" do
    assert Session.parse_args(~s({"x": 1, "y": "z"})) == {:ok, %{"x" => 1, "y" => "z"}}
    assert Session.parse_args(%{"x" => 1}) == {:ok, %{"x" => 1}}
    assert Session.parse_args(nil) == {:ok, %{}}
    assert Session.parse_args("") == {:ok, %{}}
    assert {:error, "the arguments are not valid JSON (" <> _} = Session.parse_args("{not json")
    assert Session.parse_args("[1, 2]") == {:error, "the arguments are JSON but not an object"}
  end

  test "a run completes off the call path and updates the context" do
    session = start(model_fun: instant_model())
    assert {:ok, "done"} = Session.run(session, "hi")
    roles = Enum.map(Session.context(session).messages, & &1.role)
    assert roles == [:system, :user, :assistant]
  end

  test "cancel/1 stops an in-flight run; idle cancel reports :idle" do
    session = start(model_fun: blocking_model(self()))
    assert {:error, :idle} = Session.cancel(session)

    task = Task.async(fn -> Session.run(session, "hi") end)
    assert_receive :model_running, 1000

    assert :ok = Session.cancel(session)
    assert {:error, :cancelled} = Task.await(task)
    # After the run, the session is idle again.
    assert {:error, :idle} = Session.cancel(session)
  end

  test "a second run while one is active returns :busy" do
    session = start(model_fun: blocking_model(self()))
    task = Task.async(fn -> Session.run(session, "first") end)
    assert_receive :model_running, 1000

    assert {:error, :busy} = Session.run(session, "second")

    Session.cancel(session)
    assert {:error, :cancelled} = Task.await(task)
  end

  test "context/1 is answerable while a run is in flight (off the call path)" do
    session = start(model_fun: blocking_model(self()))
    task = Task.async(fn -> Session.run(session, "hi") end)
    assert_receive :model_running, 1000

    # The GenServer answers despite the run being in progress (it returns the
    # last committed context; the in-flight prompt commits when the run finishes).
    roles = Enum.map(Session.context(session).messages, & &1.role)
    assert roles == [:system]

    Session.cancel(session)
    Task.await(task)
  end

  test "steer/2 reports :idle when no run is active" do
    session = start(model_fun: instant_model())
    assert {:error, :idle} = Session.steer(session, "hello")
  end

  test "Lua tool calls emit :lua_call and :lua_result around real dispatch" do
    good = tool_call("c1", "lua_eval", ~s({"code":"return 2+2"}))
    bad = tool_call("c2", "lua_eval", ~s({"code":"return ("}))

    turns = [
      %Turn{
        message: %Message{role: :assistant, content: [], tool_calls: [good, bad]},
        tool_calls: [good, bad],
        finish_reason: :tool_calls
      },
      done_turn()
    ]

    {:ok, agent} = Agent.start_link(fn -> turns end)

    scripted = fn _ctx, _cfg, _rctx ->
      {:ok, Agent.get_and_update(agent, fn [t | rest] -> {t, rest} end)}
    end

    test_pid = self()
    # No :tool_fun override, so the session's real sandbox dispatch runs.
    session = start(model_fun: scripted)
    emit = fn event -> send(test_pid, {:event, event}) end

    assert {:ok, "done"} = Session.run(session, "hi", emit: emit)

    assert_receive {:event, {:lua_call, %{tool: "lua_eval", code: "return 2+2"}}}
    assert_receive {:event, {:lua_result, %{code: "return 2+2", result: "4", ok: true}}}

    assert_receive {:event, {:lua_call, %{code: "return ("}}}
    assert_receive {:event, {:lua_result, %{code: "return (", result: "ERROR: " <> _, ok: false}}}
  end

  # Answers each model call with the next scripted turn.
  defp scripted(turns) do
    {:ok, agent} = Agent.start_link(fn -> turns end)
    fn _ctx, _cfg, _rctx -> {:ok, Agent.get_and_update(agent, fn [t | rest] -> {t, rest} end)} end
  end

  defp tool_turn(calls) do
    %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: calls},
      tool_calls: calls,
      finish_reason: :tool_calls
    }
  end

  defp collect(emit_events \\ []) do
    receive do
      {:event, event} -> collect([event | emit_events])
    after
      0 -> Enum.reverse(emit_events)
    end
  end

  defp emit_to_test do
    test = self()
    fn event -> send(test, {:event, event}) end
  end

  describe "steering a run does not get to" do
    # A model that tells the test it is running, waits for :go, then answers
    # with `reply`; each call's messages go to the test too.
    defp gated_model(test, reply) do
      fn ctx, _cfg, _rctx ->
        send(test, {:model_called, ctx.messages})

        receive do
          :go -> reply
        end
      end
    end

    defp texts(messages), do: for(%{role: :user, content: [%{text: t}]} <- messages, do: t)

    test "is sent ahead of the next run's prompt when the run fails" do
      session = start(model_fun: gated_model(self(), {:error, :boom}))
      task = Task.async(fn -> Session.run(session, "first") end)
      assert_receive {:model_called, _}

      assert :ok = Session.steer(session, "also do this")
      send(:sys.get_state(session).run.pid, :go)
      assert Task.await(task) == {:error, :boom}
      assert Session.status(session).queued == 1

      task = Task.async(fn -> Session.run(session, "second") end)
      assert_receive {:model_called, messages}
      assert texts(messages) == ["first", "also do this", "second"]
      send(:sys.get_state(session).run.pid, :go)
      Task.await(task)
      assert Session.status(session).queued == 0
    end

    test "is kept when the run is cancelled, and dropped by reset" do
      session = start(model_fun: blocking_model(self()))
      task = Task.async(fn -> Session.run(session, "first") end)
      assert_receive :model_running

      :ok = Session.steer(session, "steered")
      :ok = Session.cancel(session)
      assert Task.await(task) == {:error, :cancelled}
      assert Session.status(session).queued == 1

      :ok = Session.reset(session)
      assert Session.status(session).queued == 0
    end
  end

  describe "details: true" do
    test "returns how the run ended with its text" do
      session = start(model_fun: instant_model())

      assert Session.run(session, "hi", details: true) ==
               {:ok, %{text: "done", stop_reason: :stop, steps: 0}}

      assert Session.run(session, "hi") == {:ok, "done"}
    end

    test "tells a run that hit the step limit from an answer" do
      call = tool_call("c1", "lua_list_tools", "{}")
      session = start(model_fun: fn _c, _cfg, _r -> {:ok, tool_turn([call])} end, max_steps: 2)

      assert {:ok, %{stop_reason: :max_steps, steps: 2, text: nil}} =
               Session.run(session, "loop", details: true)
    end

    test "without details, a run that hit the step limit is an error" do
      call = tool_call("c1", "lua_list_tools", "{}")
      session = start(model_fun: fn _c, _cfg, _r -> {:ok, tool_turn([call])} end, max_steps: 2)

      assert Session.run(session, "loop") == {:error, {:max_steps, 2}}

      # The skipped calls were answered, so the session takes the next prompt.
      assert %{role: :tool} = List.last(Session.context(session).messages)
      assert {:error, {:max_steps, 2}} = Session.run(session, "again")
    end

    test "leaves errors as they are" do
      session = start(model_fun: fn _c, _cfg, _r -> {:error, :boom} end)
      assert Session.run(session, "hi", details: true) == {:error, :boom}
    end
  end

  describe "cancel during a Lua run" do
    defmodule SlowApi do
      @behaviour Epix.Lua.Api

      @impl true
      def install(lua, test) do
        Lua.set!(lua, ["slow", "wait"], fn _args ->
          send(test, :lua_waiting)
          Process.sleep(30_000)
          [true]
        end)
      end

      @impl true
      def docs(_test), do: ""
    end

    test "stops the Lua run at once instead of waiting for it" do
      call = tool_call("c1", "lua_eval", ~s<{"code": "return slow.wait()"}>)
      model = fn _c, _cfg, _r -> {:ok, tool_turn([call])} end
      session = start(model_fun: model, apis: [{SlowApi, self()}])

      emit = emit_to_test()
      task = Task.async(fn -> Session.run(session, "wait", emit: emit) end)
      assert_receive :lua_waiting, 5_000

      cancel = fn -> Session.cancel(session) && Task.await(task, 5_000) end
      {ms, result} = :timer.tc(cancel, :millisecond)
      assert result == {:error, :cancelled}
      assert ms < 1_000

      bodies = for {:tool_result, %{body: body}} <- collect(), do: body
      assert ["ERROR: Lua run cancelled." <> _] = bodies
    end
  end

  describe "malformed tool calls" do
    test "arguments that are not a JSON object are reported as such, and nothing runs" do
      bad = tool_call("c1", "lua_eval", ~s({"code": "return 1"))
      list = tool_call("c2", "lua_eval", "[1]")
      session = start(model_fun: scripted([tool_turn([bad, list]), done_turn()]))

      assert {:ok, "done"} = Session.run(session, "hi", emit: emit_to_test())
      events = collect()

      assert [first, second] = for({:tool_result, r} <- events, do: r.body)
      assert first =~ "ERROR: the arguments are not valid JSON ("
      assert first =~ "Send the call again with a valid JSON object."
      assert second =~ "ERROR: the arguments are JSON but not an object."
      refute Enum.any?(events, &match?({:lua_call, _}, &1))
    end
  end

  describe "Lua tool events" do
    test "define and run carry the tool's source; unknown tools carry none" do
      define =
        tool_call(
          "c1",
          "lua_define_tool",
          Jason.encode!(%{
            name: "double",
            description: "doubles n",
            params: ["n"],
            code: "return n * 2"
          })
        )

      run = tool_call("c2", "lua_run_tool", ~s({"name":"double","arguments":{"n":21}}))
      missing = tool_call("c3", "lua_run_tool", ~s({"name":"nope"}))
      listing = tool_call("c4", "lua_list_tools", "{}")

      session =
        start(model_fun: scripted([tool_turn([define, run, missing, listing]), done_turn()]))

      assert {:ok, "done"} = Session.run(session, "hi", emit: emit_to_test())
      events = collect()

      calls = for {:lua_call, call} <- events, do: call

      assert [
               %{tool: "lua_define_tool", code: "return n * 2"},
               %{tool: "lua_run_tool", code: "return n * 2"}
             ] = calls

      assert {:lua_result, %{tool: "lua_run_tool", result: "42", ok: true}} in Enum.map(
               events,
               fn
                 {:lua_result, r} -> {:lua_result, Map.take(r, [:tool, :result, :ok])}
                 other -> other
               end
             )

      # The unknown tool and the listing are dispatched but have no Lua source.
      results = for {:tool_result, r} <- events, do: r
      assert Enum.any?(results, &(&1.body =~ "no tool named"))
      assert length(results) == 4
    end
  end

  describe "compaction" do
    test "a context over the threshold is summarized through the model" do
      test = self()

      model_fun = fn context, cfg, _rctx ->
        if cfg.tools == [] do
          [%{content: [%{text: prompt}]}] = context.messages
          send(test, {:summarize, prompt})
          {:ok, %{done_turn() | text: "they asked about a's"}}
        else
          send(test, {:model_saw, Enum.map(context.messages, & &1.role)})
          {:ok, %{done_turn() | message: ReqLLM.Context.assistant("done")}}
        end
      end

      session =
        start(
          model_fun: model_fun,
          context_window: 2_000,
          max_tokens: 100,
          compaction_threshold: 0.5
        )

      assert {:ok, "done"} = Session.run(session, String.duplicate("a", 2_000))
      assert_receive {:model_saw, [:system, :user]}

      assert {:ok, "done"} = Session.run(session, "next", emit: emit_to_test())

      # The summarizer sees the older messages as a transcript...
      assert_receive {:summarize, prompt}
      assert prompt =~ "Summarize this conversation"
      assert prompt =~ "User: aaaa"
      refute prompt =~ "next"

      # ...and the model then gets the summary in their place, with the recent
      # messages that fit compaction_keep_tokens kept as they were.
      assert_receive {:model_saw, [:system, :user, :assistant, :user]}
      assert {:compaction, %{reason: :threshold}} = List.keyfind(collect(), :compaction, 0)

      [_system, summary | _] = Session.context(session).messages

      assert [%{text: "[Summary of earlier conversation]\nthey asked about a's"}] =
               summary.content
    end

    test "a huge transcript is cut down before it reaches the summarizer" do
      test = self()

      model_fun = fn context, cfg, _rctx ->
        if cfg.tools == [] do
          [%{content: [%{text: prompt}]}] = context.messages
          send(test, {:summarize, prompt})
          {:ok, %{done_turn() | text: "short"}}
        else
          {:ok, done_turn()}
        end
      end

      session = start(model_fun: model_fun, context_window: 4_000, compaction_threshold: 0.5)
      assert {:ok, "done"} = Session.run(session, String.duplicate("a", 20_000))
      assert {:ok, "done"} = Session.run(session, "next")

      assert_receive {:summarize, prompt}
      assert prompt =~ "…[cut]"
      assert String.length(prompt) < 3_000
    end

    test "a summary cut off at its output limit is not used" do
      model_fun = fn _context, cfg, _rctx ->
        if cfg.tools == [],
          do: {:ok, %{done_turn() | text: "half a summ", finish_reason: :length}},
          else: {:ok, done_turn()}
      end

      session = start(model_fun: model_fun, context_window: 400, compaction_threshold: 0.5)
      assert {:ok, "done"} = Session.run(session, String.duplicate("a", 2_000))
      assert {:ok, "done"} = Session.run(session, "next", emit: emit_to_test())

      refute List.keyfind(collect(), :compaction, 0)
      roles = Enum.map(Session.context(session).messages, & &1.role)
      assert roles == [:system, :user, :assistant, :user, :assistant]
    end

    test "the summary gets its own output budget and no tools" do
      test = self()

      model_fun = fn _context, cfg, _rctx ->
        if cfg.tools == [], do: send(test, {:summary_budget, cfg.max_tokens})
        {:ok, %{done_turn() | text: "summary"}}
      end

      session =
        start(
          model_fun: model_fun,
          context_window: 32_000,
          max_tokens: 1_000,
          summary_max_tokens: 3_000,
          compaction_threshold: 0.01
        )

      assert {:ok, _} = Session.run(session, String.duplicate("a", 2_000))
      assert {:ok, _} = Session.run(session, "next")
      assert_receive {:summary_budget, 3_000}
    end

    test "a failing summarizer leaves the context as it was and the run goes on" do
      model_fun = fn _context, cfg, _rctx ->
        if cfg.tools == [], do: {:error, :summarizer_down}, else: {:ok, done_turn()}
      end

      session = start(model_fun: model_fun, context_window: 400, compaction_threshold: 0.5)
      assert {:ok, "done"} = Session.run(session, String.duplicate("a", 2_000))
      assert {:ok, "done"} = Session.run(session, "next")

      roles = Enum.map(Session.context(session).messages, & &1.role)
      assert roles == [:system, :user, :assistant, :user, :assistant]
    end
  end

  describe "contained failures" do
    test "a raising hook outside tool dispatch fails the run, not the session" do
      session = start(model_fun: instant_model())
      boom = fn _messages -> raise "transform exploded" end

      assert {:error, {:run_crashed, "transform exploded"}} =
               Session.run(session, "hi", transform_context: boom)

      # The session is still usable and kept no half-finished turn.
      assert {:ok, "done"} = Session.run(session, "again")
    end

    test "a throwing hook is contained the same way" do
      session = start(model_fun: instant_model())

      assert {:error, {:run_crashed, {:throw, :nope}}} =
               Session.run(session, "hi", transform_context: fn _ -> throw(:nope) end)
    end

    test "a run process killed from outside still answers the caller" do
      session = start(model_fun: blocking_model(self()))
      task = Task.async(fn -> Session.run(session, "hi") end)
      assert_receive :model_running, 1000

      %{run: %{pid: run_pid}} = :sys.get_state(session)
      Process.exit(run_pid, :kill)

      assert {:error, {:run_crashed, :killed}} = Task.await(task)
      assert %{running: false} = Session.status(session)
    end

    test "stray messages are ignored" do
      session = start(model_fun: instant_model())
      send(session, :unexpected)
      assert {:ok, "done"} = Session.run(session, "hi")
    end
  end

  describe "lifecycle" do
    test "stopping a session stops the sandbox it started" do
      session = start(model_fun: instant_model())
      sandbox = Session.sandbox(session)
      ref = Process.monitor(sandbox)

      GenServer.stop(session)
      assert_receive {:DOWN, ^ref, :process, ^sandbox, _reason}
    end

    test "a sandbox passed in belongs to the caller and outlives the session" do
      {:ok, sandbox} = Epix.Lua.Sandbox.start_link()
      session = start(model_fun: instant_model(), sandbox: sandbox)

      GenServer.stop(session)
      assert Process.alive?(sandbox)
      assert {:ok, "2"} = Epix.Lua.Sandbox.eval(sandbox, "return 1 + 1")
    end

    test "stopping mid-run kills the run" do
      session = start(model_fun: blocking_model(self()))
      _task = Task.async(fn -> catch_exit(Session.run(session, "hi")) end)
      assert_receive :model_running, 1000

      %{run: %{pid: run_pid, steer: steer}} = :sys.get_state(session)
      run_ref = Process.monitor(run_pid)
      steer_ref = Process.monitor(steer)

      GenServer.stop(session)
      assert_receive {:DOWN, ^run_ref, :process, ^run_pid, :killed}
      assert_receive {:DOWN, ^steer_ref, :process, ^steer, _reason}
    end
  end

  describe "configuration" do
    test "a custom :backend performs the model call" do
      defmodule EchoBackend do
        @behaviour Epix.Backend

        @impl true
        def call(context, config, _ctx) do
          last = List.last(context.messages)
          [%{text: text}] = last.content

          {:ok,
           %Epix.Loop.Turn{
             message: ReqLLM.Context.assistant("echo: " <> text),
             text: "echo: #{text} (#{config.model})",
             finish_reason: :stop
           }}
        end
      end

      session = start(backend: EchoBackend, model: "local-model")
      assert {:ok, "echo: ping (local-model)"} = Session.run(session, "ping")
    end

    test "a :system_prompt replaces the built-in one" do
      session = start(model_fun: instant_model(), system_prompt: "You are terse.")

      assert [%{role: :system, content: [%{text: "You are terse."}]}] =
               Session.context(session).messages
    end

    test "status reports the model id for a req_llm model" do
      session = start(model_fun: instant_model(), model: ReqLLM.model!("openai:gpt-4o"))
      assert %{model: "gpt-4o", running: false, messages: 1} = Session.status(session)
    end

    test ":lua_limits reach the sandbox" do
      loop = tool_call("c1", "lua_eval", ~s({"code":"for i = 1, 100000 do end return 1"}))

      session =
        start(
          model_fun: scripted([tool_turn([loop]), done_turn()]),
          lua_limits: [max_instructions: 1_000]
        )

      assert {:ok, "done"} = Session.run(session, "hi", emit: emit_to_test())
      assert [result] = for({:tool_result, r} <- collect(), do: r.body)
      assert result =~ "instruction budget exceeded"
    end

    test "save/1 is a no-op without :persist" do
      session = start(model_fun: instant_model())
      assert :ok = Session.save(session)
    end
  end

  defp tool_call(id, name, args_json) do
    %ToolCall{id: id, type: "function", function: %{name: name, arguments: args_json}}
  end
end
