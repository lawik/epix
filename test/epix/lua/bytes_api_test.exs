defmodule Epix.Lua.BytesApiTest do
  @moduledoc "Exercises the always-on `bytes` binary helpers through the Sandbox."
  use ExUnit.Case, async: true

  alias Epix.Lua.Sandbox

  setup do
    {:ok, s} = Sandbox.start_link()
    %{sandbox: s}
  end

  describe "encodings" do
    test "hex round-trips", %{sandbox: s} do
      assert {:ok, ~s("deadbeef")} = Sandbox.eval(s, ~S|return bytes.hex("\xde\xad\xbe\xef")|)
      assert {:ok, ~s("abc")} = Sandbox.eval(s, ~S|return bytes.from_hex("616263")|)
    end

    test "from_hex tolerates whitespace and mixed case", %{sandbox: s} do
      assert {:ok, ~s("abc")} = Sandbox.eval(s, ~S|return bytes.from_hex("61 62 63")|)
      assert {:ok, ~s("JK")} = Sandbox.eval(s, ~S|return bytes.from_hex("4a4B")|)

      assert {:ok, "true"} =
               Sandbox.eval(s, ~S|return bytes.from_hex("DE ad\nbe\tEF") == "\xde\xad\xbe\xef"|)
    end

    test "base64 round-trips", %{sandbox: s} do
      assert {:ok, ~s("aGVsbG8=")} = Sandbox.eval(s, ~S|return bytes.base64("hello")|)
      assert {:ok, ~s("hello")} = Sandbox.eval(s, ~S|return bytes.from_base64("aGVsbG8=")|)
    end

    test "octal and bits render one group per byte", %{sandbox: s} do
      assert {:ok, ~s("101 102")} = Sandbox.eval(s, ~S|return bytes.octal("AB")|)
      assert {:ok, ~s("01000001 01000010")} = Sandbox.eval(s, ~S|return bytes.bits("AB")|)
    end

    test "from_base64 ignores line breaks, as in wrapped base64", %{sandbox: s} do
      assert {:ok, ~s("hello")} = Sandbox.eval(s, ~S|return bytes.from_base64("aGVs\nbG8=")|)
    end

    test "binary that is not text round-trips through the encodings", %{sandbox: s} do
      assert {:ok, ~s("AP8=")} = Sandbox.eval(s, ~S|return bytes.base64(bytes.from_hex("00ff"))|)

      assert {:ok, ~s("00ff")} =
               Sandbox.eval(s, ~S|return bytes.hex(bytes.from_base64("AP8="))|)
    end

    test "octal and bits pad every byte to a fixed width", %{sandbox: s} do
      assert {:ok, ~s("000 377")} = Sandbox.eval(s, ~S|return bytes.octal("\x00\xff")|)

      assert {:ok, ~s("00000000 11111111")} =
               Sandbox.eval(s, ~S|return bytes.bits("\x00\xff")|)
    end

    test "empty data encodes to an empty string", %{sandbox: s} do
      for fun <- ~w(hex from_hex base64 from_base64 octal bits hexdump) do
        assert {:ok, ~s("")} = Sandbox.eval(s, "return bytes.#{fun}('')"), "bytes.#{fun}('')"
      end
    end

    test "invalid input raises a readable error", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return bytes.from_base64("!!!not base64!!!")|)
      assert msg =~ "base64"

      assert {:error, hex} = Sandbox.eval(s, ~S|return bytes.from_hex("xyz")|)
      assert hex =~ "hex"
    end

    test "odd-length hex and unpadded base64 are rejected", %{sandbox: s} do
      assert {:error, hex} = Sandbox.eval(s, ~S|return bytes.from_hex("abc")|)
      assert hex =~ "bytes.from_hex: not a valid hex string"

      assert {:error, b64} = Sandbox.eval(s, ~S|return bytes.from_base64("aGVsbG8")|)
      assert b64 =~ "bytes.from_base64: not a valid base64 string"
    end
  end

  describe "argument errors name the expected signature" do
    for {call, usage} <- [
          {"bytes.slice()", "bytes.slice expects (data, offset, len)"},
          {"bytes.slice('hello', 1)", "bytes.slice expects (data, offset, len)"},
          {"bytes.slice(5, 1, 2)", "bytes.slice expects (data, offset, len)"},
          {"bytes.slice('hello', '1', 2)", "bytes.slice expects (data, offset, len)"},
          {"bytes.hex()", "bytes.hex expects (data)"},
          {"bytes.hex(255)", "bytes.hex expects (data)"},
          {"bytes.hex('a', 'b')", "bytes.hex expects (data)"},
          {"bytes.from_hex()", "bytes.from_hex expects (hex)"},
          {"bytes.from_hex(1)", "bytes.from_hex expects (hex)"},
          {"bytes.base64({})", "bytes.base64 expects (data)"},
          {"bytes.from_base64(nil)", "bytes.from_base64 expects (base64)"},
          {"bytes.octal()", "bytes.octal expects (data)"},
          {"bytes.bits(true)", "bytes.bits expects (data)"},
          {"bytes.hexdump()", "bytes.hexdump expects (data) or (data, offset, len)"},
          {"bytes.hexdump('hello', 1)", "bytes.hexdump expects (data) or (data, offset, len)"},
          {"bytes.hexdump('hello', 0, 'all')",
           "bytes.hexdump expects (data) or (data, offset, len)"}
        ] do
      test call, %{sandbox: s} do
        assert {:error, message} = Sandbox.eval(s, "return " <> unquote(call))
        assert message =~ unquote(usage)
      end
    end

    test "a usage error can be caught with pcall", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, "return pcall(bytes.hex)")
      assert [false, message] = Jason.decode!(json)
      assert message =~ "bytes.hex expects (data)"
    end
  end

  describe "slice" do
    test "grabs a 0-based window, clamped to the data", %{sandbox: s} do
      assert {:ok, ~s("ell")} = Sandbox.eval(s, ~S|return bytes.slice("hello", 1, 3)|)
      # len past the end is clamped
      assert {:ok, ~s("lo")} = Sandbox.eval(s, ~S|return bytes.slice("hello", 3, 999)|)
      # offset past the end yields empty
      assert {:ok, ~s("")} = Sandbox.eval(s, ~S|return bytes.slice("hello", 99, 4)|)
      # a zero length yields empty
      assert {:ok, ~s("")} = Sandbox.eval(s, ~S|return bytes.slice("hello", 1, 0)|)
    end

    test "fractional offset and len are truncated", %{sandbox: s} do
      assert {:ok, ~s("el")} = Sandbox.eval(s, ~S|return bytes.slice("hello", 1.9, 2.9)|)
    end

    test "a negative offset or len is refused", %{sandbox: s} do
      for args <- ["-1, 2", "1, -2"] do
        assert {:error, message} = Sandbox.eval(s, ~s|return bytes.slice("hello", #{args})|)
        assert message =~ "bytes.slice: offset and len must be non-negative"
      end
    end

    test "slices bytes, not characters", %{sandbox: s} do
      # "é" is two bytes in UTF-8; slicing one of them leaves non-text.
      assert {:ok, ~s("c3")} = Sandbox.eval(s, ~S|return bytes.hex(bytes.slice("é", 0, 1))|)
    end
  end

  describe "hexdump" do
    test "renders an xxd-style dump with ascii gutter", %{sandbox: s} do
      # "ABC" plus a NUL: hex + printable ascii, non-printable shown as '.'
      assert {:ok, json} = Sandbox.eval(s, ~S|return bytes.hexdump("ABC\0")|)
      dump = Jason.decode!(json)
      assert dump =~ "00000000"
      assert dump =~ "41 42 43 00"
      assert dump =~ "|ABC.|"
    end

    test "a bounded slice keeps the absolute offset in the address column", %{sandbox: s} do
      assert {:ok, json} =
               Sandbox.eval(s, ~S|return bytes.hexdump(string.rep("x", 40), 16, 4)|)

      dump = Jason.decode!(json)
      assert dump =~ "00000010"
      assert dump =~ "78 78 78 78"
    end

    test "a full row is 16 bytes in two groups of 8", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return bytes.hexdump("0123456789abcdef")|)

      assert Jason.decode!(json) ==
               "00000000  30 31 32 33 34 35 36 37  38 39 61 62 63 64 65 66  |0123456789abcdef|"
    end

    test "a short last row is padded so the ascii gutter lines up", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return bytes.hexdump("0123456789abcdefXYZ")|)
      assert [first, last] = json |> Jason.decode!() |> String.split("\n")

      assert last ==
               "00000010  58 59 5a                                          |XYZ|"

      assert :binary.match(first, "|") == :binary.match(last, "|")
    end

    test "bytes outside printable ASCII show as dots", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return bytes.hexdump("\x1f ~\x7f\x80")|)
      assert Jason.decode!(json) =~ "1f 20 7e 7f 80"
      assert Jason.decode!(json) =~ "|. ~..|"
    end

    test "a window past the end of the data is an empty dump", %{sandbox: s} do
      assert {:ok, ~s("")} = Sandbox.eval(s, ~S|return bytes.hexdump("hello", 99, 4)|)
    end

    test "a negative window is refused", %{sandbox: s} do
      assert {:error, message} = Sandbox.eval(s, ~S|return bytes.hexdump("hello", -1, 4)|)
      assert message =~ "offset and len must be non-negative"
    end
  end

  test "the bytes table is available without any capabilities configured", %{sandbox: s} do
    # A bare sandbox (no store/web/git/fs) still exposes bytes.
    assert {:ok, ~s("6869")} = Sandbox.eval(s, ~S|return bytes.hex("hi")|)
  end
end
