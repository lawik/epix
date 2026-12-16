defmodule Epix.ProviderErrorTest do
  @moduledoc """
  The classification behind the runner's recovery: real provider wordings and
  req_llm error structs, sorted into overflow (compact), retryable (wait) and
  fatal (surface).
  """
  use ExUnit.Case, async: true

  alias Epix.ProviderError
  alias ReqLLM.Error.API

  @overflow [
    "This model's maximum context length is 128000 tokens. However, your messages " <>
      "resulted in 130512 tokens.",
    "prompt is too long: 210000 tokens > 200000 maximum",
    "The input token count (1048577) exceeds the maximum number of tokens allowed (1048576).",
    "context_length_exceeded",
    "the request exceeds the available context size, try increasing it",
    "Trying to keep the first 9000 tokens when context the overflows. However, the model " <>
      "is loaded with context length of 8192, which is greater than the context length",
    "Prompt has 9,120 tokens, but the configured context size is 8,192 tokens",
    "prompt too long; exceeded max context length by 812 tokens",
    "Range of input length should be [1, 30720]",
    :context_overflow,
    API.Request.exception(status: 413, reason: "HTTP 413"),
    API.Request.exception(status: 400, reason: "bad", kind: :context_length_exceeded)
  ]

  @retryable [
    API.Request.exception(status: 503, reason: "HTTP 503"),
    API.Request.exception(status: 400, reason: "odd", retryable: true),
    API.Timeout.exception(kind: :receive, timeout: 60_000),
    API.Stream.exception(reason: "stream ended before message_stop"),
    "Overloaded",
    "429 Too Many Requests",
    "ThrottlingException: Too many tokens, please wait before trying again.",
    "This request would exceed the rate limit for your organization of 30,000 input " <>
      "tokens per minute.",
    "The service is temporarily unavailable",
    :timeout,
    {:closed, :econnreset},
    %{reason: :econnrefused},
    %{status: 502, body: "bad gateway"},
    {:finish_reason, :error}
  ]

  @fatal [
    API.Request.exception(status: 401, reason: "invalid x-api-key"),
    API.Request.exception(
      status: 429,
      reason: "quota",
      response_body: %{"error" => %{"type" => "insufficient_quota"}}
    ),
    "You exceeded your current quota, please check your plan and billing details.",
    "invalid context id",
    "malformed prompt template",
    "Maximum retries reached",
    {:model_crashed, :badarg},
    # An id or byte count containing a status code is not one.
    "request req_4290001 rejected: unknown model"
  ]

  test "overflows" do
    for reason <- @overflow,
        do: assert(ProviderError.classify(reason) == :overflow, inspect(reason))
  end

  test "transient failures, throttling included" do
    for reason <- @retryable,
        do: assert(ProviderError.classify(reason) == :retryable, inspect(reason))
  end

  test "everything else, quota exhaustion included" do
    for reason <- @fatal, do: assert(ProviderError.classify(reason) == :fatal, inspect(reason))
  end

  describe "retry_after_ms/1" do
    test "reads retry-after-ms, then retry-after in seconds, from a map or a list" do
      assert ProviderError.retry_after_ms(%{headers: %{"retry-after-ms" => ["1500"]}}) == 1500
      assert ProviderError.retry_after_ms(%{headers: %{"retry-after" => "2"}}) == 2000
      assert ProviderError.retry_after_ms(%{headers: [{"Retry-After", "0.5"}]}) == 500
    end

    test "is nil for a date, garbage, or no headers" do
      date = "Wed, 21 Oct 2026 07:28:00 GMT"
      assert ProviderError.retry_after_ms(%{headers: %{"retry-after" => [date]}}) == nil
      assert ProviderError.retry_after_ms(%{headers: %{"retry-after" => ["-1"]}}) == nil
      assert ProviderError.retry_after_ms(%{headers: %{}}) == nil
      assert ProviderError.retry_after_ms(:timeout) == nil
    end
  end

  test "message/1 is one line" do
    assert ProviderError.message("first\nsecond") == "first"
    assert ProviderError.message(:timeout) == ":timeout"
    assert ProviderError.message(API.Request.exception(status: 503, reason: "HTTP 503")) =~ "503"
  end
end
