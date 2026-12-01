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

**Concluding is the user's call.** The library can't tell an agent from
a person: `:actor` is whatever the caller passes. Host apps must:

- expose `conclude/3`, `abort/3` and `import_experiment/2` only in the
  signed-in user's UI, never as MCP tools;
- give agents `propose_conclusion/3`, which stores a proposal and
  leaves the status unchanged;
- set `:actor` from the authenticated session, never from tool input.

Concluding clears the proposal and records in the event whether you
accepted it or overrode it.

**Stale data can't overwrite newer decisions.** Every status change
re-reads the row under `SELECT … FOR UPDATE`. A stale struct (an open
LiveView, a long snapshot, an agent session) gets
`{:error, {:bad_status, current}}`. Snapshots and previews read the
spec, `compare_from` and arms from the database, never from the
caller's struct. Concluded and aborted experiments refuse new snapshots,
so the readout the decision was made on stays the latest one; use
`preview/2` to look again.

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

Empty sessions (`empty_session`) decide what happens when one arm traded
a session and another didn't:

- `:skip` (the default): the session is left out of the comparison.
  This matches `stop_ab_report`.
- `:zero`: a session either arm of a pair traded counts as 0.0 for the
  arm that didn't. **Use this for filter, gating and entry-timing
  treatments**, because the sessions they skip are where their effect
  is.

The zero-fill is done per pair, from that treatment's and control's own
sessions, so one pair's busy calendar never pads another's. Under
`:all_arms` the judged arms share one calendar.

Reports carry `lcb` / `ucb`: one-sided bounds at the spec's `level`, so
`lcb` at `:p90` is what `TradingCore.Stats` calls `lcb90`. Under `:z`
the multipliers are exactly `TradingCore.Stats.z/1`'s.

`level: :p975` gives the two-sided 95% interval: `lcb` and `ucb` are its
ends. That's the "95% t-interval" in readouts such as the pairs exit
test.

Sessions won, lost and tied treat a difference within
`1e-12 × max(1, max |x|)` of zero as a tie. Identical trades in two arms
produce float noise around 1e-17, which isn't a win.

`group_pooling` sets how a group pools its members:

- `:session_mean` (the default) gives one observation per session.
- `:stacked` makes every (session, member) gap its own observation, as
  the pairs exit test pooled. That bound is optimistic, because gaps in
  the same session are correlated.

Under `:stacked`, a group's `common_sessions` still counts distinct
sessions (that's what floors and decision looks use), while
`paired.n` counts observations. For example, the exit test's tp-p50
has 64 sessions and n = 211.

**Decision looks.** Re-checking a fixed bound on every snapshot inflates
false adoptions. Pre-register when the rule applies, for example
`decision_looks: [10, 20]`:

- Below the first look the decision is `insufficient`.
- At each look the rule is applied to exactly the first L common
  sessions, with alpha split across the planned looks (Bonferroni
  over looks).
- Data past the current look is shown but never decides. That includes
  the `min_closes` floor, which counts only the look's sessions.
- Only the last look can say `no_difference`.

With `decision_looks: []` the rule runs on all data (capped at
`max_sessions`) at every snapshot, and the report is flagged
`unplanned_looks: true`.

Multiple-testing families: the decision family is exactly what
readiness judges, meaning each group plus each treatment not in a
group. Members of a group are decided among themselves for display only
(`informational: true`).

Snapshots and previews end at the **last closed session** in the
spec's timezone, unless `:until` is given: today once the local time is
past `config :track_experiment, session_close: ~T[16:15:00]` (the
default), otherwise yesterday. That keeps today's partial session out
without a day's lag after the close.

`start/2` refuses specs the adapter's optional `supports?/1` rejects,
and arms whose version is missing, retired or deleted. A
`compare_from` on or before the start date is allowed, for backfills,
but the `started` event records `retrospective: true`. `start/2` defaults `compare_from` to the next session
date, so runs from earlier on the start day never count.

The decision is made for each treatment against its control, on the
paired per-session difference:

1. Below `min_sessions` (or the first decision look) common sessions,
   or either side below `min_closes` closes on those sessions →
   `insufficient`.
2. Paired lower bound > `adopt_lcb_above` and mean ≥
   `adopt_min_effect` → `adopt`. With `:holm`, the Holm-adjusted p
   must also be < alpha.
3. Mean ≤ `drop_mean_at_or_below` → `drop`.
4. Otherwise `extend`, or `no_difference` once `max_sessions` is
   reached.

Optional extra tests: exact sign test (on by default), seeded
bootstrap, and seeded sign-flip permutation (exact for n ≤ 16).
Multiple testing: `:none`, `:bonferroni` or `:holm`. The family is fixed
by the design: every pair or group counts, including ones that can't be
tested yet. Each pair also reports `additional_sessions_needed`: how
many more sessions the bound would need to clear if the current mean
and sd held, and nil when no sample size would adopt.

`ready` is true once every judged item is past step 1. A judged item is
each group, plus each treatment that isn't in a group. A `screen` is
ready once it has candidates and none is pending.

### Pooled-arm readouts vs per-pair readouts

The library judges each treatment against **its own** control, session by
session, and pools a group by averaging those pair differences per
session. Some older readouts compared all versions of an arm, pooled,
with all controls, pooled, per session. **The two can disagree, even in
sign.** When parents trade at very different rates, a few heavy-trading
parents dominate the pooled control, and the comparison measures parent
mix as much as the change being tested.

trading_system's exit-test-2026-10-02 is an example: 8 parents × 4 exit
arms. The recorded pooled readout was +4.0 to +7.5 bps per session for
every arm. The per-pair group statistic on the same runs was −5.7
(tp1.0), −5.7 (tp1.25), −4.9 (tp1.5) and −1.2 (trail1.0). The library
has no pooled-arm mode on purpose. When you compare against an old
readout, expect this difference, and treat the per-pair number as the
estimate of the change itself.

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
- `excluded_runs`: more than 10% of an arm's countable runs came back
  unscored. The adapter returns `value: nil` with an `:excluded_reason`,
  for example R on a run with no stop. Every arm reports `excluded` and
  `excluded_reasons` either way, so partial dropout is visible, not
  silent.
- `unmatched_runs`: the adapter returned runs whose version id is no
  arm's. These runs are left out of the readout.
- `role_conflict`: the version is an arm in another active experiment,
  in a different role.

### Protection

`TrackExperiment.protected_version_ids/1` returns a `MapSet` of the
versions that are arms of a running or ready experiment.
`protected?/2` checks one version. Retire, promote and lifecycle jobs
should skip these. These functions are safe to call before the
library's migration has run: a missing table logs a warning and means
"nothing protected" (any other error raises). Inside a host transaction
they use their own savepoint, so a missing table never aborts the
host's transaction. This replaces tag-prefix conventions such as `ab:`,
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
   Creating an experiment fails without it.

   Requirements: **Postgres only** (the library uses `ilike`, array
   columns and `FOR UPDATE`). It has no runtime dependency on
   `trading_core`; it inlines the same z constants. So it works either
   as a path dependency (`path: "../track_experiment"`) or pinned by git
   tag (`git: "https://github.com/semdinsp/track_experiment.git", tag:
   "v0.3.1"`). Before v0.3.1, a git-pinned host needed
   `override: true` on its own `trading_core` dependency. That's no
   longer needed.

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
   - `version_states/1` (optional) feeds the health checks and the
     arm check at start.
   - `supports?/1` (optional) returns `:ok` or `{:error, reason}` for a
     spec's metric and cost basis. Implement it so an unservable spec
     can never be locked in.
   - The library loads the adapter module (`Code.ensure_loaded?`) before
     probing these optional callbacks, so they're checked even on a node
     in interactive mode (`iex -S mix`), where the adapter isn't loaded
     until its first call.
   - `opts` arrive with **string keys**, including `"compare_from"`
     and `"until"`, so the adapter can limit its query to the window.
   - Keys in the locked `spec.adapter_opts` win over a caller's
     `:adapter_opts`, so a snapshot can't loosen a pre-registered
     filter.
   - Version ids are normalised, so upper-case strings and raw 16-byte
     binaries both match.

   Large experiments with `bootstrap` or `permutation` enabled are
   CPU-heavy (`resamples` is capped at 50,000). Run their snapshots
   from a job, not a LiveView request.

   See the moduledoc for an example.

## UI pages

The library ships the pages, so every app shows experiments the same way
and in its own layout.

**Pages:**

- `/experiments`: the list. It has status tabs with counts, search,
  and kind and tag filters, plus each experiment's latest readout.
- `/experiments/:slug`: one experiment. It shows:
  - the locked pre-registration and the analysis spec;
  - a decision table (paired mean, decision bound at the current look,
    sessions won and lost, alpha used, sessions still needed,
    decision);
  - a trend chart per judged item across snapshots;
  - arms linked to their versions, health warnings and screen
    candidates;
  - lineage, the event log and the snapshot history.

  This page is also where **the user** concludes (optionally starting
  from an agent's proposal), aborts, starts a draft, takes a snapshot,
  previews without storing, and adds notes.
- `/experiments/learnings`: every concluded experiment's lasting rule,
  with a filter.

**Embeds:**

- `TrackExperiment.Web.ExperimentsCard`: a card for the Settings page,
  with counts by status, a "ready to decide" nudge and links.
- `TrackExperiment.Web.VersionExperiments`: "in experiments …" badges
  for a strategy version's page.

Mounting takes four small changes in the host:

```elixir
# router.ex — inside the live_session that already does the app's auth
import TrackExperiment.Web.Router
track_experiment_routes "/experiments"

# config.exs
config :track_experiment, :web,
  layout: {MyAppWeb.Layouts, :app},            # gets flash + current_scope
  version_path: "/strategy_versions/:id",      # optional
  actor: {MyAppWeb.ExperimentActor, :name},    # optional: assigns -> who; default current_scope.user.email, else "ui"
  allow_anonymous: false,                      # default; true only for an app whose UI has no login
  layout_assigns: [:hub_connected]             # optional: extra socket assigns your layout reads
```

The pages refuse to render without a signed-in user (`current_scope`)
unless `allow_anonymous: true` is set. So mount them inside the
authenticated `live_session`. The confirm prompts on Start, Conclude and
Abort use `data-confirm`, which needs the host's `phoenix_html` JS
(`import "phoenix_html"`, the Phoenix default).

An agent driving a signed-in browser could still press Conclude.
"Agents never conclude" holds through the MCP tools, not through a
browser session the agent controls.

```css
/* assets/css/app.css: let Tailwind see the library's classes */
@source "../../../track_experiment/lib";
```

```heex
<%!-- settings page --%>
<.live_component module={TrackExperiment.Web.ExperimentsCard} id="experiments-card" />
<%!-- or under the host's own section heading: show_title={false} --%>
<%!-- strategy version page --%>
<.live_component module={TrackExperiment.Web.VersionExperiments} id="version-experiments" version_id={@version.id} class="mb-3" />
```

The embeds never break the host page:

- If experiments can't be read, they show a muted "unavailable" note.
- They re-read their data at most every 30 seconds.
- The version badge takes no space when the version is in no
  experiment; `class` applies only when it has badges.

Snapshots taken at the same moment (two tabs, or a tab and the cron
job) are serialised on the experiment row. The later one returns
`{:error, :snapshot_in_progress}`, so only one readout is stored.

The pages use the workspace's Dark Pool classes: `font-data`, the
daisyUI tokens, and square, bordered surfaces. Snapshots and previews
run with `start_async`, so a slow adapter never blocks the page. The
web layer compiles only when the host has `phoenix_live_view`.

## API overview

```elixir
TrackExperiment.create_experiment(attrs)          # draft; attrs may include arms: [...] (control: "A" by label), tags: [...] and, for a screen, candidates: [...]
TrackExperiment.update_experiment(exp, attrs)     # locked fields rejected after start
TrackExperiment.add_arm(exp, attrs) / remove_arm(exp, arm)   # drafts only
TrackExperiment.start(exp, actor: "claude")
TrackExperiment.snapshot(exp)                     # compute + store; running → ready when floors met
TrackExperiment.preview(exp)                      # compute from the stored experiment, don't store
TrackExperiment.preview_attrs(attrs)              # compute for unsaved attrs (dry run; writes nothing)
TrackExperiment.amend(exp, "msg") / note(exp, "msg")
TrackExperiment.propose_conclusion(exp, %{outcome:, conclusion:}, actor: "claude")
TrackExperiment.conclude(exp, %{outcome:, conclusion:, learning:}, actor: "user")
TrackExperiment.abort(exp, "reason")
TrackExperiment.import_experiment(attrs)          # past experiments, any status, imported: true; screens may pass candidates: [...]

TrackExperiment.list_experiments(status: "running", tag: "stops", kind: "grid", search: "cooldown")
TrackExperiment.get_experiment!(id_or_slug)
TrackExperiment.list_snapshots(exp) / latest_snapshot(exp) / list_events(exp) / children(exp)
TrackExperiment.experiments_for_version(version_id)   # [%{experiment:, arm:}] — for an "in experiments …" badge
TrackExperiment.protected_version_ids() / protected?(version_id)
TrackExperiment.active_experiment_slugs(version_id)   # for "can't retire: arm of …" messages
TrackExperiment.learnings() / learnings_count() / status_counts()
TrackExperiment.latest_snapshot_summaries(ids)    # %{id => %{computed_at, sessions, ready, decision_counts}}

TrackExperiment.add_candidate(exp, %{label:, symbols:, group:})
TrackExperiment.record_candidate_result(candidate, "screen", %{passed: true, ...}, %{verdict: "passed"})

TrackExperiment.snapshot_all(opts)               # daily job: %{ok: [slug], skipped: [{slug, :snapshot_in_progress}], failed: [{slug, reason}]}

TrackExperiment.Json.experiment(exp, latest: summary)   # JSON-safe maps for MCP/API replies
TrackExperiment.Json.snapshot(snap, report: false)
TrackExperiment.Json.event(event) / Json.candidate(c) / Json.safe(any_term)
```

`TrackExperiment.Stats` and `TrackExperiment.Analysis.analyze/3` are
pure and can be called directly.

### Host building blocks

These cover what every host would otherwise write itself:

- **Daily snapshot job.** An Oban worker's whole body can be
  `TrackExperiment.snapshot_all()`. It snapshots every running and
  ready experiment, isolates failures (logged, counted, never fatal),
  and reports concurrent snapshots as `skipped`. Its `until` defaults
  to the last closed session. Use `max_attempts: 1`, because retrying
  the whole job would store a second snapshot for every experiment the
  run already wrote.
- **Agent tool replies.** `TrackExperiment.Json` turns experiments,
  arms, candidates, events, snapshots and preview reports into maps
  Jason can encode: ISO dates, Decimal strings, unloaded associations as
  `nil` or `[]`, and controls named by label. The host's MCP tools then
  only parse their arguments and choose an actor.

## Development

```sh
mix deps.get
mix test      # needs a local Postgres (postgres/postgres); creates track_experiment_test
```

## Not built yet

- Rule-based follow-up suggestions.
