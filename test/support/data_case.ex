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
end
