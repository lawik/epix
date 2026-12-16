defmodule Epix.CompactionTest do
  use ExUnit.Case, async: true

  alias Epix.Compaction
  alias ReqLLM.Message

  defp sys, do: %Message{role: :system, content: [%{type: :text, text: "sys"}]}
  defp user(text), do: %Message{role: :user, content: [%{type: :text, text: text}]}
  defp asst(text), do: %Message{role: :assistant, content: [%{type: :text, text: text}]}

  defp asst_call do
    call = %ReqLLM.ToolCall{id: "c", type: "function", function: %{name: "t", arguments: "{}"}}
    %Message{role: :assistant, content: [], tool_calls: [call]}
  end

  defp tool_result,
    do: %Message{role: :tool, content: [%{type: :text, text: "r"}], tool_call_id: "c"}

  defp text(message), do: Enum.map_join(message.content, "", fn %{text: t} -> t end)

  test "summarizes older turns, keeping the system message and the current turn" do
    messages = [sys(), user("u1"), asst("a1"), user("u2")]
    summarizer = fn old -> {:ok, "SUMMARY of #{length(old)}"} end

    assert {:ok, compacted} = Compaction.compact(messages, summarizer)
    assert Enum.map(compacted, & &1.role) == [:system, :user, :user]
    [_system, summary, current] = compacted
    assert text(summary) =~ "SUMMARY of 2"
    assert text(current) == "u2"
  end

  test "the split keeps an assistant tool-call paired with its tool results" do
    rest = [user("u1"), asst_call(), tool_result(), asst("a1"), user("u2")]
    {old, recent} = Compaction.split_at_last_user(rest)

    # The whole earlier turn (incl. the tool-call/result pair) stays in `old`;
    # `recent` starts at the user message, never an orphaned tool result.
    assert Enum.map(old, & &1.role) == [:user, :assistant, :tool, :assistant]
    assert Enum.map(recent, & &1.role) == [:user]
  end

  test "with no older turns it returns the messages unchanged and never summarizes" do
    messages = [sys(), user("only")]
    summarizer = fn _old -> flunk("summarizer must not be called") end
    assert {:ok, ^messages} = Compaction.compact(messages, summarizer)
  end

  test "pop_system splits off a leading system message" do
    assert {[%{role: :system}], [%{role: :user}]} = Compaction.pop_system([sys(), user("u")])
    assert {[], [%{role: :user}]} = Compaction.pop_system([user("u")])
  end

  test "split_at_last_user with no user message returns everything as old" do
    assert {[%{role: :assistant}], []} = Compaction.split_at_last_user([asst("a")])
  end

  test "a summarizer error propagates" do
    messages = [sys(), user("u1"), asst("a1"), user("u2")]
    assert {:error, :boom} = Compaction.compact(messages, fn _old -> {:error, :boom} end)
  end

  test "strategy/1 returns a usable compaction function" do
    compaction = Compaction.strategy(fn _old -> {:ok, "S"} end)
    assert {:ok, _} = compaction.([sys(), user("u1"), asst("a1"), user("u2")])
  end

  describe "keep_tokens" do
    # About 100 estimated tokens each.
    defp big(role),
      do: %Message{role: role, content: [%{type: :text, text: String.duplicate("x", 400)}]}

    defp big_call do
      call = %ReqLLM.ToolCall{id: "c", type: "function", function: %{name: "t", arguments: "{}"}}

      %Message{
        role: :assistant,
        content: [%{type: :text, text: String.duplicate("y", 400)}],
        tool_calls: [call]
      }
    end

    test "cuts inside a long single-prompt run, keeping the prompt verbatim" do
      # One prompt, then many tool rounds: split_at_last_user could not shrink it.
      rounds = Enum.flat_map(1..5, fn _ -> [big_call(), tool_result()] end)
      messages = [sys(), user("do the thing") | rounds]
      summarizer = fn old -> {:ok, "WORK of #{length(old)}"} end

      assert {:ok, [_sys, summary | recent]} =
               Compaction.compact(messages, summarizer, keep_tokens: 250)

      # Recent starts at an assistant message, with its tool result kept.
      assert Enum.map(recent, & &1.role) == [:assistant, :tool, :assistant, :tool]
      assert text(summary) =~ "including the work so far on the current request"
      assert text(summary) =~ "WORK of 7"
      assert String.ends_with?(text(summary), "[The current request]\ndo the thing")
    end

    test "a cut before the last user message keeps it where it is" do
      messages = [sys(), big(:user), big(:assistant), user("now this")]
      summarizer = fn old -> {:ok, "S#{length(old)}"} end

      assert {:ok, [_sys, summary, current]} =
               Compaction.compact(messages, summarizer, keep_tokens: 50)

      assert text(summary) == "[Summary of earlier conversation]\nS2"
      assert text(current) == "now this"
    end

    test "never cuts at a tool result" do
      messages = [sys(), user("go"), big_call(), tool_result(), tool_result()]
      summarizer = fn old -> {:ok, "S#{length(old)}"} end

      assert {:ok, [_sys, _summary | recent]} =
               Compaction.compact(messages, summarizer, keep_tokens: 1)

      assert hd(recent).role == :assistant
    end

    test "with nothing before the first boundary there is nothing to summarize" do
      summarizer = fn _old -> flunk("nothing to summarize") end

      assert Compaction.compact([sys(), user("only")], summarizer, keep_tokens: 1) ==
               {:ok, [sys(), user("only")]}
    end
  end

  describe "serialize/1" do
    test "writes each message with its role, and tool calls as name(arguments)" do
      call = %ReqLLM.ToolCall{
        id: "c",
        type: "function",
        function: %{name: "lua_eval", arguments: ~s<{"code":"return 1"}>}
      }

      messages = [
        user("hi"),
        %Message{role: :assistant, content: [%{type: :text, text: "on it"}], tool_calls: [call]},
        tool_result(),
        asst("done")
      ]

      assert Compaction.serialize(messages) ==
               Enum.join(
                 [
                   "User: hi",
                   "Assistant: on it",
                   ~s<Assistant called lua_eval({"code":"return 1"})>,
                   "Tool result: r",
                   "Assistant: done"
                 ],
                 "\n\n"
               )
    end

    test "cuts long parts to 2000 characters" do
      long = String.duplicate("z", 5_000)
      text = Compaction.serialize([%Message{role: :tool, content: [%{type: :text, text: long}]}])
      assert String.length(text) < 2_100
      assert String.ends_with?(text, " …[cut]")
    end
  end
end
