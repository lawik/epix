defmodule Epix.Mcp.Client do
  @moduledoc """
  A minimal Model Context Protocol client: one process per server.

  It connects on start (`initialize`, then `tools/list`) and serves `tools/1` and
  `call_tool/4`. While it is still connecting, callers wait rather than fail, as
  with pi's pending namespaces: a server that takes a few seconds to start (an
  `npx` package, say) is usable from the first run. A server that fails to
  connect within `:connect_timeout` answers every call with the reason.

  Transports:

    * `{:stdio, command, args}` or `{:stdio, command, args, opts}` - a local
      server as a child process speaking newline-delimited JSON-RPC on stdin and
      stdout. `opts`: `env: [{name, value}]`, and `stderr: :inherit` to let the
      server's log output through (by default it is discarded, since it would
      land on the host's terminal). It is closed (stdin EOF, then SIGTERM) when
      the client stops. A server that starts processes of its own and leaves them behind
      on exit (some `npx` wrappers) may need a process supervisor such as
      MuonTrap around its command.
    * `{:http, url}` or `{:http, url, headers: [...], req: [...]}` - a remote
      server over Streamable HTTP. `headers` carries authorization (a bearer
      token); OAuth flows are not implemented. `req` is passed to `Req`.

  Only tools are supported (not resources, prompts or sampling). The server's
  `notifications/tools/list_changed` refreshes the tool list, and its `ping`
  requests are answered.
  """

  use GenServer

  require Logger

  @protocol "2025-06-18"
  @connect_timeout 30_000
  @call_timeout 60_000

  @type transport ::
          {:stdio, String.t(), [String.t()]}
          | {:stdio, String.t(), [String.t()], keyword()}
          | {:http, String.t()}
          | {:http, String.t(), keyword()}

  @type tool :: %{
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:input_schema) => map()
        }

  @doc """
  Starts a client. Options: `:transport` (required), `:name`,
  `:connect_timeout` (ms, default #{@connect_timeout}).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "The server's tools, waiting while it connects."
  @spec tools(GenServer.server(), timeout()) :: {:ok, [tool()]} | {:error, term()}
  def tools(client, timeout \\ @connect_timeout), do: call(client, :tools, timeout)

  @doc "Whether the client is `:connecting`, `:ready` or `{:failed, reason}`. Never waits."
  @spec status(GenServer.server()) :: :connecting | :ready | {:failed, term()}
  def status(client), do: GenServer.call(client, :status)

  @doc """
  Calls a tool. Returns the MCP result (`%{"content" => [...], ...}`, with
  `"isError"` set when the tool failed), waiting while the client connects.
  """
  @spec call_tool(GenServer.server(), String.t(), map(), timeout()) ::
          {:ok, map()} | {:error, term()}
  def call_tool(client, name, arguments, timeout \\ @call_timeout),
    do: call(client, {:call_tool, name, arguments}, timeout)

  defp call(client, request, timeout) do
    GenServer.call(client, request, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {reason, _} -> {:error, {:client_down, reason}}
  end

  # --- server ---

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      transport: opts |> Keyword.fetch!(:transport) |> normalize(),
      port: nil,
      buffer: "",
      session_id: nil,
      status: :connecting,
      tools: [],
      waiting: [],
      pending: %{},
      next_id: 1
    }

    Process.send_after(
      self(),
      :connect_timeout,
      Keyword.get(opts, :connect_timeout, @connect_timeout)
    )

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    state = open(state)

    params = %{
      protocolVersion: @protocol,
      capabilities: %{},
      clientInfo: %{name: "epix", version: version()}
    }

    {:noreply, request(state, "initialize", params, :initialize)}
  rescue
    exception -> {:noreply, fail(state, Exception.message(exception))}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call(request, from, %{status: :connecting} = state),
    do: {:noreply, %{state | waiting: state.waiting ++ [{from, request}]}}

  def handle_call(_request, _from, %{status: {:failed, reason}} = state),
    do: {:reply, {:error, {:not_connected, reason}}, state}

  def handle_call(:tools, _from, state), do: {:reply, {:ok, state.tools}, state}

  def handle_call({:call_tool, name, arguments}, from, state) do
    params = %{name: name, arguments: arguments}
    {:noreply, request(state, "tools/call", params, {:reply, from})}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {lines, rest} = split_lines(state.buffer <> data)
    state = Enum.reduce(lines, %{state | buffer: rest}, &handle_line/2)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    {:noreply, fail(%{state | port: nil}, "the server exited with status #{code}")}
  end

  def handle_info({:http_response, response}, state),
    do: {:noreply, handle_message(response, state)}

  def handle_info({:http_failed, id, reason}, state) do
    {purpose, pending} = Map.pop(state.pending, id)
    {:noreply, resolve(%{state | pending: pending}, purpose, {:error, reason})}
  end

  def handle_info(:connect_timeout, %{status: :connecting} = state),
    do: {:noreply, fail(state, "no answer within the connect timeout")}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port) do
    os_pid = Port.info(port, :os_pid)
    Port.close(port)

    with {:os_pid, pid} <- os_pid do
      System.cmd("kill", ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  def terminate(_reason, _state), do: :ok

  # --- protocol ---

  defp request(state, method, params, purpose) do
    id = state.next_id
    message = %{jsonrpc: "2.0", id: id, method: method, params: params}
    state = %{state | next_id: id + 1, pending: Map.put(state.pending, id, purpose)}
    transmit(state, message, id)
  end

  defp notify(state, method), do: transmit(state, %{jsonrpc: "2.0", method: method}, nil)

  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, message} when is_map(message) -> handle_message(message, state)
      _not_json -> state
    end
  end

  # A response to one of ours.
  defp handle_message(%{"id" => id} = message, state)
       when is_map_key(message, "result") or is_map_key(message, "error") do
    {purpose, pending} = Map.pop(state.pending, id)

    outcome =
      if message["error"],
        do: {:error, rpc_error(message["error"])},
        else: {:ok, message["result"]}

    resolve(%{state | pending: pending}, purpose, outcome)
  end

  # A request from the server.
  defp handle_message(%{"id" => id, "method" => "ping"}, state),
    do: transmit(state, %{jsonrpc: "2.0", id: id, result: %{}}, nil)

  defp handle_message(%{"id" => id, "method" => _method}, state) do
    error = %{code: -32_601, message: "not supported by this client"}
    transmit(state, %{jsonrpc: "2.0", id: id, error: error}, nil)
  end

  defp handle_message(
         %{"method" => "notifications/tools/list_changed"},
         %{status: :ready} = state
       ),
       do: request(state, "tools/list", %{}, {:tools, []})

  defp handle_message(_notification, state), do: state

  defp resolve(state, :initialize, {:ok, _result}) do
    state |> notify("notifications/initialized") |> request("tools/list", %{}, {:tools, []})
  end

  defp resolve(state, {:tools, acc}, {:ok, %{"tools" => tools} = result}) do
    acc = acc ++ Enum.map(tools, &tool/1)

    case result["nextCursor"] do
      cursor when is_binary(cursor) ->
        request(state, "tools/list", %{cursor: cursor}, {:tools, acc})

      _done ->
        ready(%{state | tools: acc})
    end
  end

  defp resolve(state, {:reply, from}, outcome) do
    GenServer.reply(from, outcome)
    state
  end

  defp resolve(state, purpose, {:error, reason}) when purpose != nil,
    do: fail(state, "could not connect: #{format_reason(reason)}")

  defp resolve(state, _purpose, _outcome), do: state

  # Callers that waited for the connection are served in the order they came.
  defp ready(state) do
    Enum.reduce(state.waiting, %{state | status: :ready, waiting: []}, fn {from, request}, acc ->
      case handle_call(request, from, acc) do
        {:reply, reply, acc} ->
          GenServer.reply(from, reply)
          acc

        {:noreply, acc} ->
          acc
      end
    end)
  end

  defp fail(%{status: {:failed, _}} = state, _reason), do: state

  defp fail(state, reason) do
    Logger.warning("Epix.Mcp.Client: #{reason}")

    for {from, _request} <- state.waiting,
        do: GenServer.reply(from, {:error, {:not_connected, reason}})

    for {_id, {:reply, from}} <- state.pending,
        do: GenServer.reply(from, {:error, {:not_connected, reason}})

    %{state | status: {:failed, reason}, waiting: [], pending: %{}}
  end

  defp tool(%{"name" => name} = tool) do
    %{
      name: name,
      description: tool["description"] || "",
      input_schema: tool["inputSchema"] || %{}
    }
  end

  defp rpc_error(%{"message" => message}), do: message
  defp rpc_error(error), do: inspect(error)

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  # --- transports ---

  defp normalize({:stdio, command, args}), do: {:stdio, command, args, []}
  defp normalize({:http, url}), do: {:http, url, []}
  defp normalize({kind, _, _, _} = transport) when kind in [:stdio], do: transport
  defp normalize({:http, _url, opts} = transport) when is_list(opts), do: transport

  defp open(%{transport: {:stdio, command, args, opts}} = state) do
    executable = System.find_executable(command) || raise "command not found: #{command}"

    env =
      for {key, value} <- Keyword.get(opts, :env, []), do: {to_charlist(key), to_charlist(value)}

    # By default the server's stderr is discarded through a shell that then execs
    # the server, so the port's os_pid is the server's own.
    {program, argv} =
      if Keyword.get(opts, :stderr) == :inherit,
        do: {executable, args},
        else: {"/bin/sh", ["-c", ~s(exec "$0" "$@" 2>/dev/null), executable | args]}

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: argv,
        env: env
      ])

    %{state | port: port}
  end

  defp open(%{transport: {:http, _url, _opts}} = state), do: state

  defp transmit(%{transport: {:stdio, _, _, _}, port: port} = state, message, _id)
       when is_port(port) do
    Port.command(port, [Jason.encode!(message), "\n"])
    state
  end

  defp transmit(%{transport: {:http, url, opts}} = state, message, id) do
    client = self()
    headers = http_headers(state, Keyword.get(opts, :headers, []))
    req_opts = Keyword.get(opts, :req, [])

    # The initialize response carries the session id later requests must send,
    # so it is awaited here; everything else is answered asynchronously.
    if message[:method] == "initialize" do
      post(url, message, headers, req_opts, client, id)
      receive_session_id(state)
    else
      Task.start(fn -> post(url, message, headers, req_opts, client, id) end)
      state
    end
  end

  defp transmit(state, _message, _id), do: state

  defp http_headers(state, extra) do
    base = [
      {"accept", "application/json, text/event-stream"},
      {"mcp-protocol-version", @protocol}
    ]

    session = if state.session_id, do: [{"mcp-session-id", state.session_id}], else: []
    base ++ session ++ extra
  end

  defp post(url, message, headers, req_opts, client, id) do
    case Req.post(
           url,
           [json: message, headers: headers, retry: false, decode_body: false] ++ req_opts
         ) do
      {:ok, %{status: status} = response} when status in 200..299 ->
        session = response |> Req.Response.get_header("mcp-session-id") |> List.first()
        if session, do: send(client, {:http_session, session})
        for decoded <- decode_body(response), do: send(client, {:http_response, decoded})

      {:ok, %{status: status}} when id != nil ->
        send(client, {:http_failed, id, "HTTP #{status}"})

      {:error, exception} when id != nil ->
        send(client, {:http_failed, id, Exception.message(exception)})

      _notification_result ->
        :ok
    end
  end

  defp receive_session_id(state) do
    receive do
      {:http_session, session} -> %{state | session_id: session}
    after
      0 -> state
    end
  end

  # A JSON body, or the JSON-RPC messages of a short event stream.
  defp decode_body(%{body: body} = response) when is_binary(body) and body != "" do
    content_type = response |> Req.Response.get_header("content-type") |> List.first("")

    if String.starts_with?(content_type, "text/event-stream") do
      for "data:" <> data <- String.split(body, ~r/\r?\n/),
          {:ok, decoded} <- [Jason.decode(String.trim(data))],
          is_map(decoded),
          do: decoded
    else
      case Jason.decode(body) do
        {:ok, list} when is_list(list) -> Enum.filter(list, &is_map/1)
        {:ok, map} when is_map(map) -> [map]
        _other -> []
      end
    end
  end

  defp decode_body(_response), do: []

  defp split_lines(data) do
    parts = String.split(data, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp version() do
    case Application.spec(:epix, :vsn) do
      nil -> "0.0.0"
      vsn -> to_string(vsn)
    end
  end
end
