defmodule Epix.Lua.CatalogTest do
  @moduledoc """
  The catalog of Lua API tables: which tables a set of capabilities gives, how
  host extensions are listed, and how `api()` looks them up.
  """
  use ExUnit.Case, async: true

  alias Epix.Lua.Catalog

  defmodule NamedApi do
    @behaviour Epix.Lua.Api
    @impl true
    def install(lua, _arg), do: lua
    @impl true
    def docs(_arg), do: "- `led.set(on)` — switch the LED."
    @impl true
    def summary(_arg), do: {"led", "the status LED"}
  end

  defmodule PlainApi do
    @behaviour Epix.Lua.Api
    @impl true
    def install(lua, _arg), do: lua
    @impl true
    def docs(_arg), do: "- `ping.pong()` — answer pong."
  end

  defp names(entries), do: Enum.map(entries, & &1.name)

  test "time and bytes always; the rest with their capability" do
    assert names(Catalog.entries()) == ["time", "bytes"]

    assert names(Catalog.entries(storage: true, web: true, git: true, fs: true)) ==
             ["time", "bytes", "kv", "web", "git", "fs"]
  end

  test "an extension with summary/1 gets its own entry; the others share host" do
    entries = Catalog.entries(apis: [PlainApi, {NamedApi, nil}])
    assert names(entries) == ["time", "bytes", "led", "host"]
    assert %{summary: "the status LED", docs: "- `led.set(on)`" <> _} = Enum.at(entries, 2)
    assert %{docs: "- `ping.pong()`" <> _} = List.last(entries)
  end

  test "lookup without a name is the index" do
    index = Catalog.lookup(Catalog.entries(), nil)
    assert index =~ "- `time` — the current time"
    assert index =~ ~s<print(api("name"))>
  end

  test "lookup by name ignores case and punctuation" do
    entries = Catalog.entries(storage: true)
    assert Catalog.lookup(entries, "KV") =~ "kv.get(namespace, key)"
    assert Catalog.lookup(entries, " k-v ") =~ "kv.get"
  end

  test "an unknown name is answered with the tables there are" do
    text = Catalog.lookup(Catalog.entries(), "files")
    assert text =~ ~s<There is no API table named "files">
    assert text =~ "- `bytes`"
  end
end
