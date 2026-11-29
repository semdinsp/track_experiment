defmodule TrackExperiment.MixProject do
  use Mix.Project

  def project do
    [
      app: :track_experiment,
      version: "0.3.0",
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
      {:trading_core, path: "../trading_core"},
      {:postgrex, "~> 0.20", only: :test},
      # The web layer (LiveViews, router macro, embeddable components) is
      # compiled only when the host has LiveView — all three apps do.
      {:phoenix_live_view, "~> 1.1", optional: true},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end

  defp aliases do
    [
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
