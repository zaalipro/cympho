defmodule Cympho.OwnerAttentionTest do
  use Cympho.DataCase, async: true

  import Ecto.Query

  alias Cympho.AgentGovernance
  alias Cympho.Agents
  alias Cympho.Approvals
  alias Cympho.BoardApprovals
  alias Cympho.Companies
  alias Cympho.Finances
  alias Cympho.Finances.{BudgetIncident, BudgetPolicy}
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.IssueThreadInteractions
  alias Cympho.OwnerAttention
  alias Cympho.Recovery
  alias Cympho.Repo
  alias Cympho.Users
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Attention Company #{unique}",
        slug: "attention-company-#{unique}"
      })

    {:ok, other_company} =
      Companies.create_company(%{
        name: "Other Attention Company #{unique}",
        slug: "other-attention-company-#{unique}"
      })

    {:ok, user} =
      Users.create_user(%{
        email: "attention-#{unique}@example.com",
        name: "Attention Owner",
        password: "password1234"
      })

    {:ok, _membership} =
      Companies.create_membership(%{
        user_id: user.id,
        company_id: company.id,
        role: "owner"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Attention Agent",
        role: :engineer,
        company_id: company.id
      })

    {:ok, other_agent} =
      Agents.create_agent(%{
        name: "Other Attention Agent",
        role: :engineer,
        company_id: other_company.id
      })

    %{
      agent: agent,
      company: company,
      other_agent: other_agent,
      other_company: other_company,
      user: user
    }
  end

  test "normalizes owner decisions without leaking another company", context do
    %{agent: agent, company: company, other_agent: other_agent, other_company: other_company} =
      context

    company_issue = issue!(company.id, "Company decision", assignee_user_id: context.user.id)
    other_issue = issue!(other_company.id, "Other company decision")

    {:ok, _approval} =
      Approvals.create_approval(%{
        type: "deploy_release",
        requested_by_agent_id: agent.id,
        issue_ids: [company_issue.id],
        payload: %{"title" => "Approve company release"}
      })

    {:ok, _other_approval} =
      Approvals.create_approval(%{
        type: "deploy_release",
        requested_by_agent_id: other_agent.id,
        issue_ids: [other_issue.id],
        payload: %{"title" => "Approve other release"}
      })

    {:ok, _board_approval} =
      BoardApprovals.create_board_approval(%{
        title: "Approve company hire",
        category: "agent_hire",
        company_id: company.id
      })

    {:ok, _other_board_approval} =
      BoardApprovals.create_board_approval(%{
        title: "Approve other hire",
        category: "agent_hire",
        company_id: other_company.id
      })

    # r3: B1 one row per task — each kind on its own task so every kind still shows.
    failed_issue = issue!(company.id, "Company failure")
    review_issue = issue!(company.id, "Company review")
    insert_run!(company, agent, failed_issue, "failed")
    insert_run!(other_company, other_agent, other_issue, "failed")

    {:ok, _wake} =
      Wakes.do_wake_agent(
        agent.id,
        review_issue.id,
        "final_review_required",
        "system",
        "test",
        %{}
      )

    items = OwnerAttention.list_items(company.id, context.user)

    assert Enum.any?(items, &(&1.kind == :human_action))
    assert Enum.any?(items, &(&1.kind == :approval and &1.title == "Approve company release"))
    assert Enum.any?(items, &(&1.kind == :board_approval and &1.title == "Approve company hire"))
    assert Enum.any?(items, &(&1.kind == :failed_run))
    assert Enum.any?(items, &(&1.kind == :review_queue))

    refute Enum.any?(items, &(&1.title in ["Approve other release", "Approve other hire"]))
    refute Enum.any?(items, &(&1.issue_id == other_issue.id))
    assert OwnerAttention.unresolved_count(company.id, context.user) == length(items)
  end

  test "pending stranded-work recovery is a company-scoped board attention item", context do
    :ok = OwnerAttention.subscribe(context.company.id)
    :ok = OwnerAttention.subscribe(context.other_company.id)

    issue = issue!(context.company.id, "Stranded attention", assignee_id: context.agent.id)
    {:ok, recovery_case} = Recovery.ensure_case(%{source_type: "issue_checkout", issue: issue})

    {:ok, recovery_approval} =
      BoardApprovals.create_board_approval(%{
        title: "Retry stranded work",
        description: "The board must decide whether to retry this work.",
        category: "stranded_work_recovery",
        recovery_case_id: recovery_case.id,
        company_id: context.company.id,
        proposal_data: %{
          "action" => "retry",
          "last_error" => "authentication",
          "secret" => "must-not-render"
        }
      })

    company_id = context.company.id
    other_company_id = context.other_company.id
    assert_receive {:owner_attention_changed, ^company_id}
    refute_receive {:owner_attention_changed, ^other_company_id}, 50

    items = OwnerAttention.list_items(context.company.id, context.user)

    assert [%{kind: :board_approval, source_id: source_id} = item] =
             Enum.filter(items, &(&1.source_id == recovery_approval.id))

    assert source_id == recovery_approval.id
    assert item.title == "Retry stranded work"
    assert item.summary == "The board must decide whether to retry this work."
    assert item.diagnostic == "Stranded work recovery governance request"
    refute inspect(item) =~ "must-not-render"

    refute Enum.any?(
             OwnerAttention.list_items(context.other_company.id, context.user),
             &(&1.source_id == recovery_approval.id)
           )
  end

  test "agent-filtered review items remain scoped to the current company", context do
    foreign_issue = issue!(context.other_company.id, "Foreign review")

    insert_wake!(context.agent, foreign_issue, "final_review_required")

    refute Enum.any?(
             OwnerAttention.list_items(context.company.id, context.user,
               agent_id: context.agent.id
             ),
             &(&1.issue_id == foreign_issue.id)
           )
  end

  test "deduplicates review wakes per issue and orders severe items first", context do
    issue = issue!(context.company.id, "Review once")

    insert_wake!(context.agent, issue, "final_review_required")
    insert_wake!(context.agent, issue, "child_status_changed")

    {:ok, _approval} =
      Approvals.create_approval(%{
        type: "ship_change",
        requested_by_agent_id: context.agent.id,
        payload: %{"title" => "Approve shipping"}
      })

    insert_run!(context.company, context.agent, issue, "failed")

    items = OwnerAttention.list_items(context.company.id, context.user)

    # r3: B1 one row per task — the failed run outranks the review on that issue.
    assert Enum.count(items, &(&1.issue_id == issue.id)) == 1
    assert Enum.map(items, & &1.kind) == [:failed_run, :approval]
  end

  describe "one row per task (B1)" do
    test "a blocked task with a failed run is one row: the failed run", context do
      issue = issue!(context.company.id, "Blocked and failed", priority: :critical)
      {:ok, issue} = Issues.update_issue(issue, %{status: :blocked})
      insert_run!(context.company, context.agent, issue, "failed")

      items = OwnerAttention.list_items(context.company.id, context.user)

      assert [%{kind: :failed_run}] = Enum.filter(items, &(&1.issue_id == issue.id))
      assert OwnerAttention.unresolved_count(context.company.id, context.user) == length(items)
    end

    test "a blocked task with a pending question is one row: the question", context do
      issue = issue!(context.company.id, "Blocked on a question", priority: :critical)
      {:ok, issue} = Issues.update_issue(issue, %{status: :blocked})

      {:ok, _question} =
        IssueThreadInteractions.create_interaction(%{
          issue_id: issue.id,
          kind: :ask_user_questions,
          payload: %{"questions" => [%{"question" => "Which first?"}]},
          created_by_agent_id: context.agent.id
        })

      items = OwnerAttention.list_items(context.company.id, context.user)

      assert [%{kind: :interaction}] = Enum.filter(items, &(&1.issue_id == issue.id))
    end

    test "an in-review task with a review wake that also stalled is one row: the review",
         context do
      issue = issue!(context.company.id, "Review stalled", assignee_id: context.agent.id)
      {:ok, issue} = Issues.update_issue(issue, %{status: :in_review})
      stale_at = DateTime.utc_now() |> DateTime.add(-2 * 3600) |> DateTime.truncate(:second)

      Repo.update_all(from(i in Issues.Issue, where: i.id == ^issue.id),
        set: [updated_at: stale_at]
      )

      insert_wake!(context.agent, issue, "final_review_required")

      items = OwnerAttention.list_items(context.company.id, context.user)

      assert [%{kind: :review_queue}] = Enum.filter(items, &(&1.issue_id == issue.id))
    end
  end

  test "list_action_items includes reviews so Needs you matches the badge set", context do
    issue = issue!(context.company.id, "Needs review in action lane")
    insert_wake!(context.agent, issue, "final_review_required")

    action_items = OwnerAttention.list_action_items(context.company.id, context.user)
    assert Enum.any?(action_items, &(&1.kind == :review_queue and &1.issue_id == issue.id))

    assert length(action_items) ==
             OwnerAttention.unresolved_count(context.company.id, context.user)
  end

  test "final_review_required enqueue notifies owner attention subscribers", context do
    issue = issue!(context.company.id, "Notify on review wake")
    :ok = OwnerAttention.subscribe(context.company.id)

    assert {:ok, _wake} =
             Wakes.do_wake_agent(
               context.agent.id,
               issue.id,
               "final_review_required",
               "system",
               "test",
               %{}
             )

    assert_receive {:owner_attention_changed, company_id}
    assert company_id == context.company.id
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 1
  end

  test "consuming a review wake notifies and clears unresolved_count", context do
    issue = issue!(context.company.id, "Consume review wake")

    assert {:ok, wake} =
             Wakes.do_wake_agent(
               context.agent.id,
               issue.id,
               "final_review_required",
               "system",
               "test",
               %{}
             )

    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 1
    :ok = OwnerAttention.subscribe(context.company.id)

    assert {:ok, _consumed} = Wakes.consume_wake(wake)
    assert_receive {:owner_attention_changed, company_id}
    assert company_id == context.company.id
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
  end

  test "includes pending questions and confirmations from only the current company", context do
    question_issue = issue!(context.company.id, "Clarify launch plan")
    confirmation_issue = issue!(context.company.id, "Approve launch plan")
    other_issue = issue!(context.other_company.id, "Foreign question")

    :ok = OwnerAttention.subscribe(context.company.id)

    {:ok, question} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: question_issue.id,
        kind: :ask_user_questions,
        payload: %{
          "message" => "Need a launch scope decision.",
          "questions" => [
            %{"question" => "Which launch cohort first?"},
            %{"label" => "Never render provider-secret-value"}
          ]
        },
        created_by_agent_id: context.agent.id
      })

    assert_receive {:owner_attention_changed, company_id}
    assert company_id == context.company.id

    {:ok, confirmation} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: confirmation_issue.id,
        kind: :request_confirmation,
        payload: %{
          "message" => "Confirm the launch plan.",
          "details" => "Includes pricing and audience.",
          "prompt" => "Never render raw-confirmation-secret"
        },
        created_by_agent_id: context.agent.id
      })

    {:ok, _foreign_question} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: other_issue.id,
        kind: :ask_user_questions,
        payload: %{"questions" => [%{"label" => "Foreign question"}]},
        created_by_agent_id: context.other_agent.id
      })

    items = OwnerAttention.list_items(context.company.id, context.user)
    interactions = Enum.filter(items, &(&1.kind == :interaction))

    assert Enum.map(interactions, & &1.source_id) |> MapSet.new() ==
             MapSet.new([question.id, confirmation.id])

    assert Enum.any?(interactions, &(&1.title == "Answer needed · Clarify launch plan"))
    assert Enum.any?(interactions, &(&1.title == "Confirmation needed · Approve launch plan"))
    refute Enum.any?(interactions, &String.contains?(&1.summary, "secret"))

    question_item = Enum.find(interactions, &(&1.source_id == question.id))
    assert question_item.summary == "Need a launch scope decision."
    assert question_item.interaction_kind == :ask_user_questions
    assert question_item.card_body.message == "Need a launch scope decision."
    assert question_item.card_body.lines == ["Which launch cohort first?"]
    refute Enum.any?(question_item.card_body.lines, &String.contains?(&1, "secret"))

    confirmation_item = Enum.find(interactions, &(&1.source_id == confirmation.id))
    assert confirmation_item.summary == "Confirm the launch plan."
    assert confirmation_item.card_body.lines == ["Includes pricing and audience."]
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 2

    {:ok, _resolved} =
      IssueThreadInteractions.resolve_interaction(question, %{
        status: :responded,
        resolved_by_user_id: context.user.id,
        response: "Use the verified launch scope."
      })

    assert_receive {:owner_attention_changed, ^company_id}

    assert [%{source_id: remaining_id}] =
             context.company.id
             |> OwnerAttention.list_items(context.user)
             |> Enum.filter(&(&1.kind == :interaction))

    assert remaining_id == confirmation.id
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 1
  end

  test "a newer retry suppresses an older failure", context do
    issue = issue!(context.company.id, "Retry failed work")
    old_time = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-120)

    insert_run!(context.company, context.agent, issue, "failed", old_time)

    assert Enum.any?(
             OwnerAttention.list_items(context.company.id, context.user),
             &(&1.kind == :failed_run)
           )

    insert_run!(context.company, context.agent, issue, "running")

    refute Enum.any?(
             OwnerAttention.list_items(context.company.id, context.user),
             &(&1.kind == :failed_run)
           )
  end

  test "an old unresolved failure remains visible", context do
    issue = issue!(context.company.id, "Old failed work")
    old_time = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-7 * 24 * 60 * 60)

    insert_run!(context.company, context.agent, issue, "timed_out", old_time)

    assert [%{kind: :failed_run, issue_id: issue_id}] =
             OwnerAttention.list_action_items(context.company.id, context.user)

    assert issue_id == issue.id
  end

  test "assigning a human enters human action, notifies, and bumps unresolved_count", context do
    issue = issue!(context.company.id, "Needs owner decision")

    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
    :ok = OwnerAttention.subscribe(context.company.id)

    {:ok, assigned} =
      Issues.update_issue(issue, %{assignee_user_id: context.user.id})

    assert_receive {:owner_attention_changed, company_id}
    assert company_id == context.company.id
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 1

    assert Enum.any?(
             OwnerAttention.list_items(context.company.id, context.user),
             &(&1.kind == :human_action and &1.issue_id == assigned.id)
           )

    {:ok, _cleared} = Issues.update_issue(assigned, %{assignee_user_id: nil})

    assert_receive {:owner_attention_changed, ^company_id}
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
  end

  test "transition into and out of blocked notifies owner attention", context do
    {:ok, issue} =
      Issues.create_issue(%{
        title: "Blocked work",
        description: "Waiting on owner",
        status: :todo,
        priority: :medium,
        company_id: context.company.id
      })

    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
    :ok = OwnerAttention.subscribe(context.company.id)

    {:ok, blocked} = Issues.transition_issue(issue, :blocked)

    assert_receive {:owner_attention_changed, company_id}
    assert company_id == context.company.id
    assert OwnerAttention.unresolved_count(context.company.id, context.user) >= 1

    assert Enum.any?(
             OwnerAttention.list_items(context.company.id, context.user),
             &(&1.kind == :human_action and &1.issue_id == blocked.id)
           )

    {:ok, _todo} = Issues.transition_issue(blocked, :todo)

    assert_receive {:owner_attention_changed, ^company_id}
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
  end

  test "a blocked task notifies when its agent changes, not when it is retitled", context do
    company_id = context.company.id

    {:ok, blocked} =
      Issues.transition_issue(issue!(company_id, "Waiting on a decision"), :blocked)

    :ok = OwnerAttention.subscribe(company_id)

    # Its "for you" chip moves to the assignee agent (for_you_agent_id/1).
    {:ok, assigned} = Issues.update_issue(blocked, %{assignee_id: context.agent.id})
    assert_receive {:owner_attention_changed, ^company_id}

    {:ok, _retitled} = Issues.update_issue(assigned, %{title: "Still waiting on a decision"})
    refute_receive {:owner_attention_changed, _}, 50
  end

  test "unrelated field updates and same-audience status moves do not notify", context do
    issue =
      issue!(context.company.id, "Stable human work", assignee_user_id: context.user.id)

    before_count = OwnerAttention.unresolved_count(context.company.id, context.user)
    assert before_count >= 1

    :ok = OwnerAttention.subscribe(context.company.id)

    {:ok, retitled} = Issues.update_issue(issue, %{title: "Renamed human work"})
    refute_receive {:owner_attention_changed, _}, 50

    {:ok, _in_progress} = Issues.transition_issue(retitled, :in_progress)
    refute_receive {:owner_attention_changed, _}, 50

    assert OwnerAttention.unresolved_count(context.company.id, context.user) == before_count
  end

  test "includes only unresolved budget incidents from the current company", context do
    policy = insert_budget_policy!(context.company)
    incident = insert_budget_incident!(policy, "warning")

    other_policy = insert_budget_policy!(context.other_company)
    other_incident = insert_budget_incident!(other_policy, "budget_exceeded")

    assert [item] = OwnerAttention.list_action_items(context.company.id, context.user)
    assert item.kind == :budget_incident
    assert item.source_id == incident.id
    assert item.severity == :high
    assert item.target_path == "/budgets"
    assert item.target_label == "Raise limit"
    assert item.raise_limit_path == "/budgets"
    assert item.dismissable == true
    assert item.target_label_text == "Company budget"
    refute item.source_id == other_incident.id

    incident
    |> BudgetIncident.resolve_changeset(%{resolved_at: DateTime.utc_now()})
    |> Repo.update!()

    assert OwnerAttention.list_action_items(context.company.id, context.user) == []
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == 0
  end

  test "hard-stop incomplete budget incidents are not dismissable and expose raise/resume paths",
       context do
    policy = insert_budget_policy!(context.company, %{action_on_exceed: "block"})

    incident =
      insert_budget_incident!(policy, "budget_exceeded", %{
        spend_usd: "150",
        enforcement_status: "incomplete"
      })

    assert [item] = OwnerAttention.list_action_items(context.company.id, context.user)
    assert item.source_id == incident.id
    assert item.dismissable == false
    assert item.raise_limit_path == "/budgets"
    assert item.resume_path == "/agents"
    assert item.target_label == "Raise limit"
    assert item.summary =~ "Raise the limit"
  end

  test "budget incident raise path prefers policy budget_id ownership", context do
    assert {:ok, budget} =
             Cympho.Budgets.create_budget(%{
               company_id: context.company.id,
               name: "OA owned budget",
               scope_type: "company",
               scope_id: context.company.id,
               limit_amount: Decimal.new("50.00"),
               hard_stop: true
             })

    # Neighbor same-scope budget must not steal the deep-link.
    assert {:ok, _other} =
             Cympho.Budgets.create_budget(%{
               company_id: context.company.id,
               name: "OA other budget",
               scope_type: "company",
               scope_id: context.company.id,
               limit_amount: Decimal.new("10.00"),
               hard_stop: true
             })

    policy = Finances.matching_budget_policy(budget)
    assert policy.budget_id == budget.id

    incident = insert_budget_incident!(policy, "budget_exceeded", %{spend_usd: "60"})

    assert [item] = OwnerAttention.list_action_items(context.company.id, context.user)
    assert item.source_id == incident.id
    assert item.raise_limit_path == "/budgets/#{budget.id}/edit"
  end

  test "deduplicates budget incidents by policy and keeps the most severe event", context do
    exceeded_policy = insert_budget_policy!(context.company, %{action_on_exceed: "block"})
    _warning = insert_budget_incident!(exceeded_policy, "warning")
    exceeded = insert_budget_incident!(exceeded_policy, "budget_exceeded", %{spend_usd: "125"})

    warning_policy = insert_budget_policy!(context.company)
    warning = insert_budget_incident!(warning_policy, "warning", %{spend_usd: "85"})

    threshold_policy = insert_budget_policy!(context.company)

    threshold =
      insert_budget_incident!(threshold_policy, "threshold_exceeded", %{spend_usd: "90"})

    items = OwnerAttention.list_items(context.company.id, context.user)

    assert Enum.map(items, & &1.kind) == [
             :budget_incident,
             :budget_incident,
             :budget_incident
           ]

    assert [%{source_id: source_id, severity: :critical} | high_items] = items
    assert source_id == exceeded.id
    assert Enum.all?(high_items, &(&1.severity == :high))

    assert MapSet.new(Enum.map(high_items, & &1.source_id)) ==
             MapSet.new([warning.id, threshold.id])

    assert OwnerAttention.unresolved_count(context.company.id, context.user) == length(items)
  end

  test "includes company-scoped stuck in_progress issues past the patrol threshold", context do
    stuck =
      stuck_in_progress!(context.company.id, "Swarm engineer stalled",
        assignee_id: context.agent.id
      )

    foreign =
      stuck_in_progress!(context.other_company.id, "Foreign stall",
        assignee_id: context.other_agent.id
      )

    # Fresh in_progress must not surface.
    fresh = issue!(context.company.id, "Still moving")

    {:ok, _fresh} =
      Issues.update_issue(fresh, %{
        status: :in_progress,
        assignee_id: context.agent.id,
        checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    items = OwnerAttention.list_items(context.company.id, context.user)
    stuck_items = Enum.filter(items, &(&1.kind == :stuck_issue))

    assert [%{issue_id: issue_id, severity: severity, target_path: path} = item] = stuck_items
    assert issue_id == stuck.id
    assert severity in [:high, :critical]
    assert path == "/issues/#{stuck.id}"
    assert item.title =~ "Swarm engineer stalled"
    assert item.target_label == "Open stuck task"
    refute Enum.any?(items, &(&1.issue_id == foreign.id))

    count = OwnerAttention.unresolved_count(context.company.id, context.user)
    assert count >= 1
    assert count == length(items)
  end

  test "stuck blocked issues dedupe with human_action and keep high severity", context do
    stale_at =
      DateTime.utc_now() |> DateTime.add(-2 * 3600, :second) |> DateTime.truncate(:second)

    blocked = issue!(context.company.id, "Blocked too long", assignee_user_id: context.user.id)

    {:ok, blocked} = Issues.update_issue(blocked, %{status: :blocked})

    Repo.update_all(from(i in Issues.Issue, where: i.id == ^blocked.id),
      set: [updated_at: stale_at]
    )

    items = OwnerAttention.list_items(context.company.id, context.user)
    matching = Enum.filter(items, &(&1.issue_id == blocked.id))

    # human_action and stuck share issue: dedup — one row after merge.
    assert length(matching) == 1
    assert OwnerAttention.unresolved_count(context.company.id, context.user) == length(items)
  end

  test "unresolved_count equals list membership across multi-category OA with overlaps",
       context do
    # human_action + pending interaction share issue: dedup → one membership row
    human_with_interaction =
      issue!(context.company.id, "Owner + question", assignee_user_id: context.user.id)

    {:ok, _interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: human_with_interaction.id,
        kind: :ask_user_questions,
        payload: %{"message" => "Need a decision.", "questions" => [%{"question" => "Which?"}]},
        created_by_agent_id: context.agent.id
      })

    # stuck blocked + human_action share issue: dedup → one row
    stale_at =
      DateTime.utc_now() |> DateTime.add(-2 * 3600, :second) |> DateTime.truncate(:second)

    blocked = issue!(context.company.id, "Blocked stalled", assignee_user_id: context.user.id)
    {:ok, blocked} = Issues.update_issue(blocked, %{status: :blocked})

    Repo.update_all(from(i in Issues.Issue, where: i.id == ^blocked.id),
      set: [updated_at: stale_at]
    )

    # stuck-only in_progress (no human assignee / interaction)
    _stuck =
      stuck_in_progress!(context.company.id, "Swarm stalled", assignee_id: context.agent.id)

    # failed run on a separate issue (failed-run: key, independent of issue:)
    failed_issue = issue!(context.company.id, "Provider died")
    insert_run!(context.company, context.agent, failed_issue, "failed")

    # r3: B1 one row per task — human-assigned issue that also failed shares the issue: key
    human_failed =
      issue!(context.company.id, "Human + failure", assignee_user_id: context.user.id)

    insert_run!(context.company, context.agent, human_failed, "timed_out")

    # two review wakes on one issue → one review_queue row after dedup
    review_issue = issue!(context.company.id, "Needs final review")
    insert_wake!(context.agent, review_issue, "final_review_required")
    insert_wake!(context.agent, review_issue, "child_status_changed")

    {:ok, _approval} =
      Approvals.create_approval(%{
        type: "deploy_release",
        requested_by_agent_id: context.agent.id,
        issue_ids: [failed_issue.id],
        payload: %{"title" => "Approve multi-cat release"}
      })

    {:ok, _board} =
      BoardApprovals.create_board_approval(%{
        title: "Approve multi-cat hire",
        category: "agent_hire",
        company_id: context.company.id
      })

    # two incidents same policy + one other → two budget rows after policy dedup
    policy_a = insert_budget_policy!(context.company)
    _warning = insert_budget_incident!(policy_a, "warning")
    _exceeded = insert_budget_incident!(policy_a, "budget_exceeded", %{spend_usd: "120"})
    policy_b = insert_budget_policy!(context.company)
    _threshold = insert_budget_incident!(policy_b, "threshold_exceeded", %{spend_usd: "90"})

    items = OwnerAttention.list_items(context.company.id, context.user)
    count = OwnerAttention.unresolved_count(context.company.id, context.user)
    action_items = OwnerAttention.list_action_items(context.company.id, context.user)

    # Durable parity: badge count must equal full list membership (under default limit).
    assert count == length(items)
    assert count == length(action_items)
    assert count >= 10

    kinds = items |> Enum.map(& &1.kind) |> Enum.frequencies()

    assert kinds[:human_action] >= 1 or kinds[:interaction] >= 1
    assert kinds[:stuck_issue] >= 1
    assert kinds[:failed_run] == 2
    assert kinds[:review_queue] == 1
    assert kinds[:approval] == 1
    assert kinds[:board_approval] == 1
    assert kinds[:budget_incident] == 2

    # Overlap: human + interaction on same issue is one membership row.
    human_interaction_rows =
      Enum.filter(items, &(&1.issue_id == human_with_interaction.id))

    assert length(human_interaction_rows) == 1

    # Overlap: blocked human + stuck is one membership row.
    blocked_rows = Enum.filter(items, &(&1.issue_id == blocked.id))
    assert length(blocked_rows) == 1

    # r3: B1 one row per task — human + failed_run is one row, the failed run.
    assert [%{kind: :failed_run}] = Enum.filter(items, &(&1.issue_id == human_failed.id))
  end

  describe "paused agents (B2)" do
    test "an automatically paused agent is one row with its failed runs, merged with its task",
         context do
      issue = issue!(context.company.id, "Totals tests", assignee_id: context.agent.id)
      {:ok, issue} = Issues.update_issue(issue, %{status: :blocked})
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      insert_run!(context.company, context.agent, issue, "failed", DateTime.add(now, -300))
      insert_run!(context.company, context.agent, issue, "failed", DateTime.add(now, -200))
      insert_run!(context.company, context.agent, issue, "timed_out", DateTime.add(now, -100))

      {:ok, _paused} = Agents.pause_agent(context.agent, "3 failed attempts in a row")

      items = OwnerAttention.list_items(context.company.id, context.user)

      assert [item] = Enum.filter(items, &(&1.issue_id == issue.id))
      assert item.kind == :agent_paused
      assert item.agent_id == context.agent.id
      assert item.title == "Resume Attention Agent"
      assert item.summary == "Attention Agent stopped after 3 failed attempts — timed out."
      assert item.severity == :critical
      assert item.target_path == "/agents/#{context.agent.id}?tab=dashboard"
      assert Enum.map(item.runs, & &1.status) == ["failed", "failed", "timed_out"]
      assert OwnerAttention.unresolved_count(context.company.id, context.user) == length(items)

      refute Enum.any?(
               OwnerAttention.list_items(context.company.id, context.user,
                 agent_id: context.other_agent.id
               ),
               &(&1.kind == :agent_paused)
             )
    end

    test "an agent paused by a person is not listed", context do
      assert {:ok, _paused} =
               AgentGovernance.pause_agent(
                 context.agent.id,
                 [reason: "Owner pause"],
                 context.user
               )

      refute Enum.any?(
               OwnerAttention.list_items(context.company.id, context.user),
               &(&1.kind == :agent_paused)
             )
    end

    test "a resume forgets the person's pause, so a later automatic pause is listed", context do
      paused? = fn ->
        Enum.any?(
          OwnerAttention.list_items(context.company.id, context.user),
          &(&1.kind == :agent_paused)
        )
      end

      {:ok, paused} =
        Agents.pause_agent(context.agent, "Agent paused", paused_by_user_id: context.user.id)

      refute paused?.()

      {:ok, resumed} = Agents.resume_agent(paused)
      assert resumed.paused_by_user_id == nil

      {:ok, _paused} = Agents.pause_agent(resumed, "No-progress circuit breaker")
      assert paused?.()
    end

    test "pausing and resuming notify, and resuming clears the row", context do
      company_id = context.company.id
      :ok = OwnerAttention.subscribe(company_id)

      {:ok, paused} = Agents.pause_agent(context.agent, "No-progress circuit breaker")
      assert_receive {:owner_attention_changed, ^company_id}

      assert [%{kind: :agent_paused, issue_id: nil, runs: []} = item] =
               OwnerAttention.list_items(company_id, context.user)

      assert item.summary == "Attention Agent was paused automatically."

      {:ok, _resumed} = Agents.resume_agent(paused)
      assert_receive {:owner_attention_changed, ^company_id}
      assert OwnerAttention.list_items(company_id, context.user) == []
    end

    test "another company's paused agent is never listed", context do
      {:ok, _paused} = Agents.pause_agent(context.other_agent, "Breaker")

      refute Enum.any?(
               OwnerAttention.list_items(context.company.id, context.user),
               &(&1.kind == :agent_paused)
             )

      assert OwnerAttention.counts(context.company.id, context.user).total == 0
    end
  end

  describe "owner_kind/1 and owner_order/1" do
    test "map every item kind to the owner's five kinds" do
      assert OwnerAttention.owner_kind(%{kind: :budget_incident, event_type: "budget_exceeded"}) ==
               :stopped

      assert OwnerAttention.owner_kind(%{kind: :budget_incident, event_type: "warning"}) ==
               :problem

      for kind <- [:agent_paused, :failed_run, :stuck_issue, :human_action] do
        assert OwnerAttention.owner_kind(%{kind: kind}) == :problem
      end

      assert OwnerAttention.owner_kind(%{kind: :interaction}) == :question
      assert OwnerAttention.owner_kind(%{kind: :review_queue}) == :review
      assert OwnerAttention.owner_kind(%{kind: :approval}) == :approval
      assert OwnerAttention.owner_kind(%{kind: :board_approval}) == :approval
    end

    test "order stopped, problems newest first, then questions, reviews, approvals oldest first" do
      t = fn minutes -> DateTime.add(~U[2026-10-21 07:40:00Z], -minutes * 60) end

      items = [
        %{id: "hire", kind: :board_approval, inserted_at: t.(102)},
        %{id: "q2", kind: :interaction, inserted_at: t.(53)},
        %{id: "older-problem", kind: :failed_run, inserted_at: t.(300)},
        %{id: "review", kind: :review_queue, inserted_at: t.(129)},
        %{id: "q1", kind: :interaction, inserted_at: t.(208)},
        %{id: "newer-problem", kind: :agent_paused, inserted_at: t.(228)},
        %{id: "older-approval", kind: :approval, inserted_at: t.(400)},
        %{
          id: "stopped",
          kind: :budget_incident,
          event_type: "budget_exceeded",
          inserted_at: t.(5)
        }
      ]

      assert items |> OwnerAttention.owner_order() |> Enum.map(& &1.id) ==
               ~w(stopped newer-problem older-problem q1 q2 review older-approval hire)
    end

    test "ended run: met goal is a review, any other end a problem after stopped" do
      assert OwnerAttention.owner_kind(%{kind: :goal_run_ended, stop_reason: :goal_met}) ==
               :review

      t = fn minutes -> DateTime.add(~U[2026-11-24 16:40:00Z], -minutes * 60) end

      items = [
        %{id: "review", kind: :review_queue, inserted_at: t.(129)},
        %{id: "met", kind: :goal_run_ended, stop_reason: :goal_met, inserted_at: t.(300)},
        %{id: "older-review", kind: :review_queue, inserted_at: t.(500)},
        %{id: "newer-problem", kind: :failed_run, inserted_at: t.(1)},
        %{
          id: "stopped",
          kind: :budget_incident,
          event_type: "budget_exceeded",
          inserted_at: t.(5)
        }
      ]

      for stop_reason <- Cympho.GoalRuns.GoalRun.stop_reasons() -- [:goal_met] do
        run = %{id: "run", kind: :goal_run_ended, stop_reason: stop_reason, inserted_at: t.(400)}

        assert OwnerAttention.owner_kind(run) == :problem

        assert ["stopped", "run", "newer-problem" | review_ids] =
                 [run | items] |> OwnerAttention.owner_order() |> Enum.map(& &1.id)

        assert review_ids == ~w(older-review met review)
      end
    end

    test "list_items/3 with order: :owner applies owner order before limit", context do
      %{company: company, user: user} = context
      older = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      policy = insert_budget_policy!(company)

      incident =
        policy
        |> insert_budget_incident!("budget_exceeded", %{spend_usd: "100", threshold_pct: "100"})
        |> Ecto.Changeset.change(inserted_at: older)
        |> Repo.update!()

      for n <- 1..3 do
        {:ok, _} =
          Issues.create_issue(%{
            title: "Newer critical #{n}",
            company_id: company.id,
            status: :blocked,
            priority: :critical
          })
      end

      default_items = OwnerAttention.list_items(company.id, user, limit: 2)

      [%{kind: :human_action, issue_id: first_issue_id} | _] =
        Enum.filter(default_items, &(&1.kind == :human_action))

      refute Enum.any?(default_items, &(&1.source_id == incident.id))

      owner_items = OwnerAttention.list_items(company.id, user, limit: 2, order: :owner)

      assert [
               %{source_id: first_id},
               %{kind: :human_action, issue_id: second_issue_id}
             ] = owner_items

      assert first_id == incident.id
      assert second_issue_id == first_issue_id
    end
  end

  describe "counts/2" do
    test "counts a review for the task's assignee, not the reviewer", context do
      {:ok, reviewer} =
        Agents.create_agent(%{name: "Reviewer", role: :ceo, company_id: context.company.id})

      issue = issue!(context.company.id, "Review my work", assignee_id: context.agent.id)
      insert_wake!(reviewer, issue, "final_review_required")

      insert_wake!(
        context.other_agent,
        issue!(context.other_company.id, "Foreign"),
        "final_review_required"
      )

      assert OwnerAttention.counts(context.company.id, context.user) == %{
               total: 1,
               by_kind: %{stopped: 0, problem: 0, question: 0, review: 1, approval: 0},
               by_agent: %{context.agent.id => 1}
             }
    end

    test "a blocked task counts for its assignee agent; a person's task for no agent", context do
      blocked = issue!(context.company.id, "Waiting on a decision", assignee_id: context.agent.id)
      {:ok, _blocked} = Issues.transition_issue(blocked, :blocked)
      # Waiting on the person it is assigned to, even with an agent on it too.
      issue!(context.company.id, "The owner's own task",
        assignee_user_id: context.user.id,
        assignee_id: context.agent.id
      )

      assert OwnerAttention.counts(context.company.id, context.user) == %{
               total: 2,
               by_kind: %{stopped: 0, problem: 2, question: 0, review: 0, approval: 0},
               by_agent: %{context.agent.id => 1}
             }
    end

    # B15: the badge speaks the full count, so the counts go past the 200 rows a
    # list shows, for blocked tasks and for reviews alike.
    test "counts every blocked task and every review past a list's 200", context do
      for n <- 1..201 do
        {:ok, _} =
          Issues.create_issue(%{
            title: "Blocked #{n}",
            status: :blocked,
            company_id: context.company.id,
            assignee_id: context.agent.id
          })

        insert_wake!(
          context.agent,
          issue!(context.company.id, "Review #{n}"),
          "final_review_required"
        )
      end

      assert OwnerAttention.unresolved_count(context.company.id, context.user) == 402

      assert OwnerAttention.counts(context.company.id, context.user) == %{
               total: 402,
               by_kind: %{stopped: 0, problem: 201, question: 0, review: 201, approval: 0},
               by_agent: %{context.agent.id => 402}
             }

      assert length(OwnerAttention.list_items(context.company.id, context.user)) == 200
    end

    # Astra final-r2: a blocked task that also waits on a review is one row, the
    # review. Past 200 the list picks its rows from the same full membership as
    # the counts; picking 200 tasks by update time and 200 wakes by insertion
    # time showed the task left out of the wakes as a Problem the counts never had.
    test "past 200 blocked tasks under review, the list kinds agree with the counts", context do
      base = DateTime.utc_now() |> DateTime.add(-600) |> DateTime.truncate(:second)

      for n <- 1..201 do
        {:ok, issue} =
          Issues.create_issue(%{
            title: "Blocked review #{n}",
            status: :blocked,
            priority: :high,
            company_id: context.company.id,
            assignee_id: context.agent.id
          })

        # The newest task update has the oldest review wake.
        Repo.update_all(from(i in Issues.Issue, where: i.id == ^issue.id),
          set: [updated_at: DateTime.add(base, n)]
        )

        wake = insert_wake!(context.agent, issue, "final_review_required")

        Repo.update_all(from(w in AgentWake, where: w.id == ^wake.id),
          set: [inserted_at: DateTime.add(base, -n)]
        )
      end

      assert OwnerAttention.counts(context.company.id, context.user) == %{
               total: 201,
               by_kind: %{stopped: 0, problem: 0, question: 0, review: 201, approval: 0},
               by_agent: %{context.agent.id => 201}
             }

      items = OwnerAttention.list_items(context.company.id, context.user)

      assert length(items) == 200
      assert Enum.frequencies_by(items, &OwnerAttention.owner_kind/1) == %{review: 200}
      # Newest wakes first, as before; the shown rows carry their full records.
      assert hd(items).issue.title == "Blocked review 1"
      assert List.last(items).issue.title == "Blocked review 200"
      assert Enum.all?(items, &match?(%{wake: %{agent: %Agents.Agent{}}}, &1))
    end

    # Astra final-r2: the counts read every row, so they read bare rows: only
    # what dedup, precedence and the "for you" chips need, never a task's
    # comment history or its other associations.
    test "the counts read bare rows: no comments, labels, project, goal or agents", context do
      {:ok, _blocked} =
        Issues.create_issue(%{
          title: "Blocked with history",
          status: :blocked,
          company_id: context.company.id,
          assignee_id: context.agent.id
        })

      reviewed = issue!(context.company.id, "Under review", assignee_id: context.agent.id)
      insert_wake!(context.agent, reviewed, "final_review_required")

      {_, queries} =
        queries_of(fn ->
          assert OwnerAttention.counts(context.company.id, context.user).total == 2
          assert OwnerAttention.unresolved_count(context.company.id, context.user) == 2
        end)

      sources = for {source, _sql, _params} <- queries, do: source

      for table <- ~w(comments labels projects goals) do
        refute table in sources
      end

      # No row is hydrated by id either: no assignee, wake agent or wake task.
      assert for(
               {_source, sql, _params} <- queries,
               sql =~ ~r/WHERE \(\w+\."id" = \$1\)$/,
               do: sql
             ) == []

      # One read per call for each source, with only the fields that dedup,
      # precedence and attribution need: no description, no wake metadata.
      human_action =
        for {"issues", sql, _params} <- queries, sql =~ ~s("assignee_user_id" = $2), do: sql

      review = for {"agent_wakes", sql, _params} <- queries, do: sql

      assert length(human_action) == 2
      assert length(review) == 2
      refute Enum.any?(human_action, &(&1 =~ ~s("description")))
      refute Enum.any?(review, &(&1 =~ ~s("metadata")))
    end

    # Astra final-r2: a list loads full records (comment history included) for
    # the rows it shows, not for every row it chose from.
    test "a list loads the full records of the rows it shows only", context do
      for n <- 1..3 do
        {:ok, _} =
          Issues.create_issue(%{
            title: "Blocked #{n}",
            status: :blocked,
            company_id: context.company.id
          })
      end

      {[shown], queries} =
        queries_of(fn ->
          OwnerAttention.list_items(context.company.id, context.user, limit: 1)
        end)

      assert %{kind: :human_action, issue: %{comments: [], title: "Blocked " <> _}} = shown
      assert [[issue_id]] = for({"comments", _sql, params} <- queries, do: params)
      assert issue_id == Ecto.UUID.dump!(shown.issue_id)
    end
  end

  describe "question answer options" do
    test "a question keeps 2 to 4 short options; anything else keeps the question only",
         context do
      long = String.duplicate("a", 121)

      payloads = [
        {"Two options", ["Retry", "Email"]},
        {"One option", ["Retry"]},
        {"Five options", ["1", "2", "3", "4", "5"]},
        {"A non-string option", ["Retry", 3]},
        {"An over-long option", ["Retry", long]},
        {"A blank option", ["Retry", " "]}
      ]

      for {title, options} <- payloads do
        issue = issue!(context.company.id, title)

        {:ok, _} =
          IssueThreadInteractions.create_interaction(%{
            issue_id: issue.id,
            kind: :ask_user_questions,
            payload: %{
              "questions" => [
                %{"question" => title, "options" => options},
                %{"label" => "Never render provider-secret-value"}
              ]
            },
            created_by_agent_id: context.agent.id
          })
      end

      questions =
        context.company.id
        |> OwnerAttention.list_items(context.user)
        |> Map.new(&{&1.issue.title, &1.questions})

      assert questions["Two options"] == [%{question: "Two options", options: ["Retry", "Email"]}]

      for title <- [
            "One option",
            "Five options",
            "A non-string option",
            "An over-long option",
            "A blank option"
          ] do
        assert questions[title] == [%{question: title, options: []}]
      end
    end

    test "items other than questions carry no questions", context do
      {:ok, _} =
        Issues.create_issue(%{
          title: "Blocked task",
          status: :blocked,
          company_id: context.company.id
        })

      assert [%{kind: :human_action, questions: []}] =
               OwnerAttention.list_items(context.company.id, context.user)
    end
  end

  describe "the r3 dataset" do
    setup do
      %{nw: Cympho.R3Fixtures.northwind!()}
    end

    test "a question item carries its question and its answer options", %{nw: nw} do
      item =
        nw.company.id
        |> OwnerAttention.list_items(nw.user)
        |> Enum.find(&(&1.source_id == nw.questions["Q1"].id))

      assert item.questions == [
               %{
                 question: "When a customer's card payment fails, what should happen first?",
                 options: [
                   "Retry automatically after 3 days",
                   "Email the customer first",
                   "Both: email now, retry in 3 days"
                 ]
               }
             ]
    end

    test "Needs you is one row per task, in the owner's order", %{nw: nw} do
      items = nw.company.id |> OwnerAttention.list_items(nw.user) |> OwnerAttention.owner_order()

      assert Enum.map(items, & &1.kind) == [
               :agent_paused,
               :interaction,
               :interaction,
               :review_queue,
               :board_approval
             ]

      assert [paused, q1, q2, review, hire] = items
      assert paused.agent_id == nw.agents["Mira"].id
      assert paused.issue_id == nw.issues["NW-10"].id
      assert paused.title == "Resume Mira"
      assert length(paused.runs) == 3
      assert q1.source_id == nw.questions["Q1"].id
      assert q2.source_id == nw.questions["Q2"].id
      assert review.issue_id == nw.issues["NW-4"].id
      assert hire.source_id == nw.hire.id
    end

    test "counts per kind and per agent", %{nw: nw} do
      counts = OwnerAttention.counts(nw.company.id, nw.user)
      names = Map.new(nw.agents, fn {name, agent} -> {agent.id, name} end)

      assert counts.total == 5
      assert counts.total == OwnerAttention.unresolved_count(nw.company.id, nw.user)
      assert counts.by_kind == %{stopped: 0, problem: 1, question: 2, review: 1, approval: 1}

      assert Map.new(counts.by_agent, fn {id, n} -> {names[id], n} end) == %{
               "Mira" => 1,
               "Priya" => 1,
               "Ravi" => 2,
               "Theo" => 1
             }
    end
  end

  describe "recent_decisions" do
    setup do
      %{nw: Cympho.R3Fixtures.northwind!()}
    end

    test "lists what the user decided in the last 7 days, newest first", %{nw: nw} do
      decisions = OwnerAttention.recent_decisions(nw.company.id, nw.user, days: 7)

      assert Enum.map(decisions, &{&1.action, &1.issue.identifier}) == [
               {:cancelled, "NW-11"},
               {:accepted, "NW-2"},
               {:accepted, "NW-1"}
             ]

      assert Enum.map(decisions, & &1.at) ==
               Enum.map([2720, 3775, 4950], &Cympho.R3Fixtures.at(nw.anchor, &1))
    end

    test "an answered question is a decision", %{nw: nw} do
      {:ok, _} =
        IssueThreadInteractions.resolve_interaction(nw.questions["Q1"], %{
          "status" => :responded,
          "resolved_by_user_id" => nw.user.id,
          "response" => "Email the customer first"
        })

      assert [%{action: :answered, issue: %{identifier: "NW-6"}} | _] =
               OwnerAttention.recent_decisions(nw.company.id, nw.user)
    end

    test "leaves out older decisions, other people's and other companies'", %{nw: nw} do
      other = Cympho.R3Fixtures.northwind!()
      old = DateTime.add(nw.anchor, -8 * 86_400, :second)

      insert_activity!(nw.issues["NW-3"], "user", nw.user.id, "approval_approved", old)
      insert_activity!(nw.issues["NW-8"], "user", other.user.id, "approval_approved", nw.anchor)

      insert_activity!(
        nw.issues["NW-9"],
        "agent",
        nw.agents["Theo"].id,
        "approval_approved",
        nw.anchor
      )

      # The same person deciding in another company stays in that company.
      insert_activity!(other.issues["NW-3"], "user", nw.user.id, "approval_approved", nw.anchor)

      assert nw.company.id
             |> OwnerAttention.recent_decisions(nw.user)
             |> Enum.map(& &1.issue.id) ==
               Enum.map(~w(NW-11 NW-2 NW-1), &nw.issues[&1].id)

      assert OwnerAttention.recent_decisions(nw.company.id, nil) == []
      assert OwnerAttention.recent_decisions(nil, nw.user) == []
    end

    defp insert_activity!(issue, actor_type, actor_id, action, at) do
      Repo.insert!(%Cympho.Activities.Activity{
        company_id: issue.company_id,
        issue_id: issue.id,
        actor_type: actor_type,
        actor_id: actor_id,
        action: action,
        metadata: %{},
        inserted_at: at
      })
    end
  end

  defp issue!(company_id, title, opts \\ []) do
    attrs = %{
      title: title,
      description: "Owner attention test issue",
      status: :todo,
      priority: Keyword.get(opts, :priority, :medium),
      company_id: company_id
    }

    attrs =
      case Keyword.get(opts, :assignee_user_id) do
        nil -> attrs
        user_id -> Map.put(attrs, :assignee_user_id, user_id)
      end

    attrs =
      case Keyword.get(opts, :assignee_id) do
        nil -> attrs
        agent_id -> Map.put(attrs, :assignee_id, agent_id)
      end

    {:ok, issue} = Issues.create_issue(attrs)
    issue
  end

  defp stuck_in_progress!(company_id, title, opts) do
    stale_at =
      DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

    issue = issue!(company_id, title)

    attrs =
      %{
        status: :in_progress,
        checked_out_at: stale_at
      }
      |> then(fn attrs ->
        case Keyword.get(opts, :assignee_id) do
          nil -> attrs
          id -> Map.put(attrs, :assignee_id, id)
        end
      end)

    {:ok, stuck} = Issues.update_issue(issue, attrs)
    stuck
  end

  defp insert_run!(company, agent, issue, status, at \\ nil) do
    at = at || DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(%Run{
      company_id: company.id,
      agent_id: agent.id,
      issue_id: issue.id,
      status: status,
      adapter: "codex",
      error_reason: if(status in ["failed", "timed_out"], do: "Provider stopped"),
      completed_at: if(status in ["failed", "timed_out", "completed"], do: at),
      inserted_at: at,
      updated_at: at
    })
  end

  defp insert_wake!(agent, issue, reason) do
    %AgentWake{}
    |> AgentWake.changeset(%{
      agent_id: agent.id,
      issue_id: issue.id,
      reason: reason,
      status: "pending",
      triggered_by_type: "system",
      triggered_by_id: "test"
    })
    |> Repo.insert!()
  end

  # `fun`'s result and every query it ran, preload tasks included, as
  # `{source, sql, params}`.
  defp queries_of(fun) do
    handler_id = "owner-attention-queries-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:cympho, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid or test_pid in (Process.get(:"$callers") || []) do
          send(test_pid, {:query, {metadata.source, metadata.query, metadata.params}})
        end
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

    {result, collect_queries([])}
  end

  defp collect_queries(acc) do
    receive do
      {:query, query} -> collect_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp insert_budget_policy!(company, attrs \\ %{}) do
    %BudgetPolicy{}
    |> BudgetPolicy.changeset(
      Map.merge(
        %{
          company_id: company.id,
          scope: "company",
          period: "monthly",
          budget_limit_usd: "100",
          warning_threshold_pct: "80",
          action_on_exceed: "warn"
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  defp insert_budget_incident!(policy, event_type, attrs \\ %{}) do
    defaults = %{
      budget_policy_id: policy.id,
      company_id: policy.company_id,
      event_type: event_type,
      spend_usd: "82",
      budget_limit_usd: policy.budget_limit_usd,
      threshold_pct: "82"
    }

    %BudgetIncident{}
    |> BudgetIncident.changeset(Map.merge(defaults, attrs))
    |> Repo.insert!()
  end
end

defmodule Cympho.OwnerAttentionGoalRunTest do
  @moduledoc """
  Spec 1.13: the owner's queue during and after a hands-off run. While a run
  is open its own problems are the run's business and leave the queue;
  questions stay. The ended run is an owner item until it is acknowledged.
  """
  use Cympho.DataCase, async: false

  import Mock
  import Cympho.GoalRunsFixtures

  alias Cympho.Agents
  alias Cympho.Comments
  alias Cympho.GoalRuns
  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.IssueThreadInteractions
  alias Cympho.OwnerAttention
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake

  setup do
    ctx = mission_company!()
    Map.put(ctx, :engineer, Enum.find(ctx.agents, &(&1.role == :engineer)))
  end

  describe "bare rows carry the goal" do
    test "the human-action and review rows a count reads carry the task's goal", ctx do
      %{company: company, goal: goal, user: user, cto: cto, engineer: engineer} = ctx

      blocked = goal_task!(company, goal, %{status: :blocked})
      review = goal_task!(company, goal, %{assignee_id: engineer.id})
      insert_wake!(cto, review, "final_review_required")

      assert [%{goal_id: blocked_goal}] =
               company.id
               |> Issues.list_human_action_memberships(user.id)
               |> Enum.filter(&(&1.id == blocked.id))

      assert blocked_goal == goal.id

      assert [%{issue: %{goal_id: review_goal}}] =
               {:company, company.id}
               |> Wakes.list_review_queue_memberships(company_id: company.id)
               |> Enum.filter(&(&1.issue.id == review.id))

      assert review_goal == goal.id
    end
  end

  describe "the ended run" do
    test "a company with no ended run has no run item", ctx do
      _open = goal_run!(ctx.company, ctx.goal)

      refute Enum.any?(
               OwnerAttention.list_items(ctx.company.id, ctx.user),
               &(&1.kind == :goal_run_ended)
             )
    end

    test "counts include an ended run without list hydration", ctx do
      %{company: company, goal: goal, user: user} = ctx
      before_count = OwnerAttention.unresolved_count(company.id, user)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      _ended =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now,
          stop_on: now
        })

      with_mock GoalRuns, [:passthrough],
        usage: fn _run -> flunk("owner counts must not read usage") end do
        counts = OwnerAttention.counts(company.id, user)

        assert counts.total == before_count + 1
        assert counts.by_kind.problem >= 1
        assert OwnerAttention.unresolved_count(company.id, user) == before_count + 1
        assert_not_called(GoalRuns.usage(:_))
        assert_not_called(GoalRuns.task_counts(:_))
        assert_not_called(GoalRuns.latest_ceo_update(:_))
      end
    end

    test "a stopped run is listed first, with what its Next step draws", ctx do
      %{company: company, goal: goal, user: user, ceo: ceo} = ctx
      run = goal_run!(company, goal)
      blocked = goal_task!(company, goal, %{status: :blocked})
      spend!(blocked, ceo, "412.60")

      {:ok, _ended} = GoalRuns.finish(run, :spend_limit)

      items = OwnerAttention.list_items(company.id, user, order: :owner)

      assert [%{kind: :goal_run_ended} = item | _] = items
      assert item.id == "goal-run-#{run.id}"
      assert item.source_id == run.id
      assert item.stop_reason == :spend_limit
      assert item.title == "Stopped at the spending limit"
      assert item.target_path == "/goals/#{goal.id}/run"
      assert item.severity == :critical
      assert item.run.goal.id == goal.id
      assert item.issue == nil and item.agent_id == nil
      assert Decimal.equal?(item.spent, Decimal.new("412.60"))
      assert item.open_count == GoalRuns.task_counts(goal.id).open
      assert item.quote == nil
      assert OwnerAttention.owner_kind(item) == :problem

      assert OwnerAttention.unresolved_count(company.id, user) ==
               length(OwnerAttention.list_items(company.id, user))

      assert OwnerAttention.counts(company.id, user).by_kind.problem >= 2
    end

    test "a met goal is a review, and quotes the CEO's summary", ctx do
      %{company: company, goal: goal, user: user, ceo: ceo} = ctx

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      run = goal_run!(company, goal, %{planning_issue_id: planning.id})
      [backlog, done | rest] = ctx.seed_issues
      {:ok, _} = Issues.update_issue(backlog, %{status: :backlog})

      for seed <- [done | rest] do
        {:ok, finished} = Issues.update_issue(seed, %{status: :done})
        assert DateTime.compare(finished.completed_at, run.started_at) == :gt
      end

      {:ok, outside} = Issues.create_issue(%{title: "Outside the goal", company_id: company.id})
      {:ok, _} = Issues.update_issue(outside, %{status: :blocked})

      {:ok, _} =
        Comments.create_comment(%{
          issue_id: planning.id,
          author_type: "agent",
          author_id: ceo.id,
          body: "Pricing page v2 is live; the switch guide is next."
        })

      {:ok, _} = Goals.update_goal(goal, %{status: "completed"})
      {:ok, _} = Issues.update_issue(planning, %{status: :done, assignee_id: nil})
      assert is_binary(done.identifier)
      summary = "#{done.identifier}: Win rate is 36% over the last 50 deals."
      {:ok, _ended} = GoalRuns.finish(run, :goal_met, summary: summary, actor: {:agent, ceo.id})

      items = OwnerAttention.list_items(company.id, user, order: :owner)
      item = Enum.find(items, &(&1.source_id == run.id))
      assert %{kind: :goal_run_ended} = item

      assert item.severity == :medium
      assert OwnerAttention.owner_kind(item) == :review
      assert item.quote == summary
      assert item.open_count == 1
      assert item.title == "Goal met, 1 task left open"

      ids = Enum.map(items, & &1.id)

      assert Enum.find_index(ids, &(&1 == item.id)) >
               Enum.find_index(items, &(&1.issue_id == outside.id))
    end

    test "a stopped run quotes the CEO's latest update on the planning task", ctx do
      %{company: company, goal: goal, user: user, ceo: ceo} = ctx

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      stop_on = DateTime.utc_now(:second)
      run = goal_run!(company, goal, %{planning_issue_id: planning.id, stop_on: stop_on})

      {:ok, older} =
        Comments.create_comment(%{
          issue_id: planning.id,
          author_type: "agent",
          author_id: ceo.id,
          body: "Pricing page v2 is still in review."
        })

      {:ok, newer} =
        Comments.create_comment(%{
          issue_id: planning.id,
          author_type: "agent",
          author_id: ceo.id,
          body: "Pricing page v2 is live; the switch guide is next."
        })

      Repo.update!(change(older, inserted_at: DateTime.add(newer.inserted_at, -1, :microsecond)))
      {:ok, _ended} = GoalRuns.finish(run, :deadline)

      item =
        company.id
        |> OwnerAttention.list_items(user)
        |> Enum.find(&(&1.kind == :goal_run_ended))

      assert item.quote == "Pricing page v2 is live; the switch guide is next."
    end

    test "acknowledging the run clears its item", ctx do
      %{company: company, goal: goal, user: user} = ctx
      {:ok, goal_b} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      {:ok, ended_a} = company |> goal_run!(goal) |> GoalRuns.finish(:run_limit)

      run_b =
        goal_run!(company, goal_b, %{
          started_at: ended_a.ended_at,
          stop_on: DateTime.utc_now(:second)
        })

      reports = fn ->
        for %{kind: :goal_run_ended, source_id: id, dedup_key: key} <-
              OwnerAttention.list_items(company.id, user),
            do: {id, key}
      end

      a = {ended_a.id, "goal-run:#{ended_a.id}"}
      b = {run_b.id, "goal-run:#{run_b.id}"}
      assert reports.() == [a]

      {:ok, _ended_b} = GoalRuns.finish(run_b, :deadline)
      assert Enum.sort(reports.()) == Enum.sort([a, b])

      {:ok, _acknowledged} = GoalRuns.acknowledge(ended_a, user)
      assert reports.() == [b]
    end

    test "another company's ended run is never listed, nor in a list for one agent", ctx do
      %{company: company, goal: goal, user: user, ceo: ceo} = ctx
      kept = goal_task!(company, goal, %{status: :blocked, assignee_id: ceo.id})
      other = mission_company!()

      {:ok, _} =
        other.company
        |> goal_run!(other.goal, %{stop_on: DateTime.utc_now(:second)})
        |> GoalRuns.finish(:deadline)

      {:ok, _} =
        company
        |> goal_run!(goal, %{stop_on: DateTime.utc_now(:second)})
        |> GoalRuns.finish(:deadline)

      items = OwnerAttention.list_items(company.id, user)

      assert [%{run: %{company_id: company_id}}] =
               Enum.filter(items, &(&1.kind == :goal_run_ended))

      assert company_id == company.id

      agent_items = OwnerAttention.list_items(company.id, user, agent_id: ceo.id)
      refute Enum.any?(agent_items, &(&1.kind == :goal_run_ended))
      assert Enum.any?(agent_items, &(&1.issue_id == kept.id))
    end

    test "with over 200 newer critical items, order: :owner keeps the ended run first", ctx do
      %{company: company, goal: goal, user: user} = ctx
      older = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      started = DateTime.add(older, -60, :second)

      ended =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: started,
          inserted_at: started,
          idle_since: older,
          last_ticked_at: older,
          ended_at: older,
          updated_at: older
        })

      critical_ids =
        for n <- 1..205, into: MapSet.new() do
          {:ok, issue} =
            Issues.create_issue(%{
              title: "Critical overload #{n}",
              company_id: company.id,
              status: :blocked,
              priority: :critical
            })

          issue.id
        end

      default_items = OwnerAttention.list_items(company.id, user)
      owner_items = OwnerAttention.list_items(company.id, user, order: :owner)
      assert length(default_items) == 200
      refute Enum.any?(default_items, &(&1.kind == :goal_run_ended))
      assert length(owner_items) == 200

      assert [%{kind: :goal_run_ended, source_id: run_id, inserted_at: ^older} | problems] =
               owner_items

      assert Enum.all?(problems, &(&1.kind == :human_action and &1.severity == :critical))
      ids = MapSet.new(problems, & &1.issue_id)
      assert MapSet.size(ids) == 199
      assert MapSet.subset?(ids, critical_ids)
      assert run_id == ended.id

      {:ok, _acknowledged} = GoalRuns.acknowledge(ended, user)
      _run = goal_run!(company, goal)
      _held = goal_task!(company, goal, %{status: :blocked, priority: :low})
      assert OwnerAttention.held_by_run_count(company.id, user) == 1
    end
  end

  describe "the queue during a run" do
    test "with a running run the run's own problems leave the queue and its questions stay",
         ctx do
      rows = goal_rows!(ctx)
      _run = goal_run!(ctx.company, ctx.goal, %{planning_issue_id: rows.planning.id})

      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      for row <- [:planning, :blocked, :failed, :review, :stalled, :bea] do
        refute listed?(items, rows[row]), "#{row} is listed during the run"
      end

      assert kind_of(items, rows.question) == :interaction
      assert kind_of(items, rows.plan_question) == :interaction
      assert kind_of(items, rows.outside) == :human_action
      assert OwnerAttention.unresolved_count(ctx.company.id, ctx.user) == length(items)
      assert OwnerAttention.counts(ctx.company.id, ctx.user).by_agent[ctx.engineer.id] == 1
    end

    test "goal A's parked task is held without hiding goal B's tasks or report", ctx do
      %{company: company, goal: a, user: user, engineer: engineer} = ctx
      {:ok, b} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      run_b = goal_run!(company, b)
      {:ok, ended_b} = GoalRuns.finish(run_b, :owner_stopped, actor: {:user, user.id})

      parent =
        goal_task!(company, a, %{
          status: :blocked,
          monitor_state: %{
            "decomposition_parked" => true,
            "decomposition_owner_id" => engineer.id
          }
        })

      failed = goal_task!(company, b, %{assignee_id: engineer.id})

      agent_run!(engineer, failed, %{
        status: "failed",
        started_at: failed.inserted_at,
        completed_at: failed.inserted_at
      })

      {:ok, engineer} =
        Agents.pause_agent(
          engineer,
          "Adapter circuit breaker paused this agent after 3 consecutive adapter resolution " <>
            "failures. Fix the runtime/provider configuration, then resume the agent.",
          rehome?: false
        )

      review = goal_task!(company, b, %{status: :in_review, assignee_id: engineer.id})
      insert_wake!(ctx.cto, review, "final_review_required")
      todo = goal_task!(company, a, %{parent_id: parent.id, assignee_user_id: user.id})
      blocked = goal_task!(company, b, %{status: :blocked})
      stalled = stale_review!(company, b)

      assert kind_of(OwnerAttention.list_items(company.id, user), parent) == :human_action
      _run = goal_run!(company, a, %{started_at: ended_b.ended_at})

      # B's report has no agent, its review wake is the CTO's, and the run holds A's parent.
      agent_items = OwnerAttention.list_items(company.id, user, agent_id: engineer.id)
      assert kind_of(agent_items, failed) == :failed_run
      refute listed?(agent_items, parent)
      refute Enum.any?(agent_items, &(&1.kind == :goal_run_ended and &1.source_id == ended_b.id))
      refute listed?(agent_items, review)

      items = OwnerAttention.list_items(company.id, user)
      assert Enum.any?(items, &(&1.kind == :goal_run_ended and &1.source_id == ended_b.id))
      assert kind_of(items, blocked) == :human_action
      assert kind_of(items, failed) == :failed_run
      assert kind_of(items, stalled) == :stuck_issue
      assert kind_of(items, review) == :review_queue
      assert kind_of(items, todo) == :human_action
      refute listed?(items, parent)
      refute listed?(items, engineer)
      assert OwnerAttention.held_by_run_count(company.id, user) == 1
    end

    test "a company with no run lists the same rows, as today", ctx do
      rows = goal_rows!(ctx)

      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      assert kind_of(items, rows.planning) == :human_action
      assert kind_of(items, rows.blocked) == :human_action
      assert kind_of(items, rows.failed) == :failed_run
      assert kind_of(items, rows.review) == :review_queue
      assert kind_of(items, rows.stalled) == :stuck_issue
      assert kind_of(items, rows.question) == :interaction
      assert kind_of(items, rows.plan_question) == :interaction
      assert kind_of(items, rows.outside) == :human_action
      assert kind_of(items, rows.bea) == :agent_paused
      assert OwnerAttention.counts(ctx.company.id, ctx.user).by_agent[ctx.engineer.id] == 5
    end

    test "a paused run filters the same way", ctx do
      rows = goal_rows!(ctx)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started = DateTime.add(now, -30, :minute)

      bea =
        rows.bea
        |> Ecto.Changeset.change(paused_at: DateTime.add(now, -35, :minute))
        |> Repo.update!()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          planning_issue_id: rows.planning.id,
          started_at: started,
          idle_since: started,
          status: :paused,
          paused_at: DateTime.add(now, -19, :minute)
        })

      assert %DateTime{} = due = GoalRuns.next_resume_at(run, bea, now)
      assert DateTime.compare(due, now) == :lt
      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      refute listed?(items, bea)
      refute listed?(items, rows.blocked)
      assert kind_of(items, rows.question) == :interaction
      assert kind_of(items, rows.plan_question) == :interaction
    end

    test "checks_late? keeps the run-scoped filter active and interactions visible", ctx do
      rows = goal_rows!(ctx)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      ticked = DateTime.add(now, -20, :minute)
      started = DateTime.add(ticked, -1, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          planning_issue_id: rows.planning.id,
          started_at: started,
          idle_since: started,
          last_ticked_at: ticked
        })

      assert GoalRuns.checks_late?(run, now)
      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      for row <- [:planning, :blocked, :bea] do
        refute listed?(items, rows[row]), "#{row} is listed when checks are late"
      end

      assert kind_of(items, rows.question) == :interaction
      assert kind_of(items, rows.plan_question) == :interaction
    end

    test "an agent past its resume bound is listed again during the run", ctx do
      rows = goal_rows!(ctx)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      agent_run!(rows.bea, rows.question, %{
        status: "failed",
        started_at: rows.question.inserted_at,
        completed_at: rows.question.inserted_at
      })

      used =
        for minutes <- [65, 45, 25],
            do: now |> DateTime.add(-minutes * 60, :second) |> DateTime.to_iso8601()

      _run =
        goal_run!(ctx.company, ctx.goal, %{
          planning_issue_id: rows.planning.id,
          started_at: DateTime.add(now, -90, :minute),
          auto_resumes: %{rows.bea.id => %{"breaker" => used}}
        })

      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      assert kind_of(items, rows.bea) == :agent_paused
      assert kind_of(items, rows.question) == :agent_paused
      refute listed?(items, rows.blocked)
    end

    test "provider and adapter pauses are held but budget and company-marked pauses stay", ctx do
      [provider, adapter, budget, marked] =
        for name <- ~w(Provider Adapter Budget Marked) do
          {:ok, agent} =
            Agents.create_agent(%{company_id: ctx.company.id, name: name, role: :engineer})

          agent
        end

      _run = goal_run!(ctx.company, ctx.goal)

      provider_reason =
        "Provider circuit breaker paused this agent after a provider outage. " <>
          "The hands-off run resumes this agent automatically; check credentials, quota or fallback " <>
          "profiles if it keeps happening."

      adapter_reason =
        "Adapter circuit breaker paused this agent after 3 consecutive adapter resolution " <>
          "failures. Fix the runtime/provider configuration, then resume the agent."

      budget_reason =
        "Budget hard stop #{Ecto.UUID.generate()}: agent spend 101.00 USD reached 100.00 USD. " <>
          "Raise or resolve the budget before resuming."

      config =
        Map.put(marked.runtime_config || %{}, "company_runtime_pause", %{
          "source" => "global_runtime_control"
        })

      marked = Repo.update!(Ecto.Changeset.change(marked, runtime_config: config))
      {:ok, provider} = Agents.pause_agent(provider, provider_reason, rehome?: false)
      {:ok, adapter} = Agents.pause_agent(adapter, adapter_reason, rehome?: false)
      {:ok, budget} = Agents.pause_agent(budget, budget_reason)
      {:ok, marked} = Agents.pause_agent(marked, adapter_reason, rehome?: false)

      items = OwnerAttention.list_items(ctx.company.id, ctx.user)
      refute listed?(items, provider)
      refute listed?(items, adapter)
      assert kind_of(items, budget) == :agent_paused
      assert kind_of(items, marked) == :agent_paused
    end

    test "after the run ends its unresolved problems return, after the run itself", ctx do
      rows = goal_rows!(ctx)
      stale_review = stale_review!(ctx.company, ctx.goal)
      run = goal_run!(ctx.company, ctx.goal, %{planning_issue_id: rows.planning.id})
      before = OwnerAttention.list_items(ctx.company.id, ctx.user)
      refute listed?(before, stale_review)

      for row <- [:planning, :blocked, :failed, :review, :stalled, :bea] do
        refute listed?(before, rows[row]), "#{row} is listed before finish"
      end

      {:ok, ended} = GoalRuns.finish(run, :spend_limit)

      items =
        ctx.company.id
        |> OwnerAttention.list_items(ctx.user)
        |> OwnerAttention.owner_order()

      assert [%{kind: :goal_run_ended} | _] = items
      assert Issues.get_issue!(rows.planning.id).status == :cancelled
      refute listed?(items, rows.planning)

      stalled = Issues.get_issue!(rows.stalled.id)
      assert stalled.status == :todo
      assert is_nil(stalled.assignee_id)
      assert is_nil(stalled.checkout_run_id)
      assert is_nil(stalled.checked_out_at)
      refute listed?(items, stalled)

      assert kind_of(items, stale_review) == :stuck_issue
      assert kind_of(items, rows.blocked) == :human_action
      assert kind_of(items, rows.failed) == :failed_run
      assert kind_of(items, rows.review) == :review_queue
      assert kind_of(items, rows.bea) == :agent_paused

      {:ok, _acknowledged} = GoalRuns.acknowledge(ended, ctx.user)
      items = OwnerAttention.list_items(ctx.company.id, ctx.user)

      refute Enum.any?(items, &(&1.kind == :goal_run_ended))
      assert kind_of(items, rows.blocked) == :human_action
    end
  end

  describe "held_by_run_count/2" do
    test "is 0 with no open run and 0 for a non-binary company id", ctx do
      _rows = goal_rows!(ctx)

      assert OwnerAttention.held_by_run_count(ctx.company.id, ctx.user) == 0
      assert OwnerAttention.held_by_run_count(nil, ctx.user) == 0
    end

    test "counts deduped suppressed items across running and paused runs", ctx do
      rows = goal_rows!(ctx)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      multi = goal_task!(ctx.company, ctx.goal, %{status: :blocked, assignee_id: ctx.engineer.id})

      agent_run!(ctx.engineer, multi, %{
        status: "failed",
        started_at: multi.inserted_at,
        completed_at: multi.inserted_at
      })

      agent_run!(ctx.engineer, rows.question, %{
        status: "failed",
        started_at: rows.question.inserted_at,
        completed_at: rows.question.inserted_at
      })

      items = OwnerAttention.list_items(ctx.company.id, ctx.user)
      assert kind_of(items, rows.question) == :failed_run

      run =
        goal_run!(ctx.company, ctx.goal, %{
          planning_issue_id: rows.planning.id,
          started_at: DateTime.add(now, -90, :minute)
        })

      # 6 suppressed in goal_rows! (planning, blocked, failed, review, stalled, bea)
      # + 1 for multi (blocked + failed_run deduplicate to one item). The failed question
      # becomes an interaction; it still has a row, so it adds 0, as do plan_question and outside.
      assert OwnerAttention.held_by_run_count(ctx.company.id, ctx.user) == 7
      items = OwnerAttention.list_items(ctx.company.id, ctx.user)
      assert kind_of(items, rows.question) == :interaction

      {:ok, paused} = GoalRuns.pause(run, ctx.user)
      assert OwnerAttention.held_by_run_count(ctx.company.id, ctx.user) == 7

      used =
        for minutes <- [65, 45, 25],
            do: now |> DateTime.add(-minutes * 60, :second) |> DateTime.to_iso8601()

      bounded =
        paused
        |> Ecto.Changeset.change(auto_resumes: %{rows.bea.id => %{"breaker" => used}})
        |> Cympho.Repo.update!()

      assert OwnerAttention.held_by_run_count(ctx.company.id, ctx.user) == 6

      {:ok, _ended} = GoalRuns.finish(bounded, :spend_limit)
      assert OwnerAttention.held_by_run_count(ctx.company.id, ctx.user) == 0
    end
  end

  # One row of each kind the run filter decides on, each on its own task.
  defp goal_rows!(%{company: company, goal: goal, ceo: ceo, cto: cto, engineer: engineer}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    planning =
      goal_task!(company, goal, %{
        title: "Mission Planning",
        origin_type: "backlog_planner",
        origin_id: company.id,
        assigned_role: "ceo",
        status: :blocked,
        assignee_id: nil,
        checkout_run_id: nil,
        checked_out_at: nil,
        monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
      })

    blocked = goal_task!(company, goal, %{status: :blocked, assignee_id: engineer.id})

    failed = goal_task!(company, goal, %{assignee_id: engineer.id})

    agent_run!(engineer, failed, %{
      status: "failed",
      started_at: failed.inserted_at,
      completed_at: failed.inserted_at
    })

    review = goal_task!(company, goal, %{assignee_id: engineer.id})
    {:ok, review} = Issues.update_issue(review, %{status: :in_review})
    insert_wake!(cto, review, "final_review_required")

    stalled = goal_task!(company, goal, %{assignee_id: engineer.id})

    {:ok, stalled} =
      Issues.update_issue(stalled, %{
        status: :in_progress,
        checked_out_at: DateTime.add(now, -3 * 3600, :second)
      })

    question =
      goal_task!(company, goal, %{status: :blocked, work_mode: :ask, assignee_id: engineer.id})

    {:ok, _interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: question.id,
        kind: :ask_user_questions,
        payload: %{"questions" => [%{"question" => "Which market first?"}]},
        created_by_agent_id: engineer.id
      })

    plan_question =
      goal_task!(company, goal, %{
        title: "Plan approval",
        work_mode: :planning,
        status: :blocked,
        assignee_id: ceo.id
      })

    {:ok, _plan_interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: plan_question.id,
        kind: :request_confirmation,
        payload: %{"details" => "Approve the two-step rollout plan?"},
        created_by_agent_id: ceo.id
      })

    {:ok, outside} =
      Issues.create_issue(%{title: "Outside the goal", company_id: company.id, status: :blocked})

    %{
      planning: planning,
      blocked: blocked,
      failed: failed,
      review: review,
      stalled: stalled,
      question: question,
      plan_question: plan_question,
      outside: outside,
      bea: breaker_bea!(company)
    }
  end

  defp stale_review!(company, goal) do
    old = DateTime.utc_now() |> DateTime.add(-90, :minute) |> DateTime.truncate(:second)

    company
    |> goal_task!(goal, %{status: :in_review})
    |> Ecto.Changeset.change(inserted_at: old, updated_at: old)
    |> Repo.update!()
  end

  defp breaker_bea!(company) do
    {:ok, bea} =
      Agents.create_agent(%{name: "Breaker Bea", role: :engineer, company_id: company.id})

    # She already existed at the time of the backdated pause and the oldest breaker lift.
    earlier = DateTime.add(bea.inserted_at, -2, :hour)
    bea = Repo.update!(Ecto.Changeset.change(bea, inserted_at: earlier))

    {:ok, bea} =
      Agents.pause_agent(
        bea,
        "No-progress circuit breaker paused this agent after 3 consecutive no-progress turns. " <>
          "Fix its instructions, runtime profile, or model choice, then resume the agent."
      )

    bea
  end

  defp listed?(items, %Agents.Agent{id: id}),
    do: Enum.any?(items, &(&1.kind == :agent_paused and &1.agent_id == id))

  defp listed?(items, %Issues.Issue{id: id}), do: Enum.any?(items, &(&1.issue_id == id))

  defp kind_of(items, %Agents.Agent{id: id}) do
    Enum.find_value(items, fn
      %{kind: :agent_paused, agent_id: ^id} -> :agent_paused
      _ -> nil
    end)
  end

  defp kind_of(items, %Issues.Issue{id: id}) do
    Enum.find_value(items, fn
      %{issue_id: ^id, kind: kind} -> kind
      _ -> nil
    end)
  end

  defp insert_wake!(agent, issue, reason) do
    %AgentWake{}
    |> AgentWake.changeset(%{
      agent_id: agent.id,
      issue_id: issue.id,
      reason: reason,
      status: "pending",
      triggered_by_type: "system",
      triggered_by_id: "test"
    })
    |> Repo.insert!()
  end
end
