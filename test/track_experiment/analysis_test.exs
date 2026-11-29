defmodule TrackExperiment.AnalysisTest do
  use ExUnit.Case, async: true

  alias TrackExperiment.{Analysis, Health}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Candidate, Experiment}

  @a "00000000-0000-7000-8000-00000000000a"
  @b "00000000-0000-7000-8000-00000000000b"
  @c "00000000-0000-7000-8000-00000000000c"
  @d "00000000-0000-7000-8000-00000000000d"

  defp arm(id, label, role, vid, extra \\ %{}) do
    struct!(Arm, Map.merge(%{id: id, label: label, role: role, strategy_version_id: vid}, extra))
  end

  defp exp(arms, spec_attrs \\ %{}, extra \\ %{}) do
    spec = Ecto.Changeset.apply_changes(AnalysisSpec.changeset(%AnalysisSpec{}, spec_attrs))
    struct!(Experiment, Map.merge(%{kind: "paired_ab", arms: arms, analysis_spec: spec}, extra))
  end

  defp day(n), do: Date.add(~D[2026-11-02], n)
  defp run(vid, n, value), do: %{version_id: vid, session_date: day(n), value: value}

  # Control earns 0.1 + small noise per session; treatment 0.3 + noise.
  defp series(vid, base, sessions) do
    for n <- 0..(sessions - 1), do: run(vid, n, base + rem(n * 7, 5) / 100)
  end

  test "paired readout on common sessions, adopt when the bound clears" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 12) ++ series(@b, 0.3, 12)

    report = Analysis.analyze(exp(arms, %{min_sessions: 10}), runs)

    assert [pair] = report.pairs
    assert pair.treatment == "B" and pair.control == "A"
    assert pair.common_sessions == 12
    assert_in_delta pair.paired.mean, 0.2, 1.0e-9
    assert pair.paired.won == 12
    assert pair.decision == :adopt
    assert report.ready
    assert report.sessions == 12
  end

  test "insufficient below min_sessions, and not ready" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 5) ++ series(@b, 0.3, 5)
    report = Analysis.analyze(exp(arms, %{min_sessions: 10}), runs)
    assert hd(report.pairs).decision == :insufficient
    refute report.ready
  end

  test "min_closes floor applies per arm" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 10) ++ series(@b, 0.3, 10)
    report = Analysis.analyze(exp(arms, %{min_sessions: 5, min_closes: 11}), runs)
    assert hd(report.pairs).decision == :insufficient
  end

  test "drop, extend and no_difference" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]

    worse = series(@a, 0.3, 10) ++ series(@b, 0.1, 10)
    assert hd(Analysis.analyze(exp(arms, %{min_sessions: 5}), worse).pairs).decision == :drop

    # Treatment slightly better but noisy: bound below zero, mean above.
    noisy =
      for(n <- 0..9, do: run(@a, n, 0.0)) ++
        for(n <- 0..9, do: run(@b, n, if(rem(n, 2) == 0, do: 1.0, else: -0.9)))

    assert hd(Analysis.analyze(exp(arms, %{min_sessions: 5}), noisy).pairs).decision == :extend

    assert hd(Analysis.analyze(exp(arms, %{min_sessions: 5, max_sessions: 10}), noisy).pairs).decision ==
             :no_difference
  end

  test "sessions only one arm traded are not paired" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 10) ++ [run(@b, 0, 0.5), run(@b, 30, 0.5)]
    pair = hd(Analysis.analyze(exp(arms), runs).pairs)
    assert pair.common_sessions == 1
  end

  test "session aggregate :sum vs :mean" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = [run(@a, 0, 1.0), run(@a, 0, 3.0), run(@b, 0, 1.0)]

    sum = Analysis.analyze(exp(arms, %{session_aggregate: :sum}), runs)
    mean = Analysis.analyze(exp(arms, %{session_aggregate: :mean}), runs)

    assert Enum.find(sum.arms, &(&1.label == "A")).mean_session == 4.0
    assert Enum.find(mean.arms, &(&1.label == "A")).mean_session == 2.0
    assert Enum.find(sum.arms, &(&1.label == "A")).closes == 2
  end

  test "sessions are dated in the spec's timezone from entry or exit" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    # 03:00 UTC on 11-03 is still 11-02 in New York.
    late = %{
      version_id: @a,
      value: 1.0,
      entry_at: ~U[2026-11-03 03:00:00Z],
      exit_at: ~U[2026-11-03 15:00:00Z]
    }

    ny = Analysis.analyze(exp(arms, %{session_timezone: "America/New_York"}), [late])
    utc = Analysis.analyze(exp(arms, %{session_timezone: "Etc/UTC"}), [late])
    exit_ny = Analysis.analyze(exp(arms, %{session_date_from: :exit}), [late])

    assert hd(ny.arms).first_session == ~D[2026-11-02]
    assert hd(utc.arms).first_session == ~D[2026-11-03]
    assert hd(exit_ny.arms).first_session == ~D[2026-11-03]
  end

  test "compare_from and until bound the window" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 20) ++ series(@b, 0.3, 20)

    report =
      Analysis.analyze(exp(arms, %{}, %{compare_from: day(5)}), runs, until: day(14))

    assert hd(report.pairs).common_sessions == 10
  end

  test "Decimal values are accepted" do
    arms = [arm("ca", "A", "control", @a)]

    report =
      Analysis.analyze(exp(arms), [
        %{version_id: @a, session_date: day(0), value: Decimal.new("0.25")}
      ])

    assert hd(report.arms).mean_session == 0.25
  end

  test "all_arms alignment uses only sessions every judged arm traded (stop_ab_report)" do
    arms = [
      arm("ca", "A", "control", @a),
      arm("tb", "B", "treatment", @b),
      arm("tc", "C", "treatment", @c)
    ]

    # A and B trade sessions 0-11; C only 0-9.
    runs = series(@a, 0.1, 12) ++ series(@b, 0.3, 12) ++ series(@c, 0.2, 10)

    pair_mode = Analysis.analyze(exp(arms, %{min_sessions: 5}), runs)
    all_mode = Analysis.analyze(exp(arms, %{min_sessions: 5, session_alignment: :all_arms}), runs)

    assert Enum.find(pair_mode.pairs, &(&1.treatment == "B")).common_sessions == 12
    assert Enum.find(all_mode.pairs, &(&1.treatment == "B")).common_sessions == 10
    assert Enum.find(all_mode.arms, &(&1.label == "A")).sessions == 10
    # Closes still count every run.
    assert Enum.find(all_mode.arms, &(&1.label == "A")).closes == 12
  end

  test "explicit control per treatment, pooled by group (grid)" do
    arms = [
      arm("p1", "parent1", "control", @a),
      arm("p2", "parent2", "control", @b),
      arm("t1", "tp@1", "treatment", @c, %{control_arm_id: "p1", group: "tp"}),
      arm("t2", "tp@2", "treatment", @d, %{control_arm_id: "p2", group: "tp"})
    ]

    runs =
      series(@a, 0.1, 10) ++ series(@b, 0.0, 10) ++ series(@c, 0.3, 10) ++ series(@d, 0.1, 10)

    report = Analysis.analyze(exp(arms, %{min_sessions: 5}, %{kind: "grid"}), runs)

    assert Enum.map(report.pairs, &{&1.treatment, &1.control}) == [
             {"tp@1", "parent1"},
             {"tp@2", "parent2"}
           ]

    assert [group] = report.groups
    assert group.group == "tp" and group.pairs == 2
    # Pooled per-session diff = mean of (0.2, 0.1).
    assert_in_delta group.paired.mean, 0.15, 1.0e-9
    assert group.decision == :adopt
  end

  test "a treatment with several controls and no control_arm_id has no control" do
    arms = [
      arm("ca", "A", "control", @a),
      arm("cb", "A2", "control", @b),
      arm("tc", "C", "treatment", @c)
    ]

    report = Analysis.analyze(exp(arms), series(@a, 0.1, 5) ++ series(@c, 0.2, 5))
    pair = hd(report.pairs)
    assert pair.error == :no_control
    assert pair.decision == :insufficient

    assert [%{code: :no_control}] =
             Health.check(report, arms, nil) |> Enum.filter(&(&1.code == :no_control))
  end

  test "bonferroni widens the bound with more treatments" do
    arms = [
      arm("ca", "A", "control", @a),
      arm("tb", "B", "treatment", @b),
      arm("tc", "C", "treatment", @c)
    ]

    # Treatments get their own noise so the paired differences vary.
    noisy = fn vid, base -> for n <- 0..11, do: run(vid, n, base + rem(n * 3, 4) / 20) end
    runs = series(@a, 0.1, 12) ++ noisy.(@b, 0.3) ++ noisy.(@c, 0.25)
    plain = Analysis.analyze(exp(arms, %{min_sessions: 5}), runs)
    bonf = Analysis.analyze(exp(arms, %{min_sessions: 5, multiple_testing: :bonferroni}), runs)

    pb = Enum.find(plain.pairs, &(&1.treatment == "B"))
    bb = Enum.find(bonf.pairs, &(&1.treatment == "B"))
    assert bb.decision_stats.lcb < pb.decision_stats.lcb
    assert bb.adjusted_alpha == 0.05
    # The full-data `paired` block is informational and never adjusted.
    assert bb.paired.lcb == pb.paired.lcb
  end

  test "holm requires the adjusted p to clear alpha" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 12) ++ series(@b, 0.3, 12)
    report = Analysis.analyze(exp(arms, %{min_sessions: 5, multiple_testing: :holm}), runs)
    pair = hd(report.pairs)
    assert pair.holm_p < 0.10
    assert pair.decision == :adopt
  end

  test "optional resampling tests are included when enabled" do
    arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
    runs = series(@a, 0.1, 8) ++ series(@b, 0.3, 8)

    report =
      Analysis.analyze(exp(arms, %{bootstrap: true, permutation: true, resamples: 500}), runs)

    pair = hd(report.pairs)
    assert pair.sign_test.p_one_sided < 0.01
    assert pair.bootstrap.p_le_zero == 0.0
    assert pair.permutation.exact
  end

  test "screen summary with luck count and by-group pass rate" do
    cands = [
      %Candidate{label: "ORLY/AZO", verdict: "passed", group: "consumer"},
      %Candidate{label: "X/Y", verdict: "failed", group: "consumer"},
      %Candidate{label: "P/Q", verdict: "failed", group: "reit"},
      %Candidate{label: "M/N", verdict: "pending", group: "reit"}
    ]

    report = Analysis.analyze(exp([], %{}, %{kind: "screen"}), [], candidates: cands)
    assert report.screen.candidates == 4
    assert report.screen.pending == 1
    assert report.screen.luck.passed == 1 and report.screen.luck.n == 3
    assert_in_delta report.screen.luck.expected_by_luck, 0.15, 1.0e-9

    assert report.screen.by_group == [
             %{group: "consumer", passed: 1, decided: 2},
             %{group: "reit", passed: 0, decided: 1}
           ]
  end

  describe "health" do
    test "dead arm, inactive version, duplicates, not diverged" do
      arms = [
        arm("ca", "A", "control", @a),
        arm("tb", "B", "treatment", @b),
        arm("tc", "C", "treatment", @c),
        arm("td", "D", "treatment", @a)
      ]

      runs = series(@a, 0.1, 5) ++ series(@b, 0.1, 5)
      report = Analysis.analyze(exp(arms), runs)
      states = %{@a => %{active?: true}, @b => %{retired?: true}}

      codes = report |> Health.check(arms, states) |> Enum.map(&{&1.code, &1.arm}) |> Enum.sort()

      assert {:no_trades, "C"} in codes
      assert {:arm_inactive, "B"} in codes
      assert {:missing_version, "C"} in codes
      assert {:duplicate_version, "A, D"} in codes
      assert {:not_diverged, "B"} in codes
    end

    test "no warnings for a healthy experiment" do
      arms = [arm("ca", "A", "control", @a), arm("tb", "B", "treatment", @b)]
      report = Analysis.analyze(exp(arms), series(@a, 0.1, 5) ++ series(@b, 0.3, 5))
      assert Health.check(report, arms, %{@a => %{active?: true}, @b => %{active?: true}}) == []
    end
  end
end
