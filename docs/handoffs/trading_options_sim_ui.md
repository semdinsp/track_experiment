# Handoff: mount the track_experiment UI pages in trading_options_sim

`track_experiment` now ships its UI (branch `claude/scaffold-library`;
see the README's "UI pages" section). This is a small, host-only change.
**Do not edit `../track_experiment`**; send library issues to the
`track-experiment` session.

The live node builds from `../track_experiment`, so a restart picks up
the new pages. I've already checked that `trading_options_sim` compiles
against this library version, using a scratch `MIX_BUILD_PATH`.

## Changes (branch `claude/experiments-ui`, sibling worktree as before)

1. **Router** (`lib/trading_options_sim_web/router.ex`): in the `scope
   "/", TradingOptionsSimWeb` block that holds the other LiveViews
   (`pipe_through :browser`), add
   `import TrackExperiment.Web.Router` at the top of the module and
   `track_experiment_routes "/experiments"`. It defines
   `/experiments`, `/experiments/learnings` and `/experiments/:id`, and
   it is `alias: false`-safe inside the scope.
   - This app has no login on its LiveViews today, so the pages are as
     open as the rest of its UI. If you add auth later, put this line
     inside that `live_session`.
2. **Config** (`config/config.exs`):

   ```elixir
   config :track_experiment, :web,
     layout: {TradingOptionsSimWeb.Layouts, :app},
     version_path: "/strategy_versions/:id",
     allow_anonymous: true
   ```

   - `allow_anonymous: true` is needed because this app's UI has no
     login. Without it the pages refuse to render without a
     `current_scope`.
   - The actor recorded on conclude and abort is then `"ui"`, or set
     `actor: {Mod, :fun}`.
   - If you add auth later, drop `allow_anonymous` and mount the routes
     inside the authenticated `live_session`.
3. **Tailwind** (`assets/css/app.css`): next to the existing `@source`
   lines, add `@source "../../../track_experiment/lib";`, then rebuild
   the assets.
4. **Settings page** (`settings_live.ex`): add a section with
   `<.live_component module={TrackExperiment.Web.ExperimentsCard} id="experiments-card" />`.
   That is where you open experiments, as you asked. Don't add a navbar
   item unless the user wants one.
5. **Strategy version page** (`StrategyVersionDetailLive`): near the
   header or tags, add
   `<.live_component module={TrackExperiment.Web.VersionExperiments} id="version-experiments" version_id={@version.id} />`.
   Use whatever the version assign is called. It renders nothing when
   the version is in no experiment.
6. **Tests:**
   - a router test that `/experiments` and
     `/experiments/stop-ab-2026-11-27` mount;
   - the Settings page renders the card;
   - the version page renders the badge for an arm.

## Verify visually, then report

Run the branch on a non-live port or in the worktree, or ask the user
before restarting the live node. Then use `/browse` to screenshot:

- `/experiments`;
- `/experiments/stop-ab-2026-11-27` (B, C and D each vs A, 1 common
  session, all insufficient);
- `/experiments/learnings`;
- the Settings card;
- the badge on arm A's version page.

Check that the pages:

- sit inside your navbar layout;
- use the Dark Pool styling (Oswald headings, mono numbers, square
  bordered panels);
- have no unstyled elements, which would mean the `@source` line is
  missing.

Send the screenshots' findings, and any layout or style mismatch, back
to `track-experiment`. Then run `mix precommit` and `/review`, and push.
Don't merge without the user.

## Conclude and abort are UI-only

The experiment page has the Conclude, Abort and Start buttons. Keep
them **out** of MCP: no new tools. Agents keep using
`propose_experiment_conclusion`, which shows up on the page with a "Use
as conclusion" shortcut.
