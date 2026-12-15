defmodule Epix.AbortTest do
  use ExUnit.Case, async: true

  alias Epix.Abort

  test "a fresh token is not cancelled; cancel is idempotent" do
    abort = Abort.new()
    refute Abort.cancelled?(abort)

    assert :ok = Abort.cancel(abort)
    assert :ok = Abort.cancel(abort)
    assert Abort.cancelled?(abort)
  end

  test "nil reads as never cancelled" do
    refute Abort.cancelled?(nil)
  end

  test "cancellation set in one process is seen in another" do
    abort = Abort.new()
    task = Task.async(fn -> Abort.cancel(abort) end)
    Task.await(task)
    assert Abort.cancelled?(abort)
  end

  test "tokens are independent" do
    a = Abort.new()
    b = Abort.new()
    Abort.cancel(a)
    refute Abort.cancelled?(b)
  end
end
