defmodule Epix.SystemPromptTest do
  @moduledoc "The capability sections are gated independently by their flags."
  use ExUnit.Case, async: true

  alias Epix.SystemPrompt

  defmodule LedApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, _arg), do: lua

    @impl true
    def docs(%{pin: pin}), do: "- `led.set(on)` — switch the LED on pin #{pin}.\n\n"
  end

  defmodule ClockApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, _arg), do: lua

    @impl true
    def docs(_arg), do: "- `clock.tick()` — advance the host clock."
  end

  defmodule UndocumentedApi do
    @behaviour Epix.Lua.Api

    @impl true
    def install(lua, _arg), do: lua

    @impl true
    def docs(_arg), do: "  \n"
  end

  test "host API extensions are documented, in order, before the tool list" do
    prompt = SystemPrompt.build(apis: [{LedApi, %{pin: 17}}, {ClockApi, nil}])

    assert prompt =~
             "The host also provides:\n\n" <>
               "- `led.set(on)` — switch the LED on pin 17.\n" <>
               "- `clock.tick()` — advance the host clock.\n"

    {extensions, _} = :binary.match(prompt, "The host also provides:")
    {tools, _} = :binary.match(prompt, "## Your tools")
    assert extensions < tools
  end

  test "extensions without docs, or no extensions, add no section" do
    for apis <- [[{UndocumentedApi, nil}], [], nil] do
      prompt = SystemPrompt.build(apis: apis)
      refute prompt =~ "The host also provides", inspect(apis)
      assert prompt == SystemPrompt.build()
    end
  end

  test "always-on utilities (time, bytes) are documented with no capabilities" do
    prompt = SystemPrompt.build()
    assert prompt =~ "time.now()"
    assert prompt =~ "bytes.hexdump"
    refute prompt =~ "kv.get"
    refute prompt =~ "web.search"
    refute prompt =~ "git.commit"
    refute prompt =~ "fs.write"
  end

  test "storage flag gates the kv section" do
    assert SystemPrompt.build(storage: true) =~ "kv.get"
    refute SystemPrompt.build(storage: false) =~ "kv.get"
  end

  test "web flag gates the web section" do
    assert SystemPrompt.build(web: true) =~ "web.search"
    refute SystemPrompt.build(web: false) =~ "web.search"
  end

  test "git flag gates the git section" do
    prompt = SystemPrompt.build(git: true)
    assert prompt =~ "git.repos()"
    assert prompt =~ "git.commit"
    refute SystemPrompt.build(git: false) =~ "git.commit"
  end

  test "fs flag gates the fs section" do
    prompt = SystemPrompt.build(fs: true)
    assert prompt =~ "fs.write"
    assert prompt =~ "fs.namespaces()"
    refute SystemPrompt.build(fs: false) =~ "fs.write"
  end

  describe "api_docs: :index" do
    test "lists each table in one line instead of its docs" do
      prompt = SystemPrompt.build(storage: true, fs: true, api_docs: :index)

      assert prompt =~ "- `kv` — persistent key-value storage, in namespaces"
      assert prompt =~ "- `fs` — files in namespaces"
      assert prompt =~ ~s<print(api("name"))>
      refute prompt =~ "kv.get"
      refute prompt =~ "fs.write"
      assert String.length(prompt) < String.length(SystemPrompt.build(storage: true, fs: true))
    end

    test "the full docs mention api() too" do
      assert SystemPrompt.build() =~ ~s<print(api("name"))>
    end
  end
end
