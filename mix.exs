defmodule Epix.MixProject do
  use Mix.Project

  def project do
    [
      app: :epix,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      name: "Epix",
      description: "A coding-agent harness where the model operates by writing sandboxed Lua.",
      source_url: "https://github.com/lawik/epix",
      docs: docs(),
      package: package(),
      aliases: aliases(),
      dialyzer: dialyzer(),
      # Scripts tests run as other processes (a fake MCP server), not test files.
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/")]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  def docs do
    [
      main: "readme",
      extras: ["README.md"]
    ]
  end

  def package do
    [
      name: :epix,
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => "https://github.com/lawik/epix"}
    ]
  end

  def aliases do
    [
      check: [
        "hex.audit",
        "compile --warnings-as-errors --force",
        "format --check-formatted",
        "credo --strict",
        "deps.unlock --check-unused",
        "spellweaver.check",
        "dialyzer"
      ],
      precommit: [
        "hex.audit",
        "compile --warnings-as-errors --force",
        "format",
        "credo --strict",
        "deps.unlock --unused",
        "spellweaver.check",
        "dialyzer",
        "test"
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  def dialyzer do
    [
      plt_add_apps: [:mix],
      ignore_warnings: ".dialyzer_ignore.exs"
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:lua, "~> 1.0"},
      {:cubdb, "~> 2.0"},
      {:solve, "~> 0.3"},
      {:term_ui, github: "lawik/term_ui", branch: "full-repaint"},
      {:nstandard, "~> 0.5", runtime: false},
      {:req_llm, "~> 1.29"},
      {:req, "~> 0.7"},
      {:telemetry, "~> 1.3"},
      # Bench-only for now: ONNX prompt-injection classifier (Ortex) + its
      # tokenizer, exercised by bench/onnx_eval.exs. Promote to a runtime dep
      # only if it earns a place as a detector stage.
      {:ortex, "~> 0.1", only: [:dev, :test]},
      {:tokenizers, "~> 0.5", only: [:dev, :test]},
      {:igniter, "~> 0.9", only: [:dev, :test]},
      # Req.Test's plug stubs, for exercising HTTP clients without the network.
      {:plug, "~> 1.20", only: :test},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:spellweaver, "~> 0.1.8", only: [:dev, :test], runtime: false}
      # {:dep_from_hexpm, "~> 0.3.0"},
      # {:dep_from_git, git: "https://github.com/elixir-lang/my_dep.git", tag: "0.1.0"}
    ]
  end
end
