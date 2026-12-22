defmodule Epix.Session do
  @moduledoc """
  Stateful shell around the pure loop: the imperative boundary.

  Owns the Lua sandbox and the running conversation context, and assembles the
  real effects (the model call via the configured `Epix.Backend` and tool
  dispatch into the sandbox) that
  `Epix.Runner` drives. A plain `GenServer`, exposing `context/1`, `sandbox/1`, and
  the storage-namespace controls. This is the seam where a `Solve` controller could
  project richer session state to a frontend.

  The run executes off the GenServer call path (in a monitored worker, replying
  via `GenServer.reply` when done), so the Session stays responsive during a run:
  `cancel/1`, `steer/2`, `set_namespaces/2`, and `context/1` are answerable mid-run.

  ## Crashes

  A session with `:persist` writes its conversation to its log
  (`Epix.SessionStore`) as a run goes: the prompt before the model is called,
  each reply, an intent before tools run, and their results. A session that
  crashes, or a node that goes down, loses at most the step in flight. When it
  is started again with the same `:id` and `:persist`, it resumes from the log.
  Tool calls the log shows unanswered get an answer: "interrupted" when an
  intent was logged (the tool may or may not have taken effect, so the model
  should check), "not run" when not. `Epix.SessionSupervisor` restarts a
  crashed session this way. A run's worker dies with its session.
  """

  use GenServer, restart: :transient

  alias Epix.{
    Abort,
    Compaction,
    Event,
    Git,
    Loop,
    Runner,
    SessionStore,
    SystemPrompt,
    Tools
  }

  alias Epix.Loop.Config
  alias Epix.Lua.{Api, FsApi, GitApi, McpApi, Sandbox}
  alias Epix.Mcp.Client, as: McpClient
  alias Epix.Runner.Ctx
  alias ReqLLM.Context

  require Logger

  # The model backend used when a caller passes neither :backend nor :model_fun.
  @default_backend Epix.Backend.ReqLLM

  @type t :: GenServer.server()

  # --- client API ---

  @doc """
  Starts a session.

  Configuration is explicit — the session reads no global/application env. Pass
  `:model` (a `ReqLLM` model; required to talk to a provider) and `:api_key`
  directly, or splat `Epix.Model.from_env/0` to source them from `EPIX_*` env in
  a dev tool or test. (Tests inject `:model_fun` instead and need neither.)

  To run inference somewhere other than req_llm, pass `:backend` — an
  `Epix.Backend` module (default `Epix.Backend.ReqLLM`). The backend interprets
  `:model`, so a local backend may take an on-device model handle rather than a
  `ReqLLM` model.

  Options: `:model`, `:backend`, `:api_key`, `:sandbox` (reuse one), `:store` (an `Epix.Store`
  to enable the Lua `kv` API), `:namespaces` (the storage namespaces this agent
  may access, default `[]`), `:web` (enable the Lua `web` API — search and clean
  page fetch — by passing a keyword list of `Epix.Kagi` options, e.g.
  `Epix.Kagi.from_env()` or `[api_key: key]`), `:git` (enable the Lua `git` API by
  passing a list of repo grants, each `%{name:, dir:, writable:}` — see
  `Epix.Lua.GitApi`), `:fs` (enable the Lua `fs` API — a virtual filesystem, one
  bare repo per namespace under a root dir — by passing the root path, e.g.
  `fs: "/var/epix/fs"`; see `Epix.Lua.FsApi`). Both `:git` and `:fs` are backed by
  the `git` executable and are disabled with a warning when the host has none.
  `:apis` (host-supplied Lua API tables, a list of `{module, arg}` implementing
  `Epix.Lua.Api`; installed into every Lua run and documented in the default
  system prompt). `:lua_limits` (overrides for the per-run Lua resource limits,
  e.g. `[max_instructions: 5_000_000]`; see `Epix.Lua.Runtime.limits/0`).
  `:id` (the session id, default a
  fresh UUID), `:persist` (a base directory; the session is saved to its **own**
  CubDB at `<dir>/<id>` — a separate backend from any kv `:store` — after each run
  and capability change, and is resumed from there if it already exists),
  `:max_steps`, `:terminal_tools` (tools that end the run once they have run:
  `run/3` returns the tool's result and the model is not called again to comment on
  it. A list of names, or `:all` for headless one-shot use; default `[]`. Name only
  the acting tools if the model must read something first), `:temperature`,
  `:max_tokens` and `:context_window` (default: from the model's catalog limits,
  see `Epix.Loop.Config`), `:max_tool_result_bytes` (a longer tool result reaches the model
  clipped to its head and tail, default 50_000),
  `:receive_timeout` (per-request HTTP timeout, ms, default 60_000), `:verbose`,
  `:mcp` (MCP servers whose tools the model calls from Lua as
  `mcp.<server>.<tool>(args)`: a list or map of `{name, server}`, with `server`
  an `Epix.Mcp.Client` transport such as `{:stdio, "npx", ["-y", "pkg"]}` or
  `{:http, url, headers: [...]}`, which the session starts and stops, or the pid
  or name of a client the host runs; needs the session's own sandbox),
  `:system_prompt`, `:api_docs` (`:full`, the default, puts every Lua table's
  docs in the system prompt; `:index` only a line per table, the model reading
  the rest with `api("name")`), `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Sends a user prompt and runs the loop to completion.

  The caller blocks until the run finishes, but the run executes off the GenServer
  call path, so `cancel/1` and `steer/2` (and `context/1`) are answerable mid-run
  from another process. Only one run at a time; a second returns `{:error, :busy}`.

  Options: `:emit` (`Epix.Event.emit`) plus any `Epix.Runner` hook options. The
  Session owns the `:abort`/`:steering` machinery, so those are driven via
  `cancel/1`/`steer/2`, not options.

  Returns `{:ok, text}` for an answer, and `{:error, {:max_steps, steps}}` when the
  run hit the step limit before the model answered (the calls it asked for last
  are answered "not run", so the session can go on).

  With `details: true` a run that did not fail returns `{:ok, %{text: text,
  stop_reason: reason, steps: n}}`, so a caller can tell an answer (`:stop`) from a
  run that hit the step limit (`:max_steps`, then not an error), a terminal tool
  (`:terminal_tool`) or the output limit (`:length`).
  """
  @spec run(t(), String.t(), keyword()) ::
          Loop.result()
          | {:ok, %{text: String.t() | nil, stop_reason: atom() | nil, steps: non_neg_integer()}}
          | {:error, {:max_steps, pos_integer()}}
          | {:error, :busy}
  def run(session, prompt, opts \\ []),
    do: GenServer.call(session, {:run, prompt, opts}, :infinity)

  @doc "Cancels the in-flight run, if any. Returns `:ok` or `{:error, :idle}`."
  @spec cancel(t()) :: :ok | {:error, :idle}
  def cancel(session), do: GenServer.call(session, :cancel)

  @doc """
  Injects a user message into the in-flight run before its next model call. One
  the run does not get to (it ended first, or failed or was cancelled) is kept and
  sent ahead of the next run's prompt.
  """
  @spec steer(t(), String.t()) :: :ok | {:error, :idle}
  def steer(session, message), do: GenServer.call(session, {:steer, message})

  @doc "Returns the current conversation context."
  @spec context(t()) :: Context.t()
  def context(session), do: GenServer.call(session, :context)

  @doc "Returns the session's Lua sandbox pid."
  @spec sandbox(t()) :: pid()
  def sandbox(session), do: GenServer.call(session, :sandbox)

  @doc "Replaces the storage namespaces this agent's Lua may access (effective immediately)."
  @spec set_namespaces(t(), [String.t()]) :: :ok
  def set_namespaces(session, namespaces),
    do: GenServer.call(session, {:set_namespaces, namespaces})

  @doc "Returns the storage namespaces currently accessible to the agent."
  @spec namespaces(t()) :: [String.t()]
  def namespaces(session), do: GenServer.call(session, :namespaces)

  @doc """
  Clears the conversation back to a fresh start (keeping the system prompt, the
  sandbox, and storage). Refused while a run is in progress.
  """
  @spec reset(t()) :: :ok | {:error, :busy}
  def reset(session), do: GenServer.call(session, :reset)

  @doc "Reports session state: `running?`, the model id, accessible namespaces, and message count."
  @spec status(t()) :: %{
          running: boolean(),
          model: term(),
          namespaces: [String.t()],
          messages: non_neg_integer(),
          queued: non_neg_integer()
        }
  def status(session), do: GenServer.call(session, :status)

  @doc "Returns the session id (the key it persists/resumes under)."
  @spec id(t()) :: String.t()
  def id(session), do: GenServer.call(session, :id)

  @doc """
  Copies this session's conversation and grants to a new persisted session
  `new_id` (`Epix.SessionStore.fork/4`), which `start_link(id: new_id, persist:
  dir)` then resumes. The two share their kv and fs namespaces. Needs `:persist`.
  """
  @spec fork(t(), String.t()) :: :ok | {:error, :not_persisted | :exists}
  def fork(session, new_id), do: GenServer.call(session, {:fork, new_id})

  @doc "Forces a save of the session now (no-op unless `:persist` was given)."
  @spec save(t()) :: :ok
  def save(session), do: GenServer.call(session, :save)

  # --- server ---

  @impl true
  def init(opts) do
    id = opts[:id] || generate_id()
    opts = with_mcp(opts)
    # A sandbox passed in belongs to the caller; one started here is ours to stop.
    owns_sandbox = opts[:sandbox] == nil
    sandbox = opts[:sandbox] || start_sandbox!(opts)

    caps = capabilities(opts)

    system =
      opts[:system_prompt] ||
        SystemPrompt.build(
          storage: opts[:store] != nil,
          web: is_list(opts[:web]),
          git: caps.git,
          fs: caps.fs,
          apis: Api.normalize(opts[:apis]),
          api_docs: Keyword.get(opts, :api_docs, :full)
        )

    # The session's own storage backend (its own CubDB), separate from any kv.
    session_db = open_session_db(opts[:persist], id)

    state = %{
      id: id,
      session_db: session_db,
      persist_dir: opts[:persist],
      sandbox: sandbox,
      owns_sandbox: owns_sandbox,
      context: restore_or_new(session_db, sandbox, system),
      config: build_config(opts),
      verbose: opts[:verbose] || false,
      # The model backend (an `Epix.Backend` module); default req_llm. A custom
      # backend (e.g. an on-device model) is selected here.
      backend: opts[:backend] || @default_backend,
      # Effect overrides (advanced/testing): a custom model_fun/tool_fun replaces
      # the backend/sandbox effects, making the orchestration testable offline.
      model_fun: opts[:model_fun],
      tool_fun: opts[:tool_fun],
      run: nil,
      # Steering a run did not get to, sent ahead of the next run's prompt.
      queued: []
    }

    # A resumed conversation may have changed (a new system prompt, interrupted
    # calls answered): write that down before anything else happens.
    persist(state)
    {:ok, state}
  end

  # A normal stop does not take linked processes down with it, so stop what the
  # session started: an in-flight run, its own sandbox, and its session db. The
  # sandbox is shut down rather than asked to stop, so a long Lua run (a slow web
  # request, say) cannot hold up the stop.
  @impl true
  def terminate(_reason, state) do
    if state.run do
      Process.exit(state.run.pid, :kill)
      shutdown_linked(state.run.steer)
    end

    if is_pid(state.session_db), do: CubDB.stop(state.session_db)
    if state.owns_sandbox, do: shutdown_linked(state.sandbox)
    :ok
  end

  defp shutdown_linked(pid) do
    Process.unlink(pid)
    Process.exit(pid, :shutdown)
  end

  # MCP servers become the `mcp` Lua table (`Epix.Lua.McpApi`). A transport is
  # started here, as a client linked to the session, which it stops with; a pid
  # or name is a client the host runs.
  defp with_mcp(opts) do
    case opts[:mcp] do
      servers when servers in [nil, [], %{}] ->
        opts

      servers ->
        clients = for {name, spec} <- servers, do: {to_string(name), mcp_client(spec)}
        api = {McpApi, %{servers: clients}}
        Keyword.put(opts, :apis, Api.normalize(opts[:apis]) ++ [api])
    end
  end

  defp mcp_client(transport) when is_tuple(transport) and elem(transport, 0) in [:stdio, :http] do
    {:ok, client} = McpClient.start_link(transport: transport)
    client
  end

  defp mcp_client(client), do: client

  # Both `git` and `fs` are backed by the `git` executable, so each is enabled only
  # when it is configured *and* git is on PATH. A grant on a host without `git` is
  # almost certainly a misconfigured deployment, so warn (once, at start) and
  # disable the capability rather than failing to start.
  defp capabilities(opts) do
    git = GitApi.normalize(opts[:git]) != nil
    fs = FsApi.normalize(opts[:fs]) != nil
    available = Git.available?()

    if (git or fs) and not available do
      Logger.warning(
        "Epix.Session: git/fs capabilities were configured but no `git` executable " <>
          "was found on PATH; they are disabled for this session."
      )
    end

    %{git: git and available, fs: fs and available}
  end

  defp open_session_db(nil, _id), do: nil

  defp open_session_db(base_dir, id) do
    {:ok, db} = SessionStore.open(base_dir, id)
    db
  end

  # A new session starts with just the system prompt. A persisted one is resumed
  # from its own backend: its saved conversation is restored, its granted
  # namespaces re-applied (the kv data those namespaces hold persists separately)
  # and the Lua tools it defined defined again. The system prompt is the one built
  # for this start, since it describes the capabilities the session now has.
  defp restore_or_new(nil, _sandbox, system), do: Context.new([Context.system(system)])

  defp restore_or_new(db, sandbox, system) do
    case SessionStore.load(db) do
      nil ->
        Context.new([Context.system(system)])

      record ->
        if record.namespaces != [], do: Sandbox.set_namespaces(sandbox, record.namespaces)
        restore_tools(sandbox, Map.get(record, :tools, %{}))

        record.messages
        |> with_system(system)
        |> answer_unanswered(SessionStore.interrupted(db))
        |> Context.new()
    end
  end

  @interrupted "Interrupted: the session stopped while this tool was running. It may or " <>
                 "may not have taken effect; check before running it again."
  @not_run "Not run: the session stopped before this tool ran."

  # A conversation the log left with tool calls unanswered (the session stopped
  # mid-step) is made whole, as providers require, and the model is told which
  # calls may have run.
  # Only the last assistant message can be left so: results follow their call
  # directly, so only one followed by nothing but tool results is considered.
  defp answer_unanswered(messages, interrupted) do
    {tail, _rest} =
      messages |> Enum.reverse() |> Enum.split_while(&(&1.role == :tool))

    answered = MapSet.new(for %{tool_call_id: id} <- tail, do: id)

    calls =
      case Enum.at(messages, -(length(tail) + 1)) do
        %{role: :assistant, tool_calls: [_ | _] = calls} ->
          for call <- calls, not MapSet.member?(answered, call.id), do: call.id

        _other ->
          []
      end

    if calls != [] do
      Logger.warning("Epix.Session: answered #{length(calls)} tool call(s) a stop left open")
    end

    messages ++
      for id <- calls do
        Context.tool_result(id, if(id in interrupted, do: @interrupted, else: @not_run))
      end
  end

  defp with_system([%{role: :system} | rest], system), do: [Context.system(system) | rest]
  defp with_system(messages, system), do: [Context.system(system) | messages]

  defp restore_tools(_sandbox, tools) when map_size(tools) == 0, do: :ok

  defp restore_tools(sandbox, tools) do
    with {:error, names} <- Sandbox.put_tools(sandbox, tools) do
      Logger.warning("Epix.Session: saved Lua tools no longer compile: #{Enum.join(names, ", ")}")
    end
  end

  # Numeric/threshold defaults come from the Config struct, and the context window
  # and reply budget from the model's catalog limits (Config.resolve/1); opts
  # override them.
  # The model and api_key are NOT defaulted here: a session reads no global
  # configuration, so the caller passes them explicitly (a dev tool or test can
  # source them from the environment via `Epix.Model.from_env/0`). We only supply
  # the built-in tool set and override tool_execution to :sequential, because the
  # Lua tools share the sandbox registry (define then run); callers can opt into
  # :parallel.
  defp build_config(opts) do
    opts
    |> Keyword.put_new_lazy(:tools, &Tools.specs/0)
    |> Keyword.put_new(:tool_execution, :sequential)
    |> then(&struct(Config, &1))
    |> Config.resolve()
  end

  defp model_id(model) when is_struct(model), do: Map.get(model, :id)
  defp model_id(_model), do: nil

  @doc "Generates a random session id (UUID v4)."
  @spec generate_id() :: String.t()
  def generate_id() do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e])
    |> IO.iodata_to_binary()
  end

  defp persist(%{session_db: nil}), do: :ok

  defp persist(%{session_db: db, context: context, sandbox: sandbox}) do
    SessionStore.save(db, %{
      messages: context.messages,
      namespaces: Sandbox.namespaces(sandbox),
      tools: Sandbox.tools(sandbox),
      updated_at: System.os_time(:second)
    })
  end

  @impl true
  def handle_call({:run, _prompt, _opts}, _from, %{run: run} = state) when run != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:run, prompt, opts}, from, %{config: config} = state) do
    context =
      Enum.reduce(state.queued ++ [prompt], state.context, &Context.append(&2, Context.user(&1)))

    loop_state = Loop.init(context, config)
    abort = Abort.new()
    {:ok, steer} = Agent.start_link(fn -> [] end)
    session = self()

    model_fun = state.model_fun || backend_model_fun(state.backend)
    tool_fun = state.tool_fun || tool_fun(state.sandbox)
    run_opts = run_opts(state, config, opts, abort, steer, model_fun)

    {pid, ref} =
      spawn_monitor(fn ->
        {result, final} = safe_run(loop_state, model_fun, tool_fun, run_opts)
        send(session, {:run_done, result, final})
      end)

    reap_with_session(pid, abort)

    details = Keyword.get(opts, :details, false)
    run = %{from: from, pid: pid, ref: ref, abort: abort, steer: steer, details: details}
    {:noreply, %{state | run: run, queued: []}}
  end

  def handle_call(:cancel, _from, %{run: nil} = state), do: {:reply, {:error, :idle}, state}

  def handle_call(:cancel, _from, %{run: run} = state) do
    Abort.cancel(run.abort)
    {:reply, :ok, state}
  end

  def handle_call({:steer, _message}, _from, %{run: nil} = state) do
    {:reply, {:error, :idle}, state}
  end

  def handle_call({:steer, message}, _from, %{run: run} = state) do
    Agent.update(run.steer, &(&1 ++ [message]))
    {:reply, :ok, state}
  end

  def handle_call(:context, _from, state), do: {:reply, state.context, state}
  def handle_call(:sandbox, _from, state), do: {:reply, state.sandbox, state}

  def handle_call({:set_namespaces, namespaces}, _from, state) do
    reply = Sandbox.set_namespaces(state.sandbox, namespaces)
    persist(state)
    {:reply, reply, state}
  end

  def handle_call(:namespaces, _from, state) do
    {:reply, Sandbox.namespaces(state.sandbox), state}
  end

  def handle_call(:reset, _from, %{run: run} = state) when run != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call(:reset, _from, state) do
    [system | _rest] = state.context.messages
    state = %{state | context: Context.new([system]), queued: []}
    persist(state)
    {:reply, :ok, state}
  end

  def handle_call(:id, _from, state), do: {:reply, state.id, state}

  def handle_call({:fork, _new_id}, _from, %{session_db: nil} = state),
    do: {:reply, {:error, :not_persisted}, state}

  def handle_call({:fork, new_id}, _from, state) do
    persist(state)
    reply = SessionStore.fork(state.persist_dir, {:db, state.session_db, state.id}, new_id)
    {:reply, reply, state}
  end

  def handle_call(:save, _from, state) do
    persist(state)
    {:reply, :ok, state}
  end

  def handle_call(:status, _from, state) do
    status = %{
      running: state.run != nil,
      model: model_id(state.config.model),
      namespaces: Sandbox.namespaces(state.sandbox),
      messages: length(state.context.messages),
      queued: length(state.queued)
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info({:run_done, result, final}, %{run: run} = state) when run != nil do
    leftover = take_steering(run)
    GenServer.reply(run.from, reply(result, final, run.details))
    Process.demonitor(run.ref, [:flush])
    state = %{state | context: final.context, run: nil, queued: state.queued ++ leftover}
    persist(state)
    {:noreply, state}
  end

  # The run process crashed before reporting (safe_run should prevent this).
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{run: %{ref: ref} = run} = state) do
    leftover = take_steering(run)
    GenServer.reply(run.from, {:error, {:run_crashed, reason}})
    {:noreply, %{state | run: nil, queued: state.queued ++ leftover}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Steering accepted after the run's last look at it (or by a run that failed or
  # was cancelled, which stops looking) is kept for the next run, not dropped.
  defp take_steering(run) do
    leftover = Agent.get(run.steer, & &1)
    Agent.stop(run.steer)
    leftover
  end

  defp reply({:ok, text}, final, true),
    do: {:ok, %{text: text, stop_reason: final.stop_reason, steps: final.step}}

  defp reply({:ok, _text}, %{stop_reason: :max_steps, step: steps}, false),
    do: {:error, {:max_steps, steps}}

  defp reply(result, _final, _details), do: result

  # The Session owns abort + steering so cancel/2 and steer/2 work; the caller's
  # other hook options pass through.
  defp run_opts(state, config, opts, abort, steer, model_fun) do
    checkpoint(state) ++
      [
        verbose: state.verbose,
        abort: abort,
        steering: fn -> Agent.get_and_update(steer, &{&1, []}) end,
        compaction: Keyword.get(opts, :compaction, compaction_fun(model_fun, config, abort)),
        telemetry_metadata: Map.merge(%{session_id: state.id}, opts[:telemetry_metadata] || %{})
      ] ++
      Keyword.take(opts, [
        :emit,
        :follow_up,
        :transform_context,
        :before_tool_call,
        :after_tool_call,
        :prepare_next_turn,
        :finish_turn
      ])
  end

  # A persisted session logs each change to the conversation as the run makes it.
  defp checkpoint(%{session_db: nil}), do: []

  defp checkpoint(%{session_db: db, context: context}) do
    [
      checkpoint: fn op -> SessionStore.record(db, op) end,
      checkpoint_base: context.messages
    ]
  end

  # The run worker is monitored, not linked, so a session that crashes would
  # leave it running tools for no one. A small process watches both and stops
  # the worker (and its Lua, through the abort token) if the session goes.
  defp reap_with_session(worker, abort) do
    session = self()

    spawn(fn ->
      session_ref = Process.monitor(session)
      worker_ref = Process.monitor(worker)

      receive do
        {:DOWN, ^session_ref, :process, _, _} ->
          Abort.cancel(abort)
          Process.exit(worker, :kill)

        {:DOWN, ^worker_ref, :process, _, _} ->
          :ok
      end
    end)
  end

  # Contain a crashing run (e.g. a raising hook outside tool dispatch) so it
  # returns an error and the session keeps its conversation rather than dying.
  defp safe_run(loop_state, model_fun, tool_fun, run_opts) do
    Runner.run(loop_state, model_fun, tool_fun, run_opts)
  rescue
    exception -> {{:error, {:run_crashed, Exception.message(exception)}}, loop_state}
  catch
    kind, reason -> {{:error, {:run_crashed, {kind, reason}}}, loop_state}
  end

  # --- effects (the imperative boundary) ---

  # The model effect is the configured backend's `call/3`, wrapped as a plain
  # function to match the Runner's model_fun contract. Tests override this
  # wholesale with :model_fun.
  defp backend_model_fun(backend) do
    fn context, %Config{} = cfg, rctx -> backend.call(context, cfg, rctx) end
  end

  defp tool_fun(sandbox) do
    fn call, rctx ->
      name = call.function.name

      case parse_args(call.function.arguments) do
        {:ok, args} -> run_tool_call(name, args, sandbox, rctx)
        {:error, reason} -> "ERROR: #{reason}. Send the call again with a valid JSON object."
      end
    end
  end

  defp run_tool_call(name, args, sandbox, rctx) do
    code = lua_code(name, args, sandbox)

    # Emit the Lua source about to be compiled/run *before* dispatch, so it is
    # visible even if the code errors or hangs.
    if code, do: rctx.emit.({:lua_call, %{tool: name, code: code}})

    result = Tools.dispatch(name, args, sandbox, rctx.abort)

    body =
      case result do
        {:ok, text} -> text
        {:error, message} -> "ERROR: #{message}"
      end

    # Emit the return value and whether it ran cleanly, so a failing Lua run is
    # obvious rather than buried in the tool result text.
    if code do
      rctx.emit.(
        {:lua_result, %{tool: name, code: code, result: body, ok: match?({:ok, _}, result)}}
      )
    end

    body
  end

  # The Lua source a Lua tool call will compile/run, or nil for a non-Lua tool.
  # For run_tool the body is stored in the sandbox; for eval/define it is in the
  # call arguments.
  defp lua_code("lua_eval", %{"code" => code}, _sandbox) when is_binary(code), do: code
  defp lua_code("lua_define_tool", %{"code" => code}, _sandbox) when is_binary(code), do: code

  defp lua_code("lua_run_tool", %{"name" => name}, sandbox) when is_binary(name) do
    case Sandbox.get_tool(sandbox, name) do
      %{code: code} -> code
      _ -> nil
    end
  end

  defp lua_code(_name, _args, _sandbox), do: nil

  # Compaction is the pure `Epix.Compaction` strategy with a model-backed
  # summarizer injected. The summary runs through the same backend as the agent
  # (via model_fun), so a non-req_llm backend summarizes with its own model too.
  defp compaction_fun(model_fun, config, abort) do
    Compaction.strategy(fn old -> summarize(model_fun, config, abort, old) end,
      keep_tokens: Config.compaction_keep_tokens(config)
    )
  end

  # The summary gets its own output budget (Config.summary_max_tokens/1), and one
  # cut off by it, or empty, fails the compaction rather than replacing history
  # with half a summary: the runner then keeps the context as it was.
  defp summarize(model_fun, config, abort, messages) do
    summary_tokens = Config.summary_max_tokens(config)

    transcript =
      messages
      |> Compaction.serialize()
      |> cap_transcript(transcript_chars(config, summary_tokens))

    prompt =
      "Summarize this conversation transcript concisely, preserving key facts, " <>
        "decisions, tool calls and their results, and open tasks:\n\n" <> transcript

    ctx = %Ctx{emit: Event.noop(), abort: abort}
    summary_config = %{config | tools: [], max_tokens: summary_tokens}

    case model_fun.(Context.new([Context.user(prompt)]), summary_config, ctx) do
      {:ok, %{finish_reason: :length}} -> {:error, :summary_truncated}
      {:ok, %{text: text}} when is_binary(text) and text != "" -> {:ok, text}
      {:ok, _turn} -> {:error, :empty_summary}
      {:error, reason} -> {:error, reason}
    end
  end

  # The summarizer's request must itself fit the window it is making room in:
  # what the summary and the instructions leave, at a conservative 3 characters
  # per token.
  defp transcript_chars(config, summary_tokens),
    do: max((Config.context_window(config) - summary_tokens - 500) * 3, 2_000)

  # Keeps the most recent part of a transcript too long for the summarizer.
  defp cap_transcript(text, max_chars) do
    if String.length(text) > max_chars do
      "...(earlier content elided)...\n" <> String.slice(text, -max_chars, max_chars)
    else
      text
    end
  end

  @doc false
  # Tool arguments arrive as a JSON string (a backend may hand over a map). No
  # arguments is an empty object. Almost-JSON (a raw newline in a Lua string, a
  # stray backslash) is repaired (`Epix.JsonRepair`); anything still not a JSON
  # object is an error the model is told about, with what it sent, since running
  # the tool with no arguments would only report a missing argument it did send.
  @spec parse_args(String.t() | map() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse_args(args) when is_map(args), do: {:ok, args}
  def parse_args(json) when json in [nil, ""], do: {:ok, %{}}

  def parse_args(json) when is_binary(json) do
    case Epix.JsonRepair.decode(json) do
      {:ok, %{} = map} ->
        {:ok, map}

      {:ok, %{} = map, :repaired} ->
        {:ok, map}

      {:error, error} ->
        {:error,
         "the arguments are not valid JSON (#{Exception.message(error)}). " <>
           "Received: #{excerpt(json)}"}

      _not_an_object ->
        {:error, "the arguments are JSON but not an object"}
    end
  end

  defp excerpt(text) when byte_size(text) <= 300, do: text
  defp excerpt(text), do: String.slice(text, 0, 300) <> "…"

  defp start_sandbox!(opts) do
    {:ok, pid} =
      Sandbox.start_link(
        store: opts[:store],
        namespaces: opts[:namespaces] || [],
        web: opts[:web],
        git: opts[:git],
        fs: opts[:fs],
        apis: opts[:apis],
        limits: opts[:lua_limits]
      )

    pid
  end
end
