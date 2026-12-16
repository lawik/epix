defmodule Epix.TelemetryTest do
  @moduledoc """
  The `:telemetry` events of a run, and of the sandbox: names, measurements, and
  metadata limited to ids and outcomes. Handlers are global, so each test tags
  its run (or checks the emitting process) and ignores everything else.
  """
  use ExUnit.Case, async: true

  alias Epix.{Loop, Runner, Telemetry}
  alias Epix.Loop.{Config, Turn}
  alias ReqLLM.{Context, Message, ToolCall}

  # Forwards events carrying this test's tag (or, with `pid:`, emitted by that
  # process) to the test.
  defp listen(filter) do
    test = self()
    id = "epix-telemetry-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        id,
        Telemetry.events(),
        fn name, measurements, meta, _config ->
          if match?(filter, meta, self()), do: send(test, {:telemetry, name, measurements, meta})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp match?({:tag, tag}, meta, _pid), do: Map.get(meta, :tag) == tag
  defp match?({:pid, pid}, _meta, emitter), do: emitter == pid

  defp received do
    receive do
      {:telemetry, name, measurements, meta} -> [{name, measurements, meta} | received()]
    after
      50 -> []
    end
  end

  defp call(id, name),
    do: %ToolCall{id: id, type: "function", function: %{name: name, arguments: "{}"}}

  defp calling(calls) do
    %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: calls},
      tool_calls: calls,
      finish_reason: :tool_calls,
      usage: %{input_tokens: 40, output_tokens: 7}
    }
  end

  defp answer,
    do: %Turn{message: %Message{role: :assistant, content: []}, text: "ok", finish_reason: :stop}

  test "events/0 lists the span phases and the plain events" do
    events = Telemetry.events()
    assert [:epix, :run, :start] in events
    assert [:epix, :lua, :exception] in events
    assert [:epix, :retry] in events
    assert [:epix, :compaction] in events
  end

  test "a run reports its span, each model request and each tool, tagged with its metadata" do
    tag = make_ref()
    listen({:tag, tag})

    {:ok, turns} =
      Agent.start_link(fn -> [{:ok, calling([call("c1", "t")])}, {:ok, answer()}] end)

    model = fn _c, _cfg, _r -> Agent.get_and_update(turns, fn [t | rest] -> {t, rest} end) end
    state = Loop.init(Context.new([Context.user("secret prompt")]), %Config{})

    {{:ok, "ok"}, _final} =
      Runner.run(state, model, fn _c, _r -> "secret result" end, telemetry_metadata: %{tag: tag})

    events = received()
    names = Enum.map(events, &elem(&1, 0))

    assert names == [
             [:epix, :run, :start],
             [:epix, :model, :start],
             [:epix, :model, :stop],
             [:epix, :tool, :start],
             [:epix, :tool, :stop],
             [:epix, :model, :start],
             [:epix, :model, :stop],
             [:epix, :run, :stop]
           ]

    assert {_, %{input_tokens: 40, output_tokens: 7, duration: _},
            %{outcome: :ok, attempt: 1, step: 0}} =
             Enum.at(events, 2)

    assert {_, %{duration: _}, %{tool: "t", call_id: "c1", ran: true, step: 0}} =
             Enum.at(events, 4)

    assert {_, %{duration: _}, %{outcome: :ok, stop_reason: :stop, steps: 1}} = List.last(events)

    # Ids and outcomes only: no prompt, code or result anywhere.
    refute inspect(events) =~ "secret"
  end

  test "retries and compactions are events" do
    tag = make_ref()
    listen({:tag, tag})

    {:ok, replies} =
      Agent.start_link(fn -> [{:error, "503 Service Unavailable"}, {:ok, answer()}] end)

    model = fn _c, _cfg, _r -> Agent.get_and_update(replies, fn [r | rest] -> {r, rest} end) end
    compaction = fn _messages -> {:ok, [Context.user("s")]} end

    config = %Config{retry_base_delay: 1, context_window: 10, max_tokens: 1}
    state = Loop.init(Context.new([Context.user(String.duplicate("x", 400))]), config)

    {{:ok, "ok"}, _} =
      Runner.run(state, model, fn _c, _r -> "" end,
        compaction: compaction,
        telemetry_metadata: %{tag: tag}
      )

    events = received()

    assert {_, %{before: 100, after: 0}, %{reason: :threshold, outcome: :ok}} =
             Enum.find(events, &(elem(&1, 0) == [:epix, :compaction]))

    assert {_, %{delay_ms: 1}, %{attempt: 1, max: 3}} =
             Enum.find(events, &(elem(&1, 0) == [:epix, :retry]))

    assert {_, _, %{outcome: :error, attempt: 1}} =
             Enum.find(events, &(elem(&1, 0) == [:epix, :model, :stop]))
  end

  test "each sandbox run is a span with its outcome" do
    {:ok, sandbox} = Epix.Lua.Sandbox.start_link()
    listen({:pid, sandbox})

    Epix.Lua.Sandbox.eval(sandbox, "return 1")
    Epix.Lua.Sandbox.eval(sandbox, "error('no')")
    Epix.Lua.Sandbox.eval(sandbox, "while true do end", 20)

    outcomes =
      for {[:epix, :lua, :stop], _, %{kind: :eval, outcome: outcome}} <- received(), do: outcome

    assert outcomes == [:ok, :error, :timeout]
  end
end
