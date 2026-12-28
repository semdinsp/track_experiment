defmodule TrackExperiment.MixProject do
  use Mix.Project

  def project do
    [
      app: :track_experiment,
      version: "0.3.6",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.13"},
      {:uuidv7, "~> 1.0"},
      {:jason, "~> 1.4"},
      # Test-only: asserts Stats keeps TradingCore.Stats.z/1's constants.
      # Not a runtime dep, so hosts can fetch this library by git tag.
      {:trading_core,
       git: "https://github.com/semdinsp/trading_core.git", tag: "v0.4.33", only: :test},
      {:tzdata, "~> 1.1", only: :test},
      {:postgrex, "~> 0.20", only: :test},
      # The web layer (LiveViews, router macro, embeddable components) is
      # compiled only when the host has LiveView — all three apps do.
      {:phoenix_live_view, "~> 1.2.17 or ~> 1.3", optional: true},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end

  defp aliases do
    [
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
