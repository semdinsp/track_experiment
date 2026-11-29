defmodule TrackExperiment.Analysis do
  @moduledoc """
  The readout of an experiment, as a pure function of its arms, its
  `AnalysisSpec` and the runs the adapter returned. No database, no
  clock — `TrackExperiment.snapshot/2` does the I/O and stores the
  result.

  ## What is computed

    * **Per arm** — closes, sessions traded, mean session value and its
      one-sided bounds, exit-reason mix.
    * **Per pair** (each treatment vs its control) — over the common
      sessions (see `empty_session` / `session_alignment`): the paired
      per-session difference (treatment − control) on all data
      (`paired`, informational), and the decision statistics
      (`decision_stats`) at the current pre-registered decision look,
      with any multiple-testing adjustment applied. Optionally the exact
      sign test, a seeded bootstrap and a sign-flip permutation, each
      labelled with the alpha it used. Plus the additional sessions
      the bound would need, and the decision.
    * **Per group** — treatments sharing a `group` pooled: for each
      session, the mean of the member pair differences available that
      session, then the same statistics across sessions. The range of
      members per session is reported, because sessions with fewer
      members weigh the same as full ones.
    * **Screen** — candidate verdict counts, the luck count and pass rate
      by candidate group.

  ## Families

  The multiple-testing family is fixed by the design, not by the data:
  every pair (for pair decisions) and every group (for group decisions)
  counts, including ones that can't be tested yet (they enter Holm as
  p = 1.0). `:bonferroni` divides the look's alpha by the family size;
  `:holm` additionally requires the Holm-adjusted p to be below the
  look's alpha to adopt.
  """

  alias TrackExperiment.{Sessions, Stats}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Experiment}

  @judged_roles ["control", "treatment"]

  @doc """
  `opts`: `:until` (`Date`, inclusive end of the window), `:candidates`
  (the experiment's candidates, for screens).
  """
  def analyze(%Experiment{arms: arms} = experiment, runs, opts \\ []) when is_list(arms) do
    spec = experiment.analysis_spec || %AnalysisSpec{}
    until = Keyword.get(opts, :until)

    arm_vids = arms |> Enum.map(&Sessions.normalize_id(&1.strategy_version_id)) |> MapSet.new()

    {matched, unmatched} =
      Enum.split_with(runs, &MapSet.member?(arm_vids, Sessions.normalize_id(&1.version_id)))

    # Countable runs the adapter couldn't score (value nil, e.g. an R metric
    # on a run with no stop) are counted per arm, not silently dropped.
    {scored, unscored} = Enum.split_with(matched, &(not is_nil(&1.value)))
    excluded = excluded_by_version(unscored, spec, experiment.compare_from, until)

    raw = Sessions.group(scored, spec, from: experiment.compare_from, until: until)
    judged_vids = judged_version_ids(arms)

    # Under :pair alignment, empty sessions are filled per pair (from that
    # treatment's and control's own sessions); under :all_arms the judged
    # arms share one calendar by definition.
    grouped =
      case spec.session_alignment do
        :pair -> raw
        :all_arms -> raw |> fill_empty(judged_vids, spec.empty_session) |> align(judged_vids)
      end

    arm_stats = Enum.map(arms, &arm_summary(&1, grouped, raw, excluded, spec))
    by_arm_id = Map.new(arm_stats, &{&1.id, &1})

    raw_pairs =
      arms
      |> Enum.filter(&(&1.role == "treatment"))
      |> Enum.map(&pair(&1, arms, by_arm_id, spec))

    {grouped_pairs, ungrouped_pairs} = Enum.split_with(raw_pairs, & &1.group)

    raw_groups =
      grouped_pairs
      |> Enum.group_by(& &1.group)
      |> Enum.map(fn {group, members} -> group_summary(group, members, spec) end)
      |> Enum.sort_by(& &1.group)

    # One family: exactly the items readiness judges (each group, plus each
    # treatment not in a group). Grouped members are decided among
    # themselves for display only.
    judged = decide_family(raw_groups ++ ungrouped_pairs, spec)
    {groups, ungrouped} = Enum.split_with(judged, &Map.has_key?(&1, :members))

    members =
      grouped_pairs |> decide_family(spec) |> Enum.map(&Map.put(&1, :informational, true))

    order = raw_pairs |> Enum.with_index() |> Map.new(fn {p, i} -> {p.treatment_arm_id, i} end)
    pairs = Enum.sort_by(members ++ ungrouped, &Map.fetch!(order, &1.treatment_arm_id))

    candidates = Keyword.get(opts, :candidates, [])
    screen = if experiment.kind == "screen", do: screen_summary(candidates, spec)

    ready =
      case experiment.kind do
        "screen" -> screen.candidates > 0 and screen.pending == 0
        _ -> judged != [] and Enum.all?(judged, &(&1.decision != :insufficient))
      end

    %{
      window: %{from: experiment.compare_from, until: until},
      spec: spec_summary(spec),
      unplanned_looks: spec.decision_looks == [],
      arms: Enum.map(arm_stats, &Map.drop(&1, [:by_session, :closes_by_session])),
      pairs: Enum.map(pairs, &Map.drop(&1, [:diffs, :closes_by_date])),
      groups: Enum.map(groups, &Map.drop(&1, [:diffs, :closes_by_date])),
      screen: screen,
      unmatched_runs: length(unmatched),
      # Judged items by decision, so list pages needn't load the report.
      decision_counts: judged |> Enum.frequencies_by(& &1.decision),
      ready: ready,
      sessions: judged |> Enum.map(& &1.common_sessions) |> Enum.min(fn -> 0 end)
    }
  end

  # ── excluded runs ──────────────────────────────────────────────────

  # %{version_id => %{reason => count}} for unscored runs in the window.
  # A run that can't be dated is counted too (it was still countable).
  defp excluded_by_version(unscored, spec, from, until) do
    unscored
    |> Enum.filter(fn run ->
      case safe_session_date(run, spec) do
        nil -> true
        date -> in_window?(date, from, until)
      end
    end)
    |> Enum.group_by(
      &Sessions.normalize_id(&1.version_id),
      &to_string(Map.get(&1, :excluded_reason) || "unscored")
    )
    |> Map.new(fn {vid, reasons} -> {vid, Enum.frequencies(reasons)} end)
  end

  defp safe_session_date(run, spec) do
    Sessions.session_date(run, spec)
  rescue
    ArgumentError -> nil
  end

  defp in_window?(date, from, until) do
    (is_nil(from) or Date.compare(date, from) != :lt) and
      (is_nil(until) or Date.compare(date, until) != :gt)
  end

  # ── session sets ───────────────────────────────────────────────────

  defp judged_version_ids(arms) do
    arms
    |> Enum.filter(&(&1.role in @judged_roles and &1.strategy_version_id))
    |> Enum.map(&Sessions.normalize_id(&1.strategy_version_id))
    |> Enum.uniq()
  end

  @empty %{closes: 0, by_session: %{}, closes_by_session: %{}, exit_reasons: %{}}

  # `:all_arms` + `:zero`: every session any judged arm traded counts as
  # 0.0 for the judged arms that didn't trade it.
  defp fill_empty(grouped, _judged, :skip), do: grouped

  defp fill_empty(grouped, judged, :zero) do
    calendar =
      judged
      |> Enum.flat_map(fn vid ->
        grouped |> Map.get(vid, @empty) |> Map.fetch!(:by_session) |> Map.keys()
      end)
      |> Enum.uniq()

    Enum.reduce(judged, grouped, fn vid, acc ->
      data = Map.get(acc, vid, @empty)
      zeros = Map.new(calendar, &{&1, 0.0})
      no_closes = Map.new(calendar, &{&1, 0})

      Map.put(acc, vid, %{
        data
        | by_session: Map.merge(zeros, data.by_session),
          closes_by_session: Map.merge(no_closes, data.closes_by_session)
      })
    end)
  end

  # `:all_arms`: keep only the sessions every judged arm has, so per-arm
  # and paired numbers share one session set (stop_ab_report).
  defp align(grouped, judged) do
    common =
      judged
      |> Enum.map(fn vid ->
        grouped |> Map.get(vid, @empty) |> Map.fetch!(:by_session) |> Map.keys() |> MapSet.new()
      end)
      |> case do
        [] -> MapSet.new()
        [first | rest] -> Enum.reduce(rest, first, &MapSet.intersection/2)
      end
      |> MapSet.to_list()

    Map.new(grouped, fn {vid, data} ->
      if vid in judged do
        {vid,
         %{
           data
           | by_session: Map.take(data.by_session, common),
             closes_by_session: Map.take(data.closes_by_session, common)
         }}
      else
        {vid, data}
      end
    end)
  end

  # ── arms ───────────────────────────────────────────────────────────

  defp arm_summary(%Arm{} = arm, grouped, raw, excluded, spec) do
    vid = Sessions.normalize_id(arm.strategy_version_id)
    arm_excluded = Map.get(excluded, vid, %{})
    data = Map.get(grouped, vid, @empty)
    raw_data = Map.get(raw, vid, @empty)
    values = data.by_session |> Enum.sort_by(&elem(&1, 0), Date) |> Enum.map(&elem(&1, 1))
    s = Stats.summary(values, stat_opts(spec))
    dates = data.by_session |> Map.keys() |> Enum.sort(Date)

    %{
      id: arm.id,
      label: arm.label,
      role: arm.role,
      group: arm.group,
      strategy_version_id: arm.strategy_version_id,
      # Before filling/alignment: what the arm actually did.
      closes: raw_data.closes,
      sessions_traded: map_size(raw_data.by_session),
      # After filling/alignment: what the statistics use.
      sessions: s.n,
      mean_session: s.mean,
      sd_session: s.sd,
      lcb: s.lcb,
      ucb: s.ucb,
      first_session: List.first(dates),
      last_session: List.last(dates),
      exit_reasons: raw_data.exit_reasons,
      excluded: arm_excluded |> Map.values() |> Enum.sum(),
      excluded_reasons: arm_excluded,
      by_session: data.by_session,
      closes_by_session: data.closes_by_session
    }
  end

  # ── pairs ──────────────────────────────────────────────────────────

  defp pair(%Arm{} = treatment, arms, by_arm_id, spec) do
    control = resolve_control(treatment, arms)
    t = Map.fetch!(by_arm_id, treatment.id)

    base = %{
      treatment_arm_id: treatment.id,
      treatment: treatment.label,
      group: treatment.group,
      control_arm_id: control && control.id,
      control: control && control.label
    }

    case control do
      nil ->
        base
        |> Map.merge(%{common_sessions: 0, treatment_closes: 0, control_closes: 0, paired: nil})
        |> Map.merge(%{error: :no_control, decision: :insufficient, diffs: %{}})
        |> Map.put(:closes_by_date, %{})

      %Arm{} ->
        c = Map.fetch!(by_arm_id, control.id)
        dates = pair_dates(t, c, spec.empty_session)

        diffs =
          Map.new(dates, fn date ->
            {date, Map.get(t.by_session, date, 0.0) - Map.get(c.by_session, date, 0.0)}
          end)

        closes_by_date =
          Map.new(dates, fn date ->
            {date, {Map.get(t.closes_by_session, date, 0), Map.get(c.closes_by_session, date, 0)}}
          end)

        base
        |> Map.merge(closes_totals(closes_by_date))
        |> Map.put(:closes_by_date, closes_by_date)
        |> Map.merge(describe(diffs, spec))
    end
  end

  # :skip — sessions both arms traded; :zero — sessions either traded
  # (the missing side counts as 0.0).
  defp pair_dates(t, c, :skip),
    do: t.by_session |> Map.keys() |> Enum.filter(&Map.has_key?(c.by_session, &1))

  defp pair_dates(t, c, :zero),
    do: Enum.uniq(Map.keys(t.by_session) ++ Map.keys(c.by_session))

  defp closes_totals(closes_by_date) do
    {t, c} =
      Enum.reduce(closes_by_date, {0, 0}, fn {_d, {tc, cc}}, {t, c} -> {t + tc, c + cc} end)

    %{treatment_closes: t, control_closes: c}
  end

  defp resolve_control(%Arm{control_arm_id: id}, arms) when not is_nil(id),
    do: Enum.find(arms, &(&1.id == id and &1.role == "control"))

  defp resolve_control(_treatment, arms) do
    case Enum.filter(arms, &(&1.role == "control")) do
      [only] -> only
      _ -> nil
    end
  end

  # Full-data description of a %{Date => difference} series.
  # A series is keyed by session `Date`, or — for a stacked group — by
  # `{Date, member}` (several observations per session). `common_sessions`
  # always counts distinct sessions; the statistics use every observation.
  defp describe(diffs, spec) do
    values = ordered(diffs)

    %{
      common_sessions: diffs |> Map.keys() |> Enum.map(&key_date/1) |> Enum.uniq() |> length(),
      paired: Stats.paired(values, stat_opts(spec)),
      diffs: diffs
    }
  end

  defp ordered(diffs), do: diffs |> sorted_keys() |> Enum.map(&Map.fetch!(diffs, &1))

  defp sorted_keys(diffs) do
    Enum.sort_by(Map.keys(diffs), fn k -> {Date.to_gregorian_days(key_date(k)), key_member(k)} end)
  end

  defp key_date({%Date{} = d, _member}), do: d
  defp key_date(%Date{} = d), do: d

  defp key_member({_d, member}), do: member
  defp key_member(_d), do: ""

  # ── groups ─────────────────────────────────────────────────────────

  defp group_summary(group, members, spec) do
    by_date =
      members
      |> Enum.flat_map(fn m -> Map.to_list(m.diffs) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    counts = Enum.map(by_date, fn {_date, ds} -> length(ds) end)
    {pooled, closes_by_date} = pool(members, by_date, spec.group_pooling)

    %{
      group: group,
      pairs: length(members),
      members: Enum.map(members, & &1.treatment),
      members_per_session: %{
        min: Enum.min(counts, fn -> 0 end),
        max: Enum.max(counts, fn -> 0 end)
      },
      closes_by_date: closes_by_date
    }
    |> Map.merge(closes_totals(closes_by_date))
    |> Map.merge(describe(pooled, spec))
    |> Map.put(:pooling, spec.group_pooling)
  end

  # :session_mean — one observation per session: the mean of the member
  #   gaps that session (sessions with few members weigh as much as full ones).
  # :stacked — every (session, member) gap is its own observation, as the
  #   pairs exit test pooled. Observations within a session are correlated,
  #   so its bound is optimistic; prefer :session_mean unless matching such
  #   a readout.
  defp pool(members, by_date, :session_mean) do
    pooled = Map.new(by_date, fn {date, ds} -> {date, Enum.sum(ds) / length(ds)} end)

    closes =
      members
      |> Enum.flat_map(fn m -> Map.to_list(m.closes_by_date) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {date, cs} ->
        {date, Enum.reduce(cs, {0, 0}, fn {tc, cc}, {t, c} -> {t + tc, c + cc} end)}
      end)

    {pooled, closes}
  end

  defp pool(members, _by_date, :stacked) do
    pooled =
      for m <- members, {date, d} <- m.diffs, into: %{}, do: {{date, m.treatment}, d}

    closes =
      for m <- members, {date, c} <- m.closes_by_date, into: %{}, do: {{date, m.treatment}, c}

    {pooled, closes}
  end

  # ── decisions ──────────────────────────────────────────────────────

  defp decide_family([], _spec), do: []

  defp decide_family(items, spec) do
    k = length(items)
    looks = spec.decision_looks || []
    level_alpha = AnalysisSpec.alpha(spec)
    look_alpha = if looks == [], do: level_alpha, else: level_alpha / length(looks)

    decision_alpha =
      if spec.multiple_testing == :bonferroni and k > 1, do: look_alpha / k, else: look_alpha

    staged =
      Enum.map(items, fn item ->
        look = current_look(item, looks)

        # The decision only ever sees the sessions up to the current look
        # (or up to max_sessions without looks) — later data can't move it.
        sessions =
          item.diffs
          |> Map.keys()
          |> Enum.map(&key_date/1)
          |> Enum.uniq()
          |> Enum.sort(Date)
          |> Enum.take(decision_sessions(look, item, spec))
          |> MapSet.new()

        keys = item.diffs |> sorted_keys() |> Enum.filter(&MapSet.member?(sessions, key_date(&1)))
        values = Enum.map(keys, &Map.fetch!(item.diffs, &1))
        stats = Stats.paired(values, stat_opts(spec, decision_alpha, level_alpha))

        decision_closes =
          item.closes_by_date |> Map.take(keys) |> closes_totals()

        item
        |> Map.put(:look, look)
        |> Map.put(:decision_stats, stats)
        |> Map.put(:decision_closes, decision_closes)
        |> Map.put(:adjusted_alpha, decision_alpha)
        |> Map.merge(extras(values, spec, decision_alpha))
      end)

    holm =
      if spec.multiple_testing == :holm do
        # Untestable members still belong to the family: p = 1.0.
        staged |> Enum.map(&(Map.get(&1, :decision_stats).p_one_sided || 1.0)) |> Stats.holm()
      else
        List.duplicate(nil, k)
      end

    staged
    |> Enum.zip(holm)
    |> Enum.map(fn {item, holm_p} ->
      decision = Map.get(item, :decision) || decide(item, holm_p, look_alpha, spec)

      item
      |> Map.put(:holm_p, holm_p)
      |> Map.put(:decision, decision)
      |> Map.put(:additional_sessions_needed, additional_needed(item, spec))
    end)
  end

  # The latest pre-registered look the item has reached, or nil.
  defp current_look(_item, []), do: nil

  defp current_look(%{common_sessions: n}, looks) do
    looks
    |> Enum.with_index(1)
    |> Enum.filter(fn {l, _} -> n >= l end)
    |> List.last()
    |> case do
      nil -> %{number: 0, sessions: nil, of: length(looks), final: false}
      {l, i} -> %{number: i, sessions: l, of: length(looks), final: i == length(looks)}
    end
  end

  defp decision_sessions(nil, item, %{max_sessions: max}) when is_integer(max),
    do: min(item.common_sessions, max)

  defp decision_sessions(nil, item, _spec), do: item.common_sessions
  defp decision_sessions(%{sessions: nil}, _item, _spec), do: 0
  defp decision_sessions(%{sessions: l}, _item, _spec), do: l

  defp extras(values, spec, alpha) do
    %{}
    |> maybe(spec.sign_test, :sign_test, fn ->
      {won, lost, _} = Stats.sign_counts(values)
      Stats.sign_test(won, lost)
    end)
    |> maybe(spec.bootstrap, :bootstrap, fn ->
      Stats.bootstrap_mean(values, resamples: spec.resamples, seed: spec.seed, alpha: alpha)
    end)
    |> maybe(spec.permutation, :permutation, fn ->
      Stats.sign_flip(values, resamples: spec.resamples, seed: spec.seed)
    end)
  end

  defp maybe(map, true, key, fun), do: Map.put(map, key, fun.())
  defp maybe(map, _, _key, _fun), do: map

  @doc false
  def decide(item, holm_p, look_alpha, %AnalysisSpec{} = spec) do
    p = item.decision_stats
    look = item.look

    cond do
      look && look.number == 0 ->
        :insufficient

      p.n < spec.min_sessions ->
        :insufficient

      item.decision_closes.treatment_closes < spec.min_closes or
          item.decision_closes.control_closes < spec.min_closes ->
        :insufficient

      adopt?(p, holm_p, look_alpha, spec) ->
        :adopt

      p.mean <= spec.drop_mean_at_or_below ->
        :drop

      look && look.final ->
        :no_difference

      (is_nil(look) and spec.max_sessions) && p.n >= spec.max_sessions ->
        :no_difference

      true ->
        :extend
    end
  end

  defp adopt?(p, holm_p, alpha, spec) do
    bound_ok = p.lcb != nil and p.lcb > spec.adopt_lcb_above and p.mean >= spec.adopt_min_effect
    holm_ok = spec.multiple_testing != :holm or (holm_p != nil and holm_p < alpha)
    bound_ok and holm_ok
  end

  # Further common sessions needed — beyond what the item has now — for
  # the decision bound to clear `adopt_lcb_above` if mean and sd held,
  # rounded up to the next planned decision point. nil when no planned
  # decision point can get there: the plan is finished (final look, or
  # max_sessions reached), the need exceeds the plan, the mean is below
  # the threshold or minimum effect, or it isn't computable.
  defp additional_needed(%{paired: nil}, _spec), do: nil

  defp additional_needed(%{paired: p, decision_stats: d, common_sessions: n} = item, spec) do
    with false <- plan_finished?(item, spec),
         true <- is_number(p.mean) and p.mean >= spec.adopt_min_effect,
         needed when is_integer(needed) <-
           Stats.sessions_needed(p.mean, p.sd, d.q || p.q, spec.adopt_lcb_above),
         target when is_integer(target) <- decision_point(max(needed, spec.min_sessions), spec) do
      max(0, target - n)
    else
      _ -> nil
    end
  end

  defp plan_finished?(%{look: %{final: true}}, _spec), do: true

  defp plan_finished?(%{look: nil, common_sessions: n}, %{max_sessions: max})
       when is_integer(max),
       do: n >= max

  defp plan_finished?(_item, _spec), do: false

  # The first planned point at which `sessions` sessions would be judged.
  defp decision_point(sessions, %{decision_looks: [_ | _] = looks}),
    do: Enum.find(looks, &(&1 >= sessions))

  defp decision_point(sessions, %{max_sessions: max}) when is_integer(max) and sessions > max,
    do: nil

  defp decision_point(sessions, _spec), do: sessions

  # ── screens ────────────────────────────────────────────────────────

  defp screen_summary(candidates, spec) do
    counts = Enum.frequencies_by(candidates, & &1.verdict)
    passed = Map.get(counts, "passed", 0)
    decided = passed + Map.get(counts, "failed", 0)

    by_group =
      candidates
      |> Enum.filter(&(&1.verdict in ["passed", "failed"]))
      |> Enum.group_by(&(&1.group || "—"))
      |> Enum.map(fn {g, cs} ->
        %{group: g, passed: Enum.count(cs, &(&1.verdict == "passed")), decided: length(cs)}
      end)
      |> Enum.sort_by(& &1.group)

    %{
      candidates: length(candidates),
      pending: Map.get(counts, "pending", 0),
      luck: Stats.luck(passed, decided, spec.screen_alpha),
      by_group: by_group
    }
  end

  # ── helpers ────────────────────────────────────────────────────────

  defp stat_opts(spec), do: [level: spec.level, distribution: spec.distribution]

  # Pass an explicit alpha only when it differs from the level's own, so
  # unadjusted :z bounds keep TradingCore's exact multipliers.
  defp stat_opts(spec, alpha, level_alpha) when alpha == level_alpha, do: stat_opts(spec)
  defp stat_opts(spec, alpha, _level_alpha), do: stat_opts(spec) ++ [alpha: alpha]

  defp spec_summary(spec) do
    spec
    |> Map.from_struct()
    |> Map.take(~w(metric cost_basis session_timezone session_date_from session_aggregate
                  session_alignment empty_session level distribution multiple_testing
                  min_sessions min_closes max_sessions decision_looks adopt_lcb_above
                  adopt_min_effect drop_mean_at_or_below sign_test bootstrap permutation
                  seed resamples)a)
  end
end
