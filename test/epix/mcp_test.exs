defmodule Epix.McpTest do
  @moduledoc """
  The MCP client against a fake stdio server (`test/fixtures/fake_mcp_server.exs`,
  run with `elixir`) and a fake Streamable HTTP server (a plug), and MCP tools
  as the `mcp` Lua table, directly and through a session.
  """
  use ExUnit.Case, async: true

  alias Epix.Lua.{McpApi, Sandbox}
  alias Epix.Mcp.Client

  @moduletag :capture_log

  @server Path.expand("../fixtures/fake_mcp_server.exs", __DIR__)

  defp stdio(opts \\ []), do: {:stdio, "elixir", [@server], opts}

  defp start_client(transport) do
    {:ok, client} = Client.start_link(transport: transport)
    client
  end

  describe "the client over stdio" do
    test "connects, lists every page of tools, and calls them" do
      client = start_client(stdio())

      assert {:ok, tools} = Client.tools(client)
      assert Enum.map(tools, & &1.name) == ["add", "echo_json", "fail"]
      assert Client.status(client) == :ready

      assert {:ok, %{"content" => [%{"text" => "5"}]}} =
               Client.call_tool(client, "add", %{"a" => 2, "b" => 3})

      assert {:ok, %{"isError" => true}} = Client.call_tool(client, "fail", %{})
      assert {:error, "unknown tool"} = Client.call_tool(client, "nope", %{})
    end

    test "callers wait while the server is still connecting" do
      client = start_client(stdio(env: [{"FAKE_MCP_DELAY_MS", "400"}]))
      assert Client.status(client) == :connecting

      assert {:ok, %{"content" => [%{"text" => "3"}]}} =
               Client.call_tool(client, "add", %{"a" => 1, "b" => 2})
    end

    test "a command that cannot start fails every call with the reason" do
      client = start_client({:stdio, "no-such-mcp-server-command", []})
      assert {:failed, "command not found: no-such-mcp-server-command"} = Client.status(client)
      assert {:error, {:not_connected, _}} = Client.tools(client)
    end

    test "stopping the client stops the server process" do
      client = start_client(stdio())
      assert {:ok, _} = Client.tools(client)
      {:os_pid, os_pid} = Port.info(:sys.get_state(client).port, :os_pid)

      GenServer.stop(client)
      Process.sleep(200)
      {_out, status} = System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true)
      assert status != 0
    end
  end

  describe "the client over Streamable HTTP" do
    # A fake server: JSON for initialize and tools/list, an event stream for
    # tools/call, 202 for notifications. Requests are reported to the test.
    defp http_server(test) do
      fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        message = Jason.decode!(body)
        send(test, {:http, message["method"], Plug.Conn.get_req_header(conn, "mcp-session-id")})

        case message do
          %{"method" => "initialize", "id" => id} ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", "sess-1")
            |> json(%{jsonrpc: "2.0", id: id, result: %{protocolVersion: "2025-06-18"}})

          %{"method" => "tools/list", "id" => id} ->
            json(conn, %{jsonrpc: "2.0", id: id, result: %{tools: [%{name: "ping"}]}})

          %{"method" => "tools/call", "id" => id} ->
            event =
              Jason.encode!(%{
                jsonrpc: "2.0",
                id: id,
                result: %{content: [%{type: "text", text: "pong"}]}
              })

            conn
            |> Plug.Conn.put_resp_content_type("text/event-stream")
            |> Plug.Conn.send_resp(200, "event: message\ndata: #{event}\n\n")

          _notification ->
            Plug.Conn.send_resp(conn, 202, "")
        end
      end
    end

    defp json(conn, body) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end

    test "keeps the session id, reads event streams, and sends headers" do
      transport =
        {:http, "http://mcp.test/mcp",
         headers: [{"authorization", "Bearer t"}], req: [plug: http_server(self())]}

      client = start_client(transport)

      assert {:ok, [%{name: "ping"}]} = Client.tools(client)
      assert {:ok, %{"content" => [%{"text" => "pong"}]}} = Client.call_tool(client, "ping", %{})

      assert_received {:http, "initialize", []}
      assert_received {:http, "notifications/initialized", ["sess-1"]}
      assert_received {:http, "tools/list", ["sess-1"]}
      assert_received {:http, "tools/call", ["sess-1"]}
    end
  end

  describe "the mcp Lua table" do
    setup do
      client = start_client(stdio())
      # Connected, so servers() and api() see its tools (calls would wait anyway).
      {:ok, _tools} = Client.tools(client)
      {:ok, sandbox} = Sandbox.start_link(apis: [{McpApi, %{servers: [{"fake", client}]}}])
      %{sandbox: sandbox}
    end

    test "calls tools with a table of arguments", %{sandbox: s} do
      assert Sandbox.eval(s, "return mcp.fake.add({a = 2, b = 3})") == {:ok, ~s("5")}
      assert {:ok, json} = Sandbox.eval(s, "return mcp.fake.echo_json({x = 1, list = {1, 2}})")
      assert Jason.decode!(json) == %{"x" => 1, "list" => [1, 2]}
    end

    test "a tool's error is a Lua error, which pcall catches", %{sandbox: s} do
      assert {:error, "Lua runtime error: mcp.fake.fail failed: it failed" <> _} =
               Sandbox.eval(s, "return mcp.fake.fail({})")

      assert {:ok, json} = Sandbox.eval(s, "local ok, e = pcall(mcp.fake.fail, {}) return ok")
      assert json == "false"
    end

    test "tool names are forgiven their case, and unknown ones list the tools", %{sandbox: s} do
      assert Sandbox.eval(s, "return mcp.fake.ADD({a = 1, b = 1})") == {:ok, ~s("2")}

      assert {:error, message} = Sandbox.eval(s, "return mcp.fake.subtract({})")
      assert message =~ "mcp.fake has no tool subtract. Its tools: add, echo_json, fail"

      assert {:error, message} = Sandbox.eval(s, "return mcp.fkae")
      assert message =~ "mcp.fkae does not exist. mcp has: fake, servers"
    end

    test "servers() and api() say what there is", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, "return mcp.servers()")
      assert Jason.decode!(json) == [%{"name" => "fake", "status" => "connected"}]

      assert {:ok, "`mcp`:" <> docs} = Sandbox.eval(s, ~s<print(api("mcp"))>)
      assert docs =~ "- `mcp.fake.add({a: number, b: number})` — Adds a and b."
      assert docs =~ "- `mcp.fake.echo_json()`"
    end
  end

  describe "a session's :mcp option" do
    test "puts the servers in Lua and the prompt, and stops them with the session" do
      call = %ReqLLM.ToolCall{
        id: "c1",
        type: "function",
        function: %{
          name: "lua_eval",
          arguments: Jason.encode!(%{code: "return mcp.fake.add({a = 4, b = 5})"})
        }
      }

      {:ok, turns} =
        Agent.start_link(fn ->
          [
            %Epix.Loop.Turn{
              message: %ReqLLM.Message{role: :assistant, content: [], tool_calls: [call]},
              tool_calls: [call],
              finish_reason: :tool_calls
            },
            %Epix.Loop.Turn{
              message: ReqLLM.Context.assistant("9"),
              text: "9",
              finish_reason: :stop
            }
          ]
        end)

      model = fn _c, _cfg, _r ->
        {:ok, Agent.get_and_update(turns, fn [t | rest] -> {t, rest} end)}
      end

      {:ok, session} =
        Epix.Session.start_link(model_fun: model, mcp: [{"fake", stdio()}], api_docs: :index)

      test = self()

      emit = fn
        {:tool_result, %{body: body}} -> send(test, {:body, body})
        _ -> :ok
      end

      assert {:ok, "9"} = Epix.Session.run(session, "add", emit: emit)
      assert_received {:body, ~s("9")}

      [system | _] = Epix.Session.context(session).messages
      assert hd(system.content).text =~ "- `mcp` — tools from MCP servers: fake"

      [{_, %{servers: [{"fake", client}]}}] =
        for {Epix.Lua.McpApi, _} = api <- :sys.get_state(Epix.Session.sandbox(session)).apis,
            do: api

      ref = Process.monitor(client)
      GenServer.stop(session)
      assert_receive {:DOWN, ^ref, :process, ^client, _}
    end
  end
end
