defmodule Cympho.AgentActions.SeedMissionIssuesTest do
  use Cympho.DataCase, async: false

  alias Cympho.AgentActions
  alias Cympho.Companies
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Orchestrator.BacklogPlanner
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake

  import Mock

  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures

  setup do
    {:ok,
     %{
       company: company,
       agents: [ceo, _cto, engineer | _],
       goal: mission_goal,
       seed_issues: _
     }} =
      Companies.create_autonomous_company(%{
        name: "Seed Co #{System.unique_integer([:positive])}",
        issue_prefix: "SED",
        engineer_count: 2
      })

    {:ok, planning_issue} = BacklogPlanner.ensure_planning_issue(company.id, ceo)

    %{
      company: company,
      ceo: ceo,
      engineer: engineer,
      mission_goal: mission_goal,
      planning_issue: planning_issue
    }
  end

  describe "seed_mission_issues" do
    test "CEO can seed initiatives under a mission goal",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => [
            %{
              "title" => "Build onboarding flow",
              "description" =>
                "Context: activation drops before the aha moment.\nDefinition of done: onboarding path is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
              "role" => "product_manager",
              "priority" => "high"
            },
            %{
              "title" => "Plan onboarding architecture",
              "description" =>
                "Context: onboarding needs a technical plan before implementation.\nDefinition of done: modules, data model, and risk list are ready for review.\nEvidence to inspect: architecture brief and implementation split.",
              "role" => "cto",
              "priority" => "high"
            }
          ]
        }
      ]

      assert {:ok, %{results: [%{type: "seed_mission_issues"} = result]}} =
               AgentActions.execute(issue, ceo, actions)

      assert result.goal_id == goal.id
      assert length(result.created) == 2
      assert result.errors == []

      created =
        result.created
        |> Enum.map(& &1.issue_id)
        |> Enum.map(&Issues.get_issue!/1)

      assert Enum.all?(created, &(&1.goal_id == goal.id))
      assert Enum.all?(created, &is_nil(&1.parent_id))

      # CEO-seeded children land in :todo assigned to CTO for spec review,
      # NOT directly into the proposed role pool. The proposed role survives
      # in monitor_state for the CTO to honor on approval.
      assert Enum.all?(created, &(&1.status == :todo))
      assert Enum.all?(created, &(&1.assigned_role == "cto"))

      assert Enum.map(created, &get_in(&1.monitor_state, ["proposed_role"])) |> Enum.sort() ==
               ["cto", "product_manager"]

      assert Enum.all?(
               created,
               &(get_in(&1.monitor_state, ["spec_review_required"]) == true)
             )

      cto = Cympho.Agents.list_agents_by_role(:cto) |> List.first()
      assert cto != nil
      assert Enum.all?(created, &(&1.assignee_id == cto.id))

      Enum.each(created, fn issue ->
        wakes = Cympho.Wakes.list_issue_wakes(issue.id)

        assert Enum.any?(wakes, fn w ->
                 w.reason == "spec_review_required" and w.status == "pending" and
                   w.agent_id == cto.id
               end)
      end)
    end

    test "CTO approving a spec-review child releases it into the proposed role pool",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      # Pull the CTO out of the company's agent list.
      cto = Cympho.Agents.list_agents_by_role(:cto) |> List.first()
      assert cto != nil

      {:ok, %{results: [%{created: [%{issue_id: child_id} | _]} | _]}} =
        AgentActions.execute(issue, ceo, [
          %{
            "type" => "seed_mission_issues",
            "goal_id" => goal.id,
            "initiatives" => [
              %{
                "title" => "Build onboarding flow",
                "description" =>
                  "Context: onboarding needs implementation after CEO prioritization.\nDefinition of done: engineering scope is ready for release into the pool.\nEvidence to inspect: spec-ready brief, acceptance criteria, and risks.",
                "role" => "engineer",
                "priority" => "high"
              }
            ]
          }
        ])

      child = Issues.get_issue!(child_id)
      assert child.status == :todo
      assert child.assigned_role == "cto"

      # CTO approves the spec.
      assert {:ok, %{results: [%{type: "approve_issue", subtype: "spec_approval"}]}} =
               AgentActions.execute(child, cto, [
                 %{
                   "type" => "approve_issue",
                   "notes" =>
                     "Acceptance criteria: onboarding flow implementation scope is clear. Evidence required: code change or work product plus delivery note. Verification required: focused onboarding smoke check. Definition of done: ready for CTO review with evidence and risk named."
                 }
               ])

      reloaded = Issues.get_issue!(child_id)

      assert reloaded.status == :todo
      assert reloaded.assigned_role == "engineer"
      refute reloaded.status == :done

      assert get_in(reloaded.monitor_state, ["spec_review_required"]) == nil
      assert get_in(reloaded.monitor_state, ["proposed_role"]) == nil
      assert get_in(reloaded.monitor_state, ["spec_approved_role_release"]) == "engineer"
      assert reloaded.description =~ "## CTO spec approval"

      assert reloaded.description =~
               "Acceptance criteria: onboarding flow implementation scope is clear."

      comments = Cympho.Comments.list_comments(child_id)

      assert Enum.any?(comments, fn c ->
               c.author_type == "agent" and
                 String.starts_with?(c.body, "[spec-approved]")
             end)
    end

    test "CTO cannot release repo-bound spec review with a thin delivery brief",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      cto = Cympho.Agents.list_agents_by_role(:cto) |> List.first()
      assert cto != nil

      {:ok, %{results: [%{created: [%{issue_id: child_id} | _]} | _]}} =
        AgentActions.execute(issue, ceo, [
          %{
            "type" => "seed_mission_issues",
            "goal_id" => goal.id,
            "initiatives" => [
              %{
                "title" => "Build checkout telemetry",
                "description" =>
                  "Context: checkout telemetry is needed for owner reporting.\nDefinition of done: telemetry scope is ready for CTO spec review.\nEvidence to inspect: metric list and business risk.",
                "role" => "engineer",
                "priority" => "high"
              }
            ]
          }
        ])

      child = Issues.get_issue!(child_id)

      assert {:error,
              {:spec_review_delivery_brief_too_thin, :engineer, next_prompt, missing, scaffold}} =
               AgentActions.execute(child, cto, [
                 %{
                   "type" => "approve_issue",
                   "notes" => "Spec is clear; releasing to engineering."
                 }
               ])

      assert next_prompt =~ "Acceptance criteria"
      assert "Acceptance criteria" in missing
      assert scaffold =~ "Delivery goal: Build checkout telemetry"

      reloaded = Issues.get_issue!(child_id)
      assert reloaded.status == :todo
      assert reloaded.assigned_role == "cto"
      assert get_in(reloaded.monitor_state, ["spec_review_required"]) == true

      comments = Cympho.Comments.list_comments(child_id)

      assert Enum.any?(comments, fn comment ->
               comment.author_type == "system" and
                 String.contains?(comment.body, "approve_issue rejected") and
                 String.contains?(comment.body, "release brief is too thin") and
                 String.contains?(comment.body, "Repair scaffold")
             end)
    end

    test "rejects thin initiative briefs before seeding mission backlog",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => [
            %{
              "title" => "Build something valuable",
              "role" => "engineer",
              "priority" => "high"
            }
          ]
        }
      ]

      assert {:error,
              {:mission_initiative_too_thin, "Build something valuable", next_prompt, missing,
               scaffold}} = AgentActions.execute(issue, ceo, actions)

      assert next_prompt =~ "Context"
      assert "Context" in missing
      assert scaffold =~ "Goal: Build something valuable"
      assert scaffold =~ "Definition of done:"

      comments = Cympho.Comments.list_comments(issue.id)

      assert Enum.any?(comments, fn comment ->
               comment.author_type == "system" and
                 String.contains?(comment.body, "seed_mission_issues rejected") and
                 String.contains?(comment.body, "Build something valuable") and
                 String.contains?(comment.body, "Repair scaffold")
             end)

      refute Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^goal.id and i.title == "Build something valuable"
             )
    end

    test "rejects when emitter is not a CEO",
         %{engineer: engineer, mission_goal: goal, planning_issue: issue} do
      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => [
            %{"title" => "Sneaky", "role" => "engineer"}
          ]
        }
      ]

      # Engineer is the wrong role for this issue (planning is CEO-owned)
      # and also unauthorized for seed_mission_issues. The execute path
      # checks authorize_action before unresolved_current_issue?.
      assert {:error, _reason} = AgentActions.execute(issue, engineer, actions)

      # No initiative issues created.
      refute Repo.exists?(from i in Issue, where: i.goal_id == ^goal.id and i.title == "Sneaky")
    end

    test "rejects when goal is not a mission",
         %{ceo: ceo, mission_goal: mission, planning_issue: issue} do
      {:ok, initiative} =
        Cympho.Goals.create_goal(%{
          title: "Not a mission",
          parent_id: mission.id,
          company_id: mission.company_id,
          project_id: mission.project_id,
          goal_type: :initiative
        })

      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => initiative.id,
          "initiatives" => [%{"title" => "X", "role" => "engineer"}]
        }
      ]

      assert {:error, {:goal_not_mission, :initiative}} =
               AgentActions.execute(issue, ceo, actions)
    end

    test "rejects empty initiatives list", %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => []
        }
      ]

      assert {:error, :missing_initiatives} =
               AgentActions.execute(issue, ceo, actions)
    end

    test "rejects too many initiatives",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      initiatives =
        for n <- 1..15 do
          %{"title" => "Initiative #{n}", "role" => "engineer"}
        end

      actions = [
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => initiatives
        }
      ]

      assert {:error, {:too_many_initiatives, 8}} =
               AgentActions.execute(issue, ceo, actions)
    end

    test "a goal id that is not a goal of this company is a rejection, not a crash",
         %{ceo: ceo, planning_issue: issue} do
      {:ok, %{goal: foreign_goal}} =
        Companies.create_autonomous_company(%{
          name: "Foreign Co #{System.unique_integer([:positive])}",
          issue_prefix: "FRN",
          engineer_count: 1
        })

      for goal_id <- ["not-a-uuid", foreign_goal.id, Ecto.UUID.generate()] do
        assert {:error, {:goal_not_found, ^goal_id}} =
                 AgentActions.execute(issue, ceo, [
                   %{
                     "type" => "seed_mission_issues",
                     "goal_id" => goal_id,
                     "initiatives" => [
                       %{
                         "title" => "Build onboarding flow",
                         "description" =>
                           "Context: activation drops before the aha moment.\nDefinition of done: onboarding path is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
                         "role" => "product_manager",
                         "priority" => "high"
                       }
                     ]
                   }
                 ])
      end

      assert AgentActions.retriable_contract_error?({:goal_not_found, "not-a-uuid"})

      assert Enum.any?(Cympho.Comments.list_comments(issue.id), fn comment ->
               comment.author_type == "system" and
                 comment.body =~ "seed_mission_issues rejected: goal_id \"not-a-uuid\""
             end)

      refute Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^foreign_goal.id and i.title == "Build onboarding flow"
             )
    end
  end

  describe "seed under a hands-off run" do
    @describetag :capture_log

    setup do
      %{company: company, goal: goal, ceo: ceo} = GoalRunsFixtures.mission_company!()

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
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

      %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning}
    end

    test "a seed with a new initiative parks the planning task and counts one cycle",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      historical =
        GoalRunsFixtures.goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: DateTime.add(run.started_at, -7_200, :second),
          ended_at: DateTime.add(run.started_at, -3_600, :second),
          acknowledged_at: DateTime.add(run.started_at, -3_600, :second),
          cycle_count: 4,
          zero_progress_cycles: 2
        })

      existing = GoalRunsFixtures.goal_task!(company, goal, %{title: "Existing initiative"})
      duplicate_seed = run_seed_action(goal.id, existing.title)
      new_seed = run_seed_action(goal.id, "Launch the referral program")

      mixed_seed =
        Map.put(new_seed, "initiatives", duplicate_seed["initiatives"] ++ new_seed["initiatives"])

      assert {:ok, %{issue: final, results: [%{type: "seed_mission_issues"} = result]}} =
               AgentActions.execute(planning, ceo, [mixed_seed])

      assert [%{issue_id: existing_id, duplicate: true}, fresh] = result.created
      assert existing_id == existing.id
      refute fresh[:duplicate] == true
      assert Issues.get_issue!(fresh.issue_id).title == "Launch the referral program"
      assert result.run_seed == true
      assert final.status == :blocked

      parked = Issues.get_issue!(planning.id)
      assert parked.status == :blocked
      assert parked.monitor_state["decomposition_parked"] == true
      assert parked.monitor_state["decomposition_owner_id"] == ceo.id
      assert is_nil(parked.assignee_id)
      assert is_nil(parked.checkout_run_id)
      assert is_nil(parked.checked_out_at)

      refute Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               String.starts_with?(comment.body, "Nothing new was seeded:")
             end)

      assert Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "agent" and
                 String.contains?(
                   comment.body,
                   "Next decision: read the seeded tasks' evidence, then seed further work or complete the goal."
                 )
             end)

      run = Repo.get!(GoalRun, run.id)
      assert run.cycle_count == 1
      assert run.zero_progress_cycles == 0
      assert Repo.get!(GoalRun, historical.id) == historical
    end

    test "only a productive run seed changes the next decision in the parking note",
         %{
           run_planning: planning,
           run_goal: goal,
           run_ceo: ceo,
           planning_issue: legacy,
           ceo: legacy_ceo
         } do
      assert {:ok, %{issue: %{status: :blocked}}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Verify referral evidence")
               ])

      {:ok, legacy} = Issues.checkout_issue(legacy, legacy_ceo, :ceo)

      assert {:ok, %{issue: %{status: :blocked}, results: [%{identifier: child_ref}]}} =
               AgentActions.execute(legacy, legacy_ceo, [
                 %{
                   "type" => "create_issue",
                   "role" => "product_manager",
                   "title" => "Inspect referral evidence",
                   "description" => "Read the referral evidence."
                 }
               ])

      for {task, actor, label, decision} <- [
            {planning, ceo, "delegated issue",
             "read the seeded tasks' evidence, then seed further work or complete the goal."},
            {legacy, legacy_ceo, child_ref,
             "inspect the delegated issue evidence and approve, request changes, or split follow-up work."}
          ] do
        expected =
          "[blocked] Waiting for delegated work: #{label}. " <>
            "Attempted fix: decomposed the work into issue(s) above. " <>
            "Needs: delegated evidence, verification notes, and remaining risk from the child owner. " <>
            "Current state: parent is paused while delegated work runs. " <>
            "Next decision: #{decision} " <>
            "Restart packet: read the delegated issue(s), their latest delivery comments, work products, and verification before deciding."

        assert Enum.any?(Cympho.Comments.list_comments(task.id), fn c ->
                 c.author_type == "agent" and c.author_id == actor.id and c.body == expected
               end)
      end
    end

    test "a counted seed is refused when no CEO is eligible",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      Repo.update_all(
        from(a in Cympho.Agents.Agent,
          where: a.company_id == ^company.id and a.role == :ceo
        ),
        set: [status: :pending_approval]
      )

      assert {:error, :unauthorized_action} =
               AgentActions.execute(
                 planning,
                 ceo,
                 [run_seed_action(goal.id, "Launch the referral program")]
               )
    end

    test "only the selected CEO can seed on the run's planning task",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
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
      title = "Launch the referral program"
      action = run_seed_action(goal.id, title)
      :ok = Issues.subscribe(company.id)

      assert {:error, :unauthorized_action} =
               AgentActions.execute(planning, other, [action])

      refute_received {:issue_created, %Issue{title: ^title}}
      refute Repo.exists?(from i in Issue, where: i.goal_id == ^goal.id and i.title == ^title)
      unchanged = Repo.get!(GoalRun, run.id)
      assert unchanged.cycle_count == run.cycle_count
      assert unchanged.zero_progress_cycles == run.zero_progress_cycles

      {:ok, released} = Issues.force_release_issue(planning, :todo)
      {:ok, planning} = Issues.checkout_issue(released, ceo, :ceo)

      assert {:ok, %{results: [%{run_seed: true}]}} =
               AgentActions.execute(planning, ceo, [action])

      ordinary =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: other.id, assigned_role: "ceo"})

      {:ok, ordinary} = Issues.checkout_issue(ordinary, other, :ceo)

      assert {:ok, %{results: [%{created: [_]} = result]}} =
               AgentActions.execute(ordinary, other, [
                 run_seed_action(goal.id, "Plan the subscription launch")
               ])

      refute Map.has_key?(result, :run_seed)
      updated = Repo.get!(GoalRun, run.id)
      assert updated.cycle_count == run.cycle_count + 1
      assert updated.zero_progress_cycles == 0
    end

    test "an all-duplicate seed does not park, counts a zero-progress cycle and says so",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      GoalRunsFixtures.goal_task!(company, goal, %{title: "Launch the referral program"})

      assert {:ok, %{issue: final, results: [%{created: [%{duplicate: true}]} = result]}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      assert result.run_seed == true
      assert final.status == :in_progress

      run = Repo.get!(GoalRun, run.id)
      assert run.cycle_count == 0
      assert run.zero_progress_cycles == 1

      assert Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "system" and
                 comment.body ==
                   "Nothing new was seeded: every initiative already exists under this goal. Propose new work, or complete the goal."
             end)
    end

    test "handoff is refused alone and on either side of a seed; a hire can accompany a seed",
         %{run_planning: planning, run_goal: goal, run_ceo: ceo, run: run, planning_issue: legacy} do
      seed = run_seed_action(goal.id, "Check the planning boundary")
      handoff = %{"type" => "handoff", "role" => "cto"}
      assert :ok = Cympho.AgentActions.Validation.ensure_work_mode_actions(legacy, [handoff])

      expected =
        "`handoff` rejected: this is the hands-off run's Mission Planning task. End the turn with `seed_mission_issues` or `complete_goal`; only `comment` may go with `complete_goal`."

      for batch <- [[seed, handoff], [handoff, seed], [handoff]] do
        before = Cympho.Comments.list_comments(planning.id)

        assert {:error, {:hands_off_planning_move, "handoff"} = reason} =
                 AgentActions.execute(planning, ceo, batch)

        assert AgentActions.retriable_contract_error?(reason)

        assert [%{author_type: "system", body: ^expected}] =
                 Cympho.Comments.list_comments(planning.id) -- before

        latest = Issues.get_issue!(planning.id)
        assert latest.status == :in_progress and latest.assignee_id == ceo.id
        assert %{cycle_count: 0, zero_progress_cycles: 0} = Repo.get!(GoalRun, run.id)

        refute Repo.exists?(
                 from i in Issue,
                   where: i.goal_id == ^goal.id and i.title == "Check the planning boundary"
               )
      end

      approval = Ecto.UUID.generate()
      hire = %{"type" => "spawn_agent", "name" => "Planning Marketer", "role" => "marketer"}

      with_mock Cympho.Agents, [:passthrough],
        spawn_agent: fn _attrs, _parent -> {:error, :pending_board_approval, approval} end do
        assert {:ok,
                %{
                  issue: %{status: :blocked},
                  results: [
                    %{type: "spawn_agent", pending_approval: true, approval_id: ^approval},
                    %{type: "seed_mission_issues", run_seed: true}
                  ]
                }} =
                 AgentActions.execute(planning, ceo, [hire, seed])
      end

      assert Repo.get!(GoalRun, run.id).cycle_count == 1
    end

    test "a seed from another task under the running run neither parks nor counts",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      {:ok, _released} = Issues.force_release_issue(planning, :blocked)

      task =
        GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})

      {:ok, task} = Issues.checkout_issue(task, ceo, :ceo)

      assert {:ok, %{issue: final, results: [result]}} =
               AgentActions.execute(task, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      refute Map.has_key?(result, :run_seed)
      assert final.status == :in_progress

      run = Repo.get!(GoalRun, run.id)
      assert run.cycle_count == 0
      assert run.zero_progress_cycles == 0
    end

    test "a done planning task cannot seed while still pointed to",
         %{run_goal: goal, run_ceo: ceo, run_planning: planning} do
      {:ok, _done} = Issues.transition_issue(planning, :done)

      assert {:error, :seed_planning_task_closed_or_replaced} =
               AgentActions.execute(
                 planning,
                 ceo,
                 [run_seed_action(goal.id, "Launch the referral program")]
               )
    end

    test "a closed or replaced planning task cannot seed, but its replacement can",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      {:ok, _closed} = Issues.transition_issue(planning, :cancelled)

      replacement =
        GoalRunsFixtures.goal_task!(company, goal, %{
          title: "Mission Planning",
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      title = "Launch the referral program"
      action = run_seed_action(goal.id, title)
      :ok = Issues.subscribe(company.id)

      assert_refused = fn source ->
        before = Cympho.Comments.list_comments(source.id)

        assert {:error, :seed_planning_task_closed_or_replaced} =
                 AgentActions.execute(source, ceo, [action])

        refute_received {:issue_created, %Issue{title: ^title}}
        refute Repo.exists?(from i in Issue, where: i.goal_id == ^goal.id and i.title == ^title)
        unchanged = Repo.get!(GoalRun, run.id)
        assert unchanged.cycle_count == run.cycle_count
        assert unchanged.zero_progress_cycles == run.zero_progress_cycles

        expected =
          "seed_mission_issues rejected: this Mission Planning task was closed or replaced. Planning continues on the run's current planning task."

        assert [%{author_type: "system", body: ^expected}] =
                 Cympho.Comments.list_comments(source.id) -- before
      end

      assert_refused.(planning)

      thin = put_in(action, ["initiatives", Access.at(0), "description"], "thin")

      assert {:error, :seed_planning_task_closed_or_replaced} =
               AgentActions.execute(planning, ceo, [thin])

      assert_refused.(replacement)
      {:ok, _updated} = Cympho.GoalRuns.put_planning_issue(run, replacement.id)
      assert_refused.(planning)
      assert AgentActions.retriable_contract_error?(:seed_planning_task_closed_or_replaced)

      {:ok, replacement} = Issues.checkout_issue(replacement, ceo, :ceo)

      assert {:ok, %{results: [%{run_seed: true, created: [%{issue_id: id}]}]}} =
               AgentActions.execute(replacement, ceo, [action])

      assert Issues.get_issue!(id).title == title
      updated = Repo.get!(GoalRun, run.id)
      assert updated.planning_issue_id == replacement.id
      assert updated.cycle_count == run.cycle_count + 1
      assert updated.zero_progress_cycles == 0
    end

    test "a seed from the run's planning task into another mission goal neither parks nor counts",
         %{run_company: company, run_ceo: ceo, run: run, run_planning: planning} do
      {:ok, other_goal} =
        Cympho.Goals.create_goal(%{title: "Second mission without run", company_id: company.id})

      assert {:ok, %{issue: final, results: [result]}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(other_goal.id, "Expand second mission")
               ])

      refute Map.has_key?(result, :run_seed)
      assert final.status == :in_progress

      run = Repo.get!(GoalRun, run.id)
      assert run.cycle_count == 0
      assert run.zero_progress_cycles == 0

      assert Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^other_goal.id and i.title == "Expand second mission"
             )

      # A paused run in this company must not fence off the other goal either.
      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :paused, paused_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

      assert {:ok, %{results: [%{created: [%{duplicate: true}]}]}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(other_goal.id, "Expand second mission")
               ])
    end

    test "a seed under a goal whose run is paused or ended is refused",
         %{run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :paused, paused_at: now]
      )

      assert {:error, {:seed_goal_run_not_running, :paused}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      assert Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "system" and
                 comment.body ==
                   "seed_mission_issues rejected: this goal's hands-off run is paused, so no new work can be seeded under it. Resume this run to seed again."
             end)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now]
      )

      assert {:error, {:seed_goal_run_not_running, :ended}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      assert Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "system" and
                 comment.body ==
                   "seed_mission_issues rejected: this goal's hands-off run has ended, so no new work can be seeded under it. Start a new run to seed again."
             end)

      refute Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^goal.id and i.title == "Launch the referral program"
             )
    end

    test "a seed under a goal whose ended run is already acknowledged is still refused",
         %{run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now, acknowledged_at: now]
      )

      assert {:error, {:seed_goal_run_not_running, :ended}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      assert Enum.any?(Cympho.Comments.list_comments(planning.id), fn comment ->
               comment.author_type == "system" and
                 comment.body ==
                   "seed_mission_issues rejected: this goal's hands-off run has ended, so no new work can be seeded under it. Start a new run to seed again."
             end)

      refute Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^goal.id and i.title == "Launch the referral program"
             )
    end

    test "a record_seed failure rolls back created initiatives and keeps planning active",
         %{run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      with_mock Cympho.GoalRuns, [:passthrough],
        record_seed: fn _run, _new_task? -> {:error, :not_running} end do
        assert {:error, :not_running} =
                 AgentActions.execute(planning, ceo, [
                   run_seed_action(goal.id, "Rolled back initiative")
                 ])
      end

      refute Repo.exists?(
               from i in Issue,
                 where: i.goal_id == ^goal.id and i.title == "Rolled back initiative"
             )

      assert Issues.get_issue!(planning.id).status == :in_progress
      run = Repo.get!(GoalRun, run.id)
      assert run.cycle_count == 0
      assert run.zero_progress_cycles == 0
    end

    test "a failed planning park rolls back the seed and cycle without changing ownership",
         %{run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      parent = self()
      planning_id = planning.id

      with_mock Issues, [:passthrough],
        update_issue: fn issue, attrs ->
          if issue.id == planning_id and attrs[:status] == :blocked and
               get_in(attrs, [:monitor_state, "decomposition_parked"]) == true do
            send(parent, {:parking_update_rejected, issue.id})

            changeset =
              issue
              |> Issue.changeset(attrs)
              |> Ecto.Changeset.optimistic_lock(:lock_version)
              |> Ecto.Changeset.add_error(
                :lock_version,
                "is stale (concurrent modification)",
                stale: true
              )

            {:error, changeset}
          else
            passthrough([issue, attrs])
          end
        end do
        result =
          AgentActions.execute(planning, ceo, [
            run_seed_action(goal.id, "Initiative rolled back after failed park")
          ])

        assert_receive {:parking_update_rejected, ^planning_id}
        assert {:error, :seed_planning_issue_not_parked} = result
      end

      refute Repo.exists?(
               from i in Issue,
                 where:
                   i.goal_id == ^goal.id and
                     i.title == "Initiative rolled back after failed park"
             )

      unchanged_fields = [
        :status,
        :assignee_id,
        :checkout_run_id,
        :checked_out_at,
        :monitor_state,
        :lock_version
      ]

      assert Map.take(Issues.get_issue!(planning.id), unchanged_fields) ==
               Map.take(planning, unchanged_fields)

      reloaded_run = Repo.get!(GoalRun, run.id)
      assert reloaded_run.cycle_count == run.cycle_count
      assert reloaded_run.zero_progress_cycles == run.zero_progress_cycles
    end

    test "a park that leaves any part of the parked state unset rolls the seed back",
         %{run_goal: goal, run_ceo: ceo, run: run, run_planning: planning} do
      # Give the checkout a run, so a park that keeps `checkout_run_id` shows.
      checkout_run = GoalRunsFixtures.agent_run!(ceo, planning)

      Repo.update_all(from(i in Issue, where: i.id == ^planning.id),
        set: [checkout_run_id: checkout_run.id]
      )

      planning = Issues.get_issue!(planning.id)

      incomplete_parks = [
        still_assigned: &Map.put(&1, :assignee_id, ceo.id),
        checkout_run_kept: &Map.delete(&1, :checkout_run_id),
        checkout_time_kept: &Map.delete(&1, :checked_out_at),
        no_parked_marker:
          &Map.update!(&1, :monitor_state, fn state ->
            Map.delete(state, "decomposition_parked")
          end),
        other_owner:
          &Map.update!(&1, :monitor_state, fn state ->
            Map.put(state, "decomposition_owner_id", Ecto.UUID.generate())
          end)
      ]

      for {name, spoil} <- incomplete_parks do
        with_mock Issues, [:passthrough],
          update_issue: fn issue, attrs ->
            if issue.id == planning.id and attrs[:status] == :blocked do
              passthrough([issue, spoil.(attrs)])
            else
              passthrough([issue, attrs])
            end
          end do
          assert {:error, :seed_planning_issue_not_parked} ==
                   AgentActions.execute(planning, ceo, [
                     run_seed_action(goal.id, "Partially parked")
                   ]),
                 "a park spoiled by #{name} was accepted"
        end

        assert Issues.get_issue!(planning.id).status == :in_progress
        assert Repo.get!(GoalRun, run.id).cycle_count == 0

        refute Repo.exists?(
                 from i in Issue, where: i.goal_id == ^goal.id and i.title == "Partially parked"
               )
      end
    end

    test "the seed insert does not select a governance-terminated CTO",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      assert [cto] = Cympho.Agents.list_agents_by_role(:cto, company.id)

      cto
      |> Ecto.Changeset.change(status: :idle, governance_status: "terminated")
      |> Repo.update!()

      assert {:ok, %{results: [%{created: [%{issue_id: created_id}]}]}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Needs an eligible CTO")
               ])

      assert is_nil(Issues.get_issue!(created_id).assignee_id)
    end

    test "the seed insert still selects a CTO that is busy, not only an idle one",
         %{run_company: company, run_goal: goal, run_ceo: ceo, run_planning: planning} do
      assert [cto] = Cympho.Agents.list_agents_by_role(:cto, company.id)
      cto |> Ecto.Changeset.change(status: :running) |> Repo.update!()

      assert {:ok, %{results: [%{created: [%{issue_id: created_id}]}]}} =
               AgentActions.execute(planning, ceo, [
                 run_seed_action(goal.id, "Goes to the busy CTO")
               ])

      assert Issues.get_issue!(created_id).assignee_id == cto.id
    end

    test "run and no-run seeds leave work unassigned when the only CTO is status-terminated",
         context do
      for {company, goal, ceo, planning} <- [
            {context.run_company, context.run_goal, context.run_ceo, context.run_planning},
            {context.company, context.mission_goal, context.ceo, context.planning_issue}
          ] do
        assert [cto] = Cympho.Agents.list_agents_by_role(:cto, company.id)

        cto
        |> Ecto.Changeset.change(status: :terminated, governance_status: "active")
        |> Repo.update!()

        assert {:ok, %{results: [%{created: [%{issue_id: created_id}]}]}} =
                 AgentActions.execute(planning, ceo, [
                   run_seed_action(goal.id, "Initiative without an eligible CTO")
                 ])

        created = Issues.get_issue!(created_id)
        assert is_nil(created.assignee_id)
        assert created.status == :todo
        assert created.assigned_role == "cto"
        assert created.monitor_state["spec_review_required"] == true
        assert created.monitor_state["proposed_role"] == "product_manager"
        assert created.monitor_state["seeded_by_agent_id"] == ceo.id
        assert created.monitor_state["seeded_via"] == "seed_mission_issues"
      end
    end

    test "with no run the planning task is not parked, as today",
         %{ceo: ceo, mission_goal: goal, planning_issue: issue} do
      {:ok, issue} = Issues.checkout_issue(issue, ceo, :ceo)

      assert {:ok, %{issue: final, results: [result]}} =
               AgentActions.execute(issue, ceo, [
                 run_seed_action(goal.id, "Launch the referral program")
               ])

      refute Map.has_key?(result, :run_seed)
      assert final.status == :in_progress
    end
  end

  describe "Wakes.wake_for_mission_idle/3" do
    test "enqueues a mission_idle wake referencing the planning issue",
         %{ceo: ceo, planning_issue: issue, company: company} do
      assert {:ok, %AgentWake{} = wake} =
               Wakes.wake_for_mission_idle(ceo.id, issue.id, %{
                 "company_id" => company.id
               })

      assert wake.reason == "mission_idle"
      assert wake.agent_id == ceo.id
      assert wake.issue_id == issue.id
      assert wake.metadata["company_id"] == company.id
    end
  end

  defp run_seed_action(goal_id, title) do
    %{
      "type" => "seed_mission_issues",
      "goal_id" => goal_id,
      "initiatives" => [
        %{
          "title" => title,
          "description" =>
            "Context: activation drops before the aha moment.\nDefinition of done: the referral flow is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
          "role" => "product_manager",
          "priority" => "high"
        }
      ]
    }
  end
end
