defmodule TrackExperiment.ConnCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint TrackExperiment.TestEndpoint
      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import TrackExperiment.DataCase, only: [uuid: 0, put_version_states: 1]
      alias TrackExperiment.TestRepo
    end
  end

  setup tags do
    # LiveView and start_async processes share the test's connection.
    pid =
      Ecto.Adapters.SQL.Sandbox.start_owner!(TrackExperiment.TestRepo, shared: not tags[:async])

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    session = if tags[:anonymous], do: %{}, else: %{"user_email" => "tester@example.com"}
    {:ok, conn: Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(session)}
  end
end
