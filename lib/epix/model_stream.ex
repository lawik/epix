defmodule Epix.ModelStream do
  @moduledoc """
  Turns a streaming provider request into a normalized `Epix.Loop.Turn`.

  The request runs in an isolated, monitored worker so the provider's
  StreamServer/MetadataHandle link to *it*, not the caller: killing the worker
  after the result (or to cancel) tears those down with no per-call leak, and a
  cancellation kills it mid-stream, aborting the in-flight HTTP request. The stream
  is tapped once to emit `{:text_delta}`/`{:reasoning_delta}` as chunks arrive,
  then built into the final turn in the same pass (a one-shot body cannot be
  consumed twice).

  The request is injected (`(-> {:ok, %ReqLLM.StreamResponse{}} | {:error, _})`),
  so this is testable without a provider: pass a function returning a hand-built
  `%ReqLLM.StreamResponse{}`.

  When a streamed tool call's arguments are not valid JSON, req_llm drops their
  text and keeps the call marked `{:args_lost, :json_decode_error}`. The stream
  tap keeps each call's raw argument text, so such a call gets it back: repaired
  (`Epix.JsonRepair`) when that works, in the turn and its assistant message
  alike, or as received in the turn only, so the tool reports what was wrong
  with what the model sent.
  """

  alias Epix.{Abort, JsonRepair}
  alias Epix.Loop.Turn
  alias ReqLLM.{Response, StreamResponse, ToolCall}

  # Raw tool-call argument text per stream index, kept by the tap in the process
  # that enumerates the stream (to_response's caller).
  @raw_args {__MODULE__, :raw_args}

  @worker_timeout 30_000
  @poll_interval 50

  # `struct()` rather than StreamResponse.t()/Response.t(): those reference
  # LLMDB.Model.t() which is not in the dialyzer PLT (a transitive dep type).
  @type request :: (-> {:ok, struct()} | {:error, term()})
  @type rctx :: %{
          required(:emit) => (term() -> any()),
          required(:abort) => Abort.t(),
          optional(any()) => any()
        }

  @doc "Runs the request in an isolated worker and consumes it into a turn."
  @spec run(request(), rctx()) :: {:ok, Turn.t()} | {:error, term()}
  def run(request, rctx) when is_function(request, 0) do
    isolated(fn -> consume(request.(), rctx) end, rctx.abort)
  end

  @doc "Consumes a stream response into a turn, emitting deltas and honoring abort."
  @spec consume({:ok, struct()} | {:error, term()}, rctx()) ::
          {:ok, Turn.t()} | {:error, term()}
  def consume({:error, reason}, _rctx), do: {:error, reason}

  def consume({:ok, %StreamResponse{} = stream_response}, rctx) do
    Process.put(@raw_args, %{})

    tapped =
      Stream.each(stream_response.stream, fn chunk ->
        if Abort.cancelled?(rctx.abort) do
          safe_cancel(stream_response)
          throw(:epix_cancelled)
        end

        record_args(chunk)
        emit_chunk(chunk, rctx.emit)
      end)

    result =
      case StreamResponse.to_response(%{stream_response | stream: tapped}) do
        {:ok, %Response{} = resp} ->
          {:ok, resp |> normalize() |> restore_lost_args(Process.get(@raw_args, %{}))}

        {:error, reason} ->
          {:error, reason}
      end

    # Backstop that does not depend on the throw tunneling through to_response.
    if Abort.cancelled?(rctx.abort), do: {:error, :cancelled}, else: result
  catch
    :throw, :epix_cancelled -> {:error, :cancelled}
  end

  @doc "Builds a turn from a completed provider response."
  @spec normalize(struct()) :: Turn.t()
  def normalize(%Response{} = resp) do
    %Turn{
      message: resp.message,
      tool_calls: Response.tool_calls(resp),
      # A tool-call-only turn has empty content; normalize "" to nil so a
      # max_steps halt surfaces {:ok, nil} rather than masking it as {:ok, ""}.
      text: blank_to_nil(Response.text(resp)),
      finish_reason: Response.finish_reason(resp),
      usage: Response.usage(resp)
    }
  end

  @doc false
  @spec emit_chunk(map(), (term() -> any())) :: any()
  def emit_chunk(%{type: :content, text: text}, emit) when is_binary(text),
    do: emit.({:text_delta, text})

  def emit_chunk(%{type: :thinking, text: text}, emit) when is_binary(text),
    do: emit.({:reasoning_delta, text})

  def emit_chunk(_chunk, _emit), do: :ok

  # The same raw text req_llm assembles: the opening chunk's raw_arguments, then
  # each tool_call_args fragment for its index.
  defp record_args(%{type: :tool_call, metadata: %{} = metadata}) do
    index = Map.get(metadata, :index, 0)
    seed = Map.get(metadata, :raw_arguments)
    entry = %{id: Map.get(metadata, :id), text: if(is_binary(seed), do: [seed], else: [])}
    Process.put(@raw_args, Map.put(Process.get(@raw_args, %{}), index, entry))
  end

  defp record_args(%{type: :meta, metadata: %{tool_call_args: %{fragment: fragment} = args}})
       when is_binary(fragment) do
    index = Map.get(args, :index, 0)

    Process.put(
      @raw_args,
      Map.update(Process.get(@raw_args, %{}), index, %{id: nil, text: [fragment]}, fn entry ->
        %{entry | text: [entry.text, fragment]}
      end)
    )
  end

  defp record_args(_chunk), do: :ok

  defp restore_lost_args(%Turn{tool_calls: calls} = turn, raw) do
    by_id = for {_index, %{id: id, text: text}} <- raw, id != nil, into: %{}, do: {id, text}

    Enum.reduce(calls, turn, fn call, turn ->
      with {:args_lost, :json_decode_error} <- ToolCall.metadata(call)[:error],
           {:ok, text} <- Map.fetch(by_id, call.id) do
        put_args(turn, call.id, IO.iodata_to_binary(text))
      else
        _ -> turn
      end
    end)
  end

  # Repaired arguments are valid JSON, so they replace the call's arguments in the
  # history too. Unrepairable ones go only to the call the tool runs, which then
  # tells the model what it sent; the history keeps req_llm's placeholder.
  defp put_args(turn, id, text) do
    case JsonRepair.decode(text) do
      {:ok, args, :repaired} ->
        json = Jason.encode!(args)
        message_calls = Enum.map(turn.message.tool_calls || [], &set_args(&1, id, json))

        %{
          turn
          | tool_calls: Enum.map(turn.tool_calls, &set_args(&1, id, json)),
            message: %{turn.message | tool_calls: message_calls}
        }

      _ ->
        %{turn | tool_calls: Enum.map(turn.tool_calls, &set_args(&1, id, text))}
    end
  end

  defp set_args(%ToolCall{id: id, function: function} = call, id, json),
    do: %{call | function: %{function | arguments: json}}

  defp set_args(call, _id, _json), do: call

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  # The stream's cancel is a GenServer.call; if the server already stopped it
  # raises an exit, which we swallow so cancellation still reports as cancelled.
  defp safe_cancel(stream_response) do
    stream_response.cancel.()
  catch
    :exit, _ -> :ok
  end

  defp isolated(fun, abort) do
    parent = self()

    {worker, ref} =
      spawn_monitor(fn ->
        # Exit if the parent dies mid-call so the worker (and the provider
        # processes linked to it) are not orphaned.
        parent_ref = Process.monitor(parent)
        send(parent, {:model_done, self(), fun.()})

        receive do
          :stop -> :ok
          {:DOWN, ^parent_ref, :process, ^parent, _reason} -> :ok
        after
          @worker_timeout -> :ok
        end
      end)

    result = await(worker, ref, abort)
    Process.exit(worker, :kill)
    Process.demonitor(ref, [:flush])
    # Drop a result the worker may have sent in the cancel race window so it does
    # not linger in the caller's mailbox.
    receive do
      {:model_done, ^worker, _} -> :ok
    after
      0 -> :ok
    end

    result
  end

  defp await(worker, ref, abort) do
    receive do
      {:model_done, ^worker, result} -> result
      {:DOWN, ^ref, :process, ^worker, reason} -> {:error, {:model_crashed, reason}}
    after
      @poll_interval ->
        if Abort.cancelled?(abort), do: {:error, :cancelled}, else: await(worker, ref, abort)
    end
  end
end
