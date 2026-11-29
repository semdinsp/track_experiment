if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.Components do
    @moduledoc """
    Function components for the experiment pages, in the workspace's
    "Dark Pool" terminal style (see any app's DESIGN.md): Oswald for words,
    `.font-data` (JetBrains Mono) for numbers, hard edges, borders not
    shadows, small bordered-rectangle badges, `gap-px bg-base-300` seams.

    Hosts include the library's templates in Tailwind with one line in
    `assets/css/app.css`:

        @source "../../../track_experiment/lib";
    """

    use Phoenix.Component

    # ── layout ───────────────────────────────────────────────────────

    @doc """
    Wraps the page in the host's layout (`config :track_experiment, :web,
    layout: {HostWeb.Layouts, :app}`), passing `flash` and
    `current_scope` the way the host's own LiveViews do — plus any other
    socket assigns the host's layout needs, listed in
    `config :track_experiment, :web, layout_assigns: [:hub_connected]`
    (set by the host's `on_mount`). `host` is the page's assigns.
    """
    attr(:flash, :map, required: true)
    attr(:current_scope, :any, default: nil)
    attr(:host, :map, default: %{})
    slot(:inner_block, required: true)

    def page(assigns) do
      extra = Map.take(assigns.host, TrackExperiment.Web.config(:layout_assigns) || [])
      assigns = assigns |> Map.delete(:host) |> Map.merge(extra)

      case TrackExperiment.Web.config(:layout) do
        {mod, fun} -> apply(mod, fun, [assigns])
        nil -> ~H"<div class='p-6'>{render_slot(@inner_block)}</div>"
      end
    end

    attr(:title, :string, required: true)
    attr(:class, :string, default: nil)
    slot(:actions)
    slot(:inner_block, required: true)

    def section(assigns) do
      ~H"""
      <section class={["border border-base-300 bg-base-100", @class]}>
        <header class="flex items-center justify-between gap-3 border-b border-base-300 bg-base-200 px-3 py-2">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-base-content/70">{@title}</h2>
          <div :if={@actions != []} class="flex items-center gap-2">{render_slot(@actions)}</div>
        </header>
        <div class="p-3">{render_slot(@inner_block)}</div>
      </section>
      """
    end

    @doc "A seam strip of label/value tiles."
    attr(:items, :list, required: true, doc: "[{label, value}]")

    def stat_strip(assigns) do
      ~H"""
      <div class="grid grid-cols-2 gap-px bg-base-300 border border-base-300 sm:grid-cols-4 lg:grid-cols-6">
        <div :for={{label, value} <- @items} class="bg-base-100 px-3 py-2">
          <div class="text-[11px] uppercase tracking-wider text-base-content/50">{label}</div>
          <div class="font-data text-sm text-base-content">{value}</div>
        </div>
      </div>
      """
    end

    # ── badges ───────────────────────────────────────────────────────

    attr(:tone, :atom, default: :neutral)
    attr(:class, :string, default: nil)
    slot(:inner_block, required: true)

    def badge(assigns) do
      ~H"""
      <span class={[
        "inline-block whitespace-nowrap border px-1.5 py-0.5 text-[11px] uppercase tracking-wide",
        tone_class(@tone),
        @class
      ]}>
        {render_slot(@inner_block)}
      </span>
      """
    end

    defp tone_class(:primary), do: "border-primary/40 bg-primary/10 text-primary"
    defp tone_class(:success), do: "border-success/40 bg-success/10 text-success"
    defp tone_class(:error), do: "border-error/40 bg-error/10 text-error"
    defp tone_class(:warning), do: "border-warning/40 bg-warning/10 text-warning"
    defp tone_class(:info), do: "border-info/40 bg-info/10 text-info"
    defp tone_class(:neutral), do: "border-base-content/20 text-base-content/60"

    attr(:status, :string, required: true)

    def status_badge(assigns) do
      ~H"""
      <.badge tone={status_tone(@status)}>{@status}</.badge>
      """
    end

    def status_tone("running"), do: :primary
    def status_tone("ready"), do: :info
    def status_tone("concluded"), do: :success
    def status_tone("aborted"), do: :error
    def status_tone(_), do: :neutral

    attr(:outcome, :string, default: nil)

    def outcome_badge(assigns) do
      ~H"""
      <.badge :if={@outcome} tone={outcome_tone(@outcome)}>{humanize(@outcome)}</.badge>
      <span :if={is_nil(@outcome)} class="text-base-content/30">—</span>
      """
    end

    defp outcome_tone("adopted"), do: :success
    defp outcome_tone("dropped"), do: :error
    defp outcome_tone("no_difference"), do: :info
    defp outcome_tone(_), do: :neutral

    attr(:decision, :string, default: nil)

    def decision_badge(assigns) do
      ~H"""
      <.badge :if={@decision} tone={decision_tone(@decision)}>{humanize(@decision)}</.badge>
      <span :if={is_nil(@decision)} class="text-base-content/30">—</span>
      """
    end

    def decision_tone("adopt"), do: :success
    def decision_tone("drop"), do: :error
    def decision_tone("extend"), do: :warning
    def decision_tone("no_difference"), do: :info
    def decision_tone(_), do: :neutral

    attr(:role, :string, required: true)

    def role_badge(assigns) do
      ~H"""
      <.badge tone={if @role == "control", do: :info, else: if(@role == "treatment", do: :primary, else: :neutral)}>
        {@role}
      </.badge>
      """
    end

    # ── version links ────────────────────────────────────────────────

    attr(:id, :string, default: nil)

    @doc "A strategy version id, linked when `:version_path` is configured."
    def version_link(assigns) do
      assigns = assign(assigns, :href, TrackExperiment.Web.version_href(assigns.id))

      ~H"""
      <span :if={is_nil(@id)} class="text-base-content/30">—</span>
      <a
        :if={@id && @href}
        href={@href}
        class="font-data text-xs text-secondary hover:underline"
        title={@id}
      >
        {short_id(@id)}
      </a>
      <span :if={@id && is_nil(@href)} class="font-data text-xs" title={@id}>{short_id(@id)}</span>
      """
    end

    # ── chart ────────────────────────────────────────────────────────

    @doc """
    Server-rendered SVG of one judged item's paired mean and decision
    bound across snapshots (x = common sessions). A zero line marks
    "no difference"; points above it favour the treatment.
    """
    attr(:points, :list, required: true, doc: "[%{sessions, mean, lcb}] oldest first")
    attr(:label, :string, required: true)

    def trend(assigns) do
      pts = Enum.filter(assigns.points, &is_number(&1.mean))
      assigns = assign(assigns, geometry(pts))

      ~H"""
      <figure class="border border-base-300 bg-base-100">
        <figcaption class="flex items-center justify-between border-b border-base-300 px-2 py-1 text-[11px] uppercase tracking-wider text-base-content/60">
          <span>{@label}</span>
          <span class="flex gap-3 font-data normal-case tracking-normal">
            <span class="text-primary">— mean</span>
            <span class="text-secondary">--- lower bound</span>
          </span>
        </figcaption>
        <div :if={@empty} class="px-2 py-6 text-center text-xs text-base-content/40">
          Not enough snapshots yet
        </div>
        <svg
          :if={!@empty}
          viewBox="0 0 300 90"
          class="block h-24 w-full"
          preserveAspectRatio="none"
          role="img"
          aria-label={"#{@label}: paired mean and lower bound over snapshots"}
        >
          <line x1="0" x2="300" y1={@zero_y} y2={@zero_y} class="stroke-base-content/25" stroke-width="1" stroke-dasharray="2 3" />
          <polyline points={@lcb_path} fill="none" class="stroke-secondary" stroke-width="1.5" stroke-dasharray="4 3" vector-effect="non-scaling-stroke" />
          <polyline points={@mean_path} fill="none" class="stroke-primary" stroke-width="2" vector-effect="non-scaling-stroke" />
        </svg>
        <div :if={!@empty} class="flex justify-between px-2 pb-1 font-data text-[10px] text-base-content/40">
          <span>{@x_min} sess</span>
          <span>y {fmt(@y_min)} … {fmt(@y_max)}</span>
          <span>{@x_max} sess</span>
        </div>
      </figure>
      """
    end

    defp geometry(pts) when length(pts) < 2, do: %{empty: true}

    defp geometry(pts) do
      xs = Enum.map(pts, & &1.sessions)
      ys = Enum.flat_map(pts, fn p -> Enum.filter([p.mean, p.lcb, 0.0], &is_number/1) end)
      {x_min, x_max} = Enum.min_max(xs)
      {y_min, y_max} = Enum.min_max(ys)
      pad = max((y_max - y_min) * 0.1, 1.0e-9)
      {y_min, y_max} = {y_min - pad, y_max + pad}

      sx = fn x -> if x_max == x_min, do: 150.0, else: (x - x_min) / (x_max - x_min) * 300 end
      sy = fn y -> 90 - (y - y_min) / (y_max - y_min) * 90 end

      path = fn key ->
        pts
        |> Enum.filter(&is_number(Map.get(&1, key)))
        |> Enum.map_join(" ", fn p -> "#{r(sx.(p.sessions))},#{r(sy.(Map.get(p, key)))}" end)
      end

      %{
        empty: false,
        mean_path: path.(:mean),
        lcb_path: path.(:lcb),
        zero_y: r(sy.(0.0)),
        x_min: x_min,
        x_max: x_max,
        y_min: y_min,
        y_max: y_max
      }
    end

    defp r(f), do: Float.round(f * 1.0, 2)

    # ── formatting ───────────────────────────────────────────────────

    @doc "A number for display; nil renders as an em dash, never 0."
    def fmt(nil), do: "—"
    def fmt(n) when is_integer(n), do: Integer.to_string(n)
    def fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 3)
    def fmt(other), do: to_string(other)

    def pct(nil), do: "—"
    def pct(n) when is_number(n), do: :erlang.float_to_binary(n * 100.0, decimals: 1) <> "%"

    def date(nil), do: "—"
    def date(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
    def date(%Date{} = d), do: Date.to_iso8601(d)
    def date(s) when is_binary(s), do: s

    def humanize(nil), do: "—"
    def humanize(s), do: s |> to_string() |> String.replace("_", " ")

    def short_id(nil), do: "—"
    def short_id(id) when is_binary(id), do: String.slice(id, 0, 13)
  end
end
