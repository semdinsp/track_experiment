defmodule TrackExperiment.RegressionsTest do
  @moduledoc """
  One test per finding from the pre-landing review of the initial
  library (stale-struct races, nil spec values, readiness, filters,
  decision looks, id normalisation, …).
  """
  use TrackExperiment.DataCase, async: true

  alias TrackExperiment.{Analysis, Health, Sessions}
  alias TrackExperiment.Schemas.{AnalysisSpec, Arm, Candidate, Experiment}

  @opts [outcomes: TrackExperiment.FakeOutcomes, until: ~D[2030-01-01]]

  defp day(n), do: Date.add(~D[2026-11-30], n)

  defp series(vid, base, sessions, from \\ 0) do
    for n <- from..(from + sessions - 1),
        do: %{version_id: vid, session_date: day(n), value: base + rem(n * 7, 5) / 100}
  end

  defp runs_opts(runs), do: @opts ++ [adapter_opts: %{runs: runs}]

  defp draft(attrs \\ %{}) do
    {a, b} = {uuid(), uuid()}

    {:ok, exp} =
      TrackExperiment.create_experiment(
        Map.merge(
          %{
            slug: "reg-#{System.unique_integer([:positive])}",
            title: "Regression",
            kind: "paired_ab",
            hypothesis: "B beats A",
            compare_from: day(0),
            analysis_spec: %{min_sessions: 5},
            arms: [
              %{label: "A", role: "control", strategy_version_id: a},
              %{label: "B", role: "treatment", control: "A", strategy_version_id: b}
            ]
          },
          attrs
        )
      )

    {exp, a, b}
  end

  # ── pure-analysis helpers ──────────────────────────────────────────

  @va "00000000-0000-7000-8000-0000000000a1"
  @vb "00000000-0000-7000-8000-0000000000b1"
  @vc "00000000-0000-7000-8000-0000000000c1"
  @vd "00000000-0000-7000-8000-0000000000d1"

  defp arm(id, label, role, vid, extra \\ %{}),
    do:
      struct!(
        Arm,
        Map.merge(%{id: id, label: label, role: role, strategy_version_id: vid}, extra)
      )

  defp exp(arms, spec_attrs \\ %{}, extra \\ %{}) do
    spec = Ecto.Changeset.apply_changes(AnalysisSpec.changeset(%AnalysisSpec{}, spec_attrs))
    struct!(Experiment, Map.merge(%{kind: "paired_ab", arms: arms, analysis_spec: spec}, extra))
  end

  defp run(vid, n, value), do: %{version_id: vid, session_date: day(n), value: value}

  # ── stale structs never overwrite newer decisions ──────────────────

  describe "stale structs" do
    test "a snapshot with a stale running struct can't revive a concluded experiment" do
      {exp, a, b} = draft()
      {:ok, running} = TrackExperiment.start(exp)
      {:ok, _} = TrackExperiment.conclude(running, %{outcome: "dropped"}, actor: "user")

      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.snapshot(running, runs_opts(runs))

      assert TrackExperiment.get_experiment!(exp.id).status == "concluded"
      refute TrackExperiment.protected?(a)
    end

    test "a stale draft edit form can't rewrite a started experiment's locked fields" do
      {exp, _, _} = draft()
      {:ok, _} = TrackExperiment.start(exp)

      assert {:error, cs} =
               TrackExperiment.update_experiment(exp, %{
                 hypothesis: "edited after start",
                 analysis_spec: %{min_sessions: 3}
               })

      assert errors_on(cs).hypothesis
      fresh = TrackExperiment.get_experiment!(exp.id)
      assert fresh.hypothesis == "B beats A"
      assert fresh.analysis_spec.min_sessions == 5
    end

    test "a stale running struct can't re-conclude or abort a concluded experiment" do
      {exp, _, _} = draft()
      {:ok, running} = TrackExperiment.start(exp)
      {:ok, _} = TrackExperiment.conclude(running, %{outcome: "dropped", learning: "keep"})

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.conclude(running, %{outcome: "adopted"})

      assert {:error, {:bad_status, "concluded"}} = TrackExperiment.abort(running, "oops")

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.propose_conclusion(running, %{outcome: "adopted"})

      fresh = TrackExperiment.get_experiment!(exp.id)
      assert {fresh.status, fresh.outcome, fresh.learning} == {"concluded", "dropped", "keep"}
    end

    test "a second start with a stale draft struct is refused" do
      {exp, _, _} = draft()
      {:ok, started} = TrackExperiment.start(exp)
      assert {:error, {:bad_status, "running"}} = TrackExperiment.start(exp)
      assert TrackExperiment.get_experiment!(exp.id).started_at == started.started_at
    end

    test "snapshot judges the stored spec, not a modified caller struct" do
      {exp, a, b} = draft(%{analysis_spec: %{min_sessions: 10}})
      {:ok, exp} = TrackExperiment.start(exp)
      tampered = %{exp | analysis_spec: %{exp.analysis_spec | min_sessions: 2}}

      runs = series(a, 0.1, 4) ++ series(b, 0.3, 4)
      {:ok, snap} = TrackExperiment.snapshot(tampered, runs_opts(runs))
      refute snap.ready
      assert snap.report["spec"]["min_sessions"] == 10
    end
  end

  # ── remaining lifecycle cells ──────────────────────────────────────

  describe "lifecycle matrix" do
    test "ready: snapshot keeps it ready with one ready event; propose, conclude work" do
      {exp, a, b} = draft()
      {:ok, exp} = TrackExperiment.start(exp)
      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)
      {:ok, _} = TrackExperiment.snapshot(exp, runs_opts(runs))
      ready = TrackExperiment.get_experiment!(exp.id)
      assert ready.status == "ready"

      {:ok, _} = TrackExperiment.snapshot(exp, runs_opts(runs))
      again = TrackExperiment.get_experiment!(exp.id)
      assert again.status == "ready" and again.ready_at == ready.ready_at
      assert Enum.count(TrackExperiment.list_events(exp), &(&1.kind == "ready")) == 1

      {:ok, proposed} =
        TrackExperiment.propose_conclusion(again, %{outcome: "adopted"}, actor: "claude")

      assert proposed.status == "ready"

      {:ok, done} = TrackExperiment.conclude(proposed, %{outcome: "adopted"}, actor: "user")
      assert done.status == "concluded"
      refute TrackExperiment.protected?(a)
    end

    test "abort works from draft and ready" do
      {d, _, _} = draft()
      assert {:ok, %{status: "aborted", outcome: nil}} = TrackExperiment.abort(d, "never ran")

      {r, a, b} = draft()
      {:ok, r} = TrackExperiment.start(r)
      {:ok, _} = TrackExperiment.snapshot(r, runs_opts(series(a, 0.1, 6) ++ series(b, 0.3, 6)))
      assert {:ok, %{status: "aborted"}} = TrackExperiment.abort(r, "bad data")
      refute TrackExperiment.protected?(a)
    end

    test "draft: snapshot refused, preview allowed; propose and conclude refused" do
      {exp, a, b} = draft()
      assert {:error, {:bad_status, "draft"}} = TrackExperiment.snapshot(exp, @opts)

      assert {:ok, %{ready: _}} =
               TrackExperiment.preview(exp, runs_opts(series(a, 0.1, 3) ++ series(b, 0.2, 3)))

      assert {:error, {:bad_status, "draft"}} =
               TrackExperiment.propose_conclusion(exp, %{outcome: "dropped"})

      assert {:error, {:bad_status, "draft"}} =
               TrackExperiment.conclude(exp, %{outcome: "dropped"})
    end

    test "aborted and concluded refuse start, snapshot and abort" do
      {exp, _, _} = draft()
      {:ok, aborted} = TrackExperiment.abort(exp, "x")

      assert {:error, {:bad_status, "aborted"}} = TrackExperiment.start(aborted)
      assert {:error, {:bad_status, "aborted"}} = TrackExperiment.snapshot(aborted, @opts)
      assert {:error, {:bad_status, "aborted"}} = TrackExperiment.abort(aborted, "y")
    end

    test "conclude clears the proposal and records whether it was accepted" do
      {exp, _, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, exp} = TrackExperiment.propose_conclusion(exp, %{outcome: "dropped"}, actor: "claude")
      {:ok, exp} = TrackExperiment.conclude(exp, %{outcome: "inconclusive"}, actor: "user")

      assert {exp.proposed_outcome, exp.proposed_by, exp.proposed_at} == {nil, nil, nil}
      [event | _] = TrackExperiment.list_events(exp)
      assert event.kind == "concluded"

      assert event.data == %{
               "outcome" => "inconclusive",
               "proposed_outcome" => "dropped",
               "accepted_proposal" => false
             }
    end
  end

  # ── arms, controls, candidates, tags ───────────────────────────────

  describe "validation" do
    test "a control label must point at a control arm; raw control_arm_id is refused on create" do
      base = %{slug: "c1", title: "t", kind: "paired_ab"}

      assert {:error, {:control_label_not_a_control, "B"}} =
               TrackExperiment.create_experiment(
                 Map.put(base, :arms, [
                   %{label: "B", role: "treatment", strategy_version_id: uuid()},
                   %{label: "C", role: "treatment", control: "B", strategy_version_id: uuid()}
                 ])
               )

      assert {:error, {:use_control_label, "B"}} =
               TrackExperiment.create_experiment(
                 Map.put(base, :arms, [%{label: "B", role: "treatment", control_arm_id: uuid()}])
               )
    end

    test "start refuses a treatment with no resolvable control" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "two-controls",
          title: "t",
          kind: "paired_ab",
          arms: [
            %{label: "A", role: "control", strategy_version_id: uuid()},
            %{label: "A2", role: "control", strategy_version_id: uuid()},
            %{label: "B", role: "treatment", strategy_version_id: uuid()}
          ]
        })

      assert {:error, {:no_control_for, "B"}} = TrackExperiment.start(exp)
    end

    test "start refuses an experiment with no control arm" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "no-control",
          title: "t",
          kind: "paired_ab",
          arms: [%{label: "B", role: "treatment", strategy_version_id: uuid()}]
        })

      assert {:error, :no_control_arm} = TrackExperiment.start(exp)
    end

    test "add_arm with an unknown or non-control label; remove_arm happy path and wrong experiment" do
      {exp, _, _} = draft()

      assert {:error, {:unknown_control_label, "Z"}} =
               TrackExperiment.add_arm(exp, %{label: "C", role: "treatment", control: "Z"})

      assert {:error, {:control_label_not_a_control, "B"}} =
               TrackExperiment.add_arm(exp, %{label: "C", role: "treatment", control: "B"})

      {:ok, c} = TrackExperiment.add_arm(exp, %{label: "C", role: "treatment", control: "A"})
      assert {:ok, _} = TrackExperiment.remove_arm(exp, c)
      assert Enum.map(TrackExperiment.get_experiment!(exp.id).arms, & &1.label) == ["A", "B"]

      {other, _, _} = draft()
      assert {:error, :wrong_experiment} = TrackExperiment.remove_arm(other, hd(exp.arms))
    end

    test "candidate results are frozen once a screen ends" do
      {:ok, exp} = TrackExperiment.create_experiment(%{slug: "scr", title: "s", kind: "screen"})
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, cand} = TrackExperiment.add_candidate(exp, %{label: "X/Y"})
      {:ok, exp} = TrackExperiment.conclude(exp, %{outcome: "inconclusive"})

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.record_candidate_result(cand, "screen", %{passed: true})

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.add_candidate(exp, %{label: "P/Q"})

      assert TestRepo.get!(Candidate, cand.id).results == %{}
    end

    test "a bad tag returns an error instead of raising" do
      {exp, _, _} = draft()

      assert {:error, %Ecto.Changeset{}} =
               TrackExperiment.put_tags(exp, [String.duplicate("x", 81)])
    end

    test "non-UUID version ids are handled, not raised" do
      assert TrackExperiment.experiments_for_version("not-a-uuid") == []
      refute TrackExperiment.protected?("not-a-uuid")
    end

    test "nil decision thresholds are rejected rather than flipping decisions" do
      for field <-
            ~w(drop_mean_at_or_below adopt_lcb_above adopt_min_effect min_closes seed resamples screen_alpha)a do
        assert {:error, cs} =
                 TrackExperiment.create_experiment(%{
                   slug: "nil-#{field}",
                   title: "t",
                   kind: "paired_ab",
                   analysis_spec: %{field => nil}
                 })

        assert Map.has_key?(errors_on(cs).analysis_spec, field), "#{field} accepted nil"
      end
    end

    test "decision looks must be increasing and within the session floors" do
      cs = fn looks, extra ->
        AnalysisSpec.changeset(%AnalysisSpec{}, Map.merge(%{decision_looks: looks}, extra))
      end

      refute cs.([20, 10], %{}).valid?
      refute cs.([5, 10], %{min_sessions: 10}).valid?
      refute cs.([10, 30], %{max_sessions: 20}).valid?
      assert cs.([10, 20], %{min_sessions: 10, max_sessions: 20}).valid?
    end

    test "adapter_opts are stored with string keys and the adapter gets the window" do
      {exp, _, _} =
        draft(%{analysis_spec: %{min_sessions: 5, adapter_opts: %{exclude_churn: true}}})

      assert exp.analysis_spec.adapter_opts == %{"exclude_churn" => true}

      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, snap} = TrackExperiment.snapshot(exp, @opts)

      assert snap.report["adapter_opts"] == %{
               "exclude_churn" => true,
               "compare_from" => "2026-11-30",
               "until" => "2030-01-01"
             }
    end

    test "unencodable version state values are dropped, not fatal" do
      {exp, a, b} = draft()
      {:ok, exp} = TrackExperiment.start(exp)

      put_version_states(%{
        a => %{active?: true, stage: {:weird, :tuple}},
        b => %{active?: true, pid: self()}
      })

      assert {:ok, snap} = TrackExperiment.snapshot(exp, @opts)
      assert snap.report["version_states"][a] == %{"active?" => true}
    end
  end

  # ── analysis ───────────────────────────────────────────────────────

  describe "analysis" do
    test "ready considers ungrouped treatments alongside groups" do
      arms = [
        arm("ca", "A", "control", @va),
        arm("tb", "B", "treatment", @vb, %{group: "g"}),
        arm("tc", "C", "treatment", @vc)
      ]

      # Grouped B has 10 sessions; ungrouped C only 3.
      runs =
        for(n <- 0..9, do: run(@va, n, 0.1)) ++
          for(n <- 0..9, do: run(@vb, n, 0.3)) ++ for(n <- 0..2, do: run(@vc, n, 0.3))

      report = Analysis.analyze(exp(arms, %{min_sessions: 5}), runs)

      assert [%{decision: decision}] = report.groups
      assert decision != :insufficient
      assert Enum.find(report.pairs, &(&1.treatment == "C")).decision == :insufficient
      refute report.ready
      assert report.sessions == 3
    end

    test "empty_session :zero credits a filter treatment for the losses it avoided" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]

      # Control loses 1.0 on odd sessions; the filter skips exactly those
      # and matches the control on even ones.
      control = for n <- 0..9, do: run(@va, n, if(rem(n, 2) == 1, do: -1.0, else: 0.2))
      filter = for n <- 0..9, rem(n, 2) == 0, do: run(@vb, n, 0.2)

      skip = Analysis.analyze(exp(arms, %{min_sessions: 4}), control ++ filter)

      zero =
        Analysis.analyze(exp(arms, %{min_sessions: 4, empty_session: :zero}), control ++ filter)

      assert hd(skip.pairs).common_sessions == 5
      assert hd(skip.pairs).paired.mean == 0.0
      assert hd(zero.pairs).common_sessions == 10
      assert_in_delta hd(zero.pairs).paired.mean, 0.5, 1.0e-9
      # The filter's own record still shows what it actually traded.
      assert Enum.find(zero.arms, &(&1.label == "B")).sessions_traded == 5
    end

    test "all_arms alignment with a dead arm still warns no_trades" do
      arms = [
        arm("ca", "A", "control", @va),
        arm("tb", "B", "treatment", @vb),
        arm("tc", "C", "treatment", @vc)
      ]

      runs = series(@va, 0.1, 6) ++ series(@vb, 0.2, 6)
      report = Analysis.analyze(exp(arms, %{session_alignment: :all_arms}), runs)

      assert Enum.all?(report.arms, &(&1.sessions == 0))
      assert {:no_trades, "C"} in Enum.map(Health.check(report, arms, nil), &{&1.code, &1.arm})
    end

    test "bonferroni family size counts members that can't be tested yet" do
      arms = [
        arm("ca", "A", "control", @va),
        arm("tb", "B", "treatment", @vb),
        arm("tc", "C", "treatment", @vc)
      ]

      # C never trades; B alone has data. Family is still 2.
      runs = series(@va, 0.1, 10) ++ series(@vb, 0.3, 10)

      report =
        Analysis.analyze(exp(arms, %{min_sessions: 5, multiple_testing: :bonferroni}), runs)

      assert Enum.find(report.pairs, &(&1.treatment == "B")).adjusted_alpha == 0.05
    end

    test "holm blocks an adoption the unadjusted bound would allow" do
      arms = [
        arm("ca", "A", "control", @va),
        arm("tb", "B", "treatment", @vb),
        arm("tc", "C", "treatment", @vc),
        arm("td", "D", "treatment", @vd)
      ]

      # Each treatment: mean +0.30 over a flat control, alternating ±0.6,
      # so the raw one-sided p is about 0.05 (adopts unadjusted at p90)
      # while Holm across three arms pushes it to about 0.15.
      noisy = fn vid ->
        for n <- 0..11, do: run(vid, n, 0.30 + if(rem(n, 2) == 0, do: 0.6, else: -0.6))
      end

      runs = for(n <- 0..11, do: run(@va, n, 0.0)) ++ noisy.(@vb) ++ noisy.(@vc) ++ noisy.(@vd)
      none = Analysis.analyze(exp(arms, %{min_sessions: 5}), runs)
      holm = Analysis.analyze(exp(arms, %{min_sessions: 5, multiple_testing: :holm}), runs)

      b_none = Enum.find(none.pairs, &(&1.treatment == "B"))
      b_holm = Enum.find(holm.pairs, &(&1.treatment == "B"))
      assert b_none.decision_stats.p_one_sided < 0.10
      assert b_none.decision == :adopt
      assert b_holm.holm_p >= 0.10
      assert b_holm.decision == :extend
    end

    test "decision looks: insufficient before the first look, judged on the first L sessions, final look decides" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]
      spec = %{min_sessions: 5, decision_looks: [5, 10]}

      # Strong edge for the first 5 sessions, nothing after.
      early = for n <- 0..4, do: [run(@va, n, 0.0), run(@vb, n, 0.5 + n / 100)]

      flat = fn from, to ->
        for n <- from..to,
            do: [run(@va, n, 0.0), run(@vb, n, if(rem(n, 2) == 0, do: 0.05, else: -0.05))]
      end

      at3 = Analysis.analyze(exp(arms, spec), List.flatten(Enum.take(early, 3)))
      assert hd(at3.pairs).decision == :insufficient
      assert hd(at3.pairs).look.number == 0

      at7 = Analysis.analyze(exp(arms, spec), List.flatten(early ++ flat.(5, 6)))
      p7 = hd(at7.pairs)
      assert p7.look == %{number: 1, sessions: 5, of: 2, final: false}
      # Sessions 6-7 don't move the decision statistic.
      assert p7.decision_stats.n == 5
      assert p7.common_sessions == 7
      # Alpha split across the two planned looks.
      assert p7.adjusted_alpha == 0.05
      assert p7.decision == :adopt

      flat_only = Analysis.analyze(exp(arms, spec), List.flatten(flat.(0, 11)))
      p12 = hd(flat_only.pairs)
      assert p12.look.final
      assert p12.decision in [:no_difference, :drop]
      refute flat_only.unplanned_looks
    end

    test "additional_sessions_needed respects min_sessions and is nil below the minimum effect" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]
      runs = for(n <- 0..3, do: run(@va, n, 0.0)) ++ for(n <- 0..3, do: run(@vb, n, 1.0 + n / 10))

      report = Analysis.analyze(exp(arms, %{min_sessions: 20}), runs)
      assert hd(report.pairs).additional_sessions_needed == 16

      high_bar = Analysis.analyze(exp(arms, %{min_sessions: 2, adopt_min_effect: 5.0}), runs)
      assert hd(high_bar.pairs).additional_sessions_needed == nil
    end

    test "upper-case and raw-binary version ids match arms; unknown ids are counted and warned" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]
      {:ok, raw_b} = Ecto.UUID.dump(@vb)

      runs = [
        run(String.upcase(@va), 0, 0.1),
        run(raw_b, 0, 0.3),
        run("00000000-0000-7000-8000-0000000000ff", 0, 9.9)
      ]

      report = Analysis.analyze(exp(arms), runs)
      assert Enum.map(report.arms, & &1.closes) == [1, 1]
      assert report.unmatched_runs == 1

      assert {:unmatched_runs, nil} in Enum.map(
               Health.check(report, arms, nil),
               &{&1.code, &1.arm}
             )
    end

    test "min_closes counts closes on the common sessions only" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]
      # Control has 20 closes, but only 5 on sessions B also traded.
      runs = series(@va, 0.1, 20) ++ series(@vb, 0.3, 5)
      report = Analysis.analyze(exp(arms, %{min_sessions: 5, min_closes: 10}), runs)
      pair = hd(report.pairs)
      assert {pair.treatment_closes, pair.control_closes} == {5, 5}
      assert pair.decision == :insufficient
    end

    test "a screen is ready once it has candidates and none is pending" do
      done = [
        %Candidate{label: "a", verdict: "passed"},
        %Candidate{label: "b", verdict: "failed"}
      ]

      open = done ++ [%Candidate{label: "c", verdict: "pending"}]

      assert Analysis.analyze(exp([], %{}, %{kind: "screen"}), [], candidates: done).ready
      refute Analysis.analyze(exp([], %{}, %{kind: "screen"}), [], candidates: open).ready
      refute Analysis.analyze(exp([], %{}, %{kind: "screen"}), [], candidates: []).ready
    end
  end

  describe "sessions" do
    test "NaiveDateTime is read as UTC" do
      spec = %AnalysisSpec{session_timezone: "America/New_York"}

      assert Sessions.session_date(
               %{version_id: @va, value: 1, entry_at: ~N[2026-11-03 03:00:00]},
               spec
             ) == ~D[2026-11-02]
    end

    test "bad adapter rows raise with a clear message" do
      spec = %AnalysisSpec{}

      assert_raise ArgumentError, ~r/no :session_date/, fn ->
        Sessions.group([%{version_id: @va, value: 1.0}], spec)
      end

      assert_raise ArgumentError, ~r/must be a number or Decimal/, fn ->
        Sessions.group([%{version_id: @va, value: "1.0", session_date: day(0)}], spec)
      end
    end
  end

  describe "re-review" do
    test ":zero fills per pair, so a grid pair with 3 real sessions stays insufficient" do
      arms = [
        arm("c1", "C1", "control", @va),
        arm("c2", "C2", "control", @vb),
        arm("t1", "T1", "treatment", @vc, %{control_arm_id: "c1"}),
        arm("t2", "T2", "treatment", @vd, %{control_arm_id: "c2"})
      ]

      runs =
        for(n <- 0..2, do: [run(@va, n, 0.0), run(@vc, n, 0.5)]) ++
          for(n <- 0..19, do: [run(@vb, n, 0.0), run(@vd, n, 0.1 + rem(n, 3) / 10)])

      report =
        Analysis.analyze(exp(arms, %{min_sessions: 5, empty_session: :zero}), List.flatten(runs))

      t1 = Enum.find(report.pairs, &(&1.treatment == "T1"))
      assert t1.common_sessions == 3
      assert t1.decision == :insufficient
      refute report.ready
    end

    test "recording a second window through a stale candidate struct keeps the first" do
      {:ok, exp} = TrackExperiment.create_experiment(%{slug: "scr2", title: "s", kind: "screen"})
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, cand} = TrackExperiment.add_candidate(exp, %{label: "X/Y"})

      {:ok, _} = TrackExperiment.record_candidate_result(cand, "screen", %{passed: true})
      {:ok, _} = TrackExperiment.record_candidate_result(cand, "confirm", %{passed: false})

      assert TestRepo.get!(Candidate, cand.id).results == %{
               "screen" => %{"passed" => true},
               "confirm" => %{"passed" => false}
             }
    end

    test "caller adapter_opts can't override the locked spec's" do
      {exp, _, _} = draft(%{analysis_spec: %{min_sessions: 5, adapter_opts: %{churn: "strict"}}})
      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, snap} =
        TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{churn: "loose", extra: 1}])

      assert snap.report["adapter_opts"]["churn"] == "strict"
      assert snap.report["adapter_opts"]["extra"] == 1
    end

    test "min_closes at a look counts only that look's sessions" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]
      spec = %{min_sessions: 5, decision_looks: [10, 20], min_closes: 15}
      runs = for n <- 0..14, do: [run(@va, n, 0.0), run(@vb, n, 0.3 + rem(n, 3) / 10)]
      pair = hd(Analysis.analyze(exp(arms, spec), List.flatten(runs)).pairs)

      assert pair.look.number == 1
      assert pair.decision_closes == %{treatment_closes: 10, control_closes: 10}
      assert pair.decision == :insufficient
    end

    test "max_sessions without looks caps the decision data" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]

      runs =
        for n <- 0..39,
            do: [run(@va, n, 0.0), run(@vb, n, if(n < 20, do: rem(n, 2) / 10 - 0.05, else: 1.0))]

      pair =
        hd(
          Analysis.analyze(exp(arms, %{min_sessions: 5, max_sessions: 20}), List.flatten(runs)).pairs
        )

      assert pair.decision_stats.n == 20
      assert pair.decision in [:no_difference, :drop]
      assert pair.additional_sessions_needed == nil
    end

    test "additional_sessions_needed is nil once the final look has decided" do
      arms = [arm("ca", "A", "control", @va), arm("tb", "B", "treatment", @vb)]

      runs =
        for n <- 0..29,
            do: [run(@va, n, 0.0), run(@vb, n, 0.02 + if(rem(n, 2) == 0, do: 0.5, else: -0.5))]

      pair =
        hd(
          Analysis.analyze(
            exp(arms, %{min_sessions: 5, decision_looks: [10, 20]}),
            List.flatten(runs)
          ).pairs
        )

      assert pair.look.final
      assert pair.additional_sessions_needed == nil
    end

    test "the decision family is the groups plus ungrouped pairs; members are informational" do
      arms = [
        arm("ca", "A", "control", @va),
        arm("tb", "B", "treatment", @vb, %{group: "g"}),
        arm("tc", "C", "treatment", @vc, %{group: "g"}),
        arm("td", "D", "treatment", @vd)
      ]

      runs =
        series(@va, 0.1, 10) ++
          series(@vb, 0.3, 10) ++ series(@vc, 0.3, 10) ++ series(@vd, 0.3, 10)

      report =
        Analysis.analyze(exp(arms, %{min_sessions: 5, multiple_testing: :bonferroni}), runs)

      assert hd(report.groups).adjusted_alpha == 0.05
      d = Enum.find(report.pairs, &(&1.treatment == "D"))
      assert d.adjusted_alpha == 0.05
      refute Map.get(d, :informational)
      assert Enum.find(report.pairs, &(&1.treatment == "B")).informational
      assert Enum.map(report.pairs, & &1.treatment) == ["B", "C", "D"]
    end

    test "a draft can't be given a nil analysis spec; nil tags are fine" do
      {exp, _, _} = draft()
      assert {:error, cs} = TrackExperiment.update_experiment(exp, %{analysis_spec: nil})
      assert errors_on(cs).analysis_spec

      assert {:ok, _} =
               TrackExperiment.create_experiment(%{
                 slug: "no-tags",
                 title: "t",
                 kind: "observational",
                 tags: nil
               })
    end

    test "removing an arm twice returns an error" do
      {exp, _, _} = draft()
      {:ok, c} = TrackExperiment.add_arm(exp, %{label: "C", role: "treatment", control: "A"})
      {:ok, _} = TrackExperiment.remove_arm(exp, c)
      assert {:error, :not_found} = TrackExperiment.remove_arm(exp, c)
    end
  end

  describe "integration gaps (trading_options_sim)" do
    test "preview_attrs reads out unsaved attrs and writes nothing" do
      {a, b} = {uuid(), uuid()}

      attrs = %{
        slug: "dry-run",
        title: "t",
        kind: "paired_ab",
        compare_from: day(0),
        analysis_spec: %{min_sessions: 5},
        arms: [
          %{label: "A", role: "control", strategy_version_id: a},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b}
        ]
      }

      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)
      assert {:ok, report} = TrackExperiment.preview_attrs(attrs, runs_opts(runs))
      assert [%{treatment: "B", control: "A", common_sessions: 6}] = report.pairs
      assert TrackExperiment.get_experiment("dry-run") == nil

      bad = put_in(attrs, [:arms, Access.at(1), :control], "Z")
      assert {:error, {:unknown_control_label, "Z"}} = TrackExperiment.preview_attrs(bad, @opts)

      assert {:error, %Ecto.Changeset{}} =
               TrackExperiment.preview_attrs(%{attrs | kind: "nope"}, @opts)
    end

    test "preview_attrs counts a screen's candidates and rejects bad ones" do
      attrs = %{
        slug: "screen-dry-run",
        title: "t",
        kind: "screen",
        candidates: [%{label: "ORLY/AZO", symbols: ["ORLY", "AZO"]}, %{label: "PLD/PSA"}]
      }

      assert {:ok, report} = TrackExperiment.preview_attrs(attrs, @opts)
      assert %{candidates: 2, pending: 2} = report.screen
      refute report.ready
      assert TrackExperiment.get_experiment("screen-dry-run") == nil

      # The same errors create_experiment/2 returns, so a caller handles one shape.
      assert {:error, cs} =
               TrackExperiment.preview_attrs(
                 %{attrs | candidates: attrs.candidates ++ [%{label: "PLD/PSA"}]},
                 @opts
               )

      assert "is already a candidate in this experiment" in errors_on(cs).label

      assert {:error, %Ecto.Changeset{}} =
               TrackExperiment.preview_attrs(%{attrs | candidates: [%{symbols: ["X"]}]}, @opts)

      assert {:error, cs} =
               TrackExperiment.preview_attrs(
                 %{attrs | candidates: [%{label: "A/B", verdict: "passed"}]},
                 @opts
               )

      assert errors_on(cs).verdict

      assert {:error, {:candidates_only_for_screens, "paired_ab"}} =
               TrackExperiment.preview_attrs(%{attrs | kind: "paired_ab"}, @opts)

      assert {:ok, %{screen: %{candidates: 0}}} =
               TrackExperiment.preview_attrs(%{attrs | candidates: nil}, @opts)
    end

    test "start refuses a spec the adapter can't read out" do
      {exp, _, _} = draft(%{analysis_spec: %{min_sessions: 5, metric: "sharpe"}})

      assert {:error, {:unsupported_spec, {:unsupported_metric, "sharpe"}}} =
               TrackExperiment.start(exp, @opts)

      assert TrackExperiment.get_experiment!(exp.id).status == "draft"
    end

    test "start refuses an arm whose version is retired, deleted or missing" do
      {exp, a, b} = draft()
      put_version_states(%{a => %{active?: true}, b => %{retired?: true}})
      assert {:error, {:arm_unavailable, "B", :retired}} = TrackExperiment.start(exp, @opts)

      put_version_states(%{a => %{active?: true}})
      assert {:error, {:arm_unavailable, "B", :missing}} = TrackExperiment.start(exp, @opts)

      # Inactive (not yet activated) is fine.
      put_version_states(%{a => %{active?: false}, b => %{active?: false}})
      assert {:ok, %{status: "running"}} = TrackExperiment.start(exp, @opts)
    end

    test "a compare_from on or before the start date is flagged retrospective" do
      {exp, _, _} = draft(%{compare_from: ~D[2026-11-27]})
      {:ok, exp} = TrackExperiment.start(exp, @opts ++ [today: ~D[2026-11-29]])
      [event | _] = TrackExperiment.list_events(exp)
      assert event.kind == "started"
      assert event.data == %{"retrospective" => true, "days_before_start" => 3}

      {fwd, _, _} = draft(%{compare_from: ~D[2026-12-01]})
      {:ok, fwd} = TrackExperiment.start(fwd, @opts ++ [today: ~D[2026-11-29]])
      assert hd(TrackExperiment.list_events(fwd)).data == %{"retrospective" => false}
    end

    test "amend needs a running or ready experiment; note works in any status" do
      {exp, _, _} = draft()
      assert {:error, {:bad_status, "draft"}} = TrackExperiment.amend(exp, "x")
      assert {:ok, _} = TrackExperiment.note(exp, "draft note")

      {:ok, exp} = TrackExperiment.start(exp)
      assert {:ok, _} = TrackExperiment.amend(exp, "contract drift on B")
      {:ok, exp} = TrackExperiment.conclude(exp, %{outcome: "dropped"})
      assert {:error, {:bad_status, "concluded"}} = TrackExperiment.amend(exp, "late")
      assert {:ok, _} = TrackExperiment.note(exp, "post-mortem")
    end

    test "slugs can't look like UUIDs" do
      assert {:error, cs} =
               TrackExperiment.create_experiment(%{
                 slug: uuid(),
                 title: "t",
                 kind: "observational"
               })

      assert errors_on(cs).slug
    end

    test "until defaults to the last closed session in the spec's timezone" do
      {exp, _, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)
      base = [outcomes: TrackExperiment.FakeOutcomes]

      # 16:00 New York (before the 16:15 close) → yesterday; 16:30 → today.
      {:ok, before} = TrackExperiment.preview(exp, base ++ [now: ~U[2026-12-02 21:00:00Z]])
      {:ok, aft} = TrackExperiment.preview(exp, base ++ [now: ~U[2026-12-02 21:30:00Z]])
      assert before.window.until == ~D[2026-12-01]
      assert aft.window.until == ~D[2026-12-02]

      {:ok, explicit} = TrackExperiment.preview(exp, base ++ [until: ~D[2026-12-10]])
      assert explicit.window.until == ~D[2026-12-10]
    end
  end

  describe "16-byte slugs (options-sim report)" do
    test "a 16-character slug is valid and found by slug, not mistaken for a raw UUID" do
      slug = "lcr-aborted-3714"
      assert byte_size(slug) == 16

      {:ok, exp} =
        TrackExperiment.create_experiment(%{slug: slug, title: "t", kind: "observational"})

      assert TrackExperiment.get_experiment(slug).id == exp.id
      assert TrackExperiment.get_experiment(exp.id).slug == slug
      assert TrackExperiment.get_experiment(String.upcase(exp.id)).slug == slug
    end

    test "only the 36-character UUID text form is UUID-shaped" do
      alias TrackExperiment.Schemas.Experiment
      assert Experiment.uuid_string?(uuid())
      assert Experiment.uuid_string?(String.upcase(uuid()))
      refute Experiment.uuid_string?("lcr-aborted-3714")
      refute Experiment.uuid_string?(:binary.copy(<<0>>, 16))
      refute Experiment.uuid_string?(nil)
    end
  end
end
