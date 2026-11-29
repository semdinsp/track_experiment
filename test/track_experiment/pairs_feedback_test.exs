defmodule TrackExperiment.PairsFeedbackTest do
  @moduledoc "Findings from trading_pairs' integration."
  use TrackExperiment.DataCase, async: false

  alias TrackExperiment.{Analysis, Stats}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Experiment}

  defp day(n), do: Date.add(~D[2026-11-30], n)
  defp run(vid, n, value), do: %{version_id: vid, session_date: day(n), value: value}

  defp exp(arms, spec_attrs) do
    spec = Ecto.Changeset.apply_changes(AnalysisSpec.changeset(%AnalysisSpec{}, spec_attrs))
    struct!(Experiment, %{kind: "grid", arms: arms, analysis_spec: spec})
  end

  defp arm(id, label, role, vid, extra \\ %{}),
    do:
      struct!(
        Arm,
        Map.merge(%{id: id, label: label, role: role, strategy_version_id: vid}, extra)
      )

  test "start loads the adapter before checking optional callbacks" do
    mod = TrackExperiment.LazyOutcomes
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
    refute :erlang.module_loaded(mod)

    {:ok, e} =
      TrackExperiment.create_experiment(%{
        slug: "lazy",
        title: "t",
        kind: "paired_ab",
        arms: [
          %{label: "A", role: "control", strategy_version_id: uuid()},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: uuid()}
        ]
      })

    assert {:error, {:unsupported_spec, :lazy_says_no}} = TrackExperiment.start(e, outcomes: mod)
  end

  test ":p975 is the two-sided 95% bound" do
    assert_in_delta Stats.critical([level: :p975, distribution: :z], 10), 1.959964, 1.0e-5
    assert_in_delta Stats.critical([level: :p975, distribution: :t], 10), 2.228139, 1.0e-5
    assert AnalysisSpec.changeset(%AnalysisSpec{}, %{level: :p975}).valid?
  end

  test "float noise counts as a tie, real differences don't" do
    assert Stats.sign_counts([1.0e-17, -2.0e-17, 0.0, 0.5, -0.25]) == {1, 1, 3}
    assert Stats.sign_counts([1.0e-9]) == {1, 0, 0}
    assert Stats.sign_counts([]) == {0, 0, 0}
  end

  test "stacked group pooling makes every (session, member) gap an observation" do
    {c, t1, t2} =
      {"00000000-0000-7000-8000-0000000000c1", "00000000-0000-7000-8000-0000000000a1",
       "00000000-0000-7000-8000-0000000000b1"}

    arms = [
      arm("c", "control", "control", c),
      arm("x1", "tp@1", "treatment", t1, %{control_arm_id: "c", group: "tp"}),
      arm("x2", "tp@2", "treatment", t2, %{control_arm_id: "c", group: "tp"})
    ]

    # t1 trades all 6 sessions (+0.2), t2 only the first 3 (+0.4).
    runs =
      for(n <- 0..5, do: run(c, n, 0.0)) ++
        for(n <- 0..5, do: run(t1, n, 0.2 + n / 1000)) ++
        for(n <- 0..2, do: run(t2, n, 0.4 + n / 1000))

    mean = Analysis.analyze(exp(arms, %{min_sessions: 3}), runs)
    stacked = Analysis.analyze(exp(arms, %{min_sessions: 3, group_pooling: :stacked}), runs)

    [gm] = mean.groups
    [gs] = stacked.groups
    assert {gm.common_sessions, gm.paired.n} == {6, 6}
    assert {gs.common_sessions, gs.paired.n} == {6, 9}
    assert gs.pooling == :stacked
    # Stacked mean = mean of all 9 gaps; session-mean weighs each session once.
    all = for(n <- 0..5, do: 0.2 + n / 1000) ++ for(n <- 0..2, do: 0.4 + n / 1000)
    assert_in_delta gs.paired.mean, Enum.sum(all) / 9, 1.0e-12
    refute_in_delta gm.paired.mean, gs.paired.mean, 1.0e-6
    assert gs.treatment_closes == 9

    # A decision look of 3 sessions keeps every observation from those 3.
    looked =
      Analysis.analyze(
        exp(arms, %{min_sessions: 3, decision_looks: [3, 6], group_pooling: :stacked}),
        Enum.filter(runs, &(Date.compare(&1.session_date, day(3)) == :lt)) ++
          [run(c, 3, 0.0), run(t1, 3, 0.2)]
      )

    [gl] = looked.groups
    assert gl.look.sessions == 3
    assert gl.decision_stats.n == 6
  end

  test "active_experiment_slugs lists running/ready experiments only" do
    vid = uuid()

    mk = fn slug ->
      {:ok, e} =
        TrackExperiment.create_experiment(%{
          slug: slug,
          title: slug,
          kind: "paired_ab",
          arms: [
            %{label: "A", role: "control", strategy_version_id: vid},
            %{label: "B", role: "treatment", control: "A", strategy_version_id: uuid()}
          ]
        })

      e
    end

    {:ok, _} = TrackExperiment.start(mk.("zeta"))
    {:ok, _} = TrackExperiment.start(mk.("alpha"))
    mk.("draft-one")
    assert TrackExperiment.active_experiment_slugs(vid) == ["alpha", "zeta"]
    assert TrackExperiment.active_experiment_slugs("nope") == []
  end
end
