defmodule Epix.Lua.Catalog do
  @moduledoc """
  What the Lua API tables of a session are: each table's name, a one-line
  summary and its full docs.

  One source for the two places the model learns about them: the system prompt
  (`Epix.SystemPrompt`), which shows either every table's docs or only the
  one-line index, and `api()` inside Lua (`Epix.Lua.Runtime`), which answers
  with the index, or with one table's docs (`api("fs")`) whatever the prompt
  shows.

  Host extensions (`Epix.Lua.Api`) that implement the optional `summary/1`
  callback get an entry of their own under the table name it gives. The others
  share a `host` entry holding their docs.
  """

  alias Epix.Lua.{Api, BytesApi, FsApi, GitApi, KvApi, TimeApi, WebApi}

  @type entry :: %{name: String.t(), summary: String.t(), docs: String.t()}

  @doc """
  The entries for a set of capabilities: `time` and `bytes` always, then `kv`
  (`storage: true`), `web`, `git`, `fs` and the host extensions (`apis:`).
  """
  @spec entries(keyword()) :: [entry()]
  def entries(opts \\ []) do
    [time(), bytes()] ++
      if(opts[:storage], do: [kv()], else: []) ++
      if(opts[:web], do: [web()], else: []) ++
      if(opts[:git], do: [git()], else: []) ++
      if(opts[:fs], do: [fs()], else: []) ++
      host(Api.normalize(opts[:apis]))
  end

  @doc "The one-line-per-table index, as `api()` returns it."
  @spec index([entry()]) :: String.t()
  def index(entries) do
    lines = Enum.map_join(entries, "\n", &"- `#{&1.name}` — #{&1.summary}")

    lines <>
      "\n\n`print(api(\"name\"))` shows a table's functions, e.g. " <>
      "`print(api(\"#{hd(entries).name}\"))`."
  end

  @doc """
  What `api(...)` answers in Lua: the index without a name; a table's docs for
  its name, matched ignoring case and punctuation; otherwise which tables exist.
  """
  @spec lookup([entry()], String.t() | nil) :: String.t()
  def lookup(entries, nil), do: index(entries)

  def lookup(entries, name) when is_binary(name) do
    case Enum.find(entries, &(comparable(&1.name) == comparable(name))) do
      %{name: found, docs: docs} -> "`#{found}`:\n\n" <> String.trim(docs)
      nil -> "There is no API table named #{inspect(name)}. The tables are:\n\n" <> index(entries)
    end
  end

  @doc "A name with case and punctuation removed, as lookups compare names."
  @spec comparable(String.t()) :: String.t()
  def comparable(name), do: name |> String.downcase() |> String.replace(~r/[[:punct:]\s]/u, "")

  # --- the built-in tables ---

  defp time(), do: %{name: "time", summary: "the current time", docs: TimeApi.docs()}

  defp bytes() do
    %{
      name: "bytes",
      summary: "binary data: slices, hex, base64 and hexdumps",
      docs: BytesApi.docs()
    }
  end

  defp kv() do
    %{
      name: "kv",
      summary: "persistent key-value storage, in namespaces",
      docs: """
      You also have a `kv` table for persistent key-value storage, organized into
      named namespaces (e.g. "user:5", "project:x"). Every call takes a `namespace`;
      call `list_namespaces()` or `kv.namespaces()` to see which you can access.

      #{KvApi.docs()}
      """
    }
  end

  defp web() do
    %{
      name: "web",
      summary: "search the live web and fetch pages",
      docs: """
      You can also reach the live web through a `web` table. Searching and fetching
      cost a network round-trip, so reach for them when the task needs current or
      external information, not for things you already know.

      #{WebApi.docs()}
      """
    }
  end

  defp git() do
    %{
      name: "git",
      summary: "read granted git repositories and commit to granted branches",
      docs: """
      You can also read and write host git repositories through a `git` table. Each
      repository is bare (no working tree), so a human can keep an ordinary clone of
      the same repo alongside you. You read across a whole repo but may only commit to
      the branches you were granted; call `git.repos()` to see what you can access and
      where you can write.

      #{GitApi.docs()}
      """
    }
  end

  defp fs() do
    %{
      name: "fs",
      summary: "files in namespaces, saved together when the run ends",
      docs: """
      You also have a virtual filesystem through an `fs` table, organized into named
      namespaces (the same ones as `kv`; call `list_namespaces()` or
      `fs.namespaces()`). Read and write files freely — parent directories are
      implicit, and everything you change during a single run is saved together when
      the run finishes. Prefer `fs` over `kv` for anything file-shaped (source,
      documents, structured artifacts); `kv` is for small keyed values.

      #{FsApi.docs()}
      """
    }
  end

  # Extensions that name their table get an entry; the rest share `host`.
  defp host(apis) do
    {named, unnamed} =
      Enum.split_with(apis, fn {module, arg} ->
        Code.ensure_loaded?(module) and function_exported?(module, :summary, 1) and
          module.summary(arg) != nil
      end)

    named_entries =
      for {module, arg} <- named do
        {name, summary} = module.summary(arg)
        %{name: name, summary: summary, docs: module.docs(arg)}
      end

    case Api.docs(unnamed) do
      "" ->
        named_entries

      docs ->
        named_entries ++ [%{name: "host", summary: "more functions from the host", docs: docs}]
    end
  end
end
