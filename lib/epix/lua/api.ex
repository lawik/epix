defmodule Epix.Lua.Api do
  @moduledoc """
  A host-supplied Lua API table: the extension point for giving an agent
  capabilities beyond the built-in `time`/`bytes`/`kv`/`web`/`git`/`fs` tables.

  A session is given extensions as `apis: [{module, arg}, ...]`
  (`Epix.Session.start_link/1`). For every Lua run, each module's `install/2` is
  called with a fresh VM and its `arg`, after the built-in tables, and its
  `docs/1` is rendered into the default system prompt so the model knows what it
  can call.

      defmodule MyApp.LedApi do
        @behaviour Epix.Lua.Api

        @impl true
        def install(lua, %{pin: pin}) do
          Lua.set!(lua, ["led", "set"], fn [on], lua ->
            MyApp.Led.set(pin, on == true)
            {[true], lua}
          end)
        end

        @impl true
        def docs(_arg), do: "- `led.set(on)` — switch the status LED."
      end

      Epix.Session.start_link(apis: [{MyApp.LedApi, %{pin: 17}}], ...)

  `arg` is opaque to Epix. It is held by the sandbox process and handed to
  `install/2` on every run, so keep it small and make anything live (a pid, a
  registered name) a reference rather than a snapshot.

  An installed function runs inside the sandbox process. Raise
  `Lua.RuntimeException` for errors the model should see; any other exception is
  reported to the model generically so host internals do not leak.

  Implement the optional `summary/1` to give the table its own entry in the
  index the model sees (`api()` in Lua, and the prompt with `api_docs:
  :index`), with `print(api("led"))` returning its docs. Without it, the docs
  are listed under a shared `host` entry.

      @impl true
      def summary(_arg), do: {"led", "the status LED"}
  """

  @doc "Installs the API's table(s) into a fresh Lua state."
  @callback install(Lua.t(), arg :: term()) :: Lua.t()

  @doc "Markdown describing the API for the system prompt (one list item per function)."
  @callback docs(arg :: term()) :: String.t()

  @doc """
  The table's name and a one-line summary for the index, or nil to be listed
  under `host`.
  """
  @callback summary(arg :: term()) :: {String.t(), String.t()} | nil

  @optional_callbacks summary: 1

  @type spec :: {module(), term()}

  @doc "Normalizes an `:apis` option: a list of `{module, arg}` or bare modules (`arg` nil)."
  @spec normalize(term()) :: [spec()]
  def normalize(nil), do: []

  def normalize(apis) when is_list(apis) do
    Enum.map(apis, fn
      {module, arg} when is_atom(module) -> {module, arg}
      module when is_atom(module) -> {module, nil}
    end)
  end

  @doc "Installs every extension into `lua`, in order."
  @spec install_all(Lua.t(), [spec()]) :: Lua.t()
  def install_all(lua, apis) do
    Enum.reduce(apis, lua, fn {module, arg}, acc -> module.install(acc, arg) end)
  end

  @doc "The extensions' docs joined for the system prompt (empty when there are none)."
  @spec docs([spec()]) :: String.t()
  def docs(apis) do
    apis
    |> Enum.map(fn {module, arg} -> module.docs(arg) |> String.trim_trailing() end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end
end
