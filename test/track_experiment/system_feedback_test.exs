defmodule TrackExperiment.SystemFeedbackTest do
  @moduledoc "Findings from trading_system's integration."
  # async: false — renames tables inside the sandbox transaction.
  use TrackExperiment.DataCase, async: false

  alias TrackExperiment.{Analysis, Health}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Experiment}

  describe "protection reads before the migration" do
    test "a missing table means nothing protected, without aborting the caller's transaction" do
      vid = uuid()

      TestRepo.transaction(fn ->
        TestRepo.query!("ALTER TABLE experiment_arms RENAME TO experiment_arms_hidden")

        assert TrackExperiment.protected_version_ids() == MapSet.new()
        refute TrackExperiment.protected?(vid)
        assert TrackExperiment.active_experiment_slugs(vid) == []

        # The host's own transaction is still usable afterwards.
        assert %{rows: [[1]]} = TestRepo.query!("SELECT 1")
        TestRepo.rollback(:done)
      end)

      assert TrackExperiment.protected_version_ids() == MapSet.new()
    end

    test "other errors still raise" do
      assert_raise ArgumentError, fn ->
        TrackExperiment.protected_version_ids(repo: __MODULE__.BrokenRepo)
      end
    end
  end

  defmodule BrokenRepo do
    def in_transaction?, do: false
    def all(_query), do: raise(ArgumentError, "boom")
  end

  describe "excluded (unscored) runs" do
    @va "00000000-0000-7000-8000-0000000000a1"
    @vb "00000000-0000-7000-8000-0000000000b1"

    defp day(n), do: Date.add(~D[2026-11-30], n)

    defp exp(arms, attrs \\ %{}) do
      spec = Ecto.Changeset.apply_changes(AnalysisSpec.changeset(%AnalysisSpec{}, attrs))

      struct!(Experiment, %{
        kind: "paired_ab",
        arms: arms,
        analysis_spec: spec,
        compare_from: day(0)
      })
    end

    defp arm(id, label, role, vid),
      do: struct!(Arm, %{id: id, label: label, role: role, strategy_version_id: vid})

    test "are counted per arm by reason, kept out of the statistics, and warned above 10%" do
      arms = [arm("a", "A", "control", @va), arm("b", "B", "treatment", @vb)]

      scored =
        for n <- 0..5,
            do: [
              %{version_id: @va, session_date: day(n), value: 0.1},
              %{version_id: @vb, session_date: day(n), value: 0.3}
            ]

      unscored = [
        %{version_id: @vb, session_date: day(1), value: nil, excluded_reason: "no_stop"},
        %{version_id: @vb, session_date: day(2), value: nil, excluded_reason: "no_stop"},
        %{version_id: @vb, session_date: day(3), value: nil},
        # Outside the window: not counted.
        %{
          version_id: @vb,
          session_date: Date.add(day(0), -5),
          value: nil,
          excluded_reason: "no_stop"
        },
        %{version_id: @va, session_date: day(1), value: nil, excluded_reason: "no_stop"}
      ]

      report = Analysis.analyze(exp(arms, %{min_sessions: 3}), List.flatten(scored) ++ unscored)
      a = Enum.find(report.arms, &(&1.label == "A"))
      b = Enum.find(report.arms, &(&1.label == "B"))

      assert {b.closes, b.excluded, b.excluded_reasons} ==
               {6, 3, %{"no_stop" => 2, "unscored" => 1}}

      assert {a.excluded, a.excluded_reasons} == {1, %{"no_stop" => 1}}
      assert_in_delta hd(report.pairs).paired.mean, 0.2, 1.0e-9

      warnings = Health.check(report, arms, nil) |> Enum.filter(&(&1.code == :excluded_runs))
      # B: 3 of 9 (33%) → warned; A: 1 of 7 (14%) → warned too.
      assert Enum.map(warnings, & &1.arm) |> Enum.sort() == ["A", "B"]
      assert Enum.find(warnings, &(&1.arm == "B")).message =~ "3 of 9 runs unscored"
    end

    test "a small share isn't warned" do
      arms = [arm("a", "A", "control", @va), arm("b", "B", "treatment", @vb)]

      scored =
        for n <- 0..19,
            do: [
              %{version_id: @va, session_date: day(n), value: 0.1},
              %{version_id: @vb, session_date: day(n), value: 0.2}
            ]

      report =
        Analysis.analyze(
          exp(arms),
          List.flatten(scored) ++ [%{version_id: @vb, session_date: day(1), value: nil}]
        )

      assert Enum.find(report.arms, &(&1.label == "B")).excluded == 1
      refute Enum.any?(Health.check(report, arms, nil), &(&1.code == :excluded_runs))
    end
  end
end
