defmodule TrackExperiment.Sessions do
  @moduledoc """
  Turns adapter runs into per-version session series according to an
  `AnalysisSpec` — the one place the workspace's competing session
  definitions (timezone × entry/exit date × sum/mean) are applied.
  """

  alias TrackExperiment.Schemas.AnalysisSpec

  @doc """
  Groups `runs` into `%{version_id => %{closes, by_session, exit_reasons}}`,
  where `by_session` maps each `Date` to the session's aggregated value.

  `opts`: `:from` / `:until` (inclusive `Date`s) bound the window.
  """
  def group(runs, %AnalysisSpec{} = spec, opts \\ []) do
    from = Keyword.get(opts, :from)
    until = Keyword.get(opts, :until)

    runs
    |> Enum.map(fn run -> {run, session_date(run, spec)} end)
    |> Enum.filter(fn {_run, date} -> in_window?(date, from, until) end)
    |> Enum.group_by(fn {run, _} -> run.version_id end)
    |> Map.new(fn {version_id, dated} ->
      by_session =
        dated
        |> Enum.group_by(fn {_run, date} -> date end, fn {run, _} -> to_float(run.value) end)
        |> Map.new(fn {date, values} -> {date, aggregate(values, spec.session_aggregate)} end)

      exit_reasons =
        dated
        |> Enum.map(fn {run, _} -> Map.get(run, :exit_reason) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.frequencies()

      {version_id, %{closes: length(dated), by_session: by_session, exit_reasons: exit_reasons}}
    end)
  end

  @doc "The session `Date` a run belongs to under `spec`."
  def session_date(%{session_date: %Date{} = d}, _spec), do: d

  def session_date(run, %AnalysisSpec{} = spec) do
    stamp =
      case spec.session_date_from do
        :entry -> Map.get(run, :entry_at)
        :exit -> Map.get(run, :exit_at)
      end

    case stamp do
      nil ->
        raise ArgumentError,
              "run for version #{inspect(run.version_id)} has no :session_date and no " <>
                ":#{spec.session_date_from}_at to date it from"

      %NaiveDateTime{} = n ->
        n |> DateTime.from_naive!("Etc/UTC") |> local_date(spec.session_timezone)

      %DateTime{} = dt ->
        local_date(dt, spec.session_timezone)
    end
  end

  defp local_date(dt, tz) do
    case DateTime.shift_zone(dt, tz) do
      {:ok, local} ->
        DateTime.to_date(local)

      {:error, reason} ->
        raise ArgumentError,
              "cannot shift to #{tz} (#{inspect(reason)}) — configure " <>
                "`config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase`"
    end
  end

  defp in_window?(_date, nil, nil), do: true
  defp in_window?(date, from, nil), do: Date.compare(date, from) != :lt
  defp in_window?(date, nil, until), do: Date.compare(date, until) != :gt

  defp in_window?(date, from, until),
    do: in_window?(date, from, nil) and in_window?(date, nil, until)

  defp aggregate(values, :sum), do: Enum.sum(values)
  defp aggregate(values, :mean), do: Enum.sum(values) / length(values)

  @doc false
  def to_float(%Decimal{} = d), do: Decimal.to_float(d)
  def to_float(n) when is_integer(n), do: n * 1.0
  def to_float(n) when is_float(n), do: n

  def to_float(other),
    do: raise(ArgumentError, "run :value must be a number or Decimal, got #{inspect(other)}")
end
