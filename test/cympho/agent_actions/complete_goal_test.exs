defmodule Cympho.AgentActions.CompleteGoalTest do
  @moduledoc """
  Spec 1.4 / 5.2: the CEO ends a hands-off run with `complete_goal` from the
  run's own planning task. Every refusal is a contract error that rolls the
  batch back; nothing is ever cancelled.
  """
  use Cympho.DataCase, async: false

  alias Cympho.AgentActions
  alias Cympho.AgentActions.Validation
  alias Cympho.Comments
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Wakes

  @moduletag :capture_log

  setup do
    %{company: company, goal: goal, ceo: ceo, cto: cto} = GoalRunsFixtures.mission_company!()

    # The launch roster seeds onboarding tasks under the goal in :todo. They
    # are open goal work, so close them to start from a goal where nothing moves.
    cancel_open_issues(company.id)

    {:ok, planning} =
      Issues.create_issue(%{
        title: "Mission Planning",
        description: "Hands-off planning task for the complete_goal tests.",
        status: :todo,
        priority: "high",
        company_id: company.id,
        goal_id: goal.id,
        assignee_id: ceo.id,
        assigned_role: "ceo",
        origin_type: "backlog_planner",
        origin_id: company.id
      })

    run = GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
    {:ok, planning} = Issues.checkout_issue(planning, ceo, :ceo)

    done =
      GoalRunsFixtures.goal_task!(company, goal, %{
        title: "Publish the pricing page",
        status: :in_progress
      })

    {:ok, done} = Issues.transition_issue(done, :done)
    assert is_binary(done.identifier)

    %{company: company, goal: goal, ceo: ceo, cto: cto, planning: planning, run: run, done: done}
  end

  describe "complete_goal accepted" do
    test "completes the goal, ends the run as goal met with the evidence and leaves blocked work alone",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Wire the billing webhooks",
          status: :blocked
        })

      backlog =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Translate the pricing page",
          status: :backlog
        })

      evidence =
        "Goal met. #{String.downcase(done.identifier)} put the pricing page live, which is the success criterion."

      assert {:ok,
              %{
                issue: returned_issue,
                results: [%{type: "comment"}, %{type: "complete_goal"} = result]
              }} =
               AgentActions.execute(planning, ceo, [
                 %{
                   "type" => "comment",
                   "body" =>
                     "[owner_update] What happened: the goal is met. Evidence inspected: #{done.identifier}."
                 },
                 complete_goal(goal, evidence)
               ])

      assert result.goal_id == goal.id
      assert result.goal_run_id == run.id
      assert returned_issue.id == planning.id
      assert returned_issue.status == :done
      assert is_nil(returned_issue.assignee_id)

      assert {:ok, %{status: "completed"}} = Goals.get_company_goal(company.id, goal.id)

      ended = Repo.get!(GoalRun, run.id)
      assert ended.status == :ended
      assert ended.stop_reason == :goal_met
      assert ended.summary == evidence

      closed = Issues.get_issue!(planning.id)
      assert closed.status == :done
      assert is_nil(closed.assignee_id)

      assert Issues.get_issue!(blocked.id).status == :blocked
      assert Issues.get_issue!(backlog.id).status == :backlog
    end

    test "accepts an upper-case goal id, work finished in the run's first second and an identifier at the end",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      Repo.update_all(from(i in Issue, where: i.id == ^done.id),
        set: [completed_at: run.started_at]
      )

      action = %{
        "type" => "complete_goal",
        "goal_id" => String.upcase(goal.id),
        "evidence" => "The success criterion is met by #{done.identifier}"
      }

      assert {:ok, %{results: [%{type: "complete_goal"}]}} =
               AgentActions.execute(planning, ceo, [action])

      assert {:ok, %{status: "completed"}} = Goals.get_company_goal(company.id, goal.id)
      assert %GoalRun{status: :ended, stop_reason: :goal_met} = Repo.get!(GoalRun, run.id)
    end
  end

  describe "complete_goal refusals" do
    test "refused outside the run's planning task",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      other =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      assert {:error, :complete_goal_not_planning_task} =
               AgentActions.execute(other, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_rejection_comment(
        other.id,
        "complete_goal rejected: emit it only on the hands-off run's own Mission Planning task."
      )

      assert_untouched(goal, run, planning)
    end

    test "refused without a running run",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :paused, paused_at: now]
      )

      # The only running run belongs to another company. It is not a candidate.
      other = GoalRunsFixtures.mission_company!()
      foreign_run = GoalRunsFixtures.goal_run!(other.company, other.goal)

      assert {:error, :complete_goal_no_running_run} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: this company has no running hands-off run. Report a finished goal with an `[owner_update]` comment instead."
      )

      assert {:ok, %{status: "active"}} = Goals.get_company_goal(goal.company_id, goal.id)
      # A paused run is refused at lookup, even if its evidence would fail later.
      assert {:error, :complete_goal_no_running_run} =
               AgentActions.execute(planning, ceo, [complete_goal(goal, "No task identifier.")])

      assert Repo.get!(GoalRun, foreign_run.id).status == :running
      assert Repo.get!(GoalRun, run.id).status == :paused
      assert Issues.get_issue!(planning.id).status == :in_progress
    end

    test "refused for a goal that is not the run's goal",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      {:ok, other_goal} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      other_goal_id = other_goal.id

      assert {:error, {:complete_goal_wrong_goal, ^other_goal_id}} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(other_goal, "#{done.identifier} is live.")
               ])

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: #{inspect(other_goal_id)} is not the goal of the running hands-off run. Use the goal id from the Hands-off goal block."
      )

      assert_untouched(goal, run, planning)
    end

    test "refused while goal work is in todo, in review, or blocked with a resume wake, and the batch rolls back",
         %{
           company: company,
           goal: goal,
           ceo: ceo,
           cto: cto,
           planning: planning,
           run: run,
           done: done
         } do
      evidence = "#{done.identifier} is live."

      todo = GoalRunsFixtures.goal_task!(company, goal, %{title: "Write the launch post"})
      todo_label = todo.identifier

      assert {:error, {:complete_goal_open_work, [^todo_label]}} =
               AgentActions.execute(planning, ceo, [
                 %{"type" => "comment", "body" => "[owner_update] Wrapping up the goal now."},
                 complete_goal(goal, evidence)
               ])

      refute Enum.any?(
               Comments.list_comments(planning.id),
               &(&1.body =~ "Wrapping up the goal now")
             )

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: 1 task(s) under this goal are still in todo, in progress, in review, or about to resume (#{todo_label}). Wait for them to finish, then complete the goal."
      )

      {:ok, _} = Issues.transition_issue(todo, :cancelled)

      review =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Review the launch post",
          status: :in_review
        })

      assert {:error, {:complete_goal_open_work, [_]}} =
               AgentActions.execute(planning, ceo, [complete_goal(goal, evidence)])

      {:ok, _} = Issues.transition_issue(review, :cancelled)

      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Wait for the payments child",
          status: :blocked,
          assignee_id: cto.id
        })

      {:ok, _} =
        Wakes.do_wake_agent(cto.id, blocked.id, "issue_children_completed", "system", nil, %{})

      assert {:error, {:complete_goal_open_work, [_]}} =
               AgentActions.execute(planning, ceo, [complete_goal(goal, evidence)])

      assert_untouched(goal, run, planning)
    end

    test "refused when a task is blocked only by the planning task",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Resume after planning",
          status: :blocked
        })

      assert {:ok, _} = Issues.add_blocker(blocked, planning)

      result =
        AgentActions.execute(planning, ceo, [complete_goal(goal, "#{done.identifier} is live.")])

      assert Issues.get_issue!(blocked.id).status == :blocked
      label = blocked.identifier
      assert {:error, {:complete_goal_open_work, [^label]}} = result
      assert_untouched(goal, run, planning)
      assert Issues.get_issue!(planning.id).assignee_id == ceo.id
    end

    test "reports moving work and dependents across goals once each",
         %{
           company: company,
           goal: goal,
           ceo: ceo,
           cto: cto,
           planning: planning,
           run: run,
           done: done
         } do
      todo = GoalRunsFixtures.goal_task!(company, goal)

      overlap =
        GoalRunsFixtures.goal_task!(company, goal, %{status: :blocked, assignee_id: cto.id})

      {:ok, other_goal} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      dependent = GoalRunsFixtures.goal_task!(company, other_goal, %{status: :blocked})

      assert {:ok, _} = Issues.add_blocker(overlap, planning)
      assert {:ok, _} = Issues.add_blocker(dependent, planning)
      assert {:ok, _} = Issues.add_blocker(dependent, done)

      assert {:ok, _} =
               Wakes.do_wake_agent(
                 cto.id,
                 overlap.id,
                 "issue_children_completed",
                 "system",
                 nil,
                 %{}
               )

      assert {:error, {:complete_goal_open_work, labels}} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert Enum.sort(labels) ==
               Enum.sort([todo.identifier, overlap.identifier, dependent.identifier])

      assert_untouched(goal, run, planning)
    end

    test "does not refuse blocked work with another unfinished non-moving blocker",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      blocked = GoalRunsFixtures.goal_task!(company, goal, %{status: :blocked})
      backlog = GoalRunsFixtures.goal_task!(company, goal, %{status: :backlog})

      assert {:ok, _} = Issues.add_blocker(blocked, planning)
      assert {:ok, _} = Issues.add_blocker(blocked, backlog)

      assert {:ok, %{results: [%{type: "comment"}, %{type: "complete_goal"}, %{type: "comment"}]}} =
               AgentActions.execute(planning, ceo, [
                 %{"type" => "comment", "body" => "[owner_update] Reviewed the completed work."},
                 complete_goal(goal, "#{done.identifier} is live."),
                 %{"type" => "comment", "body" => "[owner_update] No work resumes on closure."}
               ])

      assert {:ok, %{status: "completed"}} = Goals.get_company_goal(company.id, goal.id)
      assert %GoalRun{status: :ended, stop_reason: :goal_met} = Repo.get!(GoalRun, run.id)
      assert Issues.get_issue!(blocked.id).status == :blocked
      assert Issues.get_issue!(backlog.id).status == :backlog
    end

    test "refused when a task is blocked by the planning task and by a cancelled one",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      blocked = GoalRunsFixtures.goal_task!(company, goal, %{status: :blocked})
      dropped = GoalRunsFixtures.goal_task!(company, goal, %{status: :backlog})

      assert {:ok, _} = Issues.add_blocker(blocked, planning)
      assert {:ok, _} = Issues.add_blocker(blocked, dropped)
      # A cancelled blocker no longer holds a task: closing the planning task would reopen it.
      Repo.update_all(from(i in Issue, where: i.id == ^dropped.id), set: [status: :cancelled])

      label = blocked.identifier

      assert {:error, {:complete_goal_open_work, [^label]}} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert Issues.get_issue!(blocked.id).status == :blocked
      assert_untouched(goal, run, planning)
    end

    test "a task that is not blocked does not hold the completion, although it waits on the planning task",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      backlog = GoalRunsFixtures.goal_task!(company, goal, %{status: :backlog})
      assert {:ok, _} = Issues.add_blocker(backlog, planning)
      assert Issues.get_issue!(backlog.id).status == :backlog

      assert {:ok, %{results: [%{type: "complete_goal"}]}} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert %GoalRun{status: :ended, stop_reason: :goal_met} = Repo.get!(GoalRun, run.id)
      assert Issues.get_issue!(backlog.id).status == :backlog
    end

    test "a task finished during the run and cancelled afterwards is not evidence",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      Repo.update_all(from(i in Issue, where: i.id == ^done.id), set: [status: :cancelled])
      assert Issues.get_issue!(done.id).completed_at

      assert {:error, :complete_goal_no_done_work} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_untouched(goal, run, planning)
    end

    test "when several refusals apply, the earlier check decides",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      {:ok, other_goal} = Goals.create_goal(%{title: "Second mission", company_id: company.id})

      other =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      # Not the planning task AND not the run's goal.
      assert {:error, :complete_goal_not_planning_task} =
               AgentActions.execute(other, ceo, [
                 complete_goal(other_goal, "#{done.identifier} is live.")
               ])

      # Work still open AND nothing finished during the run.
      Repo.update_all(from(i in Issue, where: i.id == ^done.id),
        set: [completed_at: DateTime.add(run.started_at, -3_600, :second)]
      )

      other_label = other.identifier

      assert {:error, {:complete_goal_open_work, [^other_label]}} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      # A missing goal id is the wrong goal.
      assert {:error, {:complete_goal_wrong_goal, nil}} =
               AgentActions.execute(planning, ceo, [
                 %{"type" => "complete_goal", "evidence" => "#{done.identifier} is live."}
               ])

      assert_untouched(goal, run, planning)
    end

    test "refused when another action shares the batch beside a comment",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      assert {:error, {:complete_goal_not_alone, "block_issue"}} =
               AgentActions.execute(planning, ceo, [
                 %{"type" => "comment", "body" => "[owner_update] Wrapping up."},
                 complete_goal(goal, "#{done.identifier} is live."),
                 %{"type" => "block_issue", "reason" => "[blocked] Cause: none."}
               ])

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: send it alone, with only `comment` actions beside it (this batch also had `block_issue`). Seed new work or complete the goal, not both."
      )

      assert {:error, {:complete_goal_not_alone, "seed_mission_issues"}} =
               AgentActions.execute(planning, ceo, [
                 %{"type" => "comment", "body" => "[owner_update] Wrapping up."},
                 %{"type" => "seed_mission_issues", "goal_id" => goal.id, "initiatives" => []},
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_untouched(goal, run, planning)

      finish = complete_goal(goal, "#{done.identifier} is live.")

      for actions <- [
            [finish, finish],
            [finish, %{"type" => "comment", "body" => "[owner_update] Wrapping up."}, finish]
          ] do
        assert {:error, {:complete_goal_not_alone, "complete_goal"}} =
                 AgentActions.execute(planning, ceo, actions)

        assert_untouched(goal, run, planning)
      end
    end

    test "reports an unsupported companion by the name the CEO sent" do
      assert {:error, {:complete_goal_not_alone, "request_budget"}} =
               Validation.ensure_complete_goal_alone([
                 %{"type" => "complete_goal"},
                 %{"type" => "skip_unsupported", "original_type" => "request_budget"}
               ])
    end

    test "refused when the evidence names no task finished during the run",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      assert {:error, :complete_goal_evidence_unmatched} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "Everything the goal asked for is done.")
               ])

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: `evidence` must name, by its identifier (for example ACM-12), at least one task under this goal that was finished during this run."
      )

      # A longer identifier that starts with the done task's does not count.
      assert {:error, :complete_goal_evidence_unmatched} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier}0 is live.")
               ])

      assert_untouched(goal, run, planning)
    end

    test "refused when no goal work was finished since the run started",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      Repo.update_all(from(i in Issue, where: i.id == ^done.id),
        set: [completed_at: DateTime.add(run.started_at, -3_600, :second)]
      )

      assert {:error, :complete_goal_no_done_work} =
               AgentActions.execute(planning, ceo, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_rejection_comment(
        planning.id,
        "complete_goal rejected: no task under this goal was finished since the run started. Seed work toward the success criteria first."
      )

      assert_untouched(goal, run, planning)
    end

    test "refused when only unrelated or historical planning work finished during the run",
         %{company: company, goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      Repo.update_all(from(i in Issue, where: i.id == ^done.id),
        set: [completed_at: DateTime.add(run.started_at, -3_600, :second)]
      )

      {:ok, other_goal} = Goals.create_goal(%{title: "Second mission", company_id: company.id})

      for {candidate_goal, attrs} <- [
            {other_goal, %{title: "Finished work under another goal", status: :in_progress}},
            {goal,
             %{
               title: "Historical Mission Planning",
               status: :in_progress,
               origin_type: "backlog_planner",
               origin_id: company.id
             }}
          ] do
        candidate = GoalRunsFixtures.goal_task!(company, candidate_goal, attrs)
        {:ok, candidate} = Issues.transition_issue(candidate, :done)
        assert is_binary(candidate.identifier)
        assert DateTime.compare(candidate.completed_at, run.started_at) in [:eq, :gt]

        assert {:error, :complete_goal_no_done_work} =
                 AgentActions.execute(planning, ceo, [
                   complete_goal(goal, "#{candidate.identifier} is live.")
                 ])

        assert_untouched(goal, run, planning)
        # Keep the two excluded candidates independent: only one exists per case.
        Repo.delete!(candidate)
      end
    end

    test "refused for an agent that is not the CEO",
         %{goal: goal, cto: cto, planning: planning, run: run, done: done} do
      assert {:error, :unauthorized_action} =
               AgentActions.execute(planning, cto, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])

      assert_untouched(goal, run, planning)
    end

    test "the run's selected CEO follows runtime termination",
         %{goal: goal, ceo: ceo, planning: planning, done: done} do
      other =
        Repo.insert!(%Cympho.Agents.Agent{
          company_id: ceo.company_id,
          name: "Backup CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "active",
          inserted_at: DateTime.add(ceo.inserted_at, 10, :second)
        })

      {1, _} =
        Repo.update_all(
          from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
          set: [status: :terminated]
        )

      {:ok, released} = Issues.force_release_issue(planning, :todo)
      {:ok, planning} = Issues.checkout_issue(released, other, :ceo)

      assert {:ok, %{results: [%{type: "complete_goal"}]}} =
               AgentActions.execute(planning, other, [
                 complete_goal(goal, "#{done.identifier} is live.")
               ])
    end

    test "assigning Mission Planning to a newer CEO does not authorize completion",
         %{goal: goal, ceo: ceo, planning: planning, run: run, done: done} do
      other =
        Repo.insert!(%Cympho.Agents.Agent{
          company_id: ceo.company_id,
          name: "Backup CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "active",
          inserted_at: DateTime.add(ceo.inserted_at, 10, :second)
        })

      {:ok, released} = Issues.force_release_issue(planning, :todo)
      {:ok, planning} = Issues.checkout_issue(released, other, :ceo)
      action = complete_goal(goal, "#{done.identifier} is live.")
      body = "[owner_update] Wrapping up the goal now."

      assert {:error, :unauthorized_action} =
               AgentActions.execute(planning, other, [
                 %{"type" => "comment", "body" => body},
                 action
               ])

      assert_untouched(goal, run, planning)
      assert Issues.get_issue!(planning.id).assignee_id == other.id
      refute Enum.any?(Comments.list_comments(planning.id), &(&1.body == body))

      {:ok, released} = Issues.force_release_issue(planning, :todo)
      {:ok, planning} = Issues.checkout_issue(released, ceo, :ceo)

      assert {:ok, %{results: [%{type: "complete_goal"}]}} =
               AgentActions.execute(planning, ceo, [action])
    end
  end

  describe "parse/1" do
    test "includes complete_goal in supported_types/0 and keeps legacy batches unchanged" do
      assert "complete_goal" in Cympho.AgentActions.Parser.supported_types()

      goal_id = Ecto.UUID.generate()

      legacy_actions = [
        %{"type" => "comment", "body" => "[owner_update] Seeding next slice."},
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal_id,
          "initiatives" => [
            %{
              "title" => "Launch the referral program",
              "description" =>
                "Context: activation drops before the aha moment.\nDefinition of done: the referral flow is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
              "role" => "product_manager",
              "priority" => "high"
            }
          ]
        }
      ]

      assert {:ok, [%{"type" => "comment"}, %{"type" => "seed_mission_issues"}]} =
               parse_actions(legacy_actions)
    end

    test "accepts complete_goal alone or beside a comment" do
      goal_id = Ecto.UUID.generate()
      action = %{"type" => "complete_goal", "goal_id" => goal_id, "evidence" => "ACM-12 is live."}

      assert {:ok, [%{"type" => "complete_goal", "goal_id" => ^goal_id}]} =
               parse_actions([action])

      assert {:ok, [%{"type" => "comment"}, %{"type" => "complete_goal"}]} =
               parse_actions([%{"type" => "comment", "body" => "[owner_update] Done."}, action])

      # The action reaches the executor as it was sent, on either side of a comment,
      # and an upper-case goal id is the same id.
      comment = %{"type" => "comment", "body" => "[owner_update] Done."}
      assert {:ok, [^comment, ^action]} = parse_actions([comment, action])
      assert {:ok, [^action, ^comment]} = parse_actions([action, comment])

      upper = %{action | "goal_id" => String.upcase(goal_id)}
      assert {:ok, [^upper]} = parse_actions([upper])

      assert {:ok, [^action]} = parse_payload(action)
    end

    test "rejects more than one complete_goal, adjacent or comment-separated" do
      goal_id = Ecto.UUID.generate()
      action = %{"type" => "complete_goal", "goal_id" => goal_id, "evidence" => "ACM-12 is live."}

      assert {:error, {:complete_goal_not_alone, "complete_goal"}} =
               parse_actions([action, action])

      assert {:error, {:complete_goal_not_alone, "complete_goal"}} =
               parse_actions([
                 action,
                 %{"type" => "comment", "body" => "[owner_update] Still working."},
                 action
               ])
    end

    test "rejects complete_goal beside a seed" do
      goal_id = Ecto.UUID.generate()

      seed = %{
        "type" => "seed_mission_issues",
        "goal_id" => goal_id,
        "initiatives" => [
          %{
            "title" => "Launch the referral program",
            "description" =>
              "Context: activation drops before the aha moment.\nDefinition of done: the referral flow is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
            "role" => "product_manager",
            "priority" => "high"
          }
        ]
      }

      actions = [
        seed,
        %{"type" => "complete_goal", "goal_id" => goal_id, "evidence" => "ACM-12."}
      ]

      assert {:error, {:complete_goal_not_alone, "seed_mission_issues"}} = parse_actions(actions)
      assert {:error, {:complete_goal_not_alone, "seed_mission_issues"}} = parse_payload(actions)
    end

    test "reports an unknown companion by its original type" do
      goal_id = Ecto.UUID.generate()
      action = %{"type" => "complete_goal", "goal_id" => goal_id, "evidence" => "ACM-12 is live."}

      assert {:error, {:complete_goal_not_alone, "frobnicate"}} =
               parse_actions([action, %{"type" => "frobnicate"}])
    end

    test "preserves a validation error from an invalid comment beside complete_goal" do
      goal_id = Ecto.UUID.generate()
      action = %{"type" => "complete_goal", "goal_id" => goal_id, "evidence" => "ACM-12 is live."}

      assert {:error, {:required, "body"}} = parse_actions([action, %{"type" => "comment"}])
    end

    test "without any run, lone complete_goal parses and execution refuses with :complete_goal_no_running_run" do
      %{company: company, goal: goal, ceo: ceo} = GoalRunsFixtures.mission_company!()

      task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      {:ok, task} = Issues.checkout_issue(task, ceo, :ceo)

      assert {:ok, [action]} =
               parse_actions([
                 %{"type" => "complete_goal", "goal_id" => goal.id, "evidence" => "ACM-12."}
               ])

      assert {:error, :complete_goal_no_running_run} = AgentActions.execute(task, ceo, [action])
    end

    test "requires a goal UUID and evidence" do
      assert {:error, {:invalid_uuid, "goal_id"}} =
               parse_actions([
                 %{"type" => "complete_goal", "goal_id" => "ACM", "evidence" => "ACM-12."}
               ])

      assert {:error, {:invalid_uuid, "goal_id"}} =
               parse_actions([
                 %{
                   "type" => "complete_goal",
                   "goal_id" => "00000000-0000-0000-0000-00000000000g",
                   "evidence" => "ACM-12."
                 }
               ])

      assert {:error, {:invalid_uuid, "goal_id"}} =
               parse_actions([
                 %{
                   "type" => "complete_goal",
                   "goal_id" => "abcdefghijklmnop",
                   "evidence" => "ACM-12."
                 }
               ])

      assert {:error, {:required, "goal_id"}} =
               parse_actions([%{"type" => "complete_goal", "evidence" => "ACM-12."}])

      assert {:error, {:required, "goal_id"}} =
               parse_actions([
                 %{"type" => "complete_goal", "goal_id" => " ", "evidence" => "ACM-12."}
               ])

      assert {:error, {:required, "evidence"}} =
               parse_actions([
                 %{
                   "type" => "complete_goal",
                   "goal_id" => Ecto.UUID.generate(),
                   "evidence" => " "
                 }
               ])

      assert {:error, {:required, "evidence"}} =
               parse_actions([%{"type" => "complete_goal", "goal_id" => Ecto.UUID.generate()}])

      # Evidence is text: a number or an object never reaches the executor.
      for not_text <- [123, %{"id" => "ACM-12"}, ["ACM-12"]] do
        assert {:error, {:required, "evidence"}} =
                 parse_actions([
                   %{
                     "type" => "complete_goal",
                     "goal_id" => Ecto.UUID.generate(),
                     "evidence" => not_text
                   }
                 ])
      end
    end
  end

  defp parse_actions(actions), do: parse_payload(%{"actions" => actions})

  defp parse_payload(payload) do
    AgentActions.parse("""
    ```cympho-actions
    #{Jason.encode!(payload)}
    ```
    """)
  end

  defp complete_goal(goal, evidence) do
    %{"type" => "complete_goal", "goal_id" => goal.id, "evidence" => evidence}
  end

  defp assert_rejection_comment(issue_id, body) do
    assert Enum.any?(
             Comments.list_comments(issue_id),
             &(&1.author_type == "system" and &1.body == body)
           )
  end

  defp assert_untouched(goal, run, planning) do
    assert {:ok, %{status: "active"}} = Goals.get_company_goal(goal.company_id, goal.id)
    assert %GoalRun{status: :running, stop_reason: nil} = Repo.get!(GoalRun, run.id)
    assert Issues.get_issue!(planning.id).status == :in_progress
  end

  defp cancel_open_issues(company_id) do
    Repo.all(
      from i in Issue,
        where: i.company_id == ^company_id and i.status not in ^[:done, :cancelled]
    )
    |> Enum.each(fn issue -> {:ok, _} = Issues.transition_issue(issue, :cancelled) end)
  end
end
