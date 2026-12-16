defmodule Epix.SessionCrashTest do
  @moduledoc """
  What a persisted session keeps when it stops mid-run, and how it resumes: the
  conversation up to the step in flight, with tool calls left open answered as
  interrupted (an intent was logged) or not run. Also the supervisor that
  restarts sessions, and forks.
  """
  use ExUnit.Case, async: true

  alias Epix.{Session, SessionStore, SessionSupervisor}
  alias Epix.Loop.Turn
  alias ReqLLM.{Context, Message, ToolCall}

  @moduletag :tmp_dir
  # Killed sessions take their CubDB down with them, which logs; so does recovery.
  @moduletag :capture_log

  defmodule SlowApi do
    @behaviour Epix.Lua.Api
    @impl true
    def install(lua, test) do
      Lua.set!(lua, ["slow", "wait"], fn _args ->
        send(test, :lua_running)
        Process.sleep(30_000)
        [true]
      end)
    end

    @impl true
    def docs(_test), do: ""
  end

  defp call(id, code) do
    %ToolCall{
      id: id,
      type: "function",
      function: %{name: "lua_eval", arguments: Jason.encode!(%{code: code})}
    }
  end

  defp calling(calls),
    do: %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: calls},
      tool_calls: calls,
      finish_reason: :tool_calls
    }

  defp done, do: %Turn{message: Context.assistant("done"), text: "done", finish_reason: :stop}

  defp texts(messages) do
    for m <- messages do
      {m.role, Enum.map_join(m.content, "", &Map.get(&1, :text, ""))}
    end
  end

  # Starts a session unlinked from the test, so killing it does not kill the test.
  defp start_unlinked(opts) do
    {:ok, pid} = GenServer.start(Session, opts)
    pid
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # The killed session's CubDB is linked to it; wait until its directory is free.
  defp restart(opts) do
    Process.sleep(50)
    {:ok, pid} = Session.start_link(opts)
    pid
  end

  test "a session killed while a tool runs resumes with the call answered as interrupted",
       %{tmp_dir: dir} do
    model = fn _c, _cfg, _r -> {:ok, calling([call("c1", "return slow.wait()")])} end
    opts = [id: "crash", persist: dir, model_fun: model, apis: [{SlowApi, self()}]]
    session = start_unlinked(opts)

    spawn(fn -> Session.run(session, "do the slow thing") end)
    assert_receive :lua_running, 5_000
    %{run: %{pid: worker}} = :sys.get_state(session)
    kill(session)

    # The run's worker went with its session.
    Process.sleep(50)
    refute Process.alive?(worker)

    resumed = restart(Keyword.put(opts, :model_fun, fn _c, _cfg, _r -> {:ok, done()} end))

    assert [
             {:system, _},
             {:user, "do the slow thing"},
             {:assistant, ""},
             {:tool, "Interrupted: the session stopped while this tool was running." <> _}
           ] = texts(Session.context(resumed).messages)

    # The conversation is whole, so the next run goes through.
    assert {:ok, "done"} = Session.run(resumed, "go on")
  end

  test "a prompt the model had not answered yet survives", %{tmp_dir: dir} do
    test = self()

    model = fn _c, _cfg, _r ->
      send(test, :model_called)
      Process.sleep(30_000)
    end

    opts = [id: "prompt", persist: dir, model_fun: model]
    session = start_unlinked(opts)
    spawn(fn -> Session.run(session, "remember me") end)
    assert_receive :model_called, 5_000
    kill(session)

    resumed = restart(Keyword.put(opts, :model_fun, fn _c, _cfg, _r -> {:ok, done()} end))
    assert [{:system, _}, {:user, "remember me"}] = texts(Session.context(resumed).messages)
  end

  test "a call the log shows asked for but never started is answered as not run",
       %{tmp_dir: dir} do
    {:ok, db} = SessionStore.open(dir, "open")
    asked = calling([call("a", "return 1"), call("b", "return 2")]).message
    :ok = SessionStore.record(db, {:append, [Context.system("s"), Context.user("go"), asked]})
    :ok = SessionStore.record(db, {:intent, ["a"]})
    GenServer.stop(db)

    session = restart(id: "open", persist: dir, model_fun: fn _c, _cfg, _r -> {:ok, done()} end)

    assert [_system, _user, _asked, {:tool, a}, {:tool, b}] =
             texts(Session.context(session).messages)

    assert a =~ "Interrupted"
    assert b == "Not run: the session stopped before this tool ran."

    # The answers are in the log too.
    GenServer.stop(session)
    {:ok, db} = SessionStore.open(dir, "open")
    assert SessionStore.interrupted(db) == []
    GenServer.stop(db)
  end

  test "a run's steps are in the log as they happen", %{tmp_dir: dir} do
    {:ok, turns} = Agent.start_link(fn -> [calling([call("c1", "return 1")]), done()] end)

    model = fn _c, _cfg, _r ->
      {:ok, Agent.get_and_update(turns, fn [t | rest] -> {t, rest} end)}
    end

    session = restart(id: "steps", persist: dir, model_fun: model)

    assert {:ok, "done"} = Session.run(session, "hi")
    GenServer.stop(session)

    {:ok, db} = SessionStore.open(dir, "steps")
    kinds = for {_seq, {kind, _}} <- SessionStore.ops(db), do: kind
    # The new session's system prompt, then the prompt, the call, its intent, the
    # result, the answer.
    assert kinds == [:replace, :append, :append, :intent, :append, :append]
    GenServer.stop(db)
  end

  describe "SessionSupervisor" do
    setup do
      name = Module.concat(__MODULE__, "Sup#{System.unique_integer([:positive])}")
      start_supervised!({SessionSupervisor, name: name})
      %{sup: name}
    end

    test "starts sessions by id, finds them, and stops them for good", %{sup: sup, tmp_dir: dir} do
      opts = [id: "s1", persist: dir, model_fun: fn _c, _cfg, _r -> {:ok, done()} end]
      {:ok, pid} = SessionSupervisor.start_session(sup, opts)

      assert SessionSupervisor.lookup(sup, "s1") == pid
      assert SessionSupervisor.ids(sup) == ["s1"]
      assert {:error, {:already_started, ^pid}} = SessionSupervisor.start_session(sup, opts)

      assert :ok = SessionSupervisor.stop_session(sup, "s1")
      assert SessionSupervisor.lookup(sup, "s1") == nil
      assert SessionSupervisor.stop_session(sup, "s1") == {:error, :not_found}
    end

    test "restarts a crashed session, which resumes its conversation", %{sup: sup, tmp_dir: dir} do
      opts = [id: "s2", persist: dir, model_fun: fn _c, _cfg, _r -> {:ok, done()} end]
      {:ok, pid} = SessionSupervisor.start_session(sup, opts)
      assert {:ok, "done"} = Session.run(pid, "before the crash")

      kill(pid)
      Process.sleep(100)

      restarted = SessionSupervisor.lookup(sup, "s2")
      assert is_pid(restarted) and restarted != pid

      assert [{:system, _}, {:user, "before the crash"}, {:assistant, "done"}] =
               texts(Session.context(restarted).messages)
    end
  end

  describe "fork/2" do
    test "copies a persisted session under a new id, which resumes on its own", %{tmp_dir: dir} do
      model = fn _c, _cfg, _r -> {:ok, done()} end
      session = restart(id: "trunk", persist: dir, model_fun: model)
      assert {:ok, "done"} = Session.run(session, "shared history")

      assert :ok = Session.fork(session, "branch")
      assert Session.fork(session, "branch") == {:error, :exists}

      branch = restart(id: "branch", persist: dir, model_fun: model)
      assert Session.context(branch).messages == Session.context(session).messages

      assert {:ok, "done"} = Session.run(branch, "only on the branch")

      refute texts(Session.context(session).messages)
             |> Enum.any?(&(&1 == {:user, "only on the branch"}))
    end

    test "needs :persist" do
      session = restart(model_fun: fn _c, _cfg, _r -> {:ok, done()} end)
      assert Session.fork(session, "x") == {:error, :not_persisted}
    end
  end
end
