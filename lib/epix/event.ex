defmodule Epix.Event do
  @moduledoc """
  Progress events emitted by the loop driver, the Elixir analogue of Pi's `emit`
  sink.

  The pure core stays pure: events are emitted by `Epix.Runner` (the imperative
  shell) at each effect boundary, never by `Epix.Loop`. An emit function is a
  plain `(event -> any)` injected into `Epix.Runner.run/4`; the default is a
  no-op. This is the seam any frontend (a Solve controller, an LSP/MCP server, a
  log) consumes to observe a run without touching the loop.
  """

  @type t ::
          {:status, :thinking | :running_tools | :idle}
          | {:request, %{step: non_neg_integer()}}
          | {:text_delta, String.t()}
          | {:reasoning_delta, String.t()}
          | {:response,
             %{finish_reason: atom() | nil, ms: non_neg_integer(), tokens: non_neg_integer()}}
          | {:assistant,
             %{text: String.t() | nil, tool_calls: [%{name: String.t(), args: String.t()}]}}
          | {:tool_start, %{name: String.t(), id: String.t()}}
          | {:tool_result,
             %{
               name: String.t(),
               id: String.t(),
               body: String.t(),
               ms: non_neg_integer(),
               ran: boolean()
             }}
          | {:lua_call, %{tool: String.t(), code: String.t()}}
          | {:lua_result,
             %{tool: String.t(), code: String.t(), result: String.t(), ok: boolean()}}
          | {:error, term()}
          | {:cancelled, %{step: non_neg_integer()}}
          | {:steering, %{count: pos_integer()}}
          | {:follow_up, %{count: pos_integer()}}
          | {:retry,
             %{
               attempt: pos_integer(),
               max: non_neg_integer(),
               delay_ms: non_neg_integer(),
               error: String.t()
             }}
          | {:compaction,
             %{
               reason: :threshold | :overflow,
               before: non_neg_integer(),
               after: non_neg_integer()
             }}

  @type emit :: (t() -> any())

  @doc "A no-op emit function."
  @spec noop() :: emit()
  def noop(), do: fn _event -> :ok end
end
