defmodule Epix.Chat.ProjectionTest do
  use ExUnit.Case, async: true

  alias Epix.Chat.Projection

  setup do: %{state: Projection.new()}

  test "new/0 starts empty and idle" do
    assert Projection.new() == %{messages: [], status: :idle, log: [], tokens: 0, stream: nil}
  end

  test "user_prompt appends a user message, logs it, and marks thinking", %{state: state} do
    state = Projection.user_prompt(state, "hello")
    assert state.status == :thinking
    assert state.messages == [%{role: :user, text: "hello"}]
    assert state.log == ["» you: hello"]
  end

  test "steer_prompt appends the message and logs it as a steer", %{state: state} do
    state = Projection.steer_prompt(state, "actually use flags")
    assert state.messages == [%{role: :user, text: "actually use flags"}]
    assert state.log == ["↷ steer: actually use flags"]
  end

  test "a status event updates status without logging", %{state: state} do
    state = Projection.apply_event(state, {:status, :running_tools})
    assert state.status == :running_tools
    assert state.log == []
  end

  test "request and response events populate the stage log", %{state: state} do
    state =
      state
      |> Projection.apply_event({:request, %{step: 0}})
      |> Projection.apply_event({:response, %{finish_reason: :tool_calls, ms: 1200, tokens: 208}})

    assert state.log == ["→ request · step 0", "← tool_calls · 1200ms · 208tok"]
    assert state.messages == []
  end

  test "response events accumulate tokens", %{state: state} do
    state =
      state
      |> Projection.apply_event({:response, %{finish_reason: :tool_calls, ms: 10, tokens: 150}})
      |> Projection.apply_event({:response, %{finish_reason: :stop, ms: 10, tokens: 42}})

    assert state.tokens == 192
  end

  test "assistant text appends a message and logs a reply", %{state: state} do
    state = Projection.apply_event(state, {:assistant, %{text: "hi there", tool_calls: []}})
    assert state.messages == [%{role: :assistant, text: "hi there"}]
    assert state.log == ["✎ reply"]
  end

  test "text deltas stream into one message; the assistant event is authoritative", %{
    state: state
  } do
    state =
      state
      |> Projection.apply_event({:text_delta, "hel"})
      |> Projection.apply_event({:text_delta, "lo"})

    assert [%{role: :assistant, text: "hello"}] = state.messages

    # The full turn text replaces the accumulated deltas in place.
    state = Projection.apply_event(state, {:assistant, %{text: "hello!", tool_calls: []}})
    assert [%{role: :assistant, text: "hello!"}] = state.messages
    assert state.stream == nil

    # A later turn streams into a fresh message.
    state = Projection.apply_event(state, {:text_delta, "next"})
    assert [_, %{role: :assistant, text: "next"}] = state.messages
  end

  test "empty assistant text with tool calls logs the wanted tools", %{state: state} do
    event = {:assistant, %{text: "", tool_calls: [%{name: "lua_eval", args: "{}"}]}}
    state = Projection.apply_event(state, event)
    assert state.messages == []
    assert state.log == ["↻ wants tools: lua_eval"]
  end

  test "tool_start opens a tool entry; tool_result closes it in place", %{state: state} do
    state = Projection.apply_event(state, {:tool_start, %{name: "lua_eval"}})
    assert [%{role: :tool, name: "lua_eval", done: false, result: nil}] = state.messages

    state = Projection.apply_event(state, {:tool_result, %{name: "lua_eval", body: "42\nrest"}})

    assert [%{role: :tool, name: "lua_eval", done: true, result: "42\nrest", ok: true}] =
             state.messages

    assert state.log == ["⚙ lua_eval…", "✓ lua_eval: 42"]
  end

  test "lua events attach code and verdict to the open tool entry", %{state: state} do
    state =
      state
      |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
      |> Projection.apply_event({:lua_call, %{tool: "lua_eval", code: "return (\nrest"}})
      |> Projection.apply_event(
        {:lua_result, %{tool: "lua_eval", code: "return (", result: "ERROR: boom", ok: false}}
      )
      |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "ERROR: boom"}})

    assert [
             %{
               role: :tool,
               name: "lua_eval",
               code: "return (\nrest",
               result: "ERROR: boom",
               ok: false,
               done: true
             }
           ] = state.messages

    assert "λ lua_eval: return (" in state.log
    assert "✗ lua_eval: ERROR: boom" in state.log
  end

  test "a failing body without a lua verdict is inferred from the ERROR prefix", %{state: state} do
    state =
      state
      |> Projection.apply_event({:tool_start, %{name: "kv_get"}})
      |> Projection.apply_event({:tool_result, %{name: "kv_get", body: "ERROR: no namespace"}})

    assert [%{ok: false, done: true}] = state.messages
    assert "✗ kv_get: ERROR: no namespace" in state.log
  end

  test "finish ok marks idle and logs done; finish error records an error", %{state: state} do
    done = Projection.finish(%{state | status: :thinking}, {:ok, "done"})
    assert done.status == :idle
    assert "■ done" in done.log

    state = Projection.finish(state, {:error, :timeout})
    assert state.status == :idle
    assert [%{role: :error, text: "error: :timeout"}] = state.messages
    assert "✗ :timeout" in state.log
  end

  test "finish at the step limit says so in words", %{state: state} do
    state = Projection.finish(state, {:error, {:max_steps, 8}})

    assert [%{role: :error, text: "stopped: the step limit was reached after 8 steps" <> _}] =
             state.messages
  end

  test "compaction, cancellation and steering land in the log", %{state: state} do
    state =
      state
      |> Projection.apply_event({:compaction, %{reason: :threshold, before: 9000, after: 1200}})
      |> Projection.apply_event({:cancelled, %{step: 3}})
      |> Projection.apply_event({:steering, %{count: 2}})
      |> Projection.apply_event({:follow_up, %{count: 1}})

    assert "⇆ compaction (threshold): 9000 → 1200 tok" in state.log
    assert "✗ cancelled at step 3" in state.log
    assert "↷ steering (2)" in state.log
    assert "↪ follow-up (1)" in state.log
    assert state.messages == []
  end

  test "events without an explicit clause are ignored (state unchanged)", %{state: state} do
    for event <- [{:reasoning_delta, "x"}, {:unknown_event, %{}}] do
      assert Projection.apply_event(state, event) == state
    end
  end

  test "the log truncates long bodies but the tool entry keeps the full result", %{state: state} do
    body = String.duplicate("x", 200)

    state =
      state
      |> Projection.apply_event({:tool_start, %{name: "t"}})
      |> Projection.apply_event({:tool_result, %{name: "t", body: body}})

    assert [%{role: :tool, result: ^body}] = state.messages
    # "✓ t: " prefix + 80 sliced chars in the log line
    assert ("✓ t: " <> String.duplicate("x", 80)) in state.log
  end

  test "a full tool-using run folds into transcript, log and token count", %{state: state} do
    call = %{name: "lua_eval", args: ~s({"code":"return 1"})}

    state =
      [
        {:status, :thinking},
        {:request, %{step: 0}},
        {:text_delta, "Let me "},
        {:text_delta, "check."},
        {:response, %{finish_reason: :tool_calls, ms: 5, tokens: 100}},
        {:assistant, %{text: "Let me check.", tool_calls: [call]}},
        {:status, :running_tools},
        {:tool_start, %{name: "lua_eval"}},
        {:lua_call, %{tool: "lua_eval", code: "return 1"}},
        {:lua_result, %{tool: "lua_eval", code: "return 1", result: "1", ok: true}},
        {:tool_result, %{name: "lua_eval", body: "1"}},
        {:status, :thinking},
        {:request, %{step: 1}},
        {:text_delta, "It is 1."},
        {:response, %{finish_reason: :stop, ms: 7, tokens: 30}},
        {:assistant, %{text: "It is 1.", tool_calls: []}}
      ]
      |> Enum.reduce(Projection.user_prompt(state, "what is 1?"), &Projection.apply_event(&2, &1))
      |> Projection.finish({:ok, "It is 1."})

    assert state.messages == [
             %{role: :user, text: "what is 1?"},
             %{role: :assistant, text: "Let me check."},
             %{
               role: :tool,
               name: "lua_eval",
               code: "return 1",
               result: "1",
               ok: true,
               done: true
             },
             %{role: :assistant, text: "It is 1."}
           ]

    assert state.log == [
             "» you: what is 1?",
             "→ request · step 0",
             "← tool_calls · 5ms · 100tok",
             "↻ wants tools: lua_eval",
             "⚙ lua_eval…",
             "λ lua_eval: return 1",
             "✓ lua_eval: 1",
             "→ request · step 1",
             "← stop · 7ms · 30tok",
             "✎ reply",
             "■ done"
           ]

    assert state.tokens == 130
    assert state.status == :idle
    assert state.stream == nil
  end

  describe "streaming edge cases" do
    test "a turn with no final text keeps the streamed text and closes the stream", %{
      state: state
    } do
      state =
        state
        |> Projection.apply_event({:text_delta, "partial"})
        |> Projection.apply_event({:assistant, %{text: "", tool_calls: [%{name: "kv_get"}]}})

      assert state.messages == [%{role: :assistant, text: "partial"}]
      assert state.stream == nil

      # A nil text behaves the same way.
      state =
        state
        |> Projection.apply_event({:text_delta, "more"})
        |> Projection.apply_event({:assistant, %{text: nil, tool_calls: []}})

      assert state.messages == [
               %{role: :assistant, text: "partial"},
               %{role: :assistant, text: "more"}
             ]

      assert state.stream == nil
    end

    test "a turn with neither text nor tool calls adds nothing and logs nothing", %{
      state: state
    } do
      for text <- ["", nil] do
        assert Projection.apply_event(state, {:assistant, %{text: text, tool_calls: []}}) == state
      end
    end

    test "a run that fails mid-stream keeps the partial text and resets the stream", %{
      state: state
    } do
      state =
        state
        |> Projection.user_prompt("go")
        |> Projection.apply_event({:text_delta, "half a"})
        |> Projection.finish({:error, :cancelled})

      assert state.messages == [
               %{role: :user, text: "go"},
               %{role: :assistant, text: "half a"},
               %{role: :error, text: "error: :cancelled"}
             ]

      assert state.stream == nil
      assert state.status == :idle

      # The next run's deltas start a fresh message, not the old one.
      state = Projection.apply_event(state, {:text_delta, "new"})
      assert List.last(state.messages) == %{role: :assistant, text: "new"}
      assert Enum.at(state.messages, 1).text == "half a"
    end

    test "the assistant event names every wanted tool", %{state: state} do
      calls = [%{name: "lua_eval", args: "{}"}, %{name: "kv_get", args: "{}"}]
      state = Projection.apply_event(state, {:assistant, %{text: "", tool_calls: calls}})
      assert state.log == ["↻ wants tools: lua_eval, kv_get"]
    end
  end

  describe "tool and lua events" do
    test "a lua_call with no open entry opens one carrying the code", %{state: state} do
      state = Projection.apply_event(state, {:lua_call, %{tool: "lua_eval", code: "return 1"}})

      assert state.messages == [
               %{
                 role: :tool,
                 name: "lua_eval",
                 code: "return 1",
                 result: nil,
                 ok: nil,
                 done: false
               }
             ]

      assert state.log == ["λ lua_eval: return 1"]

      # The tool_result then closes that same entry rather than adding another.
      state = Projection.apply_event(state, {:tool_result, %{name: "lua_eval", body: "1"}})
      assert [%{code: "return 1", result: "1", ok: true, done: true}] = state.messages
    end

    test "a lua_result with no open entry is dropped", %{state: state} do
      closed =
        state
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "4"}})

      late = {:lua_result, %{tool: "lua_eval", code: "x", result: "late", ok: false}}
      assert Projection.apply_event(closed, late) == closed
      assert Projection.apply_event(state, late) == state
    end

    test "a tool_result with no open entry adds a closed entry", %{state: state} do
      state =
        state
        |> Projection.apply_event({:tool_result, %{name: "kv_get", body: "value"}})
        |> Projection.apply_event({:tool_result, %{name: "kv_put", body: "ERROR: read-only"}})

      assert state.messages == [
               %{role: :tool, name: "kv_get", code: nil, result: "value", ok: true, done: true},
               %{
                 role: :tool,
                 name: "kv_put",
                 code: nil,
                 result: "ERROR: read-only",
                 ok: false,
                 done: true
               }
             ]

      assert state.log == ["✓ kv_get: value", "✗ kv_put: ERROR: read-only"]
    end

    test "the lua verdict and result win over the tool body", %{state: state} do
      # Lua returned a string that merely looks like an error: still a success.
      ok =
        state
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event(
          {:lua_result, %{tool: "lua_eval", code: "c", result: "ERROR: text", ok: true}}
        )
        |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "ERROR: text"}})

      assert [%{ok: true, done: true}] = ok.messages
      assert "✓ lua_eval: ERROR: text" in ok.log

      # A failed run is a failure even when the body has no ERROR prefix, and
      # the entry keeps the Lua result rather than the dispatched body.
      failed =
        state
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event(
          {:lua_result, %{tool: "lua_eval", code: "c", result: "lua traceback", ok: false}}
        )
        |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "dispatched body"}})

      assert [%{ok: false, done: true, result: "lua traceback"}] = failed.messages
      assert "✗ lua_eval: dispatched body" in failed.log
    end

    test "events attach to the most recent open entry with the same name", %{state: state} do
      state =
        state
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "first"}})
        |> Projection.user_prompt("between")
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event({:tool_start, %{name: "kv_get"}})
        |> Projection.apply_event({:tool_start, %{name: "lua_eval"}})
        |> Projection.apply_event({:lua_call, %{tool: "lua_eval", code: "latest"}})
        |> Projection.apply_event({:tool_result, %{name: "lua_eval", body: "second"}})

      assert [
               %{name: "lua_eval", result: "first", done: true},
               %{role: :user, text: "between"},
               %{name: "lua_eval", code: nil, result: nil, done: false},
               %{name: "kv_get", done: false},
               %{name: "lua_eval", code: "latest", result: "second", done: true}
             ] = state.messages

      # The next result for that name closes the older open entry; kv_get is untouched.
      state = Projection.apply_event(state, {:tool_result, %{name: "lua_eval", body: "third"}})
      assert %{result: "third", done: true} = Enum.at(state.messages, 2)
      assert %{name: "kv_get", done: false} = Enum.at(state.messages, 3)
    end
  end

  test "an error event is logged without touching the transcript", %{state: state} do
    state =
      state
      |> Projection.user_prompt("hi")
      |> Projection.apply_event({:error, {:http, 529, "overloaded"}})

    assert state.messages == [%{role: :user, text: "hi"}]
    assert List.last(state.log) == ~s(✗ {:http, 529, "overloaded"})
    # The run is still in flight until finish/2 arrives.
    assert state.status == :thinking
  end

  test "prompt log lines show only the first line, cut at 80 characters", %{state: state} do
    long = String.duplicate("y", 100)

    state =
      state
      |> Projection.user_prompt("first line\nsecond line")
      |> Projection.steer_prompt(long <> "\nmore")

    # The transcript keeps the full text; only the log is abbreviated.
    assert [%{text: "first line\nsecond line"}, %{text: _}] = state.messages
    assert state.log == ["» you: first line", "↷ steer: " <> String.duplicate("y", 80)]
  end

  test "the log keeps only the most recent 200 lines", %{state: state} do
    state =
      Enum.reduce(1..250, state, fn step, state ->
        Projection.apply_event(state, {:request, %{step: step}})
      end)

    assert length(state.log) == 200
    assert hd(state.log) == "→ request · step 51"
    assert List.last(state.log) == "→ request · step 250"
  end
end
