defmodule Epix.ModelStreamTest do
  use ExUnit.Case, async: true

  alias Epix.{Abort, ModelStream}
  alias Epix.Loop.Turn
  alias ReqLLM.{Message, Response, StreamResponse}
  alias ReqLLM.StreamResponse.MetadataHandle

  defp rctx(abort \\ Abort.new()) do
    parent = self()
    %{emit: fn event -> send(parent, {:emit, event}) end, abort: abort}
  end

  defp chunk(text), do: %ReqLLM.StreamChunk{type: :content, text: text}
  defp thinking(text), do: %ReqLLM.StreamChunk{type: :thinking, text: text}

  # StreamResponse.to_response/1 awaits and then stops a live metadata handle.
  defp metadata_handle(metadata \\ %{finish_reason: :stop}) do
    {:ok, handle} = MetadataHandle.start_link(fn -> metadata end)
    handle
  end

  # A stream response shaped like the one req_llm hands back, over canned chunks.
  # The catalog model is resolved offline by llm_db; no provider is contacted.
  defp stream_response(stream, opts) do
    %StreamResponse{
      stream: stream,
      cancel: Keyword.get(opts, :cancel, fn -> :ok end),
      metadata_handle: metadata_handle(Keyword.get(opts, :metadata, %{finish_reason: :stop})),
      model: ReqLLM.model!("openai:gpt-4o"),
      context: ReqLLM.Context.new([])
    }
  end

  # ReqLLM.Response enforces model/context/id; normalize/1 never reads them.
  defp response(message, finish_reason, usage \\ nil) do
    %Response{
      id: "test",
      model: nil,
      context: nil,
      message: message,
      finish_reason: finish_reason,
      usage: usage
    }
  end

  describe "normalize/1" do
    test "extracts text, tool_calls, finish_reason, and usage" do
      resp =
        response(
          %Message{role: :assistant, content: [%{type: :text, text: "hi"}]},
          :stop,
          %{total_tokens: 5}
        )

      assert %Turn{text: "hi", finish_reason: :stop, usage: %{total_tokens: 5}, tool_calls: []} =
               ModelStream.normalize(resp)
    end

    test "normalizes empty content text to nil (a tool-call-only turn)" do
      call = %ReqLLM.ToolCall{id: "c", type: "function", function: %{name: "t", arguments: "{}"}}
      resp = response(%Message{role: :assistant, content: [], tool_calls: [call]}, :tool_calls)

      turn = ModelStream.normalize(resp)
      assert turn.text == nil
      assert turn.tool_calls == [call]
    end
  end

  describe "emit_chunk/2" do
    test "maps content and thinking chunks to deltas, ignores others" do
      parent = self()
      emit = fn event -> send(parent, {:e, event}) end

      ModelStream.emit_chunk(%{type: :content, text: "a"}, emit)
      assert_received {:e, {:text_delta, "a"}}

      ModelStream.emit_chunk(%{type: :thinking, text: "t"}, emit)
      assert_received {:e, {:reasoning_delta, "t"}}

      ModelStream.emit_chunk(%{type: :meta, info: 1}, emit)
      refute_received {:e, _}
    end
  end

  describe "consume/2" do
    test "passes an error request result straight through" do
      assert {:error, :nope} = ModelStream.consume({:error, :nope}, rctx())
    end
  end

  describe "run/2 (isolated worker)" do
    test "threads an error request through" do
      assert {:error, :boom} = ModelStream.run(fn -> {:error, :boom} end, rctx())
    end

    test "contains a crashing request as {:error, {:model_crashed, _}}" do
      # The worker's crash report is expected; keep it out of the test output.
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:model_crashed, _}} = ModelStream.run(fn -> raise "kaboom" end, rctx())
      end)
    end

    test "a pre-cancelled run returns :cancelled and calls the stream's cancel" do
      parent = self()

      stream_response = %StreamResponse{
        stream: [chunk("a"), chunk("b")],
        cancel: fn -> send(parent, :cancel_called) end,
        metadata_handle: metadata_handle(),
        model: nil,
        context: nil
      }

      abort = Abort.new()
      Abort.cancel(abort)

      assert {:error, :cancelled} = ModelStream.run(fn -> {:ok, stream_response} end, rctx(abort))
      assert_received :cancel_called
    end

    test "consumes a full stream into a turn, emitting text and reasoning deltas" do
      metadata = %{finish_reason: :stop, usage: %{input_tokens: 3, output_tokens: 2}}
      sr = stream_response([chunk("he"), thinking("hmm"), chunk("llo")], metadata: metadata)

      assert {:ok, %Turn{text: "hello", finish_reason: :stop, tool_calls: [], usage: usage}} =
               ModelStream.run(fn -> {:ok, sr} end, rctx())

      assert %{input_tokens: 3, output_tokens: 2} = usage
      assert_received {:emit, {:text_delta, "he"}}
      assert_received {:emit, {:reasoning_delta, "hmm"}}
      assert_received {:emit, {:text_delta, "llo"}}
    end

    test "an error in the stream metadata surfaces as {:error, reason}" do
      sr = stream_response([chunk("partial")], metadata: %{error: :upstream_failed})

      assert {:error, :upstream_failed} = ModelStream.run(fn -> {:ok, sr} end, rctx())
    end

    test "cancelling mid-stream stops consuming and reports :cancelled" do
      parent = self()
      abort = Abort.new()

      # The first chunk is emitted, then the abort lands before the second.
      stream =
        Stream.map([chunk("a"), chunk("b"), chunk("c")], fn c ->
          if c.text == "b", do: Abort.cancel(abort)
          c
        end)

      sr = stream_response(stream, cancel: fn -> send(parent, :cancel_called) end)

      assert {:error, :cancelled} = ModelStream.run(fn -> {:ok, sr} end, rctx(abort))
      assert_received {:emit, {:text_delta, "a"}}
      refute_received {:emit, {:text_delta, "b"}}
      assert_received :cancel_called
    end

    test "a cancel that exits (stream server already gone) still reports :cancelled" do
      abort = Abort.new()
      Abort.cancel(abort)
      sr = stream_response([chunk("a")], cancel: fn -> exit(:noproc) end)

      assert {:error, :cancelled} = ModelStream.run(fn -> {:ok, sr} end, rctx(abort))
    end

    test "an abort while the request is still pending returns :cancelled promptly" do
      abort = Abort.new()
      parent = self()

      request = fn ->
        send(parent, {:request_started, self()})
        Process.sleep(:infinity)
      end

      task = Task.async(fn -> ModelStream.run(request, rctx(abort)) end)
      assert_receive {:request_started, worker}
      ref = Process.monitor(worker)
      Abort.cancel(abort)

      assert {:error, :cancelled} = Task.await(task)
      # The worker is killed rather than left to finish an abandoned request.
      assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
    end

    test "leaves no {:model_done} message in the caller mailbox" do
      ModelStream.run(fn -> {:error, :done} end, rctx())
      refute_received {:model_done, _, _}
    end
  end
end
