defmodule Cympho.AgentActions.QuestionOptionsTest do
  @moduledoc """
  B3: an agent's question may carry 2–4 short numbered answers. The parser keeps
  them only in that shape; any other shape drops the options and keeps the
  question, so a malformed option list never rejects the action.
  """
  use Cympho.DataCase, async: true

  alias Cympho.AgentActions

  defp parse_questions(questions) do
    block = """
    ```cympho-actions
    #{Jason.encode!(%{"actions" => [%{"type" => "ask_user_questions", "questions" => questions}]})}
    ```
    """

    {:ok, [%{"questions" => parsed}]} = AgentActions.parse(block)
    parsed
  end

  @question "When a customer's card payment fails, what should happen first?"

  test "keeps 2 to 4 options with the question" do
    options = [
      "Retry automatically after 3 days",
      "Email the customer first",
      "Both: email now, retry in 3 days"
    ]

    assert [%{"question" => @question, "options" => ^options}] =
             parse_questions([%{"question" => @question, "options" => options}])

    assert [%{"options" => ["Yes", "No"]}] =
             parse_questions([%{"question" => @question, "options" => ["Yes", "No"]}])

    four = ["One", "Two", "Three", "Four"]

    assert [%{"options" => ^four}] =
             parse_questions([%{"question" => @question, "options" => four}])
  end

  test "trims each option" do
    assert [%{"options" => ["Retry", "Email first"]}] =
             parse_questions([
               %{"question" => @question, "options" => ["  Retry ", "Email first\n"]}
             ])
  end

  test "drops options outside 2 to 4 and keeps the question" do
    for options <- [[], ["Only one"], ["1", "2", "3", "4", "5"]] do
      assert [%{"question" => @question} = parsed] =
               parse_questions([%{"question" => @question, "options" => options}])

      refute Map.has_key?(parsed, "options")
    end
  end

  test "drops options with a blank, non-string or over-long answer" do
    long = String.duplicate("a", 121)

    for options <- [["Retry", "   "], ["Retry", 3], ["Retry", %{"label" => "x"}], ["Retry", long]] do
      assert [%{"question" => @question} = parsed] =
               parse_questions([%{"question" => @question, "options" => options}])

      refute Map.has_key?(parsed, "options")
    end

    assert [%{"options" => [_, at_limit]}] =
             parse_questions([
               %{"question" => @question, "options" => ["Retry", String.duplicate("a", 120)]}
             ])

    assert String.length(at_limit) == 120
  end

  test "drops a non-list options value and other unknown keys" do
    assert [parsed] =
             parse_questions([
               %{"question" => @question, "options" => "Retry or email", "label" => "x"}
             ])

    assert parsed == %{"question" => @question}
  end

  test "a question without options is unchanged" do
    assert [%{"question" => @question} = parsed] = parse_questions([%{"question" => @question}])
    refute Map.has_key?(parsed, "options")
  end
end

defmodule Cympho.AgentActions.HandsOffOwnerWaitTest do
  @moduledoc """
  Spec 1.12: on a standard goal task of a running hands-off run nothing waits
  for the owner. Ask me first tasks and work outside the goal still ask.
  """
  use Cympho.DataCase, async: false

  alias Cympho.AgentActions
  alias Cympho.AgentActions.Validation
  alias Cympho.Comments
  alias Cympho.Goals
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.IssueThreadInteractions
  alias Cympho.Issues

  @ask %{
    "type" => "ask_user_questions",
    "message" => "I need one choice before continuing.",
    "questions" => [%{"question" => "Which customer group matters first?"}]
  }

  setup do
    %{company: company, goal: goal, ceo: ceo, cto: cto} = GoalRunsFixtures.mission_company!()
    run = GoalRunsFixtures.goal_run!(company, goal)

    task =
      GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: cto.id, assigned_role: "cto"})

    {:ok, task} = Issues.checkout_issue(task, cto, :cto)

    %{company: company, goal: goal, ceo: ceo, cto: cto, run: run, task: task}
  end

  test "ask_user_questions is rejected on a standard goal task of a running run",
       %{cto: cto, task: task} do
    assert {:error, {:hands_off_owner_wait, "ask_user_questions"}} =
             AgentActions.execute(task, cto, [@ask])

    assert IssueThreadInteractions.list_interactions(task.id) == []

    reloaded = Issues.get_issue!(task.id)
    assert reloaded.status == :in_progress
    assert reloaded.assignee_id == cto.id

    assert Enum.any?(Comments.list_comments(task.id), fn comment ->
             comment.author_type == "system" and
               comment.body =~ "ask_user_questions rejected: this task is under a hands-off run"
           end)
  end

  test "request_confirmation and an owner-input block are rejected; other blocks are not",
       %{task: task} do
    assert {:error, {:hands_off_owner_wait, "request_confirmation"}} =
             Validation.ensure_work_mode_actions(task, [
               %{"type" => "request_confirmation", "message" => "Approve the plan?"}
             ])

    assert {:error, {:hands_off_owner_wait, "request_confirmation"}} =
             Validation.ensure_work_mode_actions(task, [
               %{"type" => "comment", "body" => "Asking."},
               %{"type" => "request_confirmation", "message" => "Approve?"}
             ])

    assert {:error, {:hands_off_owner_wait, "block_issue"}} =
             Validation.ensure_work_mode_actions(task, [
               %{
                 "type" => "block_issue",
                 "blocker_kind" => "owner_input_needed",
                 "reason" => "[blocked] Cause: need the owner."
               },
               %{"type" => "comment", "body" => "Note."}
             ])

    assert {:error, {:hands_off_owner_wait, "block_issue"}} =
             Validation.ensure_work_mode_actions(task, [
               %{
                 "type" => "block_issue",
                 "blocker_kind" => "owner_clarification",
                 "reason" => "[blocked] Cause: need the owner."
               }
             ])

    for kind <- ["owner_input_needed", "Owner-Input-Needed"] do
      assert {:error, {:hands_off_owner_wait, "block_issue"}} =
               Validation.ensure_work_mode_actions(task, [
                 %{
                   "type" => "block_issue",
                   "blocker_kind" => kind,
                   "reason" => "[blocked] Cause: need the owner."
                 }
               ])
    end

    assert :ok =
             Validation.ensure_work_mode_actions(task, [
               %{
                 "type" => "block_issue",
                 "blocker_kind" => "external_dep",
                 "reason" => "[blocked] Cause: vendor API is down."
               }
             ])

    assert :ok =
             Validation.ensure_work_mode_actions(task, [
               %{"type" => "block_issue", "reason" => "[blocked] Cause: vendor API is down."}
             ])
  end

  test "planning moves follow the running pointer, not the actor, and owner waits take precedence",
       %{company: company, goal: goal, cto: cto, run: run, task: task} do
    handoff = %{"type" => "handoff", "role" => "product_manager"}
    assert :ok = Validation.ensure_work_mode_actions(task, [handoff])
    assert {:ok, _} = Cympho.GoalRuns.put_planning_issue(run, task.id)

    assert {:error, {:hands_off_planning_move, "handoff"}} =
             AgentActions.execute(task, cto, [handoff])

    assert {:error, {:hands_off_planning_move, "cancel_issue"}} =
             AgentActions.execute(task, cto, [%{"type" => "cancel_issue"}])

    assert Enum.any?(Comments.list_comments(task.id), fn comment ->
             comment.author_type == "system" and
               String.starts_with?(comment.body, "`cancel_issue` rejected:")
           end)

    other = GoalRunsFixtures.goal_task!(company, goal)
    assert :ok = Validation.ensure_work_mode_actions(other, [handoff])

    for type <-
          ~w(create_issue submit_review approve_issue request_changes block_issue handoff
                   delegate escalate intervene merge_pr force_fix_pr cancel_issue swarm_worker_complete) do
      assert {:error, {:hands_off_planning_move, ^type}} =
               Validation.ensure_work_mode_actions(task, [%{"type" => type}])
    end

    for type <-
          ~w(comment attach_work_product set_pr_url seed_mission_issues spawn_agent resolve_conflict complete_goal skip_unsupported) do
      assert :ok = Validation.ensure_work_mode_actions(task, [%{"type" => type}])
    end

    for wait <- [
          @ask,
          %{"type" => "request_confirmation"},
          %{"type" => "block_issue", "blocker_kind" => "owner_clarification"}
        ] do
      type = wait["type"]

      assert {:error, {:hands_off_owner_wait, ^type}} =
               Validation.ensure_work_mode_actions(task, [handoff, wait])
    end

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    for fields <- [
          [status: :paused, paused_at: now],
          [status: :ended, stop_reason: :owner_stopped, ended_at: now]
        ] do
      {1, _} = Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: fields)
      assert :ok = Validation.ensure_work_mode_actions(task, [handoff])
    end
  end

  test "an owner-input block is rejected without blocking the standard goal task",
       %{cto: cto, task: task} do
    reason = """
    Cause: The target customer group is not specified.
    Attempted fix: Inspected the goal and task brief.
    Needs: The owner must choose the customer group.
    Current state: Implementation has not started.
    Next decision: Confirm the customer group.
    Restart packet: Continue the task with the confirmed group.
    """

    assert {:error, {:hands_off_owner_wait, "block_issue"}} =
             AgentActions.execute(task, cto, [
               %{
                 "type" => "block_issue",
                 "blocker_kind" => "owner_input_needed",
                 "reason" => reason
               }
             ])

    reloaded = Issues.get_issue!(task.id)
    assert reloaded.status == :in_progress
    assert reloaded.assignee_id == cto.id

    assert Enum.any?(Comments.list_comments(task.id), fn comment ->
             comment.author_type == "system" and
               String.starts_with?(
                 comment.body,
                 "block_issue rejected: this task is under a hands-off run"
               )
           end)
  end

  test "ask_user_questions is rejected on a CEO goal task too with guarded escalation copy",
       %{company: company, goal: goal, ceo: ceo} do
    ceo_task =
      GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

    {:ok, ceo_task} = Issues.checkout_issue(ceo_task, ceo, :ceo)

    assert {:error, {:hands_off_owner_wait, "ask_user_questions"}} =
             AgentActions.execute(ceo_task, ceo, [@ask])

    expected_body =
      "ask_user_questions rejected: this task is under a hands-off run, so no owner will answer. " <>
        "Decide from the goal and the evidence you have, or use an allowed exit; if you are not the CEO, pass the decision up to the CEO."

    assert Enum.any?(Comments.list_comments(ceo_task.id), fn comment ->
             comment.author_type == "system" and comment.body == expected_body
           end)
  end

  test "stale Ask mode cannot bypass the stored Standard task's owner-wait rejection",
       %{cto: cto, task: task} do
    {:ok, stale_ask_task} = Issues.set_work_mode(task, :ask)
    {:ok, _standard_task} = Issues.set_work_mode(stale_ask_task, :standard)

    assert :ok = Validation.ensure_work_mode_actions(stale_ask_task, [@ask])

    assert {:error, {:hands_off_owner_wait, "ask_user_questions"}} =
             AgentActions.execute(stale_ask_task, cto, [@ask])

    assert IssueThreadInteractions.list_interactions(task.id) == []

    assert Enum.any?(Comments.list_comments(task.id), fn comment ->
             comment.author_type == "system" and
               String.starts_with?(
                 comment.body,
                 "ask_user_questions rejected: this task is under a hands-off run"
               )
           end)

    reloaded = Issues.get_issue!(task.id)
    assert reloaded.work_mode == :standard
    assert reloaded.status == :in_progress
    assert reloaded.assignee_id == cto.id
  end

  test "ask_user_questions is accepted on a task outside the goal",
       %{company: company, cto: cto} do
    {:ok, outside} =
      Issues.create_issue(%{
        title: "Answer a support question #{System.unique_integer([:positive])}",
        company_id: company.id,
        status: :todo,
        assignee_id: cto.id,
        assigned_role: "cto"
      })

    {:ok, outside} = Issues.checkout_issue(outside, cto, :cto)

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(outside, cto, [@ask])
  end

  test "ask_user_questions is accepted under another goal while the run is running",
       %{company: company, goal: goal, cto: cto, run: run} do
    {:ok, other_goal} =
      Goals.create_goal(%{
        company_id: company.id,
        title: "Another goal #{System.unique_integer([:positive])}"
      })

    other_task =
      GoalRunsFixtures.goal_task!(company, other_goal, %{
        assignee_id: cto.id,
        assigned_role: "cto"
      })

    {:ok, other_task} = Issues.checkout_issue(other_task, cto, :cto)
    assert other_task.goal_id == other_goal.id
    refute other_task.goal_id == goal.id
    assert Repo.get!(GoalRun, run.id).status == :running

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(other_task, cto, [@ask])
  end

  test "ask_user_questions is accepted on an Ask me first goal task", %{cto: cto, task: task} do
    {:ok, task} = Issues.set_work_mode(task, :ask)

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(task, cto, [@ask])
  end

  test "ask_user_questions is accepted on a Plan first goal task while the run is running",
       %{cto: cto, run: run, task: task} do
    {:ok, task} = Issues.set_work_mode(task, :planning)
    assert Repo.get!(GoalRun, run.id).status == :running

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(task, cto, [@ask])
  end

  test "ask_user_questions is accepted on a standard goal task while its run is paused",
       %{cto: cto, run: run, task: task} do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {1, _} =
      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :paused, paused_at: now]
      )

    assert task.work_mode == :standard

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(task, cto, [@ask])
  end

  test "with no running run the goal task asks the owner as today",
       %{cto: cto, run: run, task: task} do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {1, _} =
      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now]
      )

    assert {:ok, %{results: [%{type: "ask_user_questions"}]}} =
             AgentActions.execute(task, cto, [@ask])
  end
end
