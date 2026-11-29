defmodule TrackExperiment.Analysis do
  @moduledoc """
  The readout of an experiment, as a pure function of its arms, its
  `AnalysisSpec` and the runs the adapter returned. No database, no
  clock — `TrackExperiment.snapshot/2` does the I/O and stores the
  result.

  ## What is computed

    * **Per arm** — closes, sessions traded, mean session value and its
      one-sided bounds, exit-reason mix.
    * **Per pair** (each treatment vs its control) — over the sessions
      **both** arms traded: the paired per-session difference
      (treatment − control) with bounds, sessions won/lost/tied, a
      one-sided p, and optionally the exact sign test, a seeded
      bootstrap and a sign-flip permutation; sessions still needed for
      the bound to clear the adopt threshold; and the decision.
    * **Per group** — treatments sharing a `group` (a grid's "tp-p50"
      across five parents) pooled: for each session, the mean of the
      pair differences available that session, then the same statistics
      across sessions.
    * **Screen** — for `screen` experiments, candidate verdict counts,
      the luck count and pass rate by candidate group.

  Multiple testing: the family is all pairs (for pair decisions) and all
  groups (for group decisions). `:bonferroni` divides alpha by the family
  size before computing the bound; `:holm` additionally requires the
  Holm-adjusted one-sided p to be below alpha to adopt.
  """

  alias TrackExperiment.{Sessions, Stats}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Experiment}

  @doc """
  `opts`: `:until` (`Date`, inclusive end of the window), `:candidates`
  (the experiment's candidates, for screens).
  """
  def analyze(%Experiment{arms: arms} = experiment, runs, opts \\ []) when is_list(arms) do
    spec = experiment.analysis_spec || %AnalysisSpec{}
    until = Keyword.get(opts, :until)

    grouped =
      runs
      |> Sessions.group(spec, from: experiment.compare_from, until: until)
      |> align(arms, spec.session_alignment)

    arm_stats = Enum.map(arms, &arm_summary(&1, grouped, spec))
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
      |> Enum.map(fn {group, members} -> group_summary(group, members, by_arm_id, spec) end)
      |> Enum.sort_by(& &1.group)
      |> decide_family(spec)

    screen =
      if experiment.kind == "screen",
        do: screen_summary(Keyword.get(opts, :candidates, []), spec)

    judged = if groups == [], do: pairs, else: groups

    %{
      window: %{from: experiment.compare_from, until: until},
      spec: spec_summary(spec),
      arms: Enum.map(arm_stats, &Map.drop(&1, [:by_session])),
      pairs: Enum.map(pairs, &Map.drop(&1, [:diffs])),
      groups: Enum.map(groups, &Map.drop(&1, [:diffs])),
      screen: screen,
      ready: judged != [] and Enum.all?(judged, &(&1.decision != :insufficient)),
      sessions: judged |> Enum.map(& &1.common_sessions) |> Enum.min(fn -> 0 end)
    }
  end

  # ── alignment ──────────────────────────────────────────────────────

  # `:all_arms` keeps only the sessions every judged (control/treatment)
  # arm traded, so per-arm and paired numbers share one session set.
  defp align(grouped, _arms, :pair), do: grouped

  defp align(grouped, arms, :all_arms) do
    judged =
      arms
      |> Enum.filter(&(&1.role in ["control", "treatment"] and &1.strategy_version_id))
      |> Enum.map(& &1.strategy_version_id)
      |> Enum.uniq()

    common =
      judged
      |> Enum.map(fn vid ->
        grouped
        |> Map.get(vid, %{by_session: %{}})
        |> Map.fetch!(:by_session)
        |> Map.keys()
        |> MapSet.new()
      end)
      |> case do
        [] -> MapSet.new()
        [first | rest] -> Enum.reduce(rest, first, &MapSet.intersection/2)
      end
      |> MapSet.to_list()

    Map.new(grouped, fn {vid, data} ->
      if vid in judged,
        do: {vid, %{data | by_session: Map.take(data.by_session, common)}},
        else: {vid, data}
    end)
  end

  # ── arms ───────────────────────────────────────────────────────────

  defp arm_summary(%Arm{} = arm, grouped, spec) do
    data =
      Map.get(grouped, arm.strategy_version_id, %{closes: 0, by_session: %{}, exit_reasons: %{}})

    values = data.by_session |> Enum.sort_by(&elem(&1, 0), Date) |> Enum.map(&elem(&1, 1))
    s = Stats.summary(values, stat_opts(spec))
    dates = data.by_session |> Map.keys() |> Enum.sort(Date)

    %{
      id: arm.id,
      label: arm.label,
      role: arm.role,
      group: arm.group,
      strategy_version_id: arm.strategy_version_id,
      closes: data.closes,
      sessions: s.n,
      mean_session: s.mean,
      sd_session: s.sd,
      lcb: s.lcb,
      ucb: s.ucb,
      first_session: List.first(dates),
      last_session: List.last(dates),
      exit_reasons: data.exit_reasons,
      by_session: data.by_session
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
        Map.merge(base, empty_pair(t.closes, 0))
        |> Map.merge(%{error: :no_control, decision: :insufficient, diffs: %{}})

      %Arm{} ->
        c = Map.fetch!(by_arm_id, control.id)

        diffs =
          t.by_session
          |> Map.take(Map.keys(c.by_session))
          |> Map.new(fn {date, tv} -> {date, tv - Map.fetch!(c.by_session, date)} end)

        Map.merge(base, compare(diffs, t.closes, c.closes, spec))
    end
  end

  defp resolve_control(%Arm{control_arm_id: id}, arms) when not is_nil(id),
    do: Enum.find(arms, &(&1.id == id))

  defp resolve_control(_treatment, arms) do
    case Enum.filter(arms, &(&1.role == "control")) do
      [only] -> only
      _ -> nil
    end
  end

  defp empty_pair(t_closes, c_closes) do
    %{common_sessions: 0, treatment_closes: t_closes, control_closes: c_closes, paired: nil}
  end

  # Shared by pairs and pooled groups: `diffs` is %{Date => difference}.
  defp compare(diffs, t_closes, c_closes, spec) do
    values = diffs |> Enum.sort_by(&elem(&1, 0), Date) |> Enum.map(&elem(&1, 1))
    paired = Stats.paired(values, stat_opts(spec))

    extras =
      %{}
      |> maybe(spec.sign_test, :sign_test, fn -> Stats.sign_test(paired.won, paired.lost) end)
      |> maybe(spec.bootstrap, :bootstrap, fn ->
        Stats.bootstrap_mean(values,
          resamples: spec.resamples,
          seed: spec.seed,
          alpha: AnalysisSpec.alpha(spec)
        )
      end)
      |> maybe(spec.permutation, :permutation, fn ->
        Stats.sign_flip(values, resamples: spec.resamples, seed: spec.seed)
      end)

    Map.merge(
      %{
        common_sessions: paired.n,
        treatment_closes: t_closes,
        control_closes: c_closes,
        paired: paired,
        sessions_needed:
          Stats.sessions_needed(paired.mean, paired.sd, paired.q, spec.adopt_lcb_above),
        diffs: diffs
      },
      extras
    )
  end

  defp maybe(map, true, key, fun), do: Map.put(map, key, fun.())
  defp maybe(map, _, _key, _fun), do: map

  # ── groups ─────────────────────────────────────────────────────────

  defp group_summary(group, members, by_arm_id, spec) do
    pooled =
      members
      |> Enum.flat_map(fn m -> Map.to_list(m.diffs) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {date, ds} -> {date, Enum.sum(ds) / length(ds)} end)

    t_closes = Enum.sum(Enum.map(members, & &1.treatment_closes))

    c_closes =
      members
      |> Enum.map(& &1.control_arm_id)
      |> Enum.uniq()
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Map.fetch!(by_arm_id, &1).closes)
      |> Enum.sum()

    %{group: group, pairs: length(members), members: Enum.map(members, & &1.treatment)}
    |> Map.merge(compare(pooled, t_closes, c_closes, spec))
  end

  # ── decisions ──────────────────────────────────────────────────────

  defp decide_family([], _spec), do: []

  defp decide_family(items, spec) do
    k = Enum.count(items, &(&1.paired && &1.paired.n >= 2))
    alpha = AnalysisSpec.alpha(spec)

    items =
      if spec.multiple_testing == :bonferroni and k > 1 do
        Enum.map(items, &rebound(&1, alpha / k, spec))
      else
        items
      end

    holm =
      if spec.multiple_testing == :holm do
        items |> Enum.map(&(&1.paired && &1.paired.p_one_sided)) |> Stats.holm()
      else
        List.duplicate(nil, length(items))
      end

    items
    |> Enum.zip(holm)
    |> Enum.map(fn {item, holm_p} ->
      item
      |> Map.put(:holm_p, holm_p)
      |> Map.put(:decision, Map.get(item, :decision) || decide(item, holm_p, alpha, spec))
    end)
  end

  defp rebound(%{paired: %{n: n} = p, diffs: diffs} = item, adj_alpha, spec) when n >= 2 do
    values = diffs |> Enum.sort_by(&elem(&1, 0), Date) |> Enum.map(&elem(&1, 1))
    s = Stats.summary(values, stat_opts(spec) ++ [alpha: adj_alpha])

    %{
      item
      | paired: %{p | lcb: s.lcb, ucb: s.ucb, q: s.q},
        sessions_needed: Stats.sessions_needed(s.mean, s.sd, s.q, spec.adopt_lcb_above)
    }
    |> Map.put(:adjusted_alpha, adj_alpha)
  end

  defp rebound(item, _adj_alpha, _spec), do: item

  @doc false
  def decide(item, holm_p, alpha, %AnalysisSpec{} = spec) do
    p = item.paired

    cond do
      is_nil(p) or p.n < spec.min_sessions ->
        :insufficient

      item.treatment_closes < spec.min_closes or item.control_closes < spec.min_closes ->
        :insufficient

      adopt?(p, holm_p, alpha, spec) ->
        :adopt

      p.mean <= spec.drop_mean_at_or_below ->
        :drop

      spec.max_sessions && p.n >= spec.max_sessions ->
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

  defp spec_summary(spec) do
    spec
    |> Map.from_struct()
    |> Map.take(~w(metric cost_basis session_timezone session_date_from session_aggregate
                  session_alignment level
                  distribution multiple_testing min_sessions min_closes max_sessions
                  adopt_lcb_above adopt_min_effect drop_mean_at_or_below)a)
  end
end
