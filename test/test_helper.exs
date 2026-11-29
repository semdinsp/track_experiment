{:ok, _} = TrackExperiment.TestRepo.start_link()
Ecto.Adapters.SQL.Sandbox.mode(TrackExperiment.TestRepo, :manual)
ExUnit.start()
