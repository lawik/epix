defmodule Epix.Backend.ReqLLMTest do
  @moduledoc """
  Drives the default backend through req_llm's real OpenAI provider and HTTP
  stack, against a canned OpenAI-compatible endpoint on localhost. Nothing leaves
  the machine, but everything from request encoding to SSE decoding is real.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Epix.{Abort, Session}
  alias Epix.Backend.ReqLLM, as: Backend
  alias Epix.Loop.{Config, Turn}
  alias Epix.Runner.Ctx

  # --- a tiny OpenAI-compatible server ---

  # Serves one canned SSE response per connection, in order, and reports each
  # decoded request body to the test process.
  defp start_server(responses) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    test = self()
    server = spawn(fn -> serve(listen, responses, test) end)
    :ok = :gen_tcp.controlling_process(listen, server)
    on_exit(fn -> Process.exit(server, :kill) end)
    "http://127.0.0.1:#{port}/v1"
  end

  defp serve(_listen, [], _test), do: :ok

  defp serve(listen, [events | rest], test) do
    {:ok, socket} = :gen_tcp.accept(listen)
    {request_line, body} = read_request(socket)
    send(test, {:request, request_line, Jason.decode!(body)})

    :gen_tcp.send(socket, [
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n",
      Enum.map(events, &["data: ", &1, "\n\n"])
    ])

    :gen_tcp.close(socket)
    serve(listen, rest, test)
  end

  defp read_request(socket, acc \\ "") do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data

    case :binary.split(acc, "\r\n\r\n") do
      [head, body] ->
        [request_line | headers] = String.split(head, "\r\n")
        {request_line, read_body(socket, body, content_length(headers))}

      [_partial] ->
        read_request(socket, acc)
    end
  end

  defp content_length(headers) do
    Enum.find_value(headers, 0, fn header ->
      case String.split(header, ":", parts: 2) do
        [name, value] ->
          if String.downcase(name) == "content-length",
            do: value |> String.trim() |> String.to_integer()

        _ ->
          nil
      end
    end)
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: body

  defp read_body(socket, body, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, body <> data, length)
  end

  # --- canned chat-completion stream events ---

  defp chunk(delta, finish_reason \\ nil, extra \\ %{}) do
    Jason.encode!(
      Map.merge(
        %{
          "id" => "chatcmpl-1",
          "object" => "chat.completion.chunk",
          "created" => 1,
          "model" => "test-model",
          "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}]
        },
        extra
      )
    )
  end

  defp usage(prompt, completion) do
    %{
      "usage" => %{
        "prompt_tokens" => prompt,
        "completion_tokens" => completion,
        "total_tokens" => prompt + completion
      }
    }
  end

  defp text_stream(parts) do
    [chunk(%{"role" => "assistant", "content" => ""})] ++
      Enum.map(parts, &chunk(%{"content" => &1})) ++
      [chunk(%{}, "stop", usage(5, 2)), "[DONE]"]
  end

  defp tool_stream(id, name, args) do
    {first, second} = String.split_at(args, div(String.length(args), 2))

    [
      chunk(%{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => first}
          }
        ]
      }),
      chunk(%{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => second}}]}),
      chunk(%{}, "tool_calls", usage(9, 4)),
      "[DONE]"
    ]
  end

  defp config(base_url, opts \\ []) do
    struct(
      Config,
      [model: Epix.Model.model("openai:test-model", base_url), api_key: "test-key"] ++ opts
    )
  end

  defp ctx(abort \\ Abort.new()) do
    test = self()
    %Ctx{emit: fn event -> send(test, {:emit, event}) end, abort: abort}
  end

  defp context(prompt), do: ReqLLM.Context.new([ReqLLM.Context.user(prompt)])

  describe "call/3" do
    test "streams a text turn, emitting deltas and reporting usage" do
      base_url = start_server([text_stream(["Hel", "lo"])])

      assert {:ok, %Turn{text: "Hello", finish_reason: :stop, tool_calls: [], usage: usage}} =
               Backend.call(context("hi"), config(base_url), ctx())

      assert %{input_tokens: 5, output_tokens: 2} = usage
      assert_received {:emit, {:text_delta, "Hel"}}
      assert_received {:emit, {:text_delta, "lo"}}

      assert_received {:request, "POST /v1/chat/completions HTTP/1.1", body}
      assert body["model"] == "test-model"
      assert body["stream"] == true
      assert [%{"role" => "user", "content" => content}] = body["messages"]
      assert content == "hi" or match?([%{"text" => "hi"}], content)
    end

    test "assembles a tool call streamed in fragments" do
      args = ~s({"code":"return 2 + 2"})
      base_url = start_server([tool_stream("call_1", "lua_eval", args)])
      config = config(base_url, tools: Epix.Tools.specs())

      assert {:ok, %Turn{finish_reason: :tool_calls, tool_calls: [call]}} =
               Backend.call(context("add"), config, ctx())

      assert call.id == "call_1"
      assert call.function.name == "lua_eval"
      assert Jason.decode!(call.function.arguments) == %{"code" => "return 2 + 2"}

      assert_received {:request, _line, body}
      names = Enum.map(body["tools"], & &1["function"]["name"])
      assert "lua_eval" in names
    end

    # A raw newline inside a JSON string: what a model writing Lua emits most
    # often, and what req_llm's strict decoder drops.
    test "repairs tool-call arguments that are almost JSON, in the turn and its message" do
      args = "{\"code\":\"local x = 19\nreturn x + 23\"}"
      base_url = start_server([tool_stream("call_1", "lua_eval", args)])
      config = config(base_url, tools: Epix.Tools.specs())

      {result, _log} = with_log(fn -> Backend.call(context("add"), config, ctx()) end)
      assert {:ok, %Turn{tool_calls: [call], message: message}} = result

      assert Jason.decode!(call.function.arguments) == %{"code" => "local x = 19\nreturn x + 23"}
      assert [history_call] = message.tool_calls
      assert history_call.function.arguments == call.function.arguments
    end

    test "arguments past repair reach the tool as the model sent them" do
      args = ~s<{"code": "print("a", "b")"}>
      base_url = start_server([tool_stream("call_1", "lua_eval", args)])
      config = config(base_url, tools: Epix.Tools.specs())

      {result, _log} = with_log(fn -> Backend.call(context("x"), config, ctx()) end)
      assert {:ok, %Turn{tool_calls: [call]}} = result
      assert call.function.arguments == args

      assert {:error, "the arguments are not valid JSON (" <> rest} =
               Session.parse_args(call.function.arguments)

      assert rest =~ ~s<Received: {"code": "print("a", "b")"}>
    end

    test "sends the configured sampling options" do
      base_url = start_server([text_stream(["ok"])])
      config = config(base_url, temperature: 0.25, max_tokens: 64)

      assert {:ok, %Turn{text: "ok"}} = Backend.call(context("x"), config, ctx())
      assert_received {:request, _line, body}
      assert body["temperature"] == 0.25
      assert body["max_tokens"] == 64 or body["max_completion_tokens"] == 64
    end

    test "with no max_tokens set, sends the budget derived from the window" do
      base_url = start_server([text_stream(["ok"])])
      config = config(base_url, context_window: 8_192)

      assert {:ok, %Turn{text: "ok"}} = Backend.call(context("x"), config, ctx())
      assert_received {:request, _line, body}
      assert body["max_tokens"] == 2_048 or body["max_completion_tokens"] == 2_048
    end

    test "a request that cannot be built is an error, not a crash" do
      config = %Config{model: nil, api_key: "k"}

      assert {:error, message} = Backend.call(context("x"), config, ctx())
      assert is_binary(message)
    end

    test "a pre-cancelled call reports :cancelled" do
      base_url = start_server([text_stream(["never", "seen"])])
      abort = Abort.new()
      Abort.cancel(abort)

      assert {:error, :cancelled} = Backend.call(context("x"), config(base_url), ctx(abort))
    end
  end

  describe "through a session" do
    test "Lua sent as almost-JSON still runs" do
      broken = "{\"code\":\"local x = 19\n\treturn x + 23\"}"

      base_url =
        start_server([tool_stream("call_1", "lua_eval", broken), text_stream(["42."])])

      {:ok, session} =
        Session.start_link(
          model: Epix.Model.model("openai:test-model", base_url),
          api_key: "test-key"
        )

      {result, _log} = with_log(fn -> Session.run(session, "What is 19 + 23?") end)
      assert result == {:ok, "42."}

      assert_received {:request, _line, _first}
      assert_received {:request, _line, second}

      assert [%{"tool_calls" => [%{"function" => %{"arguments" => sent}}]}] =
               Enum.filter(second["messages"], &(&1["role"] == "assistant"))

      assert Jason.decode!(sent) == %{"code" => "local x = 19\n\treturn x + 23"}
      assert Enum.find(second["messages"], &(&1["role"] == "tool"))["content"] == "42"
    end

    test "a tool-using run goes model -> Lua sandbox -> model over real HTTP" do
      base_url =
        start_server([
          tool_stream("call_1", "lua_eval", ~s({"code":"return 19 + 23"})),
          text_stream(["The answer is 42."])
        ])

      {:ok, session} =
        Session.start_link(
          model: Epix.Model.model("openai:test-model", base_url),
          api_key: "test-key"
        )

      assert {:ok, "The answer is 42."} = Session.run(session, "What is 19 + 23?")

      assert_received {:request, _line, first}
      assert [%{"role" => "system"}, %{"role" => "user"}] = first["messages"]

      # The second request carries the tool call and the sandbox's result.
      assert_received {:request, _line, second}
      tool_message = Enum.find(second["messages"], &(&1["role"] == "tool"))
      assert tool_message["tool_call_id"] == "call_1"
      assert tool_message["content"] =~ "42"
    end
  end
end
