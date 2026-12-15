defmodule Epix.Lua.KvApiTest do
  @moduledoc "Exercises the Lua-facing `kv` API end to end through the Sandbox."
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox
  alias Epix.Store

  @moduletag :tmp_dir

  setup context do
    name = Module.concat(__MODULE__, "S#{System.unique_integer([:positive])}")
    {:ok, _sup} = Store.start_link(name: name, dir: context.tmp_dir)
    {:ok, sandbox} = Sandbox.start_link(store: name, namespaces: ["user:5", "proj"])
    %{sandbox: sandbox, store: name}
  end

  test "scalars round-trip through put/get", %{sandbox: s} do
    assert {:ok, "true"} = Sandbox.eval(s, ~s|return kv.put("user:5", "name", "Ada")|)
    assert {:ok, ~s("Ada")} = Sandbox.eval(s, ~s|return kv.get("user:5", "name")|)

    assert {:ok, "42"} =
             Sandbox.eval(s, ~s|kv.put("user:5", "n", 42); return kv.get("user:5", "n")|)
  end

  test "a missing key reads back as nil", %{sandbox: s} do
    assert {:ok, result} = Sandbox.eval(s, ~s|return kv.get("user:5", "missing")|)
    assert result in ["nil", "null"]
  end

  test "tables round-trip as nested data", %{sandbox: s} do
    Sandbox.eval(s, ~s|kv.put("user:5", "prefs", {theme = "dark", n = 3})|)
    assert {:ok, ~s("dark")} = Sandbox.eval(s, ~s|return kv.get("user:5", "prefs").theme|)
    assert {:ok, "3"} = Sandbox.eval(s, ~s|return kv.get("user:5", "prefs").n|)
  end

  test "arrays round-trip", %{sandbox: s} do
    Sandbox.eval(s, ~s|kv.put("user:5", "xs", {10, 20, 30})|)
    assert {:ok, "20"} = Sandbox.eval(s, ~s|return kv.get("user:5", "xs")[2]|)
  end

  test "delete removes a key", %{sandbox: s} do
    Sandbox.eval(s, ~s|kv.put("user:5", "k", 1)|)
    assert {:ok, "true"} = Sandbox.eval(s, ~s|return kv.delete("user:5", "k")|)
    assert {:ok, result} = Sandbox.eval(s, ~s|return kv.get("user:5", "k")|)
    assert result in ["nil", "null"]
  end

  test "keys() and namespaces() reflect contents and grants", %{sandbox: s} do
    Sandbox.eval(s, ~s|kv.put("proj", "a", 1); kv.put("proj", "b", 2)|)

    assert {:ok, ~s("a,b")} =
             Sandbox.eval(s, ~s|local k = kv.keys("proj"); return k[1] .. "," .. k[2]|)

    assert {:ok, "2"} = Sandbox.eval(s, ~s|return #kv.namespaces()|)
  end

  test "an ungranted namespace is refused", %{sandbox: s} do
    assert {:error, message} = Sandbox.eval(s, ~s|return kv.put("secret", "k", 1)|)
    assert message =~ "not accessible"
  end

  test "set_namespaces changes access at runtime", %{sandbox: s} do
    assert {:error, _} = Sandbox.eval(s, ~s|return kv.put("fresh", "k", 1)|)

    :ok = Sandbox.set_namespaces(s, ["fresh"])
    assert {:ok, "true"} = Sandbox.eval(s, ~s|return kv.put("fresh", "k", 1)|)
    assert {:error, _} = Sandbox.eval(s, ~s|return kv.put("user:5", "k", 1)|)
  end

  test "every function refuses an ungranted namespace, naming it", %{sandbox: s} do
    for call <- [
          ~s|kv.get("secret", "k")|,
          ~s|kv.put("secret", "k", 1)|,
          ~s|kv.delete("secret", "k")|,
          ~s|kv.keys("secret")|
        ] do
      assert {:error, message} = Sandbox.eval(s, "return " <> call)
      assert message =~ ~s(namespace "secret" is not accessible), call
    end
  end

  test "a namespace that is not a string is refused", %{sandbox: s} do
    for call <- [~s|kv.get(5, "k")|, ~s|kv.put(nil, "k", 1)|, ~s|kv.keys({})|] do
      assert {:error, message} = Sandbox.eval(s, "return " <> call)
      assert message =~ "namespace must be a string", call
    end
  end

  describe "argument errors name the expected signature" do
    for {call, usage} <- [
          {~s|kv.get("user:5")|, "kv.get expects (namespace, key)"},
          {~s|kv.get("user:5", "k", "extra")|, "kv.get expects (namespace, key)"},
          {~s|kv.put("user:5", "k")|, "kv.put expects (namespace, key, value)"},
          {~s|kv.delete("user:5")|, "kv.delete expects (namespace, key)"},
          {~s|kv.keys()|, "kv.keys expects (namespace)"},
          {~s|kv.keys("user:5", "extra")|, "kv.keys expects (namespace)"}
        ] do
      test call, %{sandbox: s} do
        assert {:error, message} = Sandbox.eval(s, "return " <> unquote(call))
        assert message =~ unquote(usage)
      end
    end
  end

  test "a long list is stored as a list, in order", %{sandbox: s, store: store} do
    code = ~s|local t = {} for i = 1, 40 do t[i] = i end return kv.put("user:5", "nums", t)|
    assert {:ok, "true"} = Sandbox.eval(s, code)
    assert Store.get(store, "user:5", "nums") == Enum.to_list(1..40)
  end

  for {label, key} <- [{"a table", "{}"}, {"nil", "nil"}, {"a boolean", "true"}] do
    test "#{label} as a key is a usage error", %{sandbox: s, store: store} do
      assert {:error, message} = Sandbox.eval(s, ~s|return kv.put("user:5", #{unquote(key)}, 1)|)
      assert message =~ "kv keys must be strings or numbers"
      assert Store.keys(store, "user:5") == []
    end
  end

  describe "values that are not pure data" do
    for {label, value} <- [
          {"a function", "print"},
          {"a Lua closure", "function() end"},
          {"a table nesting a function", "{a = {b = print}}"},
          {"a list holding a function", "{1, print}"}
        ] do
      test "#{label} is refused and nothing is stored", %{sandbox: s, store: store} do
        assert {:error, message} =
                 Sandbox.eval(s, ~s|return kv.put("user:5", "bad", #{unquote(value)})|)

        assert message =~ "kv.put value must be a string, number, boolean, or table"
        assert Store.get(store, "user:5", "bad") == nil
      end
    end
  end

  test "booleans and floats round-trip", %{sandbox: s} do
    assert {:ok, "[false, 1.25]"} =
             Sandbox.eval(s, ~s"""
             kv.put("user:5", "on", false)
             kv.put("user:5", "ratio", 1.25)
             return kv.get("user:5", "on"), kv.get("user:5", "ratio")
             """)
  end

  test "binary strings round-trip byte for byte", %{sandbox: s} do
    Sandbox.eval(s, ~S|kv.put("user:5", "blob", "\x00\xff\x10")|)
    assert {:ok, ~s("00ff10")} = Sandbox.eval(s, ~s|return bytes.hex(kv.get("user:5", "blob"))|)
  end

  test "a numeric key is stored as its string form", %{sandbox: s, store: store} do
    assert {:ok, "true"} = Sandbox.eval(s, ~s|return kv.put("user:5", 7, "seven")|)
    assert {:ok, ~s("seven")} = Sandbox.eval(s, ~s|return kv.get("user:5", "7")|)
    assert {:ok, ~s("seven")} = Sandbox.eval(s, ~s|return kv.get("user:5", 7)|)
    assert Store.keys(store, "user:5") == ["7"]
  end

  test "an empty table round-trips as an empty table", %{sandbox: s, store: store} do
    Sandbox.eval(s, ~s|kv.put("user:5", "none", {})|)
    assert Store.get(store, "user:5", "none") == %{}

    assert {:ok, ~s(["table", true])} =
             Sandbox.eval(
               s,
               ~s|local t = kv.get("user:5", "none"); return type(t), next(t) == nil|
             )
  end

  test "tables are stored as clean Elixir maps and lists", %{sandbox: s, store: store} do
    Sandbox.eval(s, ~s|kv.put("user:5", "prefs", {theme = "dark", tags = {"a", "b"}, n = 3})|)
    Sandbox.eval(s, ~s|kv.put("user:5", "mixed", {10, 20, x = 30})|)

    assert Store.get(store, "user:5", "prefs") == %{
             "theme" => "dark",
             "tags" => ["a", "b"],
             "n" => 3
           }

    assert Store.get(store, "user:5", "mixed") == %{1 => 10, 2 => 20, "x" => 30}
  end

  test "data the host stores is readable from Lua", %{sandbox: s, store: store} do
    Store.put(store, "proj", "config", %{"paths" => ["lib", "test"], "strict" => true})

    assert {:ok, ~s(["test", true])} =
             Sandbox.eval(s, ~s"""
             local c = kv.get("proj", "config")
             return c.paths[2], c.strict
             """)
  end

  test "deleting a missing key succeeds", %{sandbox: s} do
    assert {:ok, "true"} = Sandbox.eval(s, ~s|return kv.delete("user:5", "never-set")|)
  end

  test "keys() of an empty namespace is an empty table", %{sandbox: s} do
    assert {:ok, "0"} = Sandbox.eval(s, ~s|return #kv.keys("proj")|)
  end

  test "namespaces() lists the grants and ignores arguments", %{sandbox: s} do
    assert {:ok, json} = Sandbox.eval(s, ~s|return kv.namespaces("ignored")|)
    assert Jason.decode!(json) == ["user:5", "proj"]
  end

  test "without a configured store, the kv table is absent" do
    {:ok, plain} = Sandbox.start_link(namespaces: ["user:5"])
    assert {:error, _} = Sandbox.eval(plain, ~s|return kv.get("user:5", "k")|)
  end
end
