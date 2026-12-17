defmodule CymphoWeb.IssueLive.Show.TaskStateTest do
  use Cympho.DataCase, async: true

  alias Cympho.{
    Agents,
    Companies,
    Documents,
    HeartbeatEngine,
    IssueThreadInteractions,
    Issues,
    Users,
    WorkProducts
  }

  alias CymphoWeb.IssueLive.Show.TaskState

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Task State #{unique}", slug: "task-state-#{unique}"})

    {:ok, user} =
      Users.create_user(%{
        email: "task-state-#{unique}@example.test",
        name: "Task Owner",
        password: "password1234"
      })

    {:ok, _membership} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "owner"})

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Builder #{unique}",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    %{company: company, user: user, agent: agent}
  end

  defp issue!(ctx, attrs) do
    {:ok, issue} =
      Issues.create_issue(
        Map.merge(
          %{company_id: ctx.company.id, title: "Ship the pricing page", description: "Brief."},
          attrs
        )
      )

    issue
  end

  # TaskState.derive/1 over the assigns IssueLive.Show holds when assign_task/1 runs.
  defp derive(ctx, issue_id) do
    {:ok, issue} = Issues.get_company_issue(ctx.company.id, issue_id)

    TaskState.derive(%{
      issue: issue,
      current_company: ctx.company,
      current_user: ctx.user,
      orchestrator_enabled?: false,
      runs: HeartbeatEngine.list_runs_for_issue(issue.id),
      work_products: WorkProducts.list_work_products(issue.id),
      child_issues: Issues.list_child_issues(issue.id),
      all_agents: Agents.list_agents_by_company(ctx.company.id),
      interactions: IssueThreadInteractions.list_interactions(issue.id)
    })
  end

  test "derives every R-A74 assign at event time", ctx do
    issue = issue!(ctx, %{status: :in_progress, assignee_id: ctx.agent.id})
    state = derive(ctx, issue.id)

    assert Map.keys(state) |> Enum.sort() ==
             Enum.sort([
               :task_item,
               :child_items,
               :gates,
               :close_blockers,
               :active_counts,
               :active_refs,
               :company_active?,
               :preflight,
               :facts,
               :stale_confirm_ids
             ])

    assert %{blockers: blockers, actions: actions, nudges: _} = state.gates
    assert is_list(blockers) and is_list(actions)
    assert state.active_counts == %{ctx.agent.id => 1}
    assert state.active_refs == %{ctx.agent.id => [issue.identifier]}
    assert state.company_active? == true
    assert %{label: label, items: items} = state.preflight
    assert is_binary(label) and is_list(items)

    assert state.facts == %{blocker_packet: nil, ceo_launch_copy: nil, ceo_brief_copy: nil}
    assert state.stale_confirm_ids == MapSet.new()
    assert state.task_item == nil
    assert state.child_items == %{}

    # In progress: what closing still needs, each row with key, label and prompt.
    assert [_ | _] = state.close_blockers

    assert Enum.all?(
             state.close_blockers,
             &(Map.keys(&1) |> Enum.sort() == [:key, :label, :prompt])
           )

    assert Enum.any?(state.close_blockers, &(&1.key == :agent_note))

    # Each row carries its gate's prompt.
    prompts = Map.new(state.gates.blockers, &{&1.key, Map.get(&1, :prompt)})

    for row <- state.close_blockers, Map.has_key?(prompts, row.key) do
      assert row.prompt == prompts[row.key], "#{row.key} lost its prompt"
    end

    assert Enum.any?(state.close_blockers, &(is_binary(&1.prompt) and &1.prompt != ""))
  end

  test "close blockers are computed only in progress and in review", ctx do
    for status <- [:todo, :blocked, :backlog] do
      issue = issue!(ctx, %{status: status, assignee_id: ctx.agent.id})
      # A live dependency would give a close row if the status were not checked.
      {:ok, _} = Issues.add_blocker(issue, issue!(ctx, %{status: :in_progress}))
      assert derive(ctx, issue.id).close_blockers == [], "#{status} has close rows"
    end

    issue = issue!(ctx, %{status: :in_review, assignee_id: ctx.agent.id})
    assert Enum.any?(derive(ctx, issue.id).close_blockers, &(&1.key == :agent_note))
  end

  test "a live dependency is the one close row", ctx do
    blocker = issue!(ctx, %{title: "Pick the launch date", status: :in_review})
    issue = issue!(ctx, %{status: :in_review, assignee_id: ctx.agent.id, description: nil})
    {:ok, _} = Issues.add_blocker(issue, blocker)

    assert derive(ctx, issue.id).close_blockers == [
             %{key: :blocked_by_active_issues, label: "its blocking tasks finished", prompt: nil}
           ]
  end

  test "active refs name the tasks active counts counts, oldest update first", ctx do
    {:ok, other} =
      Agents.create_agent(%{
        company_id: ctx.company.id,
        name: "Reviewer",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    newer = issue!(ctx, %{status: :in_progress, assignee_id: ctx.agent.id})
    older = issue!(ctx, %{status: :in_progress, assignee_id: ctx.agent.id})
    theirs = issue!(ctx, %{status: :in_progress, assignee_id: other.id})

    older
    |> Ecto.Changeset.change(updated_at: ~U[2026-01-01 00:00:00Z])
    |> Repo.update!()

    # Not counted: another status, no assignee, another company.
    _todo = issue!(ctx, %{status: :todo, assignee_id: ctx.agent.id})
    _unassigned = issue!(ctx, %{status: :in_progress})

    unique = System.unique_integer([:positive])

    {:ok, elsewhere} =
      Companies.create_company(%{name: "Elsewhere #{unique}", slug: "elsewhere-#{unique}"})

    {:ok, stranger} =
      Agents.create_agent(%{
        company_id: elsewhere.id,
        name: "Stranger",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    {:ok, _} =
      Issues.create_issue(%{
        company_id: elsewhere.id,
        title: "Not ours",
        status: :in_progress,
        assignee_id: stranger.id
      })

    state = derive(ctx, newer.id)

    assert state.active_refs == %{
             ctx.agent.id => [older.identifier, newer.identifier],
             other.id => [theirs.identifier]
           }

    assert Enum.all?([older, newer, theirs], &is_binary(&1.identifier))

    assert Map.new(state.active_refs, fn {id, refs} -> {id, length(refs)} end) ==
             state.active_counts
  end

  test "a paused company is not active", ctx do
    issue = issue!(ctx, %{status: :in_progress, assignee_id: ctx.agent.id})
    {:ok, _paused} = Companies.pause_company(ctx.company, "Owner break")

    # The socket's company is stale; the company is read again.
    state = derive(ctx, issue.id)
    assert state.company_active? == false
    assert state.preflight.label == "Paused"
  end

  test "owner items: the task's own and a count per sub-task", ctx do
    issue = issue!(ctx, %{status: :in_progress, assignee_id: ctx.agent.id})

    child =
      issue!(ctx, %{
        title: "Draft the copy",
        status: :in_progress,
        assignee_id: ctx.agent.id,
        parent_id: issue.id
      })

    for target <- [issue, child] do
      {:ok, _} =
        IssueThreadInteractions.create_interaction(%{
          issue_id: target.id,
          kind: :ask_user_questions,
          created_by_agent_id: ctx.agent.id,
          payload: %{
            "questions" => [%{"question" => "Which tone?", "options" => ["Calm", "Bold"]}]
          }
        })
    end

    state = derive(ctx, issue.id)

    assert %{kind: :interaction, issue_id: issue_id} = state.task_item
    assert issue_id == issue.id
    assert state.child_items[child.id] == 1
  end

  test "a pinned confirmation goes stale when its document changes", ctx do
    issue = issue!(ctx, %{status: :in_review, assignee_id: ctx.agent.id})

    {:ok, document} =
      Documents.create_document(%{
        issue_id: issue.id,
        key: "work-mode-plan",
        title: "Plan",
        format: "markdown",
        body: "# Plan\n\nVersion one"
      })

    {:ok, confirmation} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: ctx.agent.id,
        payload: %{"message" => "Approve this plan?", "target_document_id" => document.id}
      })

    {:ok, _unpinned} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: ctx.agent.id,
        payload: %{"message" => "Go ahead?"}
      })

    assert derive(ctx, issue.id).stale_confirm_ids == MapSet.new()

    {:ok, _} = Documents.update_document(document, %{body: "# Plan\n\nVersion two"})

    interactions = IssueThreadInteractions.list_interactions(issue.id)
    assert derive(ctx, issue.id).stale_confirm_ids == MapSet.new([confirmation.id])
    assert TaskState.stale_confirm_ids(interactions) == MapSet.new([confirmation.id])

    # Only pending confirmations count.
    resolved = Enum.map(interactions, &%{&1 | status: :rejected})
    assert TaskState.stale_confirm_ids(resolved) == MapSet.new()
  end

  test "facts carry the blocker packet and the CEO copies", ctx do
    packet = %{
      "kind" => "provider_auth",
      "needs" => "Owner adds a provider key.",
      "next_decision" => "Relaunch after the key is set."
    }

    blocked = issue!(ctx, %{status: :blocked, assignee_id: ctx.agent.id})

    blocked
    |> Ecto.Changeset.change(monitor_state: %{"blocker_packet" => packet})
    |> Repo.update!()

    assert derive(ctx, blocked.id).facts.blocker_packet == packet

    {:ok, ceo} =
      Agents.create_agent(%{
        company_id: ctx.company.id,
        name: "Chief",
        role: :ceo,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    ceo_task = issue!(ctx, %{status: :todo, assignee_id: ceo.id})
    facts = derive(ctx, ceo_task.id).facts

    assert facts.ceo_launch_copy =~ "CEO launch packet"
    assert facts.ceo_brief_copy =~ "CEO launch brief"
  end
end
