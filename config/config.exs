import Config

# The library's own config is only used for its test suite: a host app
# never loads a dependency's config/, it configures `:track_experiment`
# itself (see README).
if config_env() == :test do
  config :track_experiment, ecto_repos: [TrackExperiment.TestRepo]

  config :track_experiment, TrackExperiment.TestRepo,
    username: "postgres",
    password: "postgres",
    hostname: "localhost",
    database: "track_experiment_test#{System.get_env("MIX_TEST_PARTITION")}",
    pool: Ecto.Adapters.SQL.Sandbox,
    pool_size: 5,
    priv: "priv/test_repo"

  config :track_experiment, repo: TrackExperiment.TestRepo

  config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase
  config :tzdata, :autoupdate, :disabled
  config :logger, level: :warning
end
