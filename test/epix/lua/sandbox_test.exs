defmodule Epix.Lua.SandboxTest do
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox

  setup do
    {:ok, pid} = Sandbox.start_link()
    %{sandbox: pid}
  end

  describe "eval/2" do
    test "evaluates arithmetic", %{sandbox: s} do
      assert {:ok, "4"} = Sandbox.eval(s, "return 2 + 2")
    end

    test "exposes the time API", %{sandbox: s} do
      assert {:ok, ~s("number")} = Sandbox.eval(s, "return type(time.now())")
      assert {:ok, "true"} = Sandbox.eval(s, "return time.now() > 0")
    end

    test "keeps standard string/table/math libs", %{sandbox: s} do
      assert {:ok, "3"} = Sandbox.eval(s, "return #'abc'")
      assert {:ok, "4"} = Sandbox.eval(s, "return math.floor(4.7)")
    end

    test "formats no/single/multiple return values", %{sandbox: s} do
      assert {:ok, "nil"} = Sandbox.eval(s, "return")
      assert {:ok, ~s("hi")} = Sandbox.eval(s, "return 'hi'")
      assert {:ok, "[1, 2, 3]"} = Sandbox.eval(s, "return 1, 2, 3")
    end

    test "returns a table as JSON rather than a placeholder", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return {name = "Ada", nums = {1, 2, 3}}|)
      assert Jason.decode!(json) == %{"name" => "Ada", "nums" => [1, 2, 3]}

      # A single returned table is JSON (compact), distinct from multiple return
      # values (`return 1, 2, 3` → "[1, 2, 3]").
      assert {:ok, "[1,2,3]"} = Sandbox.eval(s, ~S|return {1, 2, 3}|)
    end

    test "blocks dangerous libraries", %{sandbox: s} do
      assert {:error, _} = Sandbox.eval(s, "return os.getenv('HOME')")
    end

    # Lua 1.0 replaced the Luerl engine, so pin down every host escape hatch rather
    # than trusting the library default to stay what it was.
    for code <- [
          "os.execute('true')",
          "os.exit()",
          "os.remove('x')",
          "os.rename('x', 'y')",
          "os.tmpname()",
          "io.open('/etc/passwd')",
          "io.popen('true')",
          "io.lines('/etc/passwd')",
          "io.read()",
          "io.write('x')",
          "require('os')",
          "load('return 1')",
          "loadstring('return 1')",
          "loadfile('/etc/passwd')",
          "dofile('/etc/passwd')",
          "package.loaded"
        ] do
      test "sandboxes #{code}", %{sandbox: s} do
        assert {:error, message} = Sandbox.eval(s, "return " <> unquote(code))
        assert message =~ ~r/sandboxed|attempt to index/
      end
    end

    test "returns compile errors mentioning the failure", %{sandbox: s} do
      assert {:error, message} = Sandbox.eval(s, "return (")
      assert message =~ ~r/compile/i
    end

    test "returns runtime errors without leaking host internals", %{sandbox: s} do
      assert {:error, message} = Sandbox.eval(s, "return missing_fn()")
      assert is_binary(message) and message != ""
      refute message =~ "Epix.Lua"
    end

    test "unencodable values are not leaked via inspect", %{sandbox: s} do
      # A function ref cannot be JSON-encoded; the placeholder must not leak Erlang
      # internals (it points at the bytes helpers for the common binary case).
      assert {:ok, "<value is not text;" <> _} = Sandbox.eval(s, "return print")
    end
  end

  describe "resource limits" do
    # A small budget keeps these fast; one test below runs the real default.
    defp small_budget do
      {:ok, pid} = Sandbox.start_link(limits: [max_instructions: 100_000])
      pid
    end

    test "the default budget ends a runaway loop and leaves the sandbox usable", %{sandbox: s} do
      assert {:error, message} = Sandbox.eval(s, "while true do end")
      assert message =~ "instruction budget exceeded"
      assert {:ok, "2"} = Sandbox.eval(s, "return 1 + 1")
    end

    test "a runaway defined tool is bounded the same way" do
      s = small_budget()
      :ok = Sandbox.define_tool(s, "spin", "never returns", [], "while true do end")
      assert {:error, message} = Sandbox.run_tool(s, "spin", %{})
      assert message =~ "instruction budget exceeded"
    end

    test "limits are configurable per sandbox" do
      s = small_budget()
      loop = "local n = 0 for i = 1, 1000000 do n = n + i end return n"
      assert {:error, message} = Sandbox.eval(s, loop)
      assert message =~ "instruction budget exceeded"

      {:ok, roomy} = Sandbox.start_link(limits: [max_instructions: :infinity])
      assert {:ok, "500000500000"} = Sandbox.eval(roomy, loop)
    end

    test "unbounded recursion is a stack overflow, not a heap blowup", %{sandbox: s} do
      code = "local function f(n) return 1 + f(n + 1) end return f(1)"
      assert {:error, message} = Sandbox.eval(s, code)
      assert message =~ "stack overflow"
    end

    test "deep but bounded recursion still works", %{sandbox: s} do
      code =
        "local function f(n) if n == 0 then return 0 end return 1 + f(n - 1) end return f(5000)"

      assert {:ok, "5000"} = Sandbox.eval(s, code)
    end

    test "a string bomb is refused before it is built", %{sandbox: s} do
      assert {:error, message} = Sandbox.eval(s, "return #string.rep('x', 128 * 1024 * 1024)")
      assert message =~ "string too large"
    end

    test "limit errors are catchable with pcall" do
      s = small_budget()
      code = "local ok, err = pcall(function() while true do end end) return ok, err"
      assert {:ok, json} = Sandbox.eval(s, code)
      assert [false, err] = Jason.decode!(json)
      assert err =~ "instruction budget exceeded"
    end
  end

  describe "call timeouts" do
    defmodule SlowApi do
      @behaviour Epix.Lua.Api

      @impl true
      def install(lua, ms) do
        Lua.set!(lua, ["slow", "wait"], fn _args, lua ->
          Process.sleep(ms)
          {[true], lua}
        end)
      end

      @impl true
      def docs(_ms), do: ""
    end

    defmodule ExitingApi do
      @behaviour Epix.Lua.Api

      @impl true
      def install(lua, _opts), do: Lua.set!(lua, ["bye", "now"], fn _args -> exit(:gone) end)

      @impl true
      def docs(_opts), do: ""
    end

    test "a run that outlives the timeout is stopped and returns an error" do
      {:ok, s} = Sandbox.start_link(apis: [{SlowApi, 5_000}])

      assert {:error, "Lua run timed out after 50 ms and was stopped." <> _} =
               Sandbox.eval(s, "return slow.wait()", 50)

      :ok = Sandbox.define_tool(s, "w", "waits", [], "return slow.wait()")

      assert {:error, "Lua run timed out after 50 ms and was stopped." <> _} =
               Sandbox.run_tool(s, "w", %{}, 50)

      # Nothing is still running: the next call is answered at once.
      {elapsed, result} = :timer.tc(fn -> Sandbox.eval(s, "return 1") end, :millisecond)
      assert result == {:ok, "1"}
      assert elapsed < 1_000
    end

    @tag :tmp_dir
    test "a stopped run's fs changes are not saved", %{tmp_dir: dir} do
      {:ok, s} =
        Sandbox.start_link(fs: Path.join(dir, "fs"), namespaces: ["ns"], apis: [{SlowApi, 5_000}])

      assert {:error, "Lua run timed out" <> _} =
               Sandbox.eval(s, ~s{fs.write("ns", "a.txt", "x") slow.wait()}, 100)

      assert {:ok, "true"} = Sandbox.eval(s, ~s{return fs.read("ns", "a.txt") == nil})
    end

    test "a cancelled abort token stops the run at once" do
      {:ok, s} = Sandbox.start_link(apis: [{SlowApi, 5_000}])
      abort = Epix.Abort.new()
      spawn(fn -> Process.sleep(50) && Epix.Abort.cancel(abort) end)

      {ms, result} =
        :timer.tc(fn -> Sandbox.eval(s, "return slow.wait()", 10_000, abort) end, :millisecond)

      assert {:error, "Lua run cancelled." <> _} = result
      assert ms < 1_000
      assert {:ok, "1"} = Sandbox.eval(s, "return 1", 1_000, Epix.Abort.new())
    end

    test "a run that exits is reported, and the sandbox keeps serving" do
      {:ok, s} = Sandbox.start_link(apis: [{ExitingApi, nil}])

      assert Sandbox.eval(s, "return bye.now()") ==
               {:error, "Lua evaluation failed: the run exited unexpectedly"}

      assert {:ok, "2"} = Sandbox.eval(s, "return 1 + 1")
    end
  end

  describe "define_tool/5 and run_tool/3" do
    test "defines, lists, and runs a tool", %{sandbox: s} do
      assert :ok =
               Sandbox.define_tool(s, "double", "doubles x", ["x"], "return x + x")

      assert [%{name: "double", params: ["x"]}] = Sandbox.list_tools(s)
      assert {:ok, "42"} = Sandbox.run_tool(s, "double", %{"x" => 21})
    end

    test "get_tool returns the stored record, nil for unknown names", %{sandbox: s} do
      assert :ok = Sandbox.define_tool(s, "double", "doubles x", ["x"], "return x + x")

      assert %{description: "doubles x", params: ["x"], code: "return x + x"} =
               Sandbox.get_tool(s, "double")

      assert Sandbox.get_tool(s, "ghost") == nil
    end

    test "rejects a tool that does not compile", %{sandbox: s} do
      assert {:error, _} = Sandbox.define_tool(s, "bad", "broken", [], "return (")
      assert [] = Sandbox.list_tools(s)
    end

    test "errors when running an unknown tool", %{sandbox: s} do
      assert {:error, message} = Sandbox.run_tool(s, "ghost", %{})
      assert message =~ "no tool named"
    end

    test "surfaces runtime errors from a tool body", %{sandbox: s} do
      assert :ok = Sandbox.define_tool(s, "boom", "fails", [], "return nothing.here")
      assert {:error, _} = Sandbox.run_tool(s, "boom", %{})
    end

    test "nil params and nil arguments mean none", %{sandbox: s} do
      assert :ok = Sandbox.define_tool(s, "answer", "no params", nil, "return 42")
      assert %{params: []} = Sandbox.get_tool(s, "answer")
      assert {:ok, "42"} = Sandbox.run_tool(s, "answer", nil)
    end

    test "rejects a non-identifier parameter name", %{sandbox: s} do
      assert {:error, message} = Sandbox.define_tool(s, "t", "d", ["bad-name"], "return 1")
      assert message =~ "invalid parameter name"
      assert [] = Sandbox.list_tools(s)
    end
  end
end
