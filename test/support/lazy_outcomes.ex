defmodule TrackExperiment.LazyOutcomes do
  @moduledoc false
  # Compiled to disk so a test can unload it and check the library loads
  # it before probing optional callbacks (interactive-mode nodes).
  @behaviour TrackExperiment.Outcomes

  @impl true
  def runs(_ids, _spec, _opts), do: []

  @impl true
  def supports?(_spec), do: {:error, :lazy_says_no}
end
