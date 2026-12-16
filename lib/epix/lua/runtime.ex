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

  ## Discovery and forgiving names

  `api()` lists the run's API tables in one line each, and `api("fs")` returns
  one table's docs (`Epix.Lua.Catalog`), so the model can look up what the
  prompt only indexes. A member read from an API table that differs from one
  member only in case or punctuation is that member (`time.Now()` is
  `time.now()`), as is a global spelled like an API table (`Time`); reading a
  member that does not exist raises an error that lists the table's members,
  instead of Lua's "attempt to call a nil value".

  ## Output

  `print` goes to the model, not the host's stdout: what a run prints comes back
  ahead of its return value (`=> value`), and ahead of the error when it fails, so
  a script can print what it found as it goes. A run keeps the first
  #{div(64 * 1024, 1024)} KiB it prints and says how much it dropped.
  """

  alias Epix.Lua.{Api, BytesApi, Catalog, FsApi, GitApi, KvApi, TimeApi, WebApi}

  @type result :: {:ok, String.t()} | {:error, String.t()}

  @host_failure "Lua evaluation failed: a host function raised an unexpected error"

  # What `print` collected during the current run. Lua runs inside the calling
  # (sandbox) process one run at a time, and the buffer must survive a run that
  # raises, so it lives in the process dictionary, reset by each run.
  @output_key {__MODULE__, :output}
  @max_output 64 * 1024

  # Replaces the stdlib `print` (which writes to the host's stdout) with one that
  # formats like Lua's, via `tostring`, and hands the line to the host. The host
  # function is reachable only through the closure.
  # Chunks epix compiles into every VM; errors raised in them say only what went
  # wrong, not where in this code (the model did not write it).
  @source "epix-api"

  # Every global table but the standard libraries is an API table: its unknown
  # members raise with the list of members, a member differing only in case or
  # punctuation resolves to it, and so does a global spelled like an API table.
  @forgiving_lua """
  do
    local std = {string = true, table = true, math = true, utf8 = true, coroutine = true,
      _G = true, os = true, io = true, debug = true, package = true}
    local lower, gsub, sub, sort, concat = string.lower, string.gsub, string.sub, table.sort, table.concat
    local function norm(s) return (gsub(lower(s), "[%p%s]", "")) end
    local apis = {}
    for name, t in pairs(_G) do
      if type(t) == "table" and not std[name] and sub(name, 1, 2) ~= "__" then apis[name] = t end
    end
    for name, t in pairs(apis) do
      setmetatable(t, {__index = function(tbl, key)
        if type(key) ~= "string" then return nil end
        local want, hit, count, members = norm(key), nil, 0, {}
        for k in pairs(tbl) do
          members[#members + 1] = k
          if norm(k) == want then hit, count = k, count + 1 end
        end
        if count == 1 then return rawget(tbl, hit) end
        sort(members)
        error(name .. "." .. key .. " does not exist. " .. name .. " has: " ..
          concat(members, ", ") .. '. print(api("' .. name .. '")) shows how to use them.', 0)
      end})
    end
    setmetatable(_G, {__index = function(_, key)
      if type(key) ~= "string" then return nil end
      local want = norm(key)
      for name, t in pairs(apis) do if norm(name) == want then return t end end
      return nil
    end})
  end
  """

  @print_lua """
  do
    local emit, tostring, select, concat = __epix_print, tostring, select, table.concat
    print = function(...)
      local parts = {}
      for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
      emit(concat(parts, "\\t"))
    end
  end
  __epix_print = nil
  """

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

  defp build(nil) do
    Lua.new(@limits)
    |> install_print()
    |> TimeApi.install()
    |> BytesApi.install()
    |> install_discovery(Catalog.entries())
  end

  defp build(ctx) when is_map(ctx) do
    @limits
    |> Keyword.merge(Map.get(ctx, :limits) || [])
    |> Lua.new()
    |> install_print()
    |> TimeApi.install()
    |> BytesApi.install()
    |> maybe_install_kv(ctx)
    |> maybe_install_web(ctx)
    |> maybe_install_git(ctx)
    |> maybe_install_fs(ctx)
    |> Api.install_all(Map.get(ctx, :apis, []))
    |> install_discovery(catalog(ctx))
  end

  # The tables this run has, as the maybe_install_* functions decide.
  defp catalog(ctx) do
    git? = Epix.Git.available?()

    Catalog.entries(
      storage: Map.get(ctx, :store) != nil,
      web: is_list(Map.get(ctx, :web)),
      git: git? and is_map(ctx[:git]) and map_size(ctx[:git]) > 0,
      fs: git? and match?(%{root: root} when is_binary(root), ctx[:fs]),
      apis: Map.get(ctx, :apis, [])
    )
  end

  defp install_discovery(lua, entries) do
    lua = Lua.set!(lua, [:api], fn args -> [Catalog.lookup(entries, api_name(args))] end)
    {_, lua} = Lua.eval!(lua, @forgiving_lua, source: @source)
    lua
  end

  defp api_name([name | _]) when is_binary(name), do: name
  defp api_name(_args), do: nil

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

  defp install_print(lua) do
    lua = Lua.set!(lua, [:__epix_print], fn [line] -> collect(line) end)
    {_, lua} = Lua.eval!(lua, @print_lua, source: @source)
    lua
  end

  defp collect(line) when is_binary(line) do
    {lines, size, dropped} = Process.get(@output_key, {[], 0, 0})
    bytes = byte_size(line) + 1

    Process.put(
      @output_key,
      if(size + bytes <= @max_output,
        do: {[line | lines], size + bytes, dropped},
        else: {lines, size, dropped + bytes}
      )
    )

    []
  end

  defp take_output() do
    case Process.delete(@output_key) do
      {[], _size, 0} ->
        nil

      {lines, _size, 0} ->
        lines |> Enum.reverse() |> Enum.join("\n")

      {lines, _size, dropped} ->
        Enum.join(Enum.reverse(["[print output: #{dropped} more bytes dropped]" | lines]), "\n")

      nil ->
        nil
    end
  end

  # Printed output leads; a return value after it is marked as one. A bare
  # `return` after printing adds nothing.
  defp with_output({status, text}, nil), do: {status, text}
  defp with_output({:ok, "nil"}, output), do: {:ok, output}
  defp with_output({:ok, text}, output), do: {:ok, output <> "\n=> " <> text}
  defp with_output({:error, text}, output), do: {:error, output <> "\n" <> text}

  defp wrap(params, code) do
    "local function __tool(#{Enum.join(params, ", ")})\n#{code}\nend\n"
  end

  # A whole run is one commit: on success, the fs changes accumulated in the VM's
  # private state are persisted; a raised run commits nothing (they die with the VM).
  defp run(ctx, fun) do
    Process.delete(@output_key)
    ctx |> execute(fun) |> with_output(take_output())
  end

  defp execute(ctx, fun) do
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
      else: e |> Exception.message() |> String.replace(~r/ \(at #{@source}:\d+\)/, "")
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
