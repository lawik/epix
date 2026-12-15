defmodule Epix.StoreTest do
  use ExUnit.Case, async: true

  alias Epix.Store

  @moduletag :tmp_dir

  setup context do
    name = Module.concat(__MODULE__, "S#{System.unique_integer([:positive])}")
    {:ok, sup} = Store.start_link(name: name, dir: context.tmp_dir)
    %{store: name, sup: sup}
  end

  test "a store that was never started raises and mints no atoms" do
    base = "Elixir.EpixNeverStarted#{System.unique_integer([:positive])}"
    store = String.to_atom(base)

    assert_raise ArgumentError, fn -> Store.get(store, "ns", "k") end
    assert_raise ArgumentError, fn -> Store.put(store, "ns", "k", 1) end

    for suffix <- ["Registry", "DynamicSupervisor"] do
      assert_raise ArgumentError, fn -> String.to_existing_atom(base <> "." <> suffix) end
    end
  end

  test "put/get/delete within a namespace", %{store: store} do
    assert Store.get(store, "user:5", "name") == nil
    assert Store.put(store, "user:5", "name", "Ada") == :ok
    assert Store.get(store, "user:5", "name") == "Ada"
    assert Store.delete(store, "user:5", "name") == :ok
    assert Store.get(store, "user:5", "name") == nil
  end

  test "namespaces are isolated from each other", %{store: store} do
    Store.put(store, "a", "k", 1)
    Store.put(store, "b", "k", 2)
    assert Store.get(store, "a", "k") == 1
    assert Store.get(store, "b", "k") == 2
  end

  test "keys lists a namespace's keys in order", %{store: store} do
    Store.put(store, "ns", "b", 2)
    Store.put(store, "ns", "a", 1)
    assert Store.keys(store, "ns") == ["a", "b"]
    assert Store.keys(store, "empty") == []
  end

  test "stores arbitrary terms, including nested maps and lists", %{store: store} do
    value = %{"theme" => "dark", "tags" => ["x", "y"]}
    Store.put(store, "ns", "prefs", value)
    assert Store.get(store, "ns", "prefs") == value
  end

  test "get returns the given default for a missing key", %{store: store} do
    assert Store.get(store, "ns", "missing", :none) == :none
    Store.put(store, "ns", "present", false)
    assert Store.get(store, "ns", "present", :none) == false
  end

  test "deleting a missing key is a no-op", %{store: store} do
    assert Store.delete(store, "ns", "never-set") == :ok
    assert Store.keys(store, "ns") == []
  end

  test "path-like namespaces stay distinct and inside the store's directory",
       %{store: store, tmp_dir: dir} do
    namespaces = ["../escape", "a/b", "a_b", "user:5"]

    for {ns, i} <- Enum.with_index(namespaces), do: Store.put(store, ns, "k", i)

    for {ns, i} <- Enum.with_index(namespaces), do: assert(Store.get(store, ns, "k") == i)

    entries = File.ls!(dir)
    assert length(entries) == length(namespaces)
    assert Enum.all?(entries, &File.dir?(Path.join(dir, &1)))
    refute File.exists?(Path.join(Path.dirname(dir), "escape"))
  end

  test "callers racing to open a new namespace share one database", %{store: store, sup: sup} do
    [dynamic] =
      for {_id, pid, :supervisor, [DynamicSupervisor]} <- Supervisor.which_children(sup),
          do: pid

    # Hold the supervisor so every caller finds the namespace unopened and queues
    # a start request; on release, the first start wins and the rest are refused
    # as already started.
    :ok = :sys.suspend(dynamic)
    tasks = for i <- 1..5, do: Task.async(fn -> Store.put(store, "fresh", i, i * 10) end)
    wait_until(fn -> Process.info(dynamic, :message_queue_len) == {:message_queue_len, 5} end)
    :ok = :sys.resume(dynamic)

    assert Enum.map(tasks, &Task.await/1) == List.duplicate(:ok, 5)
    assert Enum.map(1..5, &Store.get(store, "fresh", &1)) == [10, 20, 30, 40, 50]
    assert %{active: 1} = DynamicSupervisor.count_children(dynamic)
  end

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(1)
        wait_until(fun, attempts - 1)
    end
  end

  test "data persists across a store restart", %{store: store, sup: sup, tmp_dir: dir} do
    Store.put(store, "ns", "k", "v")
    Supervisor.stop(sup)

    {:ok, _sup} = Store.start_link(name: store, dir: dir)
    assert Store.get(store, "ns", "k") == "v"
  end
end
