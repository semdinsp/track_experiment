defmodule TrackExperiment do
  @moduledoc """
  Experiment tracking for the trading apps: what was tested, why, how it
  was to be judged, what the data said over time, and what was decided
  and learned.

  Each host app keeps its own experiments in its own database. Configure:

      config :track_experiment,
        repo: MyApp.Repo,
        outcomes: MyApp.ExperimentOutcomes   # implements TrackExperiment.Outcomes

  Every function also takes `repo:` / `outcomes:` in `opts`, which win
  over the config.

  ## Typical flow

      {:ok, exp} =
        TrackExperiment.create_experiment(%{
          slug: "stop-ab-2026-11-27",
          title: "Stop sizing A/B on 83e0",
          kind: "paired_ab",
          hypothesis: "...",
          compare_from: ~D[2026-11-30],
          analysis_spec: %{metric: "r", min_sessions: 10, level: :p90},
          arms: [
            %{label: "A", role: "control", strategy_version_id: a},
            %{label: "B", role: "treatment", control: "A", strategy_version_id: b}
          ]
        })

      {:ok, exp} = TrackExperiment.start(exp, actor: "claude")
      {:ok, snapshot} = TrackExperiment.snapshot(exp)        # repeat over time
      {:ok, exp} = TrackExperiment.propose_conclusion(exp, %{outcome: "dropped", conclusion: "..."}, actor: "claude")
      {:ok, exp} = TrackExperiment.conclude(exp, %{outcome: "dropped", conclusion: "...", learning: "..."}, actor: "user")

  Concluding is the user's call: wire `conclude/3` to the UI and give
  agents/MCP only `propose_conclusion/3`.

  ## Protection

  `protected_version_ids/1` is the set of versions that are arms of an
  active (running or ready) experiment. Retire / promote / lifecycle jobs
  should skip them — this replaces tag-prefix conventions like `ab:`,
  `-control:` and `Experiment-Hold`.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias TrackExperiment.{Analysis, Health}
  alias TrackExperiment.Schemas.{Arm, Candidate, Event, Experiment, Snapshot, Tag}

  @preloads [:arms, :tags, :candidates]

  # ── config ─────────────────────────────────────────────────────────

  @doc false
  def repo(opts \\ []) do
    Keyword.get(opts, :repo) || Application.get_env(:track_experiment, :repo) ||
      raise ArgumentError, "configure `config :track_experiment, repo: MyApp.Repo`"
  end

  @doc false
  def outcomes(opts \\ []) do
    Keyword.get(opts, :outcomes) || Application.get_env(:track_experiment, :outcomes) ||
      raise ArgumentError,
            "configure `config :track_experiment, outcomes: MyApp.ExperimentOutcomes`"
  end

  # ── reading ────────────────────────────────────────────────────────

  @doc """
  Experiments, newest first. `filters`: `:status` (string or list),
  `:kind`, `:tag` (tag name), `:search` (title/slug/hypothesis, case
  insensitive), `:limit`.
  """
  def list_experiments(filters \\ [], opts \\ []) do
    Experiment
    |> filter_status(filters[:status])
    |> filter_kind(filters[:kind])
    |> filter_tag(filters[:tag])
    |> filter_search(filters[:search])
    |> order_by([e], desc: e.inserted_at)
    |> limit_if(filters[:limit])
    |> preload([:tags, :arms])
    |> repo(opts).all()
  end

  defp filter_status(q, nil), do: q
  defp filter_status(q, s) when is_list(s), do: where(q, [e], e.status in ^s)
  defp filter_status(q, s), do: where(q, [e], e.status == ^s)

  defp filter_kind(q, nil), do: q
  defp filter_kind(q, k), do: where(q, [e], e.kind == ^k)

  defp filter_tag(q, nil), do: q

  defp filter_tag(q, name) do
    where(
      q,
      [e],
      e.id in subquery(
        from(t in "experiment_taggings",
          join: tag in Tag,
          on: tag.id == t.tag_id,
          where: tag.name == ^name,
          select: t.experiment_id
        )
      )
    )
  end

  defp filter_search(q, nil), do: q
  defp filter_search(q, ""), do: q

  defp filter_search(q, term) do
    like = "%" <> String.replace(term, ~r/[\\%_]/, "\\\\\\0") <> "%"

    where(
      q,
      [e],
      ilike(e.title, ^like) or ilike(e.slug, ^like) or ilike(e.hypothesis, ^like)
    )
  end

  defp limit_if(q, nil), do: q
  defp limit_if(q, n), do: limit(q, ^n)

  @doc "An experiment by id or slug, with arms, tags and candidates; `nil` if none."
  def get_experiment(id_or_slug, opts \\ []) do
    query =
      case Ecto.UUID.cast(id_or_slug) do
        {:ok, uuid} -> where(Experiment, [e], e.id == ^uuid)
        :error -> where(Experiment, [e], e.slug == ^id_or_slug)
      end

    query |> preload(^@preloads) |> repo(opts).one()
  end

  @doc "Like `get_experiment/2` but raises."
  def get_experiment!(id_or_slug, opts \\ []) do
    get_experiment(id_or_slug, opts) ||
      raise Ecto.NoResultsError, queryable: Experiment
  end

  @doc "Snapshots of an experiment, newest first."
  def list_snapshots(%Experiment{id: id}, opts \\ []) do
    Snapshot
    |> where([s], s.experiment_id == ^id)
    |> order_by([s], desc: s.computed_at)
    |> limit_if(opts[:limit])
    |> repo(opts).all()
  end

  @doc "The most recent snapshot, or `nil`."
  def latest_snapshot(%Experiment{} = exp, opts \\ []) do
    exp |> list_snapshots(Keyword.put(opts, :limit, 1)) |> List.first()
  end

  @doc "Events of an experiment, newest first."
  def list_events(%Experiment{id: id}, opts \\ []) do
    Event
    |> where([e], e.experiment_id == ^id)
    |> order_by([e], desc: e.inserted_at)
    |> repo(opts).all()
  end

  @doc "Experiments whose `parent_experiment_id` is this one (follow-ups)."
  def children(%Experiment{id: id}, opts \\ []) do
    Experiment
    |> where([e], e.parent_experiment_id == ^id)
    |> order_by([e], asc: e.inserted_at)
    |> repo(opts).all()
  end

  @doc """
  Every arm the version is in, across experiments of any status:
  `[%{experiment: %Experiment{}, arm: %Arm{}}]`, newest experiment first.
  For a "this version is in experiments …" badge.
  """
  def experiments_for_version(version_id, opts \\ []) do
    from(a in Arm,
      join: e in assoc(a, :experiment),
      where: a.strategy_version_id == ^version_id,
      order_by: [desc: e.inserted_at],
      select: %{experiment: e, arm: a}
    )
    |> repo(opts).all()
  end

  @doc """
  `MapSet` of strategy version ids that are arms of a running or ready
  experiment. Retire/promote/lifecycle jobs should leave these alone.
  """
  def protected_version_ids(opts \\ []) do
    from(a in Arm,
      join: e in assoc(a, :experiment),
      where: e.status in ^Experiment.active_statuses() and not is_nil(a.strategy_version_id),
      distinct: true,
      select: a.strategy_version_id
    )
    |> repo(opts).all()
    |> MapSet.new()
  end

  @doc "Whether `version_id` is in `protected_version_ids/1`."
  def protected?(version_id, opts \\ []) do
    from(a in Arm,
      join: e in assoc(a, :experiment),
      where: e.status in ^Experiment.active_statuses() and a.strategy_version_id == ^version_id
    )
    |> repo(opts).exists?()
  end

  @doc "Concluded experiments that recorded a `learning`, newest first."
  def learnings(opts \\ []) do
    Experiment
    |> where([e], e.status == "concluded" and not is_nil(e.learning) and e.learning != "")
    |> order_by([e], desc_nulls_last: e.concluded_at, desc: e.inserted_at)
    |> preload(:tags)
    |> repo(opts).all()
  end

  @doc "Counts by status, e.g. for a Settings card: `%{\"running\" => 3, ...}`."
  def status_counts(opts \\ []) do
    from(e in Experiment, group_by: e.status, select: {e.status, count(e.id)})
    |> repo(opts).all()
    |> Map.new()
  end

  # ── writing: drafts ────────────────────────────────────────────────

  @doc """
  Create a draft. `attrs` may include `:arms` (list of arm attrs) and
  `:tags` (list of names). An arm may name its control by label with
  `:control` (or `"control"`) instead of `:control_arm_id`.
  """
  def create_experiment(attrs, opts \\ []) do
    attrs = normalize(attrs)
    {arms, attrs} = Map.pop(attrs, "arms", [])
    {tags, attrs} = Map.pop(attrs, "tags", [])

    Multi.new()
    |> Multi.insert(:experiment, Experiment.create_changeset(attrs))
    |> insert_arms(arms)
    |> put_tags_step(tags, opts)
    |> event_step("created", opts)
    |> transact(opts)
  end

  @doc """
  Record a past experiment as it was: any status (usually `concluded`),
  outcome, dates and arms, marked `imported: true`. Skips the lifecycle
  and the lock. Results are stored as text unless snapshots are taken
  afterwards.
  """
  def import_experiment(attrs, opts \\ []) do
    attrs = normalize(attrs)
    {arms, attrs} = Map.pop(attrs, "arms", [])
    {tags, attrs} = Map.pop(attrs, "tags", [])

    Multi.new()
    |> Multi.insert(:experiment, Experiment.import_changeset(attrs))
    |> insert_arms(arms)
    |> put_tags_step(tags, opts)
    |> event_step("imported", opts, Map.get(attrs, "source_ref"))
    |> transact(opts)
  end

  @doc """
  Edit an experiment. Drafts accept every field; once started the
  pre-registered fields (`Experiment.locked_fields/0`) are rejected —
  record an amendment with `amend/3`, or start a linked experiment.
  """
  def update_experiment(%Experiment{} = exp, attrs, opts \\ []) do
    attrs = normalize(attrs)
    {tags, attrs} = Map.pop(attrs, "tags")

    Multi.new()
    |> Multi.update(:experiment, Experiment.update_changeset(exp, attrs))
    |> then(fn m -> if tags, do: put_tags_step(m, tags, opts), else: m end)
    |> transact(opts)
  end

  @doc "Add an arm to a draft."
  def add_arm(exp, attrs, opts \\ [])

  def add_arm(%Experiment{status: "draft"} = exp, attrs, opts) do
    attrs = normalize(attrs)
    arms = repo(opts).preload(exp, :arms, force: true).arms

    with {:ok, attrs} <- resolve_control_label(attrs, arms) do
      %Arm{experiment_id: exp.id}
      |> Arm.changeset(Map.put_new(attrs, "position", length(arms)))
      |> validate_control_in_experiment(arms)
      |> repo(opts).insert()
    end
  end

  def add_arm(%Experiment{}, _attrs, _opts), do: {:error, :locked}

  @doc "Remove an arm from a draft."
  def remove_arm(exp, arm, opts \\ [])

  def remove_arm(
        %Experiment{status: "draft", id: exp_id},
        %Arm{experiment_id: exp_id} = arm,
        opts
      ) do
    repo(opts).delete(arm)
  end

  def remove_arm(%Experiment{}, %Arm{}, _opts), do: {:error, :locked}

  @doc "Replace the experiment's tags with `names` (created as needed)."
  def put_tags(%Experiment{} = exp, names, opts \\ []) do
    Multi.new()
    |> Multi.put(:experiment, exp)
    |> put_tags_step(names, opts)
    |> transact(opts)
  end

  @doc "All experiment tags, by name."
  def list_tags(opts \\ []) do
    Tag |> order_by([t], asc: t.name) |> repo(opts).all()
  end

  # ── lifecycle ──────────────────────────────────────────────────────

  @doc """
  Start a draft: checks it is judgeable, sets `started_at` and (if
  unset) `compare_from` to today (UTC), and locks the pre-registration.
  `opts`: `:actor`, `:today` (a `Date`, for tests).
  """
  def start(exp, opts \\ [])

  def start(%Experiment{status: "draft"} = exp, opts) do
    exp = repo(opts).preload(exp, :arms, force: true)

    with :ok <- startable?(exp) do
      today = Keyword.get(opts, :today, Date.utc_today())

      changes = %{
        status: "running",
        started_at: now(),
        compare_from: exp.compare_from || today
      }

      exp
      |> transition(changes, "started", opts, "compare from #{changes.compare_from}")
    end
  end

  def start(%Experiment{status: s}, _opts), do: {:error, {:bad_status, s}}

  defp startable?(%Experiment{kind: kind}) when kind in ~w(screen observational), do: :ok

  defp startable?(%Experiment{arms: arms}) do
    roles = Enum.map(arms, & &1.role)

    cond do
      "treatment" not in roles ->
        {:error, :no_treatment_arm}

      "control" not in roles ->
        {:error, :no_control_arm}

      Enum.any?(arms, &(&1.role in ~w(control treatment) and is_nil(&1.strategy_version_id))) ->
        {:error, :arm_without_version}

      true ->
        :ok
    end
  end

  @doc """
  Record something about a started experiment without editing its
  pre-registration (an `amendment` event).
  """
  def amend(%Experiment{} = exp, message, opts \\ []) when is_binary(message) do
    add_event(exp, "amendment", message, opts)
  end

  @doc "Append a free note event."
  def note(%Experiment{} = exp, message, opts \\ []) when is_binary(message) do
    add_event(exp, "note", message, opts)
  end

  @doc """
  An agent's proposed conclusion, for the user to accept in the UI. Does
  not change status. `attrs`: `:outcome`, `:conclusion`.
  """
  def propose_conclusion(exp, attrs, opts \\ [])

  def propose_conclusion(%Experiment{status: s} = exp, attrs, opts)
      when s in ["running", "ready"] do
    attrs = normalize(attrs)

    exp
    |> Experiment.status_changeset(%{
      proposed_outcome: attrs["outcome"],
      proposed_conclusion: attrs["conclusion"],
      proposed_by: opts[:actor],
      proposed_at: now()
    })
    |> Ecto.Changeset.validate_required([:proposed_outcome])
    |> update_with_event("proposed", opts, attrs["conclusion"], %{outcome: attrs["outcome"]})
  end

  def propose_conclusion(%Experiment{status: s}, _attrs, _opts), do: {:error, {:bad_status, s}}

  @doc """
  End an experiment with the user's decision. `attrs`: `:outcome`
  (`adopted | dropped | no_difference | inconclusive`), `:conclusion`,
  `:learning` (the lasting rule, e.g. "no regime gating").
  """
  def conclude(exp, attrs, opts \\ [])

  def conclude(%Experiment{status: s} = exp, attrs, opts) when s in ["running", "ready"] do
    attrs = normalize(attrs)

    exp
    |> Experiment.status_changeset(%{
      status: "concluded",
      concluded_at: now(),
      concluded_by: opts[:actor],
      outcome: attrs["outcome"],
      conclusion: attrs["conclusion"],
      learning: attrs["learning"]
    })
    |> update_with_event("concluded", opts, attrs["conclusion"], %{outcome: attrs["outcome"]})
  end

  def conclude(%Experiment{status: s}, _attrs, _opts), do: {:error, {:bad_status, s}}

  @doc "Abandon an experiment (broken arms, bad data). Releases protection."
  def abort(exp, reason, opts \\ [])

  def abort(%Experiment{status: s} = exp, reason, opts) when s in ["draft", "running", "ready"] do
    exp
    |> Experiment.status_changeset(%{
      status: "aborted",
      concluded_at: now(),
      concluded_by: opts[:actor],
      conclusion: reason
    })
    |> update_with_event("aborted", opts, reason, %{})
  end

  def abort(%Experiment{status: s}, _reason, _opts), do: {:error, {:bad_status, s}}

  # ── readouts ───────────────────────────────────────────────────────

  @doc """
  Compute the readout now without storing it: `{:ok, report}`.
  `opts`: `:until` (`Date`), `:adapter_opts` (map), `:outcomes`, `:repo`.
  """
  def preview(%Experiment{} = exp, opts \\ []) do
    exp = repo(opts).preload(exp, [:arms, :candidates], force: true)
    {:ok, build_report(exp, opts)}
  end

  @doc """
  Compute and store a snapshot. The first snapshot that meets the
  decision rule's floors moves a `running` experiment to `ready`.
  Returns `{:ok, %Snapshot{}}` with the report as stored (string keys).
  """
  def snapshot(%Experiment{} = exp, opts \\ []) do
    exp = repo(opts).preload(exp, [:arms, :candidates], force: true)
    report = build_report(exp, opts)
    stored = json_roundtrip(report)

    Multi.new()
    |> Multi.insert(
      :snapshot,
      Snapshot.changeset(%{
        experiment_id: exp.id,
        computed_at: now(),
        ready: report.ready,
        sessions: report.sessions,
        report: stored
      })
    )
    |> maybe_mark_ready(exp, report, opts)
    |> maybe_health_event(exp, report, opts)
    |> repo(opts).transaction()
    |> case do
      {:ok, %{snapshot: snap}} -> {:ok, %{snap | report: stored}}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  defp build_report(%Experiment{} = exp, opts) do
    adapter = outcomes(opts)
    spec = exp.analysis_spec

    version_ids =
      exp.arms |> Enum.map(& &1.strategy_version_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    adapter_opts =
      Map.merge(spec.adapter_opts || %{}, Map.new(Keyword.get(opts, :adapter_opts, %{})))

    runs = if version_ids == [], do: [], else: adapter.runs(version_ids, spec, adapter_opts)

    states =
      if version_ids != [] and function_exported?(adapter, :version_states, 1),
        do: adapter.version_states(version_ids)

    report = Analysis.analyze(exp, runs, until: opts[:until], candidates: exp.candidates)
    health = Health.check(report, exp.arms, states) ++ role_conflicts(exp, opts)

    report
    |> Map.put(:health, health)
    |> Map.put(:version_states, states)
  end

  @doc false
  def role_conflicts(%Experiment{id: id, arms: arms}, opts) do
    by_version =
      arms
      |> Enum.reject(&is_nil(&1.strategy_version_id))
      |> Map.new(&{&1.strategy_version_id, &1})

    if by_version == %{} do
      []
    else
      from(a in Arm,
        join: e in assoc(a, :experiment),
        where:
          e.id != ^id and e.status in ^Experiment.active_statuses() and
            a.strategy_version_id in ^Map.keys(by_version),
        select: {a.strategy_version_id, a.role, e.slug}
      )
      |> repo(opts).all()
      |> Enum.filter(fn {vid, role, _slug} -> by_version[vid].role != role end)
      |> Enum.map(fn {vid, role, slug} ->
        Health.warning(
          :role_conflict,
          by_version[vid].label,
          "also the #{role} in active experiment #{slug}"
        )
      end)
    end
  end

  defp maybe_mark_ready(multi, %Experiment{status: "running"} = exp, %{ready: true}, opts) do
    multi
    |> Multi.update(:ready, Experiment.status_changeset(exp, %{status: "ready", ready_at: now()}))
    |> Multi.insert(:ready_event, event_changeset(exp, "ready", "decision floors met", opts))
  end

  defp maybe_mark_ready(multi, _exp, _report, _opts), do: multi

  defp maybe_health_event(multi, _exp, %{health: []}, _opts), do: multi

  defp maybe_health_event(multi, exp, %{health: health}, opts) do
    msg = Enum.map_join(health, "; ", &"#{&1.arm}: #{&1.code}")

    Multi.insert(
      multi,
      :health_event,
      event_changeset(exp, "health", msg, opts, %{warnings: json_roundtrip(health)})
    )
  end

  # ── screens ────────────────────────────────────────────────────────

  @doc "Add a candidate (symbol/pair/set/pool) to a screen experiment."
  def add_candidate(%Experiment{} = exp, attrs, opts \\ []) do
    %Candidate{experiment_id: exp.id}
    |> Candidate.changeset(normalize(attrs))
    |> repo(opts).insert()
  end

  @doc """
  Record a candidate's result for one window (`"screen"`, `"confirm"`,
  …) and optionally its overall `verdict` / resulting
  `strategy_version_id`.
  """
  def record_candidate_result(%Candidate{} = cand, window, result, attrs \\ %{}, opts \\ [])
      when is_binary(window) and is_map(result) do
    attrs = normalize(attrs)
    results = Map.put(cand.results || %{}, window, json_roundtrip(result))

    cand
    |> Candidate.changeset(Map.put(attrs, "results", results))
    |> repo(opts).update()
  end

  # ── internals ──────────────────────────────────────────────────────

  defp insert_arms(multi, arms) do
    arms
    |> Enum.map(&normalize/1)
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {arm, i}, m ->
      Multi.run(m, {:arm, i}, fn repo, %{experiment: exp} ->
        %Arm{experiment_id: exp.id}
        |> Arm.changeset(arm |> Map.delete("control") |> Map.put_new("position", i))
        |> repo.insert()
      end)
    end)
    |> Multi.run(:arm_controls, fn repo, changes ->
      inserted =
        changes
        |> Enum.filter(fn {k, _} -> match?({:arm, _}, k) end)
        |> Enum.map(fn {{:arm, i}, arm} -> {i, arm} end)
        |> Map.new()

      by_label = Map.new(inserted, fn {_i, a} -> {a.label, a} end)

      arms
      |> Enum.map(&normalize/1)
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {attrs, i}, {:ok, acc} ->
        case attrs["control"] do
          nil ->
            {:cont, {:ok, acc}}

          label ->
            case Map.fetch(by_label, label) do
              {:ok, control} ->
                {:ok, updated} =
                  inserted[i]
                  |> Ecto.Changeset.change(control_arm_id: control.id)
                  |> repo.update()

                {:cont, {:ok, [updated | acc]}}

              :error ->
                {:halt, {:error, {:unknown_control_label, label}}}
            end
        end
      end)
    end)
  end

  defp resolve_control_label(%{"control" => label} = attrs, arms) when is_binary(label) do
    case Enum.find(arms, &(&1.label == label)) do
      nil -> {:error, {:unknown_control_label, label}}
      arm -> {:ok, attrs |> Map.delete("control") |> Map.put("control_arm_id", arm.id)}
    end
  end

  defp resolve_control_label(attrs, _arms), do: {:ok, attrs}

  defp validate_control_in_experiment(cs, arms) do
    case Ecto.Changeset.get_field(cs, :control_arm_id) do
      nil ->
        cs

      id ->
        if Enum.any?(arms, &(&1.id == id)),
          do: cs,
          else: Ecto.Changeset.add_error(cs, :control_arm_id, "is not an arm of this experiment")
    end
  end

  defp put_tags_step(multi, names, _opts) do
    names = names |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    Multi.run(multi, :tags, fn repo, %{experiment: exp} ->
      tags = Enum.map(names, &get_or_create_tag(repo, &1))

      exp
      |> repo.preload(:tags, force: true)
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_assoc(:tags, tags)
      |> repo.update()
    end)
  end

  defp get_or_create_tag(repo, name) do
    repo.insert!(Tag.changeset(%{name: name}),
      on_conflict: [set: [name: name]],
      conflict_target: :name,
      returning: true
    )
  end

  defp event_step(multi, kind, opts, message \\ nil) do
    Multi.insert(multi, :event, fn %{experiment: exp} ->
      event_changeset(exp, kind, message, opts)
    end)
  end

  defp transact(multi, opts) do
    case repo(opts).transaction(multi) do
      {:ok, %{experiment: exp}} -> {:ok, repo(opts).preload(exp, @preloads, force: true)}
      {:error, _step, reason, _} -> {:error, reason}
    end
  end

  defp transition(exp, changes, kind, opts, message) do
    exp
    |> Experiment.status_changeset(changes)
    |> update_with_event(kind, opts, message, %{})
  end

  defp update_with_event(changeset, kind, opts, message, data) do
    Multi.new()
    |> Multi.update(:experiment, changeset)
    |> Multi.insert(:event, fn %{experiment: exp} ->
      event_changeset(exp, kind, message, opts, json_roundtrip(data))
    end)
    |> transact(opts)
  end

  defp add_event(exp, kind, message, opts) do
    exp |> event_changeset(kind, message, opts) |> repo(opts).insert()
  end

  defp event_changeset(exp, kind, message, opts, data \\ %{}) do
    Event.changeset(%{
      experiment_id: exp.id,
      kind: kind,
      actor: opts[:actor],
      message: message,
      data: data
    })
  end

  defp now, do: DateTime.utc_now()

  defp normalize(attrs) when is_map(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end

  @doc false
  def json_roundtrip(term), do: term |> Jason.encode!() |> Jason.decode!()
end
