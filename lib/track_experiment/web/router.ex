if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule TrackExperiment.Web.Router do
    @moduledoc """
    Mounts the experiment pages. Use it inside the host's existing
    `live_session` (for its auth `on_mount`), in a `:browser` scope:

        import TrackExperiment.Web.Router
        track_experiment_routes "/experiments"

    Defines `GET <path>` (list), `<path>/learnings` and `<path>/:id` (an
    experiment by slug or id). The routes are declared with
    `alias: false`, so they work inside a host scope such as
    `scope "/", MyAppWeb`.
    """

    defmacro track_experiment_routes(path) do
      quote bind_quoted: [path: path] do
        scope path, alias: false do
          live("/", TrackExperiment.Web.IndexLive, :index)
          live("/learnings", TrackExperiment.Web.LearningsLive, :index)
          live("/:id", TrackExperiment.Web.ShowLive, :show)
        end
      end
    end
  end
end
