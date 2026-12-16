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

  describe "sleep/2" do
    test "waits the full time when not cancelled" do
      {ms, :ok} = :timer.tc(fn -> Abort.sleep(Abort.new(), 120) end, :millisecond)
      assert ms >= 120
    end

    test "wakes early when cancelled from another process" do
      abort = Abort.new()
      spawn(fn -> Process.sleep(30) && Abort.cancel(abort) end)

      {ms, result} = :timer.tc(fn -> Abort.sleep(abort, 10_000) end, :millisecond)
      assert result == :cancelled
      assert ms < 1_000
    end

    test "returns at once for an already cancelled token, and treats nil as never" do
      abort = Abort.new()
      Abort.cancel(abort)
      assert Abort.sleep(abort, 10_000) == :cancelled
      assert Abort.sleep(nil, 0) == :ok
    end
  end
end
