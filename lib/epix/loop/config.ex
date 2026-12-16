defmodule Epix.Loop.Config do
  @moduledoc """
  Immutable configuration for an agent loop run.

  Plain data only. The pure loop core (`Epix.Loop`) reads `:max_steps`; the rest
  (`:model`, `:api_key`, `:tools`, `:temperature`, `:max_tokens`) is consumed by
  the effectful boundary (the model function the driver is given), never by the
  pure core. Kept faithful to Pi, where the loop config carries model/reasoning
  and the side-effecting bits are injected callbacks.
  """

  defstruct model: nil,
            api_key: nil,
            tools: [],
            temperature: 0.2,
            max_tokens: 1024,
            max_steps: 8,
            terminal_tools: [],
            receive_timeout: 60_000,
            context_window: 128_000,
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
          max_tokens: pos_integer(),
          max_steps: pos_integer(),
          terminal_tools: [String.t()] | :all,
          receive_timeout: pos_integer(),
          context_window: pos_integer(),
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
  The output budget for a compaction summary: `summary_max_tokens` if set, else
  an eighth of the context window, at least `max_tokens` and at most 4096.
  """
  @spec summary_max_tokens(t()) :: pos_integer()
  def summary_max_tokens(%__MODULE__{summary_max_tokens: n}) when is_integer(n), do: n

  def summary_max_tokens(%__MODULE__{} = config),
    do: config.max_tokens |> max(div(config.context_window, 8)) |> min(4096)

  @doc """
  How much recent context compaction keeps verbatim, in estimated tokens:
  `compaction_keep_tokens` if set, else a fifth of the context window.
  """
  @spec compaction_keep_tokens(t()) :: pos_integer()
  def compaction_keep_tokens(%__MODULE__{compaction_keep_tokens: n}) when is_integer(n), do: n
  def compaction_keep_tokens(%__MODULE__{context_window: window}), do: max(div(window, 5), 1)

  @doc """
  The context size, in tokens, at which the runner compacts before a model call:
  `compaction_threshold` of what the window leaves after `max_tokens` of output.
  """
  @spec compaction_limit(t()) :: non_neg_integer()
  def compaction_limit(%__MODULE__{} = config),
    do: trunc(max(config.context_window - config.max_tokens, 0) * config.compaction_threshold)
end
