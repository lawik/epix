defmodule Epix.KagiTest do
  use ExUnit.Case, async: true

  alias Epix.Kagi
  alias Epix.Kagi.Error

  # Builds call options that short-circuit the network: a Req `:plug` records the
  # outgoing request to the test process and answers `status` with a JSON `body`.
  # `retry: false` keeps the stub to a single, deterministic call.
  defp stub(status, body) do
    test = self()

    plug = fn conn ->
      send(test, {:request, conn, IO.iodata_to_binary(Req.Test.raw_body(conn))})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end

    [api_key: "test-key", req_options: [plug: plug, retry: false]]
  end

  defp sent_body do
    assert_received {:request, conn, raw}
    {conn, Jason.decode!(raw)}
  end

  # Like stub/2, but answers with a non-JSON body (e.g. a proxy's error page).
  defp stub_text(status, text) do
    plug = fn conn ->
      conn |> Plug.Conn.put_resp_content_type("text/html") |> Plug.Conn.send_resp(status, text)
    end

    [api_key: "test-key", req_options: [plug: plug, retry: false]]
  end

  describe "search/2" do
    test "posts the query and normalizes results" do
      body = %{
        "meta" => %{"ms" => 12},
        "data" => %{
          "search" => [
            %{
              "url" => "https://elixir-lang.org",
              "title" => "Elixir",
              "snippet" => "A dynamic, functional language",
              "time" => "2024-11-29T03:54:26Z"
            }
          ]
        }
      }

      assert {:ok, [result]} = Kagi.search("elixir", stub(200, body) ++ [limit: 5])

      assert result == %{
               url: "https://elixir-lang.org",
               title: "Elixir",
               snippet: "A dynamic, functional language",
               published: "2024-11-29T03:54:26Z"
             }

      {conn, decoded} = sent_body()
      assert conn.method == "POST"
      assert conn.request_path =~ "/search"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]
      assert decoded == %{"query" => "elixir", "limit" => 5}
    end

    test "defaults the limit to 10" do
      assert {:ok, []} = Kagi.search("anything", stub(200, %{"data" => %{}}))
      {_conn, decoded} = sent_body()
      assert decoded["limit"] == 10
    end

    test "returns an empty list when there are no results" do
      assert {:ok, []} = Kagi.search("nothing here", stub(200, %{"data" => %{}}))
    end

    test "maps a non-success status to an Error with Kagi's details" do
      body = %{"error" => [%{"code" => "auth.invalid", "message" => "Invalid API key"}]}

      assert {:error, %Error{status: 401, details: [detail]}} =
               Kagi.search("x", stub(401, body))

      assert detail["message"] == "Invalid API key"
    end

    test "passes a transport error through untouched" do
      plug = &Req.Test.transport_error(&1, :econnrefused)

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               Kagi.search("x", api_key: "k", req_options: [plug: plug, retry: false])
    end

    test "posts to Kagi's v1 search endpoint by default" do
      assert {:ok, []} = Kagi.search("x", stub(200, %{"data" => %{"search" => []}}))
      {conn, _decoded} = sent_body()
      assert conn.host == "kagi.com"
      assert conn.request_path == "/api/v1/search"
    end

    test "keeps Kagi's ranking and leaves missing fields nil" do
      body = %{
        "data" => %{
          "search" => [
            %{"url" => "https://first.example", "title" => "First"},
            %{"url" => "https://second.example", "snippet" => "only a snippet"}
          ]
        }
      }

      assert {:ok, [first, second]} = Kagi.search("x", stub(200, body))

      assert first == %{
               url: "https://first.example",
               title: "First",
               snippet: nil,
               published: nil
             }

      assert second.url == "https://second.example"
      assert second.title == nil
      assert second.snippet == "only a snippet"
    end

    test "treats a null data field as no results" do
      assert {:ok, []} = Kagi.search("x", stub(200, %{"data" => nil}))
    end

    test "a non-JSON error body yields an Error without details" do
      assert {:error, %Error{status: 502, details: []} = error} =
               Kagi.search("x", stub_text(502, "<html>Bad Gateway</html>"))

      assert Exception.message(error) == "Kagi API error (HTTP 502)"
    end

    test "an error field that is not a list is not mistaken for details" do
      assert {:error, %Error{status: 400, details: []}} =
               Kagi.search("x", stub(400, %{"error" => "bad request"}))
    end
  end

  describe "fetch/2" do
    test "returns clean markdown for the page" do
      body = %{"data" => [%{"url" => "https://ex.com", "markdown" => "# Title\n\nBody"}]}

      assert {:ok, "# Title\n\nBody"} = Kagi.fetch("https://ex.com", stub(200, body))

      {conn, decoded} = sent_body()
      assert conn.method == "POST"
      assert conn.request_path =~ "/extract"
      assert decoded == %{"pages" => [%{"url" => "https://ex.com"}]}
    end

    test "surfaces a per-page extraction error" do
      body = %{"data" => [%{"url" => "https://ex.com", "markdown" => nil, "error" => "blocked"}]}

      assert {:error, %Error{status: nil, details: [detail]}} =
               Kagi.fetch("https://ex.com", stub(200, body))

      assert detail["error"] == "blocked"
    end

    test "surfaces top-level extract errors" do
      body = %{
        "data" => [],
        "errors" => [%{"code" => "extract.timeout", "message" => "timed out"}]
      }

      assert {:error, %Error{details: [%{"code" => "extract.timeout"}]}} =
               Kagi.fetch("https://ex.com", stub(200, body))
    end

    test "a response with neither markdown nor errors is still an error" do
      assert {:error, %Error{status: nil, details: []}} =
               Kagi.fetch("https://ex.com", stub(200, %{"data" => nil}))
    end

    test "maps a non-success status to an Error with Kagi's details" do
      body = %{"error" => [%{"code" => "credits.exhausted", "message" => "Out of credits"}]}

      assert {:error, %Error{status: 402, details: [%{"message" => "Out of credits"}]} = error} =
               Kagi.fetch("https://ex.com", stub(402, body))

      assert Exception.message(error) == "Kagi API error (HTTP 402) Out of credits"
    end

    test "passes a transport error through untouched" do
      plug = &Req.Test.transport_error(&1, :timeout)

      assert {:error, %Req.TransportError{reason: :timeout}} =
               Kagi.fetch("https://ex.com", api_key: "k", req_options: [plug: plug, retry: false])
    end
  end

  describe "configuration" do
    test "raises a clear error when no :api_key is given" do
      assert_raise ArgumentError, ~r/api key/i, fn -> Kagi.search("x") end
      assert_raise ArgumentError, ~r/api key/i, fn -> Kagi.fetch("https://ex.com") end
    end

    test "an explicit nil :api_key is refused before any request is made" do
      opts = stub(200, %{"data" => %{}}) |> Keyword.put(:api_key, nil)

      assert_raise ArgumentError, ~r/api key/i, fn -> Kagi.search("x", opts) end
      refute_received {:request, _conn, _raw}
    end

    test ":base_url redirects both endpoints" do
      base = [base_url: "https://kagi.test/v9"]

      assert {:ok, "ok"} =
               Kagi.fetch(
                 "https://ex.com",
                 stub(200, %{"data" => [%{"markdown" => "ok"}]}) ++ base
               )

      {conn, _decoded} = sent_body()
      assert conn.host == "kagi.test"
      assert conn.request_path == "/v9/extract"

      assert {:ok, []} = Kagi.search("x", stub(200, %{"data" => %{}}) ++ base)
      {conn, _decoded} = sent_body()
      assert conn.host == "kagi.test"
      assert conn.request_path == "/v9/search"
    end

    test ":req_options are merged into the request" do
      [api_key: key, req_options: req_options] = stub(200, %{"data" => %{}})
      req_options = Keyword.put(req_options, :headers, [{"x-trace-id", "abc123"}])

      assert {:ok, []} = Kagi.search("x", api_key: key, req_options: req_options)
      {conn, _decoded} = sent_body()
      assert Plug.Conn.get_req_header(conn, "x-trace-id") == ["abc123"]
    end

    test "from_env/0 sources the key from KAGI_API_KEY" do
      prev = System.get_env("KAGI_API_KEY")
      System.put_env("KAGI_API_KEY", "env-key")

      on_exit(fn ->
        if prev, do: System.put_env("KAGI_API_KEY", prev), else: System.delete_env("KAGI_API_KEY")
      end)

      assert Kagi.from_env() == [api_key: "env-key"]
    end
  end

  describe "Error.message/1" do
    test "summarizes the status and details" do
      message = Exception.message(%Error{status: 429, details: [%{"message" => "Rate limited"}]})
      assert message =~ "HTTP 429"
      assert message =~ "Rate limited"
    end

    test "renders without a status for per-page failures" do
      message = Exception.message(%Error{details: [%{"error" => "blocked"}]})
      assert message == "Kagi API error blocked"
    end

    test "joins several details, preferring message over error over code" do
      details = [
        %{"message" => "first", "error" => "ignored", "code" => "ignored"},
        %{"error" => "second", "code" => "ignored"},
        %{"code" => "third"},
        %{"url" => "https://ex.com"}
      ]

      assert Exception.message(%Error{status: 500, details: details}) ==
               "Kagi API error (HTTP 500) first; second; third"
    end

    test "with neither status nor details it is just the prefix" do
      assert Exception.message(%Error{}) == "Kagi API error"
    end

    test "can be raised with fields like any exception" do
      assert_raise Error, "Kagi API error (HTTP 503)", fn -> raise Error, status: 503 end
    end
  end

  # Live tests hit the real Kagi API and cost credits, so they run only when a
  # real key is configured. test_helper.exs excludes the :kagi_live tag whenever
  # KAGI_API_KEY is unset.
  describe "live API" do
    @describetag :kagi_live

    test "search returns real results" do
      opts = Kagi.from_env() ++ [limit: 3]
      assert {:ok, [_ | _] = results} = Kagi.search("elixir programming language", opts)
      assert Enum.all?(results, &is_binary(&1.url))
    end

    test "fetch returns markdown for a real page" do
      assert {:ok, markdown} = Kagi.fetch("https://elixir-lang.org", Kagi.from_env())
      assert is_binary(markdown) and markdown != ""
    end
  end
end
