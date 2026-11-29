defmodule TrackExperiment.Schemas.Tag do
  @moduledoc """
  A label on experiments (family, batch, theme). Separate from the host
  app's strategy-version tags: those label versions, these label
  experiments. An arm reaches its version's tags through
  `strategy_version_id`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "experiment_tags" do
    field :name, :string
    field :description, :string

    timestamps()
  end

  def changeset(tag \\ %__MODULE__{}, attrs) do
    tag
    |> cast(attrs, [:name, :description])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, max: 80)
    |> unique_constraint(:name)
  end
end
