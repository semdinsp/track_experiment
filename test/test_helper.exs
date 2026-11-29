{:ok, _} = TrackExperiment.TestRepo.start_link()
Ecto.Adapters.SQL.Sandbox.mode(TrackExperiment.TestRepo, :manual)
{:ok, _} = TrackExperiment.TestEndpoint.start_link()
ExUnit.start()
