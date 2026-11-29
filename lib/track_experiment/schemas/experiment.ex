defmodule TrackExperiment.Schemas.Experiment do
  @moduledoc """
  One experiment: what is being tested, why, how it will be judged, and
  — once ended — what was decided and learned.

  ## Lifecycle

      draft ──start──▶ running ──(floors met)──▶ ready
                          │                        │
                          └──── conclude ──────────┴──▶ concluded
      draft / running / ready ──── abort ────────────▶ aborted

  `draft` is fully editable. From `running` on, the pre-registered
  fields (`@locked_fields`) and the arms are frozen; free-text `notes`,
  `title`, `requested_by` and tags stay editable. Concluding is meant to
  be the user's call — the host app wires its UI to
  `TrackExperiment.conclude/3` and gives MCP/agents only
  `TrackExperiment.propose_conclusion/3`.

  ## Kinds

    * `paired_ab` — treatment arm(s) vs a control, paired by session.
    * `grid` — several parents × the same set of changes; each treatment
      names its own control and shares a `group` with its siblings for
      the pooled readout.
    * `randomized_split` — many (treatment, control) pairs from a seeded
      split; pooled by `group`.
    * `screen` — candidate symbols/pairs/sets judged pass/fail per window
      (`experiment_candidates`), with a luck count.
    * `observational` — no controlled arms; recorded for history.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Candidate, Event, Snapshot, Tag}

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @kinds ~w(paired_ab grid randomized_split screen observational)
  @statuses ~w(draft running ready concluded aborted)
  @outcomes ~w(adopted dropped no_difference inconclusive)
  @active_statuses ~w(running ready)

  @locked_fields ~w(slug objective hypothesis kind compare_from)a

  # Path segments the UI mounts next to `/:slug`.
  @reserved_slugs ~w(learnings)

  schema "experiments" do
    field :slug, :string
    field :title, :string
    field :objective, :string
    field :hypothesis, :string
    field :kind, :string
    field :status, :string, default: "draft"
    field :requested_by, :string
    field :compare_from, :date

    embeds_one :analysis_spec, AnalysisSpec, on_replace: :update

    belongs_to :parent_experiment, __MODULE__

    field :started_at, :utc_datetime_usec
    field :ready_at, :utc_datetime_usec
    field :concluded_at, :utc_datetime_usec

    field :outcome, :string
    field :conclusion, :string
    field :learning, :string
    field :concluded_by, :string

    field :proposed_outcome, :string
    field :proposed_conclusion, :string
    field :proposed_by, :string
    field :proposed_at, :utc_datetime_usec

    field :notes, :string
    field :imported, :boolean, default: false
    field :source_ref, :string

    has_many :arms, Arm, preload_order: [asc: :position, asc: :label]
    has_many :candidates, Candidate, preload_order: [asc: :label]
    has_many :snapshots, Snapshot, preload_order: [desc: :computed_at]
    has_many :events, Event, preload_order: [desc: :inserted_at]
    has_many :children, __MODULE__, foreign_key: :parent_experiment_id

    many_to_many :tags, Tag, join_through: "experiment_taggings", on_replace: :delete

    timestamps()
  end

  @uuid_re ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/

  @doc """
  Whether `s` is a UUID in its 36-character text form. (Not
  `Ecto.UUID.cast/1`, which also accepts any 16-byte binary — i.e. any
  16-character slug.)
  """
  def uuid_string?(s) when is_binary(s), do: Regex.match?(@uuid_re, s)
  def uuid_string?(_), do: false

  def kinds, do: @kinds
  def statuses, do: @statuses
  def outcomes, do: @outcomes
  def active_statuses, do: @active_statuses
  def locked_fields, do: @locked_fields ++ [:analysis_spec]

  @create_fields ~w(slug title objective hypothesis kind requested_by compare_from
                    parent_experiment_id notes)a

  @doc "A new draft."
  def create_changeset(experiment \\ %__MODULE__{}, attrs) do
    experiment
    |> cast(attrs, @create_fields)
    |> put_change(:status, "draft")
    |> cast_embed(:analysis_spec, with: &AnalysisSpec.changeset/2)
    |> ensure_spec()
    |> validate_core()
  end

  @doc """
  Edits. In `draft` everything in `create_changeset` is editable; after
  that, touching a locked field is an error rather than a silent no-op.
  """
  def update_changeset(%__MODULE__{status: "draft"} = experiment, attrs) do
    experiment
    |> cast(attrs, @create_fields)
    |> cast_embed(:analysis_spec, with: &AnalysisSpec.changeset/2)
    |> validate_core()
  end

  def update_changeset(%__MODULE__{} = experiment, attrs) do
    experiment
    |> cast(attrs, @create_fields)
    |> cast_embed(:analysis_spec, with: &AnalysisSpec.changeset/2)
    |> reject_locked_changes()
    |> validate_core()
  end

  @doc """
  An import of a past experiment: any status and outcome may be set
  directly, bypassing the lifecycle.
  """
  def import_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, @create_fields ++ ~w(status started_at ready_at concluded_at outcome conclusion
                                      learning concluded_by source_ref)a)
    |> put_change(:imported, true)
    |> cast_embed(:analysis_spec, with: &AnalysisSpec.changeset/2)
    |> ensure_spec()
    |> validate_core()
    |> validate_inclusion(:status, @statuses)
    |> validate_outcome()
  end

  @doc false
  def status_changeset(experiment, attrs) do
    experiment
    |> cast(attrs, ~w(status started_at ready_at concluded_at compare_from outcome conclusion
                     learning concluded_by proposed_outcome proposed_conclusion proposed_by
                     proposed_at)a)
    |> validate_inclusion(:status, @statuses)
    |> validate_outcome()
    |> validate_inclusion(:proposed_outcome, @outcomes)
  end

  defp validate_core(cs) do
    cs
    |> validate_required([:slug, :title, :kind, :analysis_spec])
    |> validate_format(:slug, ~r/^[A-Za-z0-9][A-Za-z0-9:._\-]*$/,
      message: "letters, digits and : . _ - only"
    )
    |> validate_length(:slug, max: 120)
    |> validate_change(:slug, fn :slug, slug ->
      if uuid_string?(slug),
        do: [slug: "can't look like a UUID (ids and slugs share one lookup)"],
        else: []
    end)
    |> validate_exclusion(:slug, @reserved_slugs, message: "is reserved by the experiment pages")
    |> validate_inclusion(:kind, @kinds)
    |> unique_constraint(:slug)
  end

  defp validate_outcome(cs) do
    cs = validate_inclusion(cs, :outcome, @outcomes)

    if get_field(cs, :status) == "concluded" and is_nil(get_field(cs, :outcome)) do
      add_error(cs, :outcome, "is required to conclude")
    else
      cs
    end
  end

  defp ensure_spec(cs) do
    case get_field(cs, :analysis_spec) do
      nil -> put_embed(cs, :analysis_spec, %AnalysisSpec{})
      _ -> cs
    end
  end

  defp reject_locked_changes(cs) do
    Enum.reduce(locked_fields(), cs, fn field, acc ->
      if Map.has_key?(acc.changes, field) do
        add_error(acc, field, "is locked once the experiment has started")
      else
        acc
      end
    end)
  end
end
