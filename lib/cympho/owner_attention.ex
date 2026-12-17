defmodule Cympho.OwnerAttention do
  @moduledoc """
  Builds the company-scoped queue of unresolved decisions that need a person.

  The queue is a read model over existing issue, review, approval, and runtime
  records. It intentionally does not persist another notification row: once the
  authoritative record is resolved, the item disappears from this queue.
  """

  import Ecto.Query, warn: false

  alias Cympho.Activities.Activity
  alias Cympho.Agents.Agent
  alias Cympho.Approvals
  alias Cympho.BoardApprovals
  alias Cympho.Budgets
  alias Cympho.Finances.BudgetIncident
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.Repo
  alias Cympho.Wakes

  @failed_run_statuses ~w(failed timed_out)
  @budget_incident_event_types ~w(warning threshold_exceeded budget_exceeded)
  @terminal_issue_statuses [:done, :cancelled]
  @interaction_kinds [:suggest_tasks, :ask_user_questions, :request_confirmation]
  @default_limit 200
  @pubsub Cympho.PubSub

  @severity_rank %{critical: 0, high: 1, medium: 2, low: 3}
  @owner_rank %{stopped: 0, problem: 1, question: 2, review: 3, approval: 4}
  @problem_kinds [:agent_paused, :failed_run, :stuck_issue, :budget_incident, :human_action]
  @kind_precedence %{
    agent_paused: 0,
    failed_run: 1,
    interaction: 2,
    review_queue: 3,
    stuck_issue: 4,
    human_action: 5
  }

  @doc "Subscribes the current process to company-scoped attention changes."
  def subscribe(company_id) when is_binary(company_id) do
    Phoenix.PubSub.subscribe(@pubsub, attention_topic(company_id))
  end

  def subscribe(_company_id), do: :ok

  @doc "Notifies subscribed UI surfaces that the company attention count changed."
  def notify_changed(company_id) when is_binary(company_id) do
    Cympho.PubSubGuard.company_broadcast(
      company_id,
      "owner_attention",
      {:owner_attention_changed, company_id}
    )
  end

  def notify_changed(_company_id), do: :ok

  @doc """
  Notifies when an issue enters or leaves the human-action attention set.

  Matches `Issues.human_action_query/3` membership: non-terminal issues that are
  either assigned to a human (`assignee_user_id`) or `:blocked` (visible to every
  owner). A blocked issue's assignee agent changing notifies too, since its
  "for you" chip moves (`for_you_agent_id/1`). Unrelated field updates and
  status moves that keep the same audience (e.g. `:todo` → `:in_progress` with
  the same assignee) do not notify.
  """
  def maybe_notify_human_action_membership(previous, current)

  def maybe_notify_human_action_membership(nil, %Issue{} = current) do
    if human_action_audience(current) != :none do
      notify_changed(current.company_id)
    else
      :ok
    end
  end

  def maybe_notify_human_action_membership(%Issue{} = previous, %Issue{} = current) do
    if human_action_audience(previous) != human_action_audience(current) do
      notify_changed(current.company_id || previous.company_id)
    else
      :ok
    end
  end

  def maybe_notify_human_action_membership(_previous, _current), do: :ok

  @doc """
  Returns unresolved owner-attention items, highest severity and newest first by default.
  Pass `order: :owner` to take the top items in Next-step / Needs-you order
  before `limit`; non-goal-met ended runs rank ahead of ordinary problems.
  """
  def list_items(company_id, user, opts \\ [])

  def list_items(company_id, user, opts) when is_binary(company_id) do
    agent_id = Keyword.get(opts, :agent_id)
    limit = opts |> Keyword.get(:limit, @default_limit) |> normalize_limit()
    order = Keyword.get(opts, :order, :severity)

    company_id
    |> membership_items(user, agent_id)
    |> apply_order(order)
    |> Enum.take(limit)
    |> hydrate(company_id, user)
  end

  def list_items(_company_id, _user, _opts), do: []

  defp apply_order(items, :owner), do: owner_order(items)
  defp apply_order(items, _severity), do: items

  @doc """
  Returns items shown in the Inbox `Needs you` / action lane.

  Same membership as `list_items/3` (including `:review_queue`) so Simple default
  and the nav badge share one source of truth. Advanced "Awaiting review" still
  slices via `list_review_items/3`.
  """
  def list_action_items(company_id, user, opts \\ []) do
    list_items(company_id, user, opts)
  end

  @doc "Returns items shown in the Inbox review lane."
  def list_review_items(company_id, user, opts \\ []) do
    company_id
    |> list_items(user, opts)
    |> Enum.filter(&(&1.kind == :review_queue))
  end

  @doc """
  Counts unresolved owner decisions from the same membership set as `list_items/3`.

  Derived after category merge and issue-level dedup (reviews included), so nav
  badges, Simple Needs you, and Inbox cannot drift from hand-rolled category sums.
  Counts every row, not only the ones a list shows. Prefer this for badge counts.
  """
  def unresolved_count(company_id, user) when is_binary(company_id) do
    company_id
    |> membership_items(user, nil)
    |> length()
  end

  def unresolved_count(_company_id, _user), do: 0

  @doc """
  Counts from the same unlimited membership as `unresolved_count/2`: the total,
  the total per owner kind (`owner_kind/1`) and the "for you" count per agent id.
  """
  def counts(company_id, user) when is_binary(company_id) do
    items = membership_items(company_id, user, nil)

    %{
      total: length(items),
      by_kind: Map.merge(empty_kind_counts(), Enum.frequencies_by(items, &owner_kind/1)),
      by_agent:
        items
        |> Enum.map(&for_you_agent_id/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.frequencies()
    }
  end

  def counts(_company_id, _user), do: %{total: 0, by_kind: empty_kind_counts(), by_agent: %{}}

  @doc """
  Number of company owner-queue items held back by the currently open hands-off
  run (`0` when no run is open). Deduplicates before and after `run_scoped/2`
  so multi-source issues count once and kept interactions count as zero.
  """
  def held_by_run_count(company_id, user) when is_binary(company_id) do
    case GoalRuns.active_run(company_id) do
      nil ->
        0

      run ->
        items = non_run_source_items(company_id, user, nil)
        before_count = items |> sort_and_deduplicate() |> length()
        after_count = items |> run_scoped(run) |> sort_and_deduplicate() |> length()
        max(before_count - after_count, 0)
    end
  end

  def held_by_run_count(_company_id, _user), do: 0

  @doc """
  What `user` decided in the company in the last `:days` (default 7), newest
  first: questions answered and confirmations accepted or declined
  (`IssueThreadInteraction.resolved_at`), reviews accepted or sent back
  (`approval_approved` / `approval_requested_changes` activities), and tasks
  cancelled (`status_changed` to cancelled). Each row is
  `%{action: :answered | :accepted | :declined | :sent_back | :cancelled, issue: %Issue{}, at: DateTime}`;
  company scope comes from the task.
  """
  def recent_decisions(company_id, user, opts \\ [])

  def recent_decisions(company_id, user, opts) when is_binary(company_id) do
    case user_id(user) do
      nil ->
        []

      user_id ->
        since = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :days, 7) * 86_400, :second)

        (decided_interactions(company_id, user_id, since) ++
           decided_activities(company_id, user_id, since))
        |> Enum.sort_by(&timestamp(&1.at), :desc)
    end
  end

  def recent_decisions(_company_id, _user, _opts), do: []

  defp decided_interactions(company_id, user_id, since) do
    from(i in IssueThreadInteraction,
      join: issue in Issue,
      on: issue.id == i.issue_id,
      where:
        issue.company_id == ^company_id and i.resolved_by_user_id == ^user_id and
          i.status in [:responded, :accepted, :rejected] and i.resolved_at >= ^since,
      select: {i.status, i.resolved_at, issue}
    )
    |> Repo.all()
    |> Enum.map(fn {status, at, issue} ->
      %{action: decision_action(status), issue: issue, at: at}
    end)
  end

  defp decided_activities(company_id, user_id, since) do
    from(a in Activity,
      join: issue in Issue,
      on: issue.id == a.issue_id,
      where:
        issue.company_id == ^company_id and a.actor_type == "user" and a.actor_id == ^user_id and
          a.inserted_at >= ^since and
          (a.action in ["approval_approved", "approval_requested_changes"] or
             (a.action == "status_changed" and fragment("?->>'to'", a.metadata) == "cancelled")),
      select: {a.action, a.inserted_at, issue}
    )
    |> Repo.all()
    |> Enum.map(fn {action, at, issue} ->
      %{action: decision_action(action), issue: issue, at: at}
    end)
  end

  defp decision_action(:responded), do: :answered
  defp decision_action(:accepted), do: :accepted
  defp decision_action(:rejected), do: :declined
  defp decision_action("approval_approved"), do: :accepted
  defp decision_action("approval_requested_changes"), do: :sent_back
  defp decision_action("status_changed"), do: :cancelled

  @doc """
  The owner's word for an item: `:stopped`, `:problem`, `:question`, `:review`
  or `:approval`. An ended hands-off run is a review when its goal was met and
  a problem otherwise; it is never `:stopped`, which Tasks and Team read as a
  stopped company.
  """
  def owner_kind(%{kind: :goal_run_ended, stop_reason: :goal_met}), do: :review
  def owner_kind(%{kind: :goal_run_ended}), do: :problem
  def owner_kind(%{kind: :budget_incident, event_type: "budget_exceeded"}), do: :stopped
  def owner_kind(%{kind: kind}) when kind in @problem_kinds, do: :problem
  def owner_kind(%{kind: :interaction}), do: :question
  def owner_kind(%{kind: :review_queue}), do: :review
  def owner_kind(%{kind: kind}) when kind in [:approval, :board_approval], do: :approval

  @doc """
  Display order for the Next step and Needs you: stopped, then an ended
  hands-off run that did not meet its goal, problems newest first, then
  questions, reviews (a met goal among them) and approvals oldest first.
  `list_items/3` defaults to severity order; `order: :owner` applies this order
  before its limit. Goal-met runs remain reviews.
  """
  def owner_order(items) when is_list(items) do
    Enum.sort_by(items, fn item ->
      owner_kind = owner_kind(item)
      age = timestamp(Map.get(item, :inserted_at))

      {
        owner_rank(item, owner_kind),
        if(owner_kind == :problem, do: -age, else: age),
        to_string(Map.get(item, :id, ""))
      }
    end)
  end

  # Spec 8.5: an ended run that did not meet its goal ranks first with a
  # stopped company, right after it, before every other problem.
  defp owner_rank(%{kind: :goal_run_ended}, :problem), do: {0, 1}
  defp owner_rank(_item, owner_kind), do: {Map.fetch!(@owner_rank, owner_kind), 0}

  defp empty_kind_counts, do: Map.new(Map.keys(@owner_rank), &{&1, 0})

  @doc """
  The agent an owner item counts for, the rule behind the "N for you" chips
  (`counts/2`'s `by_agent`): a review waits on the work of the task's
  assignee (the wake itself belongs to whoever reviews, the CEO for an
  unassigned root task), and so does a blocked task assigned to an agent;
  every other item on its own agent.
  """
  def for_you_agent_id(%{kind: :review_queue, issue: %{assignee_id: id}}) when is_binary(id),
    do: id

  def for_you_agent_id(%{kind: :human_action, issue: %{status: :blocked, assignee_id: id}})
      when is_binary(id),
      do: id

  def for_you_agent_id(item), do: Map.get(item, :agent_id)

  # One row per task: items sharing a dedup key keep the most specific kind,
  # then the most severe and newest. Survivors keep severity-then-newest order.
  @doc false
  def sort_and_deduplicate(items) when is_list(items) do
    items
    |> Enum.sort_by(&{Map.get(@kind_precedence, Map.get(&1, :kind), 9), severity_order(&1)})
    |> Enum.uniq_by(&Map.get(&1, :dedup_key, Map.get(&1, :id)))
    |> Enum.sort_by(&severity_order/1)
  end

  defp severity_order(item) do
    {
      Map.get(@severity_rank, Map.get(item, :severity), 9),
      -timestamp(Map.get(item, :inserted_at)),
      to_string(Map.get(item, :id, ""))
    }
  end

  # Single membership path for list_items and the counts: every row, deduped
  # and ordered before any list takes its first rows, so a list's kinds always
  # agree with the counts (B15). Human-action and review rows are bare here;
  # `hydrate/3` loads the full records of the rows a list shows.
  defp membership_items(company_id, user, agent_id) do
    company_id
    |> source_items(user, agent_id)
    |> sort_and_deduplicate()
  end

  defp source_items(company_id, user, agent_id) do
    # An ended run belongs to no agent: a list for one agent leaves it out,
    # as it leaves out approvals that agent did not request.
    run_items = if is_binary(agent_id), do: [], else: goal_run_items(company_id)

    items = non_run_source_items(company_id, user, agent_id)

    run_items ++ run_scoped(items, GoalRuns.active_run(company_id))
  end

  defp non_run_source_items(company_id, user, agent_id) do
    human_action_items(company_id, user) ++
      review_items(company_id, agent_id) ++
      approval_items(company_id, agent_id) ++
      board_approval_items(company_id, agent_id) ++
      interaction_items(company_id, agent_id) ++
      failed_run_items(company_id, agent_id) ++
      stuck_issue_items(company_id) ++
      budget_incident_items(company_id) ++
      paused_agent_items(company_id, agent_id)
  end

  defp human_action_items(company_id, user) do
    company_id
    |> Issues.list_human_action_memberships(user_id(user))
    |> Enum.map(&human_action_item(&1, user))
  end

  defp human_action_item(issue, user) do
    attention_item(%{
      id: "human-action-#{issue.id}",
      dedup_key: "issue:#{issue.id}",
      kind: :human_action,
      issue: issue,
      issue_id: issue.id,
      target_user: user,
      title: issue.title,
      summary: issue.description,
      target_path: "/issues/#{issue.id}",
      target_label: "Open issue",
      severity: issue_severity(issue.priority),
      inserted_at: issue.updated_at || issue.inserted_at
    })
  end

  defp review_items(company_id, agent_id) do
    scope = if is_binary(agent_id), do: {:agent, agent_id}, else: {:company, company_id}

    scope
    |> Wakes.list_review_queue_memberships(company_id: company_id)
    |> Enum.map(&review_item/1)
  end

  defp review_item(%{wake: wake, issue: issue}) do
    attention_item(%{
      id: wake.id,
      dedup_key: "issue:#{issue.id}",
      kind: :review_queue,
      wake: wake,
      wake_id: wake.id,
      issue: issue,
      issue_id: issue.id,
      agent: wake.agent,
      agent_id: wake.agent_id,
      status: "review",
      title: issue.title,
      summary: "Delivery is waiting for an approve or request-changes decision.",
      target_path: "/issues/#{issue.id}",
      target_label: "Open issue",
      severity: :medium,
      inserted_at: wake.inserted_at
    })
  end

  # The full records (issue preloads, wake agent and task) of the bare
  # human-action and review rows a list shows, in the same order, and what an
  # ended run's Next step draws. Human-action and review rows resolved before
  # their hydration query are dropped; ended-run membership is as of the source
  # read, so an acknowledgement or replacement can leave the old row visible
  # until the next refresh.
  defp hydrate(items, company_id, user) do
    issues =
      case for(%{kind: :human_action, issue_id: id} <- items, do: id) do
        [] ->
          %{}

        ids ->
          company_id
          |> Issues.list_human_action_issues(user_id(user), ids: ids, limit: nil)
          |> Map.new(&{&1.id, &1})
      end

    reviews =
      case for(%{kind: :review_queue, wake_id: id} <- items, do: id) do
        [] ->
          %{}

        ids ->
          {:company, company_id}
          |> Wakes.list_review_queue(ids: ids, limit: nil)
          |> Map.new(&{&1.wake.id, &1})
      end

    Enum.flat_map(items, fn
      %{kind: :human_action, issue_id: id} ->
        for issue <- List.wrap(issues[id]), do: human_action_item(issue, user)

      %{kind: :review_queue, wake_id: id} ->
        for review <- List.wrap(reviews[id]), do: review_item(review)

      %{kind: :goal_run_ended} = item ->
        [hydrate_goal_run(item)]

      item ->
        [item]
    end)
  end

  defp approval_items(company_id, agent_id) do
    %{company_id: company_id, status: :pending}
    |> Approvals.list_approvals()
    |> Enum.filter(&matches_agent?(&1.requested_by_agent_id, agent_id))
    |> Enum.map(fn approval ->
      issue = List.first(approval.issues)

      attention_item(%{
        id: "approval-#{approval.id}",
        dedup_key: "approval:#{approval.id}",
        kind: :approval,
        source_id: approval.id,
        issue: issue,
        issue_id: issue && issue.id,
        agent: approval.requested_by,
        agent_id: approval.requested_by_agent_id,
        title: approval_title(approval),
        summary: approval_summary(approval),
        target_path: "/approvals/#{approval.id}",
        target_label: "Review decision",
        severity: :high,
        inserted_at: approval.inserted_at
      })
    end)
  end

  defp board_approval_items(company_id, agent_id) do
    %{company_id: company_id, status: "pending"}
    |> BoardApprovals.list_board_approvals()
    |> Enum.filter(&matches_agent?(&1.requested_by_agent_id, agent_id))
    |> Enum.map(fn approval ->
      attention_item(%{
        id: "board-approval-#{approval.id}",
        dedup_key: "board-approval:#{approval.id}",
        kind: :board_approval,
        source_id: approval.id,
        agent: approval.requested_by,
        agent_id: approval.requested_by_agent_id,
        target_label_text: "Company board",
        title: approval.title,
        summary: approval.description || "The company board must record a decision.",
        target_path: "/board-approvals/#{approval.id}",
        target_label: "Open board decision",
        diagnostic: "#{humanize(approval.category)} governance request",
        severity: :high,
        inserted_at: approval.inserted_at
      })
    end)
  end

  defp interaction_items(company_id, agent_id) do
    company_id
    |> unresolved_interaction_query()
    |> maybe_filter_interaction_agent(agent_id)
    |> preload([:issue, :created_by_agent])
    |> Repo.all()
    |> Enum.map(fn interaction ->
      card_body = interaction_card_body(interaction)

      attention_item(%{
        id: "interaction-#{interaction.id}",
        dedup_key: "issue:#{interaction.issue_id}",
        kind: :interaction,
        source_id: interaction.id,
        issue: interaction.issue,
        issue_id: interaction.issue_id,
        agent: interaction.created_by_agent,
        agent_id: interaction.created_by_agent_id,
        interaction_kind: interaction.kind,
        questions: interaction_questions(interaction),
        title: interaction_title(interaction),
        summary: interaction_summary(interaction),
        card_body: card_body,
        target_path: "/issues/#{interaction.issue_id}",
        target_label: interaction_target_label(interaction.kind),
        diagnostic: "#{humanize(interaction.kind)} · Pending owner response",
        severity: :high,
        inserted_at: interaction.inserted_at
      })
    end)
  end

  defp failed_run_items(company_id, agent_id) do
    company_id
    |> unresolved_failure_query()
    |> maybe_filter_run_agent(agent_id)
    |> preload([:agent, :issue])
    |> Repo.all()
    |> Enum.map(fn run ->
      attention_item(%{
        id: "failed-run-#{run.id}",
        dedup_key: "issue:#{run.issue_id}",
        kind: :failed_run,
        source_id: run.id,
        issue: run.issue,
        issue_id: run.issue_id,
        agent: run.agent,
        agent_id: run.agent_id,
        title: failed_run_title(run),
        summary: failed_run_summary(run),
        target_path: "/issues/#{run.issue_id}",
        target_label: "See what happened",
        diagnostic: failed_run_diagnostic(run),
        severity: :critical,
        inserted_at: run.completed_at || run.inserted_at
      })
    end)
  end

  defp budget_incident_items(company_id) do
    company_id
    |> unresolved_budget_incident_query()
    |> Repo.all()
    |> Enum.map(fn incident ->
      raise_path = budget_raise_limit_path(incident)
      resume_path = budget_resume_path(incident)
      dismissable? = budget_incident_dismissable?(incident)

      attention_item(%{
        id: "budget-incident-#{incident.id}",
        dedup_key: "budget-policy:#{incident.budget_policy_id}",
        kind: :budget_incident,
        source_id: incident.id,
        event_type: incident.event_type,
        target_label_text: "Company budget",
        title: budget_incident_title(incident),
        summary: budget_incident_summary(incident),
        target_path: raise_path || "/costs",
        target_label: if(raise_path, do: "Raise limit", else: "Open costs"),
        raise_limit_path: raise_path,
        resume_path: resume_path,
        dismissable: dismissable?,
        diagnostic: budget_incident_diagnostic(incident),
        severity: budget_incident_severity(incident.event_type),
        inserted_at: incident.inserted_at
      })
    end)
  end

  # Swarm / in_progress / in_review / blocked stalls past patrol thresholds.
  # Shares issue: dedup with human_action and interactions so one issue is one row.
  defp stuck_issue_items(company_id) do
    company_id
    |> Issues.list_stuck_issues()
    |> Enum.map(fn issue ->
      attention_item(%{
        id: "stuck-#{issue.id}",
        dedup_key: "issue:#{issue.id}",
        kind: :stuck_issue,
        issue: issue,
        issue_id: issue.id,
        agent: issue.assignee,
        agent_id: issue.assignee_id,
        title: stuck_issue_title(issue),
        summary: stuck_issue_summary(issue),
        target_path: "/issues/#{issue.id}",
        target_label: "Open stuck task",
        diagnostic: stuck_issue_diagnostic(issue),
        severity: stuck_issue_severity(issue),
        inserted_at: issue.updated_at || issue.checked_out_at || issue.inserted_at
      })
    end)
  end

  # Agents a breaker or a hard stop paused. A person's own pause is not waiting
  # on anyone, so agents with `paused_by_user_id` are left out.
  defp paused_agent_items(company_id, agent_id) do
    from(a in Agent,
      where: a.company_id == ^company_id and a.status == :paused and is_nil(a.paused_by_user_id),
      order_by: [desc: a.paused_at, desc: a.id]
    )
    |> maybe_filter_agent(agent_id)
    |> Repo.all()
    |> Enum.map(fn agent ->
      {issue, streak} = failed_streak(agent)

      attention_item(%{
        id: "agent-paused-#{agent.id}",
        dedup_key: if(issue, do: "issue:#{issue.id}", else: "agent-paused:#{agent.id}"),
        kind: :agent_paused,
        source_id: agent.id,
        agent: agent,
        agent_id: agent.id,
        issue: issue,
        issue_id: issue && issue.id,
        runs: streak |> Enum.take(3) |> Enum.reverse(),
        title: "Resume #{agent.name}",
        summary: paused_agent_summary(agent, streak),
        target_path: "/agents/#{agent.id}?tab=dashboard",
        target_label: "Open #{agent.name}",
        diagnostic: agent.pause_reason,
        severity: :critical,
        inserted_at: agent.paused_at || agent.updated_at
      })
    end)
  end

  # The task of the agent's latest failed run, and the agent's unbroken run of
  # failures on it, newest first.
  defp failed_streak(%Agent{id: agent_id, company_id: company_id}) do
    latest_failed =
      Repo.one(
        from(r in Run,
          join: issue in assoc(r, :issue),
          where:
            r.agent_id == ^agent_id and issue.company_id == ^company_id and
              r.status in ^@failed_run_statuses,
          order_by: [desc: fragment("COALESCE(?, ?)", r.completed_at, r.inserted_at), desc: r.id],
          limit: 1,
          preload: [issue: issue]
        )
      )

    case latest_failed do
      nil ->
        {nil, []}

      %Run{issue: issue} ->
        streak =
          from(r in Run,
            where: r.agent_id == ^agent_id and r.issue_id == ^issue.id,
            order_by: [
              desc: fragment("COALESCE(?, ?)", r.completed_at, r.inserted_at),
              desc: r.id
            ],
            limit: 20
          )
          |> Repo.all()
          |> Enum.take_while(&(&1.status in @failed_run_statuses))

        {issue, streak}
    end
  end

  defp paused_agent_summary(%Agent{name: name}, []), do: "#{name} was paused automatically."

  defp paused_agent_summary(%Agent{name: name}, [latest | _] = streak) do
    attempts = if length(streak) == 1, do: "attempt", else: "attempts"
    timed_out = if latest.status == "timed_out", do: " — timed out", else: ""
    "#{name} stopped after #{length(streak)} failed #{attempts}#{timed_out}."
  end

  # Spec 8.5: "Open the report" opens the goal's run page. It shows this
  # report only while this run is the goal's newest and unacknowledged.
  # The item has no task or agent: Tasks, Team and Agent skip it after the
  # list's cut, and the "for you" chips do not count it.
  defp goal_run_items(company_id) do
    company_id
    |> GoalRuns.ended_unacknowledged()
    |> Enum.filter(&match?(%{goal: %{company_id: ^company_id}}, &1))
    |> Enum.map(fn run ->
      attention_item(%{
        id: "goal-run-#{run.id}",
        dedup_key: "goal-run:#{run.id}",
        kind: :goal_run_ended,
        source_id: run.id,
        run: run,
        stop_reason: run.stop_reason,
        target_label_text: "Owner",
        title: GoalRun.reason_label(run.stop_reason),
        summary: run.goal.title,
        target_path: "/goals/#{run.goal_id}/run",
        target_label: "Open the report",
        severity: if(run.stop_reason == :goal_met, do: :medium, else: :critical),
        inserted_at: run.ended_at
      })
    end)
  end

  # Only for runs left after the list's order and limit: the goal's spend, its
  # open work (which completes "Goal met, 3 tasks left open") and the CEO's words.
  defp hydrate_goal_run(%{run: run} = item) do
    open_count = GoalRuns.task_counts(run.goal_id).open

    Map.merge(item, %{
      title: GoalRun.reason_label(run.stop_reason, open_count),
      spent: GoalRuns.usage(run).spent,
      open_count: open_count,
      quote: goal_run_quote(run)
    })
  end

  # Spec 8.4: the CEO's summary when the goal was met, else its latest update.
  # The shared card falls back to the stop reason for nil or whitespace-only text.
  defp goal_run_quote(%GoalRun{stop_reason: :goal_met, summary: summary}), do: summary

  defp goal_run_quote(run) do
    case GoalRuns.latest_ceo_update(run) do
      %{body: body} -> body
      nil -> nil
    end
  end

  # Spec 5.5: while a hands-off run is open (running or paused, and even if
  # checks are late) its own problems are its business: a blocked goal task, a
  # failed run, a stalled task or a waiting review on a goal task.
  # The queue hides a paused agent for which this open run currently has a retry estimate.
  # A paused run also holds auto-resume. When the run resumes, automatic recovery
  # resumes; the owner filter stays active.
  # Ask-first and Plan-first questions pass the run filter, subject to the existing
  # rule of one row per task. On a fresh read after the run ends, this filter no
  # longer hides unresolved items.
  defp run_scoped(items, nil), do: items

  defp run_scoped(items, run) do
    now = DateTime.utc_now()
    Enum.reject(items, &run_owned?(&1, run, now))
  end

  defp run_owned?(
         %{kind: :human_action, issue: %{status: :blocked, goal_id: goal_id}},
         %{goal_id: goal_id},
         _now
       ),
       do: true

  defp run_owned?(%{kind: kind, issue: %{goal_id: goal_id}}, %{goal_id: goal_id}, _now)
       when kind in [:failed_run, :stuck_issue, :review_queue],
       do: true

  defp run_owned?(%{kind: :agent_paused, agent: agent}, run, now),
    do: GoalRuns.next_resume_at(run, agent, now) != nil

  defp run_owned?(_item, _run, _now), do: false

  defp attention_item(attrs) do
    Map.merge(
      %{
        agent: nil,
        agent_id: nil,
        card_body: nil,
        diagnostic: nil,
        dismissable: false,
        interaction_kind: nil,
        issue: nil,
        issue_id: nil,
        questions: [],
        raise_limit_path: nil,
        resume_path: nil,
        review_nudge: nil,
        runs: [],
        source_id: nil,
        status: "action",
        summary: nil,
        target_label: nil,
        target_label_text: nil,
        target_path: nil,
        target_user: nil,
        wake_id: nil
      },
      attrs
    )
  end

  defp unresolved_failure_query(company_id) do
    latest_run_ids =
      from(r in Run,
        join: issue in Issue,
        on: issue.id == r.issue_id,
        where: issue.company_id == ^company_id,
        distinct: r.issue_id,
        order_by: [
          asc: r.issue_id,
          desc: fragment("COALESCE(?, ?)", r.completed_at, r.inserted_at),
          desc: r.id
        ],
        select: r.id
      )

    from(r in Run,
      join: issue in Issue,
      on: issue.id == r.issue_id,
      where:
        r.id in subquery(latest_run_ids) and r.status in ^@failed_run_statuses and
          issue.company_id == ^company_id and issue.status not in ^@terminal_issue_statuses,
      order_by: [desc: fragment("COALESCE(?, ?)", r.completed_at, r.inserted_at), desc: r.id]
    )
  end

  defp unresolved_interaction_query(company_id) do
    from(interaction in IssueThreadInteraction,
      join: issue in Issue,
      on: issue.id == interaction.issue_id,
      where:
        issue.company_id == ^company_id and interaction.status == :pending and
          interaction.kind in ^@interaction_kinds and
          issue.status not in ^@terminal_issue_statuses,
      order_by: [desc: interaction.inserted_at, desc: interaction.id]
    )
  end

  defp unresolved_budget_incident_query(company_id) do
    from(i in BudgetIncident,
      join: policy in assoc(i, :budget_policy),
      where:
        i.company_id == ^company_id and policy.company_id == ^company_id and
          is_nil(i.resolved_at) and i.event_type in ^@budget_incident_event_types,
      preload: [budget_policy: policy],
      order_by: [desc: i.inserted_at, desc: i.id]
    )
  end

  defp stuck_issue_title(%Issue{title: title, status: status}) when is_binary(title) do
    "#{stuck_issue_status_label(status)} · #{title}"
  end

  defp stuck_issue_title(%Issue{status: status}), do: stuck_issue_status_label(status)

  defp stuck_issue_status_label(:blocked), do: "Blocked too long"
  defp stuck_issue_status_label(:in_review), do: "Review stalled"
  defp stuck_issue_status_label(_status), do: "Work stalled"

  defp stuck_issue_summary(%Issue{status: :blocked}) do
    "This task has been blocked past the patrol threshold. Unblock it or reassign so the team can move."
  end

  defp stuck_issue_summary(%Issue{status: :in_review}) do
    "This task has been in review too long. Approve, request changes, or reassign the reviewer."
  end

  defp stuck_issue_summary(_issue) do
    "This task has been in progress past the patrol threshold with no completion. Check the agent or reassign."
  end

  defp stuck_issue_diagnostic(%Issue{} = issue) do
    [
      humanize(issue.status),
      stuck_age_label(issue),
      if(issue.assignee_id, do: "Agent assigned", else: "No agent assignee")
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp stuck_age_label(%Issue{status: :in_progress, checked_out_at: %DateTime{} = at}) do
    "Checked out #{stuck_age_minutes(at)}m ago"
  end

  defp stuck_age_label(%Issue{updated_at: %DateTime{} = at}) do
    "Updated #{stuck_age_minutes(at)}m ago"
  end

  defp stuck_age_label(_issue), do: nil

  defp stuck_age_minutes(%DateTime{} = at) do
    DateTime.diff(DateTime.utc_now(), at, :minute) |> max(0)
  end

  defp stuck_issue_severity(%Issue{status: :blocked}), do: :critical

  defp stuck_issue_severity(%Issue{priority: priority}) when priority in [:critical, "critical"],
    do: :critical

  defp stuck_issue_severity(_issue), do: :high

  defp maybe_filter_agent(query, agent_id) when is_binary(agent_id),
    do: where(query, [a], a.id == ^agent_id)

  defp maybe_filter_agent(query, _agent_id), do: query

  defp maybe_filter_run_agent(query, agent_id) when is_binary(agent_id),
    do: where(query, [r], r.agent_id == ^agent_id)

  defp maybe_filter_run_agent(query, _agent_id), do: query

  defp maybe_filter_interaction_agent(query, agent_id) when is_binary(agent_id),
    do: where(query, [interaction], interaction.created_by_agent_id == ^agent_id)

  defp maybe_filter_interaction_agent(query, _agent_id), do: query

  defp matches_agent?(_source_agent_id, nil), do: true
  defp matches_agent?(source_agent_id, agent_id), do: source_agent_id == agent_id

  defp approval_title(approval) do
    payload = approval.payload || %{}

    Map.get(payload, "title") || Map.get(payload, "summary") || humanize(approval.type)
  end

  defp approval_summary(approval) do
    payload = approval.payload || %{}

    Map.get(payload, "description") || Map.get(payload, "reason") ||
      "An agent is waiting for this decision before it can continue."
  end

  defp interaction_title(%IssueThreadInteraction{kind: kind, issue: %Issue{title: title}}) do
    "#{interaction_title_prefix(kind)} · #{title}"
  end

  defp interaction_title(%IssueThreadInteraction{kind: kind}),
    do: interaction_title_prefix(kind)

  defp interaction_title_prefix(:ask_user_questions), do: "Answer needed"
  defp interaction_title_prefix(:request_confirmation), do: "Confirmation needed"
  defp interaction_title_prefix(:suggest_tasks), do: "Task proposal needs review"

  defp interaction_summary(%IssueThreadInteraction{kind: kind, payload: payload}) do
    case payload_message(payload) do
      message when is_binary(message) and message != "" -> message
      _ -> interaction_summary_fallback(kind)
    end
  end

  defp interaction_summary_fallback(:ask_user_questions),
    do: "An agent needs your answer before this work can continue."

  defp interaction_summary_fallback(:request_confirmation),
    do: "An agent needs your confirmation before this work can continue."

  defp interaction_summary_fallback(:suggest_tasks),
    do: "An agent proposed follow-up work and needs your review."

  defp interaction_summary_fallback(_kind),
    do: "An agent is waiting for your decision before this work can continue."

  # Safe, structured fields for Inbox card bodies. Only well-known keys are
  # projected so raw agent payload maps (and secret-like labels) never dump.
  defp interaction_card_body(%IssueThreadInteraction{kind: kind, payload: payload}) do
    payload = payload || %{}

    %{
      kind: kind,
      message: payload_message(payload),
      lines: interaction_payload_lines(kind, payload)
    }
  end

  defp interaction_payload_lines(:ask_user_questions, payload) do
    payload
    |> Map.get("questions", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      q when is_map(q) ->
        # Prefer the canonical "question" key used by the issue thread UI.
        # Do not fall back to arbitrary "label" values — those are not
        # guaranteed safe for owner surfaces.
        case Map.get(q, "question") || Map.get(q, "text") do
          text when is_binary(text) and text != "" -> [truncate_card_text(text)]
          _ -> []
        end

      text when is_binary(text) and text != "" ->
        [truncate_card_text(text)]

      _ ->
        []
    end)
    |> Enum.take(5)
  end

  defp interaction_payload_lines(:suggest_tasks, payload) do
    payload
    |> Map.get("tasks", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      task when is_map(task) ->
        case Map.get(task, "title") do
          title when is_binary(title) and title != "" -> [truncate_card_text(title)]
          _ -> []
        end

      _ ->
        []
    end)
    |> Enum.take(5)
  end

  defp interaction_payload_lines(:request_confirmation, payload) do
    case Map.get(payload, "details") do
      details when is_binary(details) and details != "" -> [truncate_card_text(details)]
      _ -> []
    end
  end

  defp interaction_payload_lines(_kind, _payload), do: []

  # The questions of an ask, each with its numbered answer options: only the
  # canonical "question" key and 2–4 non-blank options of at most 120
  # characters (owner decision); any other option shape keeps the question only.
  defp interaction_questions(%IssueThreadInteraction{kind: :ask_user_questions, payload: payload}) do
    (payload || %{})
    |> Map.get("questions", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"question" => text} = question when is_binary(text) and text != "" ->
        [%{question: truncate_card_text(text), options: answer_options(question["options"])}]

      _ ->
        []
    end)
  end

  defp interaction_questions(_interaction), do: []

  defp answer_options(options) when is_list(options) and length(options) in 2..4 do
    if Enum.all?(
         options,
         &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= 120)
       ),
       do: Enum.map(options, &String.trim/1),
       else: []
  end

  defp answer_options(_options), do: []

  defp payload_message(payload) when is_map(payload) do
    case Map.get(payload, "message") do
      message when is_binary(message) ->
        message = String.trim(message)
        if message == "", do: nil, else: truncate_card_text(message)

      _ ->
        nil
    end
  end

  defp payload_message(_payload), do: nil

  defp truncate_card_text(text) when is_binary(text) do
    text
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 180)
  end

  defp interaction_target_label(:ask_user_questions), do: "Open issue"
  defp interaction_target_label(:request_confirmation), do: "Open issue"
  defp interaction_target_label(:suggest_tasks), do: "Open issue"

  defp failed_run_title(%Run{issue: %Issue{title: title}}), do: "Run failed · #{title}"
  defp failed_run_title(_run), do: "Agent run failed"

  defp failed_run_summary(_run) do
    "This work stopped before the agent could finish. Open the issue to review it and decide whether to retry."
  end

  defp failed_run_diagnostic(run) do
    [humanize(run.adapter), humanize(run.status), failed_run_category(run)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp failed_run_category(%Run{status: "timed_out"}), do: "Runtime timeout"

  defp failed_run_category(run) do
    detail = String.downcase(Enum.join([run.error_reason, run.log_excerpt], " "))

    cond do
      contains_any?(detail, [
        "api key",
        "credential",
        "authentication",
        "unauthorized",
        "401",
        "403"
      ]) ->
        "Provider authentication"

      contains_any?(detail, ["connect", "network", "socket", "dns", "gateway"]) ->
        "Provider connectivity"

      contains_any?(detail, ["timeout", "timed out", "deadline"]) ->
        "Runtime timeout"

      contains_any?(detail, ["action contract", "unresolved_current_issue"]) ->
        "Action contract"

      true ->
        "Runtime failure"
    end
  end

  defp contains_any?(text, needles), do: Enum.any?(needles, &String.contains?(text, &1))

  defp budget_incident_title(%BudgetIncident{event_type: "budget_exceeded"}),
    do: "Company budget needs immediate attention"

  defp budget_incident_title(_incident), do: "Company spending needs review"

  defp budget_incident_summary(%BudgetIncident{
         event_type: "budget_exceeded",
         enforcement_status: "incomplete"
       }) do
    "Spending hit a hard stop. Raise the limit, then resume paused agents — dismissing cannot unstick runtime."
  end

  defp budget_incident_summary(%BudgetIncident{event_type: "budget_exceeded"}) do
    "Spending has reached a configured limit. Raise the limit or review costs before more work continues."
  end

  defp budget_incident_summary(_incident) do
    "Spending is approaching a configured limit. Review costs before starting more work."
  end

  defp budget_incident_diagnostic(%BudgetIncident{budget_policy: policy} = incident) do
    [
      "Policy #{policy.id}",
      "Spend #{format_usd(incident.spend_usd)} of #{format_usd(incident.budget_limit_usd)}",
      threshold_diagnostic(incident, policy),
      scope_diagnostic(policy),
      "#{humanize(policy.period)} period",
      "#{humanize(policy.action_on_exceed)} on exceed",
      enforcement_diagnostic(incident)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp budget_incident_severity("budget_exceeded"), do: :critical
  defp budget_incident_severity(_event_type), do: :high

  # Incomplete hard-stop enforcement must not be dismiss-only: agents stay paused.
  defp budget_incident_dismissable?(%BudgetIncident{enforcement_status: "incomplete"}), do: false
  defp budget_incident_dismissable?(_incident), do: true

  defp budget_raise_limit_path(%BudgetIncident{budget_policy: policy}) when not is_nil(policy) do
    case matching_ui_budget(policy) do
      %{id: id} -> "/budgets/#{id}/edit"
      nil -> "/budgets"
    end
  end

  defp budget_raise_limit_path(_incident), do: "/budgets"

  defp budget_resume_path(%BudgetIncident{event_type: "budget_exceeded"}), do: "/agents"
  defp budget_resume_path(%BudgetIncident{enforcement_status: "incomplete"}), do: "/agents"
  defp budget_resume_path(_incident), do: nil

  # Prefer budget_id ownership so OA deep-links the owning UI budget, not a
  # same-scope neighbor (and never invents a link for unowned onboarding policies).
  defp matching_ui_budget(%{budget_id: budget_id, company_id: company_id} = policy)
       when is_binary(budget_id) and is_binary(company_id) do
    case Budgets.get_company_budget(company_id, budget_id) do
      {:ok, budget} -> budget
      {:error, _} -> matching_ui_budget_by_scope(policy)
    end
  end

  defp matching_ui_budget(%{company_id: company_id, scope: scope} = policy)
       when is_binary(company_id) and scope in ~w(company agent project) do
    matching_ui_budget_by_scope(policy)
  end

  defp matching_ui_budget(_policy), do: nil

  defp matching_ui_budget_by_scope(%{company_id: company_id, scope: scope} = policy)
       when is_binary(company_id) and scope in ~w(company agent project) do
    Budgets.list_budgets(%{company_id: company_id, scope_type: scope, active: true})
    |> Enum.find(fn budget -> budget_matches_policy?(budget, policy) end)
  end

  defp matching_ui_budget_by_scope(_policy), do: nil

  defp budget_matches_policy?(%{id: budget_id}, %{budget_id: budget_id})
       when is_binary(budget_id),
       do: true

  # Unowned (onboarding / legacy) policies may still match by scope for raise-path UX.
  defp budget_matches_policy?(%{scope_type: "company"}, %{scope: "company", budget_id: nil}),
    do: true

  defp budget_matches_policy?(%{scope_type: scope, scope_id: scope_id}, %{
         scope: scope,
         scope_id: scope_id,
         budget_id: nil
       })
       when is_binary(scope_id),
       do: true

  defp budget_matches_policy?(%{scope_type: "agent", agent_id: agent_id}, %{
         scope: "agent",
         scope_id: agent_id,
         budget_id: nil
       })
       when is_binary(agent_id),
       do: true

  defp budget_matches_policy?(%{scope_type: "project", project_id: project_id}, %{
         scope: "project",
         scope_id: project_id,
         budget_id: nil
       })
       when is_binary(project_id),
       do: true

  defp budget_matches_policy?(_budget, _policy), do: false

  defp enforcement_diagnostic(%BudgetIncident{enforcement_status: "incomplete"}),
    do: "Hard-stop enforcement incomplete"

  defp enforcement_diagnostic(%BudgetIncident{enforcement_status: "complete"}),
    do: "Hard-stop enforcement complete"

  defp enforcement_diagnostic(_incident), do: nil

  defp threshold_diagnostic(incident, policy) do
    observed = format_percent(incident.threshold_pct)
    configured = format_percent(policy.warning_threshold_pct)

    cond do
      observed && configured -> "Observed #{observed}; warning at #{configured}"
      observed -> "Observed #{observed}"
      configured -> "Warning at #{configured}"
      true -> nil
    end
  end

  defp scope_diagnostic(policy) do
    scope = "#{humanize(policy.scope)} scope"

    if is_binary(policy.scope_id), do: "#{scope} #{policy.scope_id}", else: scope
  end

  defp format_usd(%Decimal{} = value), do: "USD #{format_decimal(value)}"
  defp format_usd(_value), do: "USD —"

  defp format_percent(%Decimal{} = value), do: "#{format_decimal(value)}%"
  defp format_percent(_value), do: nil

  defp format_decimal(value) do
    value
    |> Decimal.round(4)
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
  end

  defp issue_severity(priority) when priority in [:critical, "critical"], do: :critical
  defp issue_severity(priority) when priority in [:high, "high"], do: :high
  defp issue_severity(priority) when priority in [:low, "low"], do: :low
  defp issue_severity(_priority), do: :medium

  defp humanize(nil), do: "Decision"

  defp humanize(value) do
    value
    |> to_string()
    |> String.replace(["_", "-"], " ")
    |> String.capitalize()
  end

  defp user_id(%{id: id}) when is_binary(id), do: id
  defp user_id(id) when is_binary(id), do: id
  defp user_id(_user), do: nil

  defp timestamp(%DateTime{} = value), do: DateTime.to_unix(value, :microsecond)

  defp timestamp(%NaiveDateTime{} = value),
    do: value |> DateTime.from_naive!("Etc/UTC") |> timestamp()

  defp timestamp(_value), do: 0

  defp normalize_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(500)
  defp normalize_limit(_limit), do: @default_limit

  # Audience fingerprint for human_action_query membership (company-wide).
  # :none — not in any owner's Needs-you set
  # {:all, agent_id} — :blocked non-terminal (every owner sees it), counted
  #   for its assignee agent's "for you" chip (for_you_agent_id/1)
  # {:user, id} — assigned to that human owner
  defp human_action_audience(%Issue{
         status: status,
         assignee_user_id: assignee,
         assignee_id: agent_id
       }) do
    cond do
      status in @terminal_issue_statuses -> :none
      status == :blocked -> {:all, agent_id}
      is_binary(assignee) -> {:user, assignee}
      true -> :none
    end
  end

  defp human_action_audience(_), do: :none

  defp attention_topic(company_id), do: "company:#{company_id}:owner_attention"
end
