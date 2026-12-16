defmodule Epix.TuiTest do
  @moduledoc """
  The TUI is exercised headless: event_to_msg/update/view are pure, and the
  end-to-end tests run a real Chat.App with a fake model, playing the role of
  the TermUI runtime process (init subscribes self(), Solve pushes here).
  """
  use ExUnit.Case, async: true

  alias Epix.Abort
  alias Epix.Chat.App
  alias Epix.Loop.Turn
  alias Epix.Tui
  alias TermUI.Component.RenderNode
  alias TermUI.Event

  defp reply_model(text) do
    fn _ctx, _cfg, _rctx ->
      {:ok,
       %Turn{
         message: %ReqLLM.Message{role: :assistant, content: []},
         text: text,
         finish_reason: :stop
       }}
    end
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

  defp start_state(model_fun) do
    {:ok, app} =
      App.start_link(name: nil, params: %{session_opts: [model_fun: model_fun, api_key: "test"]})

    Tui.init(epix: [chat_app: app])
  end

  # The view is a vertical stack of rows; a row is a text node or a horizontal
  # stack of styled spans. Flatten each row to its visible string.
  defp texts(%RenderNode{type: :stack, children: rows}), do: Enum.map(rows, &row_text/1)

  defp row_text(%RenderNode{type: :text, content: content}), do: content
  defp row_text(%RenderNode{children: children}), do: Enum.map_join(children, "", &row_text/1)

  defp rendered(state), do: state |> Tui.view() |> texts() |> Enum.join("\n")

  defp type(state, string) do
    Enum.reduce(String.graphemes(string), state, fn char, state ->
      {state, []} = Tui.update({:char, char}, state)
      state
    end)
  end

  defp page_up(state) do
    {state, []} = Tui.update({:scroll, :up}, state)
    state
  end

  defp page_down(state) do
    {state, []} = Tui.update({:scroll, :down}, state)
    state
  end

  defp with_messages(state, messages), do: %{state | chat: %{state.chat | messages: messages}}

  # Delivers messages the way the runtime does: a Solve update via handle_info.
  defp push(state, messages) do
    chat = %{state.chat | messages: messages}
    update = %Solve.Update{app: state.app, controller_name: :chat, exposed_state: chat}
    Tui.handle_info(%Solve.Message{type: :update, payload: update}, state)
  end

  # Swaps the cached rows of the message at `index` for a marker: the marker
  # stays on screen for as long as that message is not rendered again.
  defp plant_marker(state, index, label) do
    marker = for n <- 1..3, do: [{"#{label} #{n}", nil}]
    %{state | rendered: List.update_at(state.rendered, index, fn {key, _} -> {key, marker} end)}
  end

  defp lines_at(state, width, height, messages) do
    {state, []} = Tui.update({:resize, width, height}, state)
    state |> with_messages(messages) |> Tui.view() |> texts()
  end

  # Folds pushed Solve updates (as the runtime would) until the predicate holds.
  defp await_until(state, fun, deadline \\ 2_000) do
    if fun.(state) do
      state
    else
      receive do
        %Solve.Message{} = message ->
          await_until(Tui.handle_info(message, state), fun, deadline)
      after
        deadline -> flunk("no Solve update satisfied the predicate")
      end
    end
  end

  describe "event_to_msg/2" do
    test "maps keys to editing, navigation, submit, cancel and quit messages" do
      assert Tui.event_to_msg(%Event.Key{key: "a", modifiers: []}, %{}) == {:msg, {:char, "a"}}
      assert Tui.event_to_msg(%Event.Key{key: :enter}, %{}) == {:msg, :submit}
      assert Tui.event_to_msg(%Event.Key{key: :escape}, %{}) == {:msg, :cancel}
      assert Tui.event_to_msg(%Event.Key{key: :backspace}, %{}) == {:msg, :backspace}
      assert Tui.event_to_msg(%Event.Key{key: :delete}, %{}) == {:msg, :delete}
      assert Tui.event_to_msg(%Event.Key{key: :left}, %{}) == {:msg, {:move, -1}}
      assert Tui.event_to_msg(%Event.Key{key: :right}, %{}) == {:msg, {:move, 1}}
      assert Tui.event_to_msg(%Event.Key{key: :home}, %{}) == {:msg, :cursor_home}
      assert Tui.event_to_msg(%Event.Key{key: :end}, %{}) == {:msg, :cursor_end}
      assert Tui.event_to_msg(%Event.Key{key: :page_up}, %{}) == {:msg, {:scroll, :up}}
      assert Tui.event_to_msg(%Event.Key{key: :page_down}, %{}) == {:msg, {:scroll, :down}}

      assert Tui.event_to_msg(%Event.Key{key: "a", modifiers: [:ctrl]}, %{}) ==
               {:msg, :cursor_home}

      assert Tui.event_to_msg(%Event.Key{key: "e", modifiers: [:ctrl]}, %{}) ==
               {:msg, :cursor_end}

      assert Tui.event_to_msg(%Event.Key{key: "o", modifiers: [:ctrl]}, %{}) ==
               {:msg, :toggle_expand}

      assert Tui.event_to_msg(%Event.Key{key: "c", modifiers: [:ctrl]}, %{}) == {:msg, :quit}
      assert Tui.event_to_msg(%Event.Key{key: "c", modifiers: []}, %{}) == {:msg, {:char, "c"}}
      assert Tui.event_to_msg(%Event.Paste{content: "x"}, %{}) == {:msg, {:paste, "x"}}

      assert Tui.event_to_msg(%Event.Resize{width: 100, height: 40}, %{}) ==
               {:msg, {:resize, 100, 40}}

      assert Tui.event_to_msg(%Event.Key{key: :up}, %{}) == {:msg, {:history, :prev}}
      assert Tui.event_to_msg(%Event.Key{key: :down}, %{}) == {:msg, {:history, :next}}
      assert Tui.event_to_msg(%Event.Key{key: :f1}, %{}) == :ignore
    end

    test "non-ASCII characters are typed as-is" do
      for char <- ["é", "你", "👍🏽", "A"] do
        assert Tui.event_to_msg(%Event.Key{key: char, modifiers: []}, %{}) ==
                 {:msg, {:char, char}}
      end
    end

    test "unbound chords, special keys and non-key events are ignored" do
      # Neither an unbound Ctrl chord nor an Alt chord types its letter.
      assert Tui.event_to_msg(%Event.Key{key: "x", modifiers: [:ctrl]}, %{}) == :ignore
      assert Tui.event_to_msg(%Event.Key{key: "x", modifiers: [:alt]}, %{}) == :ignore
      assert Tui.event_to_msg(%Event.Key{key: :tab}, %{}) == :ignore
      assert Tui.event_to_msg(%Event.Key{key: :insert}, %{}) == :ignore

      assert Tui.event_to_msg(%Event.Mouse{action: :scroll_up}, %{}) == :ignore
      assert Tui.event_to_msg(%Event.Focus{action: :lost}, %{}) == :ignore
      assert Tui.event_to_msg(%Event.Tick{}, %{}) == :ignore
    end
  end

  describe "update/2 editing" do
    setup do
      %{state: start_state(reply_model("unused"))}
    end

    test "cursor editing: move, insert, delete, home and end", %{state: state} do
      state = type(state, "hlo")
      assert %{input: "hlo", cursor: 3} = state

      {state, []} = Tui.update({:move, -2}, state)
      state = type(state, "e")
      assert %{input: "helo", cursor: 2} = state

      {state, []} = Tui.update(:delete, state)
      assert state.input == "heo"

      {state, []} = Tui.update(:cursor_home, state)
      {same, []} = Tui.update(:backspace, state)
      assert same.input == "heo"

      {state, []} = Tui.update(:cursor_end, state)
      {state, []} = Tui.update(:backspace, state)
      assert %{input: "he", cursor: 2} = state

      # Moves clamp at both ends.
      {state, []} = Tui.update({:move, 99}, state)
      assert state.cursor == 2
      {state, []} = Tui.update({:move, -99}, state)
      assert state.cursor == 0
    end

    test "paste inserts at the cursor with newlines flattened", %{state: state} do
      state = type(state, "ad")
      {state, []} = Tui.update({:move, -1}, state)
      {state, []} = Tui.update({:paste, "b\nc"}, state)
      assert %{input: "ab cd", cursor: 4} = state
    end

    test "paste normalises CRLF, lone CR, tabs and control characters", %{state: state} do
      {state, []} = Tui.update({:paste, "a\r\nb\tc\rd\e[1m"}, state)
      assert %{input: "a b   c d [1m", cursor: 13} = state
    end

    test "the cursor block renders at the caret position", %{state: state} do
      state = type(state, "abc")
      {state, []} = Tui.update({:move, -2}, state)
      assert rendered(state) =~ "» a▌bc"
    end

    test "resize stores the new dimensions", %{state: state} do
      {state, []} = Tui.update({:resize, 120, 50}, state)
      assert %{width: 120, height: 50} = state

      # The view emits exactly height rows: transcript + status + input.
      lines = state |> Tui.view() |> texts()
      assert length(lines) == 50
    end

    test "up and down arrows recall submitted history around the draft", %{state: state} do
      state = type(state, "one")
      {state, []} = Tui.update(:submit, state)
      state = type(state, "two")
      {state, []} = Tui.update(:submit, state)

      state = type(state, "dra")

      {state, []} = Tui.update({:history, :prev}, state)
      assert %{input: "two", cursor: 3} = state

      {state, []} = Tui.update({:history, :prev}, state)
      assert state.input == "one"

      # Clamped at the oldest entry.
      {state, []} = Tui.update({:history, :prev}, state)
      assert state.input == "one"

      {state, []} = Tui.update({:history, :next}, state)
      assert state.input == "two"

      # Coming back down restores the stashed draft.
      {state, []} = Tui.update({:history, :next}, state)
      assert %{input: "dra", hist_idx: nil} = state

      # Editing a recalled entry detaches from history browsing.
      {state, []} = Tui.update({:history, :prev}, state)
      state = type(state, "x")
      assert %{input: "twox", hist_idx: nil} = state
    end

    test "submitting the same text twice keeps one history entry", %{state: state} do
      state = type(state, "same")
      {state, []} = Tui.update(:submit, state)
      state = type(state, "same")
      {state, []} = Tui.update(:submit, state)
      assert state.history == ["same"]
    end

    test "blank submits are ignored; quit returns the quit command", %{state: state} do
      state = type(state, " ")
      assert {^state, []} = Tui.update(:submit, state)
      assert {_state, [:quit]} = Tui.update(:quit, state)
    end

    test "delete at the end of the draft is a no-op", %{state: state} do
      state = type(state, "ab")
      assert {^state, []} = Tui.update(:delete, state)
    end

    test "editing moves and deletes by grapheme", %{state: state} do
      # A skin-toned emoji and a combining accent are one grapheme each.
      state = type(state, "a")
      {state, []} = Tui.update({:paste, "👍🏽"}, state)
      {state, []} = Tui.update({:paste, "é"}, state)
      assert %{input: "a👍🏽é", cursor: 3} = state

      {state, []} = Tui.update({:move, -1}, state)
      {state, []} = Tui.update(:backspace, state)
      assert %{input: "aé", cursor: 1} = state

      {state, []} = Tui.update(:delete, state)
      assert %{input: "a", cursor: 1} = state
    end

    test "history keys do nothing without history or outside history browsing", %{
      state: state
    } do
      state = type(state, "draft")
      assert {^state, []} = Tui.update({:history, :prev}, state)
      assert {^state, []} = Tui.update({:history, :next}, state)
    end

    test "history keeps the 100 most recent entries, newest first", %{state: state} do
      old = for n <- 100..1//-1, do: "h#{n}"
      state = type(%{state | history: old}, "new")
      {state, []} = Tui.update(:submit, state)

      assert length(state.history) == 100
      assert hd(state.history) == "new"
      assert List.last(state.history) == "h2"
    end

    test "resubmitting a recalled entry moves it to the front", %{state: state} do
      state = %{state | history: ["c", "b", "a"]}

      state =
        Enum.reduce(1..3, state, fn _, state ->
          {state, []} = Tui.update({:history, :prev}, state)
          state
        end)

      assert state.input == "a"
      {state, []} = Tui.update(:submit, state)
      assert state.history == ["a", "c", "b"]
    end

    test "unknown messages and stray infos leave the state unchanged", %{state: state} do
      state = type(state, "keep")
      assert Tui.update(:bogus, state) == {state, []}
      assert Tui.update({:mouse, 3, 4}, state) == {state, []}

      assert Tui.handle_info(:stray, state) == state
      assert Tui.handle_info({:EXIT, self(), :normal}, state) == state
      assert Tui.handle_info(%Solve.Message{type: :dispatch, payload: :x}, state) == state
    end
  end

  describe "scrolling" do
    setup do
      state = start_state(reply_model("unused"))
      {state, []} = Tui.update({:resize, 40, 10}, state)
      messages = for n <- 1..20, do: %{role: :user, text: "message number #{n}"}
      %{state: %{state | chat: %{state.chat | messages: messages}}}
    end

    test "a page is half the screen height, shown in the status bar", %{state: state} do
      # 40 rows in an 8-row transcript: the offset counts rows from the top.
      state = page_up(state)
      assert %{scroll_top: 27, follow: false} = state
      assert rendered(state) =~ "↑5 · 0tok"

      state = page_up(state)
      assert state.scroll_top == 22
      assert rendered(state) =~ "↑10 · 0tok"
    end

    test "scrolling a transcript that fits on screen does nothing", %{state: state} do
      state = %{state | chat: %{state.chat | messages: [%{role: :user, text: "short"}]}}
      state = page_up(state)
      assert %{scroll_top: 0, follow: true} = state
      refute rendered(state) =~ "↑"
    end

    test "resizing keeps the top row and clamps it to what the new size can scroll", %{
      state: state
    } do
      state = state |> page_up() |> page_up()
      top_row = state |> Tui.view() |> texts() |> hd()

      # A still-valid offset survives the resize: the same row stays on top.
      {state, []} = Tui.update({:resize, 30, 8}, state)
      assert %{scroll_top: 22, follow: false} = state
      assert state |> Tui.view() |> texts() |> hd() == top_row

      # 20 messages take 40 rows; a 60-row terminal shows them all.
      {state, []} = Tui.update({:resize, 40, 60}, state)
      assert %{scroll_top: 0, follow: true} = state
      out = rendered(state)
      assert out =~ "message number 1\n"
      assert out =~ "message number 20"
      refute out =~ "↑"
    end

    test "submitting jumps back to the live tail", %{state: state} do
      state = state |> page_up() |> type("next")
      {state, []} = Tui.update(:submit, state)
      assert state.follow
      assert rendered(state) =~ "message number 20"
    end

    test "a scrolled-back view holds still as new rows arrive", %{state: state} do
      messages = state.chat.messages
      state = state |> push(messages) |> page_up()
      before = state |> Tui.view() |> texts() |> Enum.take(8)

      more = for n <- 21..25, do: %{role: :user, text: "message number #{n}"}
      state = push(state, messages ++ more)
      lines = state |> Tui.view() |> texts()

      assert Enum.take(lines, 8) == before
      assert Enum.join(lines, "\n") =~ "↑15 · 0tok"
      refute state.follow
    end

    test "following pins the view to the end as content grows", %{state: state} do
      messages = state.chat.messages
      state = push(state, messages)
      state = push(state, messages ++ [%{role: :user, text: "message number 21"}])

      assert state.follow
      out = rendered(state)
      assert out =~ "message number 21"
      refute out =~ "↑"
    end

    test "paging back down to the end follows again", %{state: state} do
      messages = state.chat.messages
      state = state |> push(messages) |> page_up() |> page_up()
      refute state.follow

      state = page_down(state)
      refute state.follow
      state = page_down(state)
      assert state.follow

      state = push(state, messages ++ [%{role: :user, text: "message number 21"}])
      assert rendered(state) =~ "message number 21"
    end

    test "Ctrl+O re-clamps the offset to the new transcript length", %{state: state} do
      # 20 rows of messages, then a tool of 32 rows expanded, 9 collapsed.
      code = Enum.map_join(1..30, "\n", &"line #{&1}")
      tool = %{role: :tool, name: "t", code: code, result: nil, ok: nil, done: false}
      messages = Enum.take(state.chat.messages, 10) ++ [tool]
      {state, []} = Tui.update(:toggle_expand, push(state, messages))

      # Scrolled to the top, collapsing keeps the top row in place.
      state = Enum.reduce(1..20, state, fn _, state -> page_up(state) end)
      {state, []} = Tui.update(:toggle_expand, state)
      lines = state |> Tui.view() |> texts()
      assert hd(lines) == "» message number 1"
      assert Enum.join(lines, "\n") =~ "↑21 · 0tok"

      # Following, expanding stays pinned to the end.
      state = Enum.reduce(1..20, state, fn _, state -> page_down(state) end)
      {state, []} = Tui.update(:toggle_expand, state)
      assert state.follow
      assert rendered(state) =~ "line 30"

      # A page back from the end, collapsing clamps to the new end and follows.
      state = page_up(state)
      assert %{scroll_top: 39, follow: false} = state
      {state, []} = Tui.update(:toggle_expand, state)
      assert %{scroll_top: 21, follow: true} = state
      refute rendered(state) =~ "↑"
    end
  end

  describe "view/1" do
    setup do
      %{state: start_state(reply_model("unused"))}
    end

    test "renders transcript roles, status bar and input draft", %{state: state} do
      chat = %{
        state.chat
        | messages: [
            %{role: :user, text: "hello"},
            %{role: :assistant, text: "hi back"},
            %{role: :error, text: "error: :boom"}
          ],
          status: :thinking,
          tokens: 42
      }

      out = rendered(type(%{state | chat: chat}, "draft"))

      assert out =~ "» hello"
      assert out =~ "hi back"
      assert out =~ "error: :boom"
      assert out =~ "thinking…"
      assert out =~ "42tok"
      assert out =~ "» draft▌"
    end

    test "tool entries show state, code and result", %{state: state} do
      running = %{
        role: :tool,
        name: "lua_eval",
        code: "return 2+2",
        result: nil,
        ok: nil,
        done: false
      }

      done = %{running | done: true, ok: true, result: "4"}
      failed = %{running | name: "lua_run_tool", done: true, ok: false, result: "ERROR: boom"}

      out = rendered(%{state | chat: %{state.chat | messages: [running]}})
      assert out =~ "⚙ lua_eval…"
      assert out =~ "│ return 2+2"
      # No result until the tool is done.
      refute out =~ "\n  4"

      out = rendered(%{state | chat: %{state.chat | messages: [done]}})
      assert out =~ "✓ lua_eval"
      assert out =~ "  4"

      out = rendered(%{state | chat: %{state.chat | messages: [failed]}})
      assert out =~ "✗ lua_run_tool"
      assert out =~ "ERROR: boom"
    end

    test "transcript text wraps at word boundaries within the width", %{state: state} do
      {state, []} = Tui.update({:resize, 30, 24}, state)

      chat = %{
        state.chat
        | messages: [%{role: :assistant, text: "alpha beta gamma delta epsilon zeta"}]
      }

      lines = %{state | chat: chat} |> Tui.view() |> texts()
      joined = Enum.join(lines, "\n")

      # Intact words: a mid-word break would insert a newline inside the word.
      for word <- ~w(alpha beta gamma delta epsilon zeta), do: assert(joined =~ word)

      content = Enum.filter(lines, &(&1 =~ ~r/alpha|beta|gamma|delta|epsilon|zeta/))
      assert length(content) > 1
      for row <- content, do: assert(String.length(row) <= 30)
    end

    test "a long draft wraps into multiple input rows and keeps the cursor", %{state: state} do
      {state, []} = Tui.update({:resize, 20, 24}, state)
      state = type(state, String.duplicate("word ", 10))

      lines = state |> Tui.view() |> texts()
      assert length(lines) == 24
      assert length(Enum.filter(lines, &(&1 =~ "word"))) > 1
      assert List.last(lines) =~ "▌"
    end

    test "assistant messages render as markdown", %{state: state} do
      body = """
      # Title

      Some **bold** text and a [link](https://example.com).

      ```elixir
      def hello, do: :ok
      ```
      """

      chat = %{state.chat | messages: [%{role: :assistant, text: body}]}
      out = rendered(%{state | chat: chat})

      # Markup is consumed, content survives.
      assert out =~ "Title"
      refute out =~ "# Title"
      assert out =~ "bold"
      refute out =~ "**"
      # The link keeps its URL visible for terminal auto-detection.
      assert out =~ "link"
      assert out =~ "https://example.com"
      # Code fences keep their content (highlighted where a lexer exists).
      assert out =~ "def hello"
    end

    test "wide characters wrap early instead of overflowing the row", %{state: state} do
      {state, []} = Tui.update({:resize, 10, 24}, state)
      body = String.duplicate("你好世界", 3)
      chat = %{state.chat | messages: [%{role: :assistant, text: body}]}

      lines = %{state | chat: chat} |> Tui.view() |> texts()

      # Nothing is lost: every character is still present somewhere.
      joined = Enum.join(lines, "")
      for char <- String.graphemes(body), do: assert(joined =~ char)

      # And no row is wider than the terminal in display columns.
      for line <- lines do
        assert TermUI.Renderer.DisplayWidth.string_width(line) <= 10
      end
    end

    test "code indentation survives wrapping", %{state: state} do
      entry = %{
        role: :tool,
        name: "t",
        code: "if x then\n  y = 1\nend",
        result: nil,
        ok: nil,
        done: false
      }

      out = rendered(%{state | chat: %{state.chat | messages: [entry]}})
      assert out =~ "│   y = 1"
    end

    test "init reads runtime-provided dimensions" do
      {:ok, app} =
        App.start_link(
          name: nil,
          params: %{session_opts: [model_fun: reply_model("x"), api_key: "test"]}
        )

      state = Tui.init(epix: [chat_app: app], dimensions: {123, 45})
      assert %{width: 123, height: 45} = state
    end

    test "long tool code is capped and Ctrl+O expands it", %{state: state} do
      code = Enum.map_join(1..20, "\n", &"line #{&1}")
      entry = %{role: :tool, name: "t", code: code, result: nil, ok: nil, done: false}
      state = %{state | chat: %{state.chat | messages: [entry]}, height: 60}

      out = rendered(state)
      assert out =~ "line 6"
      refute out =~ "line 7"
      assert out =~ "…"

      {state, []} = Tui.update(:toggle_expand, state)
      out = rendered(state)
      assert out =~ "line 7"
      assert out =~ "line 20"
      assert rendered(state) =~ "≡ full"
    end

    test "page up scrolls back through the transcript; page down returns to live", %{
      state: state
    } do
      {state, []} = Tui.update({:resize, 40, 10}, state)
      messages = for n <- 1..20, do: %{role: :user, text: "message number #{n}"}
      state = %{state | chat: %{state.chat | messages: messages}}

      live = rendered(state)
      assert live =~ "message number 20"
      refute live =~ "message number 1\n"

      {state, []} = Tui.update({:scroll, :up}, state)
      scrolled = rendered(state)
      refute scrolled =~ "message number 20"
      assert scrolled =~ "↑"

      # Scrolling is clamped at the top: the first message becomes visible.
      state =
        Enum.reduce(1..50, state, fn _, state ->
          {state, []} = Tui.update({:scroll, :up}, state)
          state
        end)

      assert rendered(state) =~ "message number 1"

      # Page down all the way re-follows the tail.
      state =
        Enum.reduce(1..60, state, fn _, state ->
          {state, []} = Tui.update({:scroll, :down}, state)
          state
        end)

      assert state.follow
      assert rendered(state) =~ "message number 20"
    end
  end

  describe "render cache" do
    setup do
      state = start_state(reply_model("unused"))
      {state, []} = Tui.update({:resize, 40, 60}, state)
      code = Enum.map_join(1..10, "\n", &"line #{&1}")
      tool = %{role: :tool, name: "t", code: code, result: "4", ok: true, done: true}
      messages = [%{role: :user, text: "first"}, tool, %{role: :assistant, text: "stream"}]
      %{state: push(state, messages), messages: messages}
    end

    test "only a message whose text changed is rendered again", %{state: state, messages: msgs} do
      [first, tool, reply] = msgs
      state = state |> plant_marker(0, "cached user") |> plant_marker(1, "cached tool")

      state = push(state, [first, tool, %{reply | text: "stream *more*"}])
      out = rendered(state)

      assert out =~ "cached user 1"
      assert out =~ "cached tool 1"
      refute out =~ "» first"
      assert out =~ "stream more"
    end

    test "Ctrl+O renders tool entries again but keeps prose cached", %{state: state} do
      state = state |> plant_marker(0, "cached user") |> plant_marker(2, "cached reply")
      {state, []} = Tui.update(:toggle_expand, state)
      out = rendered(state)

      assert out =~ "line 10"
      assert out =~ "cached user 1"
      assert out =~ "cached reply 1"
    end

    test "a new width renders everything again", %{state: state} do
      state = plant_marker(state, 0, "cached user")
      {state, []} = Tui.update({:resize, 41, 60}, state)
      out = rendered(state)

      assert out =~ "» first"
      refute out =~ "cached user"
    end

    test "scrolling measures the transcript from the cache", %{state: state} do
      # The marker is three rows where "» first" took two, so page up reaches
      # its first row only if max_scroll counts the cached rows.
      {state, []} = Tui.update({:resize, 40, 8}, state)
      state = plant_marker(state, 0, "cached user")

      state = Enum.reduce(1..20, state, fn _, state -> page_up(state) end)
      assert state |> Tui.view() |> texts() |> hd() == "cached user 1"
    end
  end

  describe "view/1 entries, wrapping and chrome" do
    setup do
      %{state: start_state(reply_model("unused"))}
    end

    test "the status bar names each run status", %{state: state} do
      for {status, label} <- [
            idle: "ready",
            thinking: "thinking…",
            running_tools: "running tools…"
          ] do
        assert rendered(%{state | chat: %{state.chat | status: status}}) =~ " #{label} "
      end
    end

    test "the status bar spans the full width and is cut on narrow terminals", %{
      state: state
    } do
      chat = %{state.chat | status: :running_tools, tokens: 12_345}

      for width <- [60, 8] do
        {state, []} = Tui.update({:resize, width, 5}, %{state | chat: chat})
        [bar] = state |> Tui.view() |> texts() |> Enum.filter(&(&1 =~ "running"))
        assert TermUI.Renderer.DisplayWidth.string_width(bar) == width
      end
    end

    test "a tool without code shows its header and result only", %{state: state} do
      entry = %{role: :tool, name: "kv_get", code: nil, result: "v1", ok: true, done: true}
      lines = state |> with_messages([entry]) |> Tui.view() |> texts()

      assert ["✓ kv_get", "  v1", ""] ==
               Enum.drop_while(lines, &(&1 != "✓ kv_get")) |> Enum.take(3)

      refute Enum.any?(lines, &(&1 =~ "│"))
    end

    test "a finished tool with no result shows just its header", %{state: state} do
      entry = %{role: :tool, name: "kv_put", code: nil, result: nil, ok: true, done: true}
      lines = state |> with_messages([entry]) |> Tui.view() |> texts()

      assert ["✓ kv_put", ""] == Enum.drop_while(lines, &(&1 != "✓ kv_put")) |> Enum.take(2)
    end

    test "long tool results are capped at three lines until expanded", %{state: state} do
      result = Enum.map_join(1..5, "\n", &"out #{&1}")
      entry = %{role: :tool, name: "t", code: nil, result: result, ok: true, done: true}
      state = with_messages(state, [entry])

      out = rendered(state)
      assert out =~ "out 3"
      refute out =~ "out 4"
      assert out =~ "  …"

      {state, []} = Tui.update(:toggle_expand, state)
      out = rendered(state)
      assert out =~ "out 5"
      refute out =~ "  …"
    end

    test "blank lines inside a message are kept", %{state: state} do
      lines =
        state |> with_messages([%{role: :user, text: "one\n\ntwo"}]) |> Tui.view() |> texts()

      assert ["» one", "", "two"] == Enum.drop_while(lines, &(&1 != "» one")) |> Enum.take(3)
    end

    test "a word wider than the row is hard-broken without losing characters", %{
      state: state
    } do
      url = "https://example.com/a/long/path"
      lines = lines_at(state, 10, 24, [%{role: :user, text: "see " <> url}])

      assert "» see" in lines
      content = Enum.drop_while(lines, &(&1 != "» see")) |> Enum.drop(1) |> Enum.take(4)
      assert Enum.join(content) == url
      for row <- content, do: assert(String.length(row) <= 10)
    end

    test "a grapheme wider than the whole row is forced onto a row of its own", %{
      state: state
    } do
      # One column cannot hold a two-column character: it must still render
      # (once, on its own row) rather than loop or vanish.
      messages = [%{role: :user, text: "你好"}, %{role: :assistant, text: "世界"}]
      lines = lines_at(state, 1, 24, messages)

      wide = Enum.filter(lines, &(&1 =~ ~r/\p{Han}/u))
      assert wide == ["你", "好", "世", "界"]
    end

    test "a markdown span that does not fit the rest of the row moves to the next", %{
      state: state
    } do
      # Four graphemes fit term_ui's count, but "你" needs two columns after "abc".
      lines = lines_at(state, 4, 24, [%{role: :assistant, text: "abc**你**"}])
      assert ["abc", "你"] == Enum.drop_while(lines, &(&1 != "abc")) |> Enum.take(2)
    end

    test "an image with no alt text leaves a blank row inside the message", %{state: state} do
      body = "above\n\n![](diagram.png)\n\nbelow"
      lines = state |> with_messages([%{role: :assistant, text: body}]) |> Tui.view() |> texts()

      between = lines |> Enum.drop_while(&(&1 != "above")) |> Enum.drop(1)
      {gap, ["below" | _]} = Enum.split_while(between, &(&1 != "below"))
      assert gap != []
      assert Enum.all?(gap, &(&1 == ""))
    end

    test "tabs and control characters in tool and assistant text are measured as drawn", %{
      state: state
    } do
      code = "if x then\r\n\ty = 1\r\nend"
      result = "\t\t\tdeep\rnext\e[31m"
      entry = %{role: :tool, name: "t", code: code, result: result, ok: true, done: true}
      assistant = %{role: :assistant, text: "```lua\nfor i=1,3 do\n\tprint(i)\nend\n```"}
      lines = lines_at(state, 16, 24, [entry, assistant])
      out = Enum.join(lines, "\n")

      # Tabs indent to the next stop instead of collapsing to one cell.
      assert out =~ "│     y = 1"
      assert out =~ "    print(i)"
      # A lone CR is a line break, not a cell.
      assert "  next [31m" in lines

      # term_ui draws one cell per grapheme: no row may hold more than fit, or
      # any character the cell sanitiser would draw differently than measured.
      for line <- lines do
        refute line =~ ~r/[\x00-\x1F\x7F]/
        assert length(String.graphemes(line)) <= 16
      end
    end

    test "a long draft takes at most h - 2 rows, keeping the status bar and a transcript row",
         %{state: state} do
      state = type(state, String.duplicate("word ", 40))
      lines = lines_at(state, 20, 6, [%{role: :user, text: "visible"}])

      assert length(lines) == 6
      # The one transcript row is the blank that closes the message.
      assert [transcript, status | input] = lines
      assert transcript == ""
      assert status =~ "ready"
      assert length(input) == 4
      assert List.last(input) =~ "▌"
    end

    test "tiny terminals render exactly their height without crashing", %{state: state} do
      tool = %{
        role: :tool,
        name: "t",
        code: "a\tb\nc",
        result: "x\ny\nz\nw",
        ok: false,
        done: true
      }

      messages = [
        %{role: :user, text: "hello there"},
        %{role: :assistant, text: "# Head\n\n- item **one**\n\n```elixir\nx = 1\n```\n\n你好"},
        tool,
        %{role: :error, text: "error: :boom"}
      ]

      state = state |> type("a fairly long draft") |> with_messages(messages)

      for width <- 1..5, height <- 0..3 do
        {state, []} = Tui.update({:resize, width, height}, state)
        assert length(state |> Tui.view() |> texts()) == height

        # Scrolling and expanding stay in bounds, and the draft keeps its row.
        state =
          Enum.reduce([{:scroll, :up}, :toggle_expand, {:scroll, :down}], state, fn msg, state ->
            {state, []} = Tui.update(msg, state)
            state
          end)

        lines = state |> Tui.view() |> texts()
        assert length(lines) == height
        if height > 0, do: assert(List.last(lines) =~ "▌")
        if height >= 2, do: assert(Enum.at(lines, -2) =~ String.slice(" ready", 0, width))
      end
    end

    test "terminals narrower than the tool gutter still show every character", %{
      state: state
    } do
      entry = %{role: :tool, name: "t", code: "ab", result: "xy", ok: true, done: true}
      out = state |> lines_at(3, 24, [entry]) |> Enum.join("\n")

      for row <- ["│ a", "│ b", "  x", "  y"], do: assert(out =~ row)
    end
  end

  describe "normalize/1" do
    test "folds CRLF and lone CR into LF" do
      assert Tui.normalize("a\r\nb\rc\n\r\nd") == "a\nb\nc\n\nd"
    end

    test "expands tabs to the next four-column stop, per line" do
      assert Tui.normalize("\tx") == "    x"
      assert Tui.normalize("ab\tc") == "ab  c"
      assert Tui.normalize("abcd\te") == "abcd    e"
      assert Tui.normalize("a\t\tb") == "a       b"
      # Stops count display columns: a wide character takes two.
      assert Tui.normalize("你\tx") == "你  x"
      assert Tui.normalize("abc\n\tx\r\n12\ty") == "abc\n    x\n12  y"
    end

    test "turns other C0 and C1 controls and DEL into spaces" do
      assert Tui.normalize("a\0b\ac\ed\x7Fe\u0085f\u009Bg") == "a b c d e f g"
      assert Tui.normalize("plain text, é 你 👍🏽") == "plain text, é 你 👍🏽"
    end
  end

  describe "end to end against a real Chat.App" do
    test "init without a chat app starts its own from session_opts" do
      state =
        Tui.init(
          epix: [session_opts: [model_fun: reply_model("from own app"), api_key: "test"]],
          dimensions: {80, 24}
        )

      assert is_pid(state.app)
      assert %{messages: [], status: :idle} = state.chat

      {state, []} = Tui.update(:submit, type(state, "hi"))

      state =
        await_until(state, fn state ->
          state.chat.status == :idle and
            Enum.any?(state.chat.messages, &(&1.text == "from own app"))
        end)

      assert rendered(state) =~ "from own app"
    end

    test "submit dispatches, Solve pushes updates, view shows the reply" do
      state = start_state(reply_model("hello back"))
      assert state.chat.status == :idle

      state = type(state, "hi там")
      {state, []} = Tui.update(:submit, state)
      assert %{input: "", cursor: 0} = state

      state =
        await_until(state, fn state ->
          state.chat.status == :idle and
            Enum.any?(state.chat.messages, &(&1.role == :assistant and &1.text == "hello back"))
        end)

      out = rendered(state)
      assert out =~ "» hi там"
      assert out =~ "hello back"
      assert out =~ "ready"
    end

    test "submitting during a run steers it", %{} do
      state = start_state(blocking_model(self()))

      state = type(state, "go")
      {state, []} = Tui.update(:submit, state)
      assert_receive :model_running, 1000

      state = await_until(state, &(&1.chat.status != :idle))

      state = type(state, "also consider this")
      {state, []} = Tui.update(:submit, state)
      assert state.input == ""

      state =
        await_until(state, fn state ->
          Enum.any?(state.chat.messages, &(&1.role == :user and &1.text == "also consider this"))
        end)

      assert Enum.any?(state.chat.log, &(&1 =~ "↷ steer: also consider this"))

      # Clean up: cancel the blocked run and wait for idle.
      {state, []} = Tui.update(:cancel, state)
      await_until(state, &(&1.chat.status == :idle))
    end
  end
end
