defmodule Epix.ProviderError do
  @moduledoc """
  Classifies a failed model call, so the runner knows what to do with it.

    * `:overflow` - the request did not fit the context window: compact and retry.
    * `:retryable` - a transient failure (overload, a 5xx, a rate limit, a dropped
      connection or stream, a timeout): wait and send the same request again.
    * `:fatal` - anything else, including quota and billing exhaustion, which no
      wait of seconds fixes: surface it.

  Structured req_llm errors are classified by their fields first (`kind:
  :context_length_exceeded`, HTTP 413, `retryable`, the status). Everything else,
  and the text of those, goes through provider wordings collected by pi
  (`packages/ai/src/utils/overflow.ts` and `retry.ts`), with throttling excluded
  from overflow ("Too many tokens, please wait" is a rate limit).
  """

  alias ReqLLM.Error.API

  @type class :: :overflow | :retryable | :fatal

  @overflow [
    ~r/prompt (?:is )?too long/i,
    ~r/prompt exceeds max length/i,
    ~r/(?<![a-z0-9_])request_too_large(?![a-z0-9_])/i,
    ~r/input is too long for requested model/i,
    ~r/exceeds the context window/i,
    ~r/exceeds (?:the )?(?:model'?s )?maximum context length/i,
    ~r/context window exceeded/i,
    ~r/input token count.*exceeds the maximum/i,
    ~r/maximum prompt length is \d+/i,
    ~r/reduce the length of the messages/i,
    ~r/maximum context length is \d+ tokens/i,
    ~r/exceeds (?:the )?maximum allowed input length/i,
    ~r/is longer than the model'?s context length/i,
    ~r/exceeds the available context size/i,
    ~r/greater than the context length/i,
    ~r/context window exceeds limit/i,
    ~r/exceeded model token limit/i,
    ~r/too large for model with \d+ maximum context length/i,
    ~r/prompt has [\d,]+ tokens?, but the configured context size is/i,
    ~r/model_context_window_exceeded/i,
    ~r/exceeded (?:max )?context length/i,
    ~r/range of input length should be/i,
    ~r/context[_ ]length[_ ]exceeded/i,
    ~r/too many tokens/i,
    ~r/token limit exceeded/i
  ]

  # Wordings that read like an overflow but are throttling.
  @not_overflow [
    ~r/rate.?limit/i,
    ~r/too many requests/i,
    ~r/throttl/i,
    ~r/per minute/i,
    ~r/please wait/i
  ]

  # Exhausted quotas and plans: a rate-limit status, but resets in hours.
  @quota [
    ~r/insufficient_quota/i,
    ~r/quota exceeded/i,
    ~r/out of budget/i,
    ~r/billing/i,
    ~r/usage limit reached/i,
    ~r/"code"\s*:\s*"?1308(?![0-9])/i
  ]

  @retryable [
    ~r/overloaded/i,
    ~r/server_busy|servers are currently busy|high demand|at capacity/i,
    ~r/rate.?limit|too many requests|throttl/i,
    ~r/(?<![a-z0-9])(?:408|429|500|502|503|504|520|524|525|529)(?![a-z0-9])/i,
    ~r/service.?(?:is.?)?(?:temporarily.?)?unavailable/i,
    ~r/temporarily.?unavailable/i,
    ~r/server.?error|internal.?error/i,
    ~r/provider.?returned.?(?:an.?)?error/i,
    ~r/"type"\s*:\s*"api_error"/i,
    ~r/upstream.?(?:request.?failed|stream|connect|error)/i,
    ~r/stream (?:was interrupted|ended|disconnected|closed)|ended without/i,
    ~r/network.?error|connection.?(?:error|refused|lost|reset|closed)|econnreset|econnrefused/i,
    ~r/socket hang up|timed? ?out|timeout|terminated/i,
    ~r/try (?:your request )?again|retry your request|repeat the request later/i,
    ~r/returned an empty response|stopped before completing/i,
    ~r/finish_reason.{0,3}error/i
  ]

  @transport_reasons [:closed, :timeout, :econnrefused, :econnreset, :nxdomain, :ehostunreach]

  @doc "Classifies the reason a model call failed."
  @spec classify(term()) :: class()
  def classify(reason) do
    text = text(reason)

    cond do
      structured_overflow?(reason) -> :overflow
      overflow_text?(text) -> :overflow
      Enum.any?(@quota, &Regex.match?(&1, text)) -> :fatal
      structured_retryable?(reason) -> :retryable
      Enum.any?(@retryable, &Regex.match?(&1, text)) -> :retryable
      true -> :fatal
    end
  end

  @doc """
  The wait, in ms, the provider asked for (`retry-after-ms`, or `retry-after` in
  seconds), or nil. A `retry-after` given as a date is not read.
  """
  @spec retry_after_ms(term()) :: non_neg_integer() | nil
  def retry_after_ms(%{headers: headers}) when is_map(headers) or is_list(headers) do
    case {header(headers, "retry-after-ms"), header(headers, "retry-after")} do
      {ms, _} when is_binary(ms) -> parse_number(ms, 1)
      {nil, seconds} when is_binary(seconds) -> parse_number(seconds, 1000)
      _ -> nil
    end
  end

  def retry_after_ms(_reason), do: nil

  @doc "A one-line description of the failure, for events and logs."
  @spec message(term()) :: String.t()
  def message(reason), do: reason |> text() |> String.split("\n") |> hd() |> String.slice(0, 300)

  # --- classification helpers ---

  defp structured_overflow?(:context_overflow), do: true
  defp structured_overflow?(%{kind: :context_length_exceeded}), do: true
  defp structured_overflow?(%API.Request{status: 413}), do: true
  defp structured_overflow?(%API.Response{status: 413}), do: true
  defp structured_overflow?(_reason), do: false

  defp overflow_text?(text) do
    Enum.any?(@overflow, &Regex.match?(&1, text)) and
      not Enum.any?(@not_overflow, &Regex.match?(&1, text))
  end

  defp structured_retryable?(%API.Request{retryable: true}), do: true
  defp structured_retryable?(%{status: status}) when is_integer(status), do: retry_status?(status)
  defp structured_retryable?(%API.Timeout{}), do: true
  defp structured_retryable?(%API.Stream{}), do: true
  defp structured_retryable?({:finish_reason, :error}), do: true
  defp structured_retryable?(reason) when reason in @transport_reasons, do: true
  defp structured_retryable?(%{reason: reason}) when reason in @transport_reasons, do: true
  defp structured_retryable?({reason, _detail}) when reason in @transport_reasons, do: true
  defp structured_retryable?(_reason), do: false

  defp retry_status?(status), do: status in [408, 409, 425, 429] or status in 500..599

  # The text the patterns are matched against: an exception's message plus the
  # provider's error body, where codes such as insufficient_quota live.
  defp text(reason) when is_binary(reason), do: reason

  defp text(%{__exception__: true} = exception) do
    body = Map.get(exception, :response_body)
    code = Map.get(exception, :provider_code)

    [Exception.message(exception), code && inspect(code), body && inspect(body, limit: 50)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  rescue
    _ -> inspect(exception, limit: 50, printable_limit: 2_000)
  end

  defp text(reason), do: inspect(reason, limit: 50, printable_limit: 2_000)

  defp header(headers, name) when is_map(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: first(value)
    end)
  end

  defp header(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} -> if String.downcase(to_string(key)) == name, do: first(value)
      _other -> nil
    end)
  end

  defp first([value | _]), do: to_string(value)
  defp first(value) when is_binary(value), do: value
  defp first(_value), do: nil

  defp parse_number(text, scale) do
    case Float.parse(String.trim(text)) do
      {value, ""} when value >= 0 -> round(value * scale)
      _ -> nil
    end
  end
end
