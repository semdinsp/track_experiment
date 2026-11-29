defmodule TrackExperiment.Json do
  @moduledoc """
  JSON-safe views of experiments for agent tools (MCP replies), APIs and
  logs, so every host renders the same shapes instead of each writing its
  own serializer.

  Every function returns plain maps and lists whose values Jason can
  encode: dates as ISO-8601 strings, `Decimal`s as strings, tuples as
  lists, unloaded associations as `nil`, structs as maps without
  `__meta__`. Keys are kept as given (atoms stay atoms) — pass the result
  straight to `Jason.encode!/1` or an MCP JSON response.

      %{experiment: TrackExperiment.Json.experiment(exp, latest: summary)}
      TrackExperiment.Json.snapshot(snapshot)
      Enum.map(events, &TrackExperiment.Json.event/1)
  """

  alias TrackExperiment.Schemas.{Arm, Candidate, Event, Experiment, Snapshot}

  @doc """
  An experiment with its arms (controls named by label) and tags.
  `opts`: `:latest` — a snapshot summary (from
  `TrackExperiment.latest_snapshot_summaries/2`) to include as
  `latest_snapshot`.
  """
  def experiment(%Experiment{} = e, opts \\ []) do
    arms = loaded(e.arms)
    labels = Map.new(arms, &{&1.id, &1.label})

    %{
      id: e.id,
      slug: e.slug,
      title: e.title,
      kind: e.kind,
      status: e.status,
      objective: e.objective,
      hypothesis: e.hypothesis,
      requested_by: e.requested_by,
      compare_from: e.compare_from,
      started_at: e.started_at,
      ready_at: e.ready_at,
      concluded_at: e.concluded_at,
      outcome: e.outcome,
      conclusion: e.conclusion,
      learning: e.learning,
      concluded_by: e.concluded_by,
      proposed_outcome: e.proposed_outcome,
      proposed_conclusion: e.proposed_conclusion,
      proposed_by: e.proposed_by,
      proposed_at: e.proposed_at,
      notes: e.notes,
      imported: e.imported,
      parent_experiment_id: e.parent_experiment_id,
      analysis_spec: e.analysis_spec,
      tags: e.tags |> loaded() |> Enum.map(& &1.name),
      arms: Enum.map(arms, &arm(&1, labels)),
      candidates: e.candidates |> loaded() |> Enum.map(&candidate/1),
      latest_snapshot: opts[:latest]
    }
    |> safe()
  end

  @doc """
  An arm. `labels` maps arm ids to labels so the control is named by its
  label (pass `%{}` to get only `control_arm_id`).
  """
  def arm(%Arm{} = a, labels \\ %{}) do
    safe(%{
      id: a.id,
      label: a.label,
      role: a.role,
      group: a.group,
      control: Map.get(labels, a.control_arm_id),
      control_arm_id: a.control_arm_id,
      strategy_version_id: a.strategy_version_id,
      change_description: a.change_description,
      subject: a.subject
    })
  end

  @doc "A screen candidate with its per-window results."
  def candidate(%Candidate{} = c) do
    safe(%{
      id: c.id,
      label: c.label,
      symbols: c.symbols,
      group: c.group,
      verdict: c.verdict,
      results: c.results,
      strategy_version_id: c.strategy_version_id,
      notes: c.notes
    })
  end

  @doc "A log event."
  def event(%Event{} = ev) do
    safe(%{
      kind: ev.kind,
      actor: ev.actor,
      message: ev.message,
      data: ev.data,
      at: ev.inserted_at
    })
  end

  @doc """
  A stored snapshot. `opts`: `report: false` to leave the (large) report
  out, e.g. when listing many snapshots.
  """
  def snapshot(%Snapshot{} = s, opts \\ []) do
    base = %{id: s.id, computed_at: s.computed_at, sessions: s.sessions, ready: s.ready}

    if Keyword.get(opts, :report, true),
      do: safe(Map.put(base, :report, s.report)),
      else: safe(base)
  end

  @doc """
  Any term made JSON-safe — e.g. a `TrackExperiment.preview/2` report,
  which (unlike a stored snapshot) still holds `Date`s and atoms.
  """
  def safe(%Date{} = d), do: Date.to_iso8601(d)
  def safe(%DateTime{} = d), do: DateTime.to_iso8601(d)
  def safe(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d)
  def safe(%Time{} = t), do: Time.to_iso8601(t)
  def safe(%Decimal{} = d), do: Decimal.to_string(d)
  def safe(%Ecto.Association.NotLoaded{}), do: nil
  def safe(%MapSet{} = s), do: s |> MapSet.to_list() |> safe()
  def safe(%_{} = s), do: s |> Map.from_struct() |> Map.drop([:__meta__]) |> safe()
  def safe(m) when is_map(m), do: Map.new(m, fn {k, v} -> {key(k), safe(v)} end)
  def safe(l) when is_list(l), do: Enum.map(l, &safe/1)
  def safe(t) when is_tuple(t), do: t |> Tuple.to_list() |> safe()
  def safe(v) when is_pid(v) or is_reference(v) or is_function(v) or is_port(v), do: inspect(v)
  def safe(v), do: v

  defp key(k) when is_atom(k) or is_binary(k), do: k
  defp key(%Date{} = d), do: Date.to_iso8601(d)
  defp key(k) when is_number(k), do: to_string(k)
  defp key(k), do: inspect(k)

  defp loaded(list) when is_list(list), do: list
  defp loaded(_not_loaded), do: []
end
