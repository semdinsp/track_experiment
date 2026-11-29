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

    raw = Sessions.group(matched, spec, from: experiment.compare_from, until: until)
    judged_vids = judged_version_ids(arms)

    grouped =
      raw
      |> fill_empty(judged_vids, spec.empty_session)
      |> align(judged_vids, spec.session_alignment)

    arm_stats = Enum.map(arms, &arm_summary(&1, grouped, raw, spec))
    by_arm_id = Map.new(arm_stats, &{&1.id, &1})

    pairs =
      arms
      |> Enum.filter(&(&1.role == "treatment"))
      |> Enum.map(&pair(&1, arms, by_arm_id, spec))
      |> decide_family(spec)

    groups =
      pairs
      |> Enum.filter(& &1.group)
      |> Enum.group_by(& &1.group)
      |> Enum.map(fn {group, members} -> group_summary(group, members, spec) end)
      |> Enum.sort_by(& &1.group)
      |> decide_family(spec)

    candidates = Keyword.get(opts, :candidates, [])
    screen = if experiment.kind == "screen", do: screen_summary(candidates, spec)

    judged = groups ++ Enum.reject(pairs, & &1.group)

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
      pairs: Enum.map(pairs, &Map.drop(&1, [:diffs])),
      groups: Enum.map(groups, &Map.drop(&1, [:diffs])),
      screen: screen,
      unmatched_runs: length(unmatched),
      ready: ready,
      sessions: judged |> Enum.map(& &1.common_sessions) |> Enum.min(fn -> 0 end)
    }
  end

  # ── session sets ───────────────────────────────────────────────────

  defp judged_version_ids(arms) do
    arms
    |> Enum.filter(&(&1.role in @judged_roles and &1.strategy_version_id))
    |> Enum.map(&Sessions.normalize_id(&1.strategy_version_id))
    |> Enum.uniq()
  end

  @empty %{closes: 0, by_session: %{}, closes_by_session: %{}, exit_reasons: %{}}

  # `:zero`: every session any judged arm traded counts as 0.0 for the
  # judged arms that didn't trade it.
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
  defp align(grouped, _judged, :pair), do: grouped

  defp align(grouped, judged, :all_arms) do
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

  defp arm_summary(%Arm{} = arm, grouped, raw, spec) do
    vid = Sessions.normalize_id(arm.strategy_version_id)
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

      %Arm{} ->
        c = Map.fetch!(by_arm_id, control.id)
        common = t.by_session |> Map.keys() |> Enum.filter(&Map.has_key?(c.by_session, &1))

        diffs =
          Map.new(common, fn date ->
            {date, Map.fetch!(t.by_session, date) - Map.fetch!(c.by_session, date)}
          end)

        base
        |> Map.merge(%{
          treatment_closes: closes_on(t, common),
          control_closes: closes_on(c, common)
        })
        |> Map.merge(describe(diffs, spec))
    end
  end

  defp closes_on(arm_stat, dates),
    do: dates |> Enum.map(&Map.get(arm_stat.closes_by_session, &1, 0)) |> Enum.sum()

  defp resolve_control(%Arm{control_arm_id: id}, arms) when not is_nil(id),
    do: Enum.find(arms, &(&1.id == id and &1.role == "control"))

  defp resolve_control(_treatment, arms) do
    case Enum.filter(arms, &(&1.role == "control")) do
      [only] -> only
      _ -> nil
    end
  end

  # Full-data description of a %{Date => difference} series.
  defp describe(diffs, spec) do
    values = ordered(diffs)

    %{
      common_sessions: length(values),
      paired: Stats.paired(values, stat_opts(spec)),
      diffs: diffs
    }
  end

  defp ordered(diffs), do: diffs |> Enum.sort_by(&elem(&1, 0), Date) |> Enum.map(&elem(&1, 1))

  # ── groups ─────────────────────────────────────────────────────────

  defp group_summary(group, members, spec) do
    by_date =
      members
      |> Enum.flat_map(fn m -> Map.to_list(m.diffs) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    pooled = Map.new(by_date, fn {date, ds} -> {date, Enum.sum(ds) / length(ds)} end)
    counts = Enum.map(by_date, fn {_date, ds} -> length(ds) end)

    %{
      group: group,
      pairs: length(members),
      members: Enum.map(members, & &1.treatment),
      members_per_session: %{
        min: Enum.min(counts, fn -> 0 end),
        max: Enum.max(counts, fn -> 0 end)
      },
      treatment_closes: Enum.sum(Enum.map(members, & &1.treatment_closes)),
      control_closes: Enum.sum(Enum.map(members, & &1.control_closes))
    }
    |> Map.merge(describe(pooled, spec))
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
        values = item.diffs |> ordered() |> Enum.take(look_sessions(look, item))
        stats = Stats.paired(values, stat_opts(spec, decision_alpha, level_alpha))

        item
        |> Map.put(:look, look)
        |> Map.put(:decision_stats, stats)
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

  defp look_sessions(nil, item), do: item.common_sessions
  defp look_sessions(%{sessions: nil}, _item), do: 0
  defp look_sessions(%{sessions: l}, _item), do: l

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

      item.treatment_closes < spec.min_closes or item.control_closes < spec.min_closes ->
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
  # the decision bound to clear `adopt_lcb_above` if mean and sd held.
  # nil when no sample size would adopt (mean below the threshold or the
  # minimum effect) or when not computable.
  defp additional_needed(%{paired: nil}, _spec), do: nil

  defp additional_needed(%{paired: p, decision_stats: d, common_sessions: n}, spec) do
    if p.mean && p.mean >= spec.adopt_min_effect do
      case Stats.sessions_needed(p.mean, p.sd, d.q || p.q, spec.adopt_lcb_above) do
        nil -> nil
        needed -> max(0, Enum.max([needed, spec.min_sessions | spec.decision_looks]) - n)
      end
    end
  end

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
