defmodule TrackExperiment.Migrations.V1 do
  @moduledoc """
  Initial tables: `experiments` plus `experiment_*` companions. None of
  the workspace apps has an `experiments` table today; a future host that
  does would need this table renamed before installing.

  `experiment_arms.strategy_version_id` and
  `experiment_candidates.strategy_version_id` are plain `binary_id`
  columns with no foreign key: the library doesn't know the host's
  version table name, and a version being soft-deleted or retired must
  never cascade into an experiment's history.
  """

  use Ecto.Migration

  def up do
    create table(:experiments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :slug, :string, null: false
      add :title, :string, null: false
      add :objective, :text
      add :hypothesis, :text
      add :kind, :string, null: false
      add :status, :string, null: false, default: "draft"
      add :requested_by, :string
      add :compare_from, :date
      add :analysis_spec, :map, null: false, default: %{}

      add :parent_experiment_id,
          references(:experiments, type: :binary_id, on_delete: :nilify_all)

      add :started_at, :utc_datetime_usec
      add :ready_at, :utc_datetime_usec
      add :concluded_at, :utc_datetime_usec

      add :outcome, :string
      add :conclusion, :text
      add :learning, :text
      add :concluded_by, :string

      add :proposed_outcome, :string
      add :proposed_conclusion, :text
      add :proposed_by, :string
      add :proposed_at, :utc_datetime_usec

      add :notes, :text
      add :imported, :boolean, null: false, default: false
      add :source_ref, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:experiments, [:slug])
    create index(:experiments, [:status])
    create index(:experiments, [:parent_experiment_id])

    create table(:experiment_arms, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :experiment_id, references(:experiments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :label, :string, null: false
      add :role, :string, null: false
      add :group, :string
      add :control_arm_id, references(:experiment_arms, type: :binary_id, on_delete: :nilify_all)
      add :strategy_version_id, :binary_id
      add :change_description, :text
      add :subject, :map, null: false, default: %{}
      add :position, :integer, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:experiment_arms, [:experiment_id, :label])
    create index(:experiment_arms, [:strategy_version_id])

    create table(:experiment_candidates, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :experiment_id, references(:experiments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :label, :string, null: false
      add :symbols, {:array, :string}, null: false, default: []
      add :group, :string
      add :subject, :map, null: false, default: %{}
      add :results, :map, null: false, default: %{}
      add :verdict, :string, null: false, default: "pending"
      add :strategy_version_id, :binary_id
      add :notes, :text

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:experiment_candidates, [:experiment_id, :label])

    create table(:experiment_snapshots, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :experiment_id, references(:experiments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :computed_at, :utc_datetime_usec, null: false
      add :ready, :boolean, null: false, default: false
      add :sessions, :integer
      add :report, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:experiment_snapshots, [:experiment_id, :computed_at])

    create table(:experiment_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :experiment_id, references(:experiments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :kind, :string, null: false
      add :actor, :string
      add :message, :text
      add :data, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:experiment_events, [:experiment_id, :inserted_at])

    create table(:experiment_tags, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :description, :text

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:experiment_tags, [:name])

    create table(:experiment_taggings, primary_key: false) do
      add :experiment_id, references(:experiments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :tag_id, references(:experiment_tags, type: :binary_id, on_delete: :delete_all),
        null: false
    end

    create unique_index(:experiment_taggings, [:experiment_id, :tag_id])
    create index(:experiment_taggings, [:tag_id])
  end

  def down do
    drop table(:experiment_taggings)
    drop table(:experiment_tags)
    drop table(:experiment_events)
    drop table(:experiment_snapshots)
    drop table(:experiment_candidates)
    drop table(:experiment_arms)
    drop table(:experiments)
  end
end
