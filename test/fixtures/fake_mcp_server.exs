# A tiny MCP server over stdio for Epix.Mcp tests: newline-delimited JSON-RPC,
# tools/list in two pages, three tools. FAKE_MCP_DELAY_MS delays the answer to
# initialize, to exercise callers waiting while a client connects.
defmodule FakeMcpServer do
  @tools [
    %{
      "name" => "add",
      "description" => "Adds a and b.\nSecond line.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "number"}, "b" => %{"type" => "number"}},
        "required" => ["a", "b"]
      }
    },
    %{"name" => "echo_json", "description" => "Returns its arguments as structured content."},
    %{"name" => "fail", "description" => "Always reports an error."}
  ]

  def main do
    IO.puts(:stderr, "fake server starting (stderr noise)")
    loop()
  end

  defp loop do
    case IO.read(:stdio, :line) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        line |> String.trim() |> handle()
        loop()
    end
  end

  defp handle(""), do: :ok

  defp handle(line) do
    message = JSON.decode!(line)
    if reply = reply(message), do: IO.write(JSON.encode!(reply) <> "\n")
  end

  defp reply(%{"id" => id, "method" => "initialize"}) do
    delay = String.to_integer(System.get_env("FAKE_MCP_DELAY_MS", "0"))
    Process.sleep(delay)

    result(id, %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{"tools" => %{}},
      "serverInfo" => %{"name" => "fake", "version" => "1"}
    })
  end

  defp reply(%{"id" => id, "method" => "tools/list", "params" => %{"cursor" => "2"}}),
    do: result(id, %{"tools" => tl(@tools)})

  defp reply(%{"id" => id, "method" => "tools/list"}),
    do: result(id, %{"tools" => [hd(@tools)], "nextCursor" => "2"})

  defp reply(%{
         "id" => id,
         "method" => "tools/call",
         "params" => %{"name" => "add", "arguments" => args}
       }),
       do:
         result(id, %{
           "content" => [%{"type" => "text", "text" => to_string(args["a"] + args["b"])}]
         })

  defp reply(%{
         "id" => id,
         "method" => "tools/call",
         "params" => %{"name" => "echo_json", "arguments" => args}
       }) do
    result(id, %{
      "content" => [%{"type" => "text", "text" => JSON.encode!(args)}],
      "structuredContent" => args
    })
  end

  defp reply(%{"id" => id, "method" => "tools/call", "params" => %{"name" => "fail"}}),
    do:
      result(id, %{"content" => [%{"type" => "text", "text" => "it failed"}], "isError" => true})

  defp reply(%{"id" => id, "method" => "tools/call"}),
    do: %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32602, "message" => "unknown tool"}
    }

  defp reply(_notification), do: nil

  defp result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
end

FakeMcpServer.main()
