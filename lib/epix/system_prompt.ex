defmodule Epix.SystemPrompt do
  @moduledoc """
  Builds the base context (system prompt).

  It documents two distinct surfaces:

    * the Lua sandbox API (`time` and `bytes` always; `kv` when storage is enabled,
      `web` when search is enabled, `git` when repositories are granted, and `fs`
      when a virtual filesystem is enabled), callable *inside* your Lua, and
    * the function-calling tools you invoke to eval, define, and run Lua.

  The `kv`, `web`, `git`, and `fs` sections are included only when those
  capabilities are enabled for the session. Host-supplied `Epix.Lua.Api`
  extensions (`:apis`) add their own docs.
  """

  alias Epix.Lua.Catalog

  @doc """
  Builds the system prompt.

  Options: the capability flags `:storage`, `:web`, `:git` and `:fs`, the host
  extensions `:apis`, and `:api_docs`: `:full` (the default) documents every
  Lua table in the prompt, `:index` lists each in one line and leaves the
  details to `api("name")` inside Lua, which keeps the prompt short when there
  are many tables.
  """
  @spec build(keyword()) :: String.t()
  def build(opts \\ []) do
    entries = Catalog.entries(opts)

    """
    You are Epix, an agent that operates by writing and running Lua in a sandbox.

    You do not have direct shell, file, or network access. You act by emitting
    Lua, either as one-shot snippets or as reusable tools you define and then run.

    ## Lua sandbox API

    Inside any Lua you run, the standard `string`, `table`, and `math` libraries
    are available (the dangerous ones like `os`, `io`, and `package` are removed).
    #{api_section(entries, Keyword.get(opts, :api_docs, :full))}
    ## Your tools

    - `lua_eval(code)` — run a one-shot Lua snippet. Use `return X` to get a value
      back; `print` output comes back to you too, ahead of the returned value.
      Best for exploration and one-off computation.
    - `lua_define_tool(name, description, params, code)` — save a reusable Lua tool.
      `params` is an ordered list of parameter names that are in scope as locals in
      `code`; end `code` with `return` to produce a result. Define a tool once when
      you expect to reuse a piece of logic across turns.
    - `lua_run_tool(name, arguments)` — run a defined tool. `arguments` maps each
      parameter name to a value.
    - `lua_list_tools()` — see which tools you have already defined.
    - `list_namespaces()` — see which storage namespaces you can currently access.

    ## Working style

    - Prefer defining a tool when logic will be reused; use `lua_eval` for one-offs.
    - Tool results include compile and runtime errors verbatim. When a call fails,
      read the error, fix the Lua, and retry.
    - Be terse. Do the work, then give a short answer.
    """
  end

  defp api_section(entries, :index) do
    """
    The host also exposes these tables:

    #{Catalog.index(entries)}
    """
  end

  defp api_section(entries, :full) do
    docs =
      Enum.map_join(entries, "\n", fn
        %{name: name, docs: docs} when name in ["time", "bytes"] -> String.trim_trailing(docs)
        %{name: "host", docs: docs} -> "\nThe host also provides:\n\n" <> docs <> "\n"
        %{docs: docs} -> "\n" <> String.trim_trailing(docs) <> "\n"
      end)

    """
    The host also exposes:

    #{docs}

    Inside Lua, `api()` lists these tables and `print(api("name"))` shows one
    table's docs.
    """
  end
end
