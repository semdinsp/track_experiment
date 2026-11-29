defmodule TrackExperiment.TestLayouts do
  @moduledoc false
  # Stands in for a host's Layouts: the same `app(flash, current_scope)`
  # function-component contract as the three apps' Layouts.app/1.
  use Phoenix.Component

  attr :flash, :map, required: true
  attr :current_scope, :any, default: nil
  attr :hub_connected, :boolean, default: false
  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <main id="host-layout" data-hub={to_string(@hub_connected)}>
      <p :if={msg = Phoenix.Flash.get(@flash, :info)} id="flash-info">{msg}</p>
      <p :if={msg = Phoenix.Flash.get(@flash, :error)} id="flash-error">{msg}</p>
      {render_slot(@inner_block)}
    </main>
    """
  end

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html><body>{@inner_content}</body></html>
    """
  end

  def render(_template, _assigns), do: "error"
end

defmodule TrackExperiment.TestHostLive do
  @moduledoc false
  # A host page embedding the two library components.
  use Phoenix.LiveView

  def mount(params, _session, socket), do: {:ok, assign(socket, version_id: params["version_id"])}

  def render(assigns) do
    ~H"""
    <.live_component module={TrackExperiment.Web.ExperimentsCard} id="experiments-card" />
    <.live_component
      :if={@version_id}
      module={TrackExperiment.Web.VersionExperiments}
      id="version-experiments"
      version_id={@version_id}
    />
    """
  end
end

defmodule TrackExperiment.TestAuth do
  @moduledoc false
  # Stands in for a host's UserAuth on_mount: a signed-in user is
  # `current_scope.user.email` from the session.
  def on_mount(:assign_scope, _params, session, socket) do
    scope =
      case session["user_email"] do
        nil -> nil
        email -> %{user: %{email: email}}
      end

    {:cont,
     socket
     |> Phoenix.Component.assign(:current_scope, scope)
     |> Phoenix.Component.assign(:hub_connected, session["hub"] == true)}
  end
end

defmodule TrackExperiment.TestRouter do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import TrackExperiment.Web.Router

  pipeline :browser do
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {TrackExperiment.TestLayouts, :root}
  end

  # Mirrors a host: a scope with a module alias, and a live_session.
  scope "/", TrackExperiment.HostWeb do
    pipe_through :browser

    live_session :host, on_mount: [{TrackExperiment.TestAuth, :assign_scope}] do
      track_experiment_routes("/experiments")
    end
  end

  scope "/", alias: false do
    pipe_through :browser
    live "/host", TrackExperiment.TestHostLive, :index
  end
end

defmodule TrackExperiment.TestEndpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :track_experiment

  @session_options [store: :cookie, key: "_te_key", signing_salt: "te-test"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  plug Plug.Session, @session_options
  plug TrackExperiment.TestRouter
end
