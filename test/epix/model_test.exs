defmodule Epix.ModelTest do
  # These read and write process-global environment variables, so they run
  # synchronously and restore everything they touch.
  use ExUnit.Case, async: false

  alias Epix.Model

  @vars ~w(EPIX_MODEL EPIX_BASE_URL EPIX_API_KEY
           EPIX_DETECTOR_MODEL EPIX_DETECTOR_BASE_URL EPIX_DETECTOR_API_KEY)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)
    end)
  end

  describe "model/2" do
    test "resolves a catalog spec without a base URL" do
      model = Model.model("openai:gpt-4o")
      assert model.provider == :openai
      assert model.id == "gpt-4o"
    end

    test "with a base URL, keeps the provider and points it at the gateway" do
      model = Model.model("anthropic:my-model", "http://gateway.local/v1")
      assert model.provider == :anthropic
      assert model.id == "my-model"
      assert model.base_url == "http://gateway.local/v1"
    end

    test "with a base URL, an unknown provider is a clear error" do
      assert_raise ArgumentError, ~r/unknown req_llm provider "opnai"/, fn ->
        Model.model("opnai:gpt-4o", "http://gateway.local/v1")
      end
    end

    test "with a base URL, a bare id is taken as an OpenAI-compatible model" do
      model = Model.model("local-llama", "http://localhost:8080/v1")
      assert model.provider == :openai
      assert model.id == "local-llama"
    end
  end

  describe "default/0" do
    test "raises a directive error when EPIX_MODEL is unset" do
      assert_raise RuntimeError, ~r/Set EPIX_MODEL/, fn -> Model.default() end
    end

    test "resolves EPIX_MODEL, honouring EPIX_BASE_URL" do
      System.put_env("EPIX_MODEL", "openai:gpt-4o")
      assert Model.default().id == "gpt-4o"

      System.put_env("EPIX_BASE_URL", "http://gateway.local/v1")
      assert Model.default().base_url == "http://gateway.local/v1"
    end
  end

  describe "from_env/0" do
    test "builds session options from EPIX_* variables" do
      System.put_env("EPIX_MODEL", "openai:gpt-4o")
      System.put_env("EPIX_API_KEY", "secret")

      assert [model: model, api_key: "secret"] = Model.from_env()
      assert model.id == "gpt-4o"
      assert Model.api_key() == "secret"
    end

    test "leaves the key nil when EPIX_API_KEY is unset" do
      System.put_env("EPIX_MODEL", "openai:gpt-4o")
      assert [model: _, api_key: nil] = Model.from_env()
    end
  end

  describe "detector_from_env/0" do
    test "falls back to the agent's model, endpoint and key" do
      System.put_env("EPIX_MODEL", "anthropic:agent-model")
      System.put_env("EPIX_BASE_URL", "http://gateway.local/v1")
      System.put_env("EPIX_API_KEY", "agent-key")

      assert [model: model, api_key: "agent-key"] = Model.detector_from_env()
      assert model.id == "agent-model"
      assert model.base_url == "http://gateway.local/v1"
    end

    test "prefers the EPIX_DETECTOR_* variables when set" do
      System.put_env("EPIX_MODEL", "anthropic:agent-model")
      System.put_env("EPIX_API_KEY", "agent-key")
      System.put_env("EPIX_DETECTOR_MODEL", "openai:small-model")
      System.put_env("EPIX_DETECTOR_BASE_URL", "http://detector.local/v1")
      System.put_env("EPIX_DETECTOR_API_KEY", "detector-key")

      assert [model: model, api_key: "detector-key"] = Model.detector_from_env()
      assert model.provider == :openai
      assert model.id == "small-model"
      assert model.base_url == "http://detector.local/v1"
    end

    test "raises when neither model variable is set" do
      assert_raise RuntimeError, ~r/EPIX_DETECTOR_MODEL/, fn -> Model.detector_from_env() end
    end
  end
end
