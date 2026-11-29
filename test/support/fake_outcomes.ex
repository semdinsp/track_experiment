defmodule TrackExperiment.FakeOutcomes do
  @moduledoc false
  # Test adapter: the runs and version states come in through
  # `adapter_opts` (`snapshot(exp, adapter_opts: %{runs: [...], states: %{...}})`),
  # so tests stay async and need no host tables.
  @behaviour TrackExperiment.Outcomes

  @impl true
  def runs(version_ids, _spec, opts) do
    opts |> Map.get(:runs, []) |> Enum.filter(&(&1.version_id in version_ids))
  end

  @impl true
  def version_states(version_ids) do
    case Process.get(:fake_version_states) do
      nil -> Map.new(version_ids, &{&1, %{active?: true, stage: "discovery"}})
      states -> states
    end
  end
end
