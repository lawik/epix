defmodule Epix.SessionSupervisor do
  @moduledoc """
  Supervises sessions and finds them by id.

  Add one to your supervision tree:

      children = [{Epix.SessionSupervisor, name: MyApp.Sessions}]

  then start sessions under it:

      {:ok, pid} =
        Epix.SessionSupervisor.start_session(MyApp.Sessions,
          id: "ticket-42",
          persist: "/var/lib/sessions",
          model: model
        )

      Epix.SessionSupervisor.lookup(MyApp.Sessions, "ticket-42")

  A session that crashes is restarted with the options it was started with
  (sessions are `:transient`: one that stops normally stays stopped). With
  `:persist` it resumes from its log, so the restarted session has the
  conversation up to the step that was in flight. A tool call that was running
  is answered as interrupted, so the model knows it may or may not have taken
  effect (`Epix.Session`). Without `:persist` it restarts empty. A session that
  keeps crashing hits the supervisor's restart limit (`:max_restarts` in
  `:max_seconds`, default 3 in 5) and is not restarted again.
  """

  use Supervisor

  alias Epix.Session

  @doc """
  Starts the supervisor. Options: `:name` (required, an atom), `:max_restarts`
  and `:max_seconds` for the sessions' restart limit.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    children = [
      {Registry, keys: :unique, name: new_name(name, "Registry")},
      {DynamicSupervisor,
       name: new_name(name, "DynamicSupervisor"),
       strategy: :one_for_one,
       max_restarts: Keyword.get(opts, :max_restarts, 3),
       max_seconds: Keyword.get(opts, :max_seconds, 5)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Starts a supervised session (see `Epix.Session.start_link/1` for options),
  registered under its `:id` (generated when absent). A session already running
  under that id is `{:error, {:already_started, pid}}`.
  """
  @spec start_session(atom(), keyword()) :: DynamicSupervisor.on_start_child()
  def start_session(sup, opts) do
    id = opts[:id] || Session.generate_id()

    opts =
      opts
      |> Keyword.put(:id, id)
      |> Keyword.put(:name, {:via, Registry, {registry(sup), id}})

    DynamicSupervisor.start_child(dynamic_supervisor(sup), {Session, opts})
  end

  @doc "The pid of the running session with this id, or nil."
  @spec lookup(atom(), String.t()) :: pid() | nil
  def lookup(sup, id) do
    # The registry drops a stopped process's key a moment after it exits.
    case Registry.lookup(registry(sup), id) do
      [{pid, _value}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc "Stops the session with this id. It is not restarted."
  @spec stop_session(atom(), String.t()) :: :ok | {:error, :not_found}
  def stop_session(sup, id) do
    case lookup(sup, id) do
      nil -> {:error, :not_found}
      pid -> DynamicSupervisor.terminate_child(dynamic_supervisor(sup), pid)
    end
  end

  @doc "The ids of the running sessions."
  @spec ids(atom()) :: [String.t()]
  def ids(sup), do: Registry.select(registry(sup), [{{:"$1", :_, :_}, [], [:"$1"]}])

  # The process names derive from the supervisor's name, created once when the
  # host starts it; lookups only resolve names that exist (see `Epix.Store`).
  # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
  defp new_name(name, suffix), do: Module.concat(name, suffix)

  defp registry(name), do: Module.safe_concat(name, "Registry")
  defp dynamic_supervisor(name), do: Module.safe_concat(name, "DynamicSupervisor")
end
