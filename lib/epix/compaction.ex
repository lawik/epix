defmodule Epix.Compaction do
  @moduledoc """
  Pure context-compaction strategy.

  Keeps the system message and the most recent messages, and replaces the ones
  before them with a single summary message produced by an injected summarizer.

  Where the cut falls:

    * by default, at the last user message, so the current turn is kept whole and
      only complete earlier turns are summarized;
    * with `keep_tokens: n`, at the earliest user or assistant message after which
      the rest fits in about `n` estimated tokens. That cut can fall inside the
      current turn, which is what lets a long run from a single prompt (many tool
      calls) compact at all. The prompt is then kept verbatim in the summary
      message, after the summary of the work so far. A cut never falls on a tool
      result, so a kept assistant message always keeps its results.

  The summarizer (`([message]) -> {:ok, text} | {:error, reason}`) is injected, so
  the strategy is fully testable without a model: `Epix.Session` supplies a
  model-backed one, which reads the old messages through `serialize/2`; tests
  pass a fake.
  """

  alias Epix.Loop
  alias ReqLLM.Context

  @type message :: ReqLLM.Message.t()
  @type summarizer :: ([message()] -> {:ok, String.t()} | {:error, term()})
  @type opts :: [keep_tokens: pos_integer() | nil]

  # Per-part limits when serializing for the summarizer, as pi does: the gist of
  # a tool call or result is enough to summarize it.
  @max_part_chars 2_000

  @doc "Builds a compaction function (`[message] -> {:ok, [message]} | {:error, _}`)."
  @spec strategy(summarizer(), opts()) :: ([message()] -> {:ok, [message()]} | {:error, term()})
  def strategy(summarizer, opts \\ []) when is_function(summarizer, 1) do
    fn messages -> compact(messages, summarizer, opts) end
  end

  @doc "Compacts a message list with the given summarizer."
  @spec compact([message()], summarizer(), opts()) :: {:ok, [message()]} | {:error, term()}
  def compact(messages, summarizer, opts \\ []) when is_function(summarizer, 1) do
    {system, rest} = pop_system(messages)

    case split(rest, Keyword.get(opts, :keep_tokens)) do
      {[], _recent, _prompt} ->
        {:ok, messages}

      {old, recent, prompt} ->
        case summarizer.(old) do
          {:ok, text} -> {:ok, system ++ [summary_message(text, prompt) | recent]}
          {:error, _} = error -> error
        end
    end
  end

  @doc "Splits off a leading system message, if present."
  @spec pop_system([message()]) :: {[message()], [message()]}
  def pop_system([%{role: :system} = system | rest]), do: {[system], rest}
  def pop_system(messages), do: {[], messages}

  @doc """
  Splits a message list at the last user message: `{older, current_turn}`.

  The current turn starts at a user message, so it never begins with an orphaned
  tool result, and `older` ends at a complete turn boundary.
  """
  @spec split_at_last_user([message()]) :: {[message()], [message()]}
  def split_at_last_user(messages) do
    case last_user_index(messages) do
      nil -> {messages, []}
      index -> Enum.split(messages, index)
    end
  end

  @doc """
  The messages as a plain transcript for a summarizer: one entry per message,
  tool calls as `name(arguments)`, and each text, argument list and tool result
  cut to #{@max_part_chars} characters.
  """
  @spec serialize([message()]) :: String.t()
  def serialize(messages) when is_list(messages) do
    messages
    |> Enum.flat_map(&entries/1)
    |> Enum.join("\n\n")
  end

  defp entries(%{role: :tool} = message), do: ["Tool result: " <> cut(text(message))]

  defp entries(%{role: :assistant} = message) do
    text = text(message)
    said = if text == "", do: [], else: ["Assistant: " <> cut(text)]

    calls =
      for call <- Map.get(message, :tool_calls) || [] do
        "Assistant called #{call.function.name}(#{cut(to_string(call.function.arguments))})"
      end

    said ++ calls
  end

  defp entries(%{role: role} = message) do
    case text(message) do
      "" -> []
      text -> ["#{role |> to_string() |> String.capitalize()}: " <> cut(text)]
    end
  end

  defp cut(text) do
    if String.length(text) > @max_part_chars,
      do: String.slice(text, 0, @max_part_chars) <> " …[cut]",
      else: text
  end

  defp text(%{content: content}) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{text: text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join(" ")
  end

  defp text(%{content: content}) when is_binary(content), do: content
  defp text(_message), do: ""

  # --- where to cut ---

  defp split(rest, nil) do
    {old, recent} = split_at_last_user(rest)
    {old, recent, nil}
  end

  defp split(rest, keep_tokens) when is_integer(keep_tokens) and keep_tokens > 0 do
    case cut_index(rest, keep_tokens) do
      nil ->
        {[], rest, nil}

      index ->
        {old, recent} = Enum.split(rest, index)
        last_user = last_user_index(rest)
        # A cut after the current prompt summarizes it away; keep it verbatim.
        prompt = if last_user != nil and index > last_user, do: Enum.at(rest, last_user)
        {old, recent, prompt}
    end
  end

  # The earliest boundary (a user or assistant message other than the first)
  # after which the messages fit in keep_tokens; failing that, the last boundary,
  # so as much as possible is summarized. nil when there is no boundary.
  defp cut_index(messages, keep_tokens) do
    boundaries =
      for {%{role: role}, index} <- Enum.with_index(messages),
          index > 0 and role in [:user, :assistant],
          do: index

    Enum.find(boundaries, fn index ->
      messages |> Enum.drop(index) |> Loop.estimate_tokens() <= keep_tokens
    end) || List.last(boundaries)
  end

  defp last_user_index(messages) do
    messages
    |> Enum.with_index()
    |> Enum.filter(fn {message, _index} -> message.role == :user end)
    |> List.last()
    |> case do
      nil -> nil
      {_message, index} -> index
    end
  end

  defp summary_message(text, nil), do: Context.user("[Summary of earlier conversation]\n" <> text)

  defp summary_message(text, prompt) do
    Context.user(
      "[Summary of earlier conversation, including the work so far on the current request]\n" <>
        text <> "\n\n[The current request]\n" <> text(prompt)
    )
  end
end
