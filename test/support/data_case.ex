defmodule TrackExperiment.DataCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      alias TrackExperiment.TestRepo
      alias TrackExperiment.FakeOutcomes
      import TrackExperiment.DataCase
    end
  end

  setup tags do
    pid =
      Ecto.Adapters.SQL.Sandbox.start_owner!(TrackExperiment.TestRepo, shared: not tags[:async])

    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  def uuid, do: Ecto.UUID.generate()

  # Each test runs in its own process, so the key dies with the test even
  # when an assertion fails before any cleanup.
  @doc "Make FakeOutcomes report `states` for the rest of this test."
  def put_version_states(states), do: Process.put(:fake_version_states, states)
end
