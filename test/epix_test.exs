defmodule EpixTest do
  use ExUnit.Case

  alias Epix.Loop.Turn

  defp answering(text) do
    fn _ctx, _cfg, _rctx ->
      {:ok, %Turn{message: ReqLLM.Context.assistant(text), text: text, finish_reason: :stop}}
    end
  end

  describe "start_session/1" do
    test "starts a session that keeps its conversation across runs" do
      assert {:ok, session} = Epix.start_session(model_fun: answering("ok"))
      assert {:ok, "ok"} = Epix.Session.run(session, "one")
      assert {:ok, "ok"} = Epix.Session.run(session, "two")
      assert %{messages: 5} = Epix.Session.status(session)
    end
  end

  describe "run/2" do
    test "runs one prompt and stops the session and its sandbox" do
      test = self()

      # The run executes in a worker spawned by the session.
      model_fun = fn _ctx, _cfg, _rctx ->
        {:parent, session} = Process.info(self(), :parent)
        send(test, {:session, session, Epix.Session.sandbox(session)})
        {:ok, %Turn{message: ReqLLM.Context.assistant("42"), text: "42", finish_reason: :stop}}
      end

      assert {:ok, "42"} = Epix.run("What is 19 + 23?", model_fun: model_fun)

      # Nothing is left running: the session and the sandbox it started are gone.
      assert_received {:session, session, sandbox}
      refute Process.alive?(session)
      refute Process.alive?(sandbox)
    end

    test "stops the session even when the run raises" do
      model_fun = fn _ctx, _cfg, _rctx -> raise "provider exploded" end

      assert {:error, {:run_crashed, "provider exploded"}} =
               Epix.run("hi", model_fun: model_fun)
    end

    test "returns the start error when the session cannot start" do
      Process.flag(:trap_exit, true)
      # A persist directory that cannot be created fails the session's init.
      blocker =
        Path.join(System.tmp_dir!(), "epix-not-a-dir-#{System.unique_integer([:positive])}")

      File.write!(blocker, "")
      on_exit(fn -> File.rm(blocker) end)

      assert {:error, _reason} = Epix.run("hi", persist: blocker, model_fun: answering("x"))
    end
  end

  test "system prompt documents the Lua API surface" do
    prompt = Epix.SystemPrompt.build()
    assert prompt =~ "time.now()"
    assert prompt =~ "lua_define_tool"
  end

  test "the system prompt documents the kv API only when storage is enabled" do
    refute Epix.SystemPrompt.build(storage: false) =~ "kv.put"
    assert Epix.SystemPrompt.build(storage: true) =~ "kv.put"
  end

  test "the system prompt documents the web API only when search is enabled" do
    refute Epix.SystemPrompt.build(web: false) =~ "web.search"
    assert Epix.SystemPrompt.build(web: true) =~ "web.search"
  end

  test "tool specs expose the meta-tools, including list_namespaces" do
    names = Epix.Tools.specs() |> Enum.map(& &1.name) |> Enum.sort()

    assert names == [
             "list_namespaces",
             "lua_define_tool",
             "lua_eval",
             "lua_list_tools",
             "lua_run_tool"
           ]
  end
end
