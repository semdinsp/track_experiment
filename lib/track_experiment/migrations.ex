defmodule TrackExperiment.Migrations do
  @moduledoc """
  Versioned migrations a host app runs from one of its own migration
  files, Oban-style:

      defmodule MyApp.Repo.Migrations.AddTrackExperiment do
        use Ecto.Migration

        def up, do: TrackExperiment.Migrations.up(version: 1)
        def down, do: TrackExperiment.Migrations.down(version: 1)
      end

  A later library release that needs a schema change adds a `V2` here;
  the host then adds a second migration file calling
  `up(version: 2)` / `down(version: 2)`. Each version is applied once,
  in order, by the host's own migration history — this module keeps no
  version table of its own.
  """

  @latest 1

  @doc "The newest migration version this release ships."
  def latest_version, do: @latest

  @doc "Apply migration `:version` (default: the latest)."
  def up(opts \\ []) do
    opts |> Keyword.get(:version, @latest) |> module_for() |> apply(:up, [])
  end

  @doc "Roll back migration `:version` (default: the latest)."
  def down(opts \\ []) do
    opts |> Keyword.get(:version, @latest) |> module_for() |> apply(:down, [])
  end

  defp module_for(1), do: TrackExperiment.Migrations.V1

  defp module_for(v),
    do: raise(ArgumentError, "unknown TrackExperiment migration version #{inspect(v)}")
end
