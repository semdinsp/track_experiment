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

  ## Empty sessions

  `empty_session` decides what happens on a session where one judged arm
  traded and another didn't:

    * `:skip` (default) — the session is left out of that arm's series
      and of any pair it is in. Matches options sim's `stop_ab_report`.
    * `:zero` — every session in which **any** judged arm traded counts
      as 0.0 for the arms that didn't. Use this for filter / gating /
      entry-timing treatments: the sessions such a treatment skips are
      where its effect is, and `:skip` would throw them away.

  ## Bounds

  Reports carry `lcb` / `ucb`: **one-sided** bounds at the spec's
  `level`, so at `level: :p90` the `lcb` is what `TradingCore.Stats`
  calls `lcb90`. With `distribution: :z` and no adjustment the
  multipliers are exactly `TradingCore.Stats.z/1`'s (1.2816 / 1.645),
  so a readout here reproduces the existing app reports; `:t` uses
  Student's t on n − 1 degrees of freedom.

  ## Decision looks

  Re-checking a fixed one-sided bound on every snapshot inflates false
  adoptions. `decision_looks` pre-registers when the rule is applied,
  e.g. `[10, 20]`:

    * Below the first look the decision is `:insufficient`.
    * At look *i* (common sessions ≥ that look) the rule is applied to
      the **first** `look` sessions only, with alpha split evenly across
      the planned looks (Bonferroni over looks — conservative and
      simple). Data past the current look is shown but never decides.
    * Only the last look can say `:no_difference`; earlier looks say
      `:extend` when neither adopt nor drop applies.

  With `decision_looks: []` the rule is applied to all data at every
  snapshot (the old behaviour) and each report is flagged
  `unplanned_looks: true`.

  ## Decision rule (per treatment arm or group, against its control)

    1. Below `min_sessions` (or the first decision look) common sessions,
       or either side below `min_closes` closes on those sessions →
       `:insufficient`.
    2. Lower bound > `adopt_lcb_above` and mean ≥ `adopt_min_effect` →
       `:adopt`. (Under `multiple_testing: :holm` the Holm-adjusted
       one-sided p must also be < alpha.)
    3. Mean ≤ `drop_mean_at_or_below` → `:drop`.
    4. Otherwise `:extend` — or `:no_difference` ("no difference shown")
       at the last decision look / once `max_sessions` is reached.

  `ready` is true once every judged item (each group, plus each
  treatment not in a group) is past step 1. A `screen` is ready once it
  has candidates and none is pending.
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
    field :empty_session, Ecto.Enum, values: [:skip, :zero], default: :skip
    field :group_pooling, Ecto.Enum, values: [:session_mean, :stacked], default: :session_mean

    field :level, Ecto.Enum, values: [:p90, :p95, :p975], default: :p90
    field :distribution, Ecto.Enum, values: [:z, :t], default: :z
    field :multiple_testing, Ecto.Enum, values: [:none, :bonferroni, :holm], default: :none

    field :min_sessions, :integer, default: 10
    field :min_closes, :integer, default: 0
    field :max_sessions, :integer
    field :decision_looks, {:array, :integer}, default: []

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

  # `max_sessions` is the only field that may be nil. Everything else is
  # required: Erlang term order makes `number < nil` true, so a nil
  # threshold would silently flip decisions rather than fail.
  @nullable ~w(max_sessions)a
  @fields ~w(metric cost_basis session_timezone session_date_from session_aggregate
             session_alignment empty_session group_pooling level distribution multiple_testing
             min_sessions min_closes max_sessions decision_looks adopt_lcb_above
             adopt_min_effect drop_mean_at_or_below sign_test bootstrap permutation seed
             resamples screen_alpha adapter_opts)a

  @max_resamples 50_000

  def changeset(spec, attrs) do
    spec
    |> cast(attrs, @fields)
    |> validate_required(@fields -- @nullable)
    |> validate_number(:min_sessions, greater_than_or_equal_to: 2)
    |> validate_number(:min_closes, greater_than_or_equal_to: 0)
    |> validate_number(:resamples,
      greater_than_or_equal_to: 100,
      less_than_or_equal_to: @max_resamples
    )
    |> validate_number(:screen_alpha, greater_than: 0.0, less_than: 1.0)
    |> validate_max_sessions()
    |> validate_looks()
    |> validate_timezone()
    |> update_change(:adapter_opts, &stringify_keys/1)
  end

  # adapter_opts reaches the adapter with string keys whether the struct
  # is fresh from a changeset or reloaded from JSONB.
  defp stringify_keys(map), do: map |> Jason.encode!() |> Jason.decode!()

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

  defp validate_looks(cs) do
    looks = get_field(cs, :decision_looks) || []
    min = get_field(cs, :min_sessions)
    max = get_field(cs, :max_sessions)

    cond do
      looks == [] ->
        cs

      looks != Enum.sort(Enum.uniq(looks)) ->
        add_error(cs, :decision_looks, "must be strictly increasing")

      is_integer(min) and hd(looks) < min ->
        add_error(cs, :decision_looks, "must all be >= min_sessions")

      is_integer(max) and List.last(looks) > max ->
        add_error(cs, :decision_looks, "must all be <= max_sessions")

      true ->
        cs
    end
  end

  # Checked on every changeset (not only when the field changes) so the
  # default zone is verified too: a host without a time zone database
  # must fail here, not on every later snapshot.
  defp validate_timezone(cs) do
    case get_field(cs, :session_timezone) do
      nil ->
        cs

      tz ->
        case DateTime.shift_zone(~U[2026-01-02 15:00:00Z], tz) do
          {:ok, _} ->
            cs

          {:error, reason} ->
            add_error(cs, :session_timezone, "is not usable (#{inspect(reason)})")
        end
    end
  end

  @doc "One-sided alpha implied by the spec's `level`."
  def alpha(%__MODULE__{level: level}), do: TrackExperiment.Stats.level_alpha(level)
end
