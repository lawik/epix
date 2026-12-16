defmodule Epix.RunnerTest do
  @moduledoc """
  Driver behaviour beyond the loop suite's happy paths: which model errors count
  as a context overflow, containment of tools that crash or exit (also under
  parallel execution), token accounting from usage, verbose logging, the event
  sequence frontends rely on, and the default hooks. All effects are fakes.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Epix.Loop
  alias Epix.Loop.{Config, Turn}
  alias Epix.Runner
  alias Epix.Runner.Hooks
  alias ReqLLM.{Context, Message, ToolCall}

  defp tool_call(id, name, args \\ "{}") do
    %ToolCall{id: id, type: "function", function: %{name: name, arguments: args}}
  end

  defp assistant_msg, do: %Message{role: :assistant, content: []}

  defp done(text \\ "done", usage \\ nil),
    do: %Turn{message: assistant_msg(), text: text, finish_reason: :stop, usage: usage}

  defp calling(calls, usage \\ nil) do
    %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: calls},
      tool_calls: calls,
      finish_reason: :tool_calls,
      usage: usage
    }
  end

  defp init_state(opts \\ []) do
    Loop.init(Context.new([Context.user("hi")]), struct(%Config{}, opts))
  end

  # ~25 estimated tokens, so any real compaction measurably shrinks it.
  defp big_state(opts \\ []) do
    Loop.init(Context.new([Context.user(String.duplicate("x", 100))]), struct(%Config{}, opts))
  end

  # A model_fun replaying `replies` (`{:ok, turn}` | `{:error, reason}`) in order,
  # then answering "done". Also returns a function reading the message lists the
  # model was sent, one per call.
  defp scripted(replies) do
    {:ok, agent} = Agent.start_link(fn -> {replies, []} end)

    model = fn context, _config, _rctx ->
      Agent.get_and_update(agent, fn
        {[reply | rest], seen} -> {reply, {rest, [context.messages | seen]}}
        {[], seen} -> {{:ok, done()}, {[], [context.messages | seen]}}
      end)
    end

    {model, fn -> agent |> Agent.get(&elem(&1, 1)) |> Enum.reverse() end}
  end

  defp collector do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    emit = fn event -> Agent.update(agent, &[event | &1]) end
    {emit, fn -> Agent.get(agent, &Enum.reverse/1) end}
  end

  # A compaction hook that always shrinks the context and records each call.
  defp recording_compaction do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    hook = fn _messages ->
      Agent.update(agent, &(&1 + 1))
      {:ok, [Context.user("summary")]}
    end

    {hook, fn -> Agent.get(agent, & &1) end}
  end

  defp tool_messages(final), do: Enum.filter(final.context.messages, &(&1.role == :tool))

  defp tool_bodies(final), do: Enum.map(tool_messages(final), &text/1)

  defp tool_ids(final), do: Enum.map(tool_messages(final), & &1.tool_call_id)

  defp text(%{content: content}) do
    Enum.map_join(content, "", fn
      %{text: text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  describe "context-overflow detection" do
    # Real-world overflow wording from providers, plus the bare error code.
    @overflow_texts [
      "This model's maximum context length is 128000 tokens. However, your messages " <>
        "resulted in 130512 tokens. Please reduce the length of the messages.",
      "prompt is too long: 210000 tokens > 200000 maximum",
      "The input token count (1048577) exceeds the maximum number of tokens allowed (1048576).",
      "context_length_exceeded",
      "Request contains TOO MANY TOKENS for this model"
    ]

    for {text, idx} <- Enum.with_index(@overflow_texts) do
      test "string reason ##{idx} compacts and retries: #{String.slice(text, 0, 40)}" do
        {model, sent} = scripted([{:error, unquote(text)}, {:ok, done("recovered")}])
        {compaction, compactions} = recording_compaction()
        {emit, events} = collector()

        {result, final} =
          Runner.run(big_state(), model, fn _c, _r -> "" end, compaction: compaction, emit: emit)

        assert result == {:ok, "recovered"}
        assert compactions.() == 1
        # The retry is sent the compacted context, which is also what persists.
        assert [_original, [retry_message]] = sent.()
        assert text(retry_message) == "summary"
        assert Enum.map(final.context.messages, & &1.role) == [:user, :assistant]

        assert [{:compaction, %{reason: :overflow, before: 25, after: 1}}] =
                 for({:compaction, _} = e <- events.(), do: e)
      end
    end

    test "non-string reasons are classified by their inspected form" do
      reasons = [
        ReqLLM.Error.API.Response.exception(
          status: 400,
          reason: "prompt is too long: 201234 tokens > 200000 maximum"
        ),
        {:http_error, 400, %{"error" => %{"code" => "context_length_exceeded"}}},
        %{status: 400, message: "Input exceeds the context window"}
      ]

      for reason <- reasons do
        {model, sent} = scripted([{:error, reason}, {:ok, done("recovered")}])
        {compaction, compactions} = recording_compaction()

        {result, _final} =
          Runner.run(big_state(), model, fn _c, _r -> "" end, compaction: compaction)

        assert result == {:ok, "recovered"}, "not classified as overflow: #{inspect(reason)}"
        assert compactions.() == 1
        assert length(sent.()) == 2
      end
    end

    # A subject word alone, or a limit word alone, must not trigger a (lossy)
    # compaction: these errors surface after a single model call.
    @unrelated [
      :timeout,
      {:closed, :econnreset},
      "connection refused",
      "invalid context id",
      "429 Too Many Requests",
      "Maximum retries reached",
      "malformed prompt template",
      %{status: 500, body: "internal server error"},
      # Rate limits mention tokens and "exceed" but compacting would only lose history.
      "This request would exceed the rate limit for your organization of 30,000 " <>
        "input tokens per minute.",
      "rate_limit_error: Number of request tokens has exceeded your per-minute rate limit"
    ]

    # With retries off: some of these are transient and retried by default (see
    # "transient provider errors"), none is an overflow.
    test "unrelated errors surface without compaction" do
      for reason <- @unrelated do
        {model, sent} = scripted([{:error, reason}, {:ok, done("should not be reached")}])
        {compaction, compactions} = recording_compaction()

        {result, final} =
          Runner.run(big_state(max_retries: 0), model, fn _c, _r -> "" end,
            compaction: compaction
          )

        assert result == {:error, reason}
        assert compactions.() == 0, "misclassified as overflow: #{inspect(reason)}"
        assert length(sent.()) == 1
        assert final.error == reason
      end
    end

    test "the compact-and-retry happens at most once per model call" do
      overflow = {:error, :context_overflow}
      {model, sent} = scripted([overflow, overflow, {:ok, done("unreachable")}])
      {compaction, compactions} = recording_compaction()

      {result, _final} =
        Runner.run(big_state(), model, fn _c, _r -> "" end, compaction: compaction)

      assert result == {:error, :context_overflow}
      assert compactions.() == 1
      assert length(sent.()) == 2
    end

    test "a failing compaction hook keeps the context and surfaces the original error" do
      {model, sent} = scripted([{:error, :context_overflow}])
      compaction = fn _messages -> {:error, :summarizer_down} end

      {result, final} =
        Runner.run(big_state(), model, fn _c, _r -> "" end, compaction: compaction)

      assert result == {:error, :context_overflow}
      assert length(sent.()) == 1
      assert [%{role: :user} = original] = final.context.messages
      assert text(original) == String.duplicate("x", 100)
    end
  end

  describe "the compaction trigger" do
    test "uses the provider's token count, which an estimate can undercount" do
      {compaction, compactions} = recording_compaction()

      # The context is tiny by estimate, but the provider says 9_000 tokens.
      heavy = %{done("first") | usage: %{input_tokens: 8_990, output_tokens: 10}}
      {model, _sent} = scripted([{:ok, heavy}, {:ok, done("second")}])

      state = init_state(context_window: 10_000, max_tokens: 1_000, compaction_threshold: 0.9)
      follow_up = fn -> ["more"] end

      {result, _final} =
        Runner.run(state, model, fn _c, _r -> "" end,
          compaction: compaction,
          follow_up: follow_up
        )

      assert {:ok, _} = result
      assert compactions.() >= 1
    end
  end

  describe "finish_turn" do
    defp counting_model(replies) do
      {:ok, agent} = Agent.start_link(fn -> {replies, 0} end)

      model = fn _c, _cfg, _r ->
        Agent.get_and_update(agent, fn
          {[reply | rest], n} -> {reply, {rest, n + 1}}
          {[], n} -> {{:ok, done("later")}, {[], n + 1}}
        end)
      end

      {model, fn -> Agent.get(agent, &elem(&1, 1)) end}
    end

    defp tool_turn(text) do
      call = tool_call("c1", "t")
      %{calling([call]) | text: text}
    end

    test ":end after a tool round ends the run with that turn's text" do
      {model, calls} = counting_model([{:ok, tool_turn("checked it")}])
      finish = fn _state -> :end end

      {result, final} =
        Runner.run(init_state(), model, fn _c, _r -> "ok" end, finish_turn: finish)

      assert result == {:ok, "checked it"}
      assert final.stop_reason == :finish_turn
      assert calls.() == 1
    end

    test "{:end, text} sets the result, and steering and follow-ups wait" do
      {model, calls} = counting_model([{:ok, done("answer")}])
      follow_up = fn -> flunk("follow-ups wait for the next run") end
      steering = fn -> [] end

      {result, _final} =
        Runner.run(init_state(), model, fn _c, _r -> "" end,
          finish_turn: fn _state -> {:end, "verdict"} end,
          follow_up: follow_up,
          steering: steering
        )

      assert result == {:ok, "verdict"}
      assert calls.() == 1
    end

    test "{:inject, messages} after an answer sends the model back, bounded by max_follow_ups" do
      {model, calls} = counting_model([])
      always = fn _state -> {:inject, ["not good enough"]} end

      {result, final} =
        Runner.run(init_state(max_follow_ups: 2), model, fn _c, _r -> "" end, finish_turn: always)

      assert result == {:ok, "later"}
      assert calls.() == 3
      assert final.follow_ups == 2
    end

    test "is not asked about turns the loop ends itself" do
      {model, _calls} = counting_model([{:ok, tool_turn(nil)}])
      finish = fn _state -> flunk("max_steps ends this run") end

      {result, final} =
        Runner.run(init_state(max_steps: 0), model, fn _c, _r -> "" end, finish_turn: finish)

      assert {:ok, nil} = result
      assert final.stop_reason == :max_steps
    end
  end

  describe "tool events" do
    test "carry the call id, and on result the duration and whether it ran" do
      {model, _sent} = scripted([{:ok, calling([tool_call("c9", "t")])}])
      {emit, events} = collector()

      Runner.run(init_state(), model, fn _c, _r -> "body" end, emit: emit)

      assert {:tool_start, %{name: "t", id: "c9"}} in events.()

      assert [{:tool_result, %{name: "t", id: "c9", body: "body", ran: true, ms: ms}}] =
               for({:tool_result, _} = e <- events.(), do: e)

      assert is_integer(ms)
    end
  end

  describe "transient provider errors" do
    defp fast(opts \\ []),
      do: init_state(Keyword.merge([retry_base_delay: 1, retry_max_delay: 1_000], opts))

    test "are retried with backoff, and the run recovers" do
      overloaded = ReqLLM.Error.API.Request.exception(status: 529, reason: "Overloaded")
      {model, sent} = scripted([{:error, overloaded}, {:error, :timeout}, {:ok, done("ok")}])
      {emit, events} = collector()

      {result, final} = Runner.run(fast(), model, fn _c, _r -> "" end, emit: emit)

      assert result == {:ok, "ok"}
      assert length(sent.()) == 3
      # Failed attempts leave nothing behind.
      assert Enum.map(final.context.messages, & &1.role) == [:user, :assistant]

      assert [
               {:retry,
                %{attempt: 1, max: 3, delay_ms: 1, error: "API request failed (529)" <> _}},
               {:retry, %{attempt: 2, max: 3, delay_ms: 2}}
             ] = for({:retry, _} = e <- events.(), do: e)
    end

    test "stop after max_retries and surface the last error" do
      {model, sent} = scripted(List.duplicate({:error, "503 Service Unavailable"}, 5))

      {result, _final} = Runner.run(fast(max_retries: 2), model, fn _c, _r -> "" end)

      assert result == {:error, "503 Service Unavailable"}
      assert length(sent.()) == 3
    end

    test "a fatal error is not retried" do
      for reason <- [
            ReqLLM.Error.API.Request.exception(status: 401, reason: "invalid api key"),
            ReqLLM.Error.API.Request.exception(
              status: 429,
              reason: "You exceeded your current quota",
              response_body: %{"error" => %{"code" => "insufficient_quota"}}
            )
          ] do
        {model, sent} = scripted([{:error, reason}, {:ok, done("unreachable")}])
        {result, _final} = Runner.run(fast(), model, fn _c, _r -> "" end)

        assert result == {:error, reason}
        assert length(sent.()) == 1
      end
    end

    test "a turn the provider ended with finish_reason error is retried, not kept" do
      failed = %Turn{message: assistant_msg(), text: "partial", finish_reason: :error}
      {model, sent} = scripted([{:ok, failed}, {:ok, done("whole")}])

      {result, final} = Runner.run(fast(), model, fn _c, _r -> "" end)

      assert result == {:ok, "whole"}
      assert length(sent.()) == 2
      assert length(final.context.messages) == 2
    end

    test "the provider's Retry-After sets the wait; one past retry_max_delay is not waited for" do
      soon =
        ReqLLM.Error.API.Request.exception(status: 429, headers: %{"retry-after-ms" => ["5"]})

      later = ReqLLM.Error.API.Request.exception(status: 429, headers: [{"Retry-After", "120"}])
      {model, sent} = scripted([{:error, soon}, {:error, later}, {:ok, done("unreachable")}])
      {emit, events} = collector()

      {result, _final} = Runner.run(fast(), model, fn _c, _r -> "" end, emit: emit)

      assert result == {:error, later}
      assert length(sent.()) == 2
      assert [{:retry, %{delay_ms: 5}}] = for({:retry, _} = e <- events.(), do: e)
    end

    test "a cancel during the wait ends the run as cancelled" do
      abort = Epix.Abort.new()
      {model, sent} = scripted([{:error, :timeout}, {:ok, done("unreachable")}])

      emit = fn
        {:retry, _} -> Epix.Abort.cancel(abort)
        _ -> :ok
      end

      state = init_state(retry_base_delay: 30_000, retry_max_delay: 60_000)
      tool = fn _c, _r -> "" end
      run = fn -> Runner.run(state, model, tool, abort: abort, emit: emit) end

      {elapsed, {result, _final}} = :timer.tc(run, :millisecond)

      assert result == {:error, :cancelled}
      assert length(sent.()) == 1
      assert elapsed < 5_000
    end
  end

  describe "tool containment" do
    defp mixed_calls,
      do: [tool_call("a", "ok"), tool_call("b", "exits"), tool_call("c", "throws")]

    defp mixed_tool(call, _rctx) do
      case call.function.name do
        "ok" -> "fine"
        "exits" -> exit(:boom)
        "throws" -> throw(:oops)
      end
    end

    for mode <- [:parallel, :sequential] do
      test "#{mode}: exiting and throwing tools become results, siblings are unaffected" do
        {model, sent} = scripted([{:ok, calling(mixed_calls())}])

        {result, final} =
          Runner.run(init_state(tool_execution: unquote(mode)), model, &mixed_tool/2)

        assert result == {:ok, "done"}

        assert tool_bodies(final) == [
                 "fine",
                 "Tool crashed: {:exit, :boom}",
                 "Tool crashed: {:throw, :oops}"
               ]

        assert tool_ids(final) == ["a", "b", "c"]
        # The model is called again with all three results.
        assert length(sent.()) == 2
      end
    end

    test "parallel: a tool process killed outright is reported in its own slot" do
      # An untrappable kill bypasses execute_tool's rescue/catch; the stream only
      # reports it (instead of propagating) because the caller traps exits.
      Process.flag(:trap_exit, true)
      calls = [tool_call("a", "ok"), tool_call("b", "dies"), tool_call("c", "ok")]

      tool = fn call, _rctx ->
        if call.function.name == "dies", do: Process.exit(self(), :kill)
        "fine #{call.id}"
      end

      {model, _sent} = scripted([{:ok, calling(calls)}])

      {result, final} = Runner.run(init_state(tool_execution: :parallel), model, tool)

      assert result == {:ok, "done"}
      assert tool_bodies(final) == ["fine a", "Tool crashed: :killed", "fine c"]
      assert tool_ids(final) == ["a", "b", "c"]
    end

    test "a raising before_tool_call fails closed: the tool does not run" do
      test_pid = self()

      tool = fn _call, _rctx ->
        send(test_pid, :tool_ran)
        "ran"
      end

      before = fn _call -> raise "policy store unavailable" end
      {model, _sent} = scripted([{:ok, calling([tool_call("a", "danger")])}])

      {result, final} = Runner.run(init_state(), model, tool, before_tool_call: before)

      assert result == {:ok, "done"}
      assert tool_bodies(final) == ["Tool crashed: policy store unavailable"]
      refute_received :tool_ran
    end

    test "a crashing after_tool_call is contained as the tool's result" do
      after_hook = fn _call, _body -> exit(:post_processing_failed) end
      {model, _sent} = scripted([{:ok, calling([tool_call("a", "t")])}])

      {result, final} =
        Runner.run(init_state(), model, fn _c, _r -> "raw" end, after_tool_call: after_hook)

      assert result == {:ok, "done"}
      assert tool_bodies(final) == ["Tool crashed: {:exit, :post_processing_failed}"]
    end

    test "parallel: a cancel lands between tools when concurrency is capped at one" do
      calls = [tool_call("a", "cancels"), tool_call("b", "t"), tool_call("c", "t")]
      {model, sent} = scripted([{:ok, calling(calls)}])

      tool = fn call, rctx ->
        if call.function.name == "cancels", do: Epix.Abort.cancel(rctx.abort)
        "ran #{call.id}"
      end

      {result, final} =
        Runner.run(init_state(tool_execution: :parallel, max_tool_concurrency: 1), model, tool)

      assert result == {:error, :cancelled}
      assert tool_bodies(final) == ["ran a", "Tool not run: cancelled", "Tool not run: cancelled"]
      # Every call still gets a result paired with its id, and no further model call.
      assert tool_ids(final) == ["a", "b", "c"]
      assert length(sent.()) == 1
    end
  end

  describe "tool results" do
    test "a tool returning a non-string is turned into text, not a crash" do
      {model, sent} = scripted([{:ok, calling([tool_call("c1", "t")])}])

      {result, final} =
        Runner.run(init_state(), model, fn _c, _r -> {:ok, "x"} end, verbose: false)

      assert {:ok, "done"} = result
      assert [%{content: [%{text: ~s({:ok, "x"})}]}] = tool_messages(final)
      assert length(sent.()) == 2
    end
  end

  describe "steering at the end of a run" do
    test "a steer accepted during the final model call is not dropped" do
      {:ok, queue} = Agent.start_link(fn -> [] end)

      # The steer lands while the model produces what would be the final answer.
      model = fn context, _config, _rctx ->
        users = for %{role: :user, content: [%{text: t}]} <- context.messages, do: t

        if users == ["hi"] do
          Agent.update(queue, &(&1 ++ ["one more thing"]))
          {:ok, done("first answer")}
        else
          {:ok, done("answer to: " <> List.last(users))}
        end
      end

      steering = fn -> Agent.get_and_update(queue, &{&1, []}) end
      {emit, events} = collector()

      {result, _final} =
        Runner.run(init_state(), model, fn _c, _r -> "" end, steering: steering, emit: emit)

      assert result == {:ok, "answer to: one more thing"}
      assert {:steering, %{count: 1}} in events.()
    end
  end

  describe "token accounting" do
    test "each :response event reports its turn's total_tokens" do
      {model, _sent} =
        scripted([
          {:ok,
           calling([tool_call("a", "t")], %{input_tokens: 10, output_tokens: 5, total_tokens: 15})},
          {:ok, done("ok", %{input_tokens: 30, output_tokens: 2, total_tokens: 32})}
        ])

      {emit, events} = collector()
      Runner.run(init_state(), model, fn _c, _r -> "x" end, emit: emit)

      assert [15, 32] == for({:response, %{tokens: tokens}} <- events.(), do: tokens)
    end

    test "usage without total_tokens, or no usage at all, counts as zero" do
      {model, _sent} =
        scripted([
          {:ok, calling([tool_call("a", "t")], %{input_tokens: 7, output_tokens: 3})},
          {:ok, done("ok", nil)}
        ])

      {emit, events} = collector()
      Runner.run(init_state(), model, fn _c, _r -> "x" end, emit: emit)

      assert [0, 0] == for({:response, %{tokens: tokens}} <- events.(), do: tokens)
    end
  end

  describe "verbose logging" do
    test "logs each tool call with its arguments, then its result" do
      call = tool_call("a", "lua_eval", ~s({"code":"return 1"}))
      {model, _sent} = scripted([{:ok, calling([call])}])

      log =
        capture_log(fn ->
          Runner.run(init_state(), model, fn _c, _r -> "1" end, verbose: true)
        end)

      assert log =~ ~r/\[info\] tool lua_eval \{"code":"return 1"\}/
      assert log =~ ~r/\[info\]   -> 1\n/
    end

    test "long results are truncated in the log, but not for the model" do
      body = String.duplicate("é", 250)
      {model, _sent} = scripted([{:ok, calling([tool_call("a", "big")])}])

      {{_result, final}, log} =
        with_log(fn -> Runner.run(init_state(), model, fn _c, _r -> body end, verbose: true) end)

      assert log =~ "  -> " <> String.duplicate("é", 200) <> "...\n"
      refute log =~ String.duplicate("é", 201)
      assert tool_bodies(final) == [body]
    end

    test "nothing is logged when verbose is off (the default)" do
      {model, _sent} = scripted([{:ok, calling([tool_call("a", "quiet_runner_probe")])}])

      log = capture_log(fn -> Runner.run(init_state(), model, fn _c, _r -> "x" end) end)

      refute log =~ "quiet_runner_probe"
    end
  end

  describe "events" do
    test "a tool round-trip emits the full sequence, in order" do
      call = tool_call("a", "lua_eval", ~s({"code":"return 1"}))
      {model, _sent} = scripted([{:ok, calling([call])}, {:ok, done("one")}])
      {emit, events} = collector()

      Runner.run(init_state(), model, fn _c, _r -> "1" end, emit: emit)

      assert [
               {:status, :thinking},
               {:request, %{step: 0}},
               {:response, %{finish_reason: :tool_calls, ms: ms, tokens: 0}},
               {:assistant,
                %{text: nil, tool_calls: [%{name: "lua_eval", args: ~s({"code":"return 1"})}]}},
               {:status, :running_tools},
               {:tool_start, %{name: "lua_eval"}},
               {:tool_result, %{name: "lua_eval", body: "1"}},
               {:status, :thinking},
               {:request, %{step: 1}},
               {:response, %{finish_reason: :stop}},
               {:assistant, %{text: "one", tool_calls: []}}
             ] = events.()

      assert is_integer(ms) and ms >= 0
    end

    test "a model error is emitted before the run halts with it" do
      {model, _sent} = scripted([{:error, :upstream_down}])
      {emit, events} = collector()

      assert {{:error, :upstream_down}, _final} =
               Runner.run(init_state(), model, fn _c, _r -> "" end, emit: emit)

      assert List.last(events.()) == {:error, :upstream_down}
    end
  end

  describe "default hooks" do
    test "from_opts keeps only hook keys and defaults the rest to pass-throughs" do
      steering = fn -> ["steer"] end
      hooks = Hooks.from_opts(steering: steering, verbose: true, emit: fn _ -> :ok end)
      call = tool_call("a", "t")
      messages = [Context.user("m")]
      state = init_state()

      assert hooks.steering == steering
      assert hooks.follow_up.() == []
      assert hooks.compaction.(messages) == {:ok, messages}
      assert hooks.transform_context.(messages) == messages
      assert hooks.before_tool_call.(call) == :ok
      assert hooks.after_tool_call.(call, "body") == "body"
      assert hooks.prepare_next_turn.(state) == state
    end

    test "without a compaction hook, an over-threshold context is sent unchanged" do
      {model, sent} = scripted([{:ok, done("ok")}])
      {emit, events} = collector()
      # ~25 tokens against a limit of 10 * 0.5 = 5: over the threshold.
      state = big_state(context_window: 10, compaction_threshold: 0.5)

      {result, _final} = Runner.run(state, model, fn _c, _r -> "" end, emit: emit)

      assert result == {:ok, "ok"}
      assert [[only]] = sent.()
      assert text(only) == String.duplicate("x", 100)
      refute Enum.any?(events.(), &match?({:compaction, _}, &1))
    end

    test "without a compaction hook, an overflow surfaces after one model call" do
      {model, sent} = scripted([{:error, "prompt is too long: 9000 tokens > 8192 maximum"}])

      {result, _final} = Runner.run(big_state(), model, fn _c, _r -> "" end)

      assert result == {:error, "prompt is too long: 9000 tokens > 8192 maximum"}
      assert length(sent.()) == 1
    end
  end
end
