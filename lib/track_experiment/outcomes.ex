defmodule TrackExperiment.Outcomes do
  @moduledoc """
  The one module a host app writes: where an arm's results come from.

  The library never queries the host's run tables. It hands the adapter
  the version ids and the experiment's `AnalysisSpec`, and gets back one
  map per **closed, countable** run. The adapter owns every app-specific
  rule — churn, invalid sessions, `excluded_reason`, cost basis — because
  those differ per app and the library must not guess them.

      defmodule MyApp.ExperimentOutcomes do
        @behaviour TrackExperiment.Outcomes

        @impl true
        def runs(version_ids, spec, _opts) do
          from(r in Run,
            where: r.strategy_version_id in ^version_ids and r.status == "closed"
                   and not r.is_churn and is_nil(r.excluded_reason),
            select: %{version_id: r.strategy_version_id, entry_at: r.entry_at,
                      exit_at: r.exit_at, pnl: r.realized_pnl_net, risk: r.risk_at_entry,
                      exit_reason: r.exit_reason}
          )
          |> Repo.all()
          |> Enum.map(&Map.put(&1, :value, value(&1, spec)))
        end
      end

  ## Run map

    * `:version_id` (required) — the arm's `strategy_version_id`.
    * `:value` (required) — the run's metric as a float, chosen by the
      adapter from `spec.metric` / `spec.cost_basis`. `Decimal` is
      accepted and converted. Return `nil` for a countable run the
      metric can't score (e.g. R on a run with no stop) together with an
      `:excluded_reason` — the library leaves it out of the statistics
      but counts it per arm (`excluded`, `excluded_reasons`) and warns
      when more than 10% of an arm's runs are unscored. Don't drop such
      runs silently.
    * `:excluded_reason` — why `:value` is `nil` (string or atom).
    * `:session_date` — a `Date`; if present it is the run's session and
      the spec's timezone/date rule is skipped.
    * `:entry_at` / `:exit_at` — `DateTime` (or UTC `NaiveDateTime`);
      used to date the run when `:session_date` is absent.
    * `:exit_reason` — optional, for the exit-reason mix in the readout.

  `opts` is a map with **string keys**: `spec.adapter_opts`, merged with
  any `:adapter_opts` passed to `TrackExperiment.snapshot/2`, plus
  `"compare_from"` and `"until"` (`Date`s or nil) so the adapter can
  restrict its query to the window. Version ids passed in are lower-case
  hyphenated UUID strings; the library also normalises the
  `:version_id` you return, so raw 16-byte binaries are fine.
  """

  @type run :: %{
          required(:version_id) => binary(),
          required(:value) => number() | Decimal.t(),
          optional(:session_date) => Date.t(),
          optional(:entry_at) => DateTime.t() | NaiveDateTime.t(),
          optional(:exit_at) => DateTime.t() | NaiveDateTime.t(),
          optional(:exit_reason) => String.t() | nil,
          optional(atom()) => term()
        }

  @type version_state :: %{
          optional(:name) => String.t(),
          optional(:stage) => String.t(),
          optional(:active?) => boolean(),
          optional(:retired?) => boolean(),
          optional(:deleted?) => boolean()
        }

  @callback runs(
              version_ids :: [binary()],
              spec :: TrackExperiment.Schemas.AnalysisSpec.t(),
              opts :: map()
            ) ::
              [run()]

  @doc """
  Current state of each version, for health checks (an arm retired or
  deactivated mid-test) and for display. Versions missing from the
  returned map are reported as missing.
  """
  @callback version_states(version_ids :: [binary()]) :: %{binary() => version_state()}

  @doc """
  Whether the adapter can read out `spec` (its `metric` / `cost_basis` /
  `adapter_opts`). Checked by `TrackExperiment.start/2` so a spec the
  adapter can't serve is never locked in — `{:error, reason}` refuses
  the start.
  """
  @callback supports?(spec :: TrackExperiment.Schemas.AnalysisSpec.t()) :: :ok | {:error, term()}

  @optional_callbacks version_states: 1, supports?: 1
end
