defmodule TrackExperiment.Schemas.Snapshot do
  @moduledoc """
  An immutable readout of an experiment at `computed_at` — the output of
  `TrackExperiment.Analysis.analyze/3` plus health warnings, stored as a
  JSON map (string keys once loaded). Snapshots are append-only; the
  series of them is the experiment's history.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TrackExperiment.Schemas.Experiment

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]

  schema "experiment_snapshots" do
    belongs_to :experiment, Experiment
    field :computed_at, :utc_datetime_usec
    field :ready, :boolean, default: false
    field :sessions, :integer
    field :report, :map, default: %{}

    timestamps()
  end

  def changeset(snapshot \\ %__MODULE__{}, attrs) do
    snapshot
    |> cast(attrs, ~w(experiment_id computed_at ready sessions report)a)
    |> validate_required([:experiment_id, :computed_at, :report])
  end
end
