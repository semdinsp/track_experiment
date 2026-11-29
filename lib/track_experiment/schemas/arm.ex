defmodule TrackExperiment.Schemas.Arm do
  @moduledoc """
  One arm of an experiment, normally one strategy version.

    * `role` — `control`, `treatment`, or `baseline` (traded alongside
      but not judged, e.g. an "unforked" arm).
    * `control_arm_id` — the control **this** treatment is judged
      against. Explicit, because `parent_version_id` often points at a
      never-traded scaffold copy rather than the real control. Optional
      when the experiment has exactly one control arm.
    * `group` — treatments that apply the same change to different
      parents (a grid, a randomized split) share a group; the readout
      pools them.
    * `subject` — free map for what the arm is *about* when that isn't
      just the version: `%{"target_pool_id" => ..., "symbols" => [...],
      "set_ids" => [...]}`. Snapshot it at creation — pools and sets
      change later.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TrackExperiment.Schemas.Experiment

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @roles ~w(control treatment baseline)

  schema "experiment_arms" do
    belongs_to :experiment, Experiment
    field :label, :string
    field :role, :string
    field :group, :string
    belongs_to :control_arm, __MODULE__
    field :strategy_version_id, :binary_id
    field :change_description, :string
    field :subject, :map, default: %{}
    field :position, :integer, default: 0

    timestamps()
  end

  def roles, do: @roles

  @fields ~w(label role group control_arm_id strategy_version_id change_description subject position)a

  def changeset(arm \\ %__MODULE__{}, attrs) do
    arm
    |> cast(attrs, @fields)
    |> validate_required([:label, :role])
    |> validate_inclusion(:role, @roles)
    |> validate_length(:label, max: 120)
    |> unique_constraint([:experiment_id, :label], message: "is already used in this experiment")
    |> foreign_key_constraint(:control_arm_id)
  end
end
