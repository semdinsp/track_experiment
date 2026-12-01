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
          analysis_spec: %{metric: "r", min_sessions: 10, decision_looks: [10, 20]},
          arms: [
            %{label: "A", role: "control", strategy_version_id: a},
            %{label: "B", role: "treatment", control: "A", strategy_version_id: b}
          ]
        })

      {:ok, exp} = TrackExperiment.start(exp, actor: "claude")
      {:ok, snapshot} = TrackExperiment.snapshot(exp)        # repeat over time
      {:ok, exp} = TrackExperiment.propose_conclusion(exp, %{outcome: "dropped", conclusion: "..."}, actor: "claude")
      {:ok, exp} = TrackExperiment.conclude(exp, %{outcome: "dropped", conclusion: "...", learning: "..."}, actor: "user")

  ## Trust boundary

  Concluding is the user's call, and the library can't tell an agent
  from a person — `:actor` is whatever the caller passes. Host apps must:

    * expose `conclude/3`, `abort/3` and `import_experiment/2` only to
      the signed-in user's UI, never as MCP tools;
    * give agents `propose_conclusion/3` for the end of a test;
    * set `:actor` from the authenticated session, never from tool input.

  ## Concurrency

  Every status change re-reads the row under `SELECT … FOR UPDATE` and
  checks the **database** status, not the struct the caller holds. A
  stale struct (an open LiveView, a long snapshot, an agent session) gets
  `{:error, {:bad_status, current}}` instead of overwriting a newer
  decision.

  ## Protection

  `protected_version_ids/1` is the set of versions that are arms of an
  active (running or ready) experiment. Retire / promote / lifecycle jobs
  should skip them — this replaces tag-prefix conventions like `ab:`,
  `-control:` and `Experiment-Hold`.
  """

  import Ecto.Query

  require Logger

  alias Ecto.Multi
  alias TrackExperiment.{Analysis, Health, Sessions}
  alias TrackExperiment.Schemas.{Arm, Candidate, Event, Experiment, Snapshot, Tag}

  @preloads [:arms, :tags, :candidates]
  @default_list_limit 500
  @state_keys [:name, :stage, :active?, :retired?, :deleted?]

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
  insensitive), `:limit` (default #{@default_list_limit}).
  """
  def list_experiments(filters \\ [], opts \\ []) do
    Experiment
    |> filter_status(filters[:status])
    |> filter_kind(filters[:kind])
    |> filter_tag(filters[:tag])
    |> filter_search(filters[:search])
    |> order_by([e], desc: e.inserted_at)
    |> limit(^bounded_limit(filters[:limit]))
    |> preload([:tags, :arms])
    |> repo(opts).all()
  end

  defp bounded_limit(n) when is_integer(n) and n > 0, do: min(n, @default_list_limit)
  defp bounded_limit(_), do: @default_list_limit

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

  @doc "An experiment by id or slug, with arms, tags and candidates; `nil` if none."
  def get_experiment(id_or_slug, opts \\ []) do
    query =
      if Experiment.uuid_string?(id_or_slug),
        do: where(Experiment, [e], e.id == ^String.downcase(id_or_slug)),
        # Slugs can't be UUID-shaped (the changeset refuses them), so this
        # lookup is unambiguous.
        else: where(Experiment, [e], e.slug == ^id_or_slug)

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
    |> then(fn q -> if opts[:limit], do: limit(q, ^opts[:limit]), else: q end)
    |> repo(opts).all()
  end

  @doc "The most recent snapshot, or `nil`."
  def latest_snapshot(%Experiment{} = exp, opts \\ []) do
    exp |> list_snapshots(Keyword.put(opts, :limit, 1)) |> List.first()
  end

  @doc """
  A small summary of the newest snapshot of each of `experiment_ids`:
  `%{experiment_id => %{computed_at, sessions, ready, decision_counts}}`
  (experiments with no snapshot are absent). One query that reads only
  those fields out of the report, for list pages. `decision_counts` is
  `nil` for snapshots stored before it was recorded.
  """
  def latest_snapshot_summaries(experiment_ids, opts \\ []) when is_list(experiment_ids) do
    from(s in Snapshot,
      where: s.experiment_id in ^experiment_ids,
      distinct: s.experiment_id,
      order_by: [asc: s.experiment_id, desc: s.computed_at],
      select:
        {s.experiment_id,
         %{
           computed_at: s.computed_at,
           sessions: s.sessions,
           ready: s.ready,
           decision_counts: fragment("?->'decision_counts'", s.report)
         }}
    )
    |> repo(opts).all()
    |> Map.new()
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
  For a "this version is in experiments …" badge. `[]` for a non-UUID.
  """
  def experiments_for_version(version_id, opts \\ []) do
    case Ecto.UUID.cast(version_id) do
      {:ok, vid} ->
        from(a in Arm,
          join: e in assoc(a, :experiment),
          where: a.strategy_version_id == ^vid,
          order_by: [desc: e.inserted_at],
          select: %{experiment: e, arm: a}
        )
        |> repo(opts).all()

      :error ->
        []
    end
  end

  @doc """
  `MapSet` of strategy version ids that are arms of a running or ready
  experiment. Retire/promote/lifecycle jobs should leave these alone.

  Safe to call before the library's migration has run: a missing table
  logs a warning and returns an empty set (any other error raises).
  `protected?/2` and `active_experiment_slugs/2` behave the same way.
  """
  def protected_version_ids(opts \\ []) do
    query =
      from(a in Arm,
        join: e in assoc(a, :experiment),
        where: e.status in ^Experiment.active_statuses() and not is_nil(a.strategy_version_id),
        distinct: true,
        select: a.strategy_version_id
      )

    protection_read(opts, MapSet.new(), fn repo -> query |> repo.all() |> MapSet.new() end)
  end

  @doc """
  Slugs of the running or ready experiments `version_id` is an arm of —
  for a host's "can't retire: arm of …" refusal message. `[]` for a
  non-UUID or an unprotected version.
  """
  def active_experiment_slugs(version_id, opts \\ []) do
    case Ecto.UUID.cast(version_id) do
      {:ok, vid} ->
        query =
          from(a in Arm,
            join: e in assoc(a, :experiment),
            where: e.status in ^Experiment.active_statuses() and a.strategy_version_id == ^vid,
            distinct: true,
            order_by: e.slug,
            select: e.slug
          )

        protection_read(opts, [], &query_all(&1, query))

      :error ->
        []
    end
  end

  @doc "Whether `version_id` is in `protected_version_ids/1`. `false` for a non-UUID."
  def protected?(version_id, opts \\ []) do
    case Ecto.UUID.cast(version_id) do
      {:ok, vid} ->
        query =
          from(a in Arm,
            join: e in assoc(a, :experiment),
            where: e.status in ^Experiment.active_statuses() and a.strategy_version_id == ^vid
          )

        protection_read(opts, false, &query_exists?(&1, query))

      :error ->
        false
    end
  end

  defp query_all(repo, query), do: repo.all(query)
  defp query_exists?(repo, query), do: repo.exists?(query)

  # The protection reads run inside hosts' retire/promote paths, which can
  # execute after a deploy but before the library's migration. A missing
  # table then means "nothing is protected yet": return `empty`, log, and
  # carry on. Only undefined_table is caught; any other error raises.
  #
  # Inside a host transaction a failed statement would abort it (Ecto's
  # nested `transaction/1` is not a savepoint), so the read gets an
  # explicit SAVEPOINT there and is rolled back to it on error.
  @savepoint "track_experiment_protection"

  defp protection_read(opts, empty, fun) do
    repo = repo(opts)

    if repo.in_transaction?() do
      repo.query!("SAVEPOINT #{@savepoint}")

      try do
        result = fun.(repo)
        repo.query!("RELEASE SAVEPOINT #{@savepoint}")
        result
      rescue
        e ->
          repo.query!("ROLLBACK TO SAVEPOINT #{@savepoint}")
          missing_table_or_reraise(e, empty, __STACKTRACE__)
      end
    else
      try do
        fun.(repo)
      rescue
        e -> missing_table_or_reraise(e, empty, __STACKTRACE__)
      end
    end
  end

  defp missing_table_or_reraise(e, empty, stacktrace) do
    if undefined_table?(e) do
      Logger.warning(
        "TrackExperiment: experiment tables missing (migration not run yet?) — " <>
          "treating no versions as protected"
      )

      empty
    else
      reraise e, stacktrace
    end
  end

  # Postgrex isn't a runtime dependency of the library, so match the
  # struct by name rather than by module.
  defp undefined_table?(%{__struct__: Postgrex.Error, postgres: %{code: :undefined_table}}),
    do: true

  defp undefined_table?(_), do: false

  @doc "Concluded experiments that recorded a `learning`, newest first."
  def learnings(opts \\ []) do
    Experiment
    |> where([e], e.status == "concluded" and not is_nil(e.learning) and e.learning != "")
    |> order_by([e], desc_nulls_last: e.concluded_at, desc: e.inserted_at)
    |> preload(:tags)
    |> repo(opts).all()
  end

  @doc "How many concluded experiments recorded a learning."
  def learnings_count(opts \\ []) do
    Experiment
    |> where([e], e.status == "concluded" and not is_nil(e.learning) and e.learning != "")
    |> select([e], count(e.id))
    |> repo(opts).one()
  end

  @doc "Counts by status, e.g. for a Settings card: `%{\"running\" => 3, ...}`."
  def status_counts(opts \\ []) do
    from(e in Experiment, group_by: e.status, select: {e.status, count(e.id)})
    |> repo(opts).all()
    |> Map.new()
  end

  # ── writing: drafts ────────────────────────────────────────────────

  @doc """
  Create a draft. `attrs` may include `:arms` (list of arm attrs),
  `:tags` (list of names) and, for a screen, `:candidates` (list of
  candidate attrs, as `add_candidate/3` takes them: no results or
  verdict yet). A treatment names its control by label with `:control`
  (or `"control"`); the label must be an arm of role `control` in the
  same list. Everything is written in one transaction: an invalid arm or
  candidate writes nothing. Candidates on any other kind are refused with
  `{:error, {:candidates_only_for_screens, kind}}`.
  """
  def create_experiment(attrs, opts \\ []) do
    attrs = normalize(attrs)
    {arms, attrs} = Map.pop(attrs, "arms", [])
    {tags, attrs} = Map.pop(attrs, "tags", [])
    {candidates, attrs} = Map.pop(attrs, "candidates", [])

    with :ok <- check_candidates(attrs["kind"], candidates) do
      Multi.new()
      |> Multi.insert(:experiment, Experiment.create_changeset(attrs))
      |> insert_arms(arms)
      |> insert_candidates(candidates, &Candidate.register_changeset/2)
      |> put_tags_step(tags)
      |> event_step("created", opts)
      |> transact(opts)
    end
  end

  # Candidates only mean something on a screen (Analysis ignores them on
  # every other kind), so refuse them rather than store rows nothing reads.
  defp check_candidates(_kind, empty) when empty in [nil, []], do: :ok

  defp check_candidates("screen", candidates) do
    if is_list(candidates) and Enum.all?(candidates, &is_map/1),
      do: :ok,
      else: {:error, {:invalid_candidates, "must be a list of maps"}}
  end

  defp check_candidates(kind, _candidates), do: {:error, {:candidates_only_for_screens, kind}}

  @doc """
  Record a past experiment as it was: any status (usually `concluded`),
  outcome, dates, arms and — for a screen — `candidates` (each with
  `label`, `symbols`, `group`, `results` per window, `verdict`,
  `strategy_version_id`), marked `imported: true`. Skips the lifecycle
  and the lock. Results are stored as text unless snapshots are taken
  afterwards. User-only (see the trust boundary above).
  """
  def import_experiment(attrs, opts \\ []) do
    attrs = normalize(attrs)
    {arms, attrs} = Map.pop(attrs, "arms", [])
    {tags, attrs} = Map.pop(attrs, "tags", [])
    {candidates, attrs} = Map.pop(attrs, "candidates", [])

    Multi.new()
    |> Multi.insert(:experiment, Experiment.import_changeset(attrs))
    |> insert_arms(arms)
    |> insert_candidates(candidates, &Candidate.changeset/2)
    |> put_tags_step(tags)
    |> event_step("imported", opts, Map.get(attrs, "source_ref"))
    |> transact(opts)
  end

  # Candidates written with the experiment: a draft's initial list
  # (create_experiment/2, registration only), or an imported screen's
  # with its results, so a finished screen can be loaded already
  # concluded (add_candidate/3 and record_candidate_result/5 refuse ended
  # experiments by design).
  defp insert_candidates(multi, candidates, changeset) do
    (candidates || [])
    |> Enum.map(&candidate_attrs/1)
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {attrs, i}, m ->
      Multi.run(m, {:candidate, i}, fn repo, %{experiment: exp} ->
        %Candidate{experiment_id: exp.id}
        |> changeset.(attrs)
        |> repo.insert()
      end)
    end)
  end

  # One preparation for every path that builds a candidate, so a preview
  # can't drift from what create or import stores.
  defp candidate_attrs(raw) do
    raw |> normalize() |> Map.update("results", %{}, &stringify_results/1)
  end

  # Window results arrive with atom or string keys; store them as JSON
  # would (string keys all the way down), like record_candidate_result/5.
  defp stringify_results(results) when is_map(results), do: json_roundtrip(results)
  defp stringify_results(other), do: other

  @doc """
  Edit an experiment. Drafts accept every field; once started the
  pre-registered fields (`Experiment.locked_fields/0`) are rejected —
  record an amendment with `amend/3`, or start a linked experiment. The
  lock is judged on the row's current status, so an edit form opened on
  a draft can't rewrite an experiment that has since started.
  """
  def update_experiment(%Experiment{} = exp, attrs, opts \\ []) do
    attrs = normalize(attrs)
    {tags, attrs} = Map.pop(attrs, "tags")

    exp
    |> guarded(:any, opts, fn fresh -> {:ok, Experiment.update_changeset(fresh, attrs), nil} end)
    |> then(fn m -> if tags, do: put_tags_step(m, tags), else: m end)
    |> transact(opts)
  end

  @doc "Add an arm to a draft."
  def add_arm(%Experiment{} = exp, attrs, opts \\ []) do
    attrs = normalize(attrs)

    Multi.new()
    |> Multi.run(:fresh, fn repo, _ -> lock_status(repo, exp.id, ["draft"]) end)
    |> Multi.run(:arm, fn repo, %{fresh: fresh} ->
      arms = repo.preload(fresh, :arms, force: true).arms

      with {:ok, attrs} <- resolve_control_label(attrs, arms) do
        %Arm{experiment_id: fresh.id}
        |> Arm.changeset(Map.put_new(attrs, "position", length(arms)))
        |> validate_control_in_experiment(arms)
        |> repo.insert()
      end
    end)
    |> repo(opts).transaction()
    |> unwrap(:arm)
  end

  @doc "Remove an arm from a draft."
  def remove_arm(%Experiment{id: exp_id} = exp, %Arm{experiment_id: arm_exp} = arm, opts \\ []) do
    if arm_exp != exp_id do
      {:error, :wrong_experiment}
    else
      Multi.new()
      |> Multi.run(:fresh, fn repo, _ -> lock_status(repo, exp.id, ["draft"]) end)
      |> Multi.run(:arm, fn repo, _ ->
        case repo.get(Arm, arm.id) do
          nil -> {:error, :not_found}
          current -> repo.delete(current)
        end
      end)
      |> repo(opts).transaction()
      |> unwrap(:arm)
    end
  end

  @doc "Replace the experiment's tags with `names` (created as needed)."
  def put_tags(%Experiment{} = exp, names, opts \\ []) do
    Multi.new()
    |> Multi.put(:experiment, exp)
    |> put_tags_step(names)
    |> transact(opts)
  end

  @doc "All experiment tags, by name."
  def list_tags(opts \\ []) do
    Tag |> order_by([t], asc: t.name) |> repo(opts).all()
  end

  # ── lifecycle ──────────────────────────────────────────────────────

  @doc """
  Start a draft: checks it is judgeable, sets `started_at` and (if
  unset) `compare_from` to the **next** session date in the spec's
  timezone — the start day's earlier runs never count — and locks the
  pre-registration. `opts`: `:actor`, `:today` (a `Date` in the session
  timezone, for tests).

  Refuses to lock a spec the adapter can't read out (optional
  `c:TrackExperiment.Outcomes.supports?/1`) and arms whose version is
  missing, retired or deleted (optional `version_states/1`).

  A `compare_from` on or before the start date is allowed (backfills),
  but the `started` event records `retrospective: true` and how many
  sessions before the start count, so the readout's pre-registration
  claim can be judged.
  """
  def start(%Experiment{} = exp, opts \\ []) do
    exp
    |> guarded(["draft"], opts, fn fresh ->
      fresh = repo(opts).preload(fresh, :arms, force: true)

      with :ok <- startable?(fresh),
           :ok <- adapter_supports?(fresh.analysis_spec, opts),
           :ok <- arms_available?(fresh, opts) do
        today = local_today(fresh.analysis_spec, opts)
        compare_from = fresh.compare_from || Date.add(today, 1)
        retrospective = Date.compare(compare_from, today) != :gt

        cs =
          Experiment.status_changeset(fresh, %{
            status: "running",
            started_at: now(),
            compare_from: compare_from
          })

        data =
          if retrospective,
            do: %{retrospective: true, days_before_start: Date.diff(today, compare_from) + 1},
            else: %{retrospective: false}

        message =
          "compare from #{compare_from}" <>
            if(retrospective,
              do: " (retrospective: includes data observed before start)",
              else: ""
            )

        {:ok, cs, {"started", message, data}}
      end
    end)
    |> transact(opts)
  end

  # Optional checks: skipped when no adapter is configured yet.
  defp optional_outcomes(opts),
    do: Keyword.get(opts, :outcomes) || Application.get_env(:track_experiment, :outcomes)

  defp adapter_supports?(spec, opts) do
    adapter = optional_outcomes(opts)

    if adapter && exports?(adapter, :supports?, 1) do
      case adapter.supports?(spec) do
        :ok -> :ok
        {:error, reason} -> {:error, {:unsupported_spec, reason}}
      end
    else
      :ok
    end
  end

  defp arms_available?(%Experiment{arms: arms}, opts) do
    adapter = optional_outcomes(opts)
    ids = arms |> Enum.map(& &1.strategy_version_id) |> Enum.reject(&is_nil/1)

    if adapter != nil and ids != [] and exports?(adapter, :version_states, 1) do
      states =
        ids |> Enum.map(&Sessions.normalize_id/1) |> adapter.version_states() |> sanitize_states()

      Enum.find_value(arms, :ok, fn arm ->
        state =
          arm.strategy_version_id &&
            Map.get(states, Sessions.normalize_id(arm.strategy_version_id))

        cond do
          is_nil(arm.strategy_version_id) -> nil
          is_nil(state) -> {:error, {:arm_unavailable, arm.label, :missing}}
          Map.get(state, :deleted?) -> {:error, {:arm_unavailable, arm.label, :deleted}}
          Map.get(state, :retired?) -> {:error, {:arm_unavailable, arm.label, :retired}}
          true -> nil
        end
      end)
    else
      :ok
    end
  end

  defp startable?(%Experiment{kind: kind}) when kind in ~w(screen observational), do: :ok

  defp startable?(%Experiment{arms: arms}) do
    roles = Enum.map(arms, & &1.role)
    treatments = Enum.filter(arms, &(&1.role == "treatment"))

    cond do
      "treatment" not in roles ->
        {:error, :no_treatment_arm}

      "control" not in roles ->
        {:error, :no_control_arm}

      Enum.any?(arms, &(&1.role in ~w(control treatment) and is_nil(&1.strategy_version_id))) ->
        {:error, :arm_without_version}

      bad = Enum.find(treatments, &(not resolvable_control?(&1, arms))) ->
        {:error, {:no_control_for, bad.label}}

      true ->
        :ok
    end
  end

  defp resolvable_control?(%Arm{control_arm_id: nil}, arms),
    do: Enum.count(arms, &(&1.role == "control")) == 1

  defp resolvable_control?(%Arm{control_arm_id: id}, arms),
    do: Enum.any?(arms, &(&1.id == id and &1.role == "control"))

  @doc """
  Record something about a running or ready experiment without editing
  its pre-registration (an `amendment` event). Drafts are simply edited;
  ended experiments use `note/3`.
  """
  def amend(%Experiment{} = exp, message, opts \\ []) when is_binary(message) do
    with :ok <- status_in(reload(exp.id, opts), ["running", "ready"]) do
      add_event(exp, "amendment", message, opts)
    end
  end

  @doc "Append a free note event (any status, e.g. a post-mortem)."
  def note(%Experiment{} = exp, message, opts \\ []) when is_binary(message) do
    add_event(exp, "note", message, opts)
  end

  @doc """
  An agent's proposed conclusion, for the user to accept in the UI. Does
  not change status; a newer proposal replaces an older one. `attrs`:
  `:outcome`, `:conclusion`.
  """
  def propose_conclusion(%Experiment{} = exp, attrs, opts \\ []) do
    attrs = normalize(attrs)

    exp
    |> guarded(["running", "ready"], opts, fn fresh ->
      cs =
        fresh
        |> Experiment.status_changeset(%{
          proposed_outcome: attrs["outcome"],
          proposed_conclusion: attrs["conclusion"],
          proposed_by: opts[:actor],
          proposed_at: now()
        })
        |> Ecto.Changeset.validate_required([:proposed_outcome])

      {:ok, cs, {"proposed", attrs["conclusion"], %{outcome: attrs["outcome"]}}}
    end)
    |> transact(opts)
  end

  @doc """
  End an experiment with the user's decision. `attrs`: `:outcome`
  (`adopted | dropped | no_difference | inconclusive`), `:conclusion`,
  `:learning` (the lasting rule, e.g. "no regime gating"). Clears any
  pending proposal; the `concluded` event records whether the user
  accepted or overrode it.
  """
  def conclude(%Experiment{} = exp, attrs, opts \\ []) do
    attrs = normalize(attrs)

    exp
    |> guarded(["running", "ready"], opts, fn fresh ->
      cs =
        Experiment.status_changeset(
          fresh,
          Map.merge(clear_proposal(), %{
            status: "concluded",
            concluded_at: now(),
            concluded_by: opts[:actor],
            outcome: attrs["outcome"],
            conclusion: attrs["conclusion"],
            learning: attrs["learning"]
          })
        )

      data = %{
        outcome: attrs["outcome"],
        proposed_outcome: fresh.proposed_outcome,
        accepted_proposal:
          if(fresh.proposed_outcome, do: fresh.proposed_outcome == attrs["outcome"])
      }

      {:ok, cs, {"concluded", attrs["conclusion"], data}}
    end)
    |> transact(opts)
  end

  @doc "Abandon an experiment (broken arms, bad data). Releases protection."
  def abort(%Experiment{} = exp, reason, opts \\ []) do
    exp
    |> guarded(["draft", "running", "ready"], opts, fn fresh ->
      cs =
        Experiment.status_changeset(
          fresh,
          Map.merge(clear_proposal(), %{
            status: "aborted",
            concluded_at: now(),
            concluded_by: opts[:actor],
            conclusion: reason
          })
        )

      {:ok, cs, {"aborted", reason, %{}}}
    end)
    |> transact(opts)
  end

  defp clear_proposal,
    do: %{proposed_outcome: nil, proposed_conclusion: nil, proposed_by: nil, proposed_at: nil}

  # ── readouts ───────────────────────────────────────────────────────

  @doc """
  Compute the readout now without storing it: `{:ok, report}`. Works in
  any status. Uses the experiment as stored, not the caller's struct.

  `opts`:
    * `:until` — a `Date`, or `:last_closed` (the default): today in the
      spec's timezone once the session has closed, else yesterday. The
      close time is `config :track_experiment, session_close: ~T[16:15:00]`
      (local to the spec's timezone; that is the default).
    * `:now` (a `DateTime`) / `:today` (a `Date`) — clock overrides.
    * `:adapter_opts` (map), `:outcomes`, `:repo`.
  """
  def preview(%Experiment{id: id}, opts \\ []) do
    exp = reload(id, opts)
    build_report(exp, opts)
  end

  @doc """
  The readout for experiment attrs that are **not** stored — same shape
  as `create_experiment/2`'s attrs (arms with `control:` labels). Writes
  nothing, so it's safe on a live node, e.g. to check a proposed
  experiment or a parity readout before asking to create it. A screen's
  `candidates` are checked and counted as `create_experiment/2` would
  store them, with the same errors. Returns `{:error, changeset | reason}`
  on invalid attrs.
  """
  def preview_attrs(attrs, opts \\ []) do
    attrs = normalize(attrs)
    {arms, attrs} = Map.pop(attrs, "arms", [])
    {candidates, attrs} = Map.pop(attrs, "candidates", [])

    with :ok <- check_candidates(attrs["kind"], candidates),
         {:ok, exp} <- Ecto.Changeset.apply_action(Experiment.create_changeset(attrs), :validate),
         {:ok, arms} <- unsaved_arms(arms),
         {:ok, candidates} <- unsaved_candidates(candidates) do
      # A throwaway id: nothing is stored, but queries such as the
      # role-conflict check need a non-nil id to exclude "this" experiment.
      build_report(%{exp | id: Ecto.UUID.generate(), arms: arms, candidates: candidates}, opts)
    end
  end

  # The checks create_experiment/2 gets from the registration changeset
  # and the unique (experiment, label) index, without writing; a
  # duplicate label gets the index's changeset error.
  defp unsaved_candidates(candidates) do
    (candidates || [])
    |> Enum.map(&candidate_attrs/1)
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn attrs, {:ok, acc, seen} ->
      cs = Candidate.register_changeset(attrs)

      cs =
        if MapSet.member?(seen, Ecto.Changeset.get_field(cs, :label)),
          do: Ecto.Changeset.add_error(cs, :label, "is already a candidate in this experiment"),
          else: cs

      case Ecto.Changeset.apply_action(cs, :validate) do
        {:error, cs} -> {:halt, {:error, cs}}
        {:ok, cand} -> {:cont, {:ok, [cand | acc], MapSet.put(seen, cand.label)}}
      end
    end)
    |> case do
      {:ok, cands, _} -> {:ok, Enum.reverse(cands)}
      err -> err
    end
  end

  defp unsaved_arms(arms) do
    arms = Enum.map(arms, &normalize/1)

    built =
      Enum.map(arms, fn attrs ->
        cs =
          Arm.changeset(
            %Arm{id: Ecto.UUID.generate()},
            Map.drop(attrs, ["control", "control_arm_id"])
          )

        {attrs, cs}
      end)

    case Enum.find(built, fn {_a, cs} -> not cs.valid? end) do
      {_a, cs} ->
        {:error, cs}

      nil ->
        structs = Enum.map(built, fn {a, cs} -> {a, Ecto.Changeset.apply_changes(cs)} end)
        by_label = Map.new(structs, fn {_a, arm} -> {arm.label, arm} end)

        Enum.reduce_while(structs, {:ok, []}, fn {a, arm}, {:ok, acc} ->
          label = a["control"]

          cond do
            is_nil(label) ->
              {:cont, {:ok, [arm | acc]}}

            match?(%Arm{role: "control"}, by_label[label]) ->
              {:cont, {:ok, [%{arm | control_arm_id: by_label[label].id} | acc]}}

            Map.has_key?(by_label, label) ->
              {:halt, {:error, {:control_label_not_a_control, label}}}

            true ->
              {:halt, {:error, {:unknown_control_label, label}}}
          end
        end)
        |> case do
          {:ok, arms} -> {:ok, Enum.reverse(arms)}
          err -> err
        end
    end
  end

  @doc """
  Compute and store a snapshot of a running or ready experiment. The
  readout uses the experiment as stored (spec, `compare_from`, arms), not
  the caller's struct. The first snapshot that meets the decision floors
  moves a `running` experiment to `ready`. Concluded and aborted
  experiments keep the snapshot their decision was made on: they return
  `{:error, {:bad_status, s}}` — use `preview/2` to look again.

  `opts` as `preview/2`. Returns `{:ok, %Snapshot{}}` with the report as
  stored (string keys).
  """
  def snapshot(%Experiment{id: id}, opts \\ []) do
    started = now()
    exp = reload(id, opts)

    with :ok <- status_in(exp, ["running", "ready"]),
         {:ok, report} <- build_report(exp, opts),
         {:ok, stored} <- encode_report(report) do
      Multi.new()
      |> Multi.run(:fresh, fn repo, _ -> lock_status(repo, id, ["running", "ready"]) end)
      # Concurrent snapshots (two tabs, a tab and the cron job) serialise
      # on the row lock above; the later one sees the earlier one's row and
      # stands down, so one readout is stored per round.
      |> Multi.run(:not_concurrent, fn repo, _ ->
        newer =
          from(s in Snapshot, where: s.experiment_id == ^id and s.computed_at >= ^started)
          |> repo.exists?()

        if newer, do: {:error, :snapshot_in_progress}, else: {:ok, :clear}
      end)
      |> Multi.insert(
        :snapshot,
        Snapshot.changeset(%{
          experiment_id: id,
          computed_at: now(),
          ready: report.ready,
          sessions: report.sessions,
          report: stored
        })
      )
      |> Multi.run(:ready, fn repo, %{fresh: fresh} ->
        maybe_mark_ready(repo, fresh, report, opts)
      end)
      |> maybe_health_event(exp, report, opts)
      |> repo(opts).transaction()
      |> case do
        {:ok, %{snapshot: snap}} -> {:ok, %{snap | report: stored}}
        {:error, _step, reason, _} -> {:error, reason}
      end
    end
  end

  @doc """
  Snapshot every running and ready experiment — the body of a host's
  daily job. Each experiment is snapshotted on its own: a failure (or a
  raise, or an exit) is logged and counted, never stops the rest.

  `opts` are passed to `snapshot/2` (`:until`, `:adapter_opts`,
  `:outcomes`, `:repo`, `:actor`); `:until` defaults to `:last_closed`
  as usual. Returns

      %{ok: [slug], skipped: [{slug, :snapshot_in_progress}], failed: [{slug, reason}]}

  where `skipped` means another snapshot of that experiment was stored at
  the same moment (it did get a readout this round). Don't retry the job
  as a whole: a retry would store a second snapshot for every experiment
  this run already wrote.
  """
  def snapshot_all(opts \\ []) do
    [status: Experiment.active_statuses()]
    |> list_experiments(opts)
    |> Enum.reduce(%{ok: [], skipped: [], failed: []}, fn exp, acc ->
      case safe_snapshot(exp, opts) do
        :ok -> Map.update!(acc, :ok, &[exp.slug | &1])
        {:skipped, reason} -> Map.update!(acc, :skipped, &[{exp.slug, reason} | &1])
        {:failed, reason} -> Map.update!(acc, :failed, &[{exp.slug, reason} | &1])
      end
    end)
    |> Map.new(fn {k, v} -> {k, Enum.reverse(v)} end)
  end

  defp safe_snapshot(exp, opts) do
    case snapshot(exp, opts) do
      {:ok, _} ->
        :ok

      {:error, :snapshot_in_progress} ->
        {:skipped, :snapshot_in_progress}

      {:error, reason} ->
        Logger.warning("TrackExperiment.snapshot_all: #{exp.slug} failed: #{inspect(reason)}")
        {:failed, reason}
    end
  rescue
    e ->
      Logger.error("TrackExperiment.snapshot_all: #{exp.slug} raised: #{Exception.message(e)}")
      {:failed, {:raised, Exception.message(e)}}
  catch
    :exit, reason ->
      Logger.error("TrackExperiment.snapshot_all: #{exp.slug} exited: #{inspect(reason)}")
      {:failed, {:exit, reason}}
  end

  defp status_in(%Experiment{status: s}, allowed) do
    if s in allowed, do: :ok, else: {:error, {:bad_status, s}}
  end

  defp build_report(%Experiment{} = exp, opts) do
    adapter = outcomes(opts)
    spec = exp.analysis_spec

    until =
      case Keyword.get(opts, :until, :last_closed) do
        :last_closed -> last_closed_session(spec, opts)
        %Date{} = d -> d
        nil -> nil
      end

    version_ids =
      exp.arms
      |> Enum.map(& &1.strategy_version_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Sessions.normalize_id/1)
      |> Enum.uniq()

    # The locked spec's options win: a caller may add keys (e.g. a test
    # adapter's data) but can't loosen a pre-registered filter.
    adapter_opts =
      opts
      |> Keyword.get(:adapter_opts, %{})
      |> stringify()
      |> Map.merge(spec.adapter_opts || %{})
      |> Map.merge(%{"compare_from" => exp.compare_from, "until" => until})

    runs = if version_ids == [], do: [], else: adapter.runs(version_ids, spec, adapter_opts)

    states =
      if version_ids != [] and exports?(adapter, :version_states, 1),
        do: version_ids |> adapter.version_states() |> sanitize_states()

    report = Analysis.analyze(exp, runs, until: until, candidates: exp.candidates)
    health = Health.check(report, exp.arms, states) ++ role_conflicts(exp, opts)

    {:ok,
     report
     |> Map.put(:health, health)
     |> Map.put(:version_states, states)
     |> Map.put(:adapter_opts, adapter_opts)}
  end

  # Only the documented keys, scalars only, so the report always encodes.
  defp sanitize_states(states) when is_map(states) do
    Map.new(states, fn {id, state} ->
      {Sessions.normalize_id(id),
       state
       |> Map.new()
       |> Map.take(@state_keys)
       |> Map.filter(fn {_k, v} -> is_binary(v) or is_boolean(v) or is_number(v) or is_nil(v) end)}
    end)
  end

  defp sanitize_states(_), do: nil

  defp encode_report(report) do
    {:ok, json_roundtrip(report)}
  rescue
    e in [Protocol.UndefinedError, Jason.EncodeError] ->
      {:error, {:unencodable_report, Exception.message(e)}}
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

  # `fresh` is the row locked inside this transaction, so a concurrent
  # conclude/abort can't be overwritten and `ready` is recorded once.
  defp maybe_mark_ready(repo, %Experiment{status: "running"} = fresh, %{ready: true}, opts) do
    with {:ok, updated} <-
           repo.update(Experiment.status_changeset(fresh, %{status: "ready", ready_at: now()})),
         {:ok, _} <- repo.insert(event_changeset(fresh, "ready", "decision floors met", opts)) do
      {:ok, updated}
    end
  end

  defp maybe_mark_ready(_repo, fresh, _report, _opts), do: {:ok, fresh}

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

  @doc """
  Add a candidate (symbol/pair/set/pool) to a screen experiment. Allowed
  until the experiment ends. Only registration fields are taken: results
  and the verdict come from `record_candidate_result/5`. Any other kind
  returns `{:error, {:candidates_only_for_screens, kind}}`.
  """
  def add_candidate(%Experiment{} = exp, attrs, opts \\ []) do
    Multi.new()
    |> Multi.run(:fresh, fn repo, _ ->
      with {:ok, fresh} <- lock_status(repo, exp.id, ["draft", "running", "ready"]) do
        if fresh.kind == "screen",
          do: {:ok, fresh},
          else: {:error, {:candidates_only_for_screens, fresh.kind}}
      end
    end)
    |> Multi.insert(
      :candidate,
      Candidate.register_changeset(%Candidate{experiment_id: exp.id}, candidate_attrs(attrs))
    )
    |> repo(opts).transaction()
    |> unwrap(:candidate)
  end

  @doc """
  Record a candidate's result for one window (`"screen"`, `"confirm"`,
  …) and optionally its overall `verdict` / resulting
  `strategy_version_id`. Only while the experiment is running or ready:
  a concluded screen's evidence is frozen.
  """
  def record_candidate_result(%Candidate{} = cand, window, result, attrs \\ %{}, opts \\ [])
      when is_binary(window) and is_map(result) do
    attrs = normalize(attrs)

    # Merge into the row as stored (locked), not the caller's copy, so a
    # second window recorded through a stale struct keeps the first.
    Multi.new()
    |> Multi.run(:fresh, fn repo, _ ->
      lock_status(repo, cand.experiment_id, ["running", "ready"])
    end)
    |> Multi.run(:candidate, fn repo, _ ->
      case Candidate |> where([c], c.id == ^cand.id) |> lock("FOR UPDATE") |> repo.one() do
        nil ->
          {:error, :not_found}

        current ->
          results = Map.put(current.results || %{}, window, json_roundtrip(result))

          current
          |> Candidate.changeset(Map.put(attrs, "results", results))
          |> repo.update()
      end
    end)
    |> repo(opts).transaction()
    |> unwrap(:candidate)
  end

  # ── internals ──────────────────────────────────────────────────────

  defp reload(id, opts) do
    Experiment |> where([e], e.id == ^id) |> preload(^@preloads) |> repo(opts).one!()
  end

  defp lock_status(repo, id, allowed) do
    case Experiment |> where([e], e.id == ^id) |> lock("FOR UPDATE") |> repo.one() do
      nil ->
        {:error, :not_found}

      %Experiment{status: s} = fresh ->
        if allowed == :any or s in allowed, do: {:ok, fresh}, else: {:error, {:bad_status, s}}
    end
  end

  # Lock the row, check its *current* status, build the change from it,
  # write it and log the event — all in one transaction. `build` returns
  # `{:ok, changeset, {kind, message, data} | nil}` or `{:error, reason}`.
  defp guarded(%Experiment{id: id}, allowed, opts, build) do
    Multi.new()
    |> Multi.run(:fresh, fn repo, _ -> lock_status(repo, id, allowed) end)
    |> Multi.run(:built, fn _repo, %{fresh: fresh} ->
      case build.(fresh) do
        {:ok, cs, event} -> {:ok, {cs, event}}
        {:error, _} = err -> err
      end
    end)
    |> Multi.run(:experiment, fn repo, %{built: {cs, _}} -> repo.update(cs) end)
    |> Multi.run(:event, fn repo, %{built: {_, event}, experiment: exp} ->
      case event do
        nil ->
          {:ok, nil}

        {kind, message, data} ->
          repo.insert(event_changeset(exp, kind, message, opts, json_roundtrip(data)))
      end
    end)
  end

  defp unwrap({:ok, changes}, key), do: {:ok, Map.fetch!(changes, key)}
  defp unwrap({:error, _step, reason, _}, _key), do: {:error, reason}

  defp insert_arms(multi, arms) do
    arms = Enum.map(arms, &normalize/1)

    arms
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {arm, i}, m ->
      Multi.run(m, {:arm, i}, fn repo, %{experiment: exp} ->
        %Arm{experiment_id: exp.id}
        |> Arm.changeset(
          arm
          |> Map.drop(["control", "control_arm_id"])
          |> Map.put_new("position", i)
        )
        |> repo.insert()
      end)
    end)
    |> Multi.run(:arm_controls, fn repo, changes ->
      inserted =
        changes
        |> Enum.filter(fn {k, _} -> match?({:arm, _}, k) end)
        |> Map.new(fn {{:arm, i}, arm} -> {i, arm} end)

      by_label = Map.new(inserted, fn {_i, a} -> {a.label, a} end)

      arms
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {attrs, i}, {:ok, acc} ->
        cond do
          attrs["control_arm_id"] ->
            {:halt, {:error, {:use_control_label, inserted[i].label}}}

          is_nil(attrs["control"]) ->
            {:cont, {:ok, acc}}

          true ->
            case Map.fetch(by_label, attrs["control"]) do
              {:ok, %Arm{role: "control"} = control} ->
                {:ok, updated} =
                  inserted[i]
                  |> Ecto.Changeset.change(control_arm_id: control.id)
                  |> repo.update()

                {:cont, {:ok, [updated | acc]}}

              {:ok, _not_control} ->
                {:halt, {:error, {:control_label_not_a_control, attrs["control"]}}}

              :error ->
                {:halt, {:error, {:unknown_control_label, attrs["control"]}}}
            end
        end
      end)
    end)
  end

  defp resolve_control_label(%{"control" => label} = attrs, arms) when is_binary(label) do
    case Enum.find(arms, &(&1.label == label)) do
      nil ->
        {:error, {:unknown_control_label, label}}

      %Arm{role: "control"} = arm ->
        {:ok, attrs |> Map.delete("control") |> Map.put("control_arm_id", arm.id)}

      _ ->
        {:error, {:control_label_not_a_control, label}}
    end
  end

  defp resolve_control_label(attrs, _arms), do: {:ok, attrs}

  defp validate_control_in_experiment(cs, arms) do
    case Ecto.Changeset.get_field(cs, :control_arm_id) do
      nil ->
        cs

      id ->
        if Enum.any?(arms, &(&1.id == id and &1.role == "control")),
          do: cs,
          else:
            Ecto.Changeset.add_error(
              cs,
              :control_arm_id,
              "is not a control arm of this experiment"
            )
    end
  end

  defp put_tags_step(multi, names) do
    # Sorted so concurrent writers upsert shared tags in the same order
    # (no lock-order deadlock).
    names =
      (names || [])
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.sort()

    Multi.run(multi, :tags, fn repo, %{experiment: exp} ->
      names
      |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
        case get_or_create_tag(repo, name) do
          {:ok, tag} -> {:cont, {:ok, [tag | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, tags} ->
          exp
          |> repo.preload(:tags, force: true)
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.put_assoc(:tags, Enum.reverse(tags))
          |> repo.update()

        err ->
          err
      end
    end)
  end

  defp get_or_create_tag(repo, name) do
    Tag.changeset(%{name: name})
    |> repo.insert(on_conflict: [set: [name: name]], conflict_target: :name, returning: true)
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

  @default_close ~T[16:15:00]

  # Today in the session timezone once today's session has closed
  # (configurable `:session_close`), otherwise yesterday. With only a
  # `:today` override (tests), yesterday.
  defp last_closed_session(spec, opts) do
    case {opts[:now], opts[:today]} do
      {nil, %Date{} = today} ->
        Date.add(today, -1)

      {now, _} ->
        local = (now || DateTime.utc_now()) |> DateTime.shift_zone!(spec.session_timezone)
        close = Application.get_env(:track_experiment, :session_close, @default_close)
        date = DateTime.to_date(local)
        if Time.compare(DateTime.to_time(local), close) == :lt, do: Date.add(date, -1), else: date
    end
  end

  # Optional adapter callbacks. `function_exported?/3` is false for a
  # module that isn't loaded yet — the norm in interactive mode
  # (`iex -S mix`, how the live apps run) until its first call — so load
  # it first, or start/2 would silently skip its safety checks.
  defp exports?(mod, fun, arity),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)

  defp local_today(spec, opts) do
    Keyword.get_lazy(opts, :today, fn ->
      DateTime.utc_now() |> DateTime.shift_zone!(spec.session_timezone) |> DateTime.to_date()
    end)
  end

  defp now, do: DateTime.utc_now()

  defp normalize(attrs) when is_map(attrs) do
    Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
  end

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp stringify(list) when is_list(list), do: list |> Map.new() |> stringify()

  @doc false
  def json_roundtrip(term), do: term |> Jason.encode!() |> Jason.decode!()
end
