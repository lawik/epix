defmodule Epix.SessionStore do
  @moduledoc """
  Per-session durable storage — deliberately separate from `Epix.Store` (the
  namespaced KV) so the two can never be confused.

  A session is the history of one exchange with an agent (its conversation and the
  capabilities it was granted, like namespaces). It is persisted to **its own
  CubDB**, in a directory named by the session id under a base directory:

      <base_dir>/<session_id>/

  So each session is one storage backend, a KV namespace is a different one, and
  the set of sessions is just the set of id-named directories under `base_dir` —
  no separate index needed.

  ## The log

  The conversation is an append-only log of operations, written while a run is
  in progress (`record/2`), so a crash loses at most the step in flight:

    * `{:append, messages}` - messages added to the conversation;
    * `{:replace, messages}` - the whole conversation replaced (compaction,
      reset, a new system prompt). What came before stays in the log;
    * `{:intent, call_ids}` - tool calls about to run. A call with an intent
      but no result was interrupted, and may or may not have taken effect.

  `load/1` folds the log from the last replace into the current conversation.
  The rest of a session (granted namespaces, defined Lua tools, `updated_at`) is
  one metadata record. A db written before the log existed holds a single
  `:record`, which `load/1` still reads.

  A KV (`Epix.Store`) is namespaced and a session may be granted many namespaces;
  those are independent backends. This module never touches them, and a fork
  (`fork/4`) shares them with its parent.
  """

  alias ReqLLM.Message

  @legacy_key :record

  @type session_record :: %{
          required(:messages) => [Message.t()],
          required(:namespaces) => [String.t()],
          required(:updated_at) => integer(),
          # The Lua tools the session defined (absent in records saved before
          # tools were kept).
          optional(:tools) => %{String.t() => Epix.Lua.Sandbox.tool()},
          optional(:parent) => %{id: String.t(), at: non_neg_integer()}
        }

  @type op ::
          {:append, [Message.t()]}
          | {:replace, [Message.t()]}
          | {:intent, [String.t()]}

  @doc "Opens (creating if absent) the CubDB for session `id`, linked to the caller."
  @spec open(Path.t(), String.t()) :: {:ok, pid()} | {:error, term()}
  def open(base_dir, id), do: CubDB.start_link(data_dir: Path.join(base_dir, id))

  @doc """
  Loads the session: its metadata with the conversation folded from the log as
  `:messages`, or `nil` if nothing was saved yet.
  """
  @spec load(pid()) :: session_record() | nil
  def load(db) do
    case {CubDB.get(db, :meta), CubDB.get(db, :next_seq)} do
      {nil, nil} -> CubDB.get(db, @legacy_key)
      {meta, _seq} -> Map.put(meta || %{namespaces: [], updated_at: 0}, :messages, messages(db))
    end
  end

  @doc """
  Saves the session's metadata (everything but `:messages`), and its messages
  as a replace when they differ from what the log holds. During a run the
  messages are recorded step by step with `record/2`, so at its end they agree.
  """
  @spec save(pid(), session_record()) :: :ok
  def save(db, %{messages: messages} = record) do
    if messages != messages(db), do: record(db, {:replace, messages})
    CubDB.put(db, :meta, Map.delete(record, :messages))
  end

  @doc "Appends an operation to the log."
  @spec record(pid(), op()) :: :ok
  def record(db, {kind, _items} = op) when kind in [:append, :replace, :intent] do
    seq = next_seq(db)
    writes = [{{:op, seq}, op}, {:next_seq, seq + 1}]
    writes = if kind == :replace, do: [{:base, seq} | writes], else: writes
    CubDB.put_multi(db, Map.new(writes))
  end

  @doc "The log's operations from the last replace on, as `{seq, op}`."
  @spec ops(pid()) :: [{non_neg_integer(), op()}]
  def ops(db) do
    base = CubDB.get(db, :base, 0)

    db
    |> CubDB.select(min_key: {:op, base}, max_key: {:op, nil})
    |> Enum.map(fn {{:op, seq}, op} -> {seq, op} end)
  end

  @doc "The number of operations ever logged (the sequence number of the next)."
  @spec size(pid()) :: non_neg_integer()
  def size(db), do: next_seq(db)

  @doc """
  The ids of tool calls the log says were about to run but have no result in
  the conversation: interrupted by a crash, and possibly done.
  """
  @spec interrupted(pid()) :: [String.t()]
  def interrupted(db) do
    intended = for {_seq, {:intent, ids}} <- ops(db), id <- ids, do: id
    answered = MapSet.new(for %{role: :tool, tool_call_id: id} <- messages(db), do: id)
    Enum.reject(intended, &MapSet.member?(answered, &1))
  end

  @doc """
  Copies session `from` under `base_dir` to a new session `to`: its conversation
  as of log sequence number `at` (default all of it) and its metadata, with
  `parent: %{id: from, at: at}`. The kv and fs namespaces it was granted are
  shared, not copied. A session that is open (its db is held by a running
  `Epix.Session`) is given as `{:db, pid, id}`.
  """
  @spec fork(
          Path.t(),
          String.t() | {:db, pid(), String.t()},
          String.t(),
          non_neg_integer() | :latest
        ) ::
          :ok | {:error, term()}
  def fork(base_dir, from, to, at \\ :latest) do
    if File.exists?(Path.join(base_dir, to)) do
      {:error, :exists}
    else
      with_db(base_dir, from, &copy(&1, &2, base_dir, to, at))
    end
  end

  @doc "Lists the session ids that have storage under `base_dir` (the index)."
  @spec list(Path.t()) :: [String.t()]
  def list(base_dir) do
    case File.ls(base_dir) do
      {:ok, entries} -> Enum.filter(entries, &File.dir?(Path.join(base_dir, &1)))
      {:error, _reason} -> []
    end
  end

  @doc "Deletes a session's storage directory (the db must be closed first)."
  @spec delete(Path.t(), String.t()) :: :ok
  def delete(base_dir, id) do
    File.rm_rf!(Path.join(base_dir, id))
    :ok
  end

  defp copy(source, from_id, base_dir, to, at) do
    last = if at == :latest, do: next_seq(source) - 1, else: at
    messages = messages(source, last)
    meta = (CubDB.get(source, :meta) || %{namespaces: [], updated_at: 0}) |> Map.drop([:parent])
    {:ok, target} = open(base_dir, to)

    try do
      record(target, {:replace, messages})
      CubDB.put(target, :meta, Map.put(meta, :parent, %{id: from_id, at: last}))
    after
      CubDB.stop(target)
    end
  end

  # --- folding the log ---

  defp next_seq(db) do
    case CubDB.get(db, :next_seq) do
      nil -> if CubDB.get(db, @legacy_key), do: import_legacy(db), else: 0
      seq -> seq
    end
  end

  # A db from before the log: its record becomes the first replace.
  defp import_legacy(db) do
    record = CubDB.get(db, @legacy_key)
    CubDB.put_multi(db, %{{:op, 0} => {:replace, record.messages}, :next_seq => 1, :base => 0})
    CubDB.put(db, :meta, Map.delete(record, :messages))
    CubDB.delete(db, @legacy_key)
    1
  end

  defp messages(db), do: messages(db, nil)

  defp messages(db, last) do
    if CubDB.get(db, :next_seq) == nil and CubDB.get(db, @legacy_key) do
      CubDB.get(db, @legacy_key).messages
    else
      fold(db, last)
    end
  end

  # From the last replace at or before `last`, every append after it. Without
  # `last`, reading starts at the last replace (`:base`).
  defp fold(db, last) do
    {min, max} =
      if last == nil,
        do: {{:op, CubDB.get(db, :base, 0)}, {:op, nil}},
        else: {{:op, 0}, {:op, last}}

    db
    |> CubDB.select(min_key: min, max_key: max)
    |> Enum.reduce([], fn
      {_key, {:replace, messages}}, _acc -> [messages]
      {_key, {:append, messages}}, acc -> [messages | acc]
      {_key, {:intent, _ids}}, acc -> acc
    end)
    |> Enum.reverse()
    |> Enum.concat()
  end

  defp with_db(_base_dir, {:db, db, id}, fun), do: fun.(db, id)

  defp with_db(base_dir, from, fun) when is_binary(from) do
    if File.dir?(Path.join(base_dir, from)) do
      {:ok, db} = open(base_dir, from)

      try do
        fun.(db, from)
      after
        CubDB.stop(db)
      end
    else
      {:error, :not_found}
    end
  end
end
