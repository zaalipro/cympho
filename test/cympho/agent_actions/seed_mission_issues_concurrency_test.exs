defmodule Cympho.AgentActions.SeedMissionIssuesConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Mock

  alias Cympho.AgentActions
  alias Cympho.Companies.Company
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Repo

  @moduletag :capture_log

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

    {:ok, fixture} =
      Repo.transaction(fn ->
        fixture = GoalRunsFixtures.mission_company!()
        on_exit(fn -> cleanup_seed_fixture(fixture) end)

        {:ok, planning} =
          Issues.create_issue(%{
            title: "Mission Planning",
            status: :todo,
            priority: "high",
            company_id: fixture.company.id,
            goal_id: fixture.goal.id,
            assignee_id: fixture.ceo.id,
            assigned_role: "ceo",
            origin_type: "backlog_planner",
            origin_id: fixture.company.id
          })

        run =
          GoalRunsFixtures.goal_run!(fixture.company, fixture.goal, %{
            planning_issue_id: planning.id
          })

        {:ok, planning} = Issues.checkout_issue(planning, fixture.ceo, :ceo)
        Map.merge(fixture, %{run: run, planning: planning})
      end)

    fixture
  end

  defp cleanup_seed_fixture(fixture) do
    agent_ids = Enum.map(fixture.agents, & &1.id)
    Enum.each(agent_ids, &Cympho.AgentHeartbeat.stop_for_agent/1)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      {:ok, _} =
        Repo.transaction(fn ->
          # Both the deletion and the trigger change roll back together on error.
          Repo.query!("ALTER TABLE audit_events DISABLE TRIGGER audit_events_prevent_delete")

          Repo.delete_all(
            from e in Cympho.AuditTrail.AuditEvent, where: e.company_id == ^fixture.company.id
          )

          Repo.query!("ALTER TABLE audit_events ENABLE TRIGGER audit_events_prevent_delete")
          Repo.delete_all(from w in Cympho.Wakes.AgentWake, where: w.agent_id in ^agent_ids)

          Repo.delete_all(
            from r in Cympho.HeartbeatEngine.Run, where: r.company_id == ^fixture.company.id
          )

          Repo.delete_all(from r in GoalRun, where: r.company_id == ^fixture.company.id)
          Repo.delete_all(from c in Company, where: c.id == ^fixture.company.id)
          Repo.delete_all(from u in Cympho.Users.User, where: u.id == ^fixture.user.id)
        end)
    end)
  end

  test "concurrent Pause wins the company/run lock and refuses the seed cleanly",
       %{goal: goal, ceo: ceo, user: user, run: run, planning: planning} do
    # Keep the existing test name; this barrier holds only the target GoalRun.
    assert {:error, {:seed_goal_run_not_running, :paused}} =
             run_blocked_seed_race(run, goal, ceo, planning, fn ->
               {:ok, _} = GoalRuns.pause(run, user)
             end)

    assert Repo.get!(GoalRun, run.id).status == :paused
    assert Repo.get!(GoalRun, run.id).cycle_count == 0

    refute Repo.exists?(
             from i in Issue, where: i.goal_id == ^goal.id and i.title == "Blocked seed"
           )
  end

  test "concurrent Stop wins the company/run lock and refuses the seed cleanly",
       %{company: company, goal: goal, ceo: ceo, user: user, run: run, planning: planning} do
    assert {:error, {:seed_goal_run_not_running, :ended}} =
             run_blocked_seed_race(company, goal, ceo, planning, fn ->
               {:ok, _} = GoalRuns.finish(run, :owner_stopped, actor: {:user, user.id})
             end)

    assert Repo.get!(GoalRun, run.id).status == :ended
    assert Repo.get!(GoalRun, run.id).cycle_count == 0

    refute Repo.exists?(
             from i in Issue, where: i.goal_id == ^goal.id and i.title == "Blocked seed"
           )
  end

  test "a batch mixing approve_issue before seed_mission_issues locks Company before Issue and avoids deadlock",
       %{company: company, goal: goal, ceo: ceo, planning: planning} do
    {:ok, _released} = Issues.force_release_issue(planning, :blocked)

    spec_task =
      GoalRunsFixtures.goal_task!(company, goal, %{
        assignee_id: ceo.id,
        assigned_role: "ceo",
        monitor_state: %{"spec_review_required" => true, "proposed_role" => "engineer"}
      })

    actions = [
      %{
        "type" => "approve_issue",
        "notes" =>
          "Acceptance criteria: onboarding flow implementation scope is clear. Evidence required: code change or work product plus delivery note. Verification required: focused onboarding smoke check. Definition of done: ready for CTO review with evidence and risk named."
      },
      run_seed_action(goal.id, "Post-approval initiative")
    ]

    assert {:ok,
            %{
              results: [
                %{type: "approve_issue", subtype: "spec_approval"},
                %{type: "seed_mission_issues"}
              ]
            }} =
             run_company_blocked_batch(company, spec_task, ceo, actions, fn ->
               {:ok, checked_out} = Issues.checkout_issue(spec_task, ceo, :ceo)
               {:ok, _released} = Issues.release_issue(checked_out, :todo)
             end)

    assert Repo.exists?(
             from i in Issue,
               where: i.goal_id == ^goal.id and i.title == "Post-approval initiative"
           )
  end

  test "a batch mixing comment before create_issue locks Company before touching the task",
       %{company: company, goal: goal, cto: cto} do
    task =
      GoalRunsFixtures.goal_task!(company, goal, %{assignee_id: cto.id, assigned_role: "cto"})

    {:ok, task} = Issues.checkout_issue(task, cto, :cto)

    actions = [
      %{"type" => "comment", "body" => "Delegating the milestone brief to Product."},
      %{
        "type" => "create_issue",
        "title" => "Scope the next milestone",
        "role" => "product_manager"
      }
    ]

    assert {:ok, %{results: [%{type: "comment"}, %{type: "create_issue", issue_id: child_id}]}} =
             run_company_blocked_batch(company, task, cto, actions)

    child = Issues.get_issue!(child_id)
    assert child.parent_id == task.id
    assert child.title == "Scope the next milestone"
  end

  defp run_company_blocked_batch(company, task, agent, actions, after_issue_lock \\ fn -> :ok end) do
    parent = self()

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {Cympho.AuditTrail.Instrumenter, [:passthrough],
       [record_agent_action: fn _params, _issue, _agent_id -> :ok end]}
    ]) do
      {blocker, blocker_ref} =
        spawn_monitor(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

          try do
            %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:db_backend, self(), backend_pid})

            Repo.transaction(fn ->
              _ =
                Repo.one!(
                  from c in Company, where: c.id == ^company.id, lock: "FOR NO KEY UPDATE"
                )

              send(parent, {:company_locked, self()})

              receive do
                :lock_issue_and_release ->
                  _ =
                    Repo.one!(from i in Issue, where: i.id == ^task.id, lock: "FOR UPDATE NOWAIT")

                  after_issue_lock.()
              end
            end)
          after
            :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
          end
        end)

      on_exit(fn -> stop_seed_test_process(blocker) end)

      try do
        assert_receive {:company_locked, ^blocker}, 5_000

        {worker, worker_ref} =
          spawn_monitor(fn ->
            :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

            try do
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})

              result = AgentActions.execute(task, agent, actions)

              send(parent, {:worker_result, self(), result})
            after
              :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
            end
          end)

        on_exit(fn -> stop_seed_test_process(worker) end)

        try do
          assert :ok == await_process_blocked_by(worker, blocker, 5_000)
          send(blocker, :lock_issue_and_release)

          assert_receive {:DOWN, ^blocker_ref, :process, ^blocker, :normal}, 5_000
          assert_receive {:worker_result, ^worker, result}, 5_000
          assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000

          result
        after
          stop_seed_test_process(worker)
        end
      after
        stop_seed_test_process(blocker)
      end
    end
  end

  defp run_blocked_seed_race(lock_target, goal, ceo, planning, transition_fn) do
    parent = self()

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _attrs -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {Cympho.AuditTrail.Instrumenter, [:passthrough],
       [record_agent_action: fn _params, _issue, _agent_id -> :ok end]}
    ]) do
      {blocker, blocker_ref} =
        spawn_monitor(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

          try do
            %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:db_backend, self(), backend_pid})
            previous_marker = Process.get(:cympho_agent_actions_defer_terminal_effects, :absent)

            {:ok, _} =
              try do
                Process.put(:cympho_agent_actions_defer_terminal_effects, true)

                Repo.transaction(fn ->
                  case lock_target do
                    %Company{id: id} ->
                      Repo.one!(from c in Company, where: c.id == ^id, lock: "FOR NO KEY UPDATE")

                    %GoalRun{id: id} ->
                      Repo.one!(from r in GoalRun, where: r.id == ^id, lock: "FOR UPDATE")
                  end

                  # Retain the existing barrier message; Pause locks only GoalRun.
                  send(parent, {:company_locked, self()})

                  receive do
                    :transition_and_commit -> transition_fn.()
                  end
                end)
              after
                case previous_marker do
                  :absent -> Process.delete(:cympho_agent_actions_defer_terminal_effects)
                  value -> Process.put(:cympho_agent_actions_defer_terminal_effects, value)
                end
              end

            # Stop's finish callback runs after the outer commit and marker restore,
            # while the parent's audit mocks are still installed.
            :ok = Cympho.HeartbeatEngine.flush_deferred_terminal_effects()
          after
            # Also discard callbacks when the transaction raises or rolls back.
            :ok = Cympho.HeartbeatEngine.clear_deferred_terminal_effects()
            :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
          end
        end)

      on_exit(fn -> stop_seed_test_process(blocker) end)

      try do
        assert_receive {:company_locked, ^blocker}, 5_000

        {worker, worker_ref} =
          spawn_monitor(fn ->
            :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

            try do
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:db_backend, self(), backend_pid})

              result =
                AgentActions.execute(planning, ceo, [run_seed_action(goal.id, "Blocked seed")])

              send(parent, {:worker_result, self(), result})
            after
              :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
            end
          end)

        on_exit(fn -> stop_seed_test_process(worker) end)

        try do
          assert :ok == await_process_blocked_by(worker, blocker, 5_000)

          # The batch's company lock must not block inserts that reference the company
          # (contract D46): a key-share lock is refused by FOR UPDATE, not by FOR NO KEY UPDATE.
          assert {:ok, _} =
                   Repo.transaction(fn ->
                     Repo.one!(
                       from c in Company,
                         where: c.id == ^planning.company_id,
                         lock: "FOR KEY SHARE NOWAIT"
                     )
                   end)

          send(blocker, :transition_and_commit)

          assert_receive {:DOWN, ^blocker_ref, :process, ^blocker, :normal}, 5_000
          assert_receive {:worker_result, ^worker, result}, 5_000
          assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 5_000

          result
        after
          stop_seed_test_process(worker)
        end
      after
        stop_seed_test_process(blocker)
      end
    end
  end

  defp stop_seed_test_process(pid) do
    # A new monitor also works when the normal-exit assertion consumed the first DOWN.
    ref = Process.monitor(pid)
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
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
