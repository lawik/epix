defmodule Epix.Tui do
  @moduledoc """
  Terminal frontend: a TermUI Elm app rendering the chat controller's state.

  The Solve controller stays the source of truth for the transcript; this
  module holds only view-local state (input draft and cursor, history, scroll
  offset, terminal size, and each message's rendered rows). Solve pushes
  `%Solve.Message{}` updates to the runtime process, which forwards them here
  via `handle_info/2` - the TermUI runtime hands any message it does not
  recognize to the root module.

  Assistant messages render as markdown (headings, emphasis, code fences with
  makeup highlighting where a lexer exists, links as underlined text with the
  URL kept visible for terminal auto-detection). All wrapping measures display
  columns via `TermUI.Renderer.DisplayWidth`, over-estimating ambiguous
  clusters: wide text may wrap a little early, but rows never exceed the
  terminal width, so nothing is clipped. Text is normalised first
  (`normalize/1`): control characters measure as zero columns but draw as one.

  Start interactively with `Epix.Tui.run(session_opts: Epix.Model.from_env())`.

  Keys: Enter submits (steers the run when one is active), Esc cancels the
  in-flight run, Ctrl+C quits. Arrows/Home/End (or Ctrl+A/Ctrl+E) edit the
  draft, Up/Down recall input history, PageUp/PageDown scroll the transcript
  (a scrolled-back view holds still as output arrives; PageDown to the bottom
  resumes following), Ctrl+O toggles full tool code/output.
  """

  use TermUI.Elm

  alias Epix.Chat.App
  alias TermUI.Event
  alias TermUI.Markdown
  alias TermUI.Renderer.DisplayWidth
  alias TermUI.Renderer.Style

  @user_style Style.new(fg: :cyan, attrs: [:bold])
  @dim_style Style.new(fg: :bright_black)
  @tool_style Style.new(fg: :yellow)
  @ok_style Style.new(fg: :green)
  @fail_style Style.new(fg: :red)
  @bar_style Style.new(fg: :black, bg: :white)

  @code_cap 6
  @result_cap 3
  @input_cap 5
  @history_cap 100
  @tab_stop 4

  # C0 controls other than tab and newline (CR is folded into LF first), DEL
  # and the C1 controls: term_ui measures each as zero columns but draws it
  # as a one-column space.
  @control_chars Enum.map(Enum.to_list(0x00..0x1F) -- [?\t, ?\n], &<<&1>>) ++
                   [<<0x7F>>] ++ Enum.map(0x80..0x9F, &<<&1::utf8>>)

  @doc """
  Runs the TUI, blocking until quit. Starts its own `Epix.Chat.App` with
  `opts[:session_opts]` unless a running app is given as `opts[:chat_app]`.
  """
  @spec run(keyword()) :: :ok | {:error, term()}
  def run(opts \\ []) do
    TermUI.Runtime.run(root: __MODULE__, epix: opts)
  end

  @impl TermUI.Elm
  def init(opts) do
    epix_opts = Keyword.get(opts, :epix, [])
    app = epix_opts[:chat_app] || start_app!(epix_opts)
    chat = Solve.subscribe(app, :chat, self())
    {width, height} = initial_dimensions(opts)

    relayout(%{
      app: app,
      chat: chat,
      input: "",
      cursor: 0,
      history: [],
      hist_idx: nil,
      stash: "",
      scroll_top: 0,
      follow: true,
      expanded: false,
      rendered: [],
      width: width,
      height: height
    })
  end

  # The runtime passes :dimensions on newer term_ui; fall back to asking the
  # tty directly, and to 80x24 when there is no terminal (tests, pipes).
  defp initial_dimensions(opts) do
    case Keyword.get(opts, :dimensions) do
      {width, height} when is_integer(width) and is_integer(height) ->
        {width, height}

      _ ->
        with {:ok, width} <- :io.columns(), {:ok, height} <- :io.rows() do
          {width, height}
        else
          _ -> {80, 24}
        end
    end
  end

  @impl TermUI.Elm
  def event_to_msg(%Event.Key{key: key, modifiers: mods}, _state) do
    case key_msg(key, :ctrl in mods, mods) do
      nil -> :ignore
      msg -> {:msg, msg}
    end
  end

  def event_to_msg(%Event.Paste{content: content}, _state), do: {:msg, {:paste, content}}

  def event_to_msg(%Event.Resize{width: width, height: height}, _state) do
    {:msg, {:resize, width, height}}
  end

  def event_to_msg(_event, _state), do: :ignore

  defp key_msg("c", true, _mods), do: :quit
  defp key_msg("a", true, _mods), do: :cursor_home
  defp key_msg("e", true, _mods), do: :cursor_end
  defp key_msg("o", true, _mods), do: :toggle_expand
  defp key_msg(:enter, _ctrl, _mods), do: :submit
  defp key_msg(:escape, _ctrl, _mods), do: :cancel
  defp key_msg(:backspace, _ctrl, _mods), do: :backspace
  defp key_msg(:delete, _ctrl, _mods), do: :delete
  defp key_msg(:left, _ctrl, _mods), do: {:move, -1}
  defp key_msg(:right, _ctrl, _mods), do: {:move, 1}
  defp key_msg(:up, _ctrl, _mods), do: {:history, :prev}
  defp key_msg(:down, _ctrl, _mods), do: {:history, :next}
  defp key_msg(:home, _ctrl, _mods), do: :cursor_home
  defp key_msg(:end, _ctrl, _mods), do: :cursor_end
  defp key_msg(:page_up, _ctrl, _mods), do: {:scroll, :up}
  defp key_msg(:page_down, _ctrl, _mods), do: {:scroll, :down}
  defp key_msg(key, false, []) when is_binary(key), do: {:char, key}
  defp key_msg(_key, _ctrl, _mods), do: nil

  # Every message ends in relayout/1, as every frame does in pi's
  # ScrollView.updateLayout(): a new width, expanded tool output or a draft that
  # wraps to more or fewer rows changes the layout, and the offset is re-clamped
  # against it.
  @impl TermUI.Elm
  def update(msg, state) do
    {state, commands} = apply_msg(msg, state)
    {relayout(state), commands}
  end

  defp apply_msg({:char, char}, state), do: {insert(state, char), []}

  defp apply_msg({:paste, content}, state) do
    {insert(state, content |> normalize() |> String.replace("\n", " ")), []}
  end

  defp apply_msg(:backspace, %{cursor: 0} = state), do: {state, []}

  defp apply_msg(:backspace, state) do
    {before, aft} = split_input(state)
    input = Enum.join(Enum.drop(before, -1)) <> Enum.join(aft)
    {%{state | input: input, cursor: state.cursor - 1, hist_idx: nil}, []}
  end

  defp apply_msg(:delete, state) do
    {before, aft} = split_input(state)

    case aft do
      [] -> {state, []}
      [_ | rest] -> {%{state | input: Enum.join(before) <> Enum.join(rest), hist_idx: nil}, []}
    end
  end

  defp apply_msg({:move, delta}, state) do
    {%{state | cursor: clamp(state.cursor + delta, 0, String.length(state.input))}, []}
  end

  defp apply_msg(:cursor_home, state), do: {%{state | cursor: 0}, []}
  defp apply_msg(:cursor_end, state), do: {%{state | cursor: String.length(state.input)}, []}

  defp apply_msg({:history, :prev}, %{history: []} = state), do: {state, []}

  defp apply_msg({:history, :prev}, %{hist_idx: nil} = state) do
    {recall(%{state | stash: state.input}, 0), []}
  end

  defp apply_msg({:history, :prev}, %{hist_idx: idx} = state) do
    if idx < length(state.history) - 1, do: {recall(state, idx + 1), []}, else: {state, []}
  end

  defp apply_msg({:history, :next}, %{hist_idx: nil} = state), do: {state, []}

  defp apply_msg({:history, :next}, %{hist_idx: 0} = state) do
    stash = state.stash

    {%{state | hist_idx: nil, stash: "", input: stash, cursor: String.length(stash)}, []}
  end

  defp apply_msg({:history, :next}, %{hist_idx: idx} = state), do: {recall(state, idx - 1), []}

  # Scrolling starts from the end while following, stops at either end, and
  # follows again once it reaches the end.
  defp apply_msg({:scroll, direction}, state) do
    page = max(div(state.height, 2), 1)
    delta = if direction == :up, do: -page, else: page
    max_top = max_scroll(state)
    top = clamp(top_row(state, max_top) + delta, 0, max_top)
    {%{state | scroll_top: top, follow: top == max_top}, []}
  end

  defp apply_msg(:toggle_expand, state), do: {%{state | expanded: not state.expanded}, []}

  defp apply_msg(:submit, state) do
    case String.trim(state.input) do
      "" ->
        {state, []}

      text ->
        # An idle session gets a new run; an active one is steered.
        event = if state.chat.status == :idle, do: :submit, else: :steer
        Solve.dispatch(state.app, :chat, event, %{text: text})

        history = [text | Enum.reject(state.history, &(&1 == text))]

        state = %{
          state
          | input: "",
            cursor: 0,
            follow: true,
            history: Enum.take(history, @history_cap),
            hist_idx: nil,
            stash: ""
        }

        {state, []}
    end
  end

  defp apply_msg(:cancel, state) do
    Solve.dispatch(state.app, :chat, :cancel, %{})
    {state, []}
  end

  defp apply_msg({:resize, width, height}, state) do
    {%{state | width: width, height: height}, []}
  end

  defp apply_msg(:quit, state), do: {state, [:quit]}

  defp apply_msg(_msg, state), do: {state, []}

  defp recall(state, idx) do
    text = Enum.at(state.history, idx)
    %{state | hist_idx: idx, input: text, cursor: String.length(text)}
  end

  @doc false
  # Solve pushes exposed-state updates to the runtime process; the runtime
  # forwards them here. Everything else (EXITs, stray messages) is ignored.
  @spec handle_info(term(), map()) :: map()
  def handle_info(
        %Solve.Message{type: :update, payload: %Solve.Update{exposed_state: chat}},
        state
      ) do
    relayout(%{state | chat: chat})
  end

  def handle_info(_message, state), do: state

  @doc """
  Makes text safe to measure and wrap: CRLF and lone CR become LF, a tab
  becomes spaces up to the next #{@tab_stop}-column stop, and any other C0 or C1
  control character (or DEL) becomes a space.

  `TermUI.Renderer.DisplayWidth` counts control characters as zero columns,
  but term_ui's cell sanitiser draws each one as a one-column space, so text
  that still holds them renders wider than it was measured.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(text) when is_binary(text) do
    text
    |> String.replace(["\r\n", "\r"], "\n")
    |> String.replace(@control_chars, " ")
    |> expand_tabs()
  end

  defp expand_tabs(text) do
    if String.contains?(text, "\t") do
      text |> String.split("\n") |> Enum.map_join("\n", &expand_line_tabs/1)
    else
      text
    end
  end

  # Tab stops count display columns from the start of the line.
  defp expand_line_tabs(line) do
    [first | rest] = String.split(line, "\t")

    {expanded, _column} =
      Enum.reduce(rest, {[first], DisplayWidth.string_width(first)}, fn segment, {acc, column} ->
        pad = @tab_stop - rem(column, @tab_stop)
        width = column + pad + DisplayWidth.string_width(segment)
        {[acc, String.duplicate(" ", pad), segment], width}
      end)

    IO.iodata_to_binary(expanded)
  end

  @impl TermUI.Elm
  def view(%{width: width} = state) do
    {transcript_height, status_height, input} = frame(state)
    transcript = transcript_rows(state)
    max_top = max(length(transcript) - transcript_height, 0)
    top = top_row(state, max_top)
    visible = transcript |> Enum.drop(top) |> Enum.take(transcript_height)

    padding = List.duplicate([{"", nil}], transcript_height - length(visible))
    status = List.duplicate(status_row(state, width, max_top - top), status_height)
    rows = padding ++ visible ++ status ++ Enum.map(input, &[{&1, nil}])

    stack(:vertical, Enum.map(rows, &Markdown.render_line_to_node/1))
  end

  # Splits the height into transcript, status bar and input rows, which add up
  # to exactly the terminal height so nothing is pushed off-screen. The draft
  # keeps its prompt row and takes at most h - 2 rows, leaving the status bar
  # and a transcript row from three rows up; below that the transcript gets
  # none, and a one-row terminal shows only the draft.
  defp frame(%{width: width, height: height} = state) do
    height = max(height, 0)
    cap = if height >= 3, do: min(height - 2, @input_cap), else: min(height, 1)
    input = state |> input_rows(width) |> Enum.take(-cap)
    status_height = min(height - length(input), 1)
    {height - status_height - length(input), status_height, input}
  end

  # --- transcript (each row is a styled line: a list of {text, style} spans) ---

  # `rendered` caches each message's rows, in transcript order, as {key, rows}.
  # relayout/1 refreshes it after every update/2 and handle_info/2, so view/1
  # and max_scroll/1 only look rows up. A message renders again only when its
  # key changed, such as the one still streaming. Entries match by position:
  # the projection only appends messages or updates them in place.
  #
  # Then, like pi's ScrollView.updateLayout(), it re-clamps the scroll offset,
  # counted in rows from the top: following pins the view to the end as
  # content grows, a scrolled-back view keeps its top row (clamped to what can
  # scroll), and reaching the end follows again.
  defp relayout(state) do
    state = %{state | rendered: render_messages(state)}
    max_top = max_scroll(state)
    top = top_row(state, max_top)
    %{state | scroll_top: top, follow: top == max_top}
  end

  # The first transcript row on screen. view/1 asks too, so that a transcript
  # set without update/2 or handle_info/2 still shows its end while following.
  defp top_row(%{follow: true}, max_top), do: max_top
  defp top_row(%{scroll_top: top}, max_top), do: min(top, max_top)

  defp transcript_rows(state) do
    state |> render_messages() |> Enum.flat_map(fn {_key, rows} -> rows end)
  end

  defp render_messages(%{chat: %{messages: messages}, rendered: cached} = state) do
    render_messages(messages, cached, state.width, state.expanded)
  end

  defp render_messages([], _cached, _width, _expanded), do: []

  defp render_messages([message | messages], cached, width, expanded) do
    key = row_key(message, width, expanded)

    {rows, cached} =
      case cached do
        [{^key, rows} | rest] -> {rows, rest}
        [_stale | rest] -> {message_rows(message, width, expanded), rest}
        [] -> {message_rows(message, width, expanded), []}
      end

    [{key, rows} | render_messages(messages, cached, width, expanded)]
  end

  # Expansion changes only tool entries, so Ctrl+O leaves prose cached.
  defp row_key(%{role: :tool} = message, width, expanded), do: {message, width, expanded}
  defp row_key(message, width, _expanded), do: {message, width}

  defp message_rows(%{role: :user, text: body}, width, _expanded) do
    rows("» " <> body, width, @user_style) ++ [[{"", nil}]]
  end

  # Assistant messages are markdown; term_ui wraps them by grapheme count, so
  # a display-width pass re-splits anything that would overflow the terminal.
  defp message_rows(%{role: :assistant, text: body}, width, _expanded) do
    markdown_rows(body, width) ++ [[{"", nil}]]
  end

  defp message_rows(%{role: :error, text: body}, width, _expanded) do
    rows(body, width, @fail_style) ++ [[{"", nil}]]
  end

  defp message_rows(%{role: :tool} = entry, width, expanded) do
    header_rows(entry, width) ++
      code_rows(entry.code, width, expanded) ++
      result_rows(entry, width, expanded) ++ [[{"", nil}]]
  end

  defp markdown_rows(body, width) do
    body
    |> normalize()
    |> Markdown.render(width)
    |> Enum.flat_map(&fit_spans(&1, width))
  end

  defp header_rows(%{done: false, name: name}, width) do
    rows("⚙ #{name}…", width, @tool_style)
  end

  defp header_rows(%{done: true, name: name, ok: ok}, width) do
    {mark, style} = if ok, do: {"✓", @ok_style}, else: {"✗", @fail_style}
    rows("#{mark} #{name}", width, style)
  end

  defp code_rows(nil, _width, _expanded), do: []

  defp code_rows(code, width, expanded) do
    code
    |> capped(width - 4, if(expanded, do: :all, else: @code_cap))
    |> Enum.map(&[{"  │ " <> &1, @dim_style}])
  end

  # A running Lua tool may already carry a result via lua_result; show results
  # only once the tool is done to avoid flicker between the two events.
  defp result_rows(%{done: false}, _width, _expanded), do: []
  defp result_rows(%{result: nil}, _width, _expanded), do: []

  defp result_rows(%{result: result}, width, expanded) do
    result
    |> capped(width - 2, if(expanded, do: :all, else: @result_cap))
    |> Enum.map(&[{"  " <> &1, @dim_style}])
  end

  # --- chrome ---

  defp status_row(%{chat: chat} = state, width, below) do
    left = " #{status_label(chat.status)}"

    right =
      [
        if(state.expanded, do: "≡ full", else: nil),
        if(below > 0, do: "↑#{below}", else: nil),
        "#{chat.tokens}tok "
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")

    gap = max(width - DisplayWidth.string_width(left) - DisplayWidth.string_width(right), 1)
    {bar, _rest} = split_columns(left <> String.duplicate(" ", gap) <> right, width)
    [{bar, @bar_style}]
  end

  defp status_label(:idle), do: "ready"
  defp status_label(:thinking), do: "thinking…"
  defp status_label(:running_tools), do: "running tools…"

  # The draft wraps like any other text; the cursor block sits at the caret so
  # editing position is visible. Long drafts show their tail; frame/1 caps how
  # many rows so the transcript keeps room.
  defp input_rows(state, width) do
    {before, aft} = split_input(state)

    ("» " <> Enum.join(before) <> "▌" <> Enum.join(aft))
    |> wrap(max(width - 1, 1))
  end

  # --- helpers ---

  # Unregistered: the TUI holds the pid, and a second TUI instance must not
  # collide on a global name.
  defp start_app!(opts) do
    {:ok, app} = App.start_link(name: nil, params: %{session_opts: opts[:session_opts] || []})
    app
  end

  defp insert(state, text) do
    {before, aft} = split_input(state)
    input = Enum.join(before) <> text <> Enum.join(aft)
    %{state | input: input, cursor: state.cursor + String.length(text), hist_idx: nil}
  end

  defp split_input(%{input: input, cursor: cursor}) do
    input |> String.graphemes() |> Enum.split(cursor)
  end

  defp max_scroll(state) do
    {transcript_height, _status_height, _input} = frame(state)
    max(length(transcript_rows(state)) - transcript_height, 0)
  end

  defp clamp(value, low, high), do: value |> max(low) |> min(high)

  defp rows(body, width, style) do
    body |> normalize() |> wrap(width) |> Enum.map(&[{&1, style}])
  end

  defp capped(body, width, :all), do: body |> normalize() |> wrap(width)

  defp capped(body, width, cap) do
    lines = body |> normalize() |> wrap(width)

    case Enum.split(lines, cap) do
      {shown, []} -> shown
      {shown, _rest} -> shown ++ ["…"]
    end
  end

  # Re-splits a styled markdown line whose display width exceeds the terminal
  # width (term_ui wraps by grapheme count, which under-counts CJK/emoji).
  defp fit_spans([], _width), do: [[]]
  defp fit_spans(spans, width), do: do_fit(spans, width, width, [], [])

  defp do_fit([], _width, _rem, row, rows), do: Enum.reverse([Enum.reverse(row) | rows])

  defp do_fit([{text, style} | rest], width, rem, row, rows) do
    span_width = DisplayWidth.string_width(text)

    if span_width <= rem do
      do_fit(rest, width, rem - span_width, [{text, style} | row], rows)
    else
      case split_columns(text, rem) do
        {"", _} when row == [] ->
          # A single grapheme wider than the remaining full row: force it.
          {first, tail} = String.split_at(text, 1)
          do_fit([{tail, style} | rest], width, width, [], [[{first, style}] | rows])

        {"", _} ->
          do_fit([{text, style} | rest], width, width, [], [Enum.reverse(row) | rows])

        {head, tail} ->
          row = Enum.reverse([{head, style} | row])
          do_fit([{tail, style} | rest], width, width, [], [row | rows])
      end
    end
  end

  # Splits a string so the head occupies at most `cols` display columns.
  defp split_columns(text, cols) do
    {head, tail, _used} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], [], 0}, fn g, {head, tail, used} ->
        w = DisplayWidth.width(g)

        if tail == [] and used + w <= cols do
          {[g | head], tail, used + w}
        else
          {head, [g | tail], used}
        end
      end)

    {head |> Enum.reverse() |> Enum.join(), tail |> Enum.reverse() |> Enum.join()}
  end

  # Word-wraps to the terminal's display columns, splitting embedded newlines
  # first. Each returned line is a single render row; the renderer does not
  # wrap. Splitting and rejoining on single spaces preserves runs of spaces
  # (code indentation); only words wider than the row are hard-broken.
  defp wrap(body, width) when width < 1, do: wrap(body, 1)

  defp wrap(body, width) do
    body
    |> String.split("\n")
    |> Enum.flat_map(&wrap_line(&1, width))
  end

  defp wrap_line("", _width), do: [""]

  defp wrap_line(line, width) do
    line
    |> String.split(" ")
    |> Enum.flat_map(&break_word(&1, width))
    |> Enum.reduce([], &add_word(&2, &1, width))
    |> Enum.reverse()
  end

  defp add_word([], word, _width), do: [word]

  defp add_word([row | rest], word, width) do
    if DisplayWidth.string_width(row) + 1 + DisplayWidth.string_width(word) <= width do
      [row <> " " <> word | rest]
    else
      [word, row | rest]
    end
  end

  defp break_word(word, width) do
    if DisplayWidth.string_width(word) <= width do
      [word]
    else
      case split_columns(word, width) do
        {"", _rest} ->
          # First grapheme alone is wider than the row: force one through.
          {first, tail} = String.split_at(word, 1)
          [first | break_word(tail, width)]

        {head, rest} ->
          [head | break_word(rest, width)]
      end
    end
  end
end
