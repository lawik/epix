# Times Epix.Tui frames over a 200-message transcript, driven the way the
# TermUI runtime drives it: a Solve update goes through handle_info/2, a key
# through update/2, then the frame is drawn with view/1.
#
#   mix run bench/tui_render.exs
alias Epix.Tui

assistant = """
Here is the plan, with **bold** and `code` and a [link](https://example.com):

1. Read the file and find the `wrap/2` helper.
2. Replace the splitting so that runs of spaces survive.

```elixir
defp wrap(body, width) do
  body |> String.split("\\n") |> Enum.flat_map(&wrap_line(&1, width))
end
```

That keeps indentation intact. A longer paragraph follows so wrapping has to
do some real work at eighty columns, with several sentences of plain prose.
"""

tool = %{
  role: :tool,
  name: "lua_eval",
  code: Enum.map_join(1..12, "\n", &"local x#{&1} = fs.read('file#{&1}.txt')"),
  result: Enum.map_join(1..8, "\n", &"line #{&1} of the result output"),
  ok: true,
  done: true
}

messages =
  for n <- 1..200 do
    case rem(n, 4) do
      0 -> %{role: :assistant, text: assistant}
      1 -> %{role: :user, text: "question number #{n}: what does this function do?"}
      2 -> tool
      3 -> %{role: :assistant, text: "Short reply #{n}."}
    end
  end

{:ok, app} =
  Epix.Chat.App.start_link(
    name: nil,
    params: %{session_opts: [model_fun: fn _, _, _ -> {:error, :unused} end, api_key: "x"]}
  )

state = Tui.init(epix: [chat_app: app], dimensions: {100, 40})

push = fn state, messages ->
  chat = %{state.chat | messages: messages}

  Tui.handle_info(
    %Solve.Message{
      type: :update,
      payload: %Solve.Update{app: app, controller_name: :chat, exposed_state: chat}
    },
    state
  )
end

time = fn label, runs, fun ->
  # Warm up, then time each run.
  fun.(0)

  times =
    for i <- 1..runs do
      {us, _} = :timer.tc(fn -> fun.(i) end)
      us
    end

  sorted = Enum.sort(times)
  median = Enum.at(sorted, div(runs, 2))
  mean = div(Enum.sum(times), runs)
  IO.puts(String.pad_trailing(label, 44) <> "median #{median / 1000} ms  mean #{mean / 1000} ms")
end

state = push.(state, messages)

time.("idle frame (view only)", 30, fn _ -> Tui.view(state) end)

# The last message is a markdown reply still streaming in.
time.("streaming frame (delta + view)", 30, fn i ->
  streamed = List.update_at(messages, -1, &%{&1 | text: &1.text <> " more#{i}"})
  state |> push.(streamed) |> Tui.view()
end)

time.("new message appended (update + view)", 30, fn i ->
  state |> push.(messages ++ [%{role: :user, text: "new #{i}"}]) |> Tui.view()
end)

time.("page up (update + view)", 30, fn _ ->
  {state, _} = Tui.update({:scroll, :up}, state)
  Tui.view(state)
end)

time.("Ctrl+O toggle (update + view)", 30, fn _ ->
  {state, _} = Tui.update(:toggle_expand, state)
  Tui.view(state)
end)

time.("resize width (update + view)", 30, fn i ->
  {state, _} = Tui.update({:resize, 99, 40 + i}, state)
  Tui.view(state)
end)
