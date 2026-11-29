if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.ExperimentsCard do
    @moduledoc """
    A Settings-page card: experiment counts by status and links to the
    list and the learnings. It loads its own data:

        <.live_component module={TrackExperiment.Web.ExperimentsCard} id="experiments-card" />

    `path` (default `"/experiments"`) must match the router mount.
    """
    use Phoenix.LiveComponent

    import TrackExperiment.Web.Components

    @impl true
    def update(assigns, socket) do
      counts = TrackExperiment.status_counts()

      {:ok,
       socket
       |> assign(assigns)
       |> assign_new(:path, fn -> "/experiments" end)
       |> assign(counts: counts, learnings: length(TrackExperiment.learnings()))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <section class="border border-base-300 bg-base-100">
        <header class="flex items-center justify-between border-b border-base-300 bg-base-200 px-3 py-2">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-base-content/70">Experiments</h2>
          <.link navigate={@path} class="text-xs uppercase tracking-wider text-primary hover:underline">Open →</.link>
        </header>
        <div class="grid grid-cols-3 gap-px bg-base-300 sm:grid-cols-6">
          <.link
            :for={s <- ["running", "ready", "draft", "concluded", "aborted"]}
            navigate={@path <> "?status=" <> s}
            class="bg-base-100 px-3 py-2 hover:bg-base-200"
          >
            <div class="text-[11px] uppercase tracking-wider text-base-content/50">{s}</div>
            <div class={["font-data text-lg", s == "ready" && Map.get(@counts, s, 0) > 0 && "text-info"]}>
              {Map.get(@counts, s, 0)}
            </div>
          </.link>
          <.link navigate={@path <> "/learnings"} class="bg-base-100 px-3 py-2 hover:bg-base-200">
            <div class="text-[11px] uppercase tracking-wider text-base-content/50">learnings</div>
            <div class="font-data text-lg">{@learnings}</div>
          </.link>
        </div>
        <p :if={Map.get(@counts, "ready", 0) > 0} class="border-t border-base-300 px-3 py-1.5 text-xs text-info">
          {Map.get(@counts, "ready", 0)} ready to decide.
        </p>
      </section>
      """
    end
  end

  defmodule TrackExperiment.Web.VersionExperiments do
    @moduledoc """
    "In experiments …" badges for a strategy version page — every
    experiment the version is an arm of, with its role and the
    experiment's status. Renders nothing when there are none.

        <.live_component module={TrackExperiment.Web.VersionExperiments}
          id={"version-experiments-" <> @version.id} version_id={@version.id} />

    `path` (default `"/experiments"`) must match the router mount.
    """
    use Phoenix.LiveComponent

    import TrackExperiment.Web.Components

    @impl true
    def update(assigns, socket) do
      socket = socket |> assign(assigns) |> assign_new(:path, fn -> "/experiments" end)

      {:ok,
       assign(socket, entries: TrackExperiment.experiments_for_version(socket.assigns.version_id))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@entries != []} class="text-[11px] uppercase tracking-wider text-base-content/50">
          In experiments
        </span>
        <.link
          :for={%{experiment: e, arm: a} <- @entries}
          navigate={@path <> "/" <> e.slug}
          class="inline-flex items-center gap-1 border border-base-300 px-1.5 py-0.5 text-xs hover:border-primary/40"
          title={e.title}
        >
          <span class="font-data">{e.slug}</span>
          <span class="text-base-content/50">·</span>
          <span>{a.label}</span>
          <.role_badge role={a.role} />
          <.status_badge status={e.status} />
        </.link>
      </div>
      """
    end
  end
end
