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

          <ol class="space-y-3" aria-label="Learnings">
            <li :for={e <- @shown} id={"learning-" <> e.slug}>
              <article class="border border-base-300 bg-base-100" aria-labelledby={"learning-title-" <> e.slug}>
                <header class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 bg-base-200 px-4 py-2">
                  <div class="flex min-w-0 flex-wrap items-center gap-2">
                    <.link
                      id={"learning-title-" <> e.slug}
                      navigate={Web.href(@base, e.slug)}
                      class="font-semibold uppercase tracking-wide text-base-content hover:text-primary"
                    >
                      {e.title}
                    </.link>
                    <.outcome_badge outcome={e.outcome} />
                    <.badge>{humanize(e.kind)}</.badge>
                    <span class="font-data text-[11px] text-base-content/50">{date(e.concluded_at)}</span>
                  </div>
                  <.link
                    navigate={Web.href(@base, e.slug)}
                    class="whitespace-nowrap text-xs uppercase tracking-wider text-primary hover:underline"
                  >
                    Open experiment →
                  </.link>
                </header>
                <div class="space-y-2 px-4 py-3">
                  <p class="border-l-2 border-primary pl-3 text-base">{e.learning}</p>
                  <p :if={first_line(e.conclusion)} class="pl-3 text-sm text-base-content/60">
                    {first_line(e.conclusion)}
                  </p>
                </div>
                <footer class="flex flex-wrap items-center gap-2 border-t border-base-300 px-4 py-1.5">
                  <span class="font-data text-[11px] text-base-content/50">{e.slug}</span>
                  <span :for={t <- e.tags} class="font-data text-[11px] text-secondary">#{t.name}</span>
                </footer>
              </article>
            </li>
          </ol>
        </div>
      </.page>
      """
    end

    # The conclusion's first line, as evidence for the rule.
    defp first_line(nil), do: nil

    defp first_line(text) do
      case text |> String.split("\n", parts: 2) |> hd() |> String.trim() do
        "" -> nil
        line -> line
      end
    end

    defp filter(learnings, ""), do: learnings

    defp filter(learnings, q) do
      q = String.downcase(q)

      Enum.filter(learnings, fn e ->
        Enum.any?(
          [e.learning, e.title, e.slug, e.conclusion],
          &(&1 && String.contains?(String.downcase(&1), q))
        )
      end)
    end
  end
end
