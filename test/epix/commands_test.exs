defmodule Epix.CommandsTest do
  use ExUnit.Case, async: true

  alias Epix.{Abort, Commands, Session}
  alias Epix.Loop.Turn
  alias ReqLLM.{Message, Message.ContentPart, ToolCall}

  defp done_turn,
    do: %Turn{
      message: %Message{role: :assistant, content: []},
      text: "done",
      finish_reason: :stop
    }

  defp tool_call(id, name, args),
    do: %ToolCall{id: id, type: "function", function: %{name: name, arguments: args}}

  defp tool_turn(call),
    do: %Turn{
      message: %Message{role: :assistant, content: [], tool_calls: [call]},
      tool_calls: [call],
      finish_reason: :tool_calls
    }

  defp user_texts(context) do
    for %{role: :user, content: parts} <- context.messages,
        do: Enum.map_join(parts, "", & &1.text)
  end

  defp instant_model, do: fn _ctx, _cfg, _rctx -> {:ok, done_turn()} end

  defp blocking_model(test_pid) do
    fn _ctx, _cfg, rctx ->
      send(test_pid, :running)
      wait_for_cancel(rctx.abort)
    end
  end

  defp wait_for_cancel(abort) do
    if Abort.cancelled?(abort) do
      {:error, :cancelled}
    else
      Process.sleep(5)
      wait_for_cancel(abort)
    end
  end

  defp start(opts \\ []) do
    {:ok, session} = Session.start_link(Keyword.put_new(opts, :model_fun, instant_model()))
    session
  end

  test "specs/0 lists the available commands" do
    names = Commands.specs() |> Enum.map(& &1.name) |> Enum.sort()
    assert names == ["cancel", "history", "reset", "set_namespaces", "status", "steer"]
  end

  test "an unknown command is reported" do
    assert {:error, message} = Commands.dispatch(start(), "nope", %{})
    assert message =~ "unknown command"
  end

  test "status reports an idle session's state" do
    status_session = start(namespaces: ["a"])
    assert {:ok, status} = Commands.dispatch(status_session, "status", %{})
    assert status.running == false
    assert status.namespaces == ["a"]
    assert status.messages == 1
  end

  test "history returns the conversation, reset clears it" do
    session = start()
    assert {:ok, _} = Session.run(session, "hello")

    assert {:ok, %{messages: messages}} = Commands.dispatch(session, "history", %{})
    assert Enum.map(messages, & &1.role) == [:system, :user, :assistant]
    assert Enum.any?(messages, &(&1.role == :user and &1.text == "hello"))

    assert {:ok, %{reset: true}} = Commands.dispatch(session, "reset", %{})
    assert {:ok, %{messages: [%{role: :system}]}} = Commands.dispatch(session, "history", %{})
  end

  test "set_namespaces changes access and is reflected in status" do
    session = start(namespaces: ["a"])

    assert {:ok, %{namespaces: ["x", "y"]}} =
             Commands.dispatch(session, "set_namespaces", %{"namespaces" => ["x", "y"]})

    assert {:ok, %{namespaces: ["x", "y"]}} = Commands.dispatch(session, "status", %{})
  end

  test "cancel/steer report when there is no run; their args are validated" do
    session = start()
    assert {:error, message} = Commands.dispatch(session, "cancel", %{})
    assert message =~ "no run"
    assert {:error, _} = Commands.dispatch(session, "steer", %{"message" => "hi"})

    assert {:error, _} = Commands.dispatch(session, "steer", %{})
    assert {:error, _} = Commands.dispatch(session, "set_namespaces", %{})
  end

  test "cancel aborts an in-flight run" do
    session = start(model_fun: blocking_model(self()))
    task = Task.async(fn -> Session.run(session, "go") end)
    assert_receive :running, 1000

    assert {:ok, %{cancelled: true}} = Commands.dispatch(session, "cancel", %{})
    assert {:error, :cancelled} = Task.await(task)
  end

  test "args default to none" do
    session = start()
    assert {:ok, %{running: false}} = Commands.dispatch(session, "status")
    assert {:ok, %{messages: [%{role: :system}]}} = Commands.dispatch(session, "history")
  end

  test "every advertised command is dispatchable" do
    session = start()
    args = %{"message" => "x", "namespaces" => ["n"]}

    for %{name: name} <- Commands.specs() do
      refute match?({:error, "unknown command" <> _}, Commands.dispatch(session, name, args)),
             name
    end
  end

  test "a command missing a required arg, or given the wrong type, names the arg" do
    session = start()

    for %{name: name, args: specs} <- Commands.specs(),
        %{name: arg, required: true} <- specs,
        args <- [%{}, %{arg => 42}] do
      assert {:error, message} = Commands.dispatch(session, name, args)
      assert message =~ arg, "#{name} #{inspect(args)}: #{message}"
    end
  end

  test "steer injects a message into the in-flight run before its next model call" do
    test_pid = self()
    call = tool_call("c1", "lua_eval", ~s({"code":"return 1"}))

    model = fn ctx, _cfg, _rctx ->
      send(test_pid, {:model_called, self(), user_texts(ctx)})

      if Enum.any?(ctx.messages, &(&1.role == :tool)) do
        {:ok, done_turn()}
      else
        # Hold the first call open until the test has steered.
        receive do
          :proceed -> {:ok, tool_turn(call)}
        end
      end
    end

    session = start(model_fun: model, tool_fun: fn _call, _rctx -> "1" end)
    task = Task.async(fn -> Session.run(session, "go") end)
    assert_receive {:model_called, model_pid, ["go"]}, 1000

    assert {:ok, %{steered: true}} =
             Commands.dispatch(session, "steer", %{"message" => "prefer integers"})

    send(model_pid, :proceed)

    assert_receive {:model_called, _pid, ["go", "prefer integers"]}, 1000
    assert {:ok, "done"} = Task.await(task)

    assert {:ok, %{messages: messages}} = Commands.dispatch(session, "history")
    roles = Enum.map(messages, & &1.role)
    assert roles == [:system, :user, :assistant, :tool, :user, :assistant]
    assert %{role: :user, text: "prefer integers"} = Enum.at(messages, 4)
  end

  test "history projects every message to its role and plain text" do
    call = tool_call("c1", "lua_eval", "{}")

    # An assistant turn mixing text parts, a bare string part, and an image; and a
    # final message without a content list, as a custom backend may produce.
    mixed = %Message{
      role: :assistant,
      content: [
        ContentPart.text("Let me check. "),
        "Raw provider text.",
        ContentPart.image_url("https://example.com/chart.png")
      ],
      tool_calls: [call]
    }

    model = fn ctx, _cfg, _rctx ->
      if Enum.any?(ctx.messages, &(&1.role == :tool)) do
        {:ok, %Turn{message: %Message{role: :assistant, content: nil}, finish_reason: :stop}}
      else
        {:ok, %Turn{message: mixed, tool_calls: [call], finish_reason: :tool_calls}}
      end
    end

    session = start(model_fun: model, tool_fun: fn _call, _rctx -> "tool output" end)
    assert {:ok, nil} = Session.run(session, "go")

    assert {:ok, %{messages: [_system | rest]}} = Commands.dispatch(session, "history")

    assert rest == [
             %{role: :user, text: "go"},
             %{role: :assistant, text: "Let me check. Raw provider text."},
             %{role: :tool, text: "tool output"},
             %{role: :assistant, text: ""}
           ]
  end

  test "reset is refused during a run" do
    session = start(model_fun: blocking_model(self()))
    task = Task.async(fn -> Session.run(session, "go") end)
    assert_receive :running, 1000

    assert {:error, message} = Commands.dispatch(session, "reset", %{})
    assert message =~ "cannot reset"

    Session.cancel(session)
    Task.await(task)
  end
end
