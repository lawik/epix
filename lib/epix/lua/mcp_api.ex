defmodule Epix.Lua.McpApi do
  @moduledoc """
  MCP servers as Lua tables: each granted server's tools are callable as
  `mcp.<server>.<tool>(arguments)`, with `arguments` a Lua table.

  The model does not get a function-calling tool per MCP tool: it reaches them
  from Lua like every other host capability, so it can call several in one run,
  loop over results, and keep intermediate data out of its context. That is the
  same reasoning as pi's codemode.

    * A call returns the tool's `structuredContent` as a table when the server
      gives one, else its text content as a string. A tool that reports an
      error raises a Lua error with its text (catch it with `pcall`).
    * A server still connecting makes its calls wait (see
      `Epix.Mcp.Client`); `mcp.servers()` lists each server's status.
    * A tool is found by its exact name, or by one differing only in case and
      punctuation (`mcp.github.SearchRepos` for `search_repos`). An unknown name
      raises with the server's tool names.
    * `print(api("mcp"))` lists the servers and their tools with their
      arguments, as they are when it is called.

  `Epix.Session` installs it for its `:mcp` option; to use it directly, add
  `{Epix.Lua.McpApi, %{servers: [{"name", client}]}}` to `:apis`, with `client`
  an `Epix.Mcp.Client` pid or registered name.
  """

  @behaviour Epix.Lua.Api

  alias Epix.Lua.Catalog
  alias Epix.Mcp.Client

  @type arg :: %{servers: [{String.t(), GenServer.server()}]}

  # The tables are made in Lua so each server's can resolve any member to a
  # call; the host function behind them is reachable only through the closure.
  @tables_lua """
  do
    local call = __epix_mcp_call
    for _, server in ipairs(__epix_mcp_servers) do
      mcp[server] = setmetatable({}, {__index = function(_, tool)
        return function(arguments) return call(server, tool, arguments) end
      end})
    end
  end
  __epix_mcp_call = nil
  __epix_mcp_servers = nil
  """

  @impl true
  def install(lua, %{servers: servers}) do
    names = Enum.map(servers, &elem(&1, 0))
    clients = Map.new(servers)

    lua
    |> Lua.set!(["mcp", "servers"], fn _args, lua -> encode(lua, server_list(servers)) end)
    |> Lua.set!([:__epix_mcp_servers], names)
    |> Lua.set!([:__epix_mcp_call], fn args, lua -> call(lua, clients, args) end)
    |> then(fn lua ->
      {_, lua} = Lua.eval!(lua, @tables_lua, source: "epix-api")
      lua
    end)
  end

  @impl true
  def summary(%{servers: servers}) do
    {"mcp", "tools from MCP servers: " <> Enum.map_join(servers, ", ", &elem(&1, 0))}
  end

  @impl true
  def docs(%{servers: servers}) do
    """
    Tools from MCP servers, called as `mcp.<server>.<tool>(arguments)` with a table
    of arguments. A call returns the tool's structured result as a table, or its
    text; a tool that fails raises an error (use `pcall` to handle it).
    `mcp.servers()` lists the servers and whether they are connected.

    #{Enum.map_join(servers, "\n", &server_docs/1)}
    """
  end

  # --- calls ---

  defp call(lua, clients, [server, tool | rest]) when is_binary(server) and is_binary(tool) do
    client = Map.fetch!(clients, server)
    arguments = arguments(lua, List.first(rest))
    name = resolve!(client, server, tool)

    case Client.call_tool(client, name, arguments) do
      {:ok, %{"isError" => true} = result} ->
        raise Lua.RuntimeException, "mcp.#{server}.#{name} failed: #{text(result)}"

      {:ok, result} ->
        encode(lua, value(result))

      {:error, reason} ->
        raise Lua.RuntimeException, "mcp.#{server}.#{name}: #{format(reason)}"
    end
  end

  defp call(_lua, _clients, _args),
    do: raise(Lua.RuntimeException, "call MCP tools as mcp.<server>.<tool>({arguments})")

  # The tool's own name: exact, else the one that matches ignoring case and
  # punctuation. Unknown names raise with what there is.
  defp resolve!(client, server, tool) do
    case Client.tools(client) do
      {:ok, tools} ->
        names = Enum.map(tools, & &1.name)
        wanted = Catalog.comparable(tool)

        cond do
          tool in names ->
            tool

          match = Enum.find(names, &(Catalog.comparable(&1) == wanted)) ->
            match

          true ->
            raise Lua.RuntimeException,
                  "mcp.#{server} has no tool #{tool}. Its tools: #{Enum.join(names, ", ")}"
        end

      {:error, reason} ->
        raise Lua.RuntimeException, "mcp.#{server}: #{format(reason)}"
    end
  end

  defp arguments(_lua, nil), do: %{}

  defp arguments(lua, value) do
    case value |> then(&Lua.decode!(lua, &1)) |> json() do
      %{} = map -> map
      [] -> %{}
      _other -> raise Lua.RuntimeException, "MCP tool arguments must be a table of named values"
    end
  end

  # A decoded Lua table is a list of {key, value} pairs: a sequence becomes a
  # list, anything else an object with string keys.
  defp json([]), do: []

  defp json(pairs) when is_list(pairs) do
    cond do
      not Enum.all?(pairs, &match?({_, _}, &1)) -> Enum.map(pairs, &json/1)
      sequence?(pairs) -> pairs |> Enum.sort() |> Enum.map(&json(elem(&1, 1)))
      true -> Map.new(pairs, fn {key, value} -> {to_string(key), json(value)} end)
    end
  end

  defp json(value), do: value

  defp sequence?(pairs),
    do: pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..length(pairs))

  defp value(%{"structuredContent" => structured}) when structured != nil, do: structured
  defp value(result), do: text(result)

  defp text(%{"content" => content}) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => type} -> "[#{type}]"
      _other -> ""
    end)
  end

  defp text(_result), do: ""

  defp encode(lua, value) do
    {encoded, lua} = Lua.encode!(lua, value)
    {[encoded], lua}
  end

  defp format({:not_connected, reason}), do: "not connected (#{reason})"
  defp format(:timeout), do: "timed out"
  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)

  # --- listing ---

  defp server_list(servers) do
    for {name, client} <- servers do
      %{"name" => name, "status" => status_text(Client.status(client))}
    end
  end

  defp status_text(:ready), do: "connected"
  defp status_text(:connecting), do: "connecting"
  defp status_text({:failed, reason}), do: "failed: #{reason}"

  defp server_docs({name, client}) do
    case Client.status(client) do
      :ready ->
        {:ok, tools} = Client.tools(client, 1_000)
        "`mcp.#{name}`:\n" <> Enum.map_join(tools, "\n", &tool_docs(name, &1))

      other ->
        "`mcp.#{name}`: #{status_text(other)}; its tools are listed here once it connects."
    end
  end

  defp tool_docs(server, tool) do
    description = tool.description |> String.split("\n") |> hd() |> String.slice(0, 200)
    "- `mcp.#{server}.#{tool.name}(#{signature(tool.input_schema)})` — #{description}"
  end

  # `{a: number, b?: string}` from a JSON Schema object.
  defp signature(%{"properties" => properties} = schema) when map_size(properties) > 0 do
    required = Map.get(schema, "required", [])

    fields =
      Enum.map_join(properties, ", ", fn {key, spec} ->
        optional = if key in required, do: "", else: "?"
        "#{key}#{optional}: #{Map.get(spec, "type", "any")}"
      end)

    "{" <> fields <> "}"
  end

  defp signature(_schema), do: ""
end
