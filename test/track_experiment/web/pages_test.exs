defmodule TrackExperiment.Web.PagesTest do
  use TrackExperiment.ConnCase, async: false

  @adapter TrackExperiment.FakeOutcomes
  @opts [outcomes: @adapter, until: ~D[2030-01-01]]

  defp day(n), do: Date.add(~D[2026-11-30], n)

  defp series(vid, base, sessions) do
    for n <- 0..(sessions - 1),
        do: %{version_id: vid, session_date: day(n), value: base + rem(n * 7, 5) / 100}
  end

  defp experiment(attrs \\ %{}) do
    {a, b} = {uuid(), uuid()}

    {:ok, exp} =
      TrackExperiment.create_experiment(
        Map.merge(
          %{
            slug: "ui-#{System.unique_integer([:positive])}",
            title: "Stop sizing A/B",
            kind: "paired_ab",
            objective: "Find a better stop",
            hypothesis: "A wider stop raises session R",
            compare_from: day(0),
            analysis_spec: %{min_sessions: 5, decision_looks: [5, 10]},
            tags: ["stops"],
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

  defp running_with_snapshots(n_snapshots) do
    {exp, a, b} = experiment()
    {:ok, exp} = TrackExperiment.start(exp)

    for k <- 1..n_snapshots do
      runs = series(a, 0.1, 3 * k) ++ series(b, 0.3, 3 * k)
      {:ok, _} = TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])
    end

    {TrackExperiment.get_experiment!(exp.id), a, b}
  end

  # Make the configured adapter the fake for UI-triggered readouts.
  defp with_adapter(_ctx) do
    Application.put_env(:track_experiment, :outcomes, @adapter)
    on_exit(fn -> Application.delete_env(:track_experiment, :outcomes) end)
    :ok
  end

  describe "index" do
    test "lists experiments inside the host layout, with status tabs and counts", %{conn: conn} do
      {draft, _, _} = experiment(%{title: "Cooldown draft"})
      {running, _, _} = running_with_snapshots(1)

      {:ok, view, html} = live(conn, "/experiments")
      assert html =~ ~s(id="host-layout")
      assert has_element?(view, "a[href='/experiments/#{draft.slug}']", "Cooldown draft")
      assert has_element?(view, "a[href='/experiments/#{running.slug}']")
      assert has_element?(view, "nav a", "running")

      view |> element("nav a", "running") |> render_click()
      assert_patch(view, "/experiments?status=running")
      refute has_element?(view, "a[href='/experiments/#{draft.slug}']")
      assert has_element?(view, "a[href='/experiments/#{running.slug}']")
    end

    test "search and tag filters patch the URL", %{conn: conn} do
      experiment(%{title: "Exit grid", tags: ["exits"]})
      experiment(%{title: "Pool screen", tags: ["pools"]})

      {:ok, view, _} = live(conn, "/experiments")
      view |> form("form", %{q: "grid"}) |> render_change()
      assert_patch(view, "/experiments?q=grid")
      assert render(view) =~ "Exit grid"
      refute render(view) =~ "Pool screen"

      {:ok, view, _} = live(conn, "/experiments?tag=pools")
      assert render(view) =~ "Pool screen"
      refute render(view) =~ "Exit grid"
    end

    test "shows the latest readout's decisions and an empty state", %{conn: conn} do
      {:ok, view, _} = live(conn, "/experiments")
      assert render(view) =~ "No experiments match"

      running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments")
      assert render(view) =~ "insufficient"
    end
  end

  describe "show" do
    test "renders the pre-registration, decisions, arms, trend and history", %{conn: conn} do
      {exp, _a, b} = running_with_snapshots(3)
      {:ok, view, html} = live(conn, "/experiments/#{exp.slug}")

      assert html =~ "Stop sizing A/B"
      assert html =~ "A wider stop raises session R"
      assert html =~ "locked"
      assert html =~ "5 → 10 sessions"
      # Decisions table: B vs A at look 1/2 (9 common sessions, first look at 5).
      assert has_element?(view, "td", "B vs A")
      assert has_element?(view, "td", "1/2 @ 5")
      # Arms link to the host's version page.
      assert has_element?(view, "a[href='/versions/#{b}']")
      assert html =~ "SL50"
      # Trend chart from three snapshots.
      assert has_element?(view, "svg polyline")
      # Snapshot history has three rows.
      assert view |> render() |> String.split("Snapshot history") |> List.last() =~ "yes"
    end

    test "unknown slug redirects to the list with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/experiments", flash: %{"error" => msg}}}} =
               live(conn, "/experiments/nope")

      assert msg =~ "No experiment nope"
    end

    test "the user concludes from the page; the learning is recorded", %{conn: conn} do
      {exp, a, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")

      view
      |> form("form[phx-submit=conclude]", %{
        outcome: "dropped",
        conclusion: "B no better",
        learning: "Keep SL10"
      })
      |> render_submit()

      exp = TrackExperiment.get_experiment!(exp.id)

      assert {exp.status, exp.outcome, exp.learning, exp.concluded_by} ==
               {"concluded", "dropped", "Keep SL10", "tester@example.com"}

      refute TrackExperiment.protected?(a)

      html = render(view)
      assert html =~ "Concluded."
      assert html =~ "Keep SL10"
      refute has_element?(view, "form[phx-submit=conclude]")
    end

    test "an agent's proposal can be used as the conclusion", %{conn: conn} do
      {exp, _, _} = running_with_snapshots(1)

      {:ok, _} =
        TrackExperiment.propose_conclusion(exp, %{outcome: "dropped", conclusion: "B worse"},
          actor: "claude"
        )

      {:ok, view, html} = live(conn, "/experiments/#{exp.slug}")
      assert html =~ "Proposed conclusion"
      assert html =~ "claude"

      view |> element("button", "Use as conclusion") |> render_click()
      assert has_element?(view, "select[name=outcome] option[selected][value=dropped]")
      assert has_element?(view, "textarea[name=conclusion]", "B worse")
    end

    test "conclusions use the configured actor", %{conn: conn} do
      Application.put_env(
        :track_experiment,
        :web,
        Keyword.put(
          Application.get_env(:track_experiment, :web),
          :actor,
          {__MODULE__, :actor_name}
        )
      )

      on_exit(fn ->
        Application.put_env(
          :track_experiment,
          :web,
          Keyword.delete(Application.get_env(:track_experiment, :web), :actor)
        )
      end)

      {exp, _, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")
      view |> form("form[phx-submit=conclude]", %{outcome: "inconclusive"}) |> render_submit()
      assert TrackExperiment.get_experiment!(exp.id).concluded_by == "scott"
    end

    test "abort and notes from the page", %{conn: conn} do
      {exp, _, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")

      view |> form("form[phx-submit=note]", %{message: "contract drift on B"}) |> render_submit()
      assert render(view) =~ "contract drift on B"

      view |> form("form[phx-submit=abort]", %{reason: "slug typo"}) |> render_submit()
      assert TrackExperiment.get_experiment!(exp.id).status == "aborted"
      assert render(view) =~ "Aborted"
    end

    test "a stale page gets an error, not an overwrite", %{conn: conn} do
      {exp, _, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")
      {:ok, _} = TrackExperiment.conclude(exp, %{outcome: "adopted"}, actor: "other tab")

      view |> form("form[phx-submit=conclude]", %{outcome: "dropped"}) |> render_submit()
      assert render(view) =~ "Not allowed while the experiment is concluded"
      assert TrackExperiment.get_experiment!(exp.id).outcome == "adopted"
    end

    test "start a draft from the page", %{conn: conn} do
      {exp, _, _} = experiment()
      {:ok, view, html} = live(conn, "/experiments/#{exp.slug}")
      refute html =~ "· locked"
      view |> element("button", "Start") |> render_click()
      assert TrackExperiment.get_experiment!(exp.id).status == "running"
      assert render(view) =~ "pre-registration is now locked"
    end
  end

  describe "show with a configured adapter" do
    setup :with_adapter

    test "take snapshot and preview run asynchronously", %{conn: conn} do
      {exp, _, _} = experiment()
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")

      view |> element("button", "Take snapshot") |> render_click()
      assert render_async(view) =~ "Snapshot stored."
      assert length(TrackExperiment.list_snapshots(exp)) == 1

      view |> element("button", "Preview now") |> render_click()
      assert render_async(view) =~ "live preview — not stored"
      assert length(TrackExperiment.list_snapshots(exp)) == 1
    end
  end

  describe "learnings" do
    test "lists and filters learnings, linking back to experiments", %{conn: conn} do
      for {slug, learning} <- [
            {"l-1", "Compare exits on bps, not R"},
            {"l-2", "No regime gating"}
          ] do
        {:ok, _} =
          TrackExperiment.import_experiment(%{
            slug: slug,
            title: slug,
            kind: "observational",
            status: "concluded",
            outcome: "dropped",
            learning: learning,
            concluded_at: ~U[2026-11-01 00:00:00Z]
          })
      end

      {:ok, view, html} = live(conn, "/experiments/learnings")
      assert html =~ "Compare exits on bps, not R"
      assert html =~ "No regime gating"
      assert has_element?(view, "a[href='/experiments/l-1']")

      view |> form("form", %{q: "regime"}) |> render_change()
      refute render(view) =~ "Compare exits"
      assert render(view) =~ "No regime gating"
    end
  end

  describe "embeds" do
    test "the Settings card shows counts and the ready nudge", %{conn: conn} do
      {exp, a, b} = experiment()
      {:ok, exp} = TrackExperiment.start(exp)

      {:ok, _} =
        TrackExperiment.snapshot(
          exp,
          @opts ++ [adapter_opts: %{runs: series(a, 0.1, 6) ++ series(b, 0.3, 6)}]
        )

      {:ok, view, _} = live(conn, "/host")
      assert has_element?(view, "a[href='/experiments?status=ready']", "1")
      assert render(view) =~ "1 ready to decide"
    end

    test "the version badge lists the version's experiments", %{conn: conn} do
      {exp, a, _} = experiment()
      {:ok, view, _} = live(conn, "/host?version_id=#{a}")
      assert has_element?(view, "a[href='/experiments/#{exp.slug}']", "control")

      {:ok, view, _} = live(conn, "/host?version_id=#{uuid()}")
      refute render(view) =~ "In experiments"
    end
  end

  describe "auth" do
    @tag :anonymous
    test "pages refuse an anonymous viewer by default", %{conn: conn} do
      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "Sign in to view experiments."}}}} =
               live(conn, "/experiments")
    end

    @tag :anonymous
    test "allow_anonymous opts a login-less host in; the actor is then \"ui\"", %{conn: conn} do
      web = Application.get_env(:track_experiment, :web)
      Application.put_env(:track_experiment, :web, Keyword.put(web, :allow_anonymous, true))
      on_exit(fn -> Application.put_env(:track_experiment, :web, web) end)

      {exp, _, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")
      view |> form("#conclude-form", %{outcome: "inconclusive"}) |> render_submit()
      assert TrackExperiment.get_experiment!(exp.id).concluded_by == "ui"
    end
  end

  describe "robustness" do
    test "legacy or malformed stored data renders instead of crashing", %{conn: conn} do
      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "legacy",
          title: "Legacy screen",
          kind: "screen"
        })

      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, cand} = TrackExperiment.add_candidate(exp, %{label: "X/Y"})

      # Rows written before validation existed, bypassing the changeset.
      cand
      |> Ecto.Changeset.change(results: %{"screen" => true, "confirm" => 1})
      |> TestRepo.update!()

      TestRepo.insert!(%TrackExperiment.Schemas.Snapshot{
        experiment_id: exp.id,
        computed_at: DateTime.utc_now(),
        report: %{
          "pairs" => [%{"treatment" => "B", "look" => %{"number" => 2}}, "junk"],
          "groups" => nil,
          "health" => [%{"code" => "no_trades"}, 7],
          "screen" => %{"luck" => nil},
          "arms" => "nope"
        }
      })

      {:ok, _view, html} = live(conn, "/experiments/legacy")
      assert html =~ "Legacy screen"
      assert html =~ "B vs —"
      assert html =~ "X/Y"
    end

    test "new candidate results must be maps per window" do
      {:ok, exp} = TrackExperiment.create_experiment(%{slug: "scr-v", title: "s", kind: "screen"})

      assert {:error, cs} =
               TrackExperiment.add_candidate(exp, %{label: "A/B", results: %{"screen" => true}})

      assert %{results: _} = TrackExperiment.DataCase.errors_on(cs)
      assert {:ok, c} = TrackExperiment.add_candidate(exp, %{label: "C/D", symbols: nil})
      assert c.symbols == []
    end

    test "an imported experiment with no arms or snapshots renders", %{conn: conn} do
      {:ok, _} =
        TrackExperiment.import_experiment(%{
          slug: "imp",
          title: "Old exit test",
          kind: "grid",
          status: "concluded",
          outcome: "no_difference",
          conclusion: "All arms −7 bps net"
        })

      {:ok, _view, html} = live(conn, "/experiments/imp")
      assert html =~ "imported"
      assert html =~ "All arms −7 bps net"
      assert html =~ "No readout yet"
    end

    test "group decisions show with members as informational", %{conn: conn} do
      {a, b, c} = {uuid(), uuid(), uuid()}

      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "grid-ui",
          title: "Grid",
          kind: "grid",
          compare_from: day(0),
          analysis_spec: %{min_sessions: 5},
          arms: [
            %{label: "P", role: "control", strategy_version_id: a},
            %{
              label: "tp@1",
              role: "treatment",
              control: "P",
              group: "tp",
              strategy_version_id: b
            },
            %{label: "tp@2", role: "treatment", control: "P", group: "tp", strategy_version_id: c}
          ]
        })

      {:ok, exp} = TrackExperiment.start(exp)
      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6) ++ series(c, 0.3, 6)
      {:ok, _} = TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])

      {:ok, view, html} = live(conn, "/experiments/grid-ui")
      assert html =~ "tp (2 pairs)"
      assert has_element?(view, "details summary", "Group members (2)")
    end

    test "stored text is escaped", %{conn: conn} do
      {exp, _, _} = running_with_snapshots(1)
      {:ok, _} = TrackExperiment.note(exp, "<script>alert(1)</script>")
      {:ok, _view, html} = live(conn, "/experiments/#{exp.slug}")
      refute html =~ "<script>alert(1)</script>"
      assert html =~ "&lt;script&gt;"
    end

    test "a trailing slash keeps links pointing at the list", %{conn: conn} do
      {exp, _, _} = running_with_snapshots(1)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}/")
      assert has_element?(view, "a[href='/experiments']", "Experiments")
    end

    test "base paths and hrefs for nested, trailing and root mounts" do
      alias TrackExperiment.Web
      assert Web.base_path("http://x/experiments/", :index) == "/experiments"
      assert Web.base_path("http://x/ops/experiments/a.b:c", :show) == "/ops/experiments"
      assert Web.base_path("http://x/experiments/learnings/", :learnings) == "/experiments"
      assert Web.base_path("http://x/slug", :show) == ""
      assert Web.base_path("http://x/", :index) == ""
      assert Web.href("") == "/"
      assert Web.href("", "slug") == "/slug"
      assert Web.href("/experiments", "slug") == "/experiments/slug"
    end

    test "the slug \"learnings\" is reserved" do
      assert {:error, cs} =
               TrackExperiment.create_experiment(%{
                 slug: "learnings",
                 title: "t",
                 kind: "observational"
               })

      assert TrackExperiment.DataCase.errors_on(cs).slug
    end
  end

  describe "async guards" do
    setup :with_adapter

    test "a double click stores one snapshot", %{conn: conn} do
      {exp, _, _} = experiment()
      {:ok, exp} = TrackExperiment.start(exp)
      {:ok, view, _} = live(conn, "/experiments/#{exp.slug}")

      render_click(view, "snapshot", %{})
      render_click(view, "snapshot", %{})
      render_async(view)
      assert length(TrackExperiment.list_snapshots(exp)) == 1
    end
  end

  describe "embed and concurrency hardening (options-sim review)" do
    alias TrackExperiment.Web.Embed

    test "an embed degrades to :error instead of crashing, and logs" do
      socket = %Phoenix.LiveView.Socket{}

      assert Embed.load(socket, :k, fn -> raise "relation does not exist" end).assigns.data ==
               :error

      assert Embed.load(socket, :k, fn -> exit(:timeout) end).assigns.data == :error
    end

    test "an embed re-reads only when its key changes or the cache is old" do
      me = self()

      fun = fn ->
        send(me, :queried)
        :data
      end

      socket = Embed.load(%Phoenix.LiveView.Socket{}, :a, fun)
      assert_received :queried
      socket = Embed.load(socket, :a, fun)
      refute_received :queried
      _ = Embed.load(socket, :b, fun)
      assert_received :queried

      stale =
        Phoenix.Component.assign(socket, loaded_at: System.monotonic_time(:millisecond) - 31_000)

      _ = Embed.load(stale, :a, fun)
      assert_received :queried
    end

    test "the version badge renders nothing when the version is in no experiment" do
      html =
        render_component(TrackExperiment.Web.VersionExperiments, id: "v", version_id: uuid())

      assert html =~ "hidden"
      refute html =~ "In experiments"
    end

    test "the card can drop its own heading for a host section" do
      html = render_component(TrackExperiment.Web.ExperimentsCard, id: "c", show_title: false)
      refute html =~ "<h2"
      assert html =~ "Open experiments →"
    end

    test "a snapshot overlapping a newer one stands down" do
      {exp, a, b} = experiment()
      {:ok, exp} = TrackExperiment.start(exp)

      # Another tab's snapshot landed while this one was computing.
      TestRepo.insert!(%TrackExperiment.Schemas.Snapshot{
        experiment_id: exp.id,
        computed_at: DateTime.add(DateTime.utc_now(), 5, :second),
        report: %{}
      })

      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)

      assert {:error, :snapshot_in_progress} =
               TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])

      assert length(TrackExperiment.list_snapshots(exp)) == 1
    end

    test "search terms are capped", %{conn: conn} do
      {:ok, view, _} = live(conn, "/experiments?q=" <> String.duplicate("x", 500))
      assert render(view) =~ ~s(value="#{String.duplicate("x", 120)}")
      refute render(view) =~ String.duplicate("x", 121)
    end
  end

  describe "ExperimentsCard show_open_link" do
    test "false hides every card link to the list; the footer drops when empty" do
      html =
        render_component(TrackExperiment.Web.ExperimentsCard,
          id: "c",
          show_title: false,
          show_open_link: false
        )

      refute html =~ "Open experiments"
      refute html =~ ~s(href="/experiments")
      refute html =~ "ready to decide"
      refute html =~ "border-t"
      # Status tiles still link to the filtered list.
      assert html =~ ~s(href="/experiments?status=running")

      with_title =
        render_component(TrackExperiment.Web.ExperimentsCard, id: "c2", show_open_link: false)

      assert with_title =~ "<h2"
      refute with_title =~ "Open →"
    end

    test "false keeps the ready-to-decide note" do
      {exp, a, b} = experiment()
      {:ok, exp} = TrackExperiment.start(exp)
      runs = series(a, 0.1, 6) ++ series(b, 0.3, 6)
      {:ok, _} = TrackExperiment.snapshot(exp, @opts ++ [adapter_opts: %{runs: runs}])

      html =
        render_component(TrackExperiment.Web.ExperimentsCard,
          id: "c",
          show_title: false,
          show_open_link: false
        )

      assert html =~ "1 ready to decide."
      refute html =~ "Open experiments"
    end

    test "defaults are unchanged: header link, or footer link without a title" do
      assert render_component(TrackExperiment.Web.ExperimentsCard, id: "c") =~ "Open →"

      assert render_component(TrackExperiment.Web.ExperimentsCard, id: "c2", show_title: false) =~
               "Open experiments →"
    end
  end

  describe "layout_assigns" do
    test "configured host assigns reach the host layout", %{conn: conn} do
      web = Application.get_env(:track_experiment, :web)
      on_exit(fn -> Application.put_env(:track_experiment, :web, web) end)

      conn = Plug.Test.init_test_session(conn, %{"user_email" => "t@example.com", "hub" => true})

      {:ok, _v, html} = live(conn, "/experiments")
      assert html =~ ~s(data-hub="false")

      Application.put_env(
        :track_experiment,
        :web,
        Keyword.put(web, :layout_assigns, [:hub_connected])
      )

      {:ok, _v, html} = live(conn, "/experiments")
      assert html =~ ~s(data-hub="true")
    end
  end

  describe "learnings cards" do
    test "each learning is its own card headed by a link to its experiment", %{conn: conn} do
      for {slug, title} <- [{"lit-a", "Literature A"}, {"lit-b", "Literature B"}] do
        {:ok, _} =
          TrackExperiment.import_experiment(%{
            slug: slug,
            title: title,
            kind: "observational",
            status: "concluded",
            outcome: "dropped",
            # Same learning text twice: the cards must still be distinct.
            learning: "Literature signals don't survive costs",
            conclusion: "Lost 4 bps net per trade\nDetails in the notes",
            concluded_at: ~U[2026-11-01 00:00:00Z]
          })
      end

      {:ok, view, _html} = live(conn, "/experiments/learnings")

      for slug <- ["lit-a", "lit-b"] do
        card = "#learning-#{slug} article"
        assert has_element?(view, card <> " header a[href='/experiments/#{slug}']")

        assert has_element?(
                 view,
                 card <> " header a[href='/experiments/#{slug}']",
                 "Open experiment →"
               )

        assert has_element?(view, card <> " footer", slug)
        assert has_element?(view, card, "Literature signals don't survive costs")
        assert has_element?(view, card, "Lost 4 bps net per trade")
        refute has_element?(view, card, "Details in the notes")
      end

      assert has_element?(view, "#learning-title-lit-a svg[data-icon=link][aria-hidden=true]")
      assert has_element?(view, "#learning-lit-a header a", "Literature A")
      assert has_element?(view, "#learning-lit-b header a", "Literature B")
      assert has_element?(view, "ol.space-y-3")
    end
  end

  def actor_name(_assigns), do: "scott"
end
