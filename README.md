# track_experiment

Experiment tracking for the trading apps (`trading_options_sim`,
`trading_system`, `trading_pairs`). It records what was tested, why,
how it was to be judged, what the data said over time, and what was
decided and learned. Each app keeps its own experiments in its own
Postgres database. There is no cross-app store.

## Why

Experiments have been tracked in strategy-version tags (`ab:open30`,
`exit-parent:<id>`, `*-ended-*`), in version notes, in memory files,
in `EXPERIMENT_RESULT.md`, and in one readout module per test
(`AbOpen30`, `StopSizing.stop_ab_report`). This caused repeated
failures:

- controls had to be found from never-traded scaffold copies;
- one experiment's treatment arms were another's controls and got
  retired by mistake;
- arms with 0 trades went unnoticed;
- several outcomes were never recorded.

This library stores the experiment as data and replaces the per-test
readout code with one generic, pre-registered readout.

## Concepts

| Thing | What it is |
|---|---|
| **Experiment** | slug, title, objective, hypothesis, kind (`paired_ab`, `grid`, `randomized_split`, `screen`, `observational`), status, `compare_from`, `analysis_spec`, lineage (`parent_experiment_id`), outcome, conclusion, **learning** |
| **Arm** | one strategy version in a role (`control`, `treatment`, `baseline`). Each treatment names its own control (`control_arm_id`). Treatments that apply the same change to different parents share a `group`. `subject` snapshots the pool, symbols or sets |
| **Candidate** | a symbol, pair, set or pool in a `screen`, with a verdict per window (`screen`, `confirm`, …) |
| **Snapshot** | an immutable readout; the series of snapshots is the history |
| **Event** | append-only log: created, started, ready, amendment, note, health, proposed, concluded, aborted, imported |
| **Tag** | labels on experiments. These are separate from the app's strategy-version tags |

### Lifecycle

```
draft ──start──▶ running ──(floors met)──▶ ready ──conclude──▶ concluded
                    └───────────── abort ────────────▶ aborted
```

From `running` on, the pre-registration is **locked**: objective,
hypothesis, kind, `compare_from`, `analysis_spec` and the arms. To
record something about a running experiment without changing it, use
`amend/3`. To change the design, start a linked experiment
(`parent_experiment_id`).

**Concluding is the user's call.** Wire `conclude/3` to the UI only.
Give MCP tools and agents `propose_conclusion/3`, which stores a
proposal and leaves the status unchanged.

### The analysis spec

The workspace has several definitions of "session", so each experiment
stores its own:

- `session_timezone`: `"America/New_York"` or `"Etc/UTC"`
- `session_date_from`: `:entry` or `:exit`
- `session_aggregate`: `:sum` or `:mean`
- `session_alignment`:
  - `:pair`: each pair is compared on the sessions both arms traded;
  - `:all_arms`: only sessions **every** arm traded, as
    `stop_ab_report` does.

Bound names follow `TradingCore.Stats`. `lcb90` is a one-sided bound,
and under `:z` the multipliers are exactly `TradingCore.Stats.z/1`'s.

The decision is made for each treatment against its control, on the
paired per-session difference:

1. Below `min_sessions` common sessions, or either arm below
   `min_closes` closes → `insufficient`.
2. Paired lower bound > `adopt_lcb_above` and mean ≥
   `adopt_min_effect` → `adopt`. With `:holm`, the Holm-adjusted p
   must also be < alpha.
3. Mean ≤ `drop_mean_at_or_below` → `drop`.
4. Otherwise `extend`, or `no_difference` once `max_sessions` is
   reached.

Optional extra tests: exact sign test (on by default), seeded
bootstrap, and seeded sign-flip permutation (exact for n ≤ 16).
Multiple testing: `:none`, `:bonferroni` or `:holm`. Each pair also
reports `sessions_needed`, the number of sessions the bound would need
to clear if the current mean and sd held.

### Health checks (on every snapshot)

- `no_trades`: an arm with 0 closes while another arm already has
  several sessions.
- `arm_inactive`: the arm's version was retired, deactivated or
  deleted.
- `missing_version`: the adapter doesn't know the arm's version id.
- `duplicate_version`: the same version is in two arms.
- `no_control`: a treatment has no control it can be judged against.
- `not_diverged`: the treatment and its control have been identical on
  every session so far.
- `role_conflict`: the version is an arm in another active experiment,
  in a different role.

### Protection

`TrackExperiment.protected_version_ids/1` returns a `MapSet` of the
versions that are arms of a running or ready experiment.
`protected?/2` checks one version. Retire, promote and lifecycle jobs
should skip these. This replaces tag-prefix conventions such as `ab:`,
`-control:` and `Experiment-Hold`.

## Adding it to an app

1. **Dependency** (a path dependency, like `trading_core`):

   ```elixir
   {:track_experiment, path: "../track_experiment"}
   ```

2. **Config**:

   ```elixir
   config :track_experiment,
     repo: MyApp.Repo,
     outcomes: MyApp.ExperimentOutcomes
   ```

   Sessions are dated with `DateTime.shift_zone/2`, so the app needs
   `config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase`.

3. **Migration**:

   ```elixir
   defmodule MyApp.Repo.Migrations.AddTrackExperiment do
     use Ecto.Migration
     def up, do: TrackExperiment.Migrations.up(version: 1)
     def down, do: TrackExperiment.Migrations.down(version: 1)
   end
   ```

   All tables are prefixed `experiment`. Version ids are plain
   `binary_id` columns with no foreign key.

4. **Adapter**: implement `TrackExperiment.Outcomes`.
   - `runs/3` returns one map per closed, countable run. Required
     keys: `:version_id` and `:value`. Optional: `:entry_at`,
     `:exit_at` or `:session_date`, and `:exit_reason`.
   - The adapter owns churn, exclusions and the cost basis.
   - `version_states/1` (optional) feeds the health checks.

   See the moduledoc for an example.

## API overview

```elixir
TrackExperiment.create_experiment(attrs)          # draft; attrs may include arms: [...] (control: "A" by label) and tags: [...]
TrackExperiment.update_experiment(exp, attrs)     # locked fields rejected after start
TrackExperiment.add_arm(exp, attrs) / remove_arm(exp, arm)   # drafts only
TrackExperiment.start(exp, actor: "claude")
TrackExperiment.snapshot(exp)                     # compute + store; running → ready when floors met
TrackExperiment.preview(exp)                      # compute, don't store
TrackExperiment.amend(exp, "msg") / note(exp, "msg")
TrackExperiment.propose_conclusion(exp, %{outcome:, conclusion:}, actor: "claude")
TrackExperiment.conclude(exp, %{outcome:, conclusion:, learning:}, actor: "user")
TrackExperiment.abort(exp, "reason")
TrackExperiment.import_experiment(attrs)          # past experiments, any status, imported: true

TrackExperiment.list_experiments(status: "running", tag: "stops", kind: "grid", search: "cooldown")
TrackExperiment.get_experiment!(id_or_slug)
TrackExperiment.list_snapshots(exp) / latest_snapshot(exp) / list_events(exp) / children(exp)
TrackExperiment.experiments_for_version(version_id)   # "in experiments …" badge
TrackExperiment.protected_version_ids() / protected?(version_id)
TrackExperiment.learnings() / status_counts()

TrackExperiment.add_candidate(exp, %{label:, symbols:, group:})
TrackExperiment.record_candidate_result(candidate, "screen", %{passed: true, ...}, %{verdict: "passed"})
```

`TrackExperiment.Stats` and `TrackExperiment.Analysis.analyze/3` are
pure and can be called directly.

## Development

```sh
mix deps.get
mix test      # needs a local Postgres (postgres/postgres); creates track_experiment_test
```

## Not built yet

- LiveView pages: an `/experiments` list, an experiment detail page, a
  Learnings page, a Settings card, and a version badge. These will be
  built once the first app is integrated.
- Rule-based follow-up suggestions.
