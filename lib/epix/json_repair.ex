defmodule Epix.JsonRepair do
  @moduledoc """
  Decodes tool-call arguments that models emit as almost-JSON.

  Lua carried inside a JSON string is where model-written JSON usually breaks:
  a raw newline or tab in the code, a `\\` from a Lua pattern or escape (`"%d+\\."`,
  `"\\n"` meant literally), an unescaped quote around a Lua string. Small local
  models do this often. `decode/1` tries strict JSON first and, only when that
  fails, one string-aware repair pass modelled on pi's `repairJson()`:

    * raw control characters inside a string are escaped (`\\n`, `\\t`, `\\u0001`);
    * a backslash that does not start a valid escape is doubled, and so is one
      before a `u` without four hex digits;
    * a quote inside a string that cannot close it (one not followed by `,`
      `:` `}` `]` or the end) is escaped;
    * a trailing comma before `}` or `]` is dropped;
    * a Markdown code fence around the whole value is removed.

  Valid JSON never reaches the repair pass, so it is never changed.
  """

  @doc """
  Decodes `text` as JSON, repairing it if strict decoding fails. Returns
  `{:ok, value}`, `{:ok, value, :repaired}` when the repair was needed, or the
  strict decoder's error when even the repaired text does not decode.
  """
  @spec decode(String.t()) :: {:ok, term()} | {:ok, term(), :repaired} | {:error, Exception.t()}
  def decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, value} ->
        {:ok, value}

      {:error, error} ->
        case text |> strip_fence() |> repair() |> Jason.decode() do
          {:ok, value} -> {:ok, value, :repaired}
          {:error, _} -> {:error, error}
        end
    end
  end

  @doc "The repair pass alone: `text` with the fixes above applied."
  @spec repair(String.t()) :: String.t()
  def repair(text) when is_binary(text) do
    text |> outside([]) |> IO.iodata_to_binary()
  end

  # --- outside a string ---

  defp outside(<<>>, acc), do: Enum.reverse(acc)
  defp outside(<<?", rest::binary>>, acc), do: inside(rest, [?" | acc])

  defp outside(<<?,, rest::binary>>, acc) do
    if closes_next?(rest), do: outside(rest, acc), else: outside(rest, [?, | acc])
  end

  defp outside(<<c::utf8, rest::binary>>, acc), do: outside(rest, [<<c::utf8>> | acc])
  defp outside(<<byte, rest::binary>>, acc), do: outside(rest, [byte | acc])

  # --- inside a string ---

  defguardp is_hex(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F

  defp inside(<<>>, acc), do: Enum.reverse(acc)

  defp inside(<<?\\, e, rest::binary>>, acc) when e in [?", ?\\, ?/, ?b, ?f, ?n, ?r, ?t] do
    inside(rest, [<<?\\, e>> | acc])
  end

  defp inside(<<?\\, ?u, a, b, c, d, rest::binary>>, acc)
       when is_hex(a) and is_hex(b) and is_hex(c) and is_hex(d) do
    inside(rest, [<<?\\, ?u, a, b, c, d>> | acc])
  end

  # A backslash that starts no valid escape stands for itself.
  defp inside(<<?\\, rest::binary>>, acc), do: inside(rest, ["\\\\" | acc])

  defp inside(<<?", rest::binary>>, acc) do
    if ends_string?(rest), do: outside(rest, [?" | acc]), else: inside(rest, ["\\\"" | acc])
  end

  defp inside(<<?\n, rest::binary>>, acc), do: inside(rest, ["\\n" | acc])
  defp inside(<<?\r, rest::binary>>, acc), do: inside(rest, ["\\r" | acc])
  defp inside(<<?\t, rest::binary>>, acc), do: inside(rest, ["\\t" | acc])

  defp inside(<<c, rest::binary>>, acc) when c < 0x20 do
    inside(rest, ["\\u00" <> Base.encode16(<<c>>) | acc])
  end

  defp inside(<<c::utf8, rest::binary>>, acc), do: inside(rest, [<<c::utf8>> | acc])
  defp inside(<<byte, rest::binary>>, acc), do: inside(rest, [byte | acc])

  # In JSON a string's closing quote is followed only by one of these (or the end).
  defp ends_string?(rest) do
    case String.trim_leading(rest) do
      "" -> true
      <<c, _::binary>> -> c in ~c(,:}])
    end
  end

  defp closes_next?(rest) do
    case String.trim_leading(rest) do
      <<c, _::binary>> -> c in ~c(}])
      "" -> false
    end
  end

  defp strip_fence(text) do
    case Regex.run(~r/\A\s*```(?:json)?\s*\n(.*)\n\s*```\s*\z/s, text) do
      [_, inner] -> inner
      nil -> text
    end
  end
end
