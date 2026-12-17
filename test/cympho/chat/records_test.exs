defmodule Cympho.Chat.RecordsTest do
  use Cympho.DataCase, async: true

  import Ecto.Query

  alias Cympho.Agents
  alias Cympho.Chat.Records
  alias Cympho.Companies
  alias Cympho.Finances.TokenUsage
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Comments.Comment
  alias Cympho.Issues.Issue
  alias Cympho.IssueThreadInteractions
  alias Cympho.Projects
  alias Cympho.Repo
  alias Cympho.Users
  alias Cympho.WorkProducts

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Records #{unique}", slug: "records-#{unique}"})

    {:ok, other_company} =
      Companies.create_company(%{name: "Other #{unique}", slug: "records-other-#{unique}"})

    {:ok, user} =
      Users.create_user(%{
        email: "records-#{unique}@example.com",
        name: "Records Owner",
        password: "password1234"
      })

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "owner"})

    {:ok, agent} =
      Agents.create_agent(%{name: "Ada", role: :engineer, company_id: company.id})

    {:ok, peer} =
      Agents.create_agent(%{name: "Bo", role: :engineer, company_id: company.id})

    %{company: company, other_company: other_company, user: user, agent: agent, peer: peer}
  end

  describe "today/2" do
    test "today counts done by assignee or by run, rolling 24 h", ctx do
      %{company: c, agent: a, peer: peer} = ctx
      now = DateTime.utc_now()

      # by assignee, in the window
      issue!(c, "Mine", assignee_id: a.id, status: :done, completed_at: ago(now, 60))
      # agent close cleared the assignee; this agent's run counts it
      cleared = issue!(c, "Cleared", status: :done, completed_at: ago(now, 120))
      run!(c, a, cleared, "completed", ago(now, 200))
      # older than 24 h
      issue!(c, "Old", assignee_id: a.id, status: :done, completed_at: ago(now, 25 * 60))
      # another agent's task, no run of ours
      issue!(c, "Peer", assignee_id: peer.id, status: :done, completed_at: ago(now, 30))

      assert %{done: 2} = Records.today(c.id, a.id)
    end

    # In review and Blocked count as in progress, so in progress + to do = open.
    test "today counts in progress, to do, open and task runs", ctx do
      %{company: c, agent: a} = ctx
      now = DateTime.utc_now()

      wip = issue!(c, "Wip", assignee_id: a.id, status: :in_progress)
      issue!(c, "Todo", assignee_id: a.id, status: :todo)
      issue!(c, "Backlog", assignee_id: a.id, status: :backlog)
      issue!(c, "Review", assignee_id: a.id, status: :in_review)
      issue!(c, "Blocked", assignee_id: a.id, status: :blocked)
      issue!(c, "Cancelled", assignee_id: a.id, status: :cancelled)

      run!(c, a, wip, "completed", ago(now, 60))
      run!(c, a, wip, "running", ago(now, 5))
      run!(c, a, wip, "completed", ago(now, 25 * 60))

      assert Records.today(c.id, a.id) == %{
               done: 0,
               in_progress: 3,
               to_do: 2,
               runs: 2,
               open: 5
             }
    end
  end

  describe "desk/3" do
    test "desk orders tickets and computes next words", ctx do
      %{company: c, agent: a, user: u} = ctx
      now = DateTime.utc_now()

      running =
        issue!(c, "Running", assignee_id: a.id, status: :in_progress, updated_at: ago(now, 1))

      run!(c, a, running, "running", ago(now, 2))

      queued =
        issue!(c, "Queued only", assignee_id: a.id, status: :in_progress, updated_at: ago(now, 2))

      run!(c, a, queued, "queued", ago(now, 1))

      idle =
        issue!(c, "Not started", assignee_id: a.id, status: :in_progress, updated_at: ago(now, 3))

      review = issue!(c, "Review", assignee_id: a.id, status: :in_review)
      run!(c, a, review, "completed", ago(now, 10))
      blocked = issue!(c, "Blocked", assignee_id: a.id, status: :blocked)
      todo = issue!(c, "Todo high", assignee_id: a.id, status: :todo, priority: :high)
      issue!(c, "Backlog", assignee_id: a.id, status: :backlog, priority: :low)

      asked = issue!(c, "Asked", assignee_id: a.id, status: :blocked)

      {:ok, _} =
        IssueThreadInteractions.create_interaction(%{
          issue_id: asked.id,
          kind: :ask_user_questions,
          payload: %{"questions" => [%{"question" => "Which first?"}]},
          created_by_agent_id: a.id
        })

      desk = Records.desk(c.id, a, u)

      assert desk.more == 2
      assert desk.today.open == 8

      # A blocked task assigned to the agent is a for-you item too (human_action).
      {first_two, rest} = desk.tickets |> Enum.map(& &1.title) |> Enum.split(2)
      assert Enum.sort(first_two) == ["Asked", "Blocked"]
      assert rest == ["Running", "Queued only", "Not started", "Review"]

      by = Map.new(desk.tickets, &{&1.id, &1})

      assert by[asked.id].for_you == 1
      assert by[asked.id].next == "1 for you"
      assert by[running.id].running?
      assert by[running.id].active?
      assert by[running.id].next == "Ada is working"
      assert by[queued.id].queued?
      assert by[queued.id].active?
      refute by[queued.id].running?
      refute by[idle.id].active?
      assert by[queued.id].next == "Ada starts soon"
      assert by[idle.id].next == "Ada hasn't started"
      assert by[idle.id].runs == 0
      assert is_integer(by[review.id].to_close) and by[review.id].to_close > 0
      assert by[review.id].next == "#{by[review.id].to_close} to close"
      assert by[blocked.id].to_close == nil
      assert by[blocked.id].next == "#{by[blocked.id].for_you} for you"
      assert Records.next_word(ticket(blocked, status: :blocked), a) == "Blocked"

      assert Records.next_word(ticket(todo, status: :todo), a) == :priority
      refute Map.has_key?(by, todo.id)
    end

    test "a review with an active dependency is waiting on other tasks", ctx do
      %{company: c, agent: a, peer: peer, user: u} = ctx

      review = issue!(c, "Review", assignee_id: a.id, status: :in_review)
      dep = issue!(c, "Dependency", assignee_id: peer.id, status: :in_progress)
      {:ok, _} = Issues.add_blocker(review, dep)

      [ticket] = Records.desk(c.id, a, u).tickets

      assert ticket.to_close == :waiting
      assert ticket.next == "Waiting on other tasks"
    end

    test "a peer's run on the agent's ticket is not the agent working", ctx do
      %{company: c, agent: a, peer: peer, user: u} = ctx
      now = DateTime.utc_now()

      wip = issue!(c, "Wip", assignee_id: a.id, status: :in_progress)
      run!(c, peer, wip, "running", ago(now, 2))
      run!(c, peer, wip, "queued", ago(now, 1))

      [ticket] = Records.desk(c.id, a, u).tickets

      refute ticket.running?
      refute ticket.queued?
      refute ticket.active?
      assert ticket.runs == 2
      refute ticket.next in ["Ada is working", "Ada starts soon"]
    end

    test "same stage sorts by priority before recency", ctx do
      %{company: c, agent: a, user: u} = ctx
      now = DateTime.utc_now()

      issue!(c, "Low recent", assignee_id: a.id, priority: :low, updated_at: ago(now, 1))
      issue!(c, "High earlier", assignee_id: a.id, priority: :high, updated_at: ago(now, 60))

      assert Enum.map(Records.desk(c.id, a, u).tickets, & &1.title) ==
               ["High earlier", "Low recent"]
    end

    test "an in-review ticket that passes every gate is ready to close", ctx do
      %{company: c, agent: a, user: u} = ctx
      now = DateTime.utc_now()

      {:ok, project} =
        Projects.create_project(%{
          name: "App",
          prefix: "APP",
          company_id: c.id,
          repo_url: "https://github.com/acme/app"
        })

      review = issue!(c, "Reviewable", assignee_id: a.id, status: :in_review)

      Repo.update_all(from(i in Issue, where: i.id == ^review.id),
        set: [project_id: project.id, github_pr_number: 7]
      )

      comment!(
        review,
        a,
        "[delivery] What happened: implemented the change. Files changed: feature modules. Evidence produced: code diff and focused test output. Verification: tests passed. Risks: none known. Current state: ready for review. Next decision: CTO review. Restart packet: CTO should inspect the code diff, PR, and focused test output.",
        ago(now, 2)
      )

      comment!(
        review,
        a,
        "[review] Verdict: accepted. What happened: CTO verified the PR and tests. Evidence inspected: PR body, work product, and test output. Verification: tests passed. Gaps: none. Follow-up issues: none. Next decision: approval. Restart packet: CEO should inspect the accepted review, PR body, and test output before closing.",
        ago(now, 1)
      )

      run = run!(c, a, review, "completed", ago(now, 3))

      Repo.update_all(from(x in Run, where: x.id == ^run.id),
        set: [continuation_summary: "Tests passed."]
      )

      {:ok, _} =
        WorkProducts.create_work_product(%{
          issue_id: review.id,
          kind: "code_change",
          title: "Reviewed PR",
          created_by_agent_id: a.id
        })

      [ticket] = Records.desk(c.id, a, u).tickets

      assert ticket.to_close == 0
      assert ticket.next == "Ready to close"
    end

    test "ready to close and the rest of the rule order", ctx do
      a = ctx.agent
      base = %{for_you: 0, running?: false, queued?: false, runs: 1, to_close: nil}

      assert Records.next_word(Map.merge(base, %{status: :in_review, to_close: 0}), a) ==
               "Ready to close"

      assert Records.next_word(Map.merge(base, %{status: :in_progress, to_close: 0}), a) == nil

      assert Records.next_word(Map.merge(base, %{status: :in_progress, runs: 0, for_you: 2}), a) ==
               "2 for you"
    end

    test "desk sums cost per ticket", ctx do
      %{company: c, agent: a, user: u} = ctx
      issue = issue!(c, "Costly", assignee_id: a.id, status: :todo)
      usage!(c, a, issue, "1.25")
      usage!(c, a, issue, "0.50")

      [ticket] = Records.desk(c.id, a, u).tickets
      assert Decimal.equal?(ticket.cost, Decimal.new("1.75"))
    end

    test "desk ignores other companies' tasks", ctx do
      %{company: c, other_company: oc, agent: a, user: u} = ctx
      now = DateTime.utc_now()

      mine = issue!(c, "Mine", assignee_id: a.id, status: :todo)
      foreign = issue!(oc, "Foreign", status: :todo)
      foreign_done = issue!(oc, "Foreign done", status: :done, completed_at: ago(now, 10))
      force_assignee!([foreign, foreign_done], a.id)
      run!(oc, a, foreign_done, "completed", ago(now, 20))

      desk = Records.desk(c.id, a, u)

      assert Enum.map(desk.tickets, & &1.id) == [mine.id]
      assert %{done: 0, open: 1, to_do: 1, runs: 0} = desk.today
      assert Records.digest(c.id, a).read_refs == [mine.identifier]
    end
  end

  describe "digest/2" do
    test "digest lists only this agent's tasks and read_refs", ctx do
      %{company: c, agent: a, peer: peer} = ctx
      now = DateTime.utc_now()

      wip = issue!(c, "Wip", assignee_id: a.id, status: :in_progress, updated_at: ago(now, 5))
      todo = issue!(c, "Todo", assignee_id: a.id, status: :todo, updated_at: ago(now, 50))
      issue!(c, "Peer task", assignee_id: peer.id, status: :todo)
      done = issue!(c, "Shipped", status: :done, completed_at: ago(now, 30))
      run!(c, a, done, "completed", ago(now, 40))

      r = run!(c, a, wip, "completed", ago(now, 90))

      Repo.update_all(from(x in Run, where: x.id == ^r.id),
        set: [started_at: sec(ago(now, 90)), completed_at: sec(ago(now, 60))]
      )

      {:ok, _} =
        IssueThreadInteractions.create_interaction(%{
          issue_id: wip.id,
          kind: :ask_user_questions,
          payload: %{"questions" => [%{"question" => "Which?"}]},
          created_by_agent_id: a.id
        })

      {:ok, _} =
        WorkProducts.create_work_product(%{
          issue_id: wip.id,
          kind: "document",
          title: "Report",
          created_by_agent_id: a.id
        })

      digest = Records.digest(c.id, a)

      assert [w, t] = digest.tasks
      assert w.identifier == wip.identifier
      assert t.identifier == todo.identifier
      assert w.stage == "In progress"
      assert w.status == :in_progress
      assert w.runs == 1
      assert w.run_minutes == 30
      assert w.questions == 1
      assert w.results == 1
      assert is_list(w.to_close) and w.to_close != []
      assert t.to_close == []
      assert t.stage == "To do"

      assert [%{identifier: id, title: "Shipped", completed_at: %DateTime{}}] = digest.done_recent
      assert id == done.identifier
      assert digest.read_refs == [wip.identifier, todo.identifier, done.identifier]
      assert digest.today.done == 1
    end

    test "a peer's done task is not this agent's even with its run on it", ctx do
      %{company: c, agent: a, peer: peer} = ctx
      now = DateTime.utc_now()

      peer_done =
        issue!(c, "Peer shipped", assignee_id: peer.id, status: :done, completed_at: ago(now, 30))

      run!(c, a, peer_done, "completed", ago(now, 40))

      digest = Records.digest(c.id, a)

      assert digest.done_recent == []
      assert digest.today.done == 0
      refute peer_done.identifier in digest.read_refs
      assert %{done: 0} = Records.today(c.id, a.id)
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp issue!(company, title, opts) do
    {:ok, issue} =
      Issues.create_issue(%{
        title: title,
        description: "Records test",
        status: :todo,
        priority: Keyword.get(opts, :priority, :medium),
        company_id: company.id
      })

    set =
      opts
      |> Keyword.take([:assignee_id, :status, :completed_at, :updated_at])
      |> Enum.map(fn
        {k, %DateTime{} = at} -> {k, sec(at)}
        kv -> kv
      end)

    Repo.update_all(from(i in Issue, where: i.id == ^issue.id), set: set)
    Repo.get!(Issue, issue.id)
  end

  defp force_assignee!(issues, agent_id) do
    ids = Enum.map(issues, & &1.id)
    Repo.update_all(from(i in Issue, where: i.id in ^ids), set: [assignee_id: agent_id])
  end

  defp run!(company, agent, issue, status, at) do
    at = sec(at)

    Repo.insert!(%Run{
      company_id: company.id,
      agent_id: agent.id,
      issue_id: issue.id,
      status: status,
      adapter: "codex",
      started_at: at,
      completed_at: if(status in ["completed", "failed"], do: at),
      inserted_at: at,
      updated_at: at
    })
  end

  defp comment!(issue, agent, body, at) do
    Repo.insert!(%Comment{
      issue_id: issue.id,
      author_type: "agent",
      author_id: agent.id,
      body: body,
      inserted_at: at,
      updated_at: at
    })
  end

  defp usage!(company, agent, issue, cost) do
    Repo.insert!(%TokenUsage{
      company_id: company.id,
      agent_id: agent.id,
      issue_id: issue.id,
      provider: "test",
      model: "test",
      cost_usd: Decimal.new(cost)
    })
  end

  defp ticket(issue, overrides) do
    Map.merge(
      %{
        status: issue.status,
        for_you: 0,
        running?: false,
        queued?: false,
        runs: 0,
        to_close: nil
      },
      Map.new(overrides)
    )
  end

  defp ago(now, minutes), do: DateTime.add(now, -minutes * 60, :second)
  defp sec(at), do: DateTime.truncate(at, :second)
end
