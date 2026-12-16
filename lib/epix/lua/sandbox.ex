defmodule Epix.Lua.Sandbox do
  @moduledoc """
  Session-scoped owner of Lua state: the registry of model-defined tools.

  A `GenServer` so the registry survives across many turns of an agent run. The
  actual compilation/execution is delegated to `Epix.Lua.Runtime`, which builds a
  fresh isolated VM per call. This GenServer only holds durable data, which keeps
  it easy to later snapshot to disk or front with a `Solve` controller for the UI.

  Each `eval/4` and `run_tool/5` runs in a process of its own that is killed when
  its time is up, or when the `Epix.Abort` token passed with it is cancelled, so
  a stopped run stops there: its `fs` changes, which commit only when a run
  completes, are not saved, and the next call does not queue behind it. `kv` and
  `git` writes it made before the stop stand.
  """

  use GenServer

  alias Epix.{Abort, Telemetry}
  alias Epix.Lua.{Api, FsApi, GitApi, Runtime}

  @type tool :: %{description: String.t(), params: [String.t()], code: String.t()}

  # How long one Lua run may take. CPU is bounded by the VM's instruction budget
  # (`Epix.Lua.Runtime.limits/0`); this covers the host calls a run makes, such as
  # web requests with their own 30 s receive timeout.
  @run_timeout 120_000

  # The sandbox stops a run itself at its timeout; the caller waits this much
  # longer for the reply, and gives up only if the sandbox is stuck.
  @reply_margin 5_000

  # How often a run with an abort token checks it.
  @abort_poll 50

  # --- client API ---

  @doc "How long a Lua run may take by default, in ms."
  @spec run_timeout() :: pos_integer()
  def run_timeout(), do: @run_timeout

  @doc """
  Starts a sandbox.

  Options (all optional; `Epix.Session` fills them from its own): `:name`,
  `:store` and `:namespaces` (the `kv` API), `:web` (`Epix.Kagi` options for the
  `web` API), `:git` (repo grants, see `Epix.Lua.GitApi`), `:fs` (the root of the
  `fs` API, see `Epix.Lua.FsApi`), `:apis` (host `Epix.Lua.Api` extensions), and
  `:limits` (overrides for `Epix.Lua.Runtime.limits/0`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Evaluates a one-shot Lua snippet.

  Stops the run after `timeout` ms (default #{@run_timeout}), or as soon as
  `abort` is cancelled, and returns an error rather than exiting the caller.
  """
  @spec eval(GenServer.server(), String.t(), timeout(), Abort.t() | nil) :: Runtime.result()
  def eval(server, code, timeout \\ @run_timeout, abort \\ nil),
    do: run_call(server, {:eval, code}, timeout, abort)

  @doc "Defines (or replaces) a reusable Lua tool. Validates that it compiles."
  @spec define_tool(GenServer.server(), String.t(), String.t(), [String.t()], String.t()) ::
          :ok | {:error, String.t()}
  def define_tool(server, name, description, params, code) do
    GenServer.call(server, {:define_tool, name, description, params, code})
  end

  @doc "Runs a previously defined tool with an argument map (string keys). Stops like `eval/4`."
  @spec run_tool(GenServer.server(), String.t(), map(), timeout(), Abort.t() | nil) ::
          Runtime.result()
  def run_tool(server, name, args, timeout \\ @run_timeout, abort \\ nil),
    do: run_call(server, {:run_tool, name, args}, timeout, abort)

  @doc "Returns a defined tool's full record (`%{description, params, code}`) or nil."
  @spec get_tool(GenServer.server(), String.t()) :: tool() | nil
  def get_tool(server, name), do: GenServer.call(server, {:get_tool, name})

  @doc "Lists defined tools as `%{name, description, params}` maps."
  @spec list_tools(GenServer.server()) :: [map()]
  def list_tools(server), do: GenServer.call(server, :list_tools)

  @doc """
  The whole tool registry, name to `%{description, params, code}`: what a
  session saves so its tools survive a resume (see `put_tools/2`).
  """
  @spec tools(GenServer.server()) :: %{String.t() => tool()}
  def tools(server), do: GenServer.call(server, :tools)

  @doc """
  Defines each tool of a registry `tools/1` returned. Each is validated as
  `define_tool/5` would; ones that no longer compile are skipped and named.
  """
  @spec put_tools(GenServer.server(), %{String.t() => tool()}) :: :ok | {:error, [String.t()]}
  def put_tools(server, tools) when is_map(tools) do
    failed =
      for {name, tool} <- tools,
          define_tool(server, name, tool.description, tool.params, tool.code) != :ok,
          do: name

    if failed == [], do: :ok, else: {:error, Enum.sort(failed)}
  end

  @doc "Replaces the set of namespaces the agent's Lua may access."
  @spec set_namespaces(GenServer.server(), [String.t()]) :: :ok
  def set_namespaces(server, namespaces),
    do: GenServer.call(server, {:set_namespaces, namespaces})

  @doc "Returns the namespaces currently accessible to the agent's Lua."
  @spec namespaces(GenServer.server()) :: [String.t()]
  def namespaces(server), do: GenServer.call(server, :namespaces)

  defp run_call(server, request, timeout, abort) do
    GenServer.call(server, {:run, request, timeout, abort}, timeout + @reply_margin)
  catch
    :exit, {:timeout, _} ->
      {:error, "Lua run timed out after #{timeout} ms"}
  end

  # Runs `fun` in a process of its own, returning its result, or killing it once
  # `timeout` ms have passed or `abort` is cancelled. The result travels in the
  # exit reason, so a run that finishes as it is being stopped still counts. Not
  # linked: a run that exits abnormally is reported, and does not take the
  # sandbox down.
  # Each run is an [:epix, :lua] telemetry span.
  defp contained(kind, fun, timeout, abort) do
    Telemetry.span([:epix, :lua], %{kind: kind}, fn ->
      {pid, ref} = spawn_monitor(fn -> exit({:epix_result, fun.()}) end)
      deadline = System.monotonic_time(:millisecond) + timeout
      {outcome, result} = await(pid, ref, deadline, timeout, abort)
      {result, %{}, %{outcome: outcome}}
    end)
  end

  defp await(pid, ref, deadline, timeout, abort) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> outcome(reason)
    after
      if(abort, do: min(left, @abort_poll), else: left) ->
        cond do
          Abort.cancelled?(abort) -> stop(pid, ref, :cancelled)
          left <= @abort_poll or abort == nil -> stop(pid, ref, {:timeout, timeout})
          true -> await(pid, ref, deadline, timeout, abort)
        end
    end
  end

  defp stop(pid, ref, why) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:epix_result, _} = finished} -> outcome(finished)
      {:DOWN, ^ref, :process, ^pid, _killed} -> {stop_kind(why), {:error, stopped(why)}}
    end
  end

  defp stop_kind(:cancelled), do: :cancelled
  defp stop_kind({:timeout, _ms}), do: :timeout

  @not_saved "Its fs changes were not saved; kv and git writes it made before the stop stand."

  defp stopped(:cancelled), do: "Lua run cancelled. " <> @not_saved

  defp stopped({:timeout, ms}),
    do: "Lua run timed out after #{ms} ms and was stopped. " <> @not_saved

  defp outcome({:epix_result, {status, _} = result}), do: {status, result}

  defp outcome(_reason),
    do: {:exited, {:error, "Lua evaluation failed: the run exited unexpectedly"}}

  # --- server ---

  @impl true
  def init(opts) do
    web = if is_list(opts[:web]), do: opts[:web], else: nil
    git = GitApi.normalize(opts[:git])
    fs = FsApi.normalize(opts[:fs])

    {:ok,
     %{
       tools: %{},
       store: opts[:store],
       namespaces: opts[:namespaces] || [],
       web: web,
       git: git,
       fs: fs,
       apis: Api.normalize(opts[:apis]),
       limits: opts[:limits] || []
     }}
  end

  @impl true
  def handle_call({:run, {:eval, code}, timeout, abort}, _from, state) do
    ctx = lua_ctx(state)
    {:reply, contained(:eval, fn -> Runtime.eval(code, ctx) end, timeout, abort), state}
  end

  def handle_call({:define_tool, name, description, params, code}, _from, state) do
    params = normalize_params(params)

    with :ok <- validate_param_names(params),
         :ok <- Runtime.validate_tool(params, code) do
      tool = %{description: description, params: params, code: code}
      {:reply, :ok, put_in(state, [:tools, name], tool)}
    else
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:run, {:run_tool, name, args}, timeout, abort}, _from, state) do
    case Map.fetch(state.tools, name) do
      {:ok, %{params: params, code: code}} ->
        {args, ctx} = {normalize_args(args), lua_ctx(state)}
        run = fn -> Runtime.run_tool(params, code, args, ctx) end
        {:reply, contained(:run_tool, run, timeout, abort), state}

      :error ->
        {:reply,
         {:error, "no tool named #{inspect(name)}. Define it first or call lua_list_tools."},
         state}
    end
  end

  def handle_call({:get_tool, name}, _from, state) do
    {:reply, Map.get(state.tools, name), state}
  end

  def handle_call(:list_tools, _from, state) do
    tools =
      Enum.map(state.tools, fn {name, t} ->
        %{name: name, description: t.description, params: t.params}
      end)

    {:reply, tools, state}
  end

  def handle_call(:tools, _from, state), do: {:reply, state.tools, state}

  def handle_call({:set_namespaces, namespaces}, _from, state) do
    {:reply, :ok, %{state | namespaces: namespaces}}
  end

  def handle_call(:namespaces, _from, state), do: {:reply, state.namespaces, state}

  # `kv` is installed only when a store is configured, `web` only when web is
  # enabled, `git` only when repos are granted, and `fs` only when a root is set;
  # the granted namespaces are snapshotted into each eval. With none of them, the
  # run gets just `time` and `bytes`. Host-supplied `Epix.Lua.Api` extensions and
  # any resource-limit overrides ride along.
  defp lua_ctx(state),
    do: Map.take(state, [:store, :namespaces, :web, :git, :fs, :apis, :limits])

  defp normalize_params(nil), do: []
  defp normalize_params(params) when is_list(params), do: Enum.map(params, &to_string/1)

  # Params become Lua locals; a non-identifier would compile-fail at run time even
  # though it passed validation. Reject it up front so a defined tool is runnable.
  @param_pattern ~r/^[a-zA-Z_][a-zA-Z0-9_]*$/
  defp validate_param_names(params) do
    case Enum.find(params, &(not Regex.match?(@param_pattern, &1))) do
      nil -> :ok
      bad -> {:error, "invalid parameter name: #{inspect(bad)}"}
    end
  end

  defp normalize_args(nil), do: %{}
  defp normalize_args(args) when is_map(args), do: args
end
