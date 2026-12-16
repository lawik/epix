defmodule Epix.SessionStoreTest do
  use ExUnit.Case, async: true

  alias Epix.SessionStore
  alias ReqLLM.Message

  @moduletag :tmp_dir

  defp msg(role, text), do: %Message{role: role, content: [%{type: :text, text: text}]}

  defp record(messages, namespaces \\ []),
    do: %{messages: messages, namespaces: namespaces, updated_at: 1}

  test "each session is its own db under an id-named directory", %{tmp_dir: dir} do
    {:ok, db} = SessionStore.open(dir, "sess-1")
    assert SessionStore.load(db) == nil

    rec = record([msg(:user, "hi")], ["agent:sess-1"])
    :ok = SessionStore.save(db, rec)
    assert SessionStore.load(db) == rec
    assert File.dir?(Path.join(dir, "sess-1"))
    CubDB.stop(db)
  end

  test "data survives reopening the same session db", %{tmp_dir: dir} do
    {:ok, db} = SessionStore.open(dir, "x")
    SessionStore.save(db, record([msg(:user, "remember")]))
    CubDB.stop(db)

    {:ok, reopened} = SessionStore.open(dir, "x")
    assert SessionStore.load(reopened).messages == [msg(:user, "remember")]
    CubDB.stop(reopened)
  end

  test "list returns the id-named directories (the session index)", %{tmp_dir: dir} do
    for id <- ["a", "b"] do
      {:ok, db} = SessionStore.open(dir, id)
      SessionStore.save(db, record([]))
      CubDB.stop(db)
    end

    assert Enum.sort(SessionStore.list(dir)) == ["a", "b"]
    assert SessionStore.list(Path.join(dir, "nope")) == []
  end

  test "delete removes a session's directory", %{tmp_dir: dir} do
    {:ok, db} = SessionStore.open(dir, "x")
    SessionStore.save(db, record([]))
    CubDB.stop(db)

    assert :ok = SessionStore.delete(dir, "x")
    refute File.dir?(Path.join(dir, "x"))
    assert SessionStore.list(dir) == []
  end

  describe "the log" do
    test "appends fold into the conversation; a replace starts it over and keeps the past",
         %{tmp_dir: dir} do
      {:ok, db} = SessionStore.open(dir, "log")
      :ok = SessionStore.record(db, {:append, [msg(:system, "s"), msg(:user, "a")]})
      :ok = SessionStore.record(db, {:append, [msg(:assistant, "b")]})

      assert SessionStore.load(db).messages == [
               msg(:system, "s"),
               msg(:user, "a"),
               msg(:assistant, "b")
             ]

      :ok = SessionStore.record(db, {:replace, [msg(:system, "s"), msg(:user, "summary")]})
      :ok = SessionStore.record(db, {:append, [msg(:user, "c")]})

      assert SessionStore.load(db).messages == [
               msg(:system, "s"),
               msg(:user, "summary"),
               msg(:user, "c")
             ]

      # Everything before the replace is still in the log.
      assert SessionStore.size(db) == 4
      assert [{2, {:replace, _}}, {3, {:append, _}}] = SessionStore.ops(db)
      CubDB.stop(db)
    end

    test "save writes the messages only when the log does not already hold them", %{tmp_dir: dir} do
      {:ok, db} = SessionStore.open(dir, "save")
      :ok = SessionStore.record(db, {:append, [msg(:user, "hi")]})
      :ok = SessionStore.save(db, record([msg(:user, "hi")], ["n"]))
      assert SessionStore.size(db) == 1
      assert SessionStore.load(db) == record([msg(:user, "hi")], ["n"])
      CubDB.stop(db)
    end

    test "interrupted lists intents without a result", %{tmp_dir: dir} do
      {:ok, db} = SessionStore.open(dir, "intent")
      result = %Message{role: :tool, content: [%{type: :text, text: "r"}], tool_call_id: "a"}
      :ok = SessionStore.record(db, {:intent, ["a", "b"]})
      :ok = SessionStore.record(db, {:append, [result]})
      assert SessionStore.interrupted(db) == ["b"]
      CubDB.stop(db)
    end

    test "a db saved as one record before the log is read and then moved into it",
         %{tmp_dir: dir} do
      {:ok, db} = SessionStore.open(dir, "legacy")
      :ok = CubDB.put(db, :record, record([msg(:user, "old")], ["n"]))
      assert SessionStore.load(db) == record([msg(:user, "old")], ["n"])

      :ok = SessionStore.record(db, {:append, [msg(:assistant, "new")]})
      assert SessionStore.load(db).messages == [msg(:user, "old"), msg(:assistant, "new")]
      assert SessionStore.load(db).namespaces == ["n"]
      assert CubDB.get(db, :record) == nil
      CubDB.stop(db)
    end
  end

  describe "fork/4" do
    test "copies the conversation as of a point in the log, noting the parent", %{tmp_dir: dir} do
      {:ok, db} = SessionStore.open(dir, "parent")
      :ok = SessionStore.save(db, record([msg(:user, "one")], ["shared"]))
      :ok = SessionStore.record(db, {:append, [msg(:assistant, "two")]})
      CubDB.stop(db)

      assert :ok = SessionStore.fork(dir, "parent", "all")
      assert :ok = SessionStore.fork(dir, "parent", "early", 0)
      assert SessionStore.fork(dir, "parent", "all") == {:error, :exists}
      assert SessionStore.fork(dir, "nobody", "x") == {:error, :not_found}

      {:ok, all} = SessionStore.open(dir, "all")
      loaded = SessionStore.load(all)
      assert loaded.messages == [msg(:user, "one"), msg(:assistant, "two")]
      assert loaded.namespaces == ["shared"]
      assert loaded.parent == %{id: "parent", at: 1}
      CubDB.stop(all)

      {:ok, early} = SessionStore.open(dir, "early")
      assert SessionStore.load(early).messages == [msg(:user, "one")]
      CubDB.stop(early)
    end
  end
end
