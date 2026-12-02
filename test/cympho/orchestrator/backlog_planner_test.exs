defmodule Cympho.Orchestrator.BacklogPlannerTest do
  use Cympho.DataCase, async: false

  alias Cympho.Companies
  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.Orchestrator.BacklogPlanner
  alias Cympho.Wakes.AgentWake
  import Ecto.Query
  import Mock

  alias Cympho.AdapterSessions
  alias Cympho.Agents
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Wakes

  setup do
    {:ok,
     %{
       company: company,
       agents: [ceo | _],
       goal: goal
     }} =
      Companies.create_autonomous_company(%{
        name: "Planner Co #{System.unique_integer([:positive])}",
        issue_prefix: "PLN",
        engineer_count: 1
      })

    %{company: company, ceo: ceo, goal: goal}
  end

  describe "plan_one_company/2" do
    test "wakes the CEO when company has no in-flight issues but a live mission",
         %{company: company, ceo: ceo, goal: goal} do
      # The seed issues from create_autonomous_company are in :backlog/:todo —
      # which the planner counts as "in flight." Cancel them so we exercise
      # the idle path.
      cancel_all_issues(company.id)

      # Goal must be a mission (top-level). create_autonomous_company sets
      # parent_id=nil, which the changeset auto-promotes to :mission.
      assert goal.goal_type == :mission

      assert %{checked: 1, waked: 1} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      [wake] = pending_wakes(ceo.id, "mission_idle")
      assert wake.reason == "mission_idle"
      assert wake.metadata["company_id"] == company.id
    end

    test "skips when an issue is in flight", %{company: company} do
      assert %{checked: 1, skipped_busy: 1} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    end

    test "skips when no active mission exists", %{company: company, goal: goal} do
      cancel_all_issues(company.id)
      {:ok, _} = Goals.update_goal(goal, %{status: "cancelled"})

      assert %{checked: 1, skipped_no_mission: 1} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    end

    test "respects cooldown — second call within window is a cooldown skip",
         %{company: company, ceo: ceo} do
      cancel_all_issues(company.id)

      assert %{checked: 1, waked: 1} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 60_000)

      first = pending_wakes(ceo.id, "mission_idle") |> length()
      assert first == 1

      # Cooldown is 1 minute; immediate retry must not enqueue another wake and must report skipped_cooldown.
      result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 60_000)
      assert %{checked: 1, skipped_cooldown: 1} = result
      refute Map.has_key?(result, :waked)

      second = pending_wakes(ceo.id, "mission_idle") |> length()
      assert second == 1
    end

    test "records errors and does not count as waked when enqueue fails",
         %{company: company, ceo: ceo} do
      cancel_all_issues(company.id)

      unless Process.whereis(Cympho.OrchestratorRegistry) do
        start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
      end

      # Seed the planning issue in progress with an active fake orchestrator
      {:ok, issue} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      {:ok, _in_progress} = Issues.update_issue(issue, %{status: :in_progress})

      test_pid = self()

      holder =
        spawn(fn ->
          Registry.register(Cympho.OrchestratorRegistry, issue.id, nil)
          send(test_pid, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered, 1_000

      # When ensure_planning_issue fails with :planning_issue_in_use, plan_one_company must report error
      result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      assert %{checked: 1, errors: 1, error: :planning_issue_in_use} = result
      refute Map.has_key?(result, :waked)

      Process.exit(holder, :kill)
      wait_until_unregistered(issue.id)
    end

    test "a company with no run returns exactly today's counters",
         %{company: company, ceo: ceo} do
      cancel_all_issues(company.id)

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, waked: 1}

      {:ok, planning} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      assert is_nil(planning.goal_id)

      assert [wake] = pending_wakes(ceo.id, "mission_idle")
      assert wake.issue_id == planning.id
    end
  end

  describe "sweep_companies/1" do
    test "aggregates successful wakes, cooldown skips, and errors",
         %{company: company} do
      cancel_all_issues(company.id)

      # First sweep enqueues 1 wake
      counters = BacklogPlanner.sweep_companies(company_ids: [company.id], cooldown_ms: 60_000)
      assert counters.waked == 1
      assert counters.skipped_cooldown == 0
      assert counters.errors == 0

      # Second sweep within cooldown counts as skipped_cooldown
      counters2 = BacklogPlanner.sweep_companies(company_ids: [company.id], cooldown_ms: 60_000)
      assert counters2.waked == 0
      assert counters2.skipped_cooldown == 1
      assert counters2.errors == 0
    end
  end

  describe "ensure_planning_issue/2" do
    test "creates and re-uses a singleton planning issue per company",
         %{company: company, ceo: ceo} do
      {:ok, first} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      {:ok, second} = BacklogPlanner.ensure_planning_issue(company.id, ceo)

      assert first.id == second.id
      assert first.origin_type == "backlog_planner"
      assert first.assigned_role == "ceo"
    end

    test "resets a planning issue stuck in :in_progress back to :todo",
         %{company: company, ceo: ceo} do
      {:ok, issue} = BacklogPlanner.ensure_planning_issue(company.id, ceo)

      # Simulate the orchestrator having checked it out and then crashed —
      # the next ensure call must clean it up.
      {:ok, _stuck} = Issues.update_issue(issue, %{status: :in_progress})

      {:ok, reset} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      assert reset.id == issue.id
      assert reset.status == :todo
      assert reset.assignee_id == ceo.id
    end

    test "does not yank a planning issue out from under a live orchestrator",
         %{company: company, ceo: ceo} do
      unless Process.whereis(Cympho.OrchestratorRegistry) do
        start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
      end

      {:ok, issue} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      {:ok, in_progress} = Issues.update_issue(issue, %{status: :in_progress})

      # Register a fake live orchestrator for the planning issue.
      test_pid = self()

      holder =
        spawn(fn ->
          Registry.register(Cympho.OrchestratorRegistry, issue.id, nil)
          send(test_pid, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered, 1_000

      # Releasing now would double-dispatch the CEO's active session.
      assert {:error, :planning_issue_in_use} =
               BacklogPlanner.ensure_planning_issue(company.id, ceo)

      assert Issues.get_issue!(issue.id).status == :in_progress

      Process.exit(holder, :kill)
      wait_until_unregistered(issue.id)

      # Once the session is gone the reset works again.
      {:ok, reset} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      assert reset.id == in_progress.id
      assert reset.status == :todo
    end
  end

  describe "plan_one_company/2 — hands-off run" do
    # These tests need a company with an owner and a run. The keys below
    # replace the module setup's company, CEO and goal.
    setup do
      fixture = GoalRunsFixtures.mission_company!()
      cancel_all_issues(fixture.company.id)
      Map.take(fixture, [:company, :goal, :ceo, :user, :project])
    end

    test "a running run plans only its own goal, on a planning task that carries the goal id",
         %{company: company, goal: goal, ceo: ceo, project: project} do
      {:ok, second} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      assert second.goal_type == :mission
      _other_work = GoalRunsFixtures.goal_task!(company, second)
      run = GoalRunsFixtures.goal_run!(company, goal)

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, waked: 1}

      %GoalRun{planning_issue_id: planning_id} = Repo.get!(GoalRun, run.id)
      planning = Issues.get_issue!(planning_id)
      assert planning.goal_id == goal.id
      assert planning.title == "Mission Planning"
      assert planning.priority == :high
      assert planning.project_id == project.id
      assert planning.origin_type == "backlog_planner"
      assert planning.origin_id == company.id
      assert planning.assignee_id == ceo.id
      assert planning.assigned_role == "ceo"
      assert planning.status == :todo

      assert [wake] = pending_wakes(ceo.id, "mission_idle")
      assert wake.issue_id == planning_id
      assert wake.metadata["goal_run_id"] == run.id
      assert wake.metadata["company_id"] == company.id
      assert is_binary(wake.metadata["swept_at"])

      refute Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where:
                   i.company_id == ^company.id and i.origin_type == "backlog_planner" and
                     is_nil(i.goal_id)
             )
    end

    test "busy means moving work under the run's goal; the planning task does not count",
         %{company: company, goal: goal} do
      GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      for status <- [:todo, :in_progress, :in_review] do
        task = GoalRunsFixtures.goal_task!(company, goal, %{status: status})

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, skipped_busy: 1}

        {:ok, _} = Issues.transition_issue(task, :cancelled)
      end

      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    end

    test "a blocked goal task counts as busy only with a pending resume wake",
         %{company: company, goal: goal, ceo: ceo} do
      GoalRunsFixtures.goal_run!(company, goal)

      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{status: :blocked, assignee_id: ceo.id})

      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      # The previous mission_idle wake is pending, but is not a resume wake.
      assert [planning_wake] = pending_wakes(ceo.id, "mission_idle")
      assert planning_wake.issue_id != blocked.id
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      other = GoalRunsFixtures.goal_task!(company, goal, %{status: :backlog})

      for reason <- ["issue_children_completed", "escalation_from_subordinate"] do
        {:ok, _other_wake} =
          Wakes.do_wake_agent(ceo.id, other.id, reason, "system", nil, %{})

        assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

        # Same issue and pending, but the wrong reason must not count either.
        {:ok, _comment_wake} =
          Wakes.do_wake_agent(ceo.id, blocked.id, "issue_commented", "system", nil, %{})

        assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

        {:ok, resume_wake} =
          Wakes.do_wake_agent(ceo.id, blocked.id, reason, "system", nil, %{})

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, skipped_busy: 1}

        resume_wake
        |> AgentWake.changeset(%{
          status: "consumed",
          consumed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.update!()

        assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      end
    end

    test "a previous assignee's resume wake does not make a blocked goal task count as moving",
         %{company: company, goal: goal, ceo: ceo} do
      GoalRunsFixtures.goal_run!(company, goal)

      {:ok, other} =
        Agents.create_agent(%{name: "Other engineer", role: "engineer", company_id: company.id})

      blocked =
        GoalRunsFixtures.goal_task!(company, goal, %{status: :blocked, assignee_id: ceo.id})

      moving? = fn ->
        company.id
        |> BacklogPlanner.moving_goal_work_query(goal.id)
        |> where([i], i.id == ^blocked.id)
        |> Repo.exists?()
      end

      for reason <- ["issue_children_completed", "escalation_from_subordinate"] do
        {:ok, wake} = Wakes.do_wake_agent(ceo.id, blocked.id, reason, "system", nil, %{})
        assert moving?.()

        # Reassigned: the CEO's wake is still pending but is not the assignee's.
        {:ok, _} = Issues.update_issue(Issues.get_issue!(blocked.id), %{assignee_id: other.id})
        assert Repo.get!(AgentWake, wake.id).status == "pending"
        refute moving?.()

        # Unassigned, any pending resume wake counts, as before.
        {:ok, _} = Issues.update_issue(Issues.get_issue!(blocked.id), %{assignee_id: nil})
        assert moving?.()

        {:ok, _} = Issues.update_issue(Issues.get_issue!(blocked.id), %{assignee_id: ceo.id})
        assert moving?.()

        wake
        |> AgentWake.changeset(%{
          status: "consumed",
          consumed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.update!()

        refute moving?.()
      end
    end

    test "each run gets its own planning task", %{company: company, goal: goal} do
      first_run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      first_id = Repo.get!(GoalRun, first_run.id).planning_issue_id

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(r in GoalRun, where: r.id == ^first_run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now, acknowledged_at: now]
      )

      second_run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      second_id = Repo.get!(GoalRun, second_run.id).planning_issue_id

      assert is_binary(first_id) and is_binary(second_id)
      refute second_id == first_id
      assert Issues.get_issue!(second_id).goal_id == goal.id
    end

    for status <- [:cancelled, :done] do
      @tag terminal_status: status
      test "a #{status} planning task is replaced rather than reused",
           %{company: company, goal: goal, ceo: ceo, terminal_status: status} do
        {run, old} = attached_run_planning_task!(company, goal, ceo, %{status: status})
        assert old.status == status

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, waked: 1}

        new_id = Repo.get!(GoalRun, run.id).planning_issue_id
        refute new_id == old.id
        planning = Repo.get!(Issue, new_id)
        assert planning.status == :todo
        assert planning.goal_id == goal.id
        assert planning.origin_type == "backlog_planner"
        assert planning.origin_id == company.id
        assert planning.assignee_id == ceo.id
        assert Repo.get!(Issue, old.id) == old
        assert [wake] = pending_wakes(ceo.id, "mission_idle")
        assert wake.issue_id == new_id
      end
    end

    test "a paused CEO is skipped", %{company: company, goal: goal, ceo: ceo, user: user} do
      {:ok, _} = Agents.pause_agent(ceo, "Paused by the owner", paused_by_user_id: user.id)
      GoalRunsFixtures.goal_run!(company, goal)

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_ceo_paused: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []
    end

    test "a runtime-only CEO pause creates no planning task or wake",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      refute ceo.governance_status == "paused"

      {1, _} =
        Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
          set: [status: :paused]
        )

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_ceo_paused: 1}

      assert Repo.get!(GoalRun, run.id).planning_issue_id == nil
      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )
    end

    test "an idle CEO paused by governance creates no planning task or wake",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)

      {1, _} =
        Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
          set: [status: :idle, governance_status: "paused"]
        )

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_ceo_paused: 1}

      assert Repo.get!(GoalRun, run.id).planning_issue_id == nil
      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )
    end

    test "a paused run is skipped", %{company: company, goal: goal, ceo: ceo} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      GoalRunsFixtures.goal_run!(company, goal, %{status: :paused, paused_at: now})

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_run_paused: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )
    end

    test "the reset clears the decomposition park", %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning = Issues.get_issue!(Repo.get!(GoalRun, run.id).planning_issue_id)

      {:ok, _parked} =
        Issues.update_issue(planning, %{
          status: :blocked,
          assignee_id: nil,
          monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
        })

      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      reset = Issues.get_issue!(planning.id)
      assert reset.status == :todo
      assert reset.assignee_id == ceo.id
      refute Map.has_key?(reset.monitor_state, "decomposition_parked")
      refute Map.has_key?(reset.monitor_state, "decomposition_owner_id")
    end

    @tag :capture_log
    test "a retained worker without a controller prevents unchanged-todo reuse",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      session_id = make_ref()

      worker =
        AdapterSessions.spawn_registered(session_id, [runtime_issue_id: planning.id], fn ->
          Process.sleep(:infinity)
        end)

      on_exit(fn -> stop_planner_test_worker(worker, planning.id) end)

      try do
        assert Cympho.Orchestrator.whereis(planning.id) == nil
        assert {:ok, [^worker]} = AdapterSessions.owners_for_issue(planning.id)
        refute Repo.exists?(from r in Run, where: r.issue_id == ^planning.id)
        assert_planning_refusal_unchanged(run, planning, :planning_issue_in_use)
        assert Process.alive?(worker)
        assert {:ok, [^worker]} = AdapterSessions.owners_for_issue(planning.id)
      after
        stop_planner_test_worker(worker, planning.id)
      end
    end

    @tag :capture_log
    test "active heartbeat ownership without a controller prevents a parked reset",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} =
        attached_run_planning_task!(company, goal, ceo, %{
          status: :blocked,
          monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
        })

      # One active heartbeat at a time; neither controller nor worker can mask this check.
      for status <- ["pending", "queued", "running"] do
        inserted =
          GoalRunsFixtures.agent_run!(ceo, planning, %{status: status, completed_at: nil})

        # The stored row, not the insert result: the two differ in Decimal scale.
        heartbeat = Repo.get!(Run, inserted.id)

        {:ok, _} =
          Issues.update_issue(Repo.get!(Issue, planning.id), %{
            checkout_run_id: heartbeat.id,
            checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second)
          })

        snapshot = Repo.get!(Issue, planning.id)
        assert Cympho.Orchestrator.whereis(planning.id) == nil
        assert {:ok, []} = AdapterSessions.owners_for_issue(planning.id)
        assert_planning_refusal_unchanged(run, snapshot, :planning_issue_in_use)
        assert Repo.get!(Run, heartbeat.id) == heartbeat
        Repo.delete!(heartbeat)
      end
    end

    for status <- ["completed", "failed", "cancelled"] do
      @tag heartbeat_status: status
      test "a #{status} heartbeat with stale checkout fields does not prevent planning-task reuse",
           %{company: company, goal: goal, ceo: ceo, heartbeat_status: status} do
        {run, planning} = attached_run_planning_task!(company, goal, ceo, %{status: :in_progress})
        heartbeat = GoalRunsFixtures.agent_run!(ceo, planning, %{status: status})

        {:ok, checked_out} =
          Issues.update_issue(planning, %{
            checkout_run_id: heartbeat.id,
            checked_out_at: heartbeat.started_at
          })

        assert checked_out.checkout_run_id == heartbeat.id
        assert checked_out.checked_out_at == heartbeat.started_at
        assert Cympho.Orchestrator.whereis(planning.id) == nil
        assert {:ok, []} = AdapterSessions.owners_for_issue(planning.id)

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, waked: 1}

        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id
        reused = Repo.get!(Issue, planning.id)
        assert reused.status == :todo
        assert reused.assignee_id == ceo.id
        assert reused.checkout_run_id == nil
        assert reused.checked_out_at == nil
        assert [wake] = pending_wakes(ceo.id, "mission_idle")
        assert wake.issue_id == planning.id
      end
    end

    @tag :capture_log
    test "an unavailable ownership ledger prevents unchanged-todo reuse",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      assert Cympho.Orchestrator.whereis(planning.id) == nil
      refute Repo.exists?(from r in Run, where: r.issue_id == ^planning.id)

      with_mock AdapterSessions, [:passthrough],
        owners_for_issue: fn issue_id ->
          if issue_id == planning.id,
            do: {:error, :not_started},
            else: passthrough([issue_id])
        end do
        assert_planning_refusal_unchanged(run, planning, :planning_issue_in_use)
      end
    end

    @tag :capture_log
    test "a registered controller alone prevents unchanged-todo reuse",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      assert {:ok, []} = AdapterSessions.owners_for_issue(planning.id)
      refute Repo.exists?(from r in Run, where: r.issue_id == ^planning.id)
      {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, planning.id, nil)

      try do
        assert Cympho.Orchestrator.whereis(planning.id) == self()
        assert_planning_refusal_unchanged(run, planning, :planning_issue_in_use)
        assert Cympho.Orchestrator.whereis(planning.id) == self()
      after
        Registry.unregister(Cympho.OrchestratorRegistry, planning.id)
      end
    end

    @tag :capture_log
    test "an attached planning task with its goal cleared is not reset or woken",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      {:ok, _} = Issues.update_issue(planning, %{goal_id: nil})
      edited = Repo.get!(Issue, planning.id)
      assert edited.goal_id == nil
      assert_planning_refusal_unchanged(run, edited, :planning_issue_identity_mismatch)
    end

    @tag :capture_log
    test "an attached planning task with its origin cleared is not busy work or woken",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      {:ok, _} = Issues.update_issue(planning, %{origin_type: nil})
      edited = Repo.get!(Issue, planning.id)
      assert edited.origin_type == nil
      assert edited.goal_id == goal.id
      assert_planning_refusal_unchanged(run, edited, :planning_issue_identity_mismatch)
    end

    test "planning locks company, run, CEO, issue in order without a company lock upgrade",
         %{company: company, goal: goal} do
      run = GoalRunsFixtures.goal_run!(company, goal)

      {created, creation_locks} =
        capture_planner_locks(fn ->
          BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
        end)

      assert created == %{checked: 1, waked: 1}
      assert is_binary(Repo.get!(GoalRun, run.id).planning_issue_id)

      assert creation_locks == [
               {"companies", "FOR NO KEY UPDATE"},
               {"goal_runs", "FOR UPDATE"},
               {"agents", "FOR NO KEY UPDATE"},
               {"companies", "FOR NO KEY UPDATE"},
               {"agents", "FOR UPDATE"}
             ]

      {reused, reuse_locks} =
        capture_planner_locks(fn ->
          BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
        end)

      assert reused == %{checked: 1, waked: 1}

      assert reuse_locks == [
               {"companies", "FOR NO KEY UPDATE"},
               {"goal_runs", "FOR UPDATE"},
               {"agents", "FOR NO KEY UPDATE"},
               {"issues", "FOR UPDATE"},
               {"agents", "FOR UPDATE"}
             ]

      # The final Agent lock belongs to WakeupQueue.enqueue/1, after preparation.
    end

    test "cooldown prevents a second wake inside the cooldown window",
         %{company: company, goal: goal, ceo: ceo} do
      GoalRunsFixtures.goal_run!(company, goal)

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 60_000) ==
               %{checked: 1, waked: 1}

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 60_000) ==
               %{checked: 1, skipped_cooldown: 1}

      assert length(pending_wakes(ceo.id, "mission_idle")) == 1
    end

    test "a recent legacy planning wake does not delay a run's first planning wake",
         %{company: company, goal: goal, ceo: ceo} do
      assert %{checked: 1, waked: 1} = BacklogPlanner.plan_one_company(company.id)
      assert [legacy] = pending_wakes(ceo.id, "mission_idle")

      one_minute_ago =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.add(-60, :second)

      {1, _} =
        Repo.update_all(from(w in AgentWake, where: w.id == ^legacy.id),
          set: [status: "consumed", consumed_at: one_minute_ago, inserted_at: one_minute_ago]
        )

      run = GoalRunsFixtures.goal_run!(company, goal)

      assert BacklogPlanner.plan_one_company(company.id) == %{checked: 1, waked: 1}

      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      assert is_binary(planning_id)
      refute planning_id == legacy.issue_id
      assert [%{issue_id: ^planning_id}] = pending_wakes(ceo.id, "mission_idle")

      {1, _} = Repo.delete_all(where(AgentWake, issue_id: ^planning_id, reason: "mission_idle"))
      assert BacklogPlanner.plan_one_company(company.id) == %{checked: 1, waked: 1}
    end

    test "an unusable CEO (pending approval or terminated) is skipped " <>
           "without creating a planning task",
         %{company: company, goal: goal, ceo: ceo} do
      GoalRunsFixtures.goal_run!(company, goal)

      Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
        set: [governance_status: "pending_approval"]
      )

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_no_ceo: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )

      Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
        set: [governance_status: "approved", status: :terminated]
      )

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_no_ceo: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []
    end

    test "a paused company is skipped cleanly", %{company: company, goal: goal, ceo: ceo} do
      GoalRunsFixtures.goal_run!(company, goal)
      {:ok, _paused} = Cympho.Companies.pause_company(company)

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_company_paused: 1}

      assert %{checked: 1, skipped_company_paused: 1} =
               BacklogPlanner.sweep_companies(company_ids: [company.id], cooldown_ms: 0)

      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )
    end

    test "a planning task past 200 comments is cancelled and replaced",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      first_id = Repo.get!(GoalRun, run.id).planning_issue_id
      assert [first_wake] = pending_wakes(ceo.id, "mission_idle")
      assert first_wake.issue_id == first_id
      assert first_wake.metadata["goal_run_id"] == run.id

      other = GoalRunsFixtures.goal_task!(company, goal, %{status: :backlog})
      now = DateTime.utc_now()

      rows =
        for {issue_id, count} <- [{first_id, 200}, {other.id, 201}], n <- 1..count do
          %{
            id: Ecto.UUID.generate(),
            body: "Planning note #{n}",
            author_type: "system",
            author_id: "00000000-0000-0000-0000-000000000000",
            issue_id: issue_id,
            inserted_at: now,
            updated_at: now
          }
        end

      {401, _} = Repo.insert_all(Cympho.Comments.Comment, rows)

      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      assert Repo.get!(GoalRun, run.id).planning_issue_id == first_id
      assert Issues.get_issue!(first_id).status == :todo
      assert [reused_wake] = pending_wakes(ceo.id, "mission_idle")
      assert reused_wake.id == first_wake.id

      Repo.insert!(%Cympho.Comments.Comment{
        body: "Planning note 201",
        author_type: "system",
        author_id: "00000000-0000-0000-0000-000000000000",
        issue_id: first_id
      })

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, waked: 1}

      second_id = Repo.get!(GoalRun, run.id).planning_issue_id
      refute second_id == first_id
      assert Issues.get_issue!(first_id).status == :cancelled

      second = Issues.get_issue!(second_id)
      assert second.goal_id == goal.id
      assert second.origin_type == "backlog_planner"
      assert second.origin_id == company.id
      assert second.assignee_id == ceo.id
      assert second.status == :todo
      assert Repo.get!(AgentWake, first_wake.id).status == "cancelled"
      assert [replacement_wake] = pending_wakes(ceo.id, "mission_idle")
      refute replacement_wake.id == first_wake.id
      assert replacement_wake.agent_id == ceo.id
      assert replacement_wake.issue_id == second_id
      assert replacement_wake.metadata["goal_run_id"] == run.id
    end

    # After a seed the planning task is parked (:blocked); rotation must work from
    # every open status the task can be left in, not only from :todo.
    for status <- [:blocked, :in_progress, :in_review] do
      @tag status: status
      test "an idle #{status} planning task past 200 comments is cancelled and replaced",
           %{company: company, goal: goal, ceo: ceo, status: status} do
        {run, planning} =
          attached_run_planning_task!(company, goal, ceo, %{
            status: status,
            monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
          })

        assert planning.status == status
        now = DateTime.utc_now()

        rows =
          for n <- 1..201 do
            %{
              id: Ecto.UUID.generate(),
              body: "Planning note #{n}",
              author_type: "system",
              author_id: "00000000-0000-0000-0000-000000000000",
              issue_id: planning.id,
              inserted_at: now,
              updated_at: now
            }
          end

        {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, waked: 1}

        new_id = Repo.get!(GoalRun, run.id).planning_issue_id
        refute new_id == planning.id
        assert Issues.get_issue!(planning.id).status == :cancelled

        replacement = Issues.get_issue!(new_id)
        assert replacement.status == :todo
        assert replacement.goal_id == goal.id
        assert replacement.assignee_id == ceo.id
        assert replacement.monitor_state in [nil, %{}]

        assert [wake] = pending_wakes(ceo.id, "mission_idle")
        assert wake.issue_id == new_id
      end
    end

    @tag :capture_log
    test "rotation refuses a registered controller without changing the planning task",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      now = DateTime.utc_now()

      rows =
        for n <- 1..201 do
          %{
            id: Ecto.UUID.generate(),
            body: "Planning note #{n}",
            author_type: "system",
            author_id: "00000000-0000-0000-0000-000000000000",
            issue_id: planning_id,
            inserted_at: now,
            updated_at: now
          }
        end

      {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)
      planning = Repo.get!(Cympho.Issues.Issue, planning_id)
      wakes_before = pending_wakes(ceo.id, "mission_idle")
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(planning_id)

      refute Repo.exists?(
               from r in Cympho.HeartbeatEngine.Run,
                 where:
                   r.issue_id == ^planning_id and r.status in ["pending", "queued", "running"]
             )

      # This process stands in for the registered controller; no provider work is started.
      {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, planning_id, nil)

      try do
        assert Cympho.Orchestrator.whereis(planning_id) == self()

        assert %{checked: 1, errors: 1, error: :planning_issue_in_use} =
                 BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
        assert Repo.get!(Cympho.Issues.Issue, planning_id) == planning
        assert pending_wakes(ceo.id, "mission_idle") == wakes_before

        assert [^planning_id] =
                 Repo.all(
                   from i in Cympho.Issues.Issue,
                     where: i.company_id == ^company.id and i.origin_type == "backlog_planner",
                     select: i.id
                 )
      after
        Registry.unregister(Cympho.OrchestratorRegistry, planning_id)
      end
    end

    @tag :capture_log
    test "rotation propagates cancellation refusal without a replacement or pointer change",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      now = DateTime.utc_now()

      rows =
        for n <- 1..201 do
          %{
            id: Ecto.UUID.generate(),
            body: "Planning note #{n}",
            author_type: "system",
            author_id: "00000000-0000-0000-0000-000000000000",
            issue_id: planning_id,
            inserted_at: now,
            updated_at: now
          }
        end

      {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)
      planning = Repo.get!(Cympho.Issues.Issue, planning_id)
      wakes_before = pending_wakes(ceo.id, "mission_idle")

      with_mock Issues, [:passthrough],
        transition_issue: fn issue, status ->
          if issue.id == planning_id and status == :cancelled,
            do: {:error, :invalid_transition},
            else: passthrough([issue, status])
        end do
        assert %{checked: 1, errors: 1, error: :invalid_transition} =
                 BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      end

      assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
      assert Repo.get!(Cympho.Issues.Issue, planning_id) == planning
      assert pending_wakes(ceo.id, "mission_idle") == wakes_before

      assert [^planning_id] =
               Repo.all(
                 from i in Cympho.Issues.Issue,
                   where: i.company_id == ^company.id and i.origin_type == "backlog_planner",
                   select: i.id
               )
    end

    @tag :capture_log
    test "rotation refuses when a worker remains without a controller",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      planning = Issues.get_issue!(planning_id)
      heartbeat = GoalRunsFixtures.agent_run!(ceo, planning)

      {:ok, _} =
        Issues.update_issue(planning, %{
          status: :in_progress,
          checkout_run_id: heartbeat.id,
          checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      now = DateTime.utc_now()

      rows =
        for n <- 1..201 do
          %{
            id: Ecto.UUID.generate(),
            body: "Planning note #{n}",
            author_type: "system",
            author_id: "00000000-0000-0000-0000-000000000000",
            issue_id: planning_id,
            inserted_at: now,
            updated_at: now
          }
        end

      {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)
      ownership_before = Repo.get!(Cympho.Issues.Issue, planning_id)
      heartbeat_before = Repo.get!(Cympho.HeartbeatEngine.Run, heartbeat.id)
      wakes_before = pending_wakes(ceo.id, "mission_idle")
      session_id = make_ref()

      worker =
        Cympho.AdapterSessions.spawn_registered(
          session_id,
          [runtime_issue_id: planning_id],
          fn ->
            receive do
              :finish_cleanup -> :ok
            end
          end
        )

      on_exit(fn -> stop_planner_test_worker(worker, planning_id) end)

      try do
        assert Cympho.Orchestrator.whereis(planning_id) == nil
        assert {:ok, [^worker]} = Cympho.AdapterSessions.owners_for_issue(planning_id)

        # A completed heartbeat carries checkout metadata but is not a second refusal reason.
        refute Repo.exists?(
                 from r in Cympho.HeartbeatEngine.Run,
                   where:
                     r.issue_id == ^planning_id and r.status in ["pending", "queued", "running"]
               )

        assert %{checked: 1, errors: 1, error: :planning_issue_in_use} =
                 BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
        assert Repo.get!(Cympho.Issues.Issue, planning_id) == ownership_before
        assert Repo.get!(Cympho.HeartbeatEngine.Run, heartbeat.id) == heartbeat_before
        assert {:ok, [^worker]} = Cympho.AdapterSessions.owners_for_issue(planning_id)
        assert pending_wakes(ceo.id, "mission_idle") == wakes_before

        assert [^planning_id] =
                 Repo.all(
                   from i in Cympho.Issues.Issue,
                     where: i.company_id == ^company.id and i.origin_type == "backlog_planner",
                     select: i.id
                 )
      after
        stop_planner_test_worker(worker, planning_id)
      end
    end

    @tag :capture_log
    test "rotation retains active heartbeat ownership with no controller or worker",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      now = DateTime.utc_now()

      rows =
        for n <- 1..201 do
          %{
            id: Ecto.UUID.generate(),
            body: "Planning note #{n}",
            author_type: "system",
            author_id: "00000000-0000-0000-0000-000000000000",
            issue_id: planning_id,
            inserted_at: now,
            updated_at: now
          }
        end

      {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)
      assert Cympho.Orchestrator.whereis(planning_id) == nil
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(planning_id)
      wakes_before = pending_wakes(ceo.id, "mission_idle")

      for status <- ["pending", "queued", "running"] do
        planning = Issues.get_issue!(planning_id)

        heartbeat =
          GoalRunsFixtures.agent_run!(ceo, planning, %{status: status, completed_at: nil})

        {:ok, _} =
          Issues.update_issue(planning, %{
            status: :in_progress,
            checkout_run_id: heartbeat.id,
            checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second)
          })

        ownership_before = Repo.get!(Cympho.Issues.Issue, planning_id)
        heartbeat_before = Repo.get!(Cympho.HeartbeatEngine.Run, heartbeat.id)

        assert %{checked: 1, errors: 1, error: :planning_issue_in_use} =
                 BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
        assert Repo.get!(Cympho.Issues.Issue, planning_id) == ownership_before
        assert Repo.get!(Cympho.HeartbeatEngine.Run, heartbeat.id) == heartbeat_before
        assert pending_wakes(ceo.id, "mission_idle") == wakes_before

        assert [^planning_id] =
                 Repo.all(
                   from i in Cympho.Issues.Issue,
                     where: i.company_id == ^company.id and i.origin_type == "backlog_planner",
                     select: i.id
                 )

        # Retire only this fixture row so each next status is the sole active heartbeat.
        heartbeat
        |> Ecto.Changeset.change(%{
          status: "completed",
          completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
        |> Repo.update!()
      end
    end

    test "a goal that had a run is never planned by the legacy path",
         %{company: company, goal: goal, ceo: ceo} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      GoalRunsFixtures.goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        ended_at: now,
        acknowledged_at: now
      })

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_no_mission: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []

      {:ok, second} = Goals.create_goal(%{title: "Never-run mission", company_id: company.id})
      assert second.goal_type == :mission
      assert second.status == "active"

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, waked: 1}

      assert [wake] = pending_wakes(ceo.id, "mission_idle")
      assert wake.metadata["active_missions"] == 1
      assert is_nil(Issues.get_issue!(wake.issue_id).goal_id)
    end

    test "the legacy planning task lookup ignores planning tasks with a goal id",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      run_planning_id = Repo.get!(GoalRun, run.id).planning_issue_id

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      # Clear the pointer so only the goal id can exclude this planning task.
      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [
          status: :ended,
          stop_reason: :owner_stopped,
          ended_at: now,
          acknowledged_at: now,
          planning_issue_id: nil
        ]
      )

      {:ok, legacy} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      refute legacy.id == run_planning_id
      assert is_nil(legacy.goal_id)

      # A run row in the company does not hide the legacy task: it is found again.
      assert {:ok, %Issue{id: again_id}} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      assert again_id == legacy.id
      assert Issues.get_issue!(run_planning_id).goal_id == goal.id
    end

    test "the legacy planning task lookup ignores a cleared-goal task still pointed at by an ended run",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      run_planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      planning = Issues.get_issue!(run_planning_id)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
        set: [status: :ended, stop_reason: :owner_stopped, ended_at: now, acknowledged_at: now]
      )

      assert {:ok, %Issue{status: :todo, goal_id: nil}} =
               Issues.update_issue(planning, %{goal_id: nil})

      {:ok, legacy} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
      refute legacy.id == run_planning_id
      assert is_nil(legacy.goal_id)
      assert %Issue{status: :todo, goal_id: nil} = Issues.get_issue!(run_planning_id)

      assert %GoalRun{status: :ended, planning_issue_id: ^run_planning_id} =
               Repo.get!(GoalRun, run.id)
    end

    # The pointer alone decides, whatever the run's state: open, or ended and
    # not yet acknowledged by the owner.
    for status <- [:running, :paused, :ended] do
      @tag run_status: status
      test "the legacy lookup ignores a cleared-goal task pointed at by a #{status} run",
           %{company: company, goal: goal, ceo: ceo, run_status: run_status} do
        run = GoalRunsFixtures.goal_run!(company, goal)
        assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
        run_planning_id = Repo.get!(GoalRun, run.id).planning_issue_id

        fields =
          case run_status do
            :ended ->
              now = DateTime.utc_now() |> DateTime.truncate(:second)
              [status: :ended, stop_reason: :owner_stopped, ended_at: now, acknowledged_at: nil]

            open ->
              [status: open]
          end

        {1, _} = Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: fields)
        {:ok, _} = Issues.update_issue(Issues.get_issue!(run_planning_id), %{goal_id: nil})

        {:ok, legacy} = BacklogPlanner.ensure_planning_issue(company.id, ceo)
        refute legacy.id == run_planning_id
        assert Repo.get!(GoalRun, run.id).planning_issue_id == run_planning_id
      end
    end

    test "a goal whose run ended is not planned by the legacy path before the owner acknowledges it",
         %{company: company, goal: goal, ceo: ceo} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      GoalRunsFixtures.goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        ended_at: now
      })

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, skipped_no_mission: 1}

      assert pending_wakes(ceo.id, "mission_idle") == []
    end

    test "a running run's planning task held by another agent goes back to the selected CEO",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      %GoalRun{planning_issue_id: planning_id} = Repo.get!(GoalRun, run.id)

      {:ok, other} =
        Cympho.Agents.create_agent(%{
          name: "Planning holder",
          role: "engineer",
          status: :idle,
          company_id: company.id,
          adapter: :claude_code
        })

      {:ok, _} =
        Issues.update_issue(Issues.get_issue!(planning_id), %{
          assignee_id: other.id,
          assigned_role: "engineer"
        })

      _ = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      planning = Issues.get_issue!(planning_id)

      assert {planning.assignee_id, planning.assigned_role, planning.status} ==
               {ceo.id, "ceo", :todo}
    end
  end

  describe "{:plan_company, id} kick" do
    setup do
      %{company: company, goal: goal, ceo: ceo} = GoalRunsFixtures.mission_company!()
      cancel_all_issues(company.id)
      %{company: company, goal: goal, ceo: ceo}
    end

    test "plans that company in the planner process without running a sweep",
         %{company: company, goal: goal, ceo: ceo} do
      %{company: other_company, goal: other_goal, ceo: other_ceo} =
        GoalRunsFixtures.mission_company!()

      cancel_all_issues(other_company.id)
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      other_run = GoalRunsFixtures.goal_run!(other_company, other_goal)
      {:ok, recent_wake} = Wakes.wake_for_mission_idle(ceo.id, planning.id)

      one_minute_ago =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.add(-60, :second)

      Repo.update_all(
        from(w in AgentWake, where: w.id == ^recent_wake.id),
        set: [status: "consumed", consumed_at: one_minute_ago, inserted_at: one_minute_ago]
      )

      pid =
        start_supervised!({BacklogPlanner, check_interval_ms: :timer.hours(1), cooldown_ms: 0})

      send(pid, {:plan_company, company.id})
      state = :sys.get_state(pid)

      assert state.last_swept_at == nil
      %GoalRun{planning_issue_id: planning_id} = Repo.get!(GoalRun, run.id)
      assert is_binary(planning_id)
      assert [%{issue_id: ^planning_id}] = pending_wakes(ceo.id, "mission_idle")
      assert Repo.get!(GoalRun, other_run.id).planning_issue_id == nil
      assert pending_wakes(other_ceo.id, "mission_idle") == []
    end

    test "plans a fresh kick with the default server options",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)

      pid = start_supervised!({BacklogPlanner, []})

      send(pid, {:plan_company, company.id})
      _ = :sys.get_state(pid)

      %GoalRun{planning_issue_id: planning_id} = Repo.get!(GoalRun, run.id)
      assert is_binary(planning_id)
      assert [%{issue_id: ^planning_id}] = pending_wakes(ceo.id, "mission_idle")
    end

    test "the kick callback leaves the sweep timer and state unchanged",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      state = %{opts: [check_interval_ms: 0], last_swept_at: nil}

      assert {:noreply, ^state} = BacklogPlanner.handle_info({:plan_company, company.id}, state)
      refute_receive :sweep, 100

      %GoalRun{planning_issue_id: planning_id} = Repo.get!(GoalRun, run.id)
      assert is_binary(planning_id)
      assert [%{issue_id: ^planning_id}] = pending_wakes(ceo.id, "mission_idle")
    end

    test "keeps the 15-minute cooldown on a kick and wakes once cooldown clears",
         %{company: company, goal: goal, ceo: ceo} do
      {run, planning} = attached_run_planning_task!(company, goal, ceo)
      {:ok, wake} = Wakes.wake_for_mission_idle(ceo.id, planning.id)

      # One minute inside the 15-minute cooldown: a shorter default would wake here.
      fourteen_minutes_ago =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.add(-14 * 60, :second)

      Repo.update_all(
        from(w in AgentWake, where: w.id == ^wake.id),
        set: [
          status: "consumed",
          consumed_at: fourteen_minutes_ago,
          inserted_at: fourteen_minutes_ago
        ]
      )

      pid = start_supervised!({BacklogPlanner, check_interval_ms: :timer.hours(1)})

      send(pid, {:plan_company, company.id})
      _ = :sys.get_state(pid)

      assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id
      assert pending_wakes(ceo.id, "mission_idle") == []

      sixteen_minutes_ago =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.add(-16 * 60, :second)

      Repo.update_all(
        from(w in AgentWake, where: w.id == ^wake.id),
        set: [inserted_at: sixteen_minutes_ago]
      )

      # One minute past it: a longer default would still skip this kick.
      send(pid, {:plan_company, company.id})
      _ = :sys.get_state(pid)

      assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id
      assert [next_wake] = pending_wakes(ceo.id, "mission_idle")
      assert next_wake.issue_id == planning.id
    end

    test "skips a paused company without creating a planning task",
         %{company: company, goal: goal, ceo: ceo} do
      run = GoalRunsFixtures.goal_run!(company, goal)
      {:ok, _paused} = Companies.execute_company_update(company, %{status: "paused"})
      ceo = Agents.get_agent!(ceo.id)
      refute ceo.status == :paused
      refute ceo.governance_status == "paused"

      pid =
        start_supervised!({BacklogPlanner, check_interval_ms: :timer.hours(1), cooldown_ms: 0})

      send(pid, {:plan_company, company.id})
      _ = :sys.get_state(pid)

      assert Repo.get!(GoalRun, run.id).planning_issue_id == nil
      assert pending_wakes(ceo.id, "mission_idle") == []

      refute Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )
    end

    test "skips a paused company without a run", %{company: company, ceo: ceo} do
      {:ok, _paused} = Companies.execute_company_update(company, %{status: "paused"})
      ceo = Agents.get_agent!(ceo.id)
      refute ceo.status == :paused
      refute ceo.governance_status == "paused"

      pid =
        start_supervised!({BacklogPlanner, check_interval_ms: :timer.hours(1), cooldown_ms: 0})

      send(pid, {:plan_company, company.id})
      _ = :sys.get_state(pid)

      refute Repo.exists?(
               from i in Issue,
                 where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             )

      assert pending_wakes(ceo.id, "mission_idle") == []
    end

    test "a bad company id does not crash the planner" do
      pid = start_supervised!({BacklogPlanner, check_interval_ms: :timer.hours(1)})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(pid, {:plan_company, "not-a-uuid"})
          _ = :sys.get_state(pid)
        end)

      assert Process.alive?(pid)
      assert log =~ "hands-off planning kick failed"
      assert log =~ "component=goal_runs"
      assert log =~ "company_id=not-a-uuid"

      # An id that is not a string is not a kick: it is dropped without a warning.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(pid, {:plan_company, nil})
          _ = :sys.get_state(pid)
        end)

      assert Process.alive?(pid)
      refute log =~ "hands-off planning kick failed"
    end
  end

  defp attached_run_planning_task!(company, goal, ceo, attrs \\ %{}) do
    planning =
      GoalRunsFixtures.goal_task!(
        company,
        goal,
        Map.merge(
          %{
            title: "Mission Planning",
            status: :todo,
            assignee_id: ceo.id,
            assigned_role: "ceo",
            origin_type: "backlog_planner",
            origin_id: company.id
          },
          attrs
        )
      )

    run = GoalRunsFixtures.goal_run!(company, goal)
    {:ok, run} = GoalRuns.put_planning_issue(run, planning.id)
    {run, Repo.get!(Issue, planning.id)}
  end

  defp assert_planning_refusal_unchanged(run, planning, reason) do
    with_mocks([{Wakes, [:passthrough], []}, {Issues, [:passthrough], []}]) do
      assert BacklogPlanner.plan_one_company(run.company_id, cooldown_ms: 0) ==
               %{checked: 1, errors: 1, error: reason}

      assert_not_called(Wakes.wake_for_mission_idle(:_, :_, :_))
      assert_not_called(Issues.transition_issue(:_, :cancelled))
    end

    assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id

    assert Map.take(Repo.get!(Issue, planning.id), Issue.__schema__(:fields)) ==
             Map.take(planning, Issue.__schema__(:fields))

    refute Repo.exists?(
             from i in Issue,
               where: i.company_id == ^run.company_id and i.origin_type == "backlog_planner",
               where: i.id != ^planning.id
           )

    assert pending_wakes(planning.assignee_id, "mission_idle") == []
  end

  defp stop_planner_test_worker(worker, issue_id) do
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^ref, :process, ^worker, _reason} -> :ok
    after
      5_000 -> flunk("retained planner-test worker did not stop")
    end

    wait_until(fn -> assert {:ok, []} = AdapterSessions.owners_for_issue(issue_id) end)
  end

  defp capture_planner_locks(fun) do
    tag = make_ref()
    parent = self()
    on_exit(fn -> :telemetry.detach(tag) end)

    :ok =
      :telemetry.attach(
        tag,
        [:cympho, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == parent do
            case Regex.run(~r/\bFOR (?:NO KEY )?UPDATE\b/, metadata.query) do
              [mode] -> send(parent, {:planner_lock_query, tag, {metadata.source, mode}})
              nil -> :ok
            end
          end
        end,
        nil
      )

    result =
      try do
        fun.()
      after
        :telemetry.detach(tag)
      end

    {result, collect_planner_locks(tag, [])}
  end

  defp collect_planner_locks(tag, acc) do
    receive do
      {:planner_lock_query, ^tag, query} -> collect_planner_locks(tag, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  ## helpers

  defp wait_until_unregistered(issue_id) do
    wait_until(fn -> assert Cympho.Orchestrator.whereis(issue_id) == nil end)
    :ok
  end

  defp cancel_all_issues(company_id) do
    issues =
      Repo.all(
        from i in Cympho.Issues.Issue,
          where: i.company_id == ^company_id
      )

    Enum.each(issues, fn issue ->
      {:ok, _} = Issues.transition_issue(issue, :cancelled)
    end)
  end

  defp pending_wakes(agent_id, reason) do
    Repo.all(
      from w in AgentWake,
        where: w.agent_id == ^agent_id and w.reason == ^reason and w.status == "pending"
    )
  end
end
