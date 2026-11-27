defmodule Cympho.Orchestrator.BacklogPlannerConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Mock

  alias Cympho.Companies.Company
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Orchestrator.BacklogPlanner
  alias Cympho.Repo
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

    # Both owner and company roll back if the builder fails. Register cleanup
    # before this outer transaction can commit, and before cancelling seeds.
    {:ok, fixture} =
      Repo.transaction(fn ->
        fixture = GoalRunsFixtures.mission_company!()
        on_exit(fn -> cleanup_planner_fixture(fixture) end)
        fixture
      end)

    for issue <- fixture.seed_issues do
      {:ok, _} = Issues.transition_issue(issue, :cancelled)
    end

    fixture
  end

  test "concurrent Stop against planning-task creation blocks Stop until commit " <>
         "and leaves the run ended with no open planning task",
       %{company: company, goal: goal, user: user} do
    run = GoalRunsFixtures.goal_run!(company, goal)
    parent = self()
    gate = :atomics.new(1, [])

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           res = passthrough([target_run, issue_id])

           if target_run.id == run.id and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
             %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
             send(parent, {:db_backend, self(), backend_pid})
             send(parent, {:put_barrier, self(), issue_id})

             receive do
               :proceed -> res
             end
           else
             res
           end
         end
       ]}
    ]) do
      with_planner_db_worker(
        fn ->
          result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
          send(parent, {:planner_result, self(), result})
        end,
        fn {planner, planner_ref} ->
          created_issue_id =
            receive do
              {:put_barrier, ^planner, issue_id} ->
                issue_id

              {:DOWN, ^planner_ref, :process, ^planner, reason} ->
                flunk(
                  "expected planner to reach GoalRuns.put_planning_issue/2 barrier; " <>
                    "exited #{inspect(reason)}"
                )
            after
              5_000 -> flunk("timed out waiting for GoalRuns.put_planning_issue/2 barrier")
            end

          # Outside the planner transaction, the uncommitted planning issue is not visible.
          refute Repo.exists?(
                   from i in Issue,
                     where:
                       i.company_id == ^company.id and i.origin_type == "backlog_planner" and
                         i.status not in [:done, :cancelled]
                 )

          with_planner_db_worker(
            fn ->
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})
              result = GoalRuns.stop(run, user)
              send(parent, {:stop_result, self(), result})
            end,
            fn {stopper, stopper_ref} ->
              assert :ok == await_process_blocked_by(stopper, planner, 5_000)
              send(planner, :proceed)

              assert_receive {:planner_result, ^planner, plan_result}, 5_000
              assert_receive {:DOWN, ^planner_ref, :process, ^planner, :normal}, 5_000
              assert_receive {:stop_result, ^stopper, stop_result}, 5_000
              assert_receive {:DOWN, ^stopper_ref, :process, ^stopper, :normal}, 5_000

              assert {:ok, %GoalRun{status: :ended}} = stop_result

              # A still-open run and task can wake; observing Stop's ended run skips the wake.
              # The run and the task are read separately after the commit: a run still seen
              # as running with its task already cancelled by Stop is `skipped_busy`.
              assert plan_result in [
                       %{checked: 1, waked: 1},
                       %{checked: 1, skipped_run_ended: 1},
                       %{checked: 1, skipped_busy: 1}
                     ]

              ended = Repo.get!(GoalRun, run.id)
              assert ended.status == :ended
              assert ended.planning_issue_id == created_issue_id
              assert Repo.get!(Issue, created_issue_id).status == :cancelled

              refute Repo.exists?(
                       from i in Issue,
                         where:
                           i.company_id == ^company.id and i.origin_type == "backlog_planner" and
                             i.status not in [:done, :cancelled]
                     )
            end
          )
        end
      )
    end
  end

  # Database rollback only: issue publications/provider effects are not retracted (D63).
  @tag :capture_log
  test "creation rolls back cleanly with zero planning tasks or wakes " <>
         "when put_planning_issue refuses",
       %{company: company, goal: goal, ceo: ceo} do
    run = GoalRunsFixtures.goal_run!(company, goal)

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           if target_run.id == run.id,
             do: {:error, :not_running},
             else: passthrough([target_run, issue_id])
         end
       ]}
    ]) do
      assert %{checked: 1, errors: 1, error: :not_running} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)

      :meck.expect(GoalRuns, :put_planning_issue, fn target_run, issue_id ->
        if target_run.id == run.id,
          do: Repo.query!("SELECT 1 / 0"),
          else: passthrough([target_run, issue_id])
      end)

      assert_raise Postgrex.Error, ~r/\(division_by_zero\)/, fn ->
        BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
      end
    end

    assert Repo.get!(GoalRun, run.id).planning_issue_id == nil

    refute Repo.exists?(
             from i in Issue,
               where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
           )

    refute Repo.exists?(
             from w in AgentWake,
               where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
           )
  end

  test "concurrent Stop against blocked parked planning-task reset blocks Stop until commit " <>
         "and clears park before cancelling",
       %{company: company, goal: goal, ceo: ceo, user: user} do
    run = GoalRunsFixtures.goal_run!(company, goal)

    {:ok, planning} =
      Issues.create_issue(%{
        title: "Mission Planning",
        description: "Plan the goal.",
        status: :todo,
        priority: "high",
        company_id: company.id,
        project_id: nil,
        goal_id: goal.id,
        assignee_id: ceo.id,
        assigned_role: "ceo",
        origin_type: "backlog_planner",
        origin_id: company.id,
        actor_type: "system",
        actor_id: nil
      })

    {:ok, planning} =
      Issues.update_issue(planning, %{
        status: :blocked,
        assignee_id: nil,
        monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
      })

    {:ok, _run} = GoalRuns.put_planning_issue(run, planning.id)

    parent = self()
    gate = :atomics.new(1, [])

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {Issues, [:passthrough],
       [
         update_issue: fn issue, attrs ->
           res = passthrough([issue, attrs])

           if issue.id == planning.id and Map.get(attrs, :assignee_id) == ceo.id and
                :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
             %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
             send(parent, {:db_backend, self(), backend_pid})
             send(parent, {:reset_barrier, self()})

             receive do
               :proceed -> res
             end
           else
             res
           end
         end
       ]}
    ]) do
      with_planner_db_worker(
        fn ->
          result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
          send(parent, {:planner_result, self(), result})
        end,
        fn {planner, planner_ref} ->
          receive do
            {:reset_barrier, ^planner} ->
              :ok

            {:DOWN, ^planner_ref, :process, ^planner, reason} ->
              flunk(
                "expected planner to hit Issues.update_issue/2 barrier; exited #{inspect(reason)}"
              )
          after
            5_000 -> flunk("timed out waiting for Issues.update_issue/2 barrier")
          end

          # Outside the planner transaction, the reset has not committed yet.
          outside = Repo.get!(Issue, planning.id)
          assert outside.status == :blocked
          assert outside.monitor_state["decomposition_parked"] == true

          with_planner_db_worker(
            fn ->
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})
              result = GoalRuns.stop(run, user)
              send(parent, {:stop_result, self(), result})
            end,
            fn {stopper, stopper_ref} ->
              assert :ok == await_process_blocked_by(stopper, planner, 5_000)
              send(planner, :proceed)

              assert_receive {:planner_result, ^planner, plan_result}, 5_000
              assert_receive {:DOWN, ^planner_ref, :process, ^planner, :normal}, 5_000
              assert_receive {:stop_result, ^stopper, stop_result}, 5_000
              assert_receive {:DOWN, ^stopper_ref, :process, ^stopper, :normal}, 5_000

              assert {:ok, %GoalRun{status: :ended}} = stop_result

              # A still-open run and task can wake; observing Stop's ended run skips the wake.
              # The run and the task are read separately after the commit: a run still seen
              # as running with its task already cancelled by Stop is `skipped_busy`.
              assert plan_result in [
                       %{checked: 1, waked: 1},
                       %{checked: 1, skipped_run_ended: 1},
                       %{checked: 1, skipped_busy: 1}
                     ]

              ended = Repo.get!(GoalRun, run.id)
              assert ended.status == :ended
              assert ended.planning_issue_id == planning.id

              cancelled = Repo.get!(Issue, planning.id)
              assert cancelled.status == :cancelled
              refute Map.has_key?(cancelled.monitor_state || %{}, "decomposition_parked")
              refute Map.has_key?(cancelled.monitor_state || %{}, "decomposition_owner_id")

              refute Repo.exists?(
                       from i in Issue,
                         where:
                           i.company_id == ^company.id and i.origin_type == "backlog_planner" and
                             i.status not in [:done, :cancelled]
                     )
            end
          )
        end
      )
    end
  end

  # Controlled stale-read revalidation behind an external company transaction,
  # not the production Stop lock order. The two preceding Stop cases call stop/2.
  # finish/3 effects run inside this holder's outer transaction, not after commit.
  # Retain the existing test name for references; "Stop" here means the manual finish.
  test "planner blocked on the company lock skips cleanly without creating a task " <>
         "or wake when Stop commits first",
       %{company: company, goal: goal, ceo: ceo, user: user} do
    run = GoalRunsFixtures.goal_run!(company, goal)
    parent = self()

    with_mock Cympho.AuditTrail, [:passthrough],
      record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end do
      with_planner_db_worker(
        fn ->
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:db_backend, self(), backend_pid})

          {:ok, _} =
            Repo.transaction(fn ->
              _ =
                Repo.one!(
                  from c in Company,
                    where: c.id == ^company.id,
                    lock: "FOR NO KEY UPDATE"
                )

              send(parent, {:company_locked, self()})

              receive do
                :finish_and_commit ->
                  {:ok, _} = GoalRuns.finish(run, :owner_stopped, actor: {:user, user.id})
              end
            end)
        end,
        fn {blocker, blocker_ref} ->
          assert_receive {:company_locked, ^blocker}, 5_000

          with_planner_db_worker(
            fn ->
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})
              result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
              send(parent, {:worker_result, self(), result})
            end,
            fn {worker, worker_ref} ->
              assert :ok == await_process_blocked_by(worker, blocker, 5_000)
              send(blocker, :finish_and_commit)

              assert_receive {:DOWN, ^blocker_ref, :process, ^blocker, :normal}, 5_000
              assert_receive {:worker_result, ^worker, result}, 5_000
              assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000

              assert result == %{checked: 1, skipped_run_ended: 1}
              assert Repo.get!(GoalRun, run.id).planning_issue_id == nil

              refute Repo.exists?(
                       from i in Issue,
                         where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
                     )

              refute Repo.exists?(
                       from w in AgentWake,
                         where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
                     )
            end
          )
        end
      )
    end
  end

  test "a locked planning task skips promptly and a later sweep resets and wakes the same task",
       %{company: company, goal: goal, ceo: ceo} do
    planning =
      GoalRunsFixtures.goal_task!(company, goal, %{
        title: "Mission Planning",
        status: :blocked,
        assignee_id: ceo.id,
        assigned_role: "ceo",
        origin_type: "backlog_planner",
        origin_id: company.id,
        monitor_state: %{"decomposition_parked" => true, "decomposition_owner_id" => ceo.id}
      })

    run = GoalRunsFixtures.goal_run!(company, goal)
    {:ok, _} = GoalRuns.put_planning_issue(run, planning.id)
    parent = self()

    {:ok, :ok} =
      Repo.transaction(fn ->
        locked = Repo.one!(from i in Issue, where: i.id == ^planning.id, lock: "FOR UPDATE")
        assert locked.status == :blocked

        with_planner_db_worker(
          fn ->
            result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
            send(parent, {:planner_result, self(), result})
          end,
          fn {planner, ref} ->
            assert_receive {:planner_result, ^planner, result}, 5_000
            assert result == %{checked: 1, skipped_busy: 1}
            assert_receive {:DOWN, ^ref, :process, ^planner, :normal}, 5_000
          end
        )

        assert Repo.get!(Issue, planning.id) == locked
        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id

        refute Repo.exists?(
                 from w in AgentWake,
                   where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
               )

        :ok
      end)

    assert %{checked: 1, waked: 1, errors: 0} =
             BacklogPlanner.sweep_companies(company_ids: [company.id], cooldown_ms: 0)

    assert Repo.get!(GoalRun, run.id).planning_issue_id == planning.id
    assert Repo.get!(Issue, planning.id).status == :todo
    assert_only_planning_task_and_wake(company.id, ceo.id, planning.id)
  end

  test "the Dispatcher skips a candidate whose issue row is locked and starts it on a later poll",
       %{company: company} do
    dispatcher = Process.whereis(Cympho.Orchestrator.Dispatcher)
    env = Application.get_env(:cympho, :orchestrator, [])

    on_exit(fn ->
      Application.put_env(:cympho, :orchestrator, Keyword.put(env, :enabled, false))

      if dispatcher && Process.alive?(dispatcher) do
        :sys.resume(dispatcher)
        _ = GenServer.call(dispatcher, :state)
      end

      Application.put_env(:cympho, :orchestrator, env)
    end)

    if dispatcher, do: :ok = :sys.suspend(dispatcher)
    Application.put_env(:cympho, :orchestrator, Keyword.put(env, :enabled, true))

    {:ok, agent} =
      Cympho.Agents.create_agent(%{
        name: "Busy checkout agent",
        role: "engineer",
        status: :idle,
        company_id: company.id,
        adapter: :claude_code
      })

    {:ok, task} =
      Issues.create_issue(%{
        title: "Busy checkout",
        status: :todo,
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    parent = self()

    mocks = [
      {Cympho.Runtime, [], [dispatchable?: fn _issue, _agent -> :ok end]},
      {Cympho.RuntimeAdmission, [:passthrough],
       [
         snapshot: fn _server ->
           %{
             status: :available,
             reason: nil,
             total_running: 0,
             max_total_runs: 10,
             local_running: 0,
             max_local_runs: 10,
             recovery_status: :ok
           }
         end
       ]},
      {Cympho.Orchestrator, [],
       [
         start_and_run: fn checked_out, _agent_id ->
           refute Repo.in_transaction?()

           {:ok, pid} =
             Supervisor.start_child(supervisor, %{
               id: make_ref(),
               start: {Task, :start_link, [fn -> Process.sleep(:infinity) end]},
               restart: :temporary
             })

           send(parent, {:dispatched, checked_out.id})
           {:ok, pid}
         end,
         whereis: fn _ -> nil end,
         stop: fn _, _ -> :ok end
       ]}
    ]

    with_mocks(mocks) do
      {:ok, state} =
        Repo.transaction(fn ->
          Repo.one!(from i in Issue, where: i.id == ^task.id, lock: "FOR UPDATE")

          with_planner_db_worker(
            fn ->
              result =
                Cympho.Orchestrator.Dispatcher.handle_info(
                  {:poll_company, company.id},
                  Cympho.Orchestrator.Dispatcher.State.new()
                )

              send(parent, {:poll_result, self(), result})
            end,
            fn {worker, ref} ->
              # Fails with a blocking lock: the worker cannot answer while this transaction is open.
              assert_receive {:poll_result, ^worker, {:noreply, state}}, 5_000
              assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
              refute_received {:dispatched, _}
              assert MapSet.size(state.running_issue_ids) == 0
              refute Map.has_key?(state.retry_attempts, task.id)
              state
            end
          )
        end)

      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id]
      assert Map.take(Repo.get!(Issue, task.id), fields) == Map.take(task, fields)

      assert {:noreply, state} =
               Cympho.Orchestrator.Dispatcher.handle_info({:poll_company, company.id}, state)

      task_id = task.id
      assert_receive {:dispatched, ^task_id}
      assert MapSet.equal?(state.running_issue_ids, MapSet.new([task_id]))
      assert Repo.get!(Issue, task_id).status == :in_progress
    end
  end

  for {kind, fields} <- [
        runtime: [status: :paused],
        governance: [status: :idle, governance_status: "paused"]
      ] do
    @tag pause_fields: fields
    test "post-commit #{kind} pause retains the task and an eligible retry wakes it",
         %{company: company, goal: goal, ceo: ceo, pause_fields: pause_fields} do
      refute ceo.governance_status == "paused"
      run = GoalRunsFixtures.goal_run!(company, goal)

      with_mocks([
        {GoalRuns, [:passthrough],
         [
           put_planning_issue: fn target_run, issue_id ->
             result = passthrough([target_run, issue_id])

             if target_run.id == run.id do
               assert {:ok, _} = result
               assert Repo.in_transaction?()

               {1, _} =
                 Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
                   set: pause_fields
                 )
             end

             result
           end
         ]},
        {Wakes, [:passthrough], []}
      ]) do
        refute Repo.in_transaction?()

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, skipped_ceo_paused: 1}

        refute Repo.in_transaction?()
        planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
        assert is_binary(planning_id)
        assert Repo.get!(Issue, planning_id).goal_id == goal.id
        assert_not_called(Wakes.wake_for_mission_idle(:_, :_, :_))

        refute Repo.exists?(
                 from w in AgentWake,
                   where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
               )

        {1, _} =
          Repo.update_all(from(a in Cympho.Agents.Agent, where: a.id == ^ceo.id),
            set: [status: ceo.status, governance_status: ceo.governance_status]
          )

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, waked: 1}

        assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
        assert_called_exactly(Wakes.wake_for_mission_idle(ceo.id, planning_id, :_), 1)
        assert_only_planning_task_and_wake(company.id, ceo.id, planning_id)
      end
    end
  end

  test "post-commit run pause retains the planning task without waking", fixture do
    assert_post_commit_skip(fixture, %{checked: 1, skipped_run_paused: 1}, fn run ->
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :paused, paused_at: now, updated_at: now]
        )
    end)
  end

  test "post-commit run end retains the planning task without waking", fixture do
    assert_post_commit_skip(fixture, %{checked: 1, skipped_run_ended: 1}, fn run ->
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :ended, stop_reason: :owner_stopped, ended_at: now, updated_at: now]
        )
    end)
  end

  test "post-commit company pause retains the planning task without waking", fixture do
    assert_post_commit_skip(fixture, %{checked: 1, skipped_company_paused: 1}, fn run ->
      {1, _} =
        Repo.update_all(from(c in Company, where: c.id == ^run.company_id),
          set: [status: "paused"]
        )
    end)
  end

  test "post-commit new goal work retains the planning task without waking", fixture do
    assert_post_commit_skip(fixture, %{checked: 1, skipped_busy: 1}, fn _run ->
      GoalRunsFixtures.goal_task!(fixture.company, fixture.goal, %{status: :todo})
    end)
  end

  test "a same-task wake recorded during preparation prevents a second wake",
       %{company: company, goal: goal, ceo: ceo} do
    run = GoalRunsFixtures.goal_run!(company, goal)

    with_mocks([
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           if target_run.id == run.id do
             Repo.insert!(%AgentWake{
               agent_id: ceo.id,
               issue_id: issue_id,
               reason: "mission_idle",
               status: "consumed",
               consumed_at: DateTime.utc_now() |> DateTime.truncate(:second)
             })
           end

           passthrough([target_run, issue_id])
         end
       ]},
      {Wakes, [:passthrough], []}
    ]) do
      assert BacklogPlanner.plan_one_company(company.id) == %{checked: 1, skipped_cooldown: 1}
      assert_not_called(Wakes.wake_for_mission_idle(:_, :_, :_))
    end
  end

  for field <- [:goal_id, :origin_type] do
    @tag cleared_field: field
    test "post-commit identity refusal retains the task with #{field} cleared without attempting a wake",
         %{company: company, goal: goal, ceo: ceo, cleared_field: field} do
      run = GoalRunsFixtures.goal_run!(company, goal)

      with_mocks([
        {GoalRuns, [:passthrough],
         [
           put_planning_issue: fn target_run, issue_id ->
             result = passthrough([target_run, issue_id])

             if target_run.id == run.id do
               assert {:ok, _} = result
               assert Repo.in_transaction?()
               {:ok, _} = Issues.update_issue(Repo.get!(Issue, issue_id), %{field => nil})
             end

             result
           end
         ]},
        {Wakes, [:passthrough], []}
      ]) do
        refute Repo.in_transaction?()

        assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
                 %{checked: 1, errors: 1, error: :planning_issue_identity_mismatch}

        refute Repo.in_transaction?()
        planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
        assert_called(GoalRuns.put_planning_issue(:_, planning_id))
        planning = Repo.get!(Issue, planning_id)

        if field == :goal_id do
          assert planning.goal_id == nil
          assert planning.origin_type == "backlog_planner"
        else
          assert planning.goal_id == goal.id
          assert planning.origin_type == nil
        end

        assert planning.status == :todo
        assert planning.assignee_id == ceo.id
        assert planning.checkout_run_id == nil
        assert planning.checked_out_at == nil
        assert_not_called(Wakes.wake_for_mission_idle(:_, :_, :_))

        refute Repo.exists?(
                 from i in Issue,
                   where: i.company_id == ^company.id and i.origin_type == "backlog_planner",
                   where: i.id != ^planning_id
               )

        refute Repo.exists?(
                 from w in AgentWake,
                   where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
               )
      end
    end
  end

  @tag :capture_log
  test "a failed post-commit wake retains the task and retries on that same task",
       %{company: company, goal: goal, ceo: ceo} do
    run = GoalRunsFixtures.goal_run!(company, goal)
    gate = :atomics.new(1, [])

    with_mock Wakes, [:passthrough],
      wake_for_mission_idle: fn agent_id, issue_id, metadata ->
        if agent_id == ceo.id do
          refute Repo.in_transaction?()
          assert Repo.get!(GoalRun, run.id).planning_issue_id == issue_id

          if :atomics.compare_exchange(gate, 1, 0, 1) == :ok,
            do: {:error, :wakeup_queue_full},
            else: passthrough([agent_id, issue_id, metadata])
        else
          passthrough([agent_id, issue_id, metadata])
        end
      end do
      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, errors: 1, error: :wakeup_queue_full}

      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      assert is_binary(planning_id)
      assert Repo.get!(Issue, planning_id).goal_id == goal.id

      refute Repo.exists?(
               from w in AgentWake,
                 where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
             )

      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) ==
               %{checked: 1, waked: 1}

      assert Repo.get!(GoalRun, run.id).planning_issue_id == planning_id
      assert_called_exactly(Wakes.wake_for_mission_idle(ceo.id, planning_id, :_), 2)
      assert_only_planning_task_and_wake(company.id, ceo.id, planning_id)
    end
  end

  defp assert_post_commit_skip(%{company: company, goal: goal, ceo: ceo}, expected, change) do
    run = GoalRunsFixtures.goal_run!(company, goal)

    with_mocks([
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           result = passthrough([target_run, issue_id])

           if target_run.id == run.id do
             assert {:ok, _} = result
             assert Repo.in_transaction?()
             change.(target_run)
           end

           result
         end
       ]},
      {Wakes, [:passthrough], []}
    ]) do
      assert BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0) == expected
      assert_not_called(Wakes.wake_for_mission_idle(:_, :_, :_))

      refute Repo.in_transaction?()
      planning_id = Repo.get!(GoalRun, run.id).planning_issue_id
      assert_called_exactly(GoalRuns.put_planning_issue(:_, planning_id), 1)
      planning = Repo.get!(Issue, planning_id)
      assert planning.goal_id == goal.id
      assert planning.origin_type == "backlog_planner"
      assert planning.status == :todo
      assert planning.assignee_id == ceo.id

      refute Repo.exists?(
               from w in AgentWake,
                 where: w.agent_id == ^ceo.id and w.reason == "mission_idle"
             )
    end
  end

  defp assert_only_planning_task_and_wake(company_id, ceo_id, planning_id) do
    assert Repo.all(
             from i in Issue,
               where: i.company_id == ^company_id and i.origin_type == "backlog_planner",
               select: i.id
           ) == [planning_id]

    assert [wake] =
             Repo.all(
               from w in AgentWake,
                 where: w.agent_id == ^ceo_id and w.reason == "mission_idle"
             )

    assert wake.issue_id == planning_id
    assert wake.status == "pending"
  end

  defp with_planner_db_worker(work, assertions) do
    {pid, ref} =
      spawn_monitor(fn ->
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

        try do
          work.()
        after
          :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
        end
      end)

    on_exit(fn -> stop_planner_db_worker(pid) end)

    try do
      assertions.({pid, ref})
    after
      # Runs before the surrounding with_mocks unloads, even on assertion failure.
      stop_planner_db_worker(pid)
      Process.demonitor(ref, [:flush])
    end
  end

  defp stop_planner_db_worker(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      5_000 -> flunk("planner database worker did not stop")
    end
  end

  defp cleanup_planner_fixture(fixture) do
    agents = Enum.uniq_by([fixture.ceo, fixture.cto | fixture.agents], & &1.id)
    agent_ids = Enum.map(agents, & &1.id)

    for agent <- agents do
      Cympho.AgentHeartbeat.stop_for_agent(agent.id)
    end

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      {:ok, _} =
        Repo.transaction(fn ->
          # Restore the immutable-audit trigger even if this transaction rolls back.
          Repo.query!("ALTER TABLE audit_events DISABLE TRIGGER audit_events_prevent_delete")

          Repo.delete_all(
            from e in Cympho.AuditTrail.AuditEvent,
              where: e.company_id == ^fixture.company.id
          )

          Repo.query!("ALTER TABLE audit_events ENABLE TRIGGER audit_events_prevent_delete")
          Repo.delete_all(from w in AgentWake, where: w.agent_id in ^agent_ids)

          Repo.delete_all(
            from r in Cympho.HeartbeatEngine.Run,
              where: r.company_id == ^fixture.company.id
          )

          Repo.delete_all(from r in GoalRun, where: r.company_id == ^fixture.company.id)
          Repo.delete_all(from c in Company, where: c.id == ^fixture.company.id)
          Repo.delete_all(from u in Cympho.Users.User, where: u.id == ^fixture.user.id)
        end)
    end)
  end

  test "concurrent Stop against planning-task rotation (> 200 comments) " <>
         "blocks Stop until commit and leaves the run ended with no open planning task",
       %{company: company, goal: goal, user: user} do
    run = GoalRunsFixtures.goal_run!(company, goal)
    assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    first_id = Repo.get!(GoalRun, run.id).planning_issue_id
    assert is_binary(first_id)
    now = DateTime.utc_now()

    rows =
      for n <- 1..201 do
        %{
          id: Ecto.UUID.generate(),
          body: "Planning note #{n}",
          author_type: "system",
          author_id: "00000000-0000-0000-0000-000000000000",
          issue_id: first_id,
          inserted_at: now,
          updated_at: now
        }
      end

    {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)

    parent = self()
    gate = :atomics.new(1, [])

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           res = passthrough([target_run, issue_id])

           if target_run.id == run.id and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
             %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
             send(parent, {:db_backend, self(), backend_pid})
             send(parent, {:put_barrier, self(), issue_id})

             receive do
               :proceed -> res
             end
           else
             res
           end
         end
       ]}
    ]) do
      with_planner_db_worker(
        fn ->
          result = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
          send(parent, {:planner_result, self(), result})
        end,
        fn {planner, planner_ref} ->
          created_issue_id =
            receive do
              {:put_barrier, ^planner, issue_id} ->
                issue_id

              {:DOWN, ^planner_ref, :process, ^planner, reason} ->
                flunk(
                  "expected rotation GoalRuns.put_planning_issue/2 barrier; " <>
                    "planner exited #{inspect(reason)}"
                )
            after
              5_000 ->
                flunk("timed out waiting for rotation GoalRuns.put_planning_issue/2 barrier")
            end

          refute created_issue_id == first_id

          # Only database visibility is asserted; issue publications may already have escaped.
          assert Issues.get_issue!(first_id).status == :todo
          assert Repo.get(Issue, created_issue_id) == nil

          with_planner_db_worker(
            fn ->
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})
              result = GoalRuns.stop(run, user)
              send(parent, {:stop_result, self(), result})
            end,
            fn {stopper, stopper_ref} ->
              assert :ok == await_process_blocked_by(stopper, planner, 5_000)
              send(planner, :proceed)

              assert_receive {:planner_result, ^planner, rotate_result}, 5_000
              assert_receive {:DOWN, ^planner_ref, :process, ^planner, :normal}, 5_000
              assert_receive {:stop_result, ^stopper, stop_result}, 5_000
              assert_receive {:DOWN, ^stopper_ref, :process, ^stopper, :normal}, 5_000

              assert {:ok, %GoalRun{status: :ended}} = stop_result

              # Both open: wake; ended run: skip ended; Stop between run and task reads: skip busy.
              assert rotate_result in [
                       %{checked: 1, waked: 1},
                       %{checked: 1, skipped_run_ended: 1},
                       %{checked: 1, skipped_busy: 1}
                     ]

              ended = Repo.get!(GoalRun, run.id)
              assert ended.status == :ended
              assert ended.planning_issue_id == created_issue_id
              assert Issues.get_issue!(first_id).status == :cancelled
              assert Repo.get!(Issue, created_issue_id).status == :cancelled

              refute Repo.exists?(
                       from i in Issue,
                         where:
                           i.company_id == ^company.id and i.origin_type == "backlog_planner" and
                             i.status not in [:done, :cancelled]
                     )
            end
          )
        end
      )
    end
  end

  @tag :capture_log
  test "rotation rolls back database changes when put_planning_issue refuses",
       %{company: company, goal: goal, ceo: ceo} do
    run = GoalRunsFixtures.goal_run!(company, goal)
    assert %{waked: 1} = BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    first_id = Repo.get!(GoalRun, run.id).planning_issue_id
    assert is_binary(first_id)

    wake_query =
      from w in AgentWake,
        where: w.agent_id == ^ceo.id and w.reason == "mission_idle",
        order_by: [asc: w.id]

    wakes_before = Repo.all(wake_query)
    assert [first_wake] = wakes_before
    assert first_wake.issue_id == first_id
    assert first_wake.status == "pending"
    assert first_wake.metadata["goal_run_id"] == run.id
    now = DateTime.utc_now()

    rows =
      for n <- 1..201 do
        %{
          id: Ecto.UUID.generate(),
          body: "Planning note #{n}",
          author_type: "system",
          author_id: "00000000-0000-0000-0000-000000000000",
          issue_id: first_id,
          inserted_at: now,
          updated_at: now
        }
      end

    {201, _} = Repo.insert_all(Cympho.Comments.Comment, rows)

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {GoalRuns, [:passthrough],
       [
         put_planning_issue: fn target_run, issue_id ->
           if target_run.id == run.id,
             do: {:error, :not_running},
             else: passthrough([target_run, issue_id])
         end
       ]}
    ]) do
      assert %{checked: 1, errors: 1, error: :not_running} =
               BacklogPlanner.plan_one_company(company.id, cooldown_ms: 0)
    end

    assert Repo.get!(GoalRun, run.id).planning_issue_id == first_id
    assert Issues.get_issue!(first_id).status == :todo
    assert Repo.all(wake_query) == wakes_before

    assert Repo.aggregate(
             from(i in Issue,
               where: i.company_id == ^company.id and i.origin_type == "backlog_planner"
             ),
             :count
           ) == 1
  end

  defp await_process_blocked_by(worker, blocker, timeout_ms) do
    worker_backend = backend_pid_for(worker, timeout_ms)
    blocker_backend = backend_pid_for(blocker, timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_process_blocked_by(worker, worker_backend, blocker_backend, deadline)
  end

  defp backend_pid_for(pid, timeout_ms) do
    receive do
      {:db_backend, ^pid, backend_pid} -> backend_pid
    after
      timeout_ms -> flunk("database backend was not announced for #{inspect(pid)}")
    end
  end

  defp do_await_process_blocked_by(worker, worker_backend, blocker_backend, deadline) do
    %{rows: [[blocked?]]} =
      Repo.query!("SELECT $1 = ANY(pg_blocking_pids($2))", [blocker_backend, worker_backend])

    cond do
      blocked? ->
        :ok

      not Process.alive?(worker) ->
        {:error, :worker_exited_without_blocking}

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :blocking_timeout}

      true ->
        Process.sleep(10)
        do_await_process_blocked_by(worker, worker_backend, blocker_backend, deadline)
    end
  end
end
