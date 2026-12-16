defmodule Epix.Loop do
  @moduledoc """
  The pure agent loop core.

  Models the same control flow as Pi's `runLoop`, with all side effects removed:
  call the model, run any tool calls it requests, feed the results back, repeat
  until the model stops calling tools, a terminal tool has run, or `max_steps` is
  hit. The two load-bearing effects in Pi's loop, the model stream and tool
  execution, are not performed here; `next/1` returns a description of the next effect and the caller
  (`Epix.Runner`) performs it and folds the outcome back in via `apply_turn/2`,
  `apply_error/2`, or `apply_tool_results/2`.

  Everything here is a pure function over `Epix.Loop.State`, so the entire loop is
  testable with hand-built turns and no provider.

  Known simplification vs Pi (a deliberate seam, not a dead end): the running
  context is a `ReqLLM.Context` (provider messages) rather than a separate internal
  message type with custom entries. Steering/follow-up injection (`inject_user/2`)
  and parallel tool execution are modeled; the driver supplies their effects.
  """

  alias Epix.Loop.{State, Turn}
  alias ReqLLM.Context

  @type result :: {:ok, String.t() | nil} | {:error, term()}

  @type step ::
          {:call_model, State.t()}
          | {:run_tools, [ReqLLM.ToolCall.t()], State.t()}
          | {:halt, result(), State.t()}

  @doc "Builds the initial loop state from a context and config."
  @spec init(Context.t(), State.t() | Epix.Loop.Config.t()) :: State.t()
  def init(%Context{} = context, config) do
    %State{context: context, config: config}
  end

  @doc "Decides the next step. Pure: inspects state, performs nothing."
  @spec next(State.t()) :: step()
  def next(%State{phase: :model} = state), do: {:call_model, state}
  def next(%State{phase: :tools, pending_calls: calls} = state), do: {:run_tools, calls, state}
  def next(%State{phase: :done} = state), do: {:halt, result(state), state}

  @truncated "Tool not run: the response hit the output token limit (max_tokens), so " <>
               "its arguments may be cut off. Re-issue the call with complete arguments, " <>
               "or split the work into smaller calls."

  @doc "Folds a completed model turn into the state."
  @spec apply_turn(State.t(), Turn.t()) :: State.t()
  def apply_turn(%State{} = state, %Turn{} = turn) do
    context = Context.append(state.context, turn.message)
    state = put_baseline(state, turn.usage, length(context.messages))

    cond do
      turn.tool_calls == [] ->
        %{
          state
          | context: context,
            phase: :done,
            result: turn.text,
            stop_reason: turn.finish_reason
        }

      state.step >= state.config.max_steps ->
        %{
          state
          | context: answer_skipped(context, turn.tool_calls),
            phase: :done,
            result: turn.text,
            pending_calls: turn.tool_calls,
            stop_reason: :max_steps
        }

      # Output cut off at max_tokens may have cut the calls' arguments too, and a
      # partial argument can still parse (a Lua script missing its tail). None is
      # run; each is answered so the model re-issues it whole. Counts as a step, so
      # a model that keeps overrunning its budget still hits max_steps.
      turn.finish_reason == :length ->
        %{
          state
          | context: answer_skipped(context, turn.tool_calls, @truncated),
            phase: :model,
            step: state.step + 1,
            stop_reason: :length
        }

      # The turn's text is kept as the result for a run that ends after its tools
      # (a terminal tool that did not run, a finish_turn hook); the next turn
      # replaces it.
      true ->
        %{
          state
          | context: context,
            phase: :tools,
            pending_calls: turn.tool_calls,
            result: turn.text,
            stop_reason: turn.finish_reason
        }
    end
  end

  # Providers reject a conversation where a tool call has no result, so calls the
  # step limit kept from running are answered too. Otherwise the next run in the
  # same session would fail.
  defp answer_skipped(context, calls, reason \\ "Tool not run: step limit reached") do
    Enum.reduce(calls, context, fn call, ctx ->
      Context.append(ctx, Context.tool_result(call.id, reason))
    end)
  end

  @doc "Folds a model error into the state, terminating the run."
  @spec apply_error(State.t(), term()) :: State.t()
  def apply_error(%State{} = state, reason) do
    %{state | phase: :done, error: reason}
  end

  @doc """
  Terminates the run as cancelled. Result becomes `{:error, :cancelled}`.

  Calls the model asked for that had not started running are answered as
  cancelled, so the conversation stays valid for the session's next run.
  """
  @spec cancel(State.t()) :: State.t()
  def cancel(%State{phase: :tools, pending_calls: calls} = state) do
    context = answer_skipped(state.context, calls, "Tool not run: cancelled")
    apply_error(%{state | context: context, pending_calls: []}, :cancelled)
  end

  def cancel(%State{} = state), do: apply_error(state, :cancelled)

  @doc """
  Appends user messages and (re)enters the model phase.

  Used for steering (inject before the next model call) and follow-up (resume a
  run that would otherwise halt). Each entry is a string or content-part list.
  """
  @spec inject_user(State.t(), [String.t() | list()]) :: State.t()
  def inject_user(%State{} = state, []), do: state

  def inject_user(%State{} = state, contents) when is_list(contents) do
    context = Enum.reduce(contents, state.context, &Context.append(&2, Context.user(&1)))
    %{state | context: context, phase: :model}
  end

  @doc "Replaces the conversation messages (used by compaction)."
  @spec replace_context(State.t(), [ReqLLM.Message.t()]) :: State.t()
  def replace_context(%State{} = state, messages) when is_list(messages) do
    %{state | context: %{state.context | messages: messages}, baseline: nil}
  end

  @doc """
  The size of the context in tokens, as best known: the provider's own count
  from the last model call (its input plus the reply), plus an estimate for the
  messages added since. Without a count, the estimate for all of it.
  """
  @spec context_tokens(State.t()) :: non_neg_integer()
  def context_tokens(%State{baseline: %{tokens: tokens, messages: count}, context: context})
      when length(context.messages) >= count do
    tokens + estimate_tokens(Enum.drop(context.messages, count))
  end

  def context_tokens(%State{context: context}), do: estimate_tokens(context.messages)

  defp put_baseline(state, usage, count) when is_map(usage) do
    input = Map.get(usage, :input_tokens) || Map.get(usage, :prompt_tokens)
    output = Map.get(usage, :output_tokens) || Map.get(usage, :completion_tokens) || 0

    if is_integer(input) and input > 0 and is_integer(output),
      do: %{state | baseline: %{tokens: input + output, messages: count}},
      else: state
  end

  defp put_baseline(state, _usage, _count), do: state

  @doc """
  Rough token estimate for a message list (~4 chars/token over text content).

  Good enough to decide when to compact; not a substitute for a real tokenizer.
  """
  @spec estimate_tokens([ReqLLM.Message.t()]) :: non_neg_integer()
  def estimate_tokens(messages) when is_list(messages) do
    messages |> Enum.reduce(0, fn message, acc -> acc + message_chars(message) end) |> div(4)
  end

  defp message_chars(%{content: content} = message) when is_list(content) do
    text = Enum.reduce(content, 0, fn part, acc -> acc + part_chars(part) end)
    # Tool-call arguments live in the tool_calls field, not content, and are often
    # the largest payload in an agentic context; count them.
    text + tool_call_chars(Map.get(message, :tool_calls))
  end

  defp message_chars(_message), do: 0

  defp part_chars(%{text: text}) when is_binary(text), do: byte_size(text)
  defp part_chars(_part), do: 0

  defp tool_call_chars(calls) when is_list(calls) do
    Enum.reduce(calls, 0, fn call, acc ->
      function = Map.get(call, :function, %{})

      acc + byte_size(to_string(Map.get(function, :arguments, ""))) +
        byte_size(to_string(Map.get(function, :name, "")))
    end)
  end

  defp tool_call_chars(_calls), do: 0

  @doc """
  Folds tool results back into the context and advances the step.

  `results` is a list of `%{id: tool_call_id, body: text}` in call order, with
  `ran: false` on a call that was blocked, cancelled or crashed.

  If one of the calls was to a terminal tool (`config.terminal_tools`, a list of
  names or `:all`), the run is done and its body is the result: the model is not
  called again. One that did not run does not end the run, so the model can react.

  A body over `config.max_tool_result_bytes` enters the context clipped to its
  head and tail around a note that says what was left out; a terminal tool's
  result is still its whole body.
  """
  @spec apply_tool_results(State.t(), [
          %{
            required(:id) => String.t(),
            required(:body) => String.t(),
            optional(:ran) => boolean()
          }
        ]) :: State.t()
  def apply_tool_results(%State{} = state, results) when is_list(results) do
    limit = state.config.max_tool_result_bytes

    context =
      Enum.reduce(results, state.context, fn %{id: id, body: body}, ctx ->
        Context.append(ctx, Context.tool_result(id, clip(body, limit)))
      end)

    next = %{state | context: context, phase: :model, pending_calls: [], step: state.step + 1}

    case terminal_result(state, results) do
      nil -> next
      body -> %{next | phase: :done, result: body, stop_reason: :terminal_tool}
    end
  end

  defp terminal_result(%State{config: %{terminal_tools: []}}, _results), do: nil

  defp terminal_result(%State{config: config, pending_calls: calls}, results) do
    terminal = for c <- calls, terminal?(c.function.name, config.terminal_tools), do: c.id
    Enum.find_value(results, &if(&1.id in terminal and Map.get(&1, :ran, true), do: &1.body))
  end

  # A single huge result (a Lua script returning a whole file or table) would
  # otherwise fill the context window in one step. The head usually says what the
  # value is and the tail how it ends (errors and summaries come last), so both
  # are kept, cut on UTF-8 boundaries.
  defp clip(body, limit) when byte_size(body) <= limit, do: body

  defp clip(body, limit) do
    head = utf8_prefix(body, div(limit * 3, 4))
    tail = utf8_suffix(body, div(limit, 4))
    omitted = byte_size(body) - byte_size(head) - byte_size(tail)

    head <>
      "\n[... #{omitted} bytes omitted: the result was #{byte_size(body)} bytes, over the " <>
      "#{limit}-byte limit. Return less, such as a slice, a count or a summary, or save " <>
      "it with kv or fs and read it back in parts ...]\n" <> tail
  end

  defp utf8_prefix(binary, size) do
    prefix = binary_part(binary, 0, size)
    if String.valid?(prefix) or size == 0, do: prefix, else: utf8_prefix(binary, size - 1)
  end

  defp utf8_suffix(binary, size) do
    suffix = binary_part(binary, byte_size(binary) - size, size)
    if String.valid?(suffix) or size == 0, do: suffix, else: utf8_suffix(binary, size - 1)
  end

  defp terminal?(_name, :all), do: true
  defp terminal?(name, names), do: name in names

  @doc "The terminal result of the run, valid once `phase` is `:done`."
  @spec result(State.t()) :: result()
  def result(%State{error: nil, result: result}), do: {:ok, result}
  def result(%State{error: error}), do: {:error, error}
end
