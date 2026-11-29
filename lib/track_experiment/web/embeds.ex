if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.Embed do
    @moduledoc false
    # Shared by the embeds a host drops into its own pages. Those pages
    # never depended on experiments, so an experiments failure (missing
    # table, pool timeout, a library bug) must degrade to a muted note,
    # never crash the host page. Data is re-read at most every
    # `@refresh_ms`, so a host that re-renders every couple of seconds
    # doesn't re-query every time, and a status change still shows up.

    require Logger

    @refresh_ms 30_000

    def load(socket, key, fun) do
      now = System.monotonic_time(:millisecond)

      %{loaded_at: at, loaded_key: loaded_key} =
        Map.merge(%{loaded_at: nil, loaded_key: nil}, socket.assigns)

      if at && loaded_key == key && now - at < @refresh_ms do
        socket
      else
        data =
          try do
            {:ok, fun.()}
          rescue
            e ->
              Logger.warning("track_experiment embed unavailable: #{Exception.message(e)}")
              :error
          catch
            :exit, reason ->
              Logger.warning("track_experiment embed unavailable: #{inspect(reason)}")
              :error
          end

        Phoenix.Component.assign(socket, data: data, loaded_at: now, loaded_key: key)
      end
    end
  end

  defmodule TrackExperiment.Web.ExperimentsCard do
    @moduledoc """
    A Settings-page card: experiment counts by status and links to the
    list and the learnings. It loads its own data:

        <.live_component module={TrackExperiment.Web.ExperimentsCard} id="experiments-card" />

    Options:
      * `path` (default `"/experiments"`) — must match the router mount.
      * `show_title` (default `true`) — set `false` when the host wraps it
        in its own section heading, so it matches sibling sections.
      * `show_open_link` (default `true`) — set `false` when the host draws
        its own "Open experiments" button; the card then shows no link of
        its own (the status tiles still link to the filtered list).

    The footer row appears only when it has something to show: the
    "N ready to decide" note and/or the card's open link.

    If experiments can't be read it shows a muted "unavailable" note
    instead of failing the host page.
    """
    use Phoenix.LiveComponent

    alias TrackExperiment.Web.Embed

    @impl true
    def update(assigns, socket) do
      socket =
        socket
        |> assign(assigns)
        |> assign_new(:path, fn -> "/experiments" end)
        |> assign_new(:show_title, fn -> true end)
        |> assign_new(:show_open_link, fn -> true end)
        |> Embed.load(:card, fn ->
          %{counts: TrackExperiment.status_counts(), learnings: TrackExperiment.learnings_count()}
        end)

      {:ok, socket}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <section class="border border-base-300 bg-base-100">
        <header
          :if={@show_title}
          class="flex items-center justify-between border-b border-base-300 bg-base-200 px-3 py-2"
        >
          <h2 class="text-xs font-semibold uppercase tracking-wider text-base-content/70">
            Experiments
          </h2>
          <.link
            :if={@show_open_link}
            navigate={@path}
            class="text-xs uppercase tracking-wider text-primary hover:underline"
          >
            Open →
          </.link>
        </header>
        <p :if={@data == :error} class="px-3 py-2 text-xs text-base-content/40">
          Experiments unavailable right now.
        </p>
        <.card_body
          :if={@data != :error}
          path={@path}
          data={elem(@data, 1)}
          footer_link={@show_open_link and not @show_title}
        />
      </section>
      """
    end

    attr :path, :string, required: true
    attr :data, :map, required: true
    attr :footer_link, :boolean, required: true

    defp card_body(assigns) do
      assigns = assign(assigns, :ready, Map.get(assigns.data.counts, "ready", 0))

      ~H"""
      <div class="grid grid-cols-3 gap-px bg-base-300 sm:grid-cols-6">
        <.link
          :for={s <- ["running", "ready", "draft", "concluded", "aborted"]}
          navigate={@path <> "?status=" <> s}
          class="bg-base-100 px-3 py-2 hover:bg-base-200"
        >
          <div class="text-[11px] uppercase tracking-wider text-base-content/50">{s}</div>
          <div class={["font-data text-lg", s == "ready" && Map.get(@data.counts, s, 0) > 0 && "text-info"]}>
            {Map.get(@data.counts, s, 0)}
          </div>
        </.link>
        <.link navigate={@path <> "/learnings"} class="bg-base-100 px-3 py-2 hover:bg-base-200">
          <div class="text-[11px] uppercase tracking-wider text-base-content/50">learnings</div>
          <div class="font-data text-lg">{@data.learnings}</div>
        </.link>
      </div>
      <div
        :if={@ready > 0 or @footer_link}
        class="flex items-center justify-between border-t border-base-300 px-3 py-1.5 text-xs"
      >
        <span :if={@ready > 0} class="text-info">{@ready} ready to decide.</span>
        <span :if={@ready == 0}></span>
        <.link :if={@footer_link} navigate={@path} class="uppercase tracking-wider text-primary hover:underline">
          Open experiments →
        </.link>
      </div>
      """
    end
  end

  defmodule TrackExperiment.Web.VersionExperiments do
    @moduledoc """
    "In experiments …" badges for a strategy version page — every
    experiment the version is an arm of, with its role and the
    experiment's status. When there are none it renders a single
    `hidden` element (LiveComponents need one root tag), so it takes no
    space; `class` is applied only when there are badges — pass spacing
    there (e.g. `class="mb-3"`). A muted note shows if experiments can't
    be read.

        <.live_component module={TrackExperiment.Web.VersionExperiments}
          id={"version-experiments-" <> @version.id} version_id={@version.id} class="mb-3" />

    `path` (default `"/experiments"`) must match the router mount.
    """
    use Phoenix.LiveComponent

    import TrackExperiment.Web.Components

    alias TrackExperiment.Web.Embed

    @impl true
    def update(assigns, socket) do
      socket =
        socket
        |> assign(assigns)
        |> assign_new(:path, fn -> "/experiments" end)
        |> assign_new(:class, fn -> nil end)

      vid = socket.assigns.version_id

      {:ok,
       Embed.load(socket, {:version, vid}, fn -> TrackExperiment.experiments_for_version(vid) end)}
    end

    @impl true
    def render(%{data: :error} = assigns) do
      ~H"""
      <p class={["text-[11px] text-base-content/40", @class]}>Experiments unavailable right now.</p>
      """
    end

    def render(%{data: {:ok, []}} = assigns) do
      ~H"""
      <div hidden></div>
      """
    end

    def render(assigns) do
      assigns = assign(assigns, :entries, elem(assigns.data, 1))

      ~H"""
      <div class={["flex flex-wrap items-center gap-2", @class]}>
        <span class="text-[11px] uppercase tracking-wider text-base-content/50">In experiments</span>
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
