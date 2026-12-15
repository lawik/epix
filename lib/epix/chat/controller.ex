defmodule Epix.Chat.Controller do
  @moduledoc """
  Solve controller owning chat state and the loop run.

  This is the frontend-agnostic source of truth: it exposes `%{messages, status,
  log}` to any subscriber (an API, an MCP server, or a TUI). On `:submit` it runs
  the loop in a Task so the controller stays responsive, and folds the loop's
  emitted events into exposed state via the pure `Epix.Chat.Projection`.
  """

  use Solve.Controller, events: [:submit, :cancel, :steer]

  alias Epix.Chat.Projection
  alias Epix.Session

  @impl Solve.Controller
  def init(params, _dependencies) do
    {:ok, session} = Session.start_link(session_opts(params))
    Projection.new() |> Map.put(:session, session) |> Map.put(:run, nil)
  end

  @impl Solve.Controller
  def expose(state, _dependencies, _params) do
    %{messages: state.messages, status: state.status, log: state.log, tokens: state.tokens}
  end

  @doc """
  Handles a `:submit` event with `%{text: prompt}`. While a run is in flight the
  prompt steers it instead: a frontend's view of the status can lag (two quick
  Enters both arrive as submits), and a second run would only be refused.
  """
  @spec submit(%{text: String.t()}, map()) :: map()
  def submit(%{text: text} = payload, state) do
    if state.status == :idle, do: start_run(text, state), else: steer(payload, state)
  end

  @doc """
  Handles a `:steer` event: injects the text into the in-flight run, or starts
  a new run when the race was lost and the session already went idle.
  """
  @spec steer(%{text: String.t()}, map()) :: map()
  def steer(%{text: text}, %{session: session} = state) do
    case Session.steer(session, text) do
      :ok -> Projection.steer_prompt(state, text)
      {:error, :idle} -> start_run(text, state)
    end
  end

  @doc "Handles a `:cancel` event by aborting the in-flight run, if any."
  @spec cancel(map(), map()) :: map()
  def cancel(_payload, %{session: session} = state) do
    Session.cancel(session)
    state
  end

  @spec handle_info(term(), map()) :: map()
  def handle_info({:epix_event, event}, state), do: Projection.apply_event(state, event)

  def handle_info({:epix_done, run, result}, %{run: run} = state),
    do: state |> Projection.finish(result) |> Map.put(:run, nil)

  # A run superseded by a newer one (a steer that lost the race with the run's
  # end started a fresh run): its result must not mark the new run finished.
  def handle_info({:epix_done, _stale_run, _result}, state), do: state
  def handle_info(_message, state), do: state

  # Each run is tagged so its result is matched to the run it belongs to.
  defp start_run(text, %{session: session} = state) do
    controller = self()
    run = make_ref()

    Task.start(fn ->
      emit = fn event -> send(controller, {:epix_event, event}) end
      result = Session.run(session, text, emit: emit)
      send(controller, {:epix_done, run, result})
    end)

    state |> Projection.user_prompt(text) |> Map.put(:run, run)
  end

  defp session_opts(params) when is_map(params), do: Map.get(params, :session_opts, [])
  defp session_opts(_params), do: []
end
