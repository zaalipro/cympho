defmodule Cympho.Chat.Records do
  @moduledoc """
  What an agent's Room and its chat turn read about the agent's work: the
  "today" counts, the Desk tickets and the prompt digest.

  "Today" is the last 24 hours (rolling, UTC), the same window as Home. Every
  query filters by `company_id`, so a task from another company never shows,
  even when its assignee matches.
  """

  import Ecto.Query, warn: false

  alias Cympho.Agents.Agent
  alias Cympho.Finances.TokenUsage
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.OwnerAttention
  alias Cympho.Repo
  alias Cympho.WorkProducts.IssueWorkProduct

  @closed [:done, :cancelled]
  @stage_rank %{in_progress: 0, in_review: 1, blocked: 2, todo: 3, backlog: 4}
  @priority_rank %{critical: 0, high: 1, medium: 2, low: 3}
  @desk_load 50
  @desk_take 6
  @digest_tasks 20
  @digest_done 10
  @waiting_label "Blocking tasks still open"

  @doc "The agent's counts for the last 24 hours plus its open load."
  def today(company_id, agent_id) do
    since = since()

    assigned =
      from i in Issue,
        where: i.company_id == ^company_id and i.assignee_id == ^agent_id,
        select: %{
          in_progress: filter(count(i.id), i.status in [:in_progress, :in_review, :blocked]),
          to_do: filter(count(i.id), i.status in [:backlog, :todo]),
          open: filter(count(i.id), i.status not in ^@closed)
        }

    runs =
      from r in Run,
        where:
          r.company_id == ^company_id and r.agent_id == ^agent_id and
            coalesce(r.started_at, r.inserted_at) >= ^since,
        select: count(r.id)

    done = company_id |> done_query(agent_id, since) |> select([i], count(i.id))

    assigned
    |> Repo.one()
    |> Map.merge(%{done: Repo.one(done), runs: Repo.one(runs)})
  end

  @doc """
  The Desk: today's counts, up to six open tickets in Desk order, and how
  many open tasks are left out.
  """
  def desk(company_id, %Agent{} = agent, user) do
    today = today(company_id, agent.id)
    for_you = for_you_counts(company_id, agent.id, user)

    issues =
      from(i in Issue,
        where:
          i.company_id == ^company_id and i.assignee_id == ^agent.id and
            i.status not in ^@closed,
        order_by: [desc: i.updated_at],
        limit: ^@desk_load,
        preload: [:blocked_by]
      )
      |> Repo.all()
      |> Enum.sort_by(&desk_key(&1, for_you))
      |> Enum.take(@desk_take)

    ids = Enum.map(issues, & &1.id)
    runs = run_stats(company_id, ids, agent.id)
    costs = costs(company_id, ids)

    tickets =
      Enum.map(issues, fn issue ->
        stats = Map.get(runs, issue.id, %{runs: 0, running: 0, queued: 0})

        ticket = %{
          id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          status: issue.status,
          priority: issue.priority,
          for_you: Map.get(for_you, issue.id, 0),
          runs: stats.runs,
          running?: stats.running > 0,
          queued?: stats.running == 0 and stats.queued > 0,
          active?: stats.running + stats.queued > 0,
          cost: Map.get(costs, issue.id, Decimal.new(0)),
          to_close: to_close(issue)
        }

        Map.put(ticket, :next, next_word(ticket, agent))
      end)

    %{today: today, tickets: tickets, more: max(today.open - @desk_take, 0)}
  end

  @doc """
  The records a chat turn's prompt is built from: this agent's open tasks
  (newest first) and the tasks it finished in the last 24 hours.
  """
  def digest(company_id, %Agent{} = agent) do
    since = since()

    issues =
      from(i in Issue,
        where:
          i.company_id == ^company_id and i.assignee_id == ^agent.id and
            i.status not in ^@closed,
        order_by: [desc: i.updated_at],
        limit: ^@digest_tasks,
        preload: [:blocked_by]
      )
      |> Repo.all()

    ids = Enum.map(issues, & &1.id)
    runs = run_stats(company_id, ids, agent.id)
    costs = costs(company_id, ids)
    questions = pending_questions(ids)
    results = results(ids)

    tasks =
      Enum.map(issues, fn issue ->
        stats = Map.get(runs, issue.id, %{runs: 0, minutes: 0})

        %{
          identifier: issue.identifier,
          title: issue.title,
          status: issue.status,
          stage: stage_word(issue.status),
          priority: issue.priority,
          runs: stats.runs,
          run_minutes: stats.minutes,
          cost: Map.get(costs, issue.id, Decimal.new(0)),
          questions: Map.get(questions, issue.id, 0),
          results: Map.get(results, issue.id, 0),
          to_close: to_close_labels(issue)
        }
      end)

    done_recent =
      company_id
      |> done_query(agent.id, since)
      |> order_by([i], desc: i.completed_at)
      |> limit(^@digest_done)
      |> select([i], %{identifier: i.identifier, title: i.title, completed_at: i.completed_at})
      |> Repo.all()

    %{
      today: today(company_id, agent.id),
      tasks: tasks,
      done_recent: done_recent,
      read_refs: Enum.map(tasks ++ done_recent, & &1.identifier)
    }
  end

  @doc """
  The Desk ticket's next word (R-B20 as amended by R-B87). Todo and backlog
  tickets get `:priority`: `Rooms.task_ref/1` draws the bars and the word
  from the ticket's `priority`.
  """
  def next_word(ticket, %Agent{name: name}) do
    cond do
      ticket.for_you > 0 -> "#{ticket.for_you} for you"
      ticket.running? -> "#{name} is working"
      ticket.queued? -> "#{name} starts soon"
      ticket.status == :in_progress and ticket.runs == 0 -> "#{name} hasn't started"
      is_integer(ticket.to_close) and ticket.to_close > 0 -> "#{ticket.to_close} to close"
      ticket.to_close == :waiting -> "Waiting on other tasks"
      ticket.status == :in_review and ticket.to_close == 0 -> "Ready to close"
      ticket.status == :blocked -> "Blocked"
      ticket.status in [:todo, :backlog] -> :priority
      true -> nil
    end
  end

  defp since, do: DateTime.add(DateTime.utc_now(), -86_400, :second)

  # Done in the window by assignee, or unassigned with a run of this agent:
  # agent closes clear the assignee. A run alone (mention, escalation) does
  # not make another agent's ticket this agent's work.
  defp done_query(company_id, agent_id, since) do
    from i in Issue,
      as: :i,
      where:
        i.company_id == ^company_id and i.status == :done and i.completed_at >= ^since and
          (i.assignee_id == ^agent_id or
             (is_nil(i.assignee_id) and
                exists(
                  from r in Run,
                    where:
                      r.company_id == ^company_id and r.issue_id == parent_as(:i).id and
                        r.agent_id == ^agent_id,
                    select: 1
                )))
  end

  defp for_you_counts(company_id, agent_id, user) do
    company_id
    |> OwnerAttention.list_items(user)
    |> Enum.filter(&(OwnerAttention.for_you_agent_id(&1) == agent_id))
    |> Enum.frequencies_by(& &1.issue_id)
  end

  defp desk_key(issue, for_you) do
    {if(Map.get(for_you, issue.id, 0) > 0, do: 0, else: 1), Map.get(@stage_rank, issue.status, 5),
     Map.get(@priority_rank, issue.priority, 4), -DateTime.to_unix(issue.updated_at)}
  end

  # `runs` and the minutes count every agent's runs on the ticket; `running`
  # and `queued` only this agent's, since the ticket word names it.
  defp run_stats(_company_id, [], _agent_id), do: %{}

  defp run_stats(company_id, ids, agent_id) do
    now = DateTime.utc_now()

    from(r in Run,
      where: r.company_id == ^company_id and r.issue_id in ^ids,
      group_by: r.issue_id,
      select:
        {r.issue_id,
         %{
           runs: count(r.id),
           running: filter(count(r.id), r.status == "running" and r.agent_id == ^agent_id),
           queued:
             filter(count(r.id), r.status in ["pending", "queued"] and r.agent_id == ^agent_id),
           seconds:
             fragment(
               "COALESCE(SUM(EXTRACT(EPOCH FROM (COALESCE(?, ?) - ?))) FILTER (WHERE ? IS NOT NULL), 0)::float",
               r.completed_at,
               type(^now, :utc_datetime),
               r.started_at,
               r.started_at
             )
         }}
    )
    |> Repo.all()
    |> Map.new(fn {id, stats} ->
      minutes = max(round(stats.seconds / 60), 0)
      {id, stats |> Map.delete(:seconds) |> Map.put(:minutes, minutes)}
    end)
  end

  defp costs(_company_id, []), do: %{}

  defp costs(company_id, ids) do
    from(tu in TokenUsage,
      where: tu.company_id == ^company_id and tu.issue_id in ^ids,
      group_by: tu.issue_id,
      select: {tu.issue_id, sum(tu.cost_usd)}
    )
    |> Repo.all()
    |> Map.new(fn {id, sum} -> {id, sum || Decimal.new(0)} end)
  end

  # Interactions and work products carry no company_id; `ids` are already
  # this company's issues.
  defp pending_questions([]), do: %{}

  defp pending_questions(ids) do
    from(t in IssueThreadInteraction,
      where: t.issue_id in ^ids and t.status == :pending,
      group_by: t.issue_id,
      select: {t.issue_id, count(t.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp results([]), do: %{}

  defp results(ids) do
    from(w in IssueWorkProduct,
      where: w.issue_id in ^ids,
      group_by: w.issue_id,
      select: {w.issue_id, count(w.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp to_close(%Issue{status: status} = issue) when status in [:in_progress, :in_review] do
    case Issues.validate_review_transition(issue, :done) do
      :ok -> 0
      {:error, {:review_gates_blocked, %{blockers: blockers}}} -> length(blockers)
      {:error, :blocked_by_active_issues} -> :waiting
      _ -> nil
    end
  end

  defp to_close(_issue), do: nil

  defp to_close_labels(%Issue{status: status} = issue)
       when status in [:in_progress, :in_review] do
    case Issues.validate_review_transition(issue, :done) do
      {:error, {:review_gates_blocked, %{blockers: blockers}}} -> Enum.map(blockers, & &1.label)
      {:error, :blocked_by_active_issues} -> [@waiting_label]
      _ -> []
    end
  end

  defp to_close_labels(_issue), do: []

  defp stage_word(:in_progress), do: "In progress"
  defp stage_word(:in_review), do: "In review"
  defp stage_word(:todo), do: "To do"
  defp stage_word(status), do: status |> to_string() |> String.capitalize()
end
