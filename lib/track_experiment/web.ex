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
    # with the router. A root mount is "" so links never become "//slug".
    def base_path(uri, kind) do
      path = uri |> URI.parse() |> Map.get(:path) |> Kernel.||("/") |> String.trim_trailing("/")

      base = if kind == :index, do: path, else: Path.dirname(path)
      if base in ["/", "."], do: "", else: base
    end

    @doc false
    # A link under the mount: href(base) is the list, href(base, "x") is base/x.
    def href(base, rest \\ nil)
    def href("", nil), do: "/"
    def href(base, nil), do: base
    def href(base, rest), do: base <> "/" <> rest

    @doc """
    `on_mount` for the pages: refuses to render without a signed-in user
    (`current_scope`) unless the host opts out with
    `config :track_experiment, :web, allow_anonymous: true` (for an app
    whose UI has no login at all). Mount the routes inside the host's
    authenticated `live_session` so `current_scope` is set.
    """
    def on_mount(:require_scope, _params, _session, socket) do
      cond do
        config(:allow_anonymous) == true ->
          {:cont, socket}

        socket.assigns[:current_scope] != nil ->
          {:cont, socket}

        true ->
          {:halt,
           socket
           |> Phoenix.LiveView.put_flash(:error, "Sign in to view experiments.")
           |> Phoenix.LiveView.redirect(to: "/")}
      end
    end
  end
end
