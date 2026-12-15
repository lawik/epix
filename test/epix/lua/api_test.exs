defmodule Epix.Lua.ApiTest do
  use ExUnit.Case, async: true

  alias Epix.Lua.{Api, Sandbox}

  defmodule CounterApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, %{agent: agent, step: step}) do
      lua
      |> Lua.set!(["counter", "bump"], fn _args, lua ->
        {[Agent.get_and_update(agent, &{&1 + step, &1 + step})], lua}
      end)
      |> Lua.set!(["counter", "fail"], fn _args, _lua ->
        raise Lua.RuntimeException, "counter is broken"
      end)
    end

    @impl true
    def docs(%{step: step}), do: "- `counter.bump()` — add #{step} and return the total."
  end

  # Needs no configuration, so it can be listed as a bare module.
  defmodule PingApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, nil),
      do: Lua.set!(lua, ["ping", "pong"], fn _args, lua -> {["pong"], lua} end)

    @impl true
    def docs(nil), do: "- `ping.pong()` — answer \"pong\".\n\n"
  end

  # Replaces `ping.pong` and adds to the built-in `bytes` table.
  defmodule LoudApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, word) do
      lua
      |> Lua.set!(["ping", "pong"], fn _args, lua -> {[word], lua} end)
      |> Lua.set!(["bytes", "shout"], fn [text], lua -> {[String.upcase(text)], lua} end)
    end

    @impl true
    def docs(_word), do: ""
  end

  setup do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    %{apis: [{CounterApi, %{agent: agent, step: 5}}], agent: agent}
  end

  test "an extension's table is callable from eval and from defined tools", %{apis: apis} do
    {:ok, sandbox} = Sandbox.start_link(apis: apis)

    assert {:ok, "5"} = Sandbox.eval(sandbox, "return counter.bump()")
    assert :ok = Sandbox.define_tool(sandbox, "bump", "bump it", [], "return counter.bump()")
    assert {:ok, "10"} = Sandbox.run_tool(sandbox, "bump", %{})
  end

  test "a Lua error raised by an extension reaches the model", %{apis: apis} do
    {:ok, sandbox} = Sandbox.start_link(apis: apis)
    assert {:error, message} = Sandbox.eval(sandbox, "return counter.fail()")
    assert message =~ "counter is broken"
  end

  test "without extensions the table does not exist" do
    {:ok, sandbox} = Sandbox.start_link([])
    assert {:error, _} = Sandbox.eval(sandbox, "return counter.bump()")
  end

  test "the default system prompt documents extensions", %{apis: apis} do
    prompt = Epix.SystemPrompt.build(apis: apis)
    assert prompt =~ "counter.bump()"
    refute Epix.SystemPrompt.build() =~ "The host also provides"
  end

  test "a session passes extensions to its sandbox", %{apis: apis, agent: agent} do
    {:ok, session} =
      Epix.Session.start_link(apis: apis, model_fun: fn _, _, _ -> {:error, :unused} end)

    sandbox = Epix.Session.sandbox(session)
    assert {:ok, "5"} = Sandbox.eval(sandbox, "return counter.bump()")
    assert Agent.get(agent, & &1) == 5
    [system | _] = Epix.Session.context(session).messages
    assert hd(system.content).text =~ "counter.bump()"
  end

  describe "normalize/1" do
    test "nil means no extensions" do
      assert Api.normalize(nil) == []
    end

    test "a bare module gets a nil arg, and the order is kept" do
      assert Api.normalize([PingApi, {LoudApi, "PONG"}, {CounterApi, %{step: 1}}]) ==
               [{PingApi, nil}, {LoudApi, "PONG"}, {CounterApi, %{step: 1}}]
    end
  end

  test "a sandbox accepts an extension given as a bare module" do
    {:ok, sandbox} = Sandbox.start_link(apis: [PingApi])
    assert {:ok, ~s("pong")} = Sandbox.eval(sandbox, "return ping.pong()")
  end

  describe "install_all/2" do
    test "installs extensions in order, so a later one can replace an earlier one's function" do
      {:ok, loud_last} = Sandbox.start_link(apis: [PingApi, {LoudApi, "PONG"}])
      assert {:ok, ~s("PONG")} = Sandbox.eval(loud_last, "return ping.pong()")

      {:ok, ping_last} = Sandbox.start_link(apis: [{LoudApi, "PONG"}, PingApi])
      assert {:ok, ~s("pong")} = Sandbox.eval(ping_last, "return ping.pong()")
    end

    test "runs after the built-in tables, so an extension can add to them" do
      {:ok, sandbox} = Sandbox.start_link(apis: [{LoudApi, "PONG"}])

      assert {:ok, ~s(["HI", "6869"])} =
               Sandbox.eval(sandbox, ~s|return bytes.shout("hi"), bytes.hex("hi")|)
    end
  end

  describe "docs/1" do
    test "joins each extension's docs in order, trimming trailing blank lines", %{apis: apis} do
      assert Api.docs([{PingApi, nil} | apis]) ==
               "- `ping.pong()` — answer \"pong\".\n- `counter.bump()` — add 5 and return the total."
    end

    test "skips extensions that document nothing" do
      assert Api.docs([{LoudApi, "PONG"}, {PingApi, nil}, {LoudApi, "x"}]) ==
               "- `ping.pong()` — answer \"pong\"."
    end

    test "is empty without extensions" do
      assert Api.docs([]) == ""
      assert Api.docs([{LoudApi, "PONG"}]) == ""
    end
  end
end
