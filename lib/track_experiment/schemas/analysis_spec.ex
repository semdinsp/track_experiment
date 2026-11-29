defmodule TrackExperiment.Schemas.AnalysisSpec do
  @moduledoc """
  How an experiment is read out. Written while the experiment is a
  draft and **locked once it starts** — changing the metric, the
  session definition or the decision rule after seeing data means a new
  (linked) experiment, not an edit.

  ## What a "session" is

  The workspace has no single definition, so the spec carries it:

    * `session_timezone` — `"America/New_York"` (options sim
      `StopSizing`) or `"Etc/UTC"` (`full_universe_version_metrics`).
    * `session_date_from` — `:entry` or `:exit` date of the run.
    * `session_aggregate` — `:sum` (session R = sum of that session's
      run R) or `:mean` (session mean, the pairs exit test).
    * `session_alignment` — `:pair` (each treatment is compared with
      its control on the sessions both traded) or `:all_arms` (every arm,
      and every pair, uses only the sessions **all** judged arms traded —
      options sim's `stop_ab_report`).

  An adapter may instead hand back a precomputed `:session_date` on each
  run, which wins over the timezone/date rule.

  ## Metric

  `metric` and `cost_basis` are labels the host's
  `TrackExperiment.Outcomes` adapter interprets — e.g. metric `"r"` on
  cost basis `"net"` means the adapter returns
  `realized_pnl_net / risk_at_entry` as each run's `:value`. The library
  never computes a metric itself; it only aggregates `:value`.

  ## Bounds

  Field names follow `TradingCore.Stats`: `lcb90` is the **one-sided**
  90% lower bound. `level` picks `:p90` (z 1.2816) or `:p95` (z 1.645).
  With `distribution: :z` and no multiple-testing adjustment the
  multipliers are exactly `TradingCore.Stats.z/1`'s, so a readout here
  reproduces the existing app reports; `:t` uses Student's t on the
  pair count's degrees of freedom.

  ## Decision rule (per treatment arm, against its control)

    1. Below `min_sessions` common sessions, or either arm below
       `min_closes` closes → `:insufficient`.
    2. Paired lower bound > `adopt_lcb_above` and paired mean ≥
       `adopt_min_effect` → `:adopt`. (Under `multiple_testing: :holm`
       the Holm-adjusted one-sided p must also be < alpha.)
    3. Paired mean ≤ `drop_mean_at_or_below` → `:drop`.
    4. Otherwise `:extend` — or, once `max_sessions` is reached,
       `:no_difference` ("no difference shown").

  `ready` is true once every treatment arm is past step 1.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :metric, :string, default: "r"
    field :cost_basis, :string, default: "net"

    field :session_timezone, :string, default: "America/New_York"
    field :session_date_from, Ecto.Enum, values: [:entry, :exit], default: :entry
    field :session_aggregate, Ecto.Enum, values: [:sum, :mean], default: :sum
    field :session_alignment, Ecto.Enum, values: [:pair, :all_arms], default: :pair

    field :level, Ecto.Enum, values: [:p90, :p95], default: :p90
    field :distribution, Ecto.Enum, values: [:z, :t], default: :z
    field :multiple_testing, Ecto.Enum, values: [:none, :bonferroni, :holm], default: :none

    field :min_sessions, :integer, default: 10
    field :min_closes, :integer, default: 0
    field :max_sessions, :integer

    field :adopt_lcb_above, :float, default: 0.0
    field :adopt_min_effect, :float, default: 0.0
    field :drop_mean_at_or_below, :float, default: 0.0

    field :sign_test, :boolean, default: true
    field :bootstrap, :boolean, default: false
    field :permutation, :boolean, default: false
    field :seed, :integer, default: 1
    field :resamples, :integer, default: 10_000

    # Screens: expected false-pass rate per candidate ("luck count").
    field :screen_alpha, :float, default: 0.05

    # Passed through untouched to the host adapter (e.g. churn rules).
    field :adapter_opts, :map, default: %{}
  end

  @fields ~w(metric cost_basis session_timezone session_date_from session_aggregate session_alignment
             level distribution multiple_testing min_sessions min_closes max_sessions
             adopt_lcb_above adopt_min_effect drop_mean_at_or_below sign_test bootstrap
             permutation seed resamples screen_alpha adapter_opts)a

  def changeset(spec, attrs) do
    spec
    |> cast(attrs, @fields)
    |> validate_required([:metric, :session_timezone, :min_sessions])
    |> validate_number(:min_sessions, greater_than_or_equal_to: 2)
    |> validate_number(:min_closes, greater_than_or_equal_to: 0)
    |> validate_number(:resamples, greater_than_or_equal_to: 100, less_than_or_equal_to: 200_000)
    |> validate_number(:screen_alpha, greater_than: 0.0, less_than: 1.0)
    |> validate_max_sessions()
    |> validate_timezone()
  end

  defp validate_max_sessions(cs) do
    case {get_field(cs, :max_sessions), get_field(cs, :min_sessions)} do
      {nil, _} ->
        cs

      {max, min} when is_integer(min) and max < min ->
        add_error(cs, :max_sessions, "must be >= min_sessions")

      _ ->
        cs
    end
  end

  defp validate_timezone(cs) do
    validate_change(cs, :session_timezone, fn :session_timezone, tz ->
      case DateTime.shift_zone(~U[2026-01-02 15:00:00Z], tz) do
        {:ok, _} -> []
        {:error, reason} -> [session_timezone: "is not usable (#{inspect(reason)})"]
      end
    end)
  end

  @doc "Alpha implied by `level` (one-sided)."
  def alpha(%__MODULE__{level: :p90}), do: 0.10
  def alpha(%__MODULE__{level: :p95}), do: 0.05
end
