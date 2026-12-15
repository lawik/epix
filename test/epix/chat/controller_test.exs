defmodule Epix.Chat.ControllerTest do
  @moduledoc """
  Headless integration test of the Solve layer (App + Controller + Projection)
  with no TUI and no network: a fake model_fun is injected via the controller's
  session_opts, and we subscribe as a frontend would and dispatch a prompt.
  """
  use ExUnit.Case, async: true

  alias Epix.Abort
  alias Epix.Chat.App
  alias Epix.Loop.Turn
  alias ReqLLM.{Message, ToolCall}

  defp text_turn(text) do
    %Turn{message: %Message{role: :assistant, content: []}, text: text, finish_reason: :stop}
  end

  defp tool_turn(name) do
    call = %ToolCall{id: "c1", type: "function", function: %{name: name, arguments: "{}"}}

    %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: [call]},
      tool_calls: [call],
      finish_reason: :tool_calls
    }
  end

  defp reply_model(text) do
    fn _ctx, _cfg, _rctx -> {:ok, text_turn(text)} end
  end

  # Signals the test when the model is reached, then blocks until cancelled.
  defp blocking_model(test_pid) do
    fn _ctx, _cfg, rctx ->
      send(test_pid, :model_running)
      wait_cancel(rctx.abort)
    end
  end

  defp wait_cancel(abort) do
    if Abort.cancelled?(abort) do
      {:error, :cancelled}
    else
      Process.sleep(5)
      wait_cancel(abort)
    end
  end

  # The user prompts the model was sent, oldest first.
  defp user_texts(ctx) do
    for %{role: :user, content: parts} <- ctx.messages do
      Enum.map_join(parts, "", fn
        %{text: text} when is_binary(text) -> text
        _ -> ""
      end)
    end
  end

  defp start_app(model_fun, extra_opts \\ []) do
    session_opts = [model_fun: model_fun, api_key: "test"] ++ extra_opts
    {:ok, app} = App.start_link(name: nil, params: %{session_opts: session_opts})
    app
  end

  # Collect pushed updates until the run is idle with the expected assistant reply.
  defp await_reply(text, deadline \\ 2_000) do
    await_exposed(
      fn exposed ->
        exposed.status == :idle and
          Enum.any?(exposed.messages, &(&1.role == :assistant and &1.text == text))
      end,
      deadline
    )
  end

  defp await_exposed(fun, deadline \\ 2_000) do
    receive do
      %Solve.Message{type: :update, payload: %Solve.Update{exposed_state: exposed}} ->
        if fun.(exposed), do: exposed, else: await_exposed(fun, deadline)
    after
      deadline -> flunk("no pushed update satisfied the predicate")
    end
  end

  # Reads the exposed state from a throwaway subscriber, so the test process
  # does not pick up a second subscription.
  defp snapshot(app) do
    Task.async(fn -> Solve.subscribe(app, :chat, self()) end) |> Task.await()
  end

  test "a superseded run's late result does not finish the current run" do
    app = start_app(blocking_model(self()))
    Solve.subscribe(app, :chat, self())

    Solve.dispatch(app, :chat, :submit, %{text: "go"})
    assert_receive :model_running, 1_000
    # The last event before the model blocks is the request; after it, nothing moves.
    running = await_exposed(fn e -> Enum.any?(e.log, &String.starts_with?(&1, "→ request")) end)

    # A result tagged with some other run (one this run superseded) arrives late.
    send(Solve.controller_pid(app, :chat), {:epix_done, make_ref(), {:ok, "old"}})

    refute_receive %Solve.Message{}, 50
    assert snapshot(app) == running

    Solve.dispatch(app, :chat, :cancel, %{})
    assert %{status: :idle} = await_exposed(&(&1.status == :idle))
  end

  test "subscribe returns the initial exposed state" do
    app = start_app(reply_model("hi"))

    assert Solve.subscribe(app, :chat, self()) ==
             %{messages: [], status: :idle, log: [], tokens: 0}
  end

  test "a dispatched prompt runs the loop and exposes the transcript and stage log" do
    app = start_app(reply_model("hello back"))
    assert %{messages: [], status: :idle} = Solve.subscribe(app, :chat, self())

    Solve.dispatch(app, :chat, :submit, %{text: "hi there"})

    final = await_reply("hello back")
    assert %{role: :user, text: "hi there"} in final.messages
    assert Enum.any?(final.messages, &(&1.role == :assistant and &1.text == "hello back"))
    # The stage log captured the request/response and the completion.
    assert Enum.any?(final.log, &String.starts_with?(&1, "→ request"))
    assert "■ done" in final.log
  end

  test "non-map app params start a session with default options" do
    {:ok, app} = App.start_link(name: nil, params: true)

    assert Solve.subscribe(app, :chat, self()) ==
             %{messages: [], status: :idle, log: [], tokens: 0}
  end

  describe "steer" do
    test "a steer during a run is injected into the model's next call" do
      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The first call parks until released, then asks for a tool so the loop
      # makes a second call, which is where pending steering is pulled in.
      model = fn ctx, _cfg, _rctx ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 ->
            send(test_pid, {:model_parked, self()})

            receive do
              :release -> {:ok, tool_turn("kv_get")}
            after
              2_000 -> {:error, :never_released}
            end

          _ ->
            send(test_pid, {:model_saw, user_texts(ctx)})
            {:ok, text_turn("done")}
        end
      end

      app = start_app(model, tool_fun: fn _call, _rctx -> "tool output" end)
      Solve.subscribe(app, :chat, self())

      Solve.dispatch(app, :chat, :submit, %{text: "go"})
      assert_receive {:model_parked, model_pid}, 1_000

      Solve.dispatch(app, :chat, :steer, %{text: "also this"})
      await_exposed(&("↷ steer: also this" in &1.log))
      send(model_pid, :release)

      assert_receive {:model_saw, ["go", "also this"]}, 1_000
      final = await_reply("done")

      assert [
               %{role: :user, text: "go"},
               %{role: :user, text: "also this"},
               %{role: :tool, name: "kv_get", result: "tool output", ok: true, done: true},
               %{role: :assistant, text: "done"}
             ] = final.messages

      assert "↷ steering (1)" in final.log
      refute "» you: also this" in final.log
    end

    test "a second submit during a run steers it rather than colliding with it" do
      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      model = fn ctx, _cfg, _rctx ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 ->
            send(test_pid, {:model_parked, self()})

            receive do
              :release -> {:ok, tool_turn("kv_get")}
            after
              2_000 -> {:error, :never_released}
            end

          _ ->
            send(test_pid, {:model_saw, user_texts(ctx)})
            {:ok, text_turn("done")}
        end
      end

      app = start_app(model, tool_fun: fn _call, _rctx -> "tool output" end)
      Solve.subscribe(app, :chat, self())

      # A frontend whose status view lags sends both prompts as submits.
      Solve.dispatch(app, :chat, :submit, %{text: "go"})
      assert_receive {:model_parked, model_pid}, 1_000
      Solve.dispatch(app, :chat, :submit, %{text: "and this"})

      during = await_exposed(&("↷ steer: and this" in &1.log))
      assert during.status != :idle
      refute Enum.any?(during.messages, &(&1.role == :error))

      send(model_pid, :release)
      assert_receive {:model_saw, ["go", "and this"]}, 1_000
      final = await_reply("done")
      refute Enum.any?(final.messages, &(&1.role == :error))
    end

    test "a steer that arrives after the run went idle starts a new run instead" do
      test_pid = self()

      model = fn ctx, _cfg, _rctx ->
        texts = user_texts(ctx)
        send(test_pid, {:model_saw, texts})
        {:ok, text_turn("reply #{length(texts)}")}
      end

      app = start_app(model)
      Solve.subscribe(app, :chat, self())

      Solve.dispatch(app, :chat, :submit, %{text: "first"})
      assert_receive {:model_saw, ["first"]}, 1_000
      await_reply("reply 1")

      # A frontend that still believed the run was active sends a steer; the
      # session answers {:error, :idle}, so the controller submits a new run.
      Solve.dispatch(app, :chat, :steer, %{text: "late steer"})

      assert_receive {:model_saw, ["first", "late steer"]}, 1_000
      final = await_reply("reply 2")

      assert [
               %{role: :user, text: "first"},
               %{role: :assistant, text: "reply 1"},
               %{role: :user, text: "late steer"},
               %{role: :assistant, text: "reply 2"}
             ] = final.messages

      # Recorded as a fresh prompt, not as a steer of the finished run.
      assert "» you: late steer" in final.log
      refute Enum.any?(final.log, &String.starts_with?(&1, "↷"))
      assert Enum.count(final.log, &(&1 == "■ done")) == 2
    end
  end

  describe "cancel" do
    test "cancel aborts the in-flight run and records the cancellation" do
      app = start_app(blocking_model(self()))
      Solve.subscribe(app, :chat, self())

      Solve.dispatch(app, :chat, :submit, %{text: "long job"})
      assert_receive :model_running, 1_000

      Solve.dispatch(app, :chat, :cancel, %{})
      final = await_exposed(&(&1.status == :idle and "✗ :cancelled" in &1.log))

      assert [%{role: :user, text: "long job"}, %{role: :error, text: "error: :cancelled"}] =
               final.messages

      assert "✗ cancelled at step 0" in final.log
    end

    test "cancel with no run in flight changes nothing" do
      app = start_app(reply_model("unused"))
      initial = Solve.subscribe(app, :chat, self())

      Solve.dispatch(app, :chat, :cancel, %{})

      refute_receive %Solve.Message{}, 50
      assert snapshot(app) == initial
    end
  end

  describe "unexpected messages" do
    test "are ignored, leaving state and the running controller intact" do
      app = start_app(reply_model("hello back"))
      Solve.subscribe(app, :chat, self())
      Solve.dispatch(app, :chat, :submit, %{text: "hi"})
      before = await_reply("hello back")

      pid = Solve.controller_pid(app, :chat)
      send(pid, :stray)
      send(pid, {:epix_unknown, "payload"})
      send(pid, {:DOWN, make_ref(), :process, self(), :normal})

      # No state change means no push, and the same process still serves.
      refute_receive %Solve.Message{}, 50
      assert Solve.controller_pid(app, :chat) == pid
      assert snapshot(app) == before

      Solve.dispatch(app, :chat, :submit, %{text: "again"})
      final = await_exposed(&(&1.status == :idle and length(&1.messages) == 4))
      assert %{role: :user, text: "again"} in final.messages
    end
  end
end
