# Handoff: integrate `track_experiment` into trading_options_sim (step 2)

The Stop-AB parity check is what tells us the library is ready for
`trading_system` and `trading_pairs`.

## Context

A new shared library, `track_experiment`, lives at
`../track_experiment` (branch `claude/scaffold-library`, pushed, not
merged). It stores experiments as data in each app's own Postgres:

- objective, hypothesis and kind;
- arms, each linked to a strategy version with an explicit control;
- a pre-registered analysis spec, locked at start;
- immutable readout snapshots, an event log and tags;
- the conclusion and the lasting learning.

It replaces tag-and-notes conventions (`<Name>-AB`, `<tag>-parent`,
`Experiment-Hold`, arm letters parsed from names) and one-off readout
code such as `Sim.StopSizing.stop_ab_report/1`.

Read `../track_experiment/README.md` first, then the moduledocs of
`TrackExperiment`, `TrackExperiment.Outcomes` and
`TrackExperiment.Schemas.AnalysisSpec`. **Do not edit files in
`../track_experiment`.** If the library is missing something or looks
wrong, stop and send the `track-experiment` session a message
describing it.

## Scope for this session

Work on a branch (`claude/track-experiment-integration`) and follow
this repo's CLAUDE.md. The live node runs from this checkout, so
**don't compile the branch in the live checkout: use a worktree.**

The dependency is `path: "../track_experiment"`, and a worktree
elsewhere breaks that relative path. Either create the worktree as a
sibling of this checkout (e.g.
`../trading_options_sim-te/`, where `../track_experiment` still
resolves), or use the absolute path in the worktree only. Remember
`project_reloader_schema_before_migration`: migrate the dev DB before
restarting the node.

### 1. Dependency, config, migration

- In `mix.exs`, add `{:track_experiment, path: "../track_experiment"}`.
  It already depends on `trading_core` at `../trading_core`, which
  matches yours.
- In config, add
  `config :track_experiment, repo: TradingOptionsSim.Repo, outcomes: TradingOptionsSim.ExperimentOutcomes`.
  tzdata is already set up.
- Add a migration that calls
  `TrackExperiment.Migrations.up(version: 1)` / `down(version: 1)`. It
  creates `experiments` and `experiment_*` tables with UUIDv7 ids.

### 2. Outcomes adapter: `TradingOptionsSim.ExperimentOutcomes`

`@behaviour TrackExperiment.Outcomes`.

**`runs(version_ids, spec, opts)`**

Return one map per countable closed `sim_runs` row, using the same
filters as `StopSizing.scored_runs/2`:

- `status == "closed"`;
- `realized_pnl_net`, `risk_at_entry`, `entry_at` and `exit_at` all
  non-null, and `risk_at_entry != 0`;
- `not is_churn` and `is_nil(excluded_reason)`.

Each map is `%{version_id:, entry_at:, exit_at:, value:, exit_reason:}`.

- `opts` has **string keys**. `opts["compare_from"]` and
  `opts["until"]` are Dates (or nil). Use them to bound the query on
  the New York entry date.
- `:value` comes from `spec.metric` and `spec.cost_basis`.
  - Support `metric "r"` with `cost_basis "net"`:
    `realized_pnl_net / risk_at_entry` as a float.
  - Raise a clear error for any combination you don't support yet; do
    not fall back silently.

**`version_states(version_ids)`**

Return `%{id => %{name:, stage:, active?:, retired?:, deleted?:}}`:

- `name`: the Strategy's name.
- `stage`: `lifecycle_stage`.
- `active?`: `not is_nil(activated_at) and is_nil(deactivated_at)`.
- `retired?`: `lifecycle_stage == "retired"`.
- `deleted?`: `not is_nil(deleted_at)`.

Write tests for the adapter against your test DB.

### 3. Stop-AB parity test (the acceptance gate)

Register Stop-AB-2026-11-27 as a real experiment:

- slug `stop-ab-2026-11-27`, kind `paired_ab`.
- Arms A (control, `01a21b03-86cd…`) and B, C, D (treatments, each
  `control: "A"`). Resolve the full ids from the `Stop-AB-2026-11-27`
  tag and the `[Stop-AB X: …]` names. The hypothesis and change
  descriptions come from each arm's notes.
- `compare_from`: the date the arms started trading, taken from the
  notes or the first run.
- `analysis_spec`:

  ```elixir
  %{metric: "r", cost_basis: "net", session_timezone: "America/New_York",
    session_date_from: :entry, session_aggregate: :sum,
    session_alignment: :all_arms, empty_session: :skip,
    level: :p90, distribution: :z, min_sessions: 10, decision_looks: []}
  ```

  `decision_looks: []` keeps the rule exactly as in the arms' notes.

Then compare `TrackExperiment.preview(exp, until: <today NY>)` against
`StopSizing.stop_ab_report(since: compare_from)`. `preview` defaults
`until` to yesterday, so pass today to include the same sessions. For
each arm and pair:

| `stop_ab_report` field | `preview` field |
|---|---|
| `n_common_sessions` | `arms[].sessions` / `pairs[].common_sessions` |
| `mean_session_r` | `arms[].mean_session` |
| `lcb90_session` | `arms[].lcb` |
| `paired_vs_a_mean` | `pairs[].paired.mean` |
| `paired_vs_a_lcb90` | `pairs[].paired.lcb` |
| `ready` (≥ 10 common sessions) | each pair's `decision != :insufficient` |

They must agree to 1e-9. Commit this as an ExUnit test using seeded
`sim_runs` fixtures, and also run it once read-only against dev data.

To run against the live node, use the `--rpc-eval` pattern from
CLAUDE.md. The node name is `trading_option_sim@Scotts-Mac-mini.local`.
Never use remsh. Creating the experiment row in dev is a data write:
ask the user before doing it on the live node. A read-only parity check
can use `preview` on an in-memory struct built from the same attrs.

Report the comparison table to the user and to the `track-experiment`
session.

### 4. Protection

Wherever `Experiment-Hold` (`Sim.experiment_hold_tag/0`) exempts a
version, also exempt `TrackExperiment.protected?(version_id)`, or use
`TrackExperiment.protected_version_ids()` once per batch. The places
are:

- `LifecycleReview` `@protected_tags`;
- `Sim` around line 788 and the query around line 952;
- quarantine job 3;
- M5c promote.

Keep the tag check too during the transition. Add tests showing that
an arm of a running experiment is skipped and that a concluded one is
no longer protected.

### 5. MCP tools (agent-facing)

Follow the existing tool pattern: `Anubis.Server.Component`, scopes,
`CallGuard.run`, rate limiting, and `Frame.subject(frame)` as the actor.

| Tool | Scope | What it does |
|---|---|---|
| `list_experiments` | `strategies:read` | Filters by status, tag, kind, search. |
| `get_experiment` | `strategies:read` | The experiment, its arms, the latest snapshot report and recent events. |
| `preview_experiment` | `strategies:read` | Computes a readout without storing it. |
| `create_experiment` | write scope | Creates a draft with arms (control by label) and tags. |
| `start_experiment` | write scope | Starts a draft. |
| `snapshot_experiment` | write scope | Computes and stores a snapshot. |
| `amend_experiment` / `note_experiment` | write scope | Records an event. |
| `propose_experiment_conclusion` | write scope | Stores a proposal for the user. |

**Do not** expose `conclude`, `abort` or `import_experiment` as MCP
tools. Concluding is the user's call. Those three get wired to the UI
later. The actor is always `Frame.subject(frame)`, never a tool
argument.

Once `stop_ab_report` has parity, keep its tool, but add a note to its
description pointing to `get_experiment("stop-ab-2026-11-27")`.

### 6. Daily snapshot job

Add an Oban cron worker, after the close (follow your existing EOD job
timing). It runs `TrackExperiment.snapshot/2` for every running or
ready experiment, passing `until:` today's New York date so the
just-closed session is included. Log failures, and never crash the
queue on one bad experiment.

### 7. Backfill (medium effort, after parity passes)

Register the experiments that are still **running** as real
experiments with arms:

- 83e0-Followup-2026-11-27 (three groups: gain lock, gap gate, loss
  cooldown; use arm `group`, all against baseline 8582);
- Roll-DTE-AB (pairs, each fork against its own parent);
- Skew-Direction-2026-11-27;
- Sector-Flat-2026-11-18 (7 gated forks against `-control` twins);
- Donchian-Call-Flip-2026-11-21;
- the drift→breadth versions;
- Energy-Upturn-2026-11-23;
- HighVol-Clean-2026-11-24;
- Explicit-RC-AB-2026-11-22.

Sources: `project_ab_experiments.md`, the tags and the arms' notes.

- **Filter or gating experiments** (Sector-Flat, gap gate, loss
  cooldown) should use `empty_session: :zero`.
- **New experiments** should use `decision_looks` (e.g. `[10, 20]`).
- **Running experiments** keep the rule already in their notes.

Show the user the proposed arm mapping for each before writing.
Then use `import_experiment` (status `concluded`) for
Options-Exit-Test-2026-10-27, with text results from memory. The older
groups are out of scope.

### Out of scope

- UI pages. `track_experiment` will ship LiveView pages next; don't
  build any here.
- Editing `../track_experiment`.

## Finish

Run `mix precommit` (or `mix test` plus
`mix compile --warnings-as-errors`), then `/review`, then push the
branch. Do not merge.

Send the `track-experiment` session:

- the parity table;
- any library gaps or awkward APIs you hit;
- the list of experiments you registered.
