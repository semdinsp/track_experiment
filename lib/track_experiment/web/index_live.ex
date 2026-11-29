if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.IndexLive do
    @moduledoc "The experiment list: status tabs, search, kind and tag filters."
    use Phoenix.LiveView

    import TrackExperiment.Web.Components

    alias TrackExperiment.Schemas.Experiment
    alias TrackExperiment.Web

    on_mount {TrackExperiment.Web, :require_scope}

    @tabs ["all" | Experiment.statuses()]
    @list_limit 500
    @max_query 120

    @impl true
    def mount(_params, _session, socket) do
      {:ok, assign(socket, page_title: "Experiments", tags: TrackExperiment.list_tags())}
    end

    @impl true
    def handle_params(params, uri, socket) do
      filters = %{
        status: params |> Map.get("status", "all") |> valid_tab(),
        # list_experiments escapes LIKE wildcards; cap the length too.
        q: params |> Map.get("q", "") |> to_string() |> String.slice(0, @max_query),
        kind: blank_to_nil(params["kind"]),
        tag: blank_to_nil(params["tag"])
      }

      experiments =
        TrackExperiment.list_experiments(
          status: if(filters.status == "all", do: nil, else: filters.status),
          search: filters.q,
          kind: filters.kind,
          tag: filters.tag,
          limit: @list_limit
        )

      summaries = experiments |> Enum.map(& &1.id) |> TrackExperiment.latest_snapshot_summaries()

      {:noreply,
       assign(socket,
         base: Web.base_path(uri, :index),
         filters: filters,
         counts: TrackExperiment.status_counts(),
         experiments: experiments,
         summaries: summaries,
         capped: length(experiments) >= @list_limit
       )}
    end

    @impl true
    def handle_event("filter", params, socket) do
      f = socket.assigns.filters

      query = %{
        "status" => f.status,
        "q" => Map.get(params, "q", f.q),
        "kind" => Map.get(params, "kind", f.kind),
        "tag" => Map.get(params, "tag", f.tag)
      }

      {:noreply, push_patch(socket, to: path(socket.assigns.base, query))}
    end

    defp path(base, query) do
      query = query |> Enum.reject(fn {_k, v} -> v in [nil, "", "all"] end) |> Map.new()
      if query == %{}, do: Web.href(base), else: Web.href(base) <> "?" <> URI.encode_query(query)
    end

    defp valid_tab(t) when t in @tabs, do: t
    defp valid_tab(_), do: "all"

    defp blank_to_nil(""), do: nil
    defp blank_to_nil(v), do: v

    @impl true
    def render(assigns) do
      assigns = assign(assigns, tabs: @tabs, kinds: Experiment.kinds(), limit: @list_limit)

      ~H"""
      <.page flash={@flash} current_scope={assigns[:current_scope]} host={assigns}>
        <div class="space-y-4">
          <div class="flex flex-wrap items-end justify-between gap-3">
            <div>
              <h1 class="text-2xl font-bold uppercase tracking-wide">Experiments</h1>
              <p class="text-sm text-base-content/60">
                Pre-registered tests, their readouts over time, and what was decided.
              </p>
            </div>
            <.link
              navigate={Web.href(@base, "learnings")}
              class="border border-primary/40 px-3 py-1.5 text-xs uppercase tracking-wider text-primary hover:bg-primary/10"
            >
              Learnings →
            </.link>
          </div>

          <nav class="flex flex-wrap gap-px border border-base-300 bg-base-300" aria-label="Status">
            <.link
              :for={tab <- @tabs}
              patch={
                path(@base, %{
                  "status" => tab,
                  "q" => @filters.q,
                  "kind" => @filters.kind,
                  "tag" => @filters.tag
                })
              }
              class={[
                "flex items-center gap-2 px-3 py-1.5 text-xs uppercase tracking-wider",
                if(@filters.status == tab,
                  do: "bg-primary/15 text-primary",
                  else: "bg-base-100 text-base-content/70 hover:text-primary"
                )
              ]}
              aria-current={@filters.status == tab && "page"}
            >
              {tab}
              <span class="font-data text-[11px] text-base-content/50">{tab_count(@counts, tab)}</span>
            </.link>
          </nav>

          <form id="experiment-filters" phx-change="filter" phx-submit="filter" class="flex flex-wrap items-center gap-2">
            <input
              type="search"
              name="q"
              value={@filters.q}
              placeholder="Search title, slug, hypothesis"
              maxlength="120"
              phx-debounce="300"
              class="input input-sm w-72 rounded-none border-base-300 bg-base-100 font-data text-xs"
              aria-label="Search experiments"
            />
            <select name="kind" class="select select-sm rounded-none border-base-300 bg-base-100 text-xs" aria-label="Kind">
              <option value="">All kinds</option>
              <option :for={k <- @kinds} value={k} selected={@filters.kind == k}>{humanize(k)}</option>
            </select>
            <select name="tag" class="select select-sm rounded-none border-base-300 bg-base-100 text-xs" aria-label="Tag">
              <option value="">All tags</option>
              <option :for={t <- @tags} value={t.name} selected={@filters.tag == t.name}>{t.name}</option>
            </select>
          </form>

          <p :if={@capped} class="text-xs text-warning">
            Showing the newest {@limit}. Narrow the search or filters to see older ones.
          </p>

          <div class="overflow-x-auto border border-base-300">
            <table class="table table-sm">
              <thead class="bg-base-200 text-[11px] uppercase tracking-wider text-base-content/60">
                <tr>
                  <th>Experiment</th>
                  <th>Kind</th>
                  <th>Status</th>
                  <th class="text-right">Arms</th>
                  <th class="text-right">Sessions</th>
                  <th>Latest readout</th>
                  <th>Outcome</th>
                  <th>Started</th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@experiments == []}>
                  <td colspan="8" class="py-8 text-center text-sm text-base-content/50">
                    No experiments match. Agents create them through the app's MCP tools.
                  </td>
                </tr>
                <tr :for={e <- @experiments} class="hover:bg-base-200/60">
                  <td class="max-w-md">
                    <.link navigate={Web.href(@base, e.slug)} class="font-medium hover:text-primary">
                      {e.title}
                    </.link>
                    <div class="font-data text-[11px] text-base-content/50">
                      {e.slug}
                      <span :for={t <- e.tags} class="ml-1 text-secondary">#{t.name}</span>
                    </div>
                  </td>
                  <td class="text-xs uppercase tracking-wide text-base-content/70">{humanize(e.kind)}</td>
                  <td><.status_badge status={e.status} /></td>
                  <td class="text-right font-data">{length(e.arms)}</td>
                  <td class="text-right font-data">{summary_sessions(@summaries[e.id])}</td>
                  <td><.readout_summary summary={@summaries[e.id]} /></td>
                  <td><.outcome_badge outcome={e.outcome} /></td>
                  <td class="font-data text-xs text-base-content/60">{date(e.started_at)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </.page>
      """
    end

    attr :summary, :any, default: nil

    defp readout_summary(%{summary: nil} = assigns) do
      ~H"""
      <span class="text-xs text-base-content/30">no snapshot</span>
      """
    end

    defp readout_summary(assigns) do
      counts =
        case assigns.summary.decision_counts do
          m when is_map(m) -> m |> Enum.filter(fn {_d, n} -> is_integer(n) end) |> Enum.sort()
          _ -> []
        end

      assigns = assign(assigns, :decisions, counts)

      ~H"""
      <div class="flex flex-wrap gap-1">
        <.badge :for={{d, n} <- @decisions} tone={decision_tone(d)}>{n} {humanize(d)}</.badge>
        <span :if={@decisions == []} class="text-xs text-base-content/40">—</span>
      </div>
      """
    end

    defp summary_sessions(nil), do: "—"
    defp summary_sessions(s), do: fmt(s.sessions)

    defp tab_count(counts, "all"), do: counts |> Map.values() |> Enum.sum()
    defp tab_count(counts, tab), do: Map.get(counts, tab, 0)
  end
end
