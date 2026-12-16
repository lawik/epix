defmodule Epix.ToolsTest do
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox
  alias Epix.Tools

  setup do
    {:ok, sandbox} = Sandbox.start_link()
    %{sandbox: sandbox}
  end

  test "lua_eval routes code to the sandbox", %{sandbox: s} do
    assert {:ok, "4"} = Tools.dispatch("lua_eval", %{"code" => "return 2 + 2"}, s)
  end

  test "lua_define_tool then lua_run_tool round-trips", %{sandbox: s} do
    assert {:ok, msg} =
             Tools.dispatch(
               "lua_define_tool",
               %{
                 "name" => "dbl",
                 "description" => "d",
                 "params" => ["x"],
                 "code" => "return x + x"
               },
               s
             )

    assert msg =~ "Defined tool"

    assert {:ok, "42"} =
             Tools.dispatch("lua_run_tool", %{"name" => "dbl", "arguments" => %{"x" => 21}}, s)
  end

  test "lua_define_tool defaults missing description/params, lua_run_tool defaults missing arguments",
       %{sandbox: s} do
    assert {:ok, _} =
             Tools.dispatch("lua_define_tool", %{"name" => "one", "code" => "return 1"}, s)

    assert {:ok, "1"} = Tools.dispatch("lua_run_tool", %{"name" => "one"}, s)
  end

  test "lua_list_tools: empty then populated", %{sandbox: s} do
    assert {:ok, "No tools defined yet."} = Tools.dispatch("lua_list_tools", %{}, s)

    Tools.dispatch(
      "lua_define_tool",
      %{"name" => "t", "description" => "does a thing", "code" => "return 1"},
      s
    )

    assert {:ok, listing} = Tools.dispatch("lua_list_tools", %{}, s)
    assert listing =~ "t"
    assert listing =~ "does a thing"
  end

  test "an unknown tool name is reported, not crashed", %{sandbox: s} do
    assert {:error, message} = Tools.dispatch("nope", %{}, s)
    assert message =~ "unknown tool"
  end

  test "a call missing an argument its tool needs says which, not that the tool is unknown",
       %{sandbox: s} do
    assert Tools.dispatch("lua_eval", %{}, s) == {:error, "lua_eval needs `code` as a string"}

    assert Tools.dispatch("lua_eval", %{"code" => 42}, s) ==
             {:error, "lua_eval needs `code` as a string"}

    assert Tools.dispatch("lua_define_tool", %{"description" => "d"}, s) ==
             {:error, "lua_define_tool needs `name` and `code` as a string"}

    assert Tools.dispatch("lua_run_tool", %{"arguments" => %{}}, s) ==
             {:error, "lua_run_tool needs `name` as a string"}

    # Nothing was defined by the rejected call.
    assert {:ok, "No tools defined yet."} = Tools.dispatch("lua_list_tools", %{}, s)
  end

  test "a sandbox error is surfaced as an error tuple", %{sandbox: s} do
    assert {:error, _message} = Tools.dispatch("lua_eval", %{"code" => "return ("}, s)
  end

  test "a Lua runtime error is surfaced verbatim", %{sandbox: s} do
    assert {:error, message} =
             Tools.dispatch("lua_eval", %{"code" => ~s{error("disk on fire")}}, s)

    assert message =~ "disk on fire"
  end

  test "lua_define_tool rejects code that does not compile, and defines nothing", %{sandbox: s} do
    assert {:error, _message} =
             Tools.dispatch("lua_define_tool", %{"name" => "broken", "code" => "return ("}, s)

    assert {:ok, "No tools defined yet."} = Tools.dispatch("lua_list_tools", %{}, s)
    assert {:error, message} = Tools.dispatch("lua_run_tool", %{"name" => "broken"}, s)
    assert message =~ "no tool named"
  end

  test "lua_define_tool rejects a parameter that is not a Lua identifier", %{sandbox: s} do
    args = %{"name" => "t", "params" => ["ok", "not-valid"], "code" => "return ok"}

    assert {:error, message} = Tools.dispatch("lua_define_tool", args, s)
    assert message =~ "not-valid"
  end

  test "lua_list_tools renders each tool's signature and description", %{sandbox: s} do
    args = %{
      "name" => "add",
      "description" => "adds two numbers",
      "params" => ["a", "b"],
      "code" => "return a + b"
    }

    assert {:ok, _} = Tools.dispatch("lua_define_tool", args, s)
    assert {:ok, "- add(a, b): adds two numbers"} = Tools.dispatch("lua_list_tools", %{}, s)
  end

  test "lua_run_tool of an undefined tool points the model at lua_list_tools", %{sandbox: s} do
    assert {:error, message} = Tools.dispatch("lua_run_tool", %{"name" => "ghost"}, s)
    assert message =~ "ghost"
    assert message =~ "lua_list_tools"
  end

  test "specs/0 advertises exactly the tools dispatch/3 routes", %{sandbox: s} do
    names = Enum.map(Tools.specs(), & &1.name)

    assert names == [
             "lua_eval",
             "lua_define_tool",
             "lua_run_tool",
             "lua_list_tools",
             "list_namespaces"
           ]

    for name <- names do
      refute match?({:error, "unknown tool" <> _}, Tools.dispatch(name, valid_args(name), s)),
             name
    end
  end

  test "spec schemas require the arguments dispatch/3 relies on" do
    required = Map.new(Tools.specs(), &{&1.name, &1.parameter_schema["required"] || []})

    assert required["lua_eval"] == ["code"]
    assert required["lua_define_tool"] == ["name", "description", "code"]
    assert required["lua_run_tool"] == ["name"]
    assert required["lua_list_tools"] == []
    assert required["list_namespaces"] == []
  end

  test "a spec executed through req_llm runs nothing; the host dispatches instead", %{sandbox: s} do
    for tool <- Tools.specs() do
      assert {:error, "dispatched by host"} = ReqLLM.Tool.execute(tool, valid_args(tool.name))
    end

    # Executing lua_define_tool's callback must not have defined anything.
    assert {:ok, "No tools defined yet."} = Tools.dispatch("lua_list_tools", %{}, s)
  end

  defp valid_args("lua_eval"), do: %{"code" => "return 1"}

  defp valid_args("lua_define_tool"),
    do: %{"name" => "probe", "description" => "d", "code" => "return 1"}

  defp valid_args("lua_run_tool"), do: %{"name" => "probe"}
  defp valid_args(_name), do: %{}

  test "list_namespaces reflects the sandbox's granted namespaces", %{sandbox: s} do
    assert {:ok, "No namespaces are currently accessible."} =
             Tools.dispatch("list_namespaces", %{}, s)

    Sandbox.set_namespaces(s, ["user:5", "proj"])
    assert {:ok, listing} = Tools.dispatch("list_namespaces", %{}, s)
    assert listing =~ "user:5"
    assert listing =~ "proj"
  end
end
