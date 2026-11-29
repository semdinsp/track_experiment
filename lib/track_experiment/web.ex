if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web do
    @moduledoc """
    The experiment pages: a list (`/experiments`), an experiment's readout
    (`/experiments/:slug`) and the learnings (`/experiments/learnings`),
    plus two components a host embeds in its own pages:

      * `TrackExperiment.Web.ExperimentsCard` — status counts and links,
        for the Settings page.
      * `TrackExperiment.Web.VersionExperiments` — "in experiments …"
        badges, for a strategy version's page.

    ## Mounting

        # router.ex — inside the live_session that already does the app's
        # auth, so the pages are as protected as the rest of the UI:
        import TrackExperiment.Web.Router

        live_session :require_authenticated_user, on_mount: [...] do
          ...
          track_experiment_routes "/experiments"
        end

        # config.exs
        config :track_experiment, :web,
          layout: {MyAppWeb.Layouts, :app},          # called with flash + current_scope
          version_path: "/strategy_versions/:id",    # optional: link arms to versions
          actor: {MyAppWeb.ExperimentActor, :name}   # optional: assigns -> "who did it"

        # assets/css/app.css
        @source "../../../track_experiment/lib";

    ## Actions

    The readout page is where **the user** concludes or aborts an
    experiment (those are never offered to agents). It also starts drafts,
    takes a snapshot on demand and records notes. The acting user is
    `actor/1` of the socket assigns: by default the signed-in user's email
    (`current_scope.user.email`), else `"ui"`.
    """

    @doc false
    def config(key), do: :track_experiment |> Application.get_env(:web, []) |> Keyword.get(key)

    @doc false
    def version_href(nil), do: nil

    def version_href(id) do
      case config(:version_path) do
        nil -> nil
        template -> String.replace(template, ":id", id)
      end
    end

    @doc "Who is acting, from LiveView assigns (see moduledoc)."
    def actor(assigns) do
      case config(:actor) do
        {mod, fun} -> to_string(apply(mod, fun, [assigns]))
        nil -> default_actor(assigns)
      end
    end

    defp default_actor(%{current_scope: %{user: %{email: email}}}) when is_binary(email),
      do: email

    defp default_actor(_assigns), do: "ui"

    @doc false
    # The mount path, from the page's own URL — no config to keep in step
    # with the router.
    def base_path(uri, :index),
      do: uri |> URI.parse() |> Map.get(:path) |> String.trim_trailing("/")

    def base_path(uri, _sub), do: uri |> URI.parse() |> Map.get(:path) |> Path.dirname()
  end
end
