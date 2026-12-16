defmodule Epix.Lua.RuntimeTest do
  @moduledoc """
  Exercises `Epix.Lua.Runtime` directly: building a VM per run from a context,
  running eval snippets and tool bodies, and formatting results as text for the
  model.
  """
  use ExUnit.Case, async: true

  alias Epix.Lua.Runtime

  # Decodes a successful run's JSON result.
  defp eval_json(code) do
    assert {:ok, json} = Runtime.eval(code)
    Jason.decode!(json)
  end

  describe "limits/0" do
    test "lists the bounds every VM is built with" do
      limits = Runtime.limits()

      assert Enum.sort(Keyword.keys(limits)) ==
               [:max_call_depth, :max_instructions, :max_string_bytes]

      assert Enum.all?(limits, fn {_key, value} -> is_integer(value) and value > 0 end)
    end

    test "a run without a context is held to the default string limit" do
      max = Runtime.limits()[:max_string_bytes]

      assert {:error, message} = Runtime.eval("return #string.rep('x', #{max + 1})")
      assert message =~ "string too large"
      assert {:ok, "1024"} = Runtime.eval("return #string.rep('x', 1024)")
    end

    test "a context can tighten a limit" do
      ctx = %{limits: [max_string_bytes: 1024]}

      assert {:error, message} = Runtime.eval("return #string.rep('x', 2048)", ctx)
      assert message =~ "string too large"
      assert {:ok, "2048"} = Runtime.eval("return #string.rep('x', 2048)")
    end

    test "a context overrides only the limits it names" do
      ctx = %{limits: [max_instructions: 1_000]}

      loop = "local n = 0 for i = 1, 10000 do n = n + i end return n"
      assert {:error, message} = Runtime.eval(loop, ctx)
      assert message =~ "instruction budget exceeded"

      # The string limit keeps its default.
      max = Runtime.limits()[:max_string_bytes]
      assert {:error, message} = Runtime.eval("return #string.rep('x', #{max + 1})", ctx)
      assert message =~ "string too large"
    end

    test "a nil limits entry means the defaults" do
      assert {:ok, "2048"} = Runtime.eval("return #string.rep('x', 2048)", %{limits: nil})
    end
  end

  describe "eval/2" do
    @capabilities "return type(time), type(bytes), type(kv), type(web), type(git), type(fs)"

    test "without a context only the time and bytes tables exist" do
      assert eval_json(@capabilities) == ["table", "table", "nil", "nil", "nil", "nil"]
    end

    test "a context without capabilities behaves like no context" do
      assert {:ok, json} = Runtime.eval(@capabilities, %{store: nil, namespaces: [], web: nil})
      assert Jason.decode!(json) == ["table", "table", "nil", "nil", "nil", "nil"]
    end

    test "a web option list installs the web table" do
      assert {:ok, ~s("function")} = Runtime.eval("return type(web.search)", %{web: []})
    end

    test "every run gets a fresh VM, so globals do not carry over" do
      assert {:ok, "1"} = Runtime.eval("counter = 1 return counter")
      assert {:ok, "nil"} = Runtime.eval("return counter")
    end

    test "compile errors are returned as messages" do
      assert {:error, message} = Runtime.eval("return (")
      assert message =~ ~r/compile/i
    end

    test "runtime errors carry the script's own message" do
      assert {:error, message} = Runtime.eval("error('disk is full')")
      assert message =~ "disk is full"
    end

    @tag :tmp_dir
    test "a run whose fs changes cannot be saved is an error", %{tmp_dir: dir} do
      # A regular file where the fs root should be: the namespace repo cannot be created.
      root = Path.join(dir, "not-a-dir")
      File.write!(root, "")
      ctx = %{fs: %{root: root}, namespaces: ["proj"]}

      assert {:error, message} =
               Runtime.eval(~S|fs.write("proj", "a.txt", "x") return "done"|, ctx)

      assert message =~ ~s(namespace "proj" could not be saved)

      # A run that changes nothing has nothing to save, so it still succeeds.
      assert {:ok, ~s("ok")} = Runtime.eval(~S|return "ok"|, ctx)
    end
  end

  describe "discovery and forgiving names" do
    test "api() is the index of the run's tables, api(name) one table's docs" do
      assert {:ok, index} = Runtime.eval("return api()")
      assert Jason.decode!(index) =~ "- `bytes` — binary data"

      assert {:ok, "`time`:" <> rest} = Runtime.eval(~s<print(api("Time"))>)
      assert rest =~ "time.now()"
    end

    test "the index lists the capabilities this run has" do
      assert {:ok, index} = Runtime.eval("return api()", %{web: []})
      assert index =~ "- `web` — search the live web"
      refute index =~ "`kv`"
    end

    test "a member differing only in case or punctuation is that member" do
      assert Runtime.eval("return time.Now() == time.now()") == {:ok, "true"}
      assert Runtime.eval("return bytes.HEX('a')") == {:ok, ~s<"61">}
    end

    test "a global spelled like an API table is that table" do
      assert Runtime.eval("return Time.now() > 0") == {:ok, "true"}
    end

    test "a missing member says what the table has, without a position in epix's code" do
      assert {:error, message} = Runtime.eval("return time.nwo()")

      assert message ==
               ~s<Lua runtime error: time.nwo does not exist. time has: now. print(api("time")) shows how to use them.>
    end

    test "the error can be caught, and other lookups keep Lua's nil" do
      assert {:ok, json} =
               Runtime.eval("local ok, e = pcall(function() return time.x end) return {ok, e}")

      assert [false, "time.x does not exist." <> _] = Jason.decode!(json)
      assert Runtime.eval("return undefined_global == nil") == {:ok, "true"}
      assert Runtime.eval("local t = {} return t.missing == nil") == {:ok, "true"}
    end
  end

  describe "print" do
    test "goes to the model, ahead of the return value" do
      assert Runtime.eval("print('a', 1, nil, true) print('b') return {1, 2}") ==
               {:ok, "a\t1\tnil\ttrue\nb\n=> [1,2]"}
    end

    test "is the whole result when the run returns nothing" do
      assert Runtime.eval("print('only this')") == {:ok, "only this"}
      assert Runtime.eval("return 1") == {:ok, "1"}
    end

    test "formats values as tostring does" do
      code = "print(setmetatable({}, {__tostring = function() return 'custom' end}), 2.5)"
      assert Runtime.eval(code) == {:ok, "custom\t2.5"}
    end

    test "output printed before an error is kept with it" do
      assert {:error, "looked at 3 rows\nLua runtime error: boom" <> _} =
               Runtime.eval("print('looked at 3 rows') error('boom')")
    end

    test "never reaches the host's stdout" do
      assert ExUnit.CaptureIO.capture_io(fn -> Runtime.eval("print('hi')") end) == ""
    end

    test "keeps the first 64 KiB and says how much it dropped" do
      {:ok, text} = Runtime.eval("for i = 1, 10000 do print(string.rep('x', 99)) end return 1")

      assert byte_size(text) < 66_000
      assert text =~ ~r/\[print output: \d+ more bytes dropped\]\n=> 1$/
    end

    test "each run starts with empty output" do
      Runtime.eval("print('first')")
      assert Runtime.eval("return 2") == {:ok, "2"}
    end

    test "the host hook behind it is not reachable from Lua" do
      assert Runtime.eval("return __epix_print") == {:ok, "nil"}
    end

    test "tool bodies print too" do
      assert Runtime.run_tool(["n"], "print('n is', n) return n * 2", %{"n" => 4}) ==
               {:ok, "n is\t4\n=> 8"}
    end
  end

  describe "formatting of returned values" do
    test "no value and nil are shown with the Lua spelling" do
      assert {:ok, "nil"} = Runtime.eval("local x = 1")
      assert {:ok, "nil"} = Runtime.eval("return")
      assert {:ok, "nil"} = Runtime.eval("return nil")
    end

    test "scalars are JSON" do
      assert {:ok, "42"} = Runtime.eval("return 42")
      assert {:ok, "1.5"} = Runtime.eval("return 3 / 2")
      assert {:ok, "false"} = Runtime.eval("return false")
      assert {:ok, ~s("café")} = Runtime.eval(~S|return "caf\u{e9}"|)
    end

    test "strings are escaped as JSON strings" do
      assert {:ok, json} = Runtime.eval(~S|return 'say "hi"\n\tbye'|)
      assert json == ~S|"say \"hi\"\n\tbye"|
      assert Jason.decode!(json) == "say \"hi\"\n\tbye"
    end

    test "several values become a list, with nil as null" do
      assert {:ok, ~s([null, "not found"])} = Runtime.eval(~S|return nil, "not found"|)
      assert {:ok, ~s([1, "a", true])} = Runtime.eval(~S|return 1, "a", true|)
    end

    test "a sequence becomes a JSON array" do
      assert {:ok, "[1,2,3]"} = Runtime.eval("return {1, 2, 3}")
      assert eval_json(~S|return {"a", "b"}|) == ["a", "b"]
    end

    test "a sequence filled out of order is still an array" do
      assert eval_json("local t = {} t[3] = 'c' t[1] = 'a' t[2] = 'b' return t") ==
               ["a", "b", "c"]
    end

    test "a table with string keys becomes a JSON object" do
      assert eval_json(~S|return {name = "Ada", age = 36}|) == %{"name" => "Ada", "age" => 36}
    end

    test "numeric keys that are not a 1..n sequence become string keys" do
      assert eval_json(~S|return {[10] = "a", [20] = "b"}|) == %{"10" => "a", "20" => "b"}
      assert eval_json(~S|return {[0] = "zero", "one"}|) == %{"0" => "zero", "1" => "one"}
      assert eval_json(~S|return {[-1] = "neg"}|) == %{"-1" => "neg"}
    end

    test "a sequence with a hole becomes an object of the keys that are set" do
      assert eval_json("return {1, nil, 3}") == %{"1" => 1, "3" => 3}
    end

    test "a table mixing positions and names becomes an object" do
      assert eval_json("return {10, 20, x = 30}") == %{"1" => 10, "2" => 20, "x" => 30}
    end

    test "float and boolean keys become their string form" do
      assert eval_json(~S|return {[1.5] = "a", [true] = "b"}|) == %{"1.5" => "a", "true" => "b"}
    end

    test "nested tables keep their shape at every level" do
      code = ~S"""
      return {
        user = {name = "Ada", tags = {"math", "engines"}},
        grid = {{1, 2}, {3, 4}},
        sparse = {[2] = {ok = true}}
      }
      """

      assert eval_json(code) == %{
               "user" => %{"name" => "Ada", "tags" => ["math", "engines"]},
               "grid" => [[1, 2], [3, 4]],
               "sparse" => %{"2" => %{"ok" => true}}
             }
    end

    test "an empty table is an empty JSON object, at any depth" do
      assert {:ok, "{}"} = Runtime.eval("return {}")
      assert {:ok, ~s({"items":{}})} = Runtime.eval("return {items = {}}")
      assert {:ok, "[{},{}]"} = Runtime.eval("return {{}, {}}")
    end

    test "a function is replaced by a neutral placeholder" do
      assert {:ok, "<value is not text;" <> _} = Runtime.eval("return function() end")
    end

    test "a table holding a function is replaced as a whole" do
      assert {:ok, "<value is not text;" <> _} = Runtime.eval("return {f = print, n = 1}")
    end

    test "a string that is not UTF-8 points at the bytes helpers" do
      assert {:ok, "<value is not text;" <> _ = text} = Runtime.eval(~S|return "\xff\xfe"|)
      assert text =~ "bytes.hex"

      # The suggested escape hatch works on the same value.
      assert {:ok, ~s("fffe")} = Runtime.eval(~S|return bytes.hex("\xff\xfe")|)
    end

    test "only the unencodable values among several are replaced" do
      assert {:ok, "[1, <value is not text;" <> rest} = Runtime.eval("return 1, print, 'x'")
      assert String.ends_with?(rest, ~s(>, "x"]))
    end

    test "a table that contains itself is a placeholder, not a hang" do
      assert {:ok, "<value is not text;" <> _} =
               Runtime.eval("local t = {} t.self = t return t")
    end

    test "a table used as a key does not leak VM internals" do
      assert {_ok_or_error, text} = Runtime.eval("return {[{}] = 1}")
      refute text =~ "tref"
      refute text =~ "Tuple"
    end
  end

  describe "regressions from the lua 1.0 upgrade" do
    # lua 1.0 decodes tables through a map, so pairs past 32 come back in hash
    # order; a sequence must still read as an array, in order.
    test "a long sequence is a JSON array in index order" do
      assert eval_json("local t = {} for i = 1, 100 do t[i] = i * 2 end return t") ==
               Enum.map(1..100, &(&1 * 2))
    end

    test "a long sequence nested in a table keeps its order" do
      code = "local t = {} for i = 1, 40 do t[i] = tostring(i) end return {items = t}"
      assert eval_json(code) == %{"items" => Enum.map(1..40, &to_string/1)}
    end

    test "a table key yields the placeholder rather than a failed run" do
      assert {:ok, "<value is not text;" <> _} = Runtime.eval("return {[{}] = 1}")
    end

    defmodule FaultyApi do
      @behaviour Epix.Lua.Api

      @impl true
      def install(lua, _arg) do
        lua
        |> Lua.set!(["faulty", "argument"], fn _args, _lua ->
          raise ArgumentError, "host secret"
        end)
        |> Lua.set!(["faulty", "clause"], fn args, _lua -> Map.fetch!(Map.new(args), :missing) end)
        |> Lua.set!(["faulty", "usage"], fn _args, _lua ->
          raise Lua.RuntimeException, "faulty.usage expects (n)"
        end)
      end

      @impl true
      def docs(_arg), do: ""
    end

    # lua 1.0 re-raises host exceptions as Lua.RuntimeException; their messages
    # must still not reach the model.
    for fun <- ["argument", "clause"] do
      test "a host exception from faulty.#{fun} is reported generically" do
        ctx = %{apis: [{FaultyApi, nil}]}
        assert {:error, message} = Runtime.eval("return faulty.#{unquote(fun)}()", ctx)
        assert message =~ "a host function raised an unexpected error"
        refute message =~ "host secret"
        refute message =~ "KeyError"
      end
    end

    test "an error a host API raises for the model still reaches it" do
      ctx = %{apis: [{FaultyApi, nil}]}
      assert {:error, message} = Runtime.eval("return faulty.usage()", ctx)
      assert message =~ "faulty.usage expects (n)"
    end

    test "a generic host failure is catchable with pcall" do
      ctx = %{apis: [{FaultyApi, nil}]}
      assert {:ok, "false"} = Runtime.eval("return (pcall(faulty.argument))", ctx)
    end
  end

  describe "run_tool/4" do
    test "binds arguments to parameters by name" do
      assert {:ok, "9"} = Runtime.run_tool(["a", "b"], "return a - b", %{"b" => 1, "a" => 10})
    end

    test "a missing argument is nil and an unknown one is ignored" do
      assert {:ok, "[1, true]"} =
               Runtime.run_tool(["x", "y"], "return x, y == nil", %{"x" => 1, "z" => 2})
    end

    test "a tool without parameters runs" do
      assert {:ok, "42"} = Runtime.run_tool([], "return 42", %{})
    end

    test "JSON-shaped arguments arrive as Lua tables" do
      args = %{"opts" => %{"name" => "Ada", "tags" => ["a", "b"], "nested" => %{"on" => true}}}
      body = ~S|return opts.name .. ":" .. #opts.tags .. ":" .. opts.tags[2], opts.nested.on|

      assert {:ok, ~s(["Ada:2:b", true])} = Runtime.run_tool(["opts"], body, args)
    end

    test "a table argument returned unchanged formats back to the same JSON" do
      args = %{"v" => %{"list" => [1, 2, 3], "name" => "x", "flag" => false}}

      assert {:ok, json} = Runtime.run_tool(["v"], "return v", args)
      assert Jason.decode!(json) == args["v"]
    end

    test "errors in the body are returned as messages" do
      assert {:error, message} = Runtime.run_tool(["x"], "error('bad x: ' .. x)", %{"x" => "7"})
      assert message =~ "bad x: 7"
    end

    test "the context's limits apply to the tool" do
      body = "local n = 0 for i = 1, 100000 do n = n + i end return n"

      assert {:ok, "5000050000"} = Runtime.run_tool([], body, %{})

      assert {:error, message} =
               Runtime.run_tool([], body, %{}, %{limits: [max_instructions: 1_000]})

      assert message =~ "instruction budget exceeded"
    end
  end

  describe "validate_tool/2" do
    test "accepts a body that compiles with its parameters" do
      assert :ok = Runtime.validate_tool(["a", "b"], "return a .. b")
    end

    test "rejects a syntax error with the compiler's message" do
      assert {:error, message} = Runtime.validate_tool(["x"], "return x +")
      assert message =~ ~r/compile/i
    end

    test "rejects a parameter name Lua does not allow" do
      assert {:error, _message} = Runtime.validate_tool(["end"], "return 1")
    end

    test "only compiles the body, without running it" do
      # Undefined globals are runtime errors, found only when the tool runs.
      assert :ok = Runtime.validate_tool([], "return undefined_fn()")
      # A body that would never finish is accepted at once.
      assert :ok = Runtime.validate_tool([], "while true do end")
    end
  end
end
