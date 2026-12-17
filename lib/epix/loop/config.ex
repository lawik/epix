defmodule Epix.Loop.Config do
  @moduledoc """
  Immutable configuration for an agent loop run.

  Plain data only. The pure loop core (`Epix.Loop`) reads `:max_steps`; the rest
  (`:model`, `:api_key`, `:tools`, `:temperature`, `:max_tokens`) is consumed by
  the effectful boundary (the model function the driver is given), never by the
  pure core. Kept faithful to Pi, where the loop config carries model/reasoning
  and the side-effecting bits are injected callbacks.

  `:context_window` and `:max_tokens` default to `nil`, which means "from the
  model": `context_window/1` and `max_tokens/1` read the limits the req_llm model
  catalog gives (`model.limits`), and fall back to a 128_000-token window and a
  16_384-token reply for a model the catalog doesn't know. The default reply
  budget is the model's output limit, but at most 16_384 tokens and a quarter of
  the window, so compaction always leaves the reply room. `resolve/1` fills both
  fields in.
  """

  @fallback_window 128_000
  @default_max_tokens 16_384

  defstruct model: nil,
            api_key: nil,
            tools: [],
            temperature: 0.2,
            max_tokens: nil,
            max_steps: 8,
            terminal_tools: [],
            receive_timeout: 60_000,
            context_window: nil,
            compaction_threshold: 0.8,
            tool_execution: :parallel,
            max_tool_concurrency: 8,
            max_follow_ups: 8,
            max_tool_result_bytes: 50_000,
            max_retries: 3,
            retry_base_delay: 2_000,
            retry_max_delay: 60_000,
            summary_max_tokens: nil,
            compaction_keep_tokens: nil

  @type t :: %__MODULE__{
          model: struct() | nil,
          api_key: String.t() | nil,
          tools: [ReqLLM.Tool.t()],
          temperature: number(),
          max_tokens: pos_integer() | nil,
          max_steps: pos_integer(),
          terminal_tools: [String.t()] | :all,
          receive_timeout: pos_integer(),
          context_window: pos_integer() | nil,
          compaction_threshold: float(),
          tool_execution: :parallel | :sequential,
          max_tool_concurrency: pos_integer(),
          max_follow_ups: non_neg_integer(),
          max_tool_result_bytes: pos_integer(),
          max_retries: non_neg_integer(),
          retry_base_delay: non_neg_integer(),
          retry_max_delay: non_neg_integer(),
          summary_max_tokens: pos_integer() | nil,
          compaction_keep_tokens: pos_integer() | nil
        }

  @doc """
  The context window in tokens: `context_window` if set, else the model's
  context limit, else 128_000.
  """
  @spec context_window(t()) :: pos_integer()
  def context_window(%__MODULE__{context_window: n}) when is_integer(n), do: n

  def context_window(%__MODULE__{model: model}),
    do: model_limit(model, :context) || @fallback_window

  @doc """
  The reply budget in tokens: `max_tokens` if set, else the model's output
  limit, capped at 16_384 and at a quarter of the context window.
  """
  @spec max_tokens(t()) :: pos_integer()
  def max_tokens(%__MODULE__{max_tokens: n}) when is_integer(n), do: n

  def max_tokens(%__MODULE__{model: model} = config) do
    (model_limit(model, :output) || @default_max_tokens)
    |> min(@default_max_tokens)
    |> min(div(context_window(config), 4))
    |> max(1)
  end

  @doc "Fills in `context_window` and `max_tokens` from the model when they are unset."
  @spec resolve(t()) :: t()
  def resolve(%__MODULE__{} = config),
    do: %{config | context_window: context_window(config), max_tokens: max_tokens(config)}

  @doc """
  The output budget for a compaction summary: `summary_max_tokens` if set, else
  the reply budget (`max_tokens/1`).
  """
  @spec summary_max_tokens(t()) :: pos_integer()
  def summary_max_tokens(%__MODULE__{summary_max_tokens: n}) when is_integer(n), do: n
  def summary_max_tokens(%__MODULE__{} = config), do: max_tokens(config)

  @doc """
  How much recent context compaction keeps verbatim, in estimated tokens:
  `compaction_keep_tokens` if set, else a fifth of the context window.
  """
  @spec compaction_keep_tokens(t()) :: pos_integer()
  def compaction_keep_tokens(%__MODULE__{compaction_keep_tokens: n}) when is_integer(n), do: n
  def compaction_keep_tokens(%__MODULE__{} = config), do: max(div(context_window(config), 5), 1)

  @doc """
  The context size, in tokens, at which the runner compacts before a model call:
  `compaction_threshold` of what the window leaves after `max_tokens` of output.
  """
  @spec compaction_limit(t()) :: non_neg_integer()
  def compaction_limit(%__MODULE__{} = config),
    do: trunc(max(context_window(config) - max_tokens(config), 0) * config.compaction_threshold)

  # The model catalog's limits (`LLMDB.Model.limits`), when the model has them.
  defp model_limit(%{limits: %{} = limits}, key) do
    case Map.get(limits, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp model_limit(_model, _key), do: nil
end
