defmodule Epix.Lua.ApiTest do
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox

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
end
