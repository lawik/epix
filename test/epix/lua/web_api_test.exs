defmodule Epix.Lua.WebApiTest do
  @moduledoc "Exercises the Lua-facing `web` API end to end through the Sandbox."
  use ExUnit.Case, async: true

  alias Epix.Lua.{Sandbox, WebApi}

  # Starts a sandbox with `web` enabled, its Kagi calls short-circuited by a Req
  # `:plug` so nothing touches the network.
  defp start_web(plug) do
    {:ok, s} =
      Sandbox.start_link(web: [api_key: "test-key", req_options: [plug: plug, retry: false]])

    s
  end

  # A plug answering every request with `status` and a JSON `body`.
  defp reply(status, body),
    do: fn conn -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body) end

  test "search returns a list of result tables" do
    body = %{
      "data" => %{
        "search" => [
          %{"url" => "https://elixir-lang.org", "title" => "Elixir", "snippet" => "Functional"},
          %{"url" => "https://hexdocs.pm", "title" => "HexDocs"}
        ]
      }
    }

    s = start_web(reply(200, body))

    assert {:ok, "2"} = Sandbox.eval(s, ~s|return #web.search("elixir")|)
    assert {:ok, ~s("Elixir")} = Sandbox.eval(s, ~s|return web.search("elixir")[1].title|)
    assert {:ok, ~s("Functional")} = Sandbox.eval(s, ~s|return web.search("elixir")[1].snippet|)

    assert {:ok, ~s("https://hexdocs.pm")} =
             Sandbox.eval(s, ~s|return web.search("elixir")[2].url|)
  end

  test "search forwards a numeric limit to Kagi" do
    test = self()

    plug = fn conn ->
      send(test, {:body, Jason.decode!(IO.iodata_to_binary(Req.Test.raw_body(conn)))})
      Req.Test.json(conn, %{"data" => %{"search" => []}})
    end

    s = start_web(plug)

    assert {:ok, "0"} = Sandbox.eval(s, ~s|return #web.search("x", 3)|)
    assert_received {:body, body}
    assert body["query"] == "x"
    assert body["limit"] == 3
  end

  test "fetch returns clean markdown" do
    body = %{"data" => [%{"url" => "https://ex.com", "markdown" => "# Title\n\nBody"}]}
    s = start_web(reply(200, body))

    assert {:ok, json} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
    assert Jason.decode!(json) == "# Title\n\nBody"
  end

  test "an API error surfaces as a readable Lua error" do
    body = %{"error" => [%{"code" => "auth.invalid", "message" => "Invalid API key"}]}
    s = start_web(reply(401, body))

    assert {:error, message} = Sandbox.eval(s, ~s|return web.search("x")|)
    assert message =~ "web.search failed"
    assert message =~ "Invalid API key"
  end

  test "bad arguments raise a usage error" do
    s = start_web(reply(200, %{"data" => %{}}))
    assert {:error, message} = Sandbox.eval(s, ~s|return web.fetch()|)
    assert message =~ "web.fetch expects (url)"
  end

  # A plug that reports each request it receives to the test process.
  defp spy(test) do
    fn conn ->
      send(test, {:request, conn.request_path})
      Req.Test.json(conn, %{"data" => %{"search" => []}})
    end
  end

  test "results carry Kagi's time as published and omit absent fields" do
    body = %{
      "data" => %{
        "search" => [
          %{
            "url" => "https://a.example",
            "title" => "A",
            "snippet" => "first",
            "time" => "2026-01-02T03:04:05Z"
          },
          %{"url" => "https://b.example", "title" => "B"}
        ]
      }
    }

    s = start_web(reply(200, body))

    assert {:ok, json} = Sandbox.eval(s, ~s|return web.search("x")|)

    assert Jason.decode!(json) == [
             %{
               "url" => "https://a.example",
               "title" => "A",
               "snippet" => "first",
               "published" => "2026-01-02T03:04:05Z"
             },
             %{"url" => "https://b.example", "title" => "B"}
           ]

    assert {:ok, "true"} = Sandbox.eval(s, ~s|return web.search("x")[2].snippet == nil|)
  end

  test "a fractional limit is truncated before it is sent" do
    test = self()

    plug = fn conn ->
      send(test, {:body, Jason.decode!(IO.iodata_to_binary(Req.Test.raw_body(conn)))})
      Req.Test.json(conn, %{"data" => %{"search" => []}})
    end

    s = start_web(plug)

    assert {:ok, _} = Sandbox.eval(s, ~s|return web.search("x", 3.9)|)
    assert_received {:body, %{"limit" => 3}}
  end

  test "fetch sends the url to Kagi's extract endpoint" do
    test = self()

    plug = fn conn ->
      body = Jason.decode!(IO.iodata_to_binary(Req.Test.raw_body(conn)))
      send(test, {:extract, conn.request_path, body})
      Req.Test.json(conn, %{"data" => [%{"url" => "https://ex.com", "markdown" => "md"}]})
    end

    s = start_web(plug)

    assert {:ok, ~s("md")} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
    assert_received {:extract, path, %{"pages" => [%{"url" => "https://ex.com"}]}}
    assert String.ends_with?(path, "/extract")
  end

  describe "failures raise readable Lua errors" do
    test "fetch reports an API error status" do
      body = %{"error" => [%{"code" => "rate_limited", "message" => "Slow down"}]}
      s = start_web(reply(429, body))

      assert {:error, message} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
      assert message =~ "web.fetch failed: Kagi API error (HTTP 429) Slow down"
    end

    test "fetch reports a page that could not be extracted" do
      body = %{"data" => [%{"url" => "https://ex.com", "error" => "page is paywalled"}]}
      s = start_web(reply(200, body))

      assert {:error, message} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
      assert message =~ "web.fetch failed"
      assert message =~ "page is paywalled"
    end

    test "a transport failure names its reason" do
      s = start_web(&Req.Test.transport_error(&1, :timeout))

      assert {:error, search} = Sandbox.eval(s, ~s|return web.search("x")|)
      assert search =~ "web.search failed: timeout"

      assert {:error, fetch} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
      assert fetch =~ "web.fetch failed: timeout"
    end

    test "a missing API key is reported without making a request" do
      test = self()
      {:ok, s} = Sandbox.start_link(web: [req_options: [plug: spy(test), retry: false]])

      assert {:error, search} = Sandbox.eval(s, ~s|return web.search("x")|)
      assert search =~ "web.search failed: no Kagi API key"

      assert {:error, fetch} = Sandbox.eval(s, ~s|return web.fetch("https://ex.com")|)
      assert fetch =~ "web.fetch failed: no Kagi API key"

      refute_received {:request, _}
    end

    test "a failure can be caught with pcall so a script can fall back" do
      s = start_web(reply(500, %{"error" => [%{"message" => "Upstream down"}]}))

      code = ~S"""
      local ok, err = pcall(web.search, "x")
      if ok then return "unexpected" end
      return "fallback: " .. err
      """

      assert {:ok, json} = Sandbox.eval(s, code)
      assert "fallback: " <> err = Jason.decode!(json)
      assert err =~ "web.search failed: Kagi API error (HTTP 500) Upstream down"
    end
  end

  describe "argument errors name the expected signature" do
    for {call, usage} <- [
          {~s|web.search()|, "web.search expects (query) or (query, limit)"},
          {~s|web.search(42)|, "web.search expects (query) or (query, limit)"},
          {~s|web.search("x", "3")|, "web.search expects (query) or (query, limit)"},
          {~s|web.search("x", 3, "extra")|, "web.search expects (query) or (query, limit)"},
          {~s|web.fetch(nil)|, "web.fetch expects (url)"},
          {~s|web.fetch("https://ex.com", "extra")|, "web.fetch expects (url)"}
        ] do
      test call do
        s = start_web(spy(self()))

        assert {:error, message} = Sandbox.eval(s, "return " <> unquote(call))
        assert message =~ unquote(usage)
        refute_received {:request, _}
      end
    end
  end

  test "install/1 defaults to no options, so calls fail for want of a key" do
    lua = WebApi.install(Lua.new())

    assert_raise Lua.RuntimeException, ~r/web.search failed: no Kagi API key/, fn ->
      Lua.eval!(lua, ~s|return web.search("x")|)
    end
  end

  test "without web enabled, the web table is absent" do
    {:ok, plain} = Sandbox.start_link()
    assert {:error, _} = Sandbox.eval(plain, ~s|return web.search("x")|)
  end
end
