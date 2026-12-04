defmodule Cympho.Issues do
  @moduledoc """
  The Issues context for managing issues and their CRUD operations.
  """
  import Ecto.Query, warn: false
  import Ecto.Changeset, only: [optimistic_lock: 2]
  require Logger
  alias Cympho.Repo
  alias Cympho.Issues.Issue
  alias Cympho.Issues.Swarm
  alias Cympho.Issues.StateMachine
  alias Cympho.Issues.ExecutionState
  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Approvals
  alias Cympho.Comments
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.IssueDigest
  alias Cympho.Github
  alias Cympho.PullRequestContract
  alias Cympho.Projects.Project
  alias Cympho.Activities
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.ExecutionPolicies
  alias Cympho.ExecutionPolicies.ExecutionPolicy
  alias Cympho.Wakes
  alias Cympho.Labels.Label
  alias Cympho.Goals
  alias Cympho.WorkProducts
  alias Cympho.Workspaces

  # Hard upper bound for unbounded issue listings. The kanban/search callers
  # pass a company filter but otherwise have no `LIMIT`; without a safety cap
  # a 100k-issue company would load the entire table into memory on each
  # mount. Override with `%{limit: n}` if a caller genuinely needs more.
  @list_issues_safety_cap 5_000
  @owner_acceptance_success_statuses ~w(completed succeeded)
  @active_run_statuses ~w(pending queued running)
  @terminal_issue_statuses [:done, :cancelled]

  def list_issues(opts \\ %{}) do
    cap = Map.get(opts, :limit, @list_issues_safety_cap)

    Issue
    |> maybe_filter_by_company(opts)
    |> maybe_filter_by_project(opts)
    |> maybe_filter_by_labels(opts)
    |> limit(^cap)
    |> Repo.all()
    |> Repo.preload([:comments, :blocked_by, :blocks, :assignee, :labels, :goal])
  end

  @doc """
  Lists open issues assigned directly to a human user.

  This powers the board/operator "Needs my action" queue. It is intentionally
  issue-backed rather than notification-backed so human blockers do not get
  buried in a noisy agent inbox. `:limit` defaults to 100; `limit: nil` lists
  them all. `:ids` keeps only those issues.
  """
  def list_human_action_issues(company_id, user_id, opts \\ [])

  def list_human_action_issues(company_id, user_id, opts)
      when is_binary(company_id) and is_binary(user_id) do
    limit = Keyword.get(opts, :limit, 100)

    Issue
    |> human_action_query(company_id, user_id)
    |> maybe_filter_ids(Keyword.get(opts, :ids))
    |> order_by([i],
      asc:
        fragment(
          "CASE ? WHEN 'critical' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END",
          i.priority
        ),
      asc: i.due_on,
      desc: i.updated_at,
      desc: i.id
    )
    |> maybe_limit(limit)
    |> Repo.all()
    |> Repo.preload([:comments, :assignee, :project, :labels, :goal])
  end

  def list_human_action_issues(_company_id, _user_id, _opts), do: []

  @doc """
  Every issue of `list_human_action_issues/3`, bare: only the fields owner
  attention counts, dedups, attributes and filters by (the goal, while a
  hands-off run is open), and no associations, so counting a large backlog
  never loads its comment histories.
  """
  def list_human_action_memberships(company_id, user_id)
      when is_binary(company_id) and is_binary(user_id) do
    Issue
    |> human_action_query(company_id, user_id)
    |> select(
      [i],
      struct(i, [:id, :status, :priority, :assignee_id, :goal_id, :inserted_at, :updated_at])
    )
    |> Repo.all()
  end

  def list_human_action_memberships(_company_id, _user_id), do: []

  defp maybe_filter_ids(query, nil), do: query
  defp maybe_filter_ids(query, ids), do: where(query, [i], i.id in ^ids)

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, limit), do: limit(query, ^limit)

  def human_action_count(company_id, user_id) when is_binary(company_id) and is_binary(user_id) do
    Issue
    |> human_action_query(company_id, user_id)
    |> Repo.aggregate(:count)
  end

  def human_action_count(_company_id, _user_id), do: 0

  @doc "Lists the company's issues finished (`:done`) at or after `since`, newest first."
  def list_completed_since(company_id, %DateTime{} = since) when is_binary(company_id) do
    Issue
    |> where([i], i.company_id == ^company_id and i.status == :done)
    |> where([i], i.completed_at >= ^since)
    |> order_by([i], desc: i.completed_at, desc: i.id)
    |> Repo.all()
  end

  # Issues waiting on a human: assigned to this user directly, or blocked —
  # blocked work always needs an owner decision (the dashboard says exactly
  # that), so it must show up in the inbox action queue too.
  defp human_action_query(queryable, company_id, user_id) do
    queryable
    |> where([i], i.company_id == ^company_id)
    |> where([i], i.assignee_user_id == ^user_id or i.status == :blocked)
    |> where([i], i.status not in ^@terminal_issue_statuses)
  end

  @doc """
  Applies the shared dispatcher queue ordering to an issue query.
  """
  def order_for_dispatch(queryable) do
    queryable
    |> order_by([i],
      asc:
        fragment(
          "CASE WHEN ?->'dispatch'->>'pinned_at' IS NULL THEN 1 ELSE 0 END",
          i.monitor_state
        )
    )
    |> order_by([i], desc: fragment("?->'dispatch'->>'pinned_at'", i.monitor_state))
    |> order_by([i],
      asc:
        fragment(
          "CASE ? WHEN 'critical' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END",
          i.priority
        )
    )
    |> order_by([i], asc: i.inserted_at)
  end

  @doc """
  Keyset (infinite-scroll) page for a pre-filtered issue query.

  Callers (e.g. the My Issues tabs) pass an `Issue` query carrying only their
  `where` filters — no `order_by`/`limit` — plus `:after` (a cursor) and
  optional `:limit`. Returns a `Cympho.Pagination.Page` ordered newest-updated
  first, with `[:assignee, :project, :labels]` preloaded. Keys on
  `(updated_at, id)`.
  """
  def paginate_issues_query(queryable, opts \\ []) do
    queryable
    |> Cympho.Pagination.page(
      limit: Keyword.get(opts, :limit, 50),
      after: Keyword.get(opts, :after),
      cursor_fields: [{:updated_at, :desc}, {:id, :desc}]
    )
    |> then(fn page ->
      %{page | entries: Repo.preload(page.entries, [:assignee, :project, :labels, :goal])}
    end)
  end

  @doc """
  Look up an issue by its human identifier (e.g. `"LLM-42"`) or by the first
  eight characters of its UUID. Used by the GitHub webhook to auto-link a PR
  when the agent forgot to call `set_pr_url` — the branch convention encodes
  the issue identifier as the leading segment (see `PullRequestContract.branch_name/1`).

  Pass `project_id:` to scope the lookup; without it the function may return
  `{:error, :ambiguous}` when the same identifier exists in multiple projects.
  """
  def get_by_identifier(identifier, opts \\ []) when is_binary(identifier) do
    case fetch_by_identifier_column(identifier, opts) do
      {:ok, issue} ->
        {:ok, issue}

      {:error, :not_found} ->
        fetch_by_uuid_prefix(identifier, opts)

      other ->
        other
    end
  end

  defp fetch_by_identifier_column(identifier, opts) do
    query =
      from(i in Issue, where: i.identifier == ^identifier)
      |> maybe_scope_to_project(opts)

    case Repo.all(query) do
      [issue] -> {:ok, issue}
      [] -> {:error, :not_found}
      _multiple -> {:error, :ambiguous}
    end
  end

  defp fetch_by_uuid_prefix(prefix, opts) when byte_size(prefix) == 8 do
    query =
      from(i in Issue,
        where: fragment("substring(CAST(? AS TEXT), 1, 8) = ?", i.id, ^prefix)
      )
      |> maybe_scope_to_project(opts)

    case Repo.all(query) do
      [issue] -> {:ok, issue}
      [] -> {:error, :not_found}
      _multiple -> {:error, :ambiguous}
    end
  end

  defp fetch_by_uuid_prefix(_prefix, _opts), do: {:error, :not_found}

  defp maybe_scope_to_project(query, opts) do
    case Keyword.get(opts, :project_id) do
      nil -> query
      project_id -> where(query, [i], i.project_id == ^project_id)
    end
  end

  @doc """
  Recent issues touched by an agent (assigned, created, or currently checked
  out by them). Used by the agent show page.
  """
  def list_recent_for_agent(agent_id, limit \\ 10) do
    Issue
    |> where(
      [i],
      i.assignee_id == ^agent_id or i.created_by_agent_id == ^agent_id
    )
    |> order_by([i], desc: i.updated_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Lists direct child issues for an issue, ordered for execution review.
  """
  def list_child_issues(parent_id) when is_binary(parent_id) do
    case Repo.one(from i in Issue, where: i.id == ^parent_id, select: {i.id, i.company_id}) do
      nil ->
        []

      {_parent_id, nil} ->
        Issue
        |> where([i], i.parent_id == ^parent_id and is_nil(i.company_id))
        |> ordered_child_issues()

      {_parent_id, company_id} ->
        Issue
        |> where(parent_id: ^parent_id, company_id: ^company_id)
        |> ordered_child_issues()
    end
  end

  def list_child_issues(_), do: []

  @doc """
  Walks the descendant subtree starting at `parent_id` and returns a flat
  list of `%{issue: Issue.t(), depth: non_neg_integer(), has_children?: boolean}`
  in DFS order, capped at `max_depth` levels (default 4).

  This is the rendering payload for the decomposition tree on the issue
  detail page: keep it flat so a HEEx `:for` can render it without
  recursive function components, and let depth drive indentation.

  Cycle guard via a visited MapSet — even though `parent_id` is constrained
  to a single FK, we belt-and-brace against accidental loops.
  """
  @spec list_descendants_tree(binary(), non_neg_integer()) :: [
          %{issue: Issue.t(), depth: non_neg_integer(), has_children?: boolean}
        ]
  def list_descendants_tree(parent_id, max_depth \\ 4)

  def list_descendants_tree(parent_id, max_depth) when is_binary(parent_id) do
    walk_descendants(parent_id, 0, max_depth, MapSet.new())
    |> Enum.reverse()
  end

  def list_descendants_tree(_, _), do: []

  defp walk_descendants(parent_id, depth, max_depth, visited) do
    cond do
      depth >= max_depth ->
        []

      MapSet.member?(visited, parent_id) ->
        []

      true ->
        children = list_child_issues(parent_id)
        visited = MapSet.put(visited, parent_id)

        Enum.reduce(children, [], fn child, acc ->
          subtree = walk_descendants(child.id, depth + 1, max_depth, visited)

          # If we recursed and got nothing, do one shallow probe at the
          # boundary so the tree can render a "+more" affordance honestly.
          has_children? =
            if subtree != [] do
              true
            else
              depth + 1 >= max_depth and not Enum.empty?(list_child_issues(child.id))
            end

          [%{issue: child, depth: depth, has_children?: has_children?} | subtree ++ acc]
        end)
    end
  end

  defp ordered_child_issues(query) do
    query
    |> order_by([i],
      asc:
        fragment(
          "CASE ? WHEN 'critical' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END",
          i.priority
        ),
      asc: i.inserted_at,
      asc: i.id
    )
    |> Repo.all()
    |> Repo.preload([:assignee])
  end

  defp maybe_filter_by_company(query, %{company_id: company_id}) when not is_nil(company_id) do
    where(query, company_id: ^company_id)
  end

  defp maybe_filter_by_company(query, %{"company_id" => company_id})
       when not is_nil(company_id) do
    where(query, company_id: ^company_id)
  end

  defp maybe_filter_by_company(query, _opts), do: query

  defp maybe_filter_by_project(query, %{project_id: project_id}) do
    where(query, project_id: ^project_id)
  end

  defp maybe_filter_by_project(query, _opts), do: query

  defp maybe_filter_by_labels(query, %{label_id: label_id}) do
    query
    |> join(:inner, [i], l in "issue_labels", on: i.id == l.issue_id)
    |> where([_, l], l.label_id == type(^label_id, :binary_id))
  end

  defp maybe_filter_by_labels(query, %{label_ids: label_ids})
       when is_list(label_ids) and length(label_ids) > 0 do
    query
    |> join(:inner, [i], l in "issue_labels", on: i.id == l.issue_id)
    |> where([_, l], l.label_id in type(^label_ids, {:array, :binary_id}))
    |> group_by([i], i.id)
    |> having([_, l], count(l.label_id) == ^length(label_ids))
  end

  defp maybe_filter_by_labels(query, _opts), do: query

  @default_page_size 25

  def triage_counts(company_id) when is_binary(company_id) do
    %{
      "open" => triage_count(company_id, "open"),
      "ceo" => triage_count(company_id, "ceo"),
      "ready" => triage_count(company_id, "ready"),
      "active" => triage_count(company_id, "active"),
      "review" => triage_count(company_id, "review"),
      "blocked" => triage_count(company_id, "blocked"),
      "unassigned" => triage_count(company_id, "unassigned")
    }
  end

  def triage_counts(_company_id), do: empty_triage_counts()

  def empty_triage_counts do
    %{
      "open" => 0,
      "ceo" => 0,
      "ready" => 0,
      "active" => 0,
      "review" => 0,
      "blocked" => 0,
      "unassigned" => 0
    }
  end

  defp triage_count(company_id, lane) do
    Issue
    |> maybe_filter_by_company_id(company_id)
    |> maybe_filter_by_triage(lane)
    |> Repo.aggregate(:count)
  end

  def list_issues_paginated(params \\ %{}) do
    page = Map.get(params, "page", "1") |> to_int_max(1, 1000)
    per_page = Map.get(params, "per_page", "#{@default_page_size}") |> to_int_max(1, 100)
    status = Map.get(params, "status")
    priority = Map.get(params, "priority")
    search = Map.get(params, "search")
    assignee_id = Map.get(params, "assignee_id")
    project_id = Map.get(params, "project_id")
    company_id = Map.get(params, "company_id")
    label_id = Map.get(params, "label_id")
    assigned_role = Map.get(params, "assigned_role")
    last_reviewer_id = Map.get(params, "last_reviewer_id")
    triage = Map.get(params, "triage")

    query =
      Issue
      |> maybe_filter_by_company_id(company_id)
      |> maybe_filter_by_triage(triage)
      |> maybe_filter_by_status(status)
      |> maybe_filter_by_priority(priority)
      |> maybe_filter_by_search(search)
      |> maybe_filter_by_assignee(assignee_id)
      |> maybe_filter_by_project_id_filter(project_id)
      |> maybe_filter_by_label_id(label_id)
      |> maybe_filter_by_assigned_role(assigned_role)
      |> maybe_filter_by_last_reviewer_id(last_reviewer_id)
      |> order_by([i], desc: i.updated_at, desc: i.inserted_at, desc: i.id)

    total = Repo.aggregate(query, :count)
    total_pages = max(1, ceil(total / per_page))
    page = min(page, total_pages)
    offset = (page - 1) * per_page

    issues =
      query
      |> limit(^per_page)
      |> offset(^offset)
      |> Repo.all()
      |> Repo.preload([:comments, :blocked_by, :blocks, :assignee, :labels, :project, :goal])

    %{
      issues: issues,
      page: page,
      per_page: per_page,
      total: total,
      total_pages: total_pages
    }
  end

  defp maybe_filter_by_status(query, nil), do: query
  defp maybe_filter_by_status(query, ""), do: query
  defp maybe_filter_by_status(query, status), do: where(query, status: ^status)

  defp maybe_filter_by_triage(query, nil), do: query
  defp maybe_filter_by_triage(query, ""), do: query

  defp maybe_filter_by_triage(query, "open") do
    where(query, [i], i.status not in ^@terminal_issue_statuses)
  end

  defp maybe_filter_by_triage(query, "ceo") do
    where(
      query,
      [i],
      i.assigned_role == "ceo" and i.status not in ^@terminal_issue_statuses
    )
  end

  defp maybe_filter_by_triage(query, "ready"), do: where(query, [i], i.status == :todo)
  defp maybe_filter_by_triage(query, "active"), do: where(query, [i], i.status == :in_progress)
  defp maybe_filter_by_triage(query, "review"), do: where(query, [i], i.status == :in_review)
  defp maybe_filter_by_triage(query, "blocked"), do: where(query, [i], i.status == :blocked)

  defp maybe_filter_by_triage(query, "unassigned") do
    where(
      query,
      [i],
      is_nil(i.assignee_id) and (is_nil(i.assigned_role) or i.assigned_role == "") and
        i.status not in ^@terminal_issue_statuses
    )
  end

  defp maybe_filter_by_triage(query, _unknown), do: query

  defp maybe_filter_by_assigned_role(query, nil), do: query
  defp maybe_filter_by_assigned_role(query, ""), do: query

  defp maybe_filter_by_assigned_role(query, role) when is_atom(role) do
    where(query, [i], i.assigned_role == ^Atom.to_string(role))
  end

  defp maybe_filter_by_assigned_role(query, role), do: where(query, [i], i.assigned_role == ^role)

  defp maybe_filter_by_last_reviewer_id(query, nil), do: query
  defp maybe_filter_by_last_reviewer_id(query, ""), do: query

  defp maybe_filter_by_last_reviewer_id(query, agent_id),
    do: where(query, [i], i.last_reviewer_id == ^agent_id)

  defp maybe_filter_by_company_id(query, nil), do: query
  defp maybe_filter_by_company_id(query, ""), do: query
  defp maybe_filter_by_company_id(query, company_id), do: where(query, company_id: ^company_id)

  defp maybe_filter_by_priority(query, nil), do: query
  defp maybe_filter_by_priority(query, ""), do: query
  defp maybe_filter_by_priority(query, priority), do: where(query, priority: ^priority)

  defp maybe_filter_by_search(query, nil), do: query
  defp maybe_filter_by_search(query, ""), do: query

  defp maybe_filter_by_search(query, search) do
    try do
      where(query, fragment("search_vector @@ plainto_tsquery('english', ?)", ^search))
    rescue
      _e in [Postgrex.Error, Ecto.Query.CompileError] ->
        Logger.warning("Search query invalid, degrading to unfiltered", search: search)
        query
    end
  end

  defp maybe_filter_by_assignee(query, nil), do: query
  defp maybe_filter_by_assignee(query, ""), do: query
  defp maybe_filter_by_assignee(query, assignee_id), do: where(query, assignee_id: ^assignee_id)

  defp maybe_filter_by_project_id_filter(query, nil), do: query
  defp maybe_filter_by_project_id_filter(query, ""), do: query

  defp maybe_filter_by_project_id_filter(query, project_id),
    do: where(query, project_id: ^project_id)

  defp maybe_filter_by_label_id(query, nil), do: query
  defp maybe_filter_by_label_id(query, ""), do: query

  defp maybe_filter_by_label_id(query, label_id) do
    query
    |> join(:inner, [i], l in "issue_labels", on: i.id == l.issue_id)
    |> where([_, l], l.label_id == type(^label_id, :binary_id))
  end

  defp to_int_max(value, min, max) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n |> max(min) |> min(max)
      :error -> min
    end
  end

  defp to_int_max(value, min, max) when is_integer(value), do: value |> max(min) |> min(max)

  def list_issues_by_project(project_id) do
    Issue
    |> where(project_id: ^project_id)
    |> Repo.all()
    |> Repo.preload([:comments, :blocked_by, :blocks, :labels])
  end

  @doc """
  Lists issues that have stalled past role-specific time thresholds in a
  given company. Used by `Cympho.Oversight.Patrol` to find work the
  supervisor needs to intervene on.

  Options (all in minutes; pass `0` to disable a state):
    * `:in_progress_minutes` (default 120) — stuck during execution
    * `:in_review_minutes`   (default 60)  — reviewer hasn't picked up
    * `:blocked_minutes`     (default 30)  — blocker not yet resolved
    * `:todo_minutes`        (default 120) — queued but never dispatched

  `:todo` is where delegated child issues land, and it was the one
  non-terminal state no threshold covered: an issue whose role has no usable
  agent, or whose named assignee can never run it, sat there indefinitely and
  no sweep ever looked at it. The threshold is deliberately as generous as
  `:in_progress` because queueing behind busy capacity is normal and only
  sustained non-dispatch is a fault.

  Issues with `origin_type == "backlog_planner"` (the synthetic mission
  planning issue) are excluded — those are intentionally re-used and not
  "stuck" in the usual sense.

  Issues with `monitor_state["patrol"]["excluded"] == true` are also
  excluded. Use this for intentionally long-running work that should not be
  escalated by the stale-work patrol loop.

  Live-run awareness: issues with a non-terminal heartbeat run
  (`pending`/`queued`/`running`) are never stuck — a long productive
  checkout must not thrash supervisors. Fresh progress (any run with
  `last_heartbeat_at` within the in-progress threshold window) also skips
  the in-progress stuck bucket.
  """
  @spec list_stuck_issues(binary(), keyword()) :: [Issue.t()]
  def list_stuck_issues(company_id, opts \\ []) when is_binary(company_id) do
    in_progress_min = Keyword.get(opts, :in_progress_minutes, 120)
    in_review_min = Keyword.get(opts, :in_review_minutes, 60)
    blocked_min = Keyword.get(opts, :blocked_minutes, 30)
    todo_min = Keyword.get(opts, :todo_minutes, 120)

    now = DateTime.utc_now()

    in_progress_cutoff =
      if in_progress_min > 0,
        do: DateTime.add(now, -in_progress_min * 60, :second),
        else: nil

    in_review_cutoff =
      if in_review_min > 0,
        do: DateTime.add(now, -in_review_min * 60, :second),
        else: nil

    blocked_cutoff =
      if blocked_min > 0,
        do: DateTime.add(now, -blocked_min * 60, :second),
        else: nil

    todo_cutoff =
      if todo_min > 0,
        do: DateTime.add(now, -todo_min * 60, :second),
        else: nil

    case combined_stuck_clause(in_progress_cutoff, in_review_cutoff, blocked_cutoff, todo_cutoff) do
      nil ->
        # All thresholds disabled — return empty list.
        []

      stuck_clause ->
        active_statuses = @active_run_statuses

        from(i in Issue,
          as: :issue,
          where: i.company_id == ^company_id,
          where: is_nil(i.origin_type) or i.origin_type != "backlog_planner",
          where:
            fragment(
              "COALESCE((? -> 'patrol' ->> 'excluded')::boolean, false) = false",
              i.monitor_state
            ),
          # Live non-terminal runs are never "stuck" for patrol purposes.
          where:
            not exists(
              from r in Run,
                where: r.issue_id == parent_as(:issue).id and r.status in ^active_statuses
            ),
          where: ^stuck_clause,
          order_by: [asc: i.updated_at]
        )
        |> Repo.all()
        |> Repo.preload(:assignee)
    end
  end

  # Build a single dynamic clause OR'ing the per-state stuck conditions
  # together. We must combine them in the dynamic itself (not via or_where)
  # because or_where would OR with the company / origin_type filters above
  # it and let cross-company rows through.
  defp combined_stuck_clause(in_progress_cutoff, in_review_cutoff, blocked_cutoff, todo_cutoff) do
    parts =
      [
        in_progress_dynamic(in_progress_cutoff),
        in_review_dynamic(in_review_cutoff),
        blocked_dynamic(blocked_cutoff),
        todo_dynamic(todo_cutoff)
      ]
      |> Enum.reject(&is_nil/1)

    case parts do
      [] -> nil
      [single] -> single
      [first | rest] -> Enum.reduce(rest, first, fn part, acc -> dynamic(^acc or ^part) end)
    end
  end

  defp in_progress_dynamic(nil), do: nil

  # Stuck when checkout is old AND there is no fresh run progress
  # (last_heartbeat_at within the threshold). Terminal runs with a recent
  # heartbeat still count as progress so patrol does not thrash mid-session.
  defp in_progress_dynamic(cutoff) do
    dynamic(
      [i],
      i.status == :in_progress and not is_nil(i.checked_out_at) and i.checked_out_at < ^cutoff and
        not exists(
          from r in Run,
            where:
              r.issue_id == parent_as(:issue).id and not is_nil(r.last_heartbeat_at) and
                r.last_heartbeat_at >= ^cutoff
        )
    )
  end

  defp in_review_dynamic(nil), do: nil

  defp in_review_dynamic(cutoff) do
    dynamic([i], i.status == :in_review and i.updated_at < ^cutoff)
  end

  defp blocked_dynamic(nil), do: nil

  defp blocked_dynamic(cutoff) do
    dynamic([i], i.status == :blocked and i.updated_at < ^cutoff)
  end

  defp todo_dynamic(nil), do: nil

  # A `:todo` issue that never produced a run is one nobody could dispatch.
  # Requiring "no run ever" (rather than "no recent run") keeps rework out of
  # this bucket: an issue bounced back to :todo by request_changes already has
  # run history and belongs to the review nudges, not to stall patrol.
  # An issue waiting on an open blocker cannot be checked out yet
  # (:blocked_by_active_issues), so it is waiting, not stranded.
  defp todo_dynamic(cutoff) do
    dynamic(
      [i],
      i.status == :todo and i.updated_at < ^cutoff and
        not exists(from r in Run, where: r.issue_id == parent_as(:issue).id) and
        not exists(
          from bb in "issue_blockers",
            join: blocker in Issue,
            on: blocker.id == type(bb.blocking_issue_id, Ecto.UUID),
            where:
              bb.blocked_issue_id == type(parent_as(:issue).id, Ecto.UUID) and
                blocker.status not in ^@terminal_issue_statuses,
            select: 1
        )
    )
  end

  def get_issue!(id),
    do:
      Repo.get!(Issue, id)
      |> Repo.preload([:comments, :blocked_by, :blocks, :assignee, :labels, :project, :goal])

  def get_issue(id) do
    case Repo.get(Issue, id) do
      nil ->
        {:error, :not_found}

      issue ->
        {:ok,
         Repo.preload(issue, [
           :comments,
           :blocked_by,
           :blocks,
           :assignee,
           :labels,
           :project,
           :goal
         ])}
    end
  end

  def get_company_issue(company_id, id) do
    issue =
      Repo.one(
        from i in Issue,
          where: i.company_id == ^company_id and i.id == ^id
      )

    case issue do
      nil ->
        {:error, :not_found}

      issue ->
        {:ok,
         Repo.preload(issue, [
           :comments,
           :blocked_by,
           :blocks,
           :assignee,
           :labels,
           :project,
           :goal
         ])}
    end
  end

  def get_issue_by_pr_url(pr_url) do
    case Repo.one(from i in Issue, where: i.github_pr_url == ^pr_url, preload: [:project]) do
      nil -> {:error, :not_found}
      issue -> {:ok, issue}
    end
  end

  @doc """
  Fetches the linked GitHub PR, audits it against the issue contract, and stores
  the latest quality result on `issue.monitor_state["pr_quality"]`.
  """
  def recheck_pr_quality(%Issue{} = issue, opts \\ []) do
    issue = issue_with_project(issue)
    url = Keyword.get(opts, :url) || Issue.pr_url(issue, issue.project)

    if blank?(url) do
      {:error, :missing_pr_url}
    else
      pr_quality =
        PullRequestContract.check_url(
          issue,
          url,
          Keyword.put_new(opts, :source, "manual")
        )

      persist_pr_quality(issue, pr_quality)
    end
  end

  @doc """
  Audits already-available PR metadata, usually from a GitHub webhook payload,
  and stores the quality result without making a second GitHub API request.
  """
  def record_pr_quality_from_metadata(%Issue{} = issue, metadata, opts \\ [])
      when is_map(metadata) do
    issue = issue_with_project(issue)
    source = Keyword.get(opts, :source, "github_webhook")
    metadata = Map.put_new(metadata, :url, Issue.pr_url(issue, issue.project))
    pr_quality = PullRequestContract.audit_metadata(issue, metadata, source: source)

    persist_pr_quality(issue, pr_quality)
  end

  def pr_quality_monitor_state(monitor_state, pr_quality) do
    monitor_state
    |> normalize_monitor_state()
    |> Map.put("pr_quality", PullRequestContract.monitor_state_payload(pr_quality))
  end

  def clear_pr_quality_monitor_state(monitor_state) do
    monitor_state
    |> normalize_monitor_state()
    |> Map.delete("pr_quality")
  end

  @doc """
  Marks an issue for the front of the next autonomous dispatch scan.
  """
  def prioritize_for_dispatch(%Issue{} = issue, opts \\ []) do
    actor_id =
      opts
      |> Keyword.get(:actor)
      |> dispatch_actor_id()

    actor_id = actor_id || Keyword.get(opts, :pinned_by_user_id)
    pinned_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    dispatch_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.get("dispatch", %{})
      |> normalize_monitor_state()
      |> Map.put("pinned_at", pinned_at)
      |> maybe_put_dispatch_actor(actor_id)

    monitor_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.put("dispatch", dispatch_state)

    update_issue(issue, %{monitor_state: monitor_state})
  end

  def clear_dispatch_focus(%Issue{} = issue) do
    monitor_state = normalize_monitor_state(issue.monitor_state)

    dispatch_state =
      monitor_state
      |> Map.get("dispatch", Map.get(monitor_state, :dispatch, %{}))
      |> normalize_monitor_state()
      |> Map.drop(["pinned_at", :pinned_at, "pinned_by_user_id", :pinned_by_user_id])

    monitor_state =
      monitor_state
      |> Map.delete("dispatch")
      |> Map.delete(:dispatch)
      |> maybe_put_dispatch_state(dispatch_state)

    update_issue(issue, %{monitor_state: monitor_state})
  end

  def clear_company_dispatch_focus(company_id) when is_binary(company_id) do
    pinned_issues =
      Issue
      |> where([i], i.company_id == ^company_id)
      |> where([i], fragment("(? -> 'dispatch' ->> 'pinned_at') IS NOT NULL", i.monitor_state))
      |> Repo.all()

    results = Enum.map(pinned_issues, &clear_dispatch_focus/1)
    cleared = Enum.count(results, &match?({:ok, _issue}, &1))
    failed = length(results) - cleared
    summary = %{cleared: cleared, failed: failed}

    if failed == 0 do
      {:ok, summary}
    else
      {:error, summary}
    end
  end

  def clear_company_dispatch_focus(_company_id), do: {:error, :invalid_company}

  @doc """
  Excludes an issue from stale-work patrol escalation.

  This is separate from issue runtime pause: a paused issue suppresses runtime
  execution, while a patrol exclusion says the current long-running state is
  intentional and should not wake a supervisor as stale work.
  """
  def exclude_from_stale_patrol(issue, opts \\ [])

  def exclude_from_stale_patrol(%Issue{} = issue, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    reason = opts |> Keyword.get(:reason, "Excluded from stale-work patrol") |> to_string()
    actor_id = opts |> Keyword.get(:actor) |> dispatch_actor_id()

    patrol_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.get("patrol", %{})
      |> normalize_monitor_state()
      |> Map.merge(%{
        "excluded" => true,
        "excluded_at" => DateTime.to_iso8601(now),
        "excluded_reason" => reason
      })
      |> maybe_put_patrol_actor(actor_id)
      |> Map.drop(["included_at", "included_by_user_id", :included_at, :included_by_user_id])

    monitor_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.put("patrol", patrol_state)

    update_issue(issue, %{monitor_state: monitor_state})
  end

  def exclude_from_stale_patrol(_issue, _opts), do: {:error, :invalid_issue}

  @doc """
  Clears stale-work patrol exclusion for an issue.
  """
  def include_in_stale_patrol(issue, opts \\ [])

  def include_in_stale_patrol(%Issue{} = issue, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    actor_id = opts |> Keyword.get(:actor) |> dispatch_actor_id()

    patrol_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.get("patrol", %{})
      |> normalize_monitor_state()
      |> Map.drop([
        "excluded",
        :excluded,
        "excluded_at",
        :excluded_at,
        "excluded_reason",
        :excluded_reason,
        "excluded_by_user_id",
        :excluded_by_user_id
      ])
      |> Map.put("included_at", DateTime.to_iso8601(now))
      |> maybe_put_patrol_include_actor(actor_id)

    monitor_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.put("patrol", patrol_state)

    update_issue(issue, %{monitor_state: monitor_state})
  end

  def include_in_stale_patrol(_issue, _opts), do: {:error, :invalid_issue}

  def stale_patrol_excluded?(%Issue{monitor_state: monitor_state}),
    do: stale_patrol_excluded?(monitor_state)

  def stale_patrol_excluded?(%{"patrol" => %{"excluded" => excluded}}), do: truthy?(excluded)
  def stale_patrol_excluded?(%{patrol: %{excluded: excluded}}), do: truthy?(excluded)
  def stale_patrol_excluded?(_), do: false

  def stale_patrol_state(%Issue{monitor_state: monitor_state}) do
    monitor_state
    |> normalize_monitor_state()
    |> Map.get("patrol", %{})
    |> normalize_monitor_state()
  end

  def stale_patrol_state(_issue), do: %{}

  @doc """
  Pauses one issue without changing its visible workflow status.

  The pause flag lives in `monitor_state["issue_runtime"]`, which lets the
  dispatcher and manual launch surfaces suppress runtime work while keeping
  the issue in its natural lane for owner review.
  """
  def pause_issue_runtime(issue, opts \\ [])

  def pause_issue_runtime(%Issue{} = issue, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    reason = opts |> Keyword.get(:reason, "Paused by operator") |> to_string()
    actor_id = opts |> Keyword.get(:actor) |> dispatch_actor_id()

    runtime_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.get("issue_runtime", %{})
      |> normalize_monitor_state()
      |> Map.merge(%{
        "paused" => true,
        "paused_at" => DateTime.to_iso8601(now),
        "paused_reason" => reason
      })
      |> maybe_put_issue_runtime_actor(actor_id)
      |> Map.drop(["resumed_at", "resumed_by_user_id"])

    monitor_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.put("issue_runtime", runtime_state)

    case update_issue(issue, %{monitor_state: monitor_state}) do
      {:ok, paused} = ok ->
        _ =
          Workspaces.cancel_and_release_for_issue(paused, %{
            reason: "issue_runtime_paused",
            company_id: paused.company_id
          })

        ok

      other ->
        other
    end
  end

  def pause_issue_runtime(_issue, _opts), do: {:error, :invalid_issue}

  @doc """
  Clears the issue-level runtime pause flag.
  """
  def resume_issue_runtime(issue, opts \\ [])

  def resume_issue_runtime(%Issue{} = issue, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    actor_id = opts |> Keyword.get(:actor) |> dispatch_actor_id()

    runtime_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.get("issue_runtime", %{})
      |> normalize_monitor_state()
      |> Map.drop([
        "paused",
        :paused,
        "paused_at",
        :paused_at,
        "paused_reason",
        :paused_reason,
        "paused_by_user_id",
        :paused_by_user_id
      ])
      |> Map.put("resumed_at", DateTime.to_iso8601(now))
      |> maybe_put_issue_runtime_resume_actor(actor_id)

    monitor_state =
      issue.monitor_state
      |> normalize_monitor_state()
      |> Map.put("issue_runtime", runtime_state)

    if Keyword.get(opts, :defer_side_effects, false) do
      # Recovery composes this update with an exact checkout CAS inside an
      # outer transaction.  Emitting issue/audit broadcasts here would leak a
      # resume that could still roll back, so return the optimistic-lock update
      # without the normal after-commit-ish UI side effects.  Callers outside a
      # transaction retain the historical behaviour below.
      do_update_issue(issue, %{monitor_state: monitor_state})
    else
      update_issue(issue, %{monitor_state: monitor_state})
    end
  end

  def resume_issue_runtime(_issue, _opts), do: {:error, :invalid_issue}

  def issue_runtime_paused?(%Issue{monitor_state: monitor_state}),
    do: issue_runtime_paused?(monitor_state)

  def issue_runtime_paused?(%{"issue_runtime" => %{"paused" => paused}}), do: truthy?(paused)
  def issue_runtime_paused?(%{issue_runtime: %{paused: paused}}), do: truthy?(paused)
  def issue_runtime_paused?(_), do: false

  def issue_runtime_state(%Issue{monitor_state: monitor_state}) do
    monitor_state
    |> normalize_monitor_state()
    |> Map.get("issue_runtime", %{})
    |> normalize_monitor_state()
  end

  def issue_runtime_state(_issue), do: %{}

  @doc """
  Returns true when a blocked issue is waiting on owner verification of a CEO
  owner update and can be closed by an explicit owner acceptance.
  """
  def owner_verification_closeable?(%Issue{} = issue) do
    issue = Repo.preload(issue, [:comments], force: true)
    runs = HeartbeatEngine.list_runs_for_issue(issue.id)
    child_issues = list_child_issues(issue.id)

    owner_verification_closeable?(issue, runs, child_issues)
  end

  @doc """
  Records an owner acceptance comment and closes a CEO owner-verification blocker.

  This is deliberately narrower than a generic blocked-to-done transition. It
  only applies when a CEO/runtime turn produced an owner update, the blocker is
  explicitly waiting on owner verification, and no child work is still open.
  """
  def accept_owner_verification(%Issue{} = issue, opts \\ []) do
    owner_verification_transaction(issue, fn locked_issue ->
      with {:ok, _comment} <-
             Comments.create_comment(owner_acceptance_comment_attrs(locked_issue, opts)),
           {:ok, review_issue} <- owner_acceptance_review_issue(locked_issue),
           {:ok, done_issue} <- transition_issue(review_issue, :done),
           {:ok, done_issue} <- update_issue(done_issue, %{assignee_id: nil}) do
        {:ok, done_issue}
      end
    end)
  end

  @doc """
  Reopens a CEO owner-verification blocker for a focused CEO revision.

  This is the counterpart to `accept_owner_verification/2`: the owner has
  reviewed the CEO update and decided it needs another CEO pass instead of
  closure. The issue is moved back to `:todo`, a tagged review comment records
  the decision, and dispatch focus is queued for the next runtime pass.
  """
  def request_owner_verification_revision(%Issue{} = issue, opts \\ []) do
    owner_verification_transaction(issue, fn locked_issue ->
      with {:ok, _comment} <-
             Comments.create_comment(owner_revision_comment_attrs(locked_issue, opts)),
           {:ok, reopened_issue} <- transition_issue(locked_issue, :todo),
           {:ok, routed_issue} <-
             update_issue(reopened_issue, owner_revision_routing_attrs(locked_issue)),
           {:ok, focused_issue} <- prioritize_for_dispatch(routed_issue, opts) do
        {:ok, focused_issue}
      end
    end)
  end

  defp owner_verification_transaction(%Issue{} = issue, operation) do
    Repo.transaction(fn ->
      locked_issue =
        issue.id
        |> lock_issue_for_update()
        |> case do
          %Issue{} = locked_issue ->
            Repo.preload(
              locked_issue,
              [:comments, :blocked_by, :blocks, :assignee, :labels, :project],
              force: true
            )

          nil ->
            Repo.rollback(:not_found)
        end

      cond do
        not owner_verification_closeable?(locked_issue) ->
          Repo.rollback(:not_owner_verification)

        active_blockers_exist?(locked_issue.id) ->
          Repo.rollback(:blocked_by_active_issues)

        true ->
          case operation.(locked_issue) do
            {:ok, result} -> result
            {:error, reason} -> Repo.rollback(reason)
          end
      end
    end)
    |> case do
      {:ok, result} ->
        {:ok,
         Repo.preload(
           result,
           [:comments, :blocked_by, :blocks, :assignee, :labels, :project],
           force: true
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def dispatch_pinned?(issue_or_monitor_state),
    do: not is_nil(dispatch_pinned_at(issue_or_monitor_state))

  def dispatch_pinned_at(%Issue{monitor_state: monitor_state}),
    do: dispatch_pinned_at(monitor_state)

  def dispatch_pinned_at(%{"dispatch" => %{"pinned_at" => pinned_at}})
      when is_binary(pinned_at) and pinned_at != "",
      do: pinned_at

  def dispatch_pinned_at(%{dispatch: %{pinned_at: pinned_at}})
      when is_binary(pinned_at) and pinned_at != "",
      do: pinned_at

  def dispatch_pinned_at(_), do: nil

  defp owner_verification_closeable?(%Issue{} = issue, runs, child_issues) do
    issue.status in [:blocked, "blocked"] and
      Enum.any?(runs, &(&1.status in @owner_acceptance_success_statuses)) and
      no_open_children?(child_issues) and
      has_owner_update_comment?(issue.comments) and
      has_owner_verification_blocker?(issue.comments)
  end

  defp no_open_children?(child_issues) do
    Enum.all?(child_issues, &(&1.status in [:done, :cancelled, "done", "cancelled"]))
  end

  defp has_owner_update_comment?(comments) do
    comments
    |> List.wrap()
    |> Enum.any?(&(IssueDigest.comment_category(&1) == :owner_update))
  end

  defp has_owner_verification_blocker?(comments) do
    comments
    |> List.wrap()
    |> Enum.any?(fn comment ->
      IssueDigest.comment_category(comment) == :blocked and
        owner_verification_text?(Map.get(comment, :body, ""))
    end)
  end

  defp owner_verification_text?(body) when is_binary(body) do
    normalized = String.downcase(body)

    String.contains?(normalized, "owner") and
      Enum.any?(["verify", "verification", "accept", "approval", "decision"], fn token ->
        String.contains?(normalized, token)
      end)
  end

  defp owner_verification_text?(_body), do: false

  defp owner_acceptance_comment_attrs(%Issue{} = issue, opts) do
    {author_type, author_id} = owner_acceptance_author(Keyword.get(opts, :actor))

    %{
      issue_id: issue.id,
      author_type: author_type,
      author_id: author_id,
      body:
        "[review] Verdict: accepted. What happened: owner accepted the CEO verification update. Evidence inspected: CEO owner update, completed runtime, and owner verification blocker. Verification: CEO runtime completed and posted an owner update. Gaps: none for this owner-verification handoff. Follow-up issues: none. Next decision: close. Restart packet: issue is accepted; no next runtime turn is needed unless the owner reopens it."
    }
  end

  defp owner_acceptance_author(%{id: id}) when not is_nil(id), do: {"user", id}
  defp owner_acceptance_author(id) when is_binary(id), do: {"user", id}
  defp owner_acceptance_author(_actor), do: {"user", "owner"}

  defp owner_revision_comment_attrs(%Issue{} = issue, opts) do
    {author_type, author_id} = owner_acceptance_author(Keyword.get(opts, :actor))

    %{
      issue_id: issue.id,
      author_type: author_type,
      author_id: author_id,
      body:
        "[review] Verdict: changes requested. What happened: owner reopened the CEO verification update for revision. Evidence inspected: prior CEO owner update and owner revision request. Verification: owner did not accept the current CEO update. Gaps: revised CEO owner update required. Follow-up issues: none. Next decision: CEO revises the owner update, delegates missing work, or explains the blocker. Restart packet: CEO should inspect the owner revision request, prior CEO update, and missing business decision before revising."
    }
  end

  defp owner_revision_routing_attrs(%Issue{} = issue) do
    attrs = %{assigned_role: "ceo"}

    case owner_revision_ceo_id(issue) do
      nil -> attrs
      ceo_id -> Map.put(attrs, :assignee_id, ceo_id)
    end
  end

  defp owner_revision_ceo_id(%Issue{assignee: %Agent{id: id, role: role}})
       when role in [:ceo, "ceo"] and not is_nil(id),
       do: id

  defp owner_revision_ceo_id(%Issue{company_id: company_id}) when is_binary(company_id) do
    case Agents.get_company_ceo(company_id) do
      {:ok, %Agent{id: id}} -> id
      {:error, :not_found} -> nil
    end
  end

  defp owner_revision_ceo_id(_issue), do: nil

  defp owner_acceptance_review_issue(%Issue{status: status} = issue)
       when status in [:in_review, "in_review"],
       do: {:ok, issue}

  defp owner_acceptance_review_issue(%Issue{} = issue), do: transition_issue(issue, :in_review)

  def create_issue(attrs \\ %{}) do
    attrs = normalize_attrs(attrs)
    attrs = Swarm.embed_config(attrs)

    with :ok <- validate_pr_link(%Issue{}, attrs) do
      create_valid_issue(maybe_generate_identifier(attrs))
    end
  end

  defp create_valid_issue(attrs) do
    insert_result =
      if company_id = attrs[:company_id] || attrs["company_id"] do
        create_company_scoped_issue(company_id, attrs)
      else
        %Issue{}
        |> Issue.changeset(attrs)
        |> Repo.insert()
      end

    case insert_result do
      {:ok, issue} ->
        issue = maybe_backfill_lineage(issue)

        Activities.log_activity(%{
          issue_id: issue.id,
          company_id: issue.company_id,
          actor_type: Map.get(attrs, :actor_type, "system"),
          actor_id: Map.get(attrs, :actor_id),
          action: "created",
          metadata: %{title: issue.title}
        })

        # Fail-closed: company_broadcast no-ops when company_id is nil/blank.
        Cympho.PubSubGuard.company_broadcast(
          issue.company_id,
          "issues",
          {:issue_created, issue}
        )

        CymphoWeb.Events.broadcast_issue_update(issue, :issue_created)
        _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(nil, issue)
        Cympho.Telemetry.issue_created(issue)
        issue = maybe_classify_role(issue, attrs)
        issue = maybe_launch_swarm(issue, attrs)
        maybe_auto_ignite(issue, attrs)
        {:ok, Repo.preload(issue, [:comments, :blocked_by, :blocks, :labels])}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp maybe_launch_swarm(%Issue{} = issue, attrs) do
    case Swarm.launch(issue, attrs) do
      {:ok, %Issue{} = launched} ->
        launched

      {:error, reason} ->
        Logger.warning("[Swarm] launch failed for issue #{issue.id}: #{inspect(reason)}")
        issue
    end
  end

  # Synchronous-ish ignition for autonomous top-level issues.
  #
  # New issues created via the UI/API land in `:backlog`, but the dispatcher
  # only polls `[:todo, :in_review]`. Without this hook the only thing that
  # rescues backlog work is `AutoAssignmentReassigner`, which runs on
  # agent-idle events — so a strategic issue created while all eligible
  # agents are busy is stranded indefinitely.
  #
  # We assign an owner and promote backlog → `:todo` (never checkout to
  # `:in_progress` alone), then enqueue an `issue_created` wake so the
  # dispatcher / heartbeat can claim the issue with a live orchestrator.
  # Fan-out under `Task.Supervisor` keeps the caller's transaction-and-
  # broadcast path snappy. If no agent is eligible we leave the issue in
  # `:backlog` and the existing reassigner picks it up.
  defp maybe_auto_ignite(%Issue{} = issue, attrs) do
    if auto_ignite?(issue, attrs) do
      run_ignition = fn ->
        case Cympho.Issues.AutoAssignment.assign_and_promote_for_dispatch(issue) do
          {:ok, prepared} ->
            _ =
              Cympho.Orchestrator.Dispatcher.enqueue_wake(
                prepared.id,
                "issue_created",
                %{}
              )

            :ok

          {:error, :no_eligible_agent, _} ->
            :ok
        end
      end

      # Production: dispatch off the calling process so create_issue stays
      # snappy. Tests opt for synchronous so the Ecto sandbox connection is
      # available to the assigner.
      if Application.get_env(:cympho, :auto_ignite_sync, false) do
        run_ignition.()
      else
        Task.Supervisor.start_child(Cympho.TaskSupervisor, run_ignition)
      end
    end

    :ok
  end

  defp auto_ignite?(%Issue{} = issue, attrs) do
    Application.get_env(:cympho, :auto_ignite_on_create, true) and
      is_nil(issue.parent_id) and
      is_nil(issue.assignee_id) and
      issue.status in [:backlog, :todo] and
      not truthy?(get_param(attrs, :skip_auto_assign))
  end

  # LLM-classified routing hook (spec 01). Only fires for top-level issues
  # that have no explicit `assigned_role`, mirroring the auto-ignite gate
  # so we don't reclassify deep-tree child issues that carry an explicit
  # role from their parent agent. Returns the (possibly updated) issue
  # struct so the caller's broadcast / auto-ignite flow sees the new role.
  defp maybe_classify_role(%Issue{} = issue, attrs) do
    if classify_on_create?(issue, attrs) do
      run_classify = fn ->
        try do
          Cympho.Routing.classify_and_persist(issue)
        rescue
          e ->
            require Logger

            Logger.warning(
              "[Routing] classify_and_persist crashed for issue=#{issue.id}: " <>
                Exception.message(e)
            )

            {:error, e}
        end
      end

      if Application.get_env(:cympho, :auto_ignite_sync, false) do
        case run_classify.() do
          {:ok, updated} -> updated
          _ -> issue
        end
      else
        issue
      end
    else
      issue
    end
  end

  defp classify_on_create?(%Issue{} = issue, attrs) do
    is_nil(issue.parent_id) and
      blank_assigned_role?(issue) and
      not truthy?(get_param(attrs, :skip_auto_assign))
  end

  defp blank_assigned_role?(%Issue{assigned_role: nil}), do: true
  defp blank_assigned_role?(%Issue{assigned_role: ""}), do: true
  defp blank_assigned_role?(_), do: false

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(_), do: false

  defp create_company_scoped_issue(company_id, attrs) do
    Repo.transaction(fn ->
      # Serialize the counter without blocking company-referencing FK inserts (D46).
      company =
        Repo.one!(
          from c in Company,
            where: c.id == ^company_id,
            lock: "FOR NO KEY UPDATE"
        )

      attrs =
        if get_param(attrs, :issue_number) do
          attrs
          |> get_param(:issue_number)
          |> maybe_sync_issue_counter(company)

          attrs
        else
          next_number = next_company_issue_number(company)
          prefix = company.issue_prefix || "CYM"

          company
          |> Company.changeset(%{issue_counter: next_number})
          |> Repo.update!()

          attrs
          |> put_param(:issue_number, next_number)
          |> put_param_new(:identifier, "#{prefix}-#{next_number}")
        end

      %Issue{}
      |> Issue.changeset(attrs)
      |> Repo.insert()
      |> case do
        {:ok, issue} -> issue
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, issue} -> {:ok, issue}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
      {:error, reason} -> {:error, reason}
    end
  end

  defp next_company_issue_number(%Company{} = company) do
    max_issue_number =
      Repo.one(
        from i in Issue,
          where: i.company_id == ^company.id,
          select: max(i.issue_number)
      ) || 0

    max(company.issue_counter || 0, max_issue_number) + 1
  end

  defp maybe_sync_issue_counter(issue_number, %Company{} = company) do
    with {:ok, issue_number} <- normalize_issue_number(issue_number),
         true <- issue_number > (company.issue_counter || 0) do
      company
      |> Company.changeset(%{issue_counter: issue_number})
      |> Repo.update!()
    else
      _ -> company
    end
  end

  defp normalize_issue_number(issue_number) when is_integer(issue_number), do: {:ok, issue_number}

  defp normalize_issue_number(issue_number) when is_binary(issue_number) do
    case Integer.parse(issue_number) do
      {parsed, ""} -> {:ok, parsed}
      _ -> :error
    end
  end

  defp normalize_issue_number(_issue_number), do: :error

  defp normalize_attrs(attrs) when is_map(attrs), do: attrs

  defp persist_pr_quality(%Issue{} = issue, pr_quality) do
    case update_issue(issue, %{
           monitor_state: pr_quality_monitor_state(issue.monitor_state, pr_quality)
         }) do
      {:ok, updated} -> {:ok, updated, pr_quality}
      {:error, reason} -> {:error, reason}
    end
  end

  defp issue_with_project(%Issue{} = issue) do
    issue = Repo.get(Issue, issue.id) || issue

    case Map.get(issue, :project) do
      %Ecto.Association.NotLoaded{} -> Repo.preload(issue, :project)
      _project -> issue
    end
  end

  defp normalize_monitor_state(%{} = monitor_state), do: monitor_state
  defp normalize_monitor_state(_), do: %{}

  defp dispatch_actor_id(%{id: id}) when is_binary(id), do: id
  defp dispatch_actor_id(id) when is_binary(id), do: id
  defp dispatch_actor_id(_), do: nil

  defp maybe_put_dispatch_actor(dispatch_state, actor_id)
       when is_binary(actor_id) and actor_id != "" do
    Map.put(dispatch_state, "pinned_by_user_id", actor_id)
  end

  defp maybe_put_dispatch_actor(dispatch_state, _actor_id), do: dispatch_state

  defp maybe_put_issue_runtime_actor(runtime_state, actor_id)
       when is_binary(actor_id) and actor_id != "" do
    Map.put(runtime_state, "paused_by_user_id", actor_id)
  end

  defp maybe_put_issue_runtime_actor(runtime_state, _actor_id), do: runtime_state

  defp maybe_put_issue_runtime_resume_actor(runtime_state, actor_id)
       when is_binary(actor_id) and actor_id != "" do
    Map.put(runtime_state, "resumed_by_user_id", actor_id)
  end

  defp maybe_put_issue_runtime_resume_actor(runtime_state, _actor_id), do: runtime_state

  defp maybe_put_patrol_actor(patrol_state, actor_id)
       when is_binary(actor_id) and actor_id != "" do
    Map.put(patrol_state, "excluded_by_user_id", actor_id)
  end

  defp maybe_put_patrol_actor(patrol_state, _actor_id), do: patrol_state

  defp maybe_put_patrol_include_actor(patrol_state, actor_id)
       when is_binary(actor_id) and actor_id != "" do
    Map.put(patrol_state, "included_by_user_id", actor_id)
  end

  defp maybe_put_patrol_include_actor(patrol_state, _actor_id), do: patrol_state

  defp maybe_put_dispatch_state(monitor_state, dispatch_state)
       when map_size(dispatch_state) == 0,
       do: monitor_state

  defp maybe_put_dispatch_state(monitor_state, dispatch_state),
    do: Map.put(monitor_state, "dispatch", dispatch_state)

  defp blank?(value), do: value in [nil, ""]

  defp get_param(attrs, key) when is_atom(key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp put_param(attrs, key, value) when is_atom(key) do
    Map.put(attrs, preferred_param_key(attrs, key), value)
  end

  defp put_param_new(attrs, key, value) when is_atom(key) do
    if get_param(attrs, key) do
      attrs
    else
      put_param(attrs, key, value)
    end
  end

  defp preferred_param_key(attrs, key) when is_atom(key) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(attrs, string_key) -> string_key
      Enum.any?(Map.keys(attrs), &is_binary/1) -> string_key
      true -> key
    end
  end

  defp maybe_generate_identifier(%{"project_id" => project_id} = attrs)
       when is_binary(project_id) and project_id != "" do
    if Map.has_key?(attrs, "identifier") do
      attrs
    else
      project = Repo.get!(Cympho.Projects.Project, project_id)

      max_seq =
        Repo.one(
          from i in Issue,
            where: i.project_id == ^project_id,
            select: max(fragment("CAST(SPLIT_PART(?, '-', 2) AS INTEGER)", i.identifier))
        ) || 0

      seq = max_seq + 1
      Map.put(attrs, "identifier", "#{project.prefix}-#{seq}")
    end
  end

  defp maybe_generate_identifier(%{project_id: project_id} = attrs)
       when is_binary(project_id) and project_id != "" do
    if Map.has_key?(attrs, :identifier) or Map.has_key?(attrs, "identifier") do
      attrs
    else
      project = Repo.get!(Cympho.Projects.Project, project_id)

      max_seq =
        Repo.one(
          from i in Issue,
            where: i.project_id == ^project_id,
            select: max(fragment("CAST(SPLIT_PART(?, '-', 2) AS INTEGER)", i.identifier))
        ) || 0

      seq = max_seq + 1
      Map.put(attrs, :identifier, "#{project.prefix}-#{seq}")
    end
  end

  defp maybe_generate_identifier(attrs), do: attrs

  def update_issue(%Issue{} = issue, attrs) do
    with :ok <- validate_pr_link(issue, attrs),
         {:ok, updated} <- do_update_issue(issue, attrs) do
      finalize_issue_update(issue, updated, attrs)
    end
  end

  # Only a newly linked URL (or a project/company change retaining one) needs
  # revalidation. Legacy rows remain editable and may always be unlinked.
  defp validate_pr_link(%Issue{} = issue, attrs) do
    pr_url = changed_attr(attrs, :github_pr_url, issue.github_pr_url)
    project_id = changed_attr(attrs, :project_id, issue.project_id)
    company_id = changed_attr(attrs, :company_id, issue.company_id)

    changed? =
      pr_url != issue.github_pr_url or project_id != issue.project_id or
        company_id != issue.company_id

    if changed? and is_binary(pr_url) and String.trim(pr_url) != "" do
      case pr_link_project(project_id) do
        %Project{company_id: ^company_id, repo_url: repo_url} ->
          case Github.parse_repo_url(repo_url) do
            {:ok, _} ->
              if Github.pr_in_repo?(pr_url, repo_url),
                do: :ok,
                else: pr_link_error(issue, attrs, "must belong to the issue's project repository")

            _ ->
              pr_link_error(issue, attrs, "requires a configured GitHub project repository")
          end

        _ ->
          pr_link_error(issue, attrs, "requires a configured GitHub project repository")
      end
    else
      :ok
    end
  end

  defp changed_attr(attrs, key, default) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> value
      :error -> Map.get(attrs, Atom.to_string(key), default)
    end
  end

  defp pr_link_project(project_id) when is_binary(project_id) do
    case Ecto.UUID.cast(project_id) do
      {:ok, id} -> Repo.get(Project, id)
      :error -> nil
    end
  end

  defp pr_link_project(_), do: nil

  defp pr_link_error(issue, attrs, message) do
    {:error, Ecto.Changeset.add_error(Issue.changeset(issue, attrs), :github_pr_url, message)}
  end

  defp finalize_issue_update(old_issue, updated, attrs) do
    updated =
      if goal_id_changed?(attrs, old_issue) do
        maybe_backfill_lineage(updated)
      else
        updated
      end

    updated =
      Repo.preload(updated, [:comments, :blocked_by, :blocks, :assignee, :labels], force: true)

    if Process.get(:cympho_agent_actions_defer_terminal_effects, false) do
      _ = cleanup_terminal_issue_runtime(old_issue, updated)
      _ = HeartbeatEngine.defer_issue_update(old_issue, updated, attrs)
      {:ok, updated}
    else
      publish_issue_update_effects(old_issue, updated, attrs)
      _ = cleanup_terminal_issue_runtime(old_issue, updated)
      {:ok, updated}
    end
  end

  @doc false
  def publish_deferred_issue_update(%Issue{} = old_issue, %Issue{} = updated, attrs) do
    publish_issue_update_effects(old_issue, updated, attrs)
    :ok
  end

  defp publish_issue_update_effects(old_issue, updated, attrs) do
    Activities.log_issue_changes(old_issue, updated, attrs)

    Cympho.PubSubGuard.company_broadcast(
      updated.company_id,
      "issues",
      {:issue_updated, with_actor(updated)}
    )

    event_type = determine_update_event_type(old_issue, updated, attrs)

    CymphoWeb.Events.broadcast_issue_update(
      updated,
      event_type,
      build_update_metadata(old_issue, updated, attrs)
    )

    _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(old_issue, updated)

    _ = Cympho.ReviewNudges.reconcile_issue(updated)

    _ = maybe_reclassify_role(old_issue, updated, attrs)
    :ok
  end

  @doc "Updates an issue's agent work contract using the supported mode whitelist."
  def set_work_mode(%Issue{} = issue, mode) when mode in [:standard, :planning, :ask] do
    update_issue(issue, %{work_mode: mode})
  end

  def set_work_mode(%Issue{} = issue, mode) when is_binary(mode) do
    case mode do
      "standard" -> set_work_mode(issue, :standard)
      "planning" -> set_work_mode(issue, :planning)
      "ask" -> set_work_mode(issue, :ask)
      _ -> {:error, :invalid_work_mode}
    end
  end

  def set_work_mode(_issue, _mode), do: {:error, :invalid_work_mode}

  # Re-run the LLM classifier when title/description changed AND the prior
  # role was LLM-derived (`monitor_state["routing"]["source"] == "llm"`).
  # Keyword-derived or manually-set roles are left alone so operators can
  # pin a role and trust it sticks.
  defp maybe_reclassify_role(%Issue{} = old_issue, %Issue{} = updated, attrs) do
    if reclassify?(old_issue, updated, attrs) do
      Task.Supervisor.start_child(Cympho.TaskSupervisor, fn ->
        try do
          Cympho.Routing.classify_and_persist(updated)
        rescue
          e ->
            require Logger

            Logger.warning(
              "[Routing] reclassify crashed for issue=#{updated.id}: " <>
                Exception.message(e)
            )
        end
      end)

      :ok
    else
      :ok
    end
  end

  defp cleanup_terminal_issue_runtime(%Issue{} = old_issue, %Issue{} = updated) do
    if old_issue.status not in @terminal_issue_statuses and
         updated.status in @terminal_issue_statuses do
      reason = "Issue #{updated.status}"

      with {:ok, wake_count} <- Wakes.cancel_issue_wakes(updated.id, reason),
           {:ok, run_count} <- HeartbeatEngine.cancel_active_runs_for_issue(updated.id, reason) do
        # Cancel/release remote env even when no active runs remained (orphan
        # provider_ref). cancel_run paths also release; double-release is safe.
        if Process.get(:cympho_agent_actions_defer_terminal_effects, false) do
          _ = HeartbeatEngine.defer_terminal_issue_environment(updated)
        else
          _ =
            Workspaces.cancel_and_release_for_issue(updated, %{
              reason: "issue_terminal_#{updated.status}",
              company_id: updated.company_id
            })
        end

        Activities.log_activity(%{
          issue_id: updated.id,
          company_id: updated.company_id,
          actor_type: "system",
          action: "terminal_issue_runtime_cancelled",
          metadata: %{
            status: updated.status,
            cancelled_wakes: wake_count,
            cancelled_runs: run_count
          }
        })

        :ok
      end
    end
  end

  defp reclassify?(%Issue{} = old_issue, %Issue{} = updated, attrs) do
    text_changed? =
      (Map.has_key?(attrs, :title) or Map.has_key?(attrs, "title")) and
        old_issue.title != updated.title

    desc_changed? =
      (Map.has_key?(attrs, :description) or Map.has_key?(attrs, "description")) and
        old_issue.description != updated.description

    (text_changed? or desc_changed?) and llm_sourced_routing?(updated)
  end

  defp llm_sourced_routing?(%Issue{monitor_state: %{"routing" => %{"source" => "llm"}}}), do: true
  defp llm_sourced_routing?(_), do: false

  defp do_update_issue(%Issue{} = issue, attrs) do
    attrs = with_status_side_effects(issue, attrs)

    changeset =
      issue
      |> Issue.changeset(attrs)
      |> optimistic_lock(:lock_version)

    try do
      Repo.update(changeset)
    rescue
      Ecto.StaleEntryError ->
        {:error,
         Ecto.Changeset.add_error(
           changeset,
           :lock_version,
           "is stale (concurrent modification)",
           stale: true
         )}
    end
  end

  defp with_status_side_effects(%Issue{} = issue, attrs) when is_map(attrs) do
    case extract_status(attrs) do
      :in_progress ->
        attrs
        |> put_attr_new(:started_at, issue.started_at || DateTime.utc_now())

      :done ->
        now = DateTime.utc_now()

        attrs
        |> put_attr_new(:completed_at, issue.completed_at || now)

      :cancelled ->
        now = DateTime.utc_now()

        attrs
        |> put_attr_new(:cancelled_at, issue.cancelled_at || now)

      _ ->
        attrs
    end
  end

  defp extract_status(attrs) do
    case attrs[:status] || attrs["status"] do
      status when is_atom(status) ->
        status

      status when is_binary(status) ->
        try do
          String.to_existing_atom(status)
        rescue
          ArgumentError -> status
        end

      status ->
        status
    end
  end

  defp put_attr_new(attrs, key, value) do
    if Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key)) do
      attrs
    else
      Map.put(attrs, key, DateTime.truncate(value, :second))
    end
  end

  def transition_issue(%Issue{} = issue, new_status, agent_id) when is_binary(agent_id) do
    issue = %{issue | execution_state: ExecutionState.normalize(issue.execution_state)}

    cond do
      new_status == :in_review and ExecutionState.active?(issue.execution_state) ->
        if issue.execution_state.current_participant == agent_id do
          do_transition(issue, new_status)
        else
          {:error, :unauthorized}
        end

      new_status == :in_review ->
        with {:ok, agent} <- Agents.get_agent(agent_id),
             :ok <- validate_reviewer_role(agent),
             {:ok, updated} <- do_transition(issue, new_status) do
          {:ok, updated}
        end

      new_status == :done and is_blocked?(issue) ->
        {:error, :blocked_by_active_issues}

      new_status == :done ->
        do_transition(issue, new_status)

      not StateMachine.valid_transition?(issue.status, new_status) ->
        {:error, :invalid_transition}

      true ->
        do_transition(issue, new_status)
    end
  end

  def transition_issue(%Issue{} = issue, new_status, nil) do
    issue = %{issue | execution_state: ExecutionState.normalize(issue.execution_state)}

    cond do
      new_status == :done and is_blocked?(issue) ->
        {:error, :blocked_by_active_issues}

      new_status == :done ->
        do_transition(issue, new_status)

      not StateMachine.valid_transition?(issue.status, new_status) ->
        {:error, :invalid_transition}

      true ->
        do_transition(issue, new_status)
    end
  end

  def transition_issue(%Issue{} = issue, new_status) do
    transition_issue(issue, new_status, nil)
  end

  @doc "Commits a human review using the authenticated user's identity and current company."
  defdelegate review_issue(issue, company_id, user_id, decision, opts \\ []),
    to: Cympho.Issues.HumanReview,
    as: :decide

  @doc false
  def publish_human_review(issue, updated, attrs) do
    publish_issue_update_effects(issue, updated, attrs)
    _ = cleanup_terminal_issue_runtime(issue, updated)
    finish_transition(issue, updated)
  end

  @doc """
  Transitions an issue through the owner-facing review readiness gates.

  `transition_issue/2` remains the low-level state-machine primitive for system
  lifecycle work and tests. Product surfaces and agent actions should use this
  function when moving work into review or closure so they cannot bypass the
  same evidence policy.
  """
  def transition_issue_with_review_gates(
        %Issue{} = issue,
        new_status,
        agent_id \\ nil,
        opts \\ []
      ) do
    issue = %{issue | execution_state: ExecutionState.normalize(issue.execution_state)}

    # The agent performing this transition. Its own in-flight run is treated
    # as completing (the orchestrator finalizes it right after these actions),
    # so it neither trips "1 run still active" nor leaves an older failed run
    # as the latest runtime evidence. submit_review passes it via opts because
    # agent_id must stay nil there (the 3-arg transition path would demand a
    # CTO/CEO reviewer role).
    acting_agent_id = Keyword.get(opts, :acting_agent_id, agent_id)

    with :ok <- validate_review_transition(issue, new_status, acting_agent_id) do
      if is_binary(agent_id),
        do: transition_issue(issue, new_status, agent_id),
        else: transition_issue(issue, new_status)
    end
  end

  @doc false
  def validate_review_transition(%Issue{} = issue, new_status, acting_agent_id \\ nil) do
    cond do
      new_status == :done and is_blocked?(issue) ->
        {:error, :blocked_by_active_issues}

      not StateMachine.valid_transition?(issue.status, new_status) ->
        {:error, :invalid_transition}

      (blockers = review_status_blockers(issue, new_status, acting_agent_id)) != [] ->
        {:error,
         {:review_gates_blocked,
          %{
            status: new_status,
            blockers: blockers,
            message: IssueDigest.review_status_block_message(new_status, blockers)
          }}}

      true ->
        :ok
    end
  end

  defp validate_reviewer_role(%Agent{} = agent) do
    if agent.role in [:cto, :ceo] do
      :ok
    else
      {:error, :chain_of_command_violation}
    end
  end

  defp review_status_blockers(%Issue{} = issue, status, current_agent_id) do
    issue =
      issue
      |> Repo.preload([:comments, :project], force: true)

    runs =
      issue.id
      |> HeartbeatEngine.list_runs_for_issue()
      |> complete_acting_agent_runs(current_agent_id)

    IssueDigest.review_status_blockers(
      issue,
      status,
      runs,
      WorkProducts.list_work_products(issue.id),
      list_child_issues(issue.id)
    )
  end

  # The acting agent's own in-flight run is the runtime evidence for this very
  # transition — the orchestrator finalizes it as completed right after the
  # action batch succeeds. Count it as completing rather than dropping it:
  # dropped, the latest terminal run is often an OLD failed attempt, which
  # flips the gate from "run still active" to "failed runs need attention" —
  # both unpassable from inside the run.
  defp complete_acting_agent_runs(runs, agent_id) when is_binary(agent_id) do
    Enum.map(runs, fn run ->
      if run.agent_id == agent_id and run.status in @active_run_statuses do
        %{run | status: "completed"}
      else
        run
      end
    end)
  end

  defp complete_acting_agent_runs(runs, _agent_id), do: runs

  defp do_transition(%Issue{} = issue, new_status) do
    issue = %{issue | execution_state: ExecutionState.normalize(issue.execution_state)}
    attrs = %{status: new_status}

    attrs =
      cond do
        new_status == :done and ExecutionState.active?(issue.execution_state) ->
          {:error, :execution_policy_not_complete}

        new_status == :in_review and ExecutionState.active?(issue.execution_state) and
            issue.execution_state.last_decision_outcome == :changes_requested ->
          case ExecutionPolicies.get_execution_policy(issue.execution_policy_id) do
            {:ok, policy} ->
              stage_config = ExecutionState.current_stage_config(issue.execution_state, policy)
              reviewer_id = ExecutionState.get_participant_id(stage_config)

              resubmit_state = %{
                issue.execution_state
                | last_decision_outcome: :approved,
                  current_participant: reviewer_id
              }

              Map.merge(attrs, %{
                execution_state: resubmit_state,
                assignee_id: resolve_next_assignee(reviewer_id)
              })

            {:error, _} ->
              attrs
          end

        new_status == :in_review and ExecutionState.active?(issue.execution_state) and
            issue.execution_state.current_stage_type == :executor ->
          case ExecutionPolicies.get_execution_policy(issue.execution_policy_id) do
            {:ok, policy} ->
              approved_state =
                ExecutionState.approve(
                  issue.execution_state,
                  issue.execution_state.current_participant
                )

              case ExecutionState.advance(
                     approved_state,
                     policy,
                     issue.execution_state.current_participant
                   ) do
                {:ok, next_state} ->
                  next_assignee = resolve_next_assignee(next_state.current_participant)

                  Map.merge(attrs, %{
                    execution_state: next_state,
                    assignee_id: next_assignee
                  })

                {:done, final_state} ->
                  Map.merge(attrs, %{
                    execution_state: final_state,
                    status: :done,
                    assignee_id: nil
                  })
              end

            {:error, _} ->
              attrs
          end

        true ->
          attrs
      end

    case attrs do
      {:error, _} = error when new_status == :done ->
        transition_to_done(issue, new_status, error)

      {:error, _} = error ->
        error

      attrs ->
        attrs = maybe_clear_checkout_on_leave_in_progress(issue, attrs)

        if extract_status(attrs) == :done do
          transition_to_done(issue, new_status, attrs)
        else
          do_transition_update(issue, attrs)
        end
    end
  end

  defp transition_to_done(%Issue{} = issue, requested_status, attrs_or_error) do
    Repo.transaction(fn ->
      case lock_issue_for_update(issue.id) do
        %Issue{} = locked_issue ->
          cond do
            active_blockers_exist?(issue.id) ->
              Repo.rollback(:blocked_by_active_issues)

            not StateMachine.valid_transition?(locked_issue.status, requested_status) ->
              Repo.rollback(:invalid_transition)

            match?({:error, _}, attrs_or_error) ->
              {:error, reason} = attrs_or_error
              Repo.rollback(reason)

            true ->
              case update_issue(issue, attrs_or_error) do
                {:ok, updated} -> updated
                {:error, reason} -> Repo.rollback(reason)
              end
          end

        nil ->
          Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, updated} -> finish_transition(issue, updated)
      {:error, reason} -> {:error, reason}
    end
  end

  # Board demotions (and any leave of :in_progress) must drop the runtime
  # checkout lock so the dispatcher does not treat the issue as still owned by
  # a run. Intentional assignee is preserved — reclaim is lock-only.
  defp maybe_clear_checkout_on_leave_in_progress(%Issue{} = issue, attrs) when is_map(attrs) do
    new_status = extract_status(attrs)

    leaving_in_progress? =
      issue.status == :in_progress and new_status not in [nil, :in_progress]

    has_checkout? = not is_nil(issue.checkout_run_id) or not is_nil(issue.checked_out_at)

    if (leaving_in_progress? or (has_checkout? and new_status not in [nil, :in_progress])) and
         not Map.has_key?(attrs, :checkout_run_id) and
         not Map.has_key?(attrs, "checkout_run_id") do
      attrs
      |> Map.put(:checkout_run_id, nil)
      |> Map.put(:checked_out_at, nil)
    else
      attrs
    end
  end

  defp do_transition_update(issue, attrs) do
    with {:ok, updated} <- update_issue(issue, attrs) do
      finish_transition(issue, updated)
    end
  end

  defp finish_transition(issue, updated) do
    effects = fn ->
      cond do
        updated.status in [:done, :cancelled] ->
          unblock_dependents(issue.id)
          maybe_complete_parent(updated)
          _ = Wakes.notify_children_completed(updated)

        updated.status == :in_review ->
          _ = Wakes.notify_child_in_review(updated)

        true ->
          :ok
      end

      if updated.status in [:done, :cancelled], do: Approvals.cancel_pending_for_issue(issue.id)
      :ok
    end

    if Process.get(:cympho_agent_actions_defer_terminal_effects, false),
      do: HeartbeatEngine.defer_post_commit(effects),
      else: effects.()

    {:ok, updated}
  end

  defp maybe_complete_parent(%Issue{parent_id: nil}), do: :ok

  defp maybe_complete_parent(%Issue{parent_id: parent_id}) do
    # Race-free auto-complete: lock the parent row, then check that no children
    # are open with an EXISTS query. Without the row lock, two siblings finishing
    # concurrently could both observe `all_done?` and double-transition; without
    # the EXISTS subquery, a new child created between read and act would slip
    # through.
    #
    # Root issues owned by a CEO get one extra step: instead of auto-:done,
    # we transition the root to :in_review and wake the CEO for terminal
    # sign-off. The CEO's `approve_issue` is the only path that runs the
    # `ensure_approval_quality` gate, so bypassing it would silently skip
    # the boss-level review of the deliverable that matters most.
    Repo.transaction(fn ->
      parent =
        from(i in Issue, where: i.id == ^parent_id, lock: "FOR UPDATE")
        |> Repo.one()
        |> case do
          %Issue{} = p -> Repo.preload(p, :assignee)
          other -> other
        end

      with %Issue{} = parent <- parent,
           false <- parent.status in [:done, :cancelled],
           false <- parent_has_open_child?(parent_id) do
        if root_with_ceo_review?(parent) do
          case do_transition(parent, :in_review) do
            {:ok, transitioned} ->
              _ = Wakes.wake_for_final_review(transitioned)
              add_system_comment(parent, "Subtree complete — awaiting CEO sign-off")
              :ok

            {:error, reason} ->
              Repo.rollback(reason)
          end
        else
          if parent.status in [:blocked, "blocked"] do
            restored =
              case get_in(parent.monitor_state || %{}, ["decomposition_owner_id"]) do
                owner_id when is_binary(owner_id) ->
                  case Agents.get_agent(owner_id) do
                    {:ok, agent} ->
                      if agent.governance_status != "terminated",
                        do: owner_id,
                        else: parent.assignee_id

                    _ ->
                      parent.assignee_id
                  end

                _ ->
                  parent.assignee_id
              end

            monitor =
              Map.drop(parent.monitor_state || %{}, [
                "decomposition_parked",
                "decomposition_owner_id"
              ])

            case update_issue(parent, %{
                   status: :todo,
                   assignee_id: restored,
                   checkout_run_id: nil,
                   checked_out_at: nil,
                   monitor_state: monitor
                 }) do
              {:ok, _} ->
                add_system_comment(parent, "Reopened after child completion")
                :ok

              {:error, reason} ->
                Repo.rollback(reason)
            end
          else
            case do_transition(parent, :done) do
              {:ok, _} ->
                add_system_comment(parent, "Auto-completed: all sub-issues are done")
                :ok

              {:error, reason} ->
                Repo.rollback(reason)
            end
          end
        end
      else
        _ -> :ok
      end
    end)

    :ok
  end

  defp root_with_ceo_review?(%Issue{parent_id: nil} = parent) do
    role_string = parent.assigned_role && to_string(parent.assigned_role)
    role_string == "ceo" or assignee_role(parent) == :ceo
  end

  defp root_with_ceo_review?(_), do: false

  defp assignee_role(%Issue{assignee: %Agent{role: role}}), do: role
  defp assignee_role(_), do: nil

  defp parent_has_open_child?(parent_id) do
    from(c in Issue,
      where: c.parent_id == ^parent_id and c.status not in [:done, :cancelled]
    )
    |> Repo.exists?()
  end

  defp resolve_next_assignee(participant_id) when is_binary(participant_id) do
    case Agents.get_agent(participant_id) do
      {:ok, _agent} -> participant_id
      {:error, _} -> nil
    end
  end

  defp resolve_next_assignee(_), do: nil

  @doc """
  Picks the agent to assign as the next reviewer for `issue`, given the role
  the submitter wants to review (e.g. `"cto"`). When the requested role is
  blank, the role is inferred from the same routing evidence.

  Resolution order — first match wins:
  1. `issue.last_reviewer_id` if that agent is alive, in the same company, and
     their role matches `requested_role`. Round-2+ reviews stay with the
     reviewer who saw the first round.
  2. The submitting `agent`'s `parent_id` if that parent's role matches
     `requested_role`. The chain-of-command default — engineer ↦ CTO.
  3. `nil`. Lets the dispatcher load-balance via role pool.

  This function is the single source of truth for picking a reviewer on
  `submit_review`; if you add a new path that needs a reviewer, route it
  through here so continuity is preserved.
  """
  @spec resolve_reviewer(Issue.t(), Agent.t(), String.t() | nil) :: binary() | nil
  def resolve_reviewer(%Issue{} = issue, %Agent{} = agent, requested_role)
      when is_binary(requested_role) or is_nil(requested_role) do
    requested_role =
      if is_binary(requested_role) and String.trim(requested_role) == "",
        do: nil,
        else: requested_role

    last_reviewer_match(issue, agent, requested_role) ||
      parent_match(agent, requested_role)
  end

  @doc "Infers the next reviewer's role from issue-local routing evidence."
  @spec resolve_reviewer_role(Issue.t(), Agent.t()) :: String.t() | nil
  def resolve_reviewer_role(%Issue{} = issue, %Agent{} = agent) do
    with reviewer_id when is_binary(reviewer_id) <- resolve_reviewer(issue, agent, nil),
         {:ok, %Agent{role: role}} when is_atom(role) <- Agents.get_agent(reviewer_id) do
      Atom.to_string(role)
    else
      _ -> nil
    end
  end

  defp last_reviewer_match(%Issue{last_reviewer_id: nil}, _agent, _requested_role), do: nil

  defp last_reviewer_match(
         %Issue{last_reviewer_id: id, company_id: company_id},
         _agent,
         requested_role
       )
       when is_binary(id) do
    case Agents.get_agent(id) do
      {:ok, %Agent{status: status} = reviewer}
      when status != :terminated ->
        cond do
          reviewer.company_id != company_id -> nil
          role_matches?(reviewer.role, requested_role) -> id
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp parent_match(%Agent{parent_id: nil}, _requested_role), do: nil

  defp parent_match(%Agent{parent_id: parent_id}, requested_role) do
    case Agents.get_agent(parent_id) do
      {:ok, %Agent{role: parent_role}} ->
        if role_matches?(parent_role, requested_role), do: parent_id, else: nil

      _ ->
        nil
    end
  end

  defp role_matches?(_role, nil), do: true

  defp role_matches?(role, requested) when is_atom(role) do
    to_string(role) == to_string(requested)
  end

  defp role_matches?(role, requested), do: to_string(role) == to_string(requested)

  defp cancel_pending_approvals(issue_id) do
    try do
      Cympho.Approvals.cancel_pending_for_issue(issue_id)
    rescue
      e ->
        Logger.warning("cancel_pending_approvals: failed for issue #{issue_id}",
          error: inspect(e)
        )

        :ok
    end
  end

  def valid_transitions(%Issue{} = issue) do
    StateMachine.valid_transitions(issue.status)
  end

  def is_blocked?(%Issue{} = issue) do
    blocked_by =
      case issue.blocked_by do
        %Ecto.Association.NotLoaded{} -> []
        nil -> []
        list when is_list(list) -> list
      end

    Enum.any?(blocked_by, fn blocker ->
      blocker.status != :done and blocker.status != :cancelled
    end)
  end

  def active_blockers(%Issue{} = issue) do
    blocked_by = issue.blocked_by || []

    Enum.filter(blocked_by, fn blocker ->
      blocker.status != :done and blocker.status != :cancelled
    end)
  end

  @doc """
  For each issue that this issue blocks, check if ALL of its blockers are now done.
  If so, transition it to :todo (unblocked), add a system comment, and enqueue a
  durable `issue_blockers_resolved` wake via `Wakes.notify_blockers_resolved/1`
  (assignee wake or unassigned `poll_now` resume).
  """
  def unblock_dependents(blocker_issue_id) do
    # Find all issues where this issue is a blocker
    dependent_ids =
      Repo.all(
        from bb in "issue_blockers",
          where: bb.blocking_issue_id == type(^blocker_issue_id, Ecto.UUID),
          select: bb.blocked_issue_id
      )
      |> Enum.map(&load_uuid/1)

    # Load every still-blocked dependent (with blockers preloaded) in one query
    # rather than one get_issue per dependent.
    dependents =
      from(i in Issue, where: i.id in ^dependent_ids and i.status == :blocked)
      |> Repo.all()
      |> Repo.preload([:blocked_by])

    {unblocked_ids, company_ids} =
      Enum.reduce(dependents, {[], MapSet.new()}, fn dependent, {ids, companies} ->
        if all_blockers_done?(dependent) do
          case update_issue(dependent, %{status: :todo}) do
            {:ok, updated} ->
              add_system_comment(updated, "Auto-unblocked")

              companies =
                if is_binary(updated.company_id),
                  do: MapSet.put(companies, updated.company_id),
                  else: companies

              {[updated.id | ids], companies}

            {:error, _} ->
              {ids, companies}
          end
        else
          {ids, companies}
        end
      end)

    # Durable wakes after dependents are :todo so unassigned work can resume
    # via Dispatcher.poll_now (blocked candidates are not auto-dispatched).
    if unblocked_ids != [] do
      case Repo.get(Issue, blocker_issue_id) do
        %Issue{} = blocker ->
          _ = Wakes.notify_blockers_resolved(blocker)

          # Status broadcasts race ahead of wake enqueue. Tell board/inbox
          # surfaces to reload pending wake badges after durable wakes land.
          Enum.each(company_ids, &broadcast_pending_wakes_changed/1)

        _ ->
          :ok
      end
    end

    :ok
  end

  defp broadcast_pending_wakes_changed(company_id) do
    Cympho.PubSubGuard.company_broadcast(
      company_id,
      "issues",
      {:pending_wakes_changed, company_id}
    )
  end

  defp all_blockers_done?(%Issue{} = issue) do
    blockers = issue.blocked_by || []
    Enum.all?(blockers, fn blocker -> blocker.status in [:done, :cancelled] end)
  end

  defp add_system_comment(%Issue{} = issue, body) do
    Comments.create_comment(%{
      body: body,
      author_type: "system",
      author_id: "00000000-0000-0000-0000-000000000000",
      issue_id: issue.id
    })
  end

  @spec load_uuid(binary()) :: binary()
  defp load_uuid(id) do
    if is_binary(id) and byte_size(id) == 16 do
      Ecto.UUID.load!(id)
    else
      id
    end
  end

  @spec dump_uuid(binary()) :: binary()
  defp dump_uuid(id) do
    Ecto.UUID.dump!(id)
  end

  def checkout_issue(issue, agent_id, required_role \\ nil)

  def checkout_issue(%Issue{} = issue, %Agent{} = agent, required_role) do
    checkout_issue(issue, agent.id, required_role)
  end

  def checkout_issue(%Agent{} = agent, %Issue{} = issue, required_role) do
    checkout_issue(issue, agent.id, required_role)
  end

  def checkout_issue(%Issue{} = issue, agent_id, required_role) do
    Repo.transaction(fn ->
      # The agent row is the durable capacity mutex. The capacity count and
      # issue transition must share this lock or concurrent checkouts of two
      # different issues can both observe a free slot and exceed
      # max_concurrent_jobs. Lock the issue too so every eligibility decision
      # below is made from one authoritative snapshot.
      agent =
        Agent
        |> where([a], a.id == ^agent_id)
        |> lock("FOR UPDATE")
        |> Repo.one!()

      current_issue =
        Issue
        |> where([i], i.id == ^issue.id)
        |> lock("FOR UPDATE")
        |> Repo.one!()

      current_issue = Repo.preload(current_issue, :blocked_by)
      checkout_locked(current_issue, agent, required_role)
    end)
    |> unwrap_checkout_transaction()
  end

  defp checkout_locked(%Issue{} = current_issue, %Agent{} = agent, required_role) do
    agent_id = agent.id

    cond do
      not same_company?(current_issue, agent) ->
        {:error, :company_mismatch}

      current_issue.assignee_id != nil and current_issue.assignee_id != agent_id ->
        {:error, :already_assigned}

      issue_runtime_paused?(current_issue) ->
        {:error, :issue_runtime_paused}

      company_runtime_paused?(current_issue) ->
        {:error, :company_paused}

      current_issue.status in [:done, :cancelled] ->
        {:error, :terminal_issue}

      current_issue.assignee_id == agent_id ->
        refresh_existing_checkout(current_issue, agent, required_role)

      Agents.is_agent_at_capacity?(agent) ->
        {:error, :agent_at_capacity}

      not Issue.role_authorized?(agent.role, required_role) ->
        {:error, :chain_of_command_violation}

      is_blocked?(current_issue) ->
        {:error, :blocked_by_active_issues}

      true ->
        atomic_checkout(current_issue, agent_id, required_role)
    end
  end

  defp unwrap_checkout_transaction({:ok, {:ok, {:assigned, old_issue, checked_out}}}) do
    checked_out = preload_issue(checked_out)

    Activities.log_activity(%{
      issue_id: checked_out.id,
      company_id: checked_out.company_id,
      actor_type: "agent",
      actor_id: checked_out.assignee_id,
      action: "assigned",
      metadata: %{assignee_id: checked_out.assignee_id, atomic: true}
    })

    broadcast_issue_update(checked_out, :issue_updated, %{
      checkout_agent_id: checked_out.assignee_id,
      status: :in_progress
    })

    _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(old_issue, checked_out)

    {:ok, checked_out}
  end

  defp unwrap_checkout_transaction({:ok, {:ok, {:updated, old_issue, updated, attrs}}}) do
    finalize_issue_update(old_issue, updated, attrs)
  end

  defp unwrap_checkout_transaction({:ok, {:ok, {:unchanged, issue}}}) do
    {:ok, preload_issue(issue)}
  end

  defp unwrap_checkout_transaction({:ok, {:error, _reason} = error}), do: error
  defp unwrap_checkout_transaction({:error, reason}), do: {:error, reason}

  def release_issue(%Issue{} = issue, target_status \\ :todo) do
    atomic_release(issue, target_status, require_owner?: true)
  end

  def force_release_issue(%Issue{} = issue, target_status \\ :todo) do
    atomic_release(issue, target_status, require_owner?: false)
  end

  @doc """
  Releases only the exact unbound checkout represented by `issue`.

  Dispatcher startup failures use this compare-and-set before a run owns the
  checkout. If another run has bound the checkout, or a successor has otherwise
  updated the issue, cleanup loses safely instead of clearing the new owner.
  """
  @spec release_unbound_checkout(Issue.t(), atom()) ::
          {:ok, Issue.t()} | {:error, :checkout_conflict}
  def release_unbound_checkout(%Issue{} = issue, target_status \\ :todo) do
    atomic_release(issue, target_status,
      require_owner?: true,
      require_unbound_snapshot?: true
    )
  end

  @doc """
  Atomically binds an agent's checked-out issue to the run that owns it.

  A same-agent retry may bind after the prior terminal run released the issue
  back to `:todo`; binding promotes it to `:in_progress` in the same compare-
  and-set. A different run already stored in `checkout_run_id` always wins.
  """
  @spec bind_checkout_run(binary(), binary(), binary()) ::
          {:ok, Issue.t()} | {:error, :not_found | :checkout_run_conflict}
  def bind_checkout_run(issue_id, agent_id, run_id)
      when is_binary(issue_id) and is_binary(agent_id) and is_binary(run_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {count, _} =
      from(i in Issue,
        where:
          i.id == ^issue_id and i.assignee_id == ^agent_id and
            i.status in ^[:todo, :in_progress] and
            (is_nil(i.checkout_run_id) or i.checkout_run_id == ^run_id)
      )
      |> Repo.update_all(
        set: [
          checkout_run_id: run_id,
          checked_out_at: now,
          status: :in_progress,
          updated_at: now
        ],
        inc: [lock_version: 1]
      )

    case count do
      1 -> get_issue(issue_id)
      _ -> bind_checkout_run_error(issue_id)
    end
  end

  def bind_checkout_run(_issue_id, _agent_id, _run_id), do: {:error, :checkout_run_conflict}

  @doc """
  Clears a stale checkout lock without changing the intended assignee.

  Runtime recovery uses this when an issue is stranded by a dead run or stale
  checkout. Unlike `force_release_issue/2`, this keeps `assignee_id` intact so
  the next dispatcher pass can resume the same owner instead of silently
  unassigning the task.
  """
  def clear_checkout_lock(%Issue{} = issue, target_status \\ :todo) do
    atomic_clear_checkout_lock(issue, target_status)
  end

  @doc "Clears an exact checkout snapshot without emitting pre-commit side effects."
  @spec clear_checkout_lock_deferred(Issue.t(), atom()) ::
          {:ok, Issue.t()} | {:error, :checkout_conflict}
  def clear_checkout_lock_deferred(%Issue{} = issue, target_status \\ :todo) do
    atomic_clear_checkout_lock(issue, target_status, true)
  end

  @doc """
  Clears checkout metadata only when `run_id` still owns it.

  An unbound checkout is intentionally not treated as owned by a legacy run:
  it may belong to a newer same-agent dispatch that has not bound its run yet.
  """
  @spec clear_checkout_lock_for_run(binary(), binary(), binary(), atom()) ::
          {:ok, Issue.t()} | {:error, :not_found | :checkout_not_owned}
  def clear_checkout_lock_for_run(issue_id, agent_id, run_id, target_status \\ :todo)

  def clear_checkout_lock_for_run(issue_id, agent_id, run_id, target_status)
      when is_binary(issue_id) and is_binary(agent_id) and is_binary(run_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    previous = Repo.get(Issue, issue_id)

    {count, _} =
      from(i in Issue,
        where:
          i.id == ^issue_id and i.assignee_id == ^agent_id and
            i.checkout_run_id == ^run_id
      )
      |> Repo.update_all(
        set: [
          checkout_run_id: nil,
          checked_out_at: nil,
          status: target_status,
          updated_at: now
        ],
        inc: [lock_version: 1]
      )

    case count do
      1 ->
        with {:ok, cleared} <- get_issue(issue_id) do
          _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(previous, cleared)
          {:ok, cleared}
        end

      _ ->
        checkout_run_clear_error(issue_id)
    end
  end

  def clear_checkout_lock_for_run(_issue_id, _agent_id, _run_id, _target_status),
    do: {:error, :checkout_not_owned}

  # Fail-closed: both sides must have a non-nil company_id and they must match.
  # A nil on either side used to treat cross-tenant pairs as same-company.
  # Fail-closed: both sides must share a non-blank company_id. Empty strings
  # previously compared equal and could pass checkout.
  defp same_company?(%Issue{company_id: issue_company_id}, %Agent{company_id: agent_company_id})
       when is_binary(issue_company_id) and issue_company_id != "" and
              is_binary(agent_company_id) and agent_company_id != "",
       do: issue_company_id == agent_company_id

  defp same_company?(_issue, _agent), do: false

  defp bind_checkout_run_error(issue_id) do
    case Repo.get(Issue, issue_id) do
      nil -> {:error, :not_found}
      _issue -> {:error, :checkout_run_conflict}
    end
  end

  defp checkout_run_clear_error(issue_id) do
    case Repo.get(Issue, issue_id) do
      nil -> {:error, :not_found}
      _issue -> {:error, :checkout_not_owned}
    end
  end

  defp company_runtime_paused?(%Issue{company_id: nil}), do: false

  defp company_runtime_paused?(%Issue{company_id: company_id}) do
    case Repo.get(Company, company_id) do
      %Company{} = company -> not Companies.active?(company)
      nil -> false
    end
  end

  defp atomic_checkout(%Issue{} = issue, agent_id, required_role) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    set_fields =
      [
        assignee_id: agent_id,
        status: :in_progress,
        checked_out_at: now,
        started_at: now,
        updated_at: now
      ]
      |> maybe_put_assigned_role(required_role)

    query =
      from(i in Issue,
        where:
          i.id == ^issue.id and is_nil(i.assignee_id) and
            i.status in ^[:backlog, :todo, :in_progress, :in_review, :blocked] and
            fragment(
              "COALESCE((?->'issue_runtime'->>'paused')::boolean, false) = false",
              i.monitor_state
            )
      )
      |> require_active_company_for_checkout(issue.company_id)

    {count, _} = Repo.update_all(query, set: set_fields, inc: [lock_version: 1])

    case count do
      1 ->
        with {:ok, checked_out} <- get_issue(issue.id) do
          {:ok, {:assigned, issue, checked_out}}
        end

      _ ->
        case Repo.get(Issue, issue.id) do
          %Issue{assignee_id: other_id} when not is_nil(other_id) and other_id != agent_id ->
            {:error, :already_assigned}

          %Issue{status: status} when status in [:done, :cancelled] ->
            {:error, :terminal_issue}

          %Issue{} = issue ->
            cond do
              issue_runtime_paused?(issue) -> {:error, :issue_runtime_paused}
              company_runtime_paused?(issue) -> {:error, :company_paused}
              true -> {:error, :checkout_conflict}
            end

          nil ->
            {:error, :not_found}
        end
    end
  end

  defp refresh_existing_checkout(%Issue{} = issue, %Agent{} = agent, required_role) do
    cond do
      issue_runtime_paused?(issue) ->
        {:error, :issue_runtime_paused}

      company_runtime_paused?(issue) ->
        {:error, :company_paused}

      issue.status in [:done, :cancelled] ->
        {:error, :terminal_issue}

      Agents.is_agent_at_capacity?(agent) and issue.status != :in_progress ->
        {:error, :agent_at_capacity}

      not Issue.role_authorized?(agent.role, required_role) ->
        {:error, :chain_of_command_violation}

      issue.status != :in_progress and is_blocked?(issue) ->
        {:error, :blocked_by_active_issues}

      issue.status in [:todo, :in_review, :backlog, :blocked] ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        attrs =
          %{
            status: :in_progress,
            checked_out_at: now,
            started_at: issue.started_at || now,
            actor_type: "agent",
            actor_id: agent.id
          }
          |> maybe_put_assigned_role_map(required_role)

        case do_update_issue(issue, attrs) do
          {:ok, updated} -> {:ok, {:updated, issue, updated, attrs}}
          {:error, _reason} = error -> error
        end

      true ->
        {:ok, {:unchanged, issue}}
    end
  end

  defp require_active_company_for_checkout(query, nil), do: query

  defp require_active_company_for_checkout(query, company_id) do
    from(i in query,
      join: c in Company,
      on: c.id == i.company_id,
      where: c.id == ^company_id and c.status == "active"
    )
  end

  defp maybe_put_assigned_role(set_fields, nil), do: set_fields

  defp maybe_put_assigned_role(set_fields, role),
    do: Keyword.put(set_fields, :assigned_role, to_string(role))

  defp maybe_put_assigned_role_map(attrs, nil), do: attrs

  defp maybe_put_assigned_role_map(attrs, role),
    do: Map.put(attrs, :assigned_role, to_string(role))

  defp atomic_release(%Issue{} = issue, target_status, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    require_owner? = Keyword.get(opts, :require_owner?, true)
    require_unbound_snapshot? = Keyword.get(opts, :require_unbound_snapshot?, false)

    query =
      from(i in Issue,
        where: i.id == ^issue.id
      )

    query =
      if require_owner? and issue.assignee_id do
        where(query, [i], i.assignee_id == ^issue.assignee_id)
      else
        query
      end

    query =
      if require_unbound_snapshot? do
        from(i in query,
          where:
            i.status == ^:in_progress and is_nil(i.checkout_run_id) and
              i.checked_out_at == ^issue.checked_out_at and
              i.lock_version == ^issue.lock_version
        )
      else
        query
      end

    {count, _} =
      query
      |> Repo.update_all(
        set: [
          assignee_id: nil,
          checkout_run_id: nil,
          checked_out_at: nil,
          status: target_status,
          updated_at: now
        ],
        inc: [lock_version: 1]
      )

    case count do
      1 ->
        with {:ok, released} <- get_issue(issue.id) do
          if Process.get(:cympho_agent_actions_defer_terminal_effects, false) do
            _ = HeartbeatEngine.defer_issue_release(issue, released, target_status)
          else
            publish_issue_release(issue, released, target_status)
          end

          {:ok, released}
        end

      _ ->
        {:error, :checkout_conflict}
    end
  end

  @doc false
  def publish_deferred_issue_release(issue, released, target_status) do
    publish_issue_release(issue, released, target_status)
  end

  defp publish_issue_release(issue, released, target_status) do
    Activities.log_activity(%{
      issue_id: released.id,
      company_id: released.company_id,
      actor_type: "system",
      action: "unassigned",
      metadata: %{previous_assignee_id: issue.assignee_id, target_status: target_status}
    })

    broadcast_issue_update(released, :issue_updated, %{status: target_status})
    _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(issue, released)
    :ok
  end

  # Compare-and-set on the caller's ownership snapshot. A successor that bound a
  # new `checkout_run_id` (or re-checked out with a newer timestamp / lock)
  # must not be cleared by a stale reclaim. Assignee is intentionally preserved.
  defp atomic_clear_checkout_lock(%Issue{} = issue, target_status, defer_side_effects? \\ false) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query =
      from(i in Issue,
        where: i.id == ^issue.id and i.lock_version == ^issue.lock_version
      )

    query =
      case {issue.checkout_run_id, issue.checked_out_at} do
        {run_id, _} when is_binary(run_id) ->
          from(i in query, where: i.checkout_run_id == ^run_id)

        {nil, %DateTime{} = checked_out_at} ->
          from(i in query,
            where: is_nil(i.checkout_run_id) and i.checked_out_at == ^checked_out_at
          )

        {nil, nil} ->
          from(i in query, where: is_nil(i.checkout_run_id) and is_nil(i.checked_out_at))
      end

    {count, _} =
      query
      |> Repo.update_all(
        set: [
          checkout_run_id: nil,
          checked_out_at: nil,
          status: target_status,
          updated_at: now
        ],
        inc: [lock_version: 1]
      )

    case count do
      1 ->
        with {:ok, recovered} <- get_issue(issue.id) do
          unless defer_side_effects? do
            Activities.log_activity(%{
              issue_id: recovered.id,
              company_id: recovered.company_id,
              actor_type: "system",
              action: "checkout_lock_cleared",
              metadata: %{
                previous_assignee_id: issue.assignee_id,
                target_status: target_status
              }
            })

            broadcast_issue_update(recovered, :issue_updated, %{status: target_status})
            _ = Cympho.OwnerAttention.maybe_notify_human_action_membership(issue, recovered)
          end

          {:ok, recovered}
        end

      _ ->
        {:error, :checkout_conflict}
    end
  end

  defp preload_issue(%Issue{} = issue) do
    Repo.preload(issue, [:comments, :blocked_by, :blocks, :assignee, :labels])
  end

  defp broadcast_issue_update(%Issue{} = issue, event_type, metadata) do
    Cympho.PubSubGuard.company_broadcast(
      issue.company_id,
      "issues",
      {:issue_updated, with_actor(issue)}
    )

    CymphoWeb.Events.broadcast_issue_update(issue, event_type, metadata)
  end

  def add_blocker(%Issue{} = blocked_issue, %Issue{} = blocker_issue) do
    if blocked_issue.id == blocker_issue.id do
      {:error, :cannot_block_self}
    else
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.transaction(fn ->
        locked = lock_blocker_issue_pair!(blocked_issue.id, blocker_issue.id)
        locked_blocked_issue = Map.fetch!(locked, blocked_issue.id)
        locked_blocker_issue = Map.fetch!(locked, blocker_issue.id)

        cond do
          locked_blocked_issue.company_id != locked_blocker_issue.company_id ->
            Repo.rollback(:not_found)

          locked_blocked_issue.status in @terminal_issue_statuses and
              locked_blocker_issue.status not in @terminal_issue_statuses ->
            Repo.rollback(:terminal_issue)

          transitively_blocked_by?(locked_blocker_issue, locked_blocked_issue) ->
            Repo.rollback(:circular_blocker)

          true ->
            result =
              Repo.query!(
                """
                  INSERT INTO issue_blockers (blocked_issue_id, blocking_issue_id, inserted_at, updated_at)
                  VALUES ($1, $2, $3, $4)
                  ON CONFLICT DO NOTHING
                """,
                [dump_uuid(blocked_issue.id), dump_uuid(blocker_issue.id), now, now]
              )

            if result.num_rows == 1 do
              touch_blocker_issue!(blocked_issue.id, now)
            end

            {Repo.get!(Issue, blocked_issue.id), result.num_rows == 1}
        end
      end)
      |> case do
        {:ok, {issue, inserted?}} ->
          issue = Repo.preload(issue, [:comments, :blocked_by, :blocks])

          if inserted? do
            Activities.log_activity(%{
              issue_id: issue.id,
              company_id: issue.company_id,
              actor_type: "system",
              action: "blocker_added",
              metadata: %{blocker_id: blocker_issue.id}
            })

            Cympho.PubSubGuard.company_broadcast(
              issue.company_id,
              "issues",
              {:issue_updated, with_actor(issue)}
            )
          end

          {:ok, Repo.preload(issue, [:comments, :blocked_by, :blocks, :labels])}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp lock_blocker_issue_pair!(blocked_issue_id, blocker_issue_id) do
    [blocked_issue_id, blocker_issue_id]
    |> Enum.sort()
    |> Map.new(fn issue_id ->
      case lock_issue_for_update(issue_id) do
        %Issue{} = issue -> {issue_id, issue}
        nil -> Repo.rollback(:not_found)
      end
    end)
  end

  defp lock_issue_for_update(issue_id) do
    Repo.one(from i in Issue, where: i.id == ^issue_id, lock: "FOR UPDATE")
  end

  @doc false
  def active_blockers_exist?(issue_id) do
    Repo.exists?(
      from bb in "issue_blockers",
        join: blocker in Issue,
        on: blocker.id == type(bb.blocking_issue_id, Ecto.UUID),
        where:
          bb.blocked_issue_id == type(^issue_id, Ecto.UUID) and
            blocker.status not in ^@terminal_issue_statuses
    )
  end

  defp touch_blocker_issue!(issue_id, now) do
    from(i in Issue, where: i.id == ^issue_id)
    |> Repo.update_all(set: [updated_at: now], inc: [lock_version: 1])

    :ok
  end

  defp transitively_blocked_by?(issue, target) do
    visited = MapSet.new()
    do_transitively_blocked_by?(issue.id, target.id, visited)
  end

  defp do_transitively_blocked_by?(current_id, target_id, visited) do
    if MapSet.member?(visited, current_id) do
      false
    else
      visited = MapSet.put(visited, current_id)

      blocker_ids =
        Repo.all(
          from bb in "issue_blockers",
            where: bb.blocked_issue_id == type(^current_id, Ecto.UUID),
            select: bb.blocking_issue_id
        )

      Enum.any?(blocker_ids, fn blocker_id ->
        blocker_string = load_uuid(blocker_id)

        if blocker_string == target_id do
          true
        else
          do_transitively_blocked_by?(blocker_string, target_id, visited)
        end
      end)
    end
  end

  def remove_blocker(%Issue{} = blocked_issue, %Issue{} = blocker_issue) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transaction(fn ->
      locked = lock_blocker_issue_pair!(blocked_issue.id, blocker_issue.id)

      locked_blocked_issue = Map.fetch!(locked, blocked_issue.id)
      locked_blocker_issue = Map.fetch!(locked, blocker_issue.id)

      if locked_blocked_issue.company_id != locked_blocker_issue.company_id do
        Repo.rollback(:not_found)
      end

      {count, _} =
        from(bb in "issue_blockers",
          where:
            bb.blocked_issue_id == type(^blocked_issue.id, Ecto.UUID) and
              bb.blocking_issue_id == type(^blocker_issue.id, Ecto.UUID)
        )
        |> Repo.delete_all()

      if count == 0 do
        Repo.rollback(:not_found)
      else
        touch_blocker_issue!(blocked_issue.id, now)
        Repo.get!(Issue, blocked_issue.id)
      end
    end)
    |> case do
      {:ok, issue} ->
        issue = Repo.preload(issue, [:comments, :blocked_by, :blocks, :labels])

        Activities.log_activity(%{
          issue_id: issue.id,
          company_id: issue.company_id,
          actor_type: "system",
          action: "blocker_removed",
          metadata: %{blocker_id: blocker_issue.id}
        })

        Cympho.PubSubGuard.company_broadcast(
          issue.company_id,
          "issues",
          {:issue_updated, with_actor(issue)}
        )

        {:ok, issue}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Deletes an issue. Returns `{:error, :goal_run_planning_task}` and changes
  nothing when a hands-off run points at the issue as its planning task: the
  run's report reads that task, and a delete would take the issue and run locks
  in the opposite order to the run's clean-up.
  """
  def delete_issue(%Issue{} = issue) do
    if Cympho.GoalRuns.planning_issue?(issue.id) do
      {:error, :goal_run_planning_task}
    else
      cancel_pending_approvals(issue.id)

      case Repo.delete(issue) do
        {:ok, _issue} ->
          # Stop the per-issue Orchestrator GenServer so it doesn't outlive the
          # row. Without this it survives until the dispatcher reconciliation
          # loop (~30s) and races against issue re-creation.
          :ok = Cympho.Orchestrator.stop(issue.id, :issue_deleted)

          Approvals.cancel_pending_for_issue(issue.id)

          Cympho.PubSubGuard.company_broadcast(
            issue.company_id,
            "issues",
            {:issue_deleted, issue.id}
          )

          :ok

        {:error, changeset} ->
          {:error, changeset}
      end
    end
  end

  @doc """
  Assigns an execution policy to an issue and initializes the execution state.
  Sets the issue assignee to the executor_id.
  """
  @spec assign_execution_policy(Issue.t(), binary(), binary()) ::
          {:ok, Issue.t()}
          | {:error, :not_found | :invalid_policy_stages | :invalid_executor | Ecto.Changeset.t()}
  def assign_execution_policy(%Issue{} = issue, policy_id, executor_id) do
    if is_nil(issue.company_id) do
      {:error, :not_found}
    else
      case ExecutionPolicies.get_company_execution_policy(issue.company_id, policy_id) do
        {:ok, %ExecutionPolicy{stage_configs: stage_configs} = policy} ->
          if length(stage_configs) == 0 do
            {:error, :invalid_policy_stages}
          else
            case Agents.get_company_agent(issue.company_id, executor_id) do
              {:ok, _agent} ->
                state = ExecutionState.initialize(policy, executor_id)

                attrs = %{
                  execution_policy_id: policy_id,
                  execution_state: state,
                  assignee_id: executor_id,
                  status: :in_progress
                }

                update_issue(issue, attrs)

              {:error, _} ->
                {:error, :invalid_executor}
            end
          end

        {:error, :not_found} ->
          {:error, :not_found}
      end
    end
  end

  @doc """
  Handles a decision (approve/request_changes) for an issue with an execution policy.
  Advances the execution state and assigns the issue to the next participant.

  - :approve - advances to next stage or marks done if final stage
  - :request_changes - returns to executor with in_progress status
  """
  @spec execution_policy_decision(Issue.t(), :approve | :request_changes, binary()) ::
          {:ok, Issue.t()} | {:error, atom() | Ecto.Changeset.t()}
  def execution_policy_decision(%Issue{} = issue, decision, decided_by) do
    state = ExecutionState.normalize(issue.execution_state)
    issue = %{issue | execution_state: state}

    cond do
      not ExecutionState.active?(state) ->
        {:error, :execution_policy_not_active}

      decided_by != state.current_participant ->
        {:error, :unauthorized}

      true ->
        policy = ExecutionPolicies.get_execution_policy!(issue.execution_policy_id)

        with :ok <- check_require_different_actor(issue, policy, decided_by),
             :ok <- check_require_human(issue, policy, decided_by) do
          do_execution_policy_decision(issue, decision, decided_by)
        end
    end
  end

  defp check_require_different_actor(issue, policy, decided_by) do
    if ExecutionState.require_different_actor?(issue.execution_state, policy) do
      executor_id = ExecutionState.original_executor(issue.execution_state)

      if decided_by == executor_id do
        {:error, :require_different_actor}
      else
        :ok
      end
    else
      :ok
    end
  end

  defp check_require_human(issue, policy, decided_by) do
    if ExecutionState.require_human?(issue.execution_state, policy) do
      case Agents.get_agent(decided_by) do
        {:ok, _agent} -> {:error, :require_human}
        {:error, _} -> :ok
      end
    else
      :ok
    end
  end

  defp do_execution_policy_decision(%Issue{} = issue, decision, decided_by) do
    policy = ExecutionPolicies.get_execution_policy!(issue.execution_policy_id)

    case decision do
      :approve ->
        approved_state = ExecutionState.approve(issue.execution_state, decided_by)

        completed_index = approved_state.current_stage_index

        case ExecutionState.advance(approved_state, policy, decided_by) do
          {:done, final_state} ->
            result =
              update_issue(issue, %{
                status: :done,
                execution_state: final_state,
                assignee_id: nil
              })

            case result do
              {:ok, updated} ->
                unblock_dependents(issue.id)
                _ = Wakes.notify_children_completed(issue)
                maybe_trigger_verification(updated)

              {:error, _} ->
                :ok
            end

            broadcast_stage_completed(result, policy, completed_index, :final)
            result

          {:ok, next_state} ->
            next_assignee = next_state.current_participant

            result =
              update_issue(issue, %{
                execution_state: next_state,
                assignee_id: next_assignee,
                status: :in_review
              })

            case result do
              {:ok, _} ->
                if ExecutionState.require_human?(next_state, policy) do
                  notify_human_approval_needed(issue, next_state)
                else
                  wake_next_participant(next_assignee, issue.id)
                end

              {:error, _} ->
                :ok
            end

            broadcast_stage_completed(result, policy, completed_index, :advanced)
            result
        end

      :request_changes ->
        changes_state = ExecutionState.request_changes(issue.execution_state, decided_by)

        executor_id =
          ExecutionState.original_executor(issue.execution_state) ||
            changes_state.current_participant

        result =
          update_issue(issue, %{
            execution_state: changes_state,
            assignee_id: executor_id,
            status: :in_progress
          })

        case result do
          {:ok, _} ->
            wake_executor(executor_id, issue.id)

          {:error, _} ->
            :ok
        end

        result
    end
  end

  defp wake_next_participant(assignee_id, issue_id) do
    if assignee_id do
      _ =
        Wakes.do_wake_agent(
          assignee_id,
          issue_id,
          "execution_policy_stage_transition",
          "system",
          nil,
          %{stage_type: "reviewer"}
        )
    end
  end

  defp wake_executor(executor_id, issue_id) do
    if executor_id do
      _ =
        Wakes.do_wake_agent(
          executor_id,
          issue_id,
          "execution_policy_stage_transition",
          "system",
          nil,
          %{stage_type: "executor", decision: "changes_requested"}
        )
    end
  end

  # Broadcast on both the company topic (legacy) and the system topic the
  # ExecutionPolicies.Advancer subscribes to. `transition` is `:advanced`
  # when another stage follows, `:final` when the policy completed.
  defp broadcast_stage_completed({:ok, %Issue{} = updated}, policy, completed_index, transition) do
    payload = %{
      issue: updated,
      policy: policy,
      completed_stage_index: completed_index,
      transition: transition
    }

    Cympho.PubSubGuard.company_broadcast(
      updated.company_id,
      "execution_policies",
      {:stage_completed, payload}
    )

    Cympho.PubSubGuard.broadcast(
      "system:execution_policies",
      {:stage_completed, payload}
    )

    :ok
  end

  defp broadcast_stage_completed(_other, _policy, _idx, _transition), do: :ok

  def add_label_to_issue(%Issue{} = issue, %Label{} = label) do
    with {:ok, issue, label} <- fetch_issue_label_relation(issue.id, label.id) do
      issue = Repo.preload(issue, :labels)

      if Enum.any?(issue.labels, &(&1.id == label.id)) do
        {:ok, issue}
      else
        issue
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.put_assoc(:labels, issue.labels ++ [label])
        |> Repo.update()
        |> case do
          {:ok, updated} ->
            {:ok, Repo.preload(updated, [:comments, :blocked_by, :blocks, :labels])}

          {:error, changeset} ->
            {:error, changeset}
        end
      end
    end
  end

  def remove_label_from_issue(%Issue{} = issue, %Label{} = label) do
    with {:ok, issue, label} <- fetch_issue_label_relation(issue.id, label.id) do
      issue = Repo.preload(issue, :labels)
      new_labels = Enum.reject(issue.labels, &(&1.id == label.id))

      issue
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_assoc(:labels, new_labels)
      |> Repo.update()
      |> case do
        {:ok, updated} ->
          {:ok, Repo.preload(updated, [:comments, :blocked_by, :blocks, :labels])}

        {:error, changeset} ->
          {:error, changeset}
      end
    end
  end

  def set_issue_labels(%Issue{} = issue, label_ids) when is_list(label_ids) do
    with {:ok, issue} <- fetch_issue_for_label_relation(issue.id),
         {:ok, label_ids} <- cast_label_ids(label_ids),
         labels <-
           Repo.all(
             from l in Label,
               where: l.company_id == ^issue.company_id and l.id in ^label_ids
           ),
         true <- length(labels) == length(label_ids) do
      issue = Repo.preload(issue, :labels)

      issue
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_assoc(:labels, labels)
      |> Repo.update()
      |> case do
        {:ok, updated} ->
          {:ok, Repo.preload(updated, [:comments, :blocked_by, :blocks, :labels])}

        {:error, changeset} ->
          {:error, changeset}
      end
    else
      false -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp fetch_issue_label_relation(issue_id, label_id) do
    with {:ok, issue} <- fetch_issue_for_label_relation(issue_id),
         {:ok, label_id} <- Ecto.UUID.cast(label_id),
         %Label{} = label <- Repo.get(Label, label_id),
         true <- label.company_id == issue.company_id do
      {:ok, issue, label}
    else
      _ -> {:error, :not_found}
    end
  end

  defp fetch_issue_for_label_relation(issue_id) do
    with {:ok, issue_id} <- Ecto.UUID.cast(issue_id),
         %Issue{company_id: company_id} = issue <- Repo.get(Issue, issue_id),
         false <- is_nil(company_id) do
      {:ok, issue}
    else
      _ -> {:error, :not_found}
    end
  end

  defp cast_label_ids(label_ids) do
    label_ids
    |> Enum.reduce_while({:ok, []}, fn label_id, {:ok, ids} ->
      case Ecto.UUID.cast(label_id) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        :error -> {:halt, {:error, :not_found}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
      {:error, _} = error -> error
    end
  end

  defp determine_update_event_type(old_issue, new_issue, attrs) do
    cond do
      Map.has_key?(attrs, :status) and old_issue.status != new_issue.status ->
        :issue_status_changed

      Map.has_key?(attrs, :assignee_id) and old_issue.assignee_id != new_issue.assignee_id ->
        :issue_assigned

      true ->
        :issue_updated
    end
  end

  defp build_update_metadata(old_issue, new_issue, attrs) do
    base = %{}

    base =
      if Map.has_key?(attrs, :status) do
        Map.put(base, :from, old_issue.status)
        |> Map.put(:to, new_issue.status)
      else
        base
      end

    base =
      if Map.has_key?(attrs, :assignee_id) do
        Map.put(base, :from_assignee_id, old_issue.assignee_id)
        |> Map.put(:to_assignee_id, new_issue.assignee_id)
      else
        base
      end

    base
  end

  def subscribe(company_id) when is_binary(company_id) and company_id != "" do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:issues")
  end

  # Fail-closed: never subscribe to company::issues from a nil/blank company_id.
  def subscribe(_company_id), do: :ok

  @doc """
  Names the signed-in user a LiveView process acts for (`CymphoWeb.UserAuth`), so
  the `{:issue_updated, issue}` broadcasts it sends carry `issue.actor_user_id`.
  """
  def put_actor_user_id(user_id), do: Process.put(:cympho_actor_user_id, user_id)

  @doc "The issue as broadcast: `actor_user_id` is this process's user, or nil."
  def with_actor(%Issue{} = issue),
    do: %{issue | actor_user_id: Process.get(:cympho_actor_user_id)}

  def change_issue(%Issue{} = issue, attrs \\ %{}) do
    Issue.changeset(issue, attrs)
  end

  defp maybe_backfill_lineage(%Issue{goal_id: nil} = issue), do: issue

  defp maybe_backfill_lineage(%Issue{} = issue) do
    lineage = Goals.compute_lineage(issue)

    if lineage do
      issue
      |> Ecto.Changeset.change(%{lineage: lineage})
      |> Repo.update()
      |> case do
        {:ok, updated} -> updated
        {:error, _} -> issue
      end
    else
      issue
    end
  end

  defp goal_id_changed?(attrs, issue) do
    new_goal_id = get_param(attrs, :goal_id)
    new_goal_id != nil and new_goal_id != issue.goal_id
  end

  defp notify_human_approval_needed(issue, next_state) do
    company_users =
      from(u in Cympho.Users.User,
        join: m in Cympho.Companies.CompanyMembership,
        on: m.user_id == u.id,
        where: m.company_id == ^issue.company_id
      )
      |> Repo.all()

    Enum.each(company_users, fn user ->
      Cympho.Notifications.notify_async(
        "Human approval required",
        "Issue \"#{issue.title}\" requires human approval at stage #{next_state.current_stage_index + 1}.",
        user.id,
        %{
          issue_id: issue.id,
          stage_index: next_state.current_stage_index,
          type: "human_approval_required"
        }
      )
    end)
  end

  defp maybe_trigger_verification(%Issue{company_id: nil}), do: :ok

  defp maybe_trigger_verification(%Issue{} = issue) do
    case Repo.get(Company, issue.company_id) do
      %Company{governance_config: %{"require_verification" => true}} ->
        create_verification_issue(issue)

      _ ->
        :ok
    end
  end

  defp create_verification_issue(%Issue{} = issue) do
    verifier_role = "engineer"

    attrs = %{
      title: "Verify: #{issue.title}",
      description: "Automated verification issue. Verify the work done on parent issue.",
      priority: :medium,
      status: :todo,
      company_id: issue.company_id,
      project_id: issue.project_id,
      goal_id: issue.goal_id,
      parent_id: issue.id,
      assigned_role: verifier_role,
      created_by_agent_id: issue.assignee_id,
      origin_type: "verification",
      origin_id: issue.id,
      request_depth: (issue.request_depth || 0) + 1,
      actor_type: "system",
      actor_id: "00000000-0000-0000-0000-000000000000"
    }

    case create_issue(attrs) do
      {:ok, _verification_issue} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to create verification issue for #{issue.id}: #{inspect(reason)}")
        :ok
    end
  end
end
