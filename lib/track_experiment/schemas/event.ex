defmodule TrackExperiment.Schemas.Event do
  @moduledoc """
  Append-only log entry on an experiment: created, started, ready,
  amendment, note, health, proposed, concluded, aborted, imported.

  An `amendment` is how a running experiment records something that
  would otherwise be an edit to a locked field ("arm C resolved to a
  different contract from 12-16") — the record changes, the
  pre-registration doesn't.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TrackExperiment.Schemas.Experiment

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]

  @kinds ~w(created started ready amendment note health proposed concluded aborted imported)

  schema "experiment_events" do
    belongs_to :experiment, Experiment
    field :kind, :string
    field :actor, :string
    field :message, :string
    field :data, :map, default: %{}

    timestamps()
  end

  def kinds, do: @kinds

  def changeset(event \\ %__MODULE__{}, attrs) do
    event
    |> cast(attrs, ~w(experiment_id kind actor message data)a)
    |> validate_required([:experiment_id, :kind])
    |> validate_inclusion(:kind, @kinds)
  end
end
