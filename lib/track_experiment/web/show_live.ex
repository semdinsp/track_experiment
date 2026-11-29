if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.ShowLive do
    @moduledoc """
    One experiment: its pre-registration, the latest readout and its trend
    over snapshots, arms and health, the conclusion, lineage and log.

    This page is where **the user** concludes or aborts — agents can only
    propose (the proposal shows here with an "Accept" shortcut). Snapshots
    and previews run off the LiveView process (`start_async`) so a slow
    adapter never blocks the page.
    """
    use Phoenix.LiveView

    import TrackExperiment.Web.Components

    alias TrackExperiment.Schemas.Experiment

    @impl true
    def mount(_params, _session, socket) do
      {:ok, assign(socket, preview: nil, busy: nil, form: %{})}
    end

    @impl true
    def handle_params(%{"id" => id}, uri, socket) do
      case TrackExperiment.get_experiment(id) do
        nil ->
          {:noreply,
           socket
           |> put_flash(:error, "No experiment #{id}")
           |> push_navigate(to: TrackExperiment.Web.base_path(uri, :show))}

        exp ->
          {:noreply,
           socket
           |> assign(base: TrackExperiment.Web.base_path(uri, :show), page_title: exp.title)
           |> load(exp)}
      end
    end

    defp load(socket, %Experiment{} = exp) do
      snapshots = TrackExperiment.list_snapshots(exp, limit: 200)

      parent =
        exp.parent_experiment_id && TrackExperiment.get_experiment(exp.parent_experiment_id)

      assign(socket,
        exp: exp,
        snapshots: snapshots,
        latest: List.first(snapshots),
        events: TrackExperiment.list_events(exp),
        parent: parent,
        children: TrackExperiment.children(exp)
      )
    end

    defp reload(socket), do: load(socket, TrackExperiment.get_experiment!(socket.assigns.exp.id))

    # ── events ───────────────────────────────────────────────────────

    @impl true
    def handle_event("snapshot", _params, socket) do
      exp = socket.assigns.exp

      {:noreply,
       socket
       |> assign(busy: :snapshot)
       |> start_async(:snapshot, fn -> TrackExperiment.snapshot(exp) end)}
    end

    def handle_event("preview", _params, socket) do
      exp = socket.assigns.exp

      {:noreply,
       socket
       |> assign(busy: :preview)
       |> start_async(:preview, fn -> TrackExperiment.preview(exp) end)}
    end

    def handle_event("clear_preview", _params, socket),
      do: {:noreply, assign(socket, preview: nil)}

    def handle_event("start", _params, socket) do
      socket.assigns.exp
      |> TrackExperiment.start(actor: actor(socket))
      |> done(socket, "Started — the pre-registration is now locked.")
    end

    def handle_event("accept_proposal", _params, socket) do
      exp = socket.assigns.exp

      {:noreply,
       assign(socket,
         form: %{"outcome" => exp.proposed_outcome, "conclusion" => exp.proposed_conclusion}
       )}
    end

    def handle_event("conclude", params, socket) do
      attrs = Map.take(params, ["outcome", "conclusion", "learning"])

      socket.assigns.exp
      |> TrackExperiment.conclude(attrs, actor: actor(socket))
      |> done(assign(socket, form: attrs), "Concluded.")
    end

    def handle_event("abort", %{"reason" => reason}, socket) do
      socket.assigns.exp
      |> TrackExperiment.abort(String.trim(reason), actor: actor(socket))
      |> done(socket, "Aborted — its versions are no longer protected.")
    end

    def handle_event("note", %{"message" => message}, socket) do
      case String.trim(message) do
        "" ->
          {:noreply, socket}

        msg ->
          socket.assigns.exp
          |> TrackExperiment.note(msg, actor: actor(socket))
          |> done(socket, "Note added.")
      end
    end

    defp done({:ok, _}, socket, message),
      do: {:noreply, socket |> reload() |> assign(form: %{}) |> put_flash(:info, message)}

    defp done({:error, reason}, socket, _message),
      do: {:noreply, socket |> reload() |> put_flash(:error, error_text(reason))}

    @impl true
    def handle_async(:snapshot, {:ok, result}, socket) do
      socket = assign(socket, busy: nil)

      case result do
        {:ok, _snap} -> {:noreply, socket |> reload() |> put_flash(:info, "Snapshot stored.")}
        {:error, reason} -> {:noreply, put_flash(socket, :error, error_text(reason))}
      end
    end

    def handle_async(:preview, {:ok, result}, socket) do
      socket = assign(socket, busy: nil)

      case result do
        {:ok, report} ->
          {:noreply, assign(socket, preview: TrackExperiment.json_roundtrip(report))}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, error_text(reason))}
      end
    end

    def handle_async(_name, {:exit, reason}, socket) do
      {:noreply,
       socket
       |> assign(busy: nil)
       |> put_flash(:error, "Readout failed: #{Exception.format_exit(reason)}")}
    end

    defp actor(socket), do: TrackExperiment.Web.actor(socket.assigns)

    defp error_text({:bad_status, s}),
      do: "Not allowed while the experiment is #{s} (it may have changed — reloaded)."

    defp error_text(%Ecto.Changeset{} = cs), do: "Invalid: " <> changeset_text(cs)
    defp error_text(other), do: "Failed: #{inspect(other)}"

    defp changeset_text(cs) do
      cs
      |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
      |> Enum.map_join("; ", fn {k, v} -> "#{k} #{inspect(v)}" end)
    end

    # ── render ───────────────────────────────────────────────────────

    @impl true
    def render(assigns) do
      report = assigns.preview || (assigns.latest && assigns.latest.report) || %{}

      assigns =
        assign(assigns,
          report: report,
          judged: judged(report),
          members: Enum.filter(report["pairs"] || [], & &1["informational"]),
          trends: trends(assigns.snapshots, judged(report)),
          active?: assigns.exp.status in ["running", "ready"]
        )

      ~H"""
      <.page flash={@flash} current_scope={assigns[:current_scope]}>
        <div class="space-y-4">
          <.link navigate={@base} class="text-xs uppercase tracking-wider text-base-content/60 hover:text-primary">
            ← Experiments
          </.link>

          <%!-- Header --%>
          <div class="flex flex-wrap items-start justify-between gap-3 border-b border-base-300 pb-3">
            <div class="space-y-1">
              <div class="flex flex-wrap items-center gap-2">
                <h1 class="text-2xl font-bold uppercase tracking-wide">{@exp.title}</h1>
                <.status_badge status={@exp.status} />
                <.badge>{humanize(@exp.kind)}</.badge>
                <.badge :if={@exp.imported} tone={:info}>imported</.badge>
              </div>
              <div class="font-data text-xs text-base-content/50">
                {@exp.slug}
                <span :for={t <- @exp.tags} class="ml-2 text-secondary">#{t.name}</span>
                <span :if={@exp.requested_by} class="ml-2">· requested by {@exp.requested_by}</span>
              </div>
            </div>
            <div class="flex flex-wrap gap-2">
              <button
                :if={@exp.status == "draft"}
                phx-click="start"
                data-confirm="Start this experiment? Its hypothesis, analysis spec and arms will be locked."
                class="border border-primary bg-primary px-3 py-1.5 text-xs font-semibold uppercase tracking-wider text-primary-content hover:bg-primary/80"
              >
                Start
              </button>
              <button
                :if={@active?}
                phx-click="snapshot"
                disabled={@busy != nil}
                class="border border-primary/40 px-3 py-1.5 text-xs uppercase tracking-wider text-primary hover:bg-primary/10 disabled:opacity-50"
              >
                {if @busy == :snapshot, do: "Computing…", else: "Take snapshot"}
              </button>
              <button
                phx-click="preview"
                disabled={@busy != nil}
                class="border border-base-content/20 px-3 py-1.5 text-xs uppercase tracking-wider text-base-content/70 hover:border-primary/40 hover:text-primary disabled:opacity-50"
              >
                {if @busy == :preview, do: "Computing…", else: "Preview now"}
              </button>
            </div>
          </div>

          <div :if={@preview} class="flex items-center justify-between border border-warning/40 bg-warning/10 px-3 py-2 text-sm text-warning">
            <span>Showing a live preview — not stored. Snapshots are the record.</span>
            <button phx-click="clear_preview" class="text-xs uppercase tracking-wider underline">Back to latest snapshot</button>
          </div>

          <%!-- Proposal --%>
          <div
            :if={@active? and @exp.proposed_outcome}
            class="flex flex-wrap items-center justify-between gap-3 border border-info/40 bg-info/10 px-3 py-2"
          >
            <div class="text-sm">
              <span class="text-xs uppercase tracking-wider text-info">Proposed conclusion</span>
              <.outcome_badge outcome={@exp.proposed_outcome} />
              <span class="text-base-content/80">{@exp.proposed_conclusion}</span>
              <span class="font-data text-[11px] text-base-content/50">
                — {@exp.proposed_by} · {date(@exp.proposed_at)}
              </span>
            </div>
            <button phx-click="accept_proposal" class="border border-info/40 px-3 py-1 text-xs uppercase tracking-wider text-info hover:bg-info/10">
              Use as conclusion
            </button>
          </div>

          <%!-- Conclusion --%>
          <.section :if={@exp.status in ["concluded", "aborted"]} title={if @exp.status == "aborted", do: "Aborted", else: "Conclusion"}>
            <div class="space-y-2">
              <div class="flex flex-wrap items-center gap-2">
                <.outcome_badge :if={@exp.status == "concluded"} outcome={@exp.outcome} />
                <span class="font-data text-[11px] text-base-content/50">
                  {@exp.concluded_by} · {date(@exp.concluded_at)}
                </span>
              </div>
              <p :if={@exp.conclusion} class="text-sm">{@exp.conclusion}</p>
              <div :if={@exp.learning} class="border-l-2 border-primary pl-3 text-sm">
                <span class="text-[11px] uppercase tracking-wider text-primary">Learning</span>
                <p>{@exp.learning}</p>
              </div>
            </div>
          </.section>

          <.stat_strip items={[
            {"Started", date(@exp.started_at)},
            {"Compare from", date(@exp.compare_from)},
            {"Latest snapshot", date(@latest && @latest.computed_at)},
            {"Common sessions", fmt(@report["sessions"])},
            {"Ready", ready_text(@report)},
            {"Decision looks", looks_text(@exp.analysis_spec)}
          ]} />

          <div class="grid gap-4 lg:grid-cols-2">
            <.section title={"Objective & hypothesis" <> if(@exp.status == "draft", do: "", else: " · locked")}>
              <dl class="space-y-2 text-sm">
                <div>
                  <dt class="text-[11px] uppercase tracking-wider text-base-content/50">Objective</dt>
                  <dd>{@exp.objective || "—"}</dd>
                </div>
                <div>
                  <dt class="text-[11px] uppercase tracking-wider text-base-content/50">Hypothesis</dt>
                  <dd>{@exp.hypothesis || "—"}</dd>
                </div>
                <div :if={@exp.notes}>
                  <dt class="text-[11px] uppercase tracking-wider text-base-content/50">Notes</dt>
                  <dd class="whitespace-pre-line text-base-content/80">{@exp.notes}</dd>
                </div>
              </dl>
            </.section>
            <.section title="Pre-registered analysis">
              <.spec_table spec={@exp.analysis_spec} />
            </.section>
          </div>

          <%!-- Decisions --%>
          <.section title="Decisions" class="overflow-x-auto">
            <:actions>
              <span :if={@report["unplanned_looks"]} class="text-[11px] uppercase tracking-wider text-warning" title="No decision looks were pre-registered: the rule is re-applied at every snapshot">
                unplanned looks
              </span>
            </:actions>
            <p :if={@judged == []} class="text-sm text-base-content/50">
              No readout yet{if @active?, do: " — take a snapshot", else: ""}.
            </p>
            <.decision_table :if={@judged != []} items={@judged} />
            <details :if={@members != []} class="mt-3">
              <summary class="cursor-pointer text-xs uppercase tracking-wider text-base-content/60">
                Group members ({length(@members)}) — informational
              </summary>
              <div class="mt-2"><.decision_table items={@members} /></div>
            </details>
          </.section>

          <div :if={@trends != []} class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
            <.trend :for={{label, points} <- @trends} label={label} points={points} />
          </div>

          <%!-- Arms --%>
          <.section :if={@exp.arms != []} title="Arms" class="overflow-x-auto">
            <table class="table table-sm">
              <thead class="text-[11px] uppercase tracking-wider text-base-content/60">
                <tr>
                  <th>Arm</th><th>Role</th><th>Group</th><th>Version</th><th>Change</th>
                  <th class="text-right">Closes</th><th class="text-right">Sessions</th>
                  <th class="text-right">Mean / session</th><th class="text-right">Lower bound</th><th>Last session</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={arm <- @exp.arms}>
                  <% s = arm_stat(@report, arm.id) %>
                  <td class="font-medium">{arm.label}</td>
                  <td><.role_badge role={arm.role} /></td>
                  <td class="text-xs">{arm.group || "—"}</td>
                  <td><.version_link id={arm.strategy_version_id} /></td>
                  <td class="max-w-xs text-xs text-base-content/70">{arm.change_description || "—"}</td>
                  <td class="text-right font-data">{fmt(s["closes"])}</td>
                  <td class="text-right font-data">{fmt(s["sessions_traded"])}</td>
                  <td class="text-right font-data">{fmt(s["mean_session"])}</td>
                  <td class="text-right font-data">{fmt(s["lcb"])}</td>
                  <td class="font-data text-xs">{s["last_session"] || "—"}</td>
                </tr>
              </tbody>
            </table>
          </.section>

          <%!-- Health --%>
          <.section :if={(@report["health"] || []) != []} title="Health warnings">
            <ul class="space-y-1 text-sm">
              <li :for={w <- @report["health"]} class="flex gap-2">
                <.badge tone={:warning}>{humanize(w["code"])}</.badge>
                <span :if={w["arm"]} class="font-medium">{w["arm"]}</span>
                <span class="text-base-content/70">{w["message"]}</span>
              </li>
            </ul>
          </.section>

          <%!-- Screen --%>
          <.section :if={@exp.kind == "screen"} title="Candidates" class="overflow-x-auto">
            <.screen_summary screen={@report["screen"]} />
            <table :if={@exp.candidates != []} class="table table-sm mt-2">
              <thead class="text-[11px] uppercase tracking-wider text-base-content/60">
                <tr><th>Candidate</th><th>Symbols</th><th>Group</th><th>Verdict</th><th>Windows</th><th>Version</th></tr>
              </thead>
              <tbody>
                <tr :for={c <- @exp.candidates}>
                  <td class="font-medium">{c.label}</td>
                  <td class="font-data text-xs">{Enum.join(c.symbols, ", ")}</td>
                  <td class="text-xs">{c.group || "—"}</td>
                  <td><.badge tone={verdict_tone(c.verdict)}>{c.verdict}</.badge></td>
                  <td class="text-xs">
                    <span :for={{window, r} <- Enum.sort(c.results)} class="mr-2">
                      {window}: <span class={if r["passed"], do: "text-success", else: "text-error"}>{if r["passed"], do: "pass", else: "fail"}</span>
                    </span>
                  </td>
                  <td><.version_link id={c.strategy_version_id} /></td>
                </tr>
              </tbody>
            </table>
          </.section>

          <%!-- Lineage --%>
          <.section :if={@parent || @children != []} title="Lineage">
            <div class="space-y-1 text-sm">
              <div :if={@parent}>
                <span class="text-[11px] uppercase tracking-wider text-base-content/50">Follow-up of</span>
                <.link navigate={@base <> "/" <> @parent.slug} class="ml-2 hover:text-primary">{@parent.title}</.link>
              </div>
              <div :for={c <- @children}>
                <span class="text-[11px] uppercase tracking-wider text-base-content/50">Followed by</span>
                <.link navigate={@base <> "/" <> c.slug} class="ml-2 hover:text-primary">{c.title}</.link>
                <.status_badge status={c.status} />
              </div>
            </div>
          </.section>

          <%!-- Decide (user only) --%>
          <.section :if={@active?} title="Decide">
            <form phx-submit="conclude" class="grid gap-3 md:grid-cols-[12rem_1fr]">
              <label class="text-xs uppercase tracking-wider text-base-content/60" for="conclude-outcome">Outcome</label>
              <select id="conclude-outcome" name="outcome" required class="select select-sm rounded-none border-base-300 bg-base-100 text-sm">
                <option value="">Choose…</option>
                <option :for={o <- Experiment.outcomes()} value={o} selected={@form["outcome"] == o}>{humanize(o)}</option>
              </select>
              <label class="text-xs uppercase tracking-wider text-base-content/60" for="conclude-conclusion">Conclusion</label>
              <textarea id="conclude-conclusion" name="conclusion" rows="2" class="textarea textarea-sm rounded-none border-base-300 bg-base-100 text-sm">{@form["conclusion"]}</textarea>
              <label class="text-xs uppercase tracking-wider text-base-content/60" for="conclude-learning">Learning (the rule since)</label>
              <textarea id="conclude-learning" name="learning" rows="2" placeholder="e.g. Compare exits on bps, not R" class="textarea textarea-sm rounded-none border-base-300 bg-base-100 text-sm">{@form["learning"]}</textarea>
              <div class="md:col-start-2">
                <button
                  type="submit"
                  data-confirm="Conclude this experiment? This ends it and releases its versions' protection."
                  class="border border-primary bg-primary px-3 py-1.5 text-xs font-semibold uppercase tracking-wider text-primary-content hover:bg-primary/80"
                >
                  Conclude
                </button>
              </div>
            </form>
            <form phx-submit="abort" class="mt-4 flex flex-wrap items-center gap-2 border-t border-base-300 pt-3">
              <input name="reason" required placeholder="Why abort? (broken arm, bad data…)" class="input input-sm w-80 rounded-none border-base-300 bg-base-100 text-sm" aria-label="Abort reason" />
              <button
                type="submit"
                data-confirm="Abort this experiment? It ends without an outcome."
                class="border border-error/40 px-3 py-1.5 text-xs uppercase tracking-wider text-error hover:bg-error/10"
              >
                Abort
              </button>
            </form>
          </.section>

          <div class="grid gap-4 lg:grid-cols-2">
            <.section title="Log">
              <form phx-submit="note" class="mb-3 flex gap-2">
                <input name="message" placeholder="Add a note" class="input input-sm flex-1 rounded-none border-base-300 bg-base-100 text-sm" aria-label="Note" />
                <button type="submit" class="border border-base-content/20 px-3 text-xs uppercase tracking-wider hover:border-primary/40 hover:text-primary">Add</button>
              </form>
              <ol class="space-y-2">
                <li :for={e <- @events} class="border-l border-base-300 pl-3 text-sm">
                  <div class="flex flex-wrap items-center gap-2">
                    <.badge tone={event_tone(e.kind)}>{e.kind}</.badge>
                    <span class="font-data text-[11px] text-base-content/50">{date(e.inserted_at)} · {e.actor || "—"}</span>
                  </div>
                  <p :if={e.message} class="mt-0.5 text-base-content/80">{e.message}</p>
                </li>
              </ol>
            </.section>
            <.section title="Snapshot history" class="overflow-x-auto">
              <p :if={@snapshots == []} class="text-sm text-base-content/50">No snapshots yet.</p>
              <table :if={@snapshots != []} class="table table-xs">
                <thead class="text-[11px] uppercase tracking-wider text-base-content/60">
                  <tr><th>Computed</th><th class="text-right">Sessions</th><th>Ready</th><th>Readout</th></tr>
                </thead>
                <tbody>
                  <tr :for={s <- @snapshots}>
                    <td class="font-data">{date(s.computed_at)}</td>
                    <td class="text-right font-data">{fmt(s.sessions)}</td>
                    <td>{if s.ready, do: "yes", else: "no"}</td>
                    <td class="flex flex-wrap gap-1">
                      <.decision_badge :for={i <- judged(s.report)} decision={i["decision"]} />
                    </td>
                  </tr>
                </tbody>
              </table>
            </.section>
          </div>
        </div>
      </.page>
      """
    end

    attr(:items, :list, required: true)

    defp decision_table(assigns) do
      ~H"""
      <table class="table table-sm">
        <thead class="text-[11px] uppercase tracking-wider text-base-content/60">
          <tr>
            <th>Compared</th>
            <th class="text-right">Sessions</th>
            <th class="text-right">Paired mean</th>
            <th class="text-right">Decision bound</th>
            <th class="text-right">Won / lost</th>
            <th>Look</th>
            <th class="text-right">α used</th>
            <th class="text-right">More needed</th>
            <th>Decision</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={i <- @items}>
            <td>
              <span class="font-medium">{item_label(i)}</span>
              <span :if={i["error"]} class="ml-1 text-xs text-error">{humanize(i["error"])}</span>
            </td>
            <td class="text-right font-data">{fmt(i["common_sessions"])}</td>
            <td class={["text-right font-data", sign_class(get_in(i, ["paired", "mean"]))]}>{fmt(get_in(i, ["paired", "mean"]))}</td>
            <td class={["text-right font-data", sign_class(get_in(i, ["decision_stats", "lcb"]))]}>{fmt(get_in(i, ["decision_stats", "lcb"]))}</td>
            <td class="text-right font-data">{won_lost(i["decision_stats"])}</td>
            <td class="font-data text-xs">{look_text(i["look"])}</td>
            <td class="text-right font-data text-xs">{fmt(i["adjusted_alpha"])}</td>
            <td class="text-right font-data">{fmt(i["additional_sessions_needed"])}</td>
            <td><.decision_badge decision={i["decision"]} /></td>
          </tr>
        </tbody>
      </table>
      """
    end

    attr(:spec, :any, required: true)

    defp spec_table(assigns) do
      s = assigns.spec

      assigns =
        assign(assigns,
          rows: [
            {"Metric", "#{s.metric} (#{s.cost_basis})"},
            {"Session",
             "#{s.session_aggregate} of runs by #{s.session_date_from} date, #{s.session_timezone}"},
            {"Pairing", "#{humanize(s.session_alignment)}; empty sessions #{s.empty_session}"},
            {"Bound",
             "#{s.level} one-sided, #{s.distribution}; multiple testing #{s.multiple_testing}"},
            {"Floors",
             "≥ #{s.min_sessions} sessions, ≥ #{s.min_closes} closes" <>
               if(s.max_sessions, do: ", max #{s.max_sessions}", else: "")},
            {"Adopt if",
             "bound > #{fmt(s.adopt_lcb_above)} and mean ≥ #{fmt(s.adopt_min_effect)}"},
            {"Drop if", "mean ≤ #{fmt(s.drop_mean_at_or_below)}"},
            {"Looks", looks_text(s)}
          ]
        )

      ~H"""
      <dl class="grid grid-cols-[7rem_1fr] gap-x-3 gap-y-1 text-sm">
        <%= for {k, v} <- @rows do %>
          <dt class="text-[11px] uppercase tracking-wider text-base-content/50">{k}</dt>
          <dd class="font-data text-xs">{v}</dd>
        <% end %>
      </dl>
      """
    end

    attr(:screen, :any, default: nil)

    defp screen_summary(%{screen: nil} = assigns), do: ~H""

    defp screen_summary(assigns) do
      ~H"""
      <.stat_strip items={[
        {"Candidates", fmt(@screen["candidates"])},
        {"Pending", fmt(@screen["pending"])},
        {"Passed", "#{@screen["luck"]["passed"]} of #{@screen["luck"]["n"]}"},
        {"Expected by luck", fmt(@screen["luck"]["expected_by_luck"])},
        {"P(≥ passed | luck)", fmt(@screen["luck"]["p_at_least"])}
      ]} />
      """
    end

    # ── helpers ──────────────────────────────────────────────────────

    # Judged items: groups plus pairs not in a group.
    defp judged(report) when is_map(report) do
      (report["groups"] || []) ++ Enum.reject(report["pairs"] || [], & &1["informational"])
    end

    defp judged(_), do: []

    defp item_label(%{"group" => g, "members" => members}) when is_list(members),
      do: "#{g} (#{length(members)} pairs)"

    defp item_label(i), do: "#{i["treatment"]} vs #{i["control"] || "?"}"

    defp item_key(%{"members" => _} = i), do: "group:" <> i["group"]
    defp item_key(i), do: "pair:" <> to_string(i["treatment"])

    defp trends(snapshots, current) do
      keys = Enum.map(current, &{item_key(&1), item_label(&1)})
      ordered = Enum.reverse(snapshots)

      Enum.map(keys, fn {key, label} ->
        points =
          Enum.flat_map(ordered, fn s ->
            case Enum.find(judged(s.report), &(item_key(&1) == key)) do
              nil ->
                []

              i ->
                [
                  %{
                    sessions: i["common_sessions"] || 0,
                    mean: get_in(i, ["paired", "mean"]),
                    lcb: get_in(i, ["decision_stats", "lcb"])
                  }
                ]
            end
          end)

        {label, points}
      end)
    end

    defp arm_stat(report, arm_id),
      do: Enum.find(report["arms"] || [], %{}, &(&1["id"] == arm_id))

    defp ready_text(%{"ready" => true}), do: "yes"
    defp ready_text(%{"ready" => false}), do: "no"
    defp ready_text(_), do: "—"

    defp looks_text(%{decision_looks: []}), do: "every snapshot"
    defp looks_text(%{decision_looks: looks}), do: Enum.join(looks, " → ") <> " sessions"

    defp look_text(nil), do: "—"
    defp look_text(%{"number" => 0, "of" => of}), do: "before 1/#{of}"
    defp look_text(%{"number" => n, "of" => of, "sessions" => s}), do: "#{n}/#{of} @ #{s}"

    defp won_lost(%{"won" => w, "lost" => l}), do: "#{w} / #{l}"
    defp won_lost(_), do: "—"

    defp sign_class(n) when is_number(n) and n > 0, do: "text-success"
    defp sign_class(n) when is_number(n) and n < 0, do: "text-error"
    defp sign_class(_), do: nil

    defp verdict_tone("passed"), do: :success
    defp verdict_tone("failed"), do: :error
    defp verdict_tone(_), do: :neutral

    defp event_tone(k) when k in ["concluded", "ready"], do: :success
    defp event_tone(k) when k in ["aborted", "health"], do: :error
    defp event_tone(k) when k in ["amendment", "proposed"], do: :warning
    defp event_tone("started"), do: :primary
    defp event_tone(_), do: :neutral
  end
end
