defmodule Epix.Runner do
  @moduledoc """
  The imperative driver for the pure loop.

  Threads `Epix.Loop.State` through the pure transitions while performing the two
  effects the loop needs, supplied as functions so the driver has no hard
  dependency on a provider or a process:

    * `model_fun` - `(context, config, Epix.Runner.Ctx.t()) -> {:ok, Turn} | {:error, reason}`
    * `tool_fun` - `(ReqLLM.ToolCall, Epix.Runner.Ctx.t()) -> body_text`

  The effects receive an `Epix.Runner.Ctx` (just the event sink `emit` and the
  cancellation token `abort`) — a deliberately small contract. The driver's
  extension points live in `Epix.Runner.Hooks` (steering, follow-up, compaction,
  per-turn hooks) and are consumed by the driver itself, never passed to the
  effects. Injecting the effects is what makes the whole loop testable offline:
  pass a fake `model_fun` that returns scripted turns (Pi's faux-provider trick)
  and a fake `tool_fun`.

  Tool calls run in parallel by default (see `Config.tool_execution`), preserving
  assistant source order; the Session opts into sequential because its Lua tools
  share the sandbox registry.
  """

  alias Epix.{Abort, Event, Loop, ProviderError, Telemetry}
  alias Epix.Runner.{Ctx, Hooks, Run}

  require Logger

  @type model_fun :: (ReqLLM.Context.t(), Loop.Config.t(), Ctx.t() ->
                        {:ok, Loop.Turn.t()} | {:error, term()})
  @type tool_fun :: (ReqLLM.ToolCall.t(), Ctx.t() -> String.t())

  # Compact-and-retry attempts when a model call reports a context overflow.
  @overflow_retries 1

  @doc """
  Runs the loop to termination. Returns `{result, final_state}`.

  Options: `:emit` (`Epix.Event.emit`, default no-op), `:abort` (`Epix.Abort.t`,
  default a fresh token), `:verbose` (log, default false), `:telemetry_metadata`
  (a map merged into every `Epix.Telemetry` event of the run),
  `:checkpoint_base` (the messages the `:checkpoint` hook already has, default
  none), and any `Epix.Runner.Hooks` field (`:steering`, `:follow_up`,
  `:compaction`, `:transform_context`, `:before_tool_call`, `:after_tool_call`,
  `:prepare_next_turn`, `:finish_turn`, `:checkpoint`).
  """
  @spec run(Loop.State.t(), model_fun(), tool_fun(), keyword()) ::
          {Loop.result(), Loop.State.t()}
  def run(%Loop.State{} = state, model_fun, tool_fun, opts \\ []) do
    run = %Run{
      model_fun: model_fun,
      tool_fun: tool_fun,
      ctx: %Ctx{
        emit: Keyword.get(opts, :emit, Event.noop()),
        abort: Keyword.get(opts, :abort) || Abort.new()
      },
      hooks: Hooks.from_opts(opts),
      verbose: Keyword.get(opts, :verbose, false),
      meta: Keyword.get(opts, :telemetry_metadata) || %{},
      ref: make_ref()
    }

    Process.put({__MODULE__, run.ref}, Keyword.get(opts, :checkpoint_base, []))

    Telemetry.span([:epix, :run], Map.put(run.meta, :step, state.step), fn ->
      {result, final} = drive(state, run)
      # A cancel answers calls it kept from running after the last step.
      checkpoint(final, run)
      Process.delete({__MODULE__, run.ref})
      stop = %{outcome: elem(result, 0), stop_reason: final.stop_reason, steps: final.step}
      {{result, final}, %{}, stop}
    end)
  end

  # Tells the checkpoint hook how the conversation changed since it was last
  # told: messages appended, or (when what it had is no longer a prefix, as after
  # a compaction) a replacement.
  defp checkpoint(state, %Run{hooks: hooks, ref: ref}) do
    if hooks.checkpoint != (&Hooks.no_checkpoint/1) do
      known = Process.get({__MODULE__, ref}, [])
      messages = state.context.messages

      cond do
        messages == known ->
          :ok

        prefix?(known, messages) ->
          hooks.checkpoint.({:append, Enum.drop(messages, length(known))})

        true ->
          hooks.checkpoint.({:replace, messages})
      end

      Process.put({__MODULE__, ref}, messages)
    end

    :ok
  end

  defp prefix?(known, messages) do
    count = length(known)
    length(messages) >= count and Enum.take(messages, count) == known
  end

  defp drive(state, %Run{ctx: ctx} = run) do
    checkpoint(state, run)

    # A set cancellation token wins, even on a run-completing turn (the cancel
    # may land while the final model call is in flight).
    if Abort.cancelled?(ctx.abort) do
      halt_cancelled(state, ctx.emit)
    else
      step(Loop.next(state), run)
    end
  end

  # A run finish_turn ended leaves steering and follow-ups for later.
  defp step({:halt, result, %{stop_reason: :finish_turn} = state}, %Run{}), do: {result, state}

  # A normally-completed run is resumed by steering that arrived during its final
  # model call (accepted, so it must not be dropped), then by follow-up messages,
  # bounded by max_follow_ups so a misbehaving follow-up source cannot loop forever.
  defp step({:halt, {:ok, _} = result, state}, %Run{} = run) do
    case run.hooks.steering.() do
      [] ->
        follow_up_or_halt(result, state, run)

      steered ->
        run.ctx.emit.({:steering, %{count: length(steered)}})
        drive(Loop.inject_user(state, steered), run)
    end
  end

  defp step({:halt, result, state}, %Run{}), do: {result, state}

  defp step({:call_model, state}, %Run{ctx: ctx} = run) do
    state = state |> pull_steering(run) |> maybe_compact(run)
    # Steering and compaction are written down before the (long) model call.
    checkpoint(state, run)
    ctx.emit.({:status, :thinking})
    ctx.emit.({:request, %{step: state.step}})
    started = System.monotonic_time(:millisecond)

    case call_model(state, run, @overflow_retries) do
      {:ok, turn, state} ->
        elapsed = System.monotonic_time(:millisecond) - started

        ctx.emit.(
          {:response, %{finish_reason: turn.finish_reason, ms: elapsed, tokens: tokens(turn)}}
        )

        ctx.emit.({:assistant, summarize(turn)})
        state |> Loop.apply_turn(turn) |> finish_turn(run) |> drive(run)

      {:cancelled, state} ->
        halt_cancelled(state, ctx.emit)

      {:error, reason, state} ->
        ctx.emit.({:error, reason})
        drive(Loop.apply_error(state, reason), run)
    end
  end

  defp step({:run_tools, calls, state}, %Run{} = run) do
    ids = Enum.map(calls, & &1.id)
    run.hooks.checkpoint.({:intent, ids})
    run.ctx.emit.({:status, :running_tools})
    results = run_tools(calls, run, state)

    state =
      state
      |> Loop.apply_tool_results(results)
      |> finish_turn(run)
      # prepare_next_turn can swap the model/context between turns.
      |> prepare_next_turn(run)

    drive(state, run)
  end

  defp prepare_next_turn(%Loop.State{phase: :done} = state, _run), do: state
  defp prepare_next_turn(state, run), do: run.hooks.prepare_next_turn.(state)

  # The finish_turn hook decides after a turn that completed: an answer (the run
  # would end), or tool calls with their results in (it would go on). Turns the
  # loop itself ends (max_steps, a terminal tool) are not offered.
  defp finish_turn(%Loop.State{phase: :done, stop_reason: reason} = state, _run)
       when reason in [:max_steps, :terminal_tool],
       do: state

  defp finish_turn(%Loop.State{phase: phase} = state, %Run{} = run)
       when phase in [:done, :model] do
    case run.hooks.finish_turn.(state) do
      :end ->
        %{state | phase: :done, stop_reason: :finish_turn}

      {:end, text} ->
        %{state | phase: :done, stop_reason: :finish_turn, result: text}

      {:inject, [_ | _] = contents} when phase == :model ->
        Loop.inject_user(state, contents)

      {:inject, [_ | _] = contents} when state.follow_ups < state.config.max_follow_ups ->
        Loop.inject_user(%{state | follow_ups: state.follow_ups + 1}, contents)

      _continue ->
        state
    end
  end

  defp finish_turn(state, _run), do: state

  defp run_tools(calls, %Run{} = run, %{config: %{tool_execution: :sequential}} = state) do
    Enum.map(calls, &run_one(&1, run, state.step))
  end

  # Parallel by default (like Pi); results stay in assistant source order via
  # `ordered: true`. The Session opts into :sequential for its shared Lua sandbox.
  defp run_tools(calls, %Run{} = run, %{config: config} = state) do
    calls
    |> Task.async_stream(&run_one(&1, run, state.step),
      ordered: true,
      max_concurrency: config.max_tool_concurrency,
      timeout: :infinity
    )
    |> Enum.zip(calls)
    |> Enum.map(fn
      {{:ok, result}, _call} ->
        result

      {{:exit, reason}, call} ->
        %{id: call.id, body: "Tool crashed: #{inspect(reason)}", ran: false}
    end)
  end

  defp halt_cancelled(state, emit) do
    emit.({:cancelled, %{step: state.step}})
    cancelled = Loop.cancel(state)
    {Loop.result(cancelled), cancelled}
  end

  defp follow_up_or_halt(result, state, %Run{} = run) do
    case run.hooks.follow_up.() do
      contents when contents != [] and state.follow_ups < state.config.max_follow_ups ->
        run.ctx.emit.({:follow_up, %{count: length(contents)}})
        state = %{state | follow_ups: state.follow_ups + 1}
        drive(Loop.inject_user(state, contents), run)

      _none_or_capped ->
        {result, state}
    end
  end

  defp pull_steering(state, %Run{ctx: ctx, hooks: hooks}) do
    case hooks.steering.() do
      [] ->
        state

      contents ->
        ctx.emit.({:steering, %{count: length(contents)}})
        Loop.inject_user(state, contents)
    end
  end

  # Proactive compaction: shrink the context before a model call when its size
  # (the provider's last count where there is one) crosses the configured share
  # of what the window leaves after the reply (`Config.compaction_limit/1`).
  defp maybe_compact(state, %Run{} = run) do
    if Loop.context_tokens(state) > Loop.Config.compaction_limit(state.config) do
      compact(state, run, :threshold)
    else
      state
    end
  end

  defp compact(state, %Run{ctx: ctx, hooks: hooks} = run, reason) do
    before = Loop.estimate_tokens(state.context.messages)
    meta = Map.merge(run.meta, %{step: state.step, reason: reason})

    with {:ok, messages} <- hooks.compaction.(state.context.messages),
         after_tokens = Loop.estimate_tokens(messages),
         {true, _} <- {after_tokens < before, after_tokens} do
      ctx.emit.({:compaction, %{reason: reason, before: before, after: after_tokens}})
      compaction_event(before, after_tokens, Map.put(meta, :outcome, :ok))
      Loop.replace_context(state, messages)
    else
      # Compaction failed or did not shrink the context: keep the original so a
      # genuine overflow surfaces instead of looping or growing.
      {false, after_tokens} ->
        compaction_event(before, after_tokens, Map.put(meta, :outcome, :no_gain))
        state

      _error ->
        compaction_event(before, before, Map.put(meta, :outcome, :error))
        state
    end
  end

  defp compaction_event(before, after_tokens, meta),
    do: Telemetry.event([:epix, :compaction], %{before: before, after: after_tokens}, meta)

  # Call the model, recovering from what a failed call allows (see
  # `Epix.ProviderError`): a context overflow by compacting and retrying once, a
  # transient failure by waiting and retrying up to `max_retries` times. A failed
  # attempt leaves nothing in the context. `transform_context` rewrites the
  # messages sent to the model non-destructively; the persisted state.context is
  # unchanged (apply_turn appends to the original).
  defp call_model(state, %Run{} = run, overflow_retries, attempt \\ 0) do
    messages = run.hooks.transform_context.(state.context.messages)
    send_context = %{state.context | messages: messages}

    case request(send_context, state, run, attempt) do
      {:ok, turn} ->
        {:ok, turn, state}

      {:error, :cancelled} ->
        {:cancelled, state}

      {:error, reason} ->
        recover(state, run, reason, overflow_retries, attempt)
    end
  end

  # One model request, as a [:epix, :model] telemetry span.
  defp request(send_context, state, %Run{} = run, attempt) do
    meta = Map.merge(run.meta, %{step: state.step, attempt: attempt + 1})

    Telemetry.span([:epix, :model], meta, fn ->
      result = model_result(run.model_fun.(send_context, state.config, run.ctx))
      {result, usage_measurements(result), request_outcome(result)}
    end)
  end

  defp usage_measurements({:ok, %{usage: %{} = usage}}) do
    for {key, value} <- usage,
        key in [:input_tokens, :output_tokens],
        is_integer(value),
        into: %{},
        do: {key, value}
  end

  defp usage_measurements(_result), do: %{}

  defp request_outcome({:ok, turn}), do: %{outcome: :ok, finish_reason: turn.finish_reason}
  defp request_outcome({:error, :cancelled}), do: %{outcome: :cancelled}
  defp request_outcome({:error, _reason}), do: %{outcome: :error}

  # A turn the provider ended with `finish_reason: "error"` (a provider failing
  # mid-stream, as OpenRouter reports it) is a failed call, not an answer.
  defp model_result({:ok, %{finish_reason: :error}}), do: {:error, {:finish_reason, :error}}
  defp model_result(result), do: result

  defp recover(state, run, reason, overflow_retries, attempt) do
    case ProviderError.classify(reason) do
      :overflow when overflow_retries > 0 ->
        compacted = compact(state, run, :overflow)

        if compacted != state,
          do: call_model(compacted, run, overflow_retries - 1, attempt),
          else: {:error, reason, state}

      :retryable ->
        retry(state, run, reason, overflow_retries, attempt)

      _overflow_spent_or_fatal ->
        {:error, reason, state}
    end
  end

  # Exponential backoff from retry_base_delay, or the provider's Retry-After. A
  # provider asking for a longer wait than retry_max_delay is not waited for.
  defp retry(state, %Run{ctx: ctx} = run, reason, overflow_retries, attempt) do
    config = state.config

    delay =
      ProviderError.retry_after_ms(reason) || config.retry_base_delay * Integer.pow(2, attempt)

    if attempt >= config.max_retries or delay > config.retry_max_delay do
      {:error, reason, state}
    else
      ctx.emit.(
        {:retry,
         %{
           attempt: attempt + 1,
           max: config.max_retries,
           delay_ms: delay,
           error: ProviderError.message(reason)
         }}
      )

      Telemetry.event(
        [:epix, :retry],
        %{delay_ms: delay},
        Map.merge(run.meta, %{step: state.step, attempt: attempt + 1, max: config.max_retries})
      )

      case Abort.sleep(ctx.abort, delay) do
        :ok -> call_model(state, run, overflow_retries, attempt + 1)
        :cancelled -> {:cancelled, state}
      end
    end
  end

  defp run_one(call, %Run{ctx: ctx} = run, step) do
    name = call.function.name
    log(run.verbose, "tool #{name} #{call.function.arguments}")
    ctx.emit.({:tool_start, %{name: name, id: call.id}})
    started = System.monotonic_time(:millisecond)
    meta = Map.merge(run.meta, %{step: step, tool: name, call_id: call.id})

    {ran, body} =
      Telemetry.span([:epix, :tool], meta, fn ->
        {ran, body} = execute_tool(call, run)
        {{ran, body}, %{}, %{ran: ran}}
      end)

    ms = System.monotonic_time(:millisecond) - started
    log(run.verbose, "  -> #{truncate(body)}")
    ctx.emit.({:tool_result, %{name: name, id: call.id, body: body, ms: ms, ran: ran}})
    %{id: call.id, body: body, ran: ran}
  end

  # Returns whether the tool ran, and its result. Tool/hook execution is contained:
  # a raise becomes a tool result the model can see rather than crashing the
  # run/Session. Cancellation is honored per tool.
  defp execute_tool(call, %Run{ctx: ctx, hooks: hooks} = run) do
    if Abort.cancelled?(ctx.abort) do
      {false, "Tool not run: cancelled"}
    else
      {ran, body} = run_or_block(call, run)
      {ran, call |> hooks.after_tool_call.(body) |> to_body()}
    end
  rescue
    exception -> {false, "Tool crashed: #{Exception.message(exception)}"}
  catch
    kind, reason -> {false, "Tool crashed: #{inspect({kind, reason})}"}
  end

  # before_tool_call must return :ok or {:block, reason}; anything else fails
  # closed (blocks), so a buggy permission hook never silently allows a tool.
  defp run_or_block(call, %Run{ctx: ctx, hooks: hooks, tool_fun: tool_fun}) do
    case hooks.before_tool_call.(call) do
      :ok -> {true, tool_fun.(call, ctx)}
      {:block, reason} -> {false, "Tool blocked: #{reason}"}
      other -> {false, "Tool blocked: before_tool_call returned #{inspect(other)}"}
    end
  end

  # A tool result is text for the model; a host tool_fun or hook returning some
  # other term gets its inspected form rather than crashing the run later on.
  defp to_body(body) when is_binary(body), do: body
  defp to_body(other), do: inspect(other)

  defp summarize(turn) do
    calls = Enum.map(turn.tool_calls, &%{name: &1.function.name, args: &1.function.arguments})
    %{text: turn.text, tool_calls: calls}
  end

  defp tokens(%{usage: %{} = usage}), do: Map.get(usage, :total_tokens, 0)
  defp tokens(_turn), do: 0

  defp truncate(text, limit \\ 200) do
    if String.length(text) > limit, do: String.slice(text, 0, limit) <> "...", else: text
  end

  defp log(true, message), do: Logger.info(message)
  defp log(false, _message), do: :ok
end
