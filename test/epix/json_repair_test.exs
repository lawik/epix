defmodule Epix.JsonRepairTest do
  @moduledoc """
  The almost-JSON models emit around Lua: each repair on its own, valid JSON
  passing through untouched, and text past repair keeping the strict error.
  """
  use ExUnit.Case, async: true

  alias Epix.JsonRepair

  test "valid JSON is decoded strictly and never repaired" do
    assert JsonRepair.decode(~s<{"code": "a\\nb \\"q\\" \\\\d \\u00e9"}>) ==
             {:ok, %{"code" => "a\nb \"q\" \\d é"}}

    assert JsonRepair.decode("[1, 2]") == {:ok, [1, 2]}
  end

  test "raw control characters inside a string are escaped" do
    assert JsonRepair.decode("{\"code\": \"local t = {}\n\tfor i = 1, 2 do end\r\"}") ==
             {:ok, %{"code" => "local t = {}\n\tfor i = 1, 2 do end\r"}, :repaired}

    assert JsonRepair.decode(<<"{\"c\": \"a", 1, "b\"}">>) ==
             {:ok, %{"c" => <<"a", 1, "b">>}, :repaired}
  end

  test "a backslash that starts no escape stands for itself" do
    assert JsonRepair.decode(~S<{"code": "return s:match('%d+\.%d')"}>) ==
             {:ok, %{"code" => ~S<return s:match('%d+\.%d')>}, :repaired}

    assert JsonRepair.decode(~S<{"code": "x\u12 \usepackage"}>) ==
             {:ok, %{"code" => ~S<x\u12 \usepackage>}, :repaired}
  end

  test "a quote that cannot close its string is escaped" do
    assert JsonRepair.decode(~s<{"code": "print("hi") return 1"}>) ==
             {:ok, %{"code" => ~s<print("hi") return 1>}, :repaired}
  end

  test "trailing commas and a code fence are dropped" do
    assert JsonRepair.decode(~s<{"a": [1, 2,], "b": 3,}>) ==
             {:ok, %{"a" => [1, 2], "b" => 3}, :repaired}

    fence = String.duplicate("`", 3)

    assert JsonRepair.decode(fence <> "json\n{\"a\": 1}\n" <> fence) ==
             {:ok, %{"a" => 1}, :repaired}
  end

  test "commas and quotes inside strings are left alone" do
    assert JsonRepair.decode("{\"code\": \"t = {1, 2,}\nreturn t\"}") ==
             {:ok, %{"code" => "t = {1, 2,}\nreturn t"}, :repaired}
  end

  test "text past repair keeps the strict decoder's error" do
    assert {:error, %Jason.DecodeError{}} = JsonRepair.decode(~s<{"code": "print("a", "b")"}>)
    assert {:error, %Jason.DecodeError{}} = JsonRepair.decode(~s<{"code": "unterminated>)
    assert {:error, %Jason.DecodeError{}} = JsonRepair.decode("")
  end

  test "multi-byte text survives the repair pass" do
    assert JsonRepair.decode("{\"t\": \"héllo ✓\n\"}") == {:ok, %{"t" => "héllo ✓\n"}, :repaired}
  end
end
