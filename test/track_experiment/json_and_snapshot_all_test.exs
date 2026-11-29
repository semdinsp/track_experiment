defmodule TrackExperiment.JsonAndSnapshotAllTest do
  use TrackExperiment.DataCase, async: true

  alias TrackExperiment.Json

  @opts [outcomes: TrackExperiment.FakeOutcomes, until: ~D[2030-01-01]]

  defp day(n), do: Date.add(~D[2026-11-30], n)

  defp series(vid, base, sessions) do
    for n <- 0..(sessions - 1),
        do: %{version_id: vid, session_date: day(n), value: base + rem(n * 7, 5) / 100}
  end

  defp experiment(slug) do
    {a, b} = {uuid(), uuid()}

    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: slug,
        title: "T #{slug}",
        kind: "paired_ab",
        compare_from: day(0),
        analysis_spec: %{min_sessions: 5},
        tags: ["stops"],
        arms: [
          %{label: "A", role: "control", strategy_version_id: a},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b}
        ]
      })

    {exp, a, b}
  end

  describe "Json" do
    test "experiment/2 is JSON-encodable, names controls by label, includes latest" do
      {exp, a, _} = experiment("json-1")
      {:ok, exp} = TrackExperiment.start(exp)
      latest = TrackExperiment.latest_snapshot_summaries([exp.id])[exp.id]

      j = Json.experiment(exp, latest: latest)
      assert {:ok, _} = Jason.encode(j)
      assert j.compare_from == "2026-11-30"
      assert is_binary(j.started_at)
      assert j.tags == ["stops"]
      assert j.analysis_spec.min_sessions == 5
      refute Map.has_key?(j.analysis_spec, :__meta__)

      [ctrl, trt] = j.arms
      assert {ctrl.label, ctrl.role, ctrl.strategy_version_id} == {"A", "control", a}
      assert {trt.label, trt.control} == {"B", "A"}
      assert j.latest_snapshot == nil
    end

    test "unloaded associations become empty lists or nil" do
      {exp, _, _} = experiment("json-2")
      bare = TestRepo.get!(TrackExperiment.Schemas.Experiment, exp.id)
      j = Json.experiment(bare)
      assert {j.arms, j.tags, j.candidates} == {[], [], []}
      assert {:ok, _} = Jason.encode(j)
    end

    test "events, snapshots and preview reports are JSON-safe" do
      {exp, a, b} = experiment("json-3")
      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, snap} =
        TrackExperiment.snapshot(
          exp,
          @opts ++ [adapter_opts: %{runs: series(a, 0.1, 6) ++ series(b, 0.3, 6)}]
        )

      assert %{ready: true, sessions: 6, report: %{"pairs" => [_]}} = Json.snapshot(snap)
      refute Map.has_key?(Json.snapshot(snap, report: false), :report)

      [ev | _] = TrackExperiment.list_events(exp)
      assert {:ok, _} = ev |> Json.event() |> Jason.encode()

      {:ok, preview} =
        TrackExperiment.preview(exp, @opts ++ [adapter_opts: %{runs: series(a, 0.1, 6)}])

      assert {:ok, _} = preview |> Json.safe() |> Jason.encode()
    end

    test "safe/1 handles the awkward cases" do
      assert Json.safe(%{{:a, 1} => Decimal.new("1.50"), 3 => {1, ~D[2026-01-02]}}) ==
               %{"{:a, 1}" => "1.50", "3" => [1, "2026-01-02"]}

      assert Json.safe(MapSet.new([1])) == [1]
      assert is_binary(Json.safe(self()))
    end
  end

  describe "snapshot_all/1" do
    test "snapshots every running/ready experiment, skips drafts and ended ones" do
      {r1, a, b} = experiment("all-1")
      {:ok, _} = TrackExperiment.start(r1)
      {r2, _, _} = experiment("all-2")
      {:ok, _} = TrackExperiment.start(r2)
      experiment("all-draft")
      {done, _, _} = experiment("all-done")
      {:ok, done} = TrackExperiment.start(done)
      {:ok, _} = TrackExperiment.conclude(done, %{outcome: "dropped"})

      result =
        TrackExperiment.snapshot_all(
          @opts ++ [adapter_opts: %{runs: series(a, 0.1, 6) ++ series(b, 0.3, 6)}]
        )

      assert Enum.sort(result.ok) == ["all-1", "all-2"]
      assert result.skipped == [] and result.failed == []
      assert length(TrackExperiment.list_snapshots(r1)) == 1
      assert TrackExperiment.list_snapshots(done) == []
    end

    test "one failing experiment doesn't stop the others; concurrent ones count as skipped" do
      {ok_exp, _, _} = experiment("all-ok")
      {:ok, _} = TrackExperiment.start(ok_exp)
      {busy, _, _} = experiment("all-busy")
      {:ok, busy} = TrackExperiment.start(busy)

      # Another snapshot of `busy` landed while this round was computing.
      TestRepo.insert!(%TrackExperiment.Schemas.Snapshot{
        experiment_id: busy.id,
        computed_at: DateTime.add(DateTime.utc_now(), 5, :second),
        report: %{}
      })

      result = TrackExperiment.snapshot_all(@opts)
      assert result.ok == ["all-ok"]
      assert result.skipped == [{"all-busy", :snapshot_in_progress}]

      # An adapter that raises is a failure, not a crash.
      raising =
        TrackExperiment.snapshot_all(Keyword.put(@opts, :outcomes, __MODULE__.RaisingOutcomes))

      assert raising.ok == []
      assert [{_, {:raised, "adapter down"}} | _] = raising.failed
    end
  end

  defmodule RaisingOutcomes do
    @behaviour TrackExperiment.Outcomes
    @impl true
    def runs(_ids, _spec, _opts), do: raise("adapter down")
  end
end
