defmodule TrackExperiment.Health do
  @moduledoc """
  Sanity checks on a running experiment, each a failure the workspace
  has actually hit:

    * `:no_trades` — an arm with 0 closes while another arm already has
      `@dead_after` sessions (slug typos, entries that never fire —
      "a deploy with zero trades is not a result").
    * `:arm_inactive` — the arm's version was retired, deactivated or
      deleted mid-test (auto-retire and lifecycle jobs have done this).
    * `:missing_version` — the adapter doesn't know the version id.
    * `:duplicate_version` — the same version is two arms.
    * `:no_control` — a treatment with no resolvable control.
    * `:not_diverged` — a pair whose per-session differences are all
      exactly zero over `@dead_after`+ sessions (the arms haven't
      diverged yet, e.g. a roll rule that only bites later).
    * `:excluded_runs` — more than `@excluded_share` of an arm's
      countable runs came back unscored (value `nil`, e.g. an R metric on
      a run with no stop), so the readout rests on a subset.
    * `:unmatched_runs` — the adapter returned runs whose version id is
      no arm's (often a raw-binary or differently formatted id), so they
      were left out of the readout.
    * `:role_conflict` — added by `TrackExperiment` from the database: the
      version is also an arm, in another role, of another active
      experiment (open30 treatments were dir30 controls).

  Pure: takes the analysis report and the adapter's version states.
  """

  @dead_after 3
  @excluded_share 0.10

  @doc """
  `report` is `TrackExperiment.Analysis.analyze/3`'s output; `arms` the
  experiment's arms; `version_states` the adapter's map, or `nil` when
  the adapter doesn't implement `version_states/1`.
  """
  def check(report, arms, version_states) do
    no_trades(report) ++
      excluded(report) ++
      unmatched(report) ++
      inactive(arms, version_states) ++
      duplicates(arms) ++
      no_control(report) ++
      not_diverged(report)
  end

  # Judged on what arms actually traded (before filling/alignment), so an
  # all_arms intersection emptied by one dead arm still flags it.
  defp no_trades(%{arms: arm_stats}) do
    most = arm_stats |> Enum.map(& &1.sessions_traded) |> Enum.max(fn -> 0 end)

    if most >= @dead_after do
      arm_stats
      |> Enum.filter(&(&1.closes == 0))
      |> Enum.map(
        &warning(:no_trades, &1.label, "no closes while another arm has #{most} sessions")
      )
    else
      []
    end
  end

  defp excluded(%{arms: arm_stats}) do
    arm_stats
    |> Enum.filter(fn a ->
      ex = Map.get(a, :excluded, 0)
      total = ex + a.closes
      total > 0 and ex / total > @excluded_share
    end)
    |> Enum.map(fn a ->
      reasons = a.excluded_reasons |> Enum.map_join(", ", fn {r, n} -> "#{r} #{n}" end)

      warning(
        :excluded_runs,
        a.label,
        "#{a.excluded} of #{a.excluded + a.closes} runs unscored (#{reasons})"
      )
    end)
  end

  defp unmatched(%{unmatched_runs: n}) when is_integer(n) and n > 0,
    do: [warning(:unmatched_runs, nil, "#{n} runs matched no arm's version id")]

  defp unmatched(_report), do: []

  defp inactive(_arms, nil), do: []

  defp inactive(arms, states) do
    Enum.flat_map(arms, fn arm ->
      case {arm.strategy_version_id, Map.get(states, arm.strategy_version_id)} do
        {nil, _} ->
          []

        {id, nil} ->
          [warning(:missing_version, arm.label, "version #{id} not found")]

        {_id, state} ->
          cond do
            Map.get(state, :deleted?) ->
              [warning(:arm_inactive, arm.label, "version deleted")]

            Map.get(state, :retired?) ->
              [warning(:arm_inactive, arm.label, "version retired")]

            Map.get(state, :active?) == false ->
              [warning(:arm_inactive, arm.label, "version inactive")]

            true ->
              []
          end
      end
    end)
  end

  defp duplicates(arms) do
    arms
    |> Enum.reject(&is_nil(&1.strategy_version_id))
    |> Enum.group_by(& &1.strategy_version_id)
    |> Enum.filter(fn {_id, as} -> length(as) > 1 end)
    |> Enum.map(fn {id, as} ->
      warning(
        :duplicate_version,
        Enum.map_join(as, ", ", & &1.label),
        "version #{id} is #{length(as)} arms"
      )
    end)
  end

  defp no_control(%{pairs: pairs}) do
    pairs
    |> Enum.filter(&(Map.get(&1, :error) == :no_control))
    |> Enum.map(
      &warning(
        :no_control,
        &1.treatment,
        "no control arm — set control_arm_id or add one control"
      )
    )
  end

  defp not_diverged(%{pairs: pairs}) do
    pairs
    |> Enum.filter(fn p ->
      p.paired && p.paired.n >= @dead_after && p.paired.won == 0 && p.paired.lost == 0
    end)
    |> Enum.map(
      &warning(
        :not_diverged,
        &1.treatment,
        "identical to #{&1.control} on all #{&1.paired.n} sessions"
      )
    )
  end

  @doc false
  def warning(code, arm, message), do: %{code: code, arm: arm, message: message}
end
