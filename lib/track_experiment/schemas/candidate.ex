defmodule TrackExperiment.Schemas.Candidate do
  @moduledoc """
  A candidate in a `screen` experiment — a symbol, a pair, a set or a
  pool — with its verdict per window, e.g.

      results: %{
        "screen"  => %{"passed" => true, "lcb95" => 0.12, "n" => 140},
        "confirm" => %{"passed" => false, "lcb95" => -0.03, "n" => 90}
      }

  `verdict` is the overall call (`pending | passed | failed`).
  `group` is for breakdowns such as pass rate by sector.
  `strategy_version_id` records the version a passing candidate became.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias TrackExperiment.Schemas.Experiment

  @primary_key {:id, UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @verdicts ~w(pending passed failed)

  schema "experiment_candidates" do
    belongs_to :experiment, Experiment
    field :label, :string
    field :symbols, {:array, :string}, default: []
    field :group, :string
    field :subject, :map, default: %{}
    field :results, :map, default: %{}
    field :verdict, :string, default: "pending"
    field :strategy_version_id, :binary_id
    field :notes, :string

    timestamps()
  end

  def verdicts, do: @verdicts

  def changeset(candidate \\ %__MODULE__{}, attrs) do
    candidate
    |> cast(attrs, ~w(label symbols group subject results verdict strategy_version_id notes)a)
    |> nil_to_default(:symbols, [])
    |> nil_to_default(:results, %{})
    |> validate_required([:label])
    |> validate_inclusion(:verdict, @verdicts)
    |> validate_change(:results, fn :results, results ->
      if Enum.all?(results, fn {k, v} -> is_binary(k) and is_map(v) end),
        do: [],
        else: [results: "must map each window name to a result map"]
    end)
    |> validate_change(:symbols, fn :symbols, symbols ->
      if is_list(symbols), do: [], else: [symbols: "must be a list"]
    end)
    |> unique_constraint([:experiment_id, :label],
      message: "is already a candidate in this experiment"
    )
  end

  defp nil_to_default(cs, field, default) do
    if get_field(cs, field) == nil, do: put_change(cs, field, default), else: cs
  end
end
