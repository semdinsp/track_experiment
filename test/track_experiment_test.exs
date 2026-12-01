defmodule TrackExperimentTest do
  use TrackExperiment.DataCase, async: true

  alias TrackExperiment.Schemas.Experiment

  # Test sessions are dated from 2026-11-30, so pin the window's end
  # instead of the default "yesterday in the session timezone".
  @opts [outcomes: TrackExperiment.FakeOutcomes, until: ~D[2030-01-01]]

  defp day(n), do: Date.add(~D[2026-11-30], n)

  defp series(vid, base, sessions) do
    for n <- 0..(sessions - 1),
        do: %{
          version_id: vid,
          session_date: day(n),
          value: base + rem(n * 7, 5) / 100,
          exit_reason: "rule"
        }
  end

  defp draft(attrs \\ %{}) do
    {a, b} = {uuid(), uuid()}

    {:ok, exp} =
      TrackExperiment.create_experiment(
        Map.merge(
          %{
            slug: "stop-ab-#{System.unique_integer([:positive])}",
            title: "Stop A/B",
            kind: "paired_ab",
            objective: "Find a better stop",
            hypothesis: "A wider stop raises session R",
            compare_from: day(0),
            analysis_spec: %{min_sessions: 5},
            tags: ["stops", "83e0"],
            arms: [
              %{label: "A", role: "control", strategy_version_id: a},
              %{
                label: "B",
                role: "treatment",
                control: "A",
                strategy_version_id: b,
                change_description: "SL50"
              }
            ]
          },
          attrs
        )
      )

    {exp, a, b}
  end

  describe "create" do
    test "creates a draft with arms, control by label, tags and a created event" do
      {exp, a, b} = draft()

      assert exp.status == "draft"
      assert exp.analysis_spec.min_sessions == 5
      assert Enum.map(exp.tags, & &1.name) |> Enum.sort() == ["83e0", "stops"]

      [ctrl, trt] = exp.arms
      assert {ctrl.label, ctrl.strategy_version_id} == {"A", a}
      assert {trt.label, trt.strategy_version_id, trt.control_arm_id} == {"B", b, ctrl.id}

      assert [%{kind: "created"}] = TrackExperiment.list_events(exp)
    end

    test "unknown control label fails the whole create" do
      assert {:error, {:unknown_control_label, "Z"}} =
               TrackExperiment.create_experiment(%{
                 slug: "bad",
                 title: "x",
                 kind: "paired_ab",
                 arms: [%{label: "B", role: "treatment", control: "Z"}]
               })

      assert TrackExperiment.get_experiment("bad") == nil
    end

    test "validates slug, kind and spec" do
      assert {:error, cs} =
               TrackExperiment.create_experiment(%{
                 slug: "has space",
                 title: "x",
                 kind: "nope",
                 analysis_spec: %{min_sessions: 1, session_timezone: "Mars/Olympus"}
               })

      errors = errors_on(cs)
      assert errors.slug
      assert errors.kind
      assert errors.analysis_spec.min_sessions
      assert errors.analysis_spec.session_timezone
    end

    test "slug is unique" do
      {exp, _, _} = draft()

      assert {:error, cs} =
               TrackExperiment.create_experiment(%{
                 slug: exp.slug,
                 title: "y",
                 kind: "observational"
               })

      assert errors_on(cs).slug
    end
  end

  describe "pre-registration lock" do
    test "drafts are editable, started experiments reject locked fields" do
      {exp, _, _} = draft()

      assert {:ok, exp} =
               TrackExperiment.update_experiment(exp, %{
                 hypothesis: "revised",
                 analysis_spec: %{min_sessions: 8}
               })

      assert exp.analysis_spec.min_sessions == 8

      {:ok, exp} = TrackExperiment.start(exp, actor: "claude")
      assert exp.status == "running"
      assert exp.started_at

      assert {:error, cs} =
               TrackExperiment.update_experiment(exp, %{hypothesis: "moved goalposts"})

      assert errors_on(cs).hypothesis == ["is locked once the experiment has started"]

      assert {:error, cs} =
               TrackExperiment.update_experiment(exp, %{analysis_spec: %{min_sessions: 3}})

      assert errors_on(cs).analysis_spec

      assert {:ok, exp} = TrackExperiment.update_experiment(exp, %{notes: "fine", tags: ["x"]})
      assert exp.notes == "fine"
      assert Enum.map(exp.tags, & &1.name) == ["x"]
    end

    test "arms can't be added or removed after start" do
      {exp, _, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)

      assert {:error, {:bad_status, "running"}} =
               TrackExperiment.add_arm(exp, %{label: "C", role: "treatment"})

      assert {:error, {:bad_status, "running"}} = TrackExperiment.remove_arm(exp, hd(exp.arms))
    end

    test "amendments are recorded as events without changing the record" do
      {exp, _, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, _} =
        TrackExperiment.amend(exp, "B resolved to a different contract from 12-16",
          actor: "claude"
        )

      assert TrackExperiment.get_experiment!(exp.id).hypothesis == exp.hypothesis
      assert [%{kind: "amendment", actor: "claude"} | _] = TrackExperiment.list_events(exp)
    end
  end

  describe "start" do
    test "requires a control and a treatment with versions" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "solo",
          title: "t",
          kind: "paired_ab",
          arms: [%{label: "A", role: "control", strategy_version_id: uuid()}]
        })

      assert {:error, :no_treatment_arm} = TrackExperiment.start(exp)

      {:ok, _} = TrackExperiment.add_arm(exp, %{label: "B", role: "treatment", control: "A"})
      assert {:error, :arm_without_version} = TrackExperiment.start(exp)
    end

    test "defaults compare_from to the next session date, so start-day runs never count" do
      {exp, _, _} = draft(%{compare_from: nil})
      {:ok, exp} = TrackExperiment.start(exp, today: ~D[2026-12-01])
      assert exp.compare_from == ~D[2026-12-02]
    end

    test "screens can start without arms" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "screen-1",
          title: "New pairs XXVI",
          kind: "screen"
        })

      assert {:ok, %{status: "running"}} = TrackExperiment.start(exp)
    end

    test "add_arm rejects a control_arm_id from another experiment" do
      {other, _, _} = draft()
      {:ok, exp} = TrackExperiment.create_experiment(%{slug: "x1", title: "t", kind: "paired_ab"})

      assert {:error, cs} =
               TrackExperiment.add_arm(exp, %{
                 label: "B",
                 role: "treatment",
                 control_arm_id: hd(other.arms).id
               })

      assert errors_on(cs).control_arm_id
    end
  end

  describe "snapshot" do
    test "stores an immutable readout and moves running → ready when floors are met" do
      {exp, a, b} = draft()
      {:ok, exp} = TrackExperiment.start(exp)

      runs = series(a, 0.1, 3) ++ series(b, 0.3, 3)
      {:ok, s1} = TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])
      refute s1.ready
      assert TrackExperiment.get_experiment!(exp.id).status == "running"

      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)
      {:ok, s2} = TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])
      assert s2.ready
      assert s2.sessions == 6
      assert [%{"decision" => "adopt", "treatment" => "B"}] = s2.report["pairs"]

      exp = TrackExperiment.get_experiment!(exp.id)
      assert exp.status == "ready"
      assert exp.ready_at

      assert [latest, _] = TrackExperiment.list_snapshots(exp)
      assert latest.id == s2.id
      assert TrackExperiment.latest_snapshot(exp).report == s2.report
      assert Enum.any?(TrackExperiment.list_events(exp), &(&1.kind == "ready"))
    end

    test "preview computes without storing" do
      {exp, a, b} = draft()

      {:ok, report} =
        TrackExperiment.preview(
          exp,
          @opts ++ [adapter_opts: %{runs: series(a, 0.1, 6) ++ series(b, 0.3, 6)}]
        )

      assert report.ready
      assert TrackExperiment.list_snapshots(exp) == []
    end

    test "health warnings are stored and logged, including role conflicts" do
      {exp1, a, b} = draft()
      {:ok, _} = TrackExperiment.start(exp1)

      # Second experiment uses exp1's control (A) as its treatment.
      {:ok, exp2} =
        TrackExperiment.create_experiment(%{
          slug: "dir30",
          title: "Direction gate",
          kind: "paired_ab",
          arms: [
            %{label: "ctl", role: "control", strategy_version_id: uuid()},
            %{label: "gate", role: "treatment", control: "ctl", strategy_version_id: a}
          ]
        })

      {:ok, exp2} = TrackExperiment.start(exp2)

      put_version_states(%{a => %{active?: true}, b => %{retired?: true}})

      {:ok, snap} =
        TrackExperiment.snapshot(exp1, @opts ++ [adapter_opts: %{runs: series(a, 0.1, 4)}])

      codes = Enum.map(snap.report["health"], &{&1["code"], &1["arm"]})
      assert {"arm_inactive", "B"} in codes
      assert {"no_trades", "B"} in codes
      assert {"role_conflict", "A"} in codes

      assert Enum.any?(TrackExperiment.list_events(exp1), &(&1.kind == "health"))
      assert exp2.status == "running"
    end
  end

  describe "conclusion" do
    test "propose does not change status; conclude needs an outcome and records the learning" do
      {exp, _, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, exp} =
        TrackExperiment.propose_conclusion(exp, %{outcome: "dropped", conclusion: "B worse"},
          actor: "claude"
        )

      assert exp.status == "running"
      assert {exp.proposed_outcome, exp.proposed_by} == {"dropped", "claude"}

      assert {:error, cs} = TrackExperiment.conclude(exp, %{conclusion: "?"})
      assert errors_on(cs).outcome

      decision = %{outcome: "dropped", conclusion: "B worse", learning: "Keep SL10"}
      {:ok, exp} = TrackExperiment.conclude(exp, decision, actor: "user")

      assert exp.status == "concluded"
      assert exp.concluded_by == "user"
      assert [%{learning: "Keep SL10"}] = TrackExperiment.learnings()

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.conclude(exp, %{outcome: "adopted"})

      assert {:error, {:bad_status, "concluded"}} =
               TrackExperiment.propose_conclusion(exp, %{outcome: "adopted"})
    end

    test "abort releases protection" do
      {exp, a, _} = draft()
      {:ok, exp} = TrackExperiment.start(exp)
      assert TrackExperiment.protected?(a)
      {:ok, exp} = TrackExperiment.abort(exp, "arm B slug typo", actor: "user")
      assert exp.status == "aborted"
      refute TrackExperiment.protected?(a)
    end
  end

  describe "protection and lookups" do
    test "only running/ready experiments protect their versions" do
      {draft_exp, da, _} = draft()
      {running, ra, rb} = draft()
      {:ok, _} = TrackExperiment.start(running)

      protected = TrackExperiment.protected_version_ids()
      assert MapSet.member?(protected, ra) and MapSet.member?(protected, rb)
      refute MapSet.member?(protected, da)

      assert [%{experiment: %Experiment{id: id}, arm: %{label: "A"}}] =
               TrackExperiment.experiments_for_version(da)

      assert id == draft_exp.id
    end

    test "list filters and status counts" do
      {e1, _, _} = draft(%{title: "Cooldown test", tags: ["cooldown"]})
      {e2, _, _} = draft(%{title: "Stop ladder"})
      {:ok, _} = TrackExperiment.start(e2)

      assert [%{id: id}] = TrackExperiment.list_experiments(tag: "cooldown")
      assert id == e1.id
      assert [%{id: ^id}] = TrackExperiment.list_experiments(search: "cooldown")
      assert [%{status: "running"}] = TrackExperiment.list_experiments(status: "running")
      assert length(TrackExperiment.list_experiments(status: ["draft", "running"])) == 2
      assert TrackExperiment.status_counts() == %{"draft" => 1, "running" => 1}
    end

    test "search escapes LIKE wildcards" do
      draft(%{title: "100% exits"})
      draft(%{title: "1000 exits"})
      assert [%{title: "100% exits"}] = TrackExperiment.list_experiments(search: "100%")
    end

    test "lineage via parent_experiment_id" do
      {parent, _, _} = draft()
      {child, _, _} = draft(%{parent_experiment_id: parent.id, title: "Follow-up"})
      assert [%{id: id}] = TrackExperiment.children(parent)
      assert id == child.id
    end
  end

  describe "import" do
    test "records a past concluded experiment with arms, marked imported" do
      {:ok, exp} =
        TrackExperiment.import_experiment(%{
          slug: "ab-open30-2026-10-14",
          title: "Entry delay 30 min",
          kind: "randomized_split",
          status: "concluded",
          outcome: "dropped",
          conclusion: "Fork worse: ΔR −0.028, sign p .011",
          learning: "Don't delay entries 30 minutes",
          started_at: ~U[2026-10-14 13:30:00Z],
          concluded_at: ~U[2026-11-06 21:00:00Z],
          source_ref: "trading_system EXPERIMENT_RESULT.md",
          arms: [
            %{label: "control", role: "control", strategy_version_id: uuid()},
            %{
              label: "delay30",
              role: "treatment",
              control: "control",
              strategy_version_id: uuid()
            }
          ]
        })

      assert exp.imported
      assert exp.status == "concluded"
      assert length(exp.arms) == 2

      assert [%{kind: "imported", message: "trading_system EXPERIMENT_RESULT.md"}] =
               TrackExperiment.list_events(exp)

      # Imported concluded experiments don't protect their versions.
      assert TrackExperiment.protected_version_ids() == MapSet.new()
    end

    test "an imported concluded experiment still needs an outcome" do
      assert {:error, cs} =
               TrackExperiment.import_experiment(%{
                 slug: "x",
                 title: "x",
                 kind: "observational",
                 status: "concluded"
               })

      assert errors_on(cs).outcome
    end
  end

  describe "screens" do
    test "candidates with per-window results feed the luck count" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "new-pairs-xxvi",
          title: "New pairs XXVI",
          kind: "screen"
        })

      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, c1} =
        TrackExperiment.add_candidate(exp, %{
          label: "ORLY/AZO",
          symbols: ["ORLY", "AZO"],
          group: "consumer"
        })

      {:ok, c2} =
        TrackExperiment.add_candidate(exp, %{
          label: "PLD/PSA",
          symbols: ["PLD", "PSA"],
          group: "reit"
        })

      assert {:error, _} = TrackExperiment.add_candidate(exp, %{label: "ORLY/AZO"})

      {:ok, c1} =
        TrackExperiment.record_candidate_result(c1, "screen", %{passed: true, lcb95: 0.12})

      {:ok, c1} =
        TrackExperiment.record_candidate_result(c1, "confirm", %{passed: true}, %{
          verdict: "passed"
        })

      {:ok, _} =
        TrackExperiment.record_candidate_result(c2, "screen", %{passed: false}, %{
          verdict: "failed"
        })

      assert c1.results == %{
               "screen" => %{"passed" => true, "lcb95" => 0.12},
               "confirm" => %{"passed" => true}
             }

      {:ok, snap} = TrackExperiment.snapshot(exp, @opts)
      assert snap.report["screen"]["luck"]["passed"] == 1
      assert snap.report["screen"]["luck"]["n"] == 2
    end
  end

  describe "create with candidates" do
    test "a screen's candidates are stored with the draft" do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "new-pairs-xxvi-2026-11-30",
          title: "New pairs XXVI",
          kind: "screen",
          candidates: [
            %{label: "ORLY/AZO", symbols: ["ORLY", "AZO"], group: "consumer"},
            %{"label" => "PLD/PSA", "symbols" => ["PLD", "PSA"], "group" => "reit"}
          ]
        })

      assert exp.status == "draft"
      assert exp.candidates |> Enum.map(& &1.label) |> Enum.sort() == ["ORLY/AZO", "PLD/PSA"]
      assert Enum.all?(exp.candidates, &(&1.verdict == "pending"))

      # They count once the screen runs: two pending candidates, not zero.
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, snap} = TrackExperiment.snapshot(exp, @opts)
      assert snap.report["screen"]["candidates"] == 2
      assert snap.report["screen"]["pending"] == 2
    end

    test "an invalid, duplicate or pre-judged candidate writes nothing" do
      for candidates <- [
            [%{label: "A/B"}, %{symbols: ["C"]}],
            [%{label: "A/B"}, %{label: "A/B"}],
            [%{label: "A/B", verdict: "passed"}],
            [%{label: "A/B", results: %{screen: %{passed: true}}}],
            [%{label: "A/B", strategy_version_id: uuid()}]
          ] do
        assert {:error, %Ecto.Changeset{}} =
                 TrackExperiment.create_experiment(%{
                   slug: "bad-screen",
                   title: "t",
                   kind: "screen",
                   candidates: candidates
                 })

        assert TrackExperiment.get_experiment("bad-screen") == nil
      end
    end
  end

  describe "candidates outside a screen" do
    test "create_experiment and add_candidate refuse them on other kinds" do
      assert {:error, {:candidates_only_for_screens, "observational"}} =
               TrackExperiment.create_experiment(%{
                 slug: "obs",
                 title: "t",
                 kind: "observational",
                 candidates: [%{label: "A/B"}]
               })

      assert TrackExperiment.get_experiment("obs") == nil

      {:ok, exp} =
        TrackExperiment.create_experiment(%{slug: "obs", title: "t", kind: "observational"})

      assert {:error, {:candidates_only_for_screens, "observational"}} =
               TrackExperiment.add_candidate(exp, %{label: "A/B"})
    end

    test "a screen takes an explicit nil, and refuses a non-list" do
      assert {:ok, %{candidates: []}} =
               TrackExperiment.create_experiment(%{
                 slug: "s1",
                 title: "t",
                 kind: "screen",
                 candidates: nil
               })

      assert {:error, {:invalid_candidates, _}} =
               TrackExperiment.create_experiment(%{
                 slug: "s2",
                 title: "t",
                 kind: "screen",
                 candidates: %{label: "A/B"}
               })
    end

    test "add_candidate takes registration fields only" do
      {:ok, exp} = TrackExperiment.create_experiment(%{slug: "s", title: "t", kind: "screen"})

      assert {:error, cs} = TrackExperiment.add_candidate(exp, %{label: "A/B", verdict: "passed"})
      assert errors_on(cs).verdict
      assert {:ok, %{verdict: "pending"}} = TrackExperiment.add_candidate(exp, %{label: "A/B"})
    end
  end

  describe "import with candidates" do
    test "a finished screen imports already concluded, with its candidates and luck count" do
      {:ok, exp} =
        TrackExperiment.import_experiment(%{
          slug: "new-pairs-screens-2026-11",
          title: "New pairs screens (Nov)",
          kind: "screen",
          status: "concluded",
          outcome: "adopted",
          learning: "Industrials/materials pass most often",
          candidates: [
            %{
              label: "ORLY/AZO",
              symbols: ["ORLY", "AZO"],
              group: "consumer",
              verdict: "passed",
              results: %{screen: %{passed: true, lcb95: 0.12}, confirm: %{passed: true}}
            },
            %{
              label: "PLD/PSA",
              symbols: ["PLD", "PSA"],
              group: "reit",
              verdict: "failed",
              results: %{"screen" => %{"passed" => false}}
            }
          ]
        })

      assert exp.status == "concluded" and exp.imported
      assert Enum.map(exp.candidates, & &1.label) == ["ORLY/AZO", "PLD/PSA"]
      [orly | _] = exp.candidates

      assert orly.results == %{
               "screen" => %{"passed" => true, "lcb95" => 0.12},
               "confirm" => %{"passed" => true}
             }

      {:ok, report} = TrackExperiment.preview(exp, @opts)
      assert report.screen.luck.passed == 1 and report.screen.luck.n == 2
      assert report.ready
    end

    test "an invalid candidate rolls the whole import back" do
      assert {:error, %Ecto.Changeset{}} =
               TrackExperiment.import_experiment(%{
                 slug: "bad-screen",
                 title: "t",
                 kind: "screen",
                 status: "concluded",
                 outcome: "dropped",
                 candidates: [%{label: "A/B", verdict: "maybe"}]
               })

      assert TrackExperiment.get_experiment("bad-screen") == nil
    end
  end
end
