defmodule Epix.Lua.Runtime do
  @moduledoc """
  Stateless Lua execution primitives.

  Every call builds a fresh sandboxed Lua VM with the sandbox APIs installed, so
  runs are isolated from each other. Durable state (the registry of defined tools)
  lives in `Epix.Lua.Sandbox`; this module only knows how to compile and run.

  Results and errors are returned as strings ready to hand back to the model.

  ## Resource limits

  Every VM is built with `limits/0`, overridden per key by a `:limits` keyword
  in the run context (`Epix.Lua.Sandbox`'s `:limits` option), so model-written
  Lua cannot wedge the sandbox: a runaway loop exhausts its instruction budget, unbounded recursion
  hits the call-depth cap, and a string bomb is refused before it is allocated.
  Each surfaces as an ordinary Lua runtime error the model can read and react to
  (and, being catchable, is recoverable with `pcall` inside the script).
  """

  alias Epix.Lua.{Api, BytesApi, FsApi, GitApi, KvApi, TimeApi, WebApi}

  @type result :: {:ok, String.t()} | {:error, String.t()}

  @host_failure "Lua evaluation failed: a host function raised an unexpected error"

  # The budget allows for real work (filling and sorting a 100k-element table
  # takes well under 1M instructions) while ending a `while true do end` in a
  # couple of seconds instead of never.
  @limits [
    max_instructions: 20_000_000,
    max_call_depth: 10_000,
    max_string_bytes: 64 * 1024 * 1024
  ]
  # nil = nothing beyond `time`; otherwise the optionally-present `kv` (store +
  # granted namespaces), `web` (Kagi options), `git` (granted repos), and `fs`
  # (per-namespace file areas) capabilities for this run, plus any host-supplied
  # `Epix.Lua.Api` extensions (`apis`).
  @type ctx ::
          nil
          | %{
              optional(:apis) => [Api.spec()],
              optional(:limits) => keyword(),
              store: Epix.Store.t() | nil,
              namespaces: [String.t()],
              web: keyword() | nil,
              git: %{String.t() => GitApi.repo()} | nil,
              fs: %{root: String.t()} | nil
            }

  @doc "The default resource limits every Lua VM is built with (see the module docs)."
  @spec limits() :: keyword()
  def limits(), do: @limits

  @doc "Evaluates a one-shot Lua snippet. Use `return X` to produce a result."
  @spec eval(String.t(), ctx()) :: result()
  def eval(code, ctx \\ nil) when is_binary(code) do
    run(ctx, fn -> Lua.eval!(build(ctx), code) end)
  end

  @doc """
  Validates that a tool body compiles, given its parameter names.

  Only checks syntax (compile time). References to undefined host functions are
  runtime errors and surface when the tool is run.
  """
  @spec validate_tool([String.t()], String.t()) :: :ok | {:error, String.t()}
  def validate_tool(params, code) when is_list(params) and is_binary(code) do
    script = wrap(params, code) <> "\nreturn true"

    case run(nil, fn -> Lua.eval!(build(nil), script) end) do
      {:ok, _} -> :ok
      {:error, message} -> {:error, message}
    end
  end

  @doc "Runs a stored tool body with the given argument map (string keys)."
  @spec run_tool([String.t()], String.t(), map(), ctx()) :: result()
  def run_tool(params, code, args, ctx \\ nil)
      when is_list(params) and is_binary(code) and is_map(args) do
    lua =
      Enum.reduce(params, build(ctx), fn p, acc ->
        Lua.set!(acc, ["__args", p], Map.get(args, p))
      end)

    call = Enum.map_join(params, ", ", fn p -> "__args.#{p}" end)
    script = wrap(params, code) <> "return __tool(#{call})"
    run(ctx, fn -> Lua.eval!(lua, script) end)
  end

  defp build(nil), do: Lua.new(@limits) |> TimeApi.install() |> BytesApi.install()

  defp build(ctx) when is_map(ctx) do
    @limits
    |> Keyword.merge(Map.get(ctx, :limits) || [])
    |> Lua.new()
    |> TimeApi.install()
    |> BytesApi.install()
    |> maybe_install_kv(ctx)
    |> maybe_install_web(ctx)
    |> maybe_install_git(ctx)
    |> maybe_install_fs(ctx)
    |> Api.install_all(Map.get(ctx, :apis, []))
  end

  defp maybe_install_kv(lua, %{store: store, namespaces: namespaces}) when not is_nil(store),
    do: KvApi.install(lua, %{store: store, namespaces: namespaces})

  defp maybe_install_kv(lua, _ctx), do: lua

  defp maybe_install_web(lua, %{web: opts}) when is_list(opts), do: WebApi.install(lua, opts)
  defp maybe_install_web(lua, _ctx), do: lua

  # Installed only when repos are granted *and* the host has `git`; otherwise the
  # capability silently degrades (the system prompt omits it to match).
  defp maybe_install_git(lua, %{git: repos}) when is_map(repos) and map_size(repos) > 0 do
    if Epix.Git.available?(), do: GitApi.install(lua, %{repos: repos}), else: lua
  end

  defp maybe_install_git(lua, _ctx), do: lua

  # Like git, fs is backed by `Epix.Git`, so it is installed only when a root is
  # configured *and* the host has `git`; otherwise it silently degrades.
  defp maybe_install_fs(lua, %{fs: %{root: root}, namespaces: namespaces}) when is_binary(root) do
    if Epix.Git.available?(),
      do: FsApi.install(lua, %{root: root, namespaces: namespaces}),
      else: lua
  end

  defp maybe_install_fs(lua, _ctx), do: lua

  defp wrap(params, code) do
    "local function __tool(#{Enum.join(params, ", ")})\n#{code}\nend\n"
  end

  # A whole run is one commit: on success, the fs changes accumulated in the VM's
  # private state are persisted; a raised run commits nothing (they die with the VM).
  defp run(ctx, fun) do
    {results, lua} = fun.()

    case commit_fs(ctx, lua) do
      :ok -> {:ok, format(results)}
      {:error, message} -> {:error, message}
    end
  rescue
    # Lua compile/runtime errors are useful to the model, so surface them. Any
    # other exception (e.g. a host FunctionClauseError) would leak Elixir module
    # paths/internals, so report it generically.
    e in Lua.CompilerException -> {:error, Exception.message(e)}
    e in Lua.RuntimeException -> {:error, runtime_message(e)}
    _other -> {:error, @host_failure}
  end

  # lua 1.0 re-raises an exception from inside a host function as the `original`
  # of a Lua.RuntimeException. Lua's own errors carry a Lua VM error there, and an
  # API raising for the model carries plain text; any other exception is a host
  # bug whose message would name Elixir internals.
  defp runtime_message(%Lua.RuntimeException{original: original} = e) do
    if is_exception(original) and not lua_error?(original),
      do: @host_failure,
      else: Exception.message(e)
  end

  defp lua_error?(%module{}), do: String.starts_with?(Atom.to_string(module), "Elixir.Lua.")

  defp commit_fs(%{fs: %{root: root}}, lua) when is_binary(root),
    do: FsApi.commit(root, FsApi.pending(lua))

  defp commit_fs(_ctx, _lua), do: :ok

  # A bare `return` and `return nil` both come back as `[nil]`; show the model
  # the Lua spelling rather than JSON's `null`.
  defp format([]), do: "nil"
  defp format([nil]), do: "nil"
  defp format([value]), do: format_value(value)
  defp format(values), do: "[" <> Enum.map_join(values, ", ", &format_value/1) <> "]"

  # Never inspect/1 the value: function refs, closures, and raw binaries leak
  # Erlang/Elixir internals to the model. Return a neutral placeholder that points
  # at the escape hatch for the common case (binary data).
  @placeholder "<value is not text; if it is binary, view it with bytes.hex/base64/hexdump>"

  defp format_value(value) do
    case Jason.encode(jsonable(value)) do
      {:ok, json} -> json
      {:error, _} -> @placeholder
    end
  catch
    :unencodable -> @placeholder
  end

  # A returned Lua table decodes to a list of {key, value} pairs, which Jason
  # cannot encode. Turn an integer-sequence into a list and any other table into a
  # map so a `return {…}` reaches the model as clean JSON rather than a placeholder.
  defp jsonable([]), do: %{}

  defp jsonable(pairs) when is_list(pairs) do
    cond do
      not Enum.all?(pairs, &match?({_, _}, &1)) -> Enum.map(pairs, &jsonable/1)
      sequence?(pairs) -> pairs |> Enum.sort() |> Enum.map(fn {_i, value} -> jsonable(value) end)
      true -> Map.new(pairs, fn {key, value} -> {jsonable_key(key), jsonable(value)} end)
    end
  end

  defp jsonable(scalar), do: scalar

  # The pairs come in no particular order (lua 1.0 decodes a table through a map),
  # so compare the sorted keys.
  defp sequence?(pairs),
    do: pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..length(pairs))

  # JSON object keys must be strings; Lua's numeric and boolean keys become their
  # string form. A table or function key has no text form.
  defp jsonable_key(key) when is_binary(key), do: key
  defp jsonable_key(key) when is_number(key) or is_boolean(key), do: to_string(key)
  defp jsonable_key(_key), do: throw(:unencodable)
end
