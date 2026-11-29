defmodule TrackExperiment.FakeOutcomes do
  @moduledoc false
  # Test adapter: runs come in through `adapter_opts`
  # (`snapshot(exp, adapter_opts: %{runs: [...]})`, string-keyed by the time
  # they arrive); version states come from the `:fake_version_states`
  # process-dictionary key (see DataCase.put_version_states/1).
  @behaviour TrackExperiment.Outcomes

  @impl true
  def runs(version_ids, _spec, opts) do
    opts
    |> Map.get("runs", [])
    |> Enum.filter(&(TrackExperiment.Sessions.normalize_id(&1.version_id) in version_ids))
  end

  @impl true
  def version_states(version_ids) do
    case Process.get(:fake_version_states) do
      nil -> Map.new(version_ids, &{&1, %{active?: true, stage: "discovery"}})
      states -> states
    end
  end

  @impl true
  def supports?(%{metric: metric}) do
    if metric in ["r", "return_bps"], do: :ok, else: {:error, {:unsupported_metric, metric}}
  end
end
