if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.LearningsLive do
    @moduledoc """
    Every concluded experiment's lasting rule ("learning"), newest first —
    the "what have we learned" view, with a text filter.
    """
    use Phoenix.LiveView

    import TrackExperiment.Web.Components

    alias TrackExperiment.Web

    on_mount {TrackExperiment.Web, :require_scope}

    @impl true
    def mount(_params, _session, socket) do
      {:ok,
       assign(socket, page_title: "Learnings", learnings: TrackExperiment.learnings(), q: "")}
    end

    @impl true
    def handle_params(_params, uri, socket) do
      {:noreply, assign(socket, base: Web.base_path(uri, :learnings))}
    end

    @impl true
    def handle_event("filter", %{"q" => q}, socket), do: {:noreply, assign(socket, q: q)}

    @impl true
    def render(assigns) do
      assigns = assign(assigns, :shown, filter(assigns.learnings, assigns.q))

      ~H"""
      <.page flash={@flash} current_scope={assigns[:current_scope]} host={assigns}>
        <div class="space-y-4">
          <.link navigate={Web.href(@base)} class="text-xs uppercase tracking-wider text-base-content/60 hover:text-primary">
            ← Experiments
          </.link>
          <div class="flex flex-wrap items-end justify-between gap-3">
            <div>
              <h1 class="text-2xl font-bold uppercase tracking-wide">Learnings</h1>
              <p class="text-sm text-base-content/60">
                The rule each concluded experiment left behind. {length(@learnings)} recorded.
              </p>
            </div>
            <form id="learnings-filter" phx-change="filter" phx-submit="filter">
              <input
                type="search"
                name="q"
                value={@q}
                phx-debounce="200"
                placeholder="Filter"
                class="input input-sm w-64 rounded-none border-base-300 bg-base-100 font-data text-xs"
                aria-label="Filter learnings"
              />
            </form>
          </div>

          <p :if={@shown == []} class="border border-base-300 px-3 py-8 text-center text-sm text-base-content/50">
            {if @learnings == [], do: "No learnings yet — they're recorded when an experiment is concluded.", else: "Nothing matches."}
          </p>

          <ol class="space-y-px border border-base-300 bg-base-300">
            <li :for={e <- @shown} class="bg-base-100 px-4 py-3">
              <p class="border-l-2 border-primary pl-3 text-base">{e.learning}</p>
              <div class="mt-2 flex flex-wrap items-center gap-2 pl-3 text-xs">
                <.outcome_badge outcome={e.outcome} />
                <.link navigate={Web.href(@base, e.slug)} class="hover:text-primary">{e.title}</.link>
                <span class="font-data text-[11px] text-base-content/50">{date(e.concluded_at)}</span>
                <span :for={t <- e.tags} class="font-data text-[11px] text-secondary">#{t.name}</span>
              </div>
            </li>
          </ol>
        </div>
      </.page>
      """
    end

    defp filter(learnings, ""), do: learnings

    defp filter(learnings, q) do
      q = String.downcase(q)

      Enum.filter(learnings, fn e ->
        Enum.any?(
          [e.learning, e.title, e.slug],
          &(&1 && String.contains?(String.downcase(&1), q))
        )
      end)
    end
  end
end
