defmodule Cympho.AgentActions.CompleteGoalConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Mock

  alias Cympho.AgentActions
  alias Cympho.Companies.Company
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GoalRunsFixtures
  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    {:ok, fixture} =
      Repo.transaction(fn ->
        fixture = GoalRunsFixtures.mission_company!()
        on_exit(fn -> cleanup_fixture(fixture) end)
        fixture
      end)

    for issue <- fixture.seed_issues do
      {:ok, _} = Issues.transition_issue(issue, :cancelled)
    end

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
      GoalRunsFixtures.goal_run!(fixture.company, fixture.goal, %{planning_issue_id: planning.id})

    {:ok, planning} = Issues.checkout_issue(planning, fixture.ceo, :ceo)

    done =
      GoalRunsFixtures.goal_task!(fixture.company, fixture.goal, %{
        title: "Publish the pricing page",
        status: :in_progress
      })

    {:ok, done} = Issues.transition_issue(done, :done)

    Map.merge(fixture, %{run: run, planning: planning, done: done})
  end

  test "completion waits at company entry and sees the holder's Pause without ending the goal, task or run",
       fixture do
    run_id = fixture.run.id
    :ok = GoalRuns.subscribe(fixture.company.id)

    assert {:error, :complete_goal_no_running_run} =
             pause_while_completion_waits(fixture, fixture.company)

    assert_paused_without_completion(fixture)
    refute_receive {:audit_event, %{event_type: "goal_run_ended"}}
    # Drain the pause broadcast; no second (ended) broadcast may follow.
    assert_receive {:goal_run_changed, ^run_id}, 5_000
    refute_receive {:goal_run_changed, ^run_id}
  end

  test "completion waits for the run lock before changing the goal and observes the holder's Pause",
       fixture do
    assert {:error, :complete_goal_no_running_run} =
             pause_while_completion_waits(fixture, fixture.run)

    assert_paused_without_completion(fixture)
  end

  test "concurrent Pause and complete_goal serialize without a dual win", fixture do
    start = make_ref()

    with_audit_mocks(fn ->
      with_db_worker(
        fn ->
          receive do
            ^start -> complete_goal(fixture)
          after
            15_000 -> raise "timed out waiting to complete the goal"
          end
        end,
        fn {completer, _} = complete_worker ->
          with_db_worker(
            fn ->
              receive do
                ^start -> GoalRuns.pause(fixture.run, fixture.user)
              after
                15_000 -> raise "timed out waiting to pause the run"
              end
            end,
            fn {pauser, _} = pause_worker ->
              # Release both only after they have independent database connections.
              backend_pid_for(completer, 5_000)
              backend_pid_for(pauser, 5_000)
              send(completer, start)
              send(pauser, start)

              case {await_worker(complete_worker), await_worker(pause_worker)} do
                {{:error, :complete_goal_no_running_run}, {:ok, %GoalRun{status: :paused}}} ->
                  assert_paused_without_completion(fixture)

                {{:ok, _}, {:error, :not_running}} ->
                  assert {:ok, %{status: "completed"}} =
                           Goals.get_company_goal(fixture.company.id, fixture.goal.id)

                  assert %GoalRun{status: :ended, stop_reason: :goal_met} =
                           Repo.get!(GoalRun, fixture.run.id)

                  completed_planning = Issues.get_issue!(fixture.planning.id)
                  assert completed_planning.status == :done
                  assert is_nil(completed_planning.assignee_id)

                other ->
                  flunk("unexpected serialization outcome: #{inspect(other)}")
              end
            end
          )
        end
      )
    end)
  end

  defp pause_while_completion_waits(fixture, lock_target) do
    parent = self()

    with_audit_mocks(fn ->
      with_db_worker(
        fn ->
          Repo.transaction(fn ->
            case lock_target do
              %Company{id: id} ->
                Repo.one!(from c in Company, where: c.id == ^id, lock: "FOR NO KEY UPDATE")

              %GoalRun{id: id} ->
                Repo.one!(from r in GoalRun, where: r.id == ^id, lock: "FOR UPDATE")
            end

            send(parent, {:locked, self()})

            receive do
              :pause_and_commit -> GoalRuns.pause(fixture.run, fixture.user)
            after
              15_000 -> raise "timed out waiting to pause and commit"
            end
          end)
        end,
        fn {blocker, _} = holder ->
          assert_receive {:locked, ^blocker}, 5_000

          with_db_worker(fn -> complete_goal(fixture) end, fn {worker, _} = completer ->
            assert :ok == await_process_blocked_by(worker, blocker, 5_000)

            case lock_target do
              %Company{} ->
                # The batch is waiting at entry, before taking the run lock.
                Repo.one!(
                  from r in GoalRun, where: r.id == ^fixture.run.id, lock: "FOR UPDATE NOWAIT"
                )

              %GoalRun{} ->
                # A late wait at finish/3 would look identical to pg_blocking_pids,
                # but the completion would already hold a write lock on the goal.
                Repo.one!(
                  from g in Goals.Goal, where: g.id == ^fixture.goal.id, lock: "FOR UPDATE NOWAIT"
                )
            end

            send(blocker, :pause_and_commit)
            assert {:ok, {:ok, %GoalRun{status: :paused}}} = await_worker(holder)
            await_worker(completer)
          end)
        end
      )
    end)
  end

  defp complete_goal(fixture) do
    AgentActions.execute(fixture.planning, fixture.ceo, [
      %{
        "type" => "complete_goal",
        "goal_id" => fixture.goal.id,
        "evidence" => "#{fixture.done.identifier} is live."
      }
    ])
  end

  defp assert_paused_without_completion(fixture) do
    assert {:ok, %{status: "active"}} =
             Goals.get_company_goal(fixture.company.id, fixture.goal.id)

    assert %GoalRun{status: :paused, stop_reason: nil} = Repo.get!(GoalRun, fixture.run.id)
    planning = Issues.get_issue!(fixture.planning.id)
    assert planning.status == :in_progress
    assert planning.assignee_id == fixture.ceo.id
  end

  defp with_audit_mocks(fun) do
    parent = self()

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [
         record_event: fn attrs ->
           send(parent, {:audit_event, attrs})
           {:ok, %Cympho.AuditTrail.AuditEvent{}}
         end
       ]},
      {Cympho.AuditTrail.Instrumenter, [:passthrough],
       [record_agent_action: fn _params, _issue, _agent_id -> :ok end]}
    ]) do
      fun.()
    end
  end

  defp with_db_worker(work, during) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:db_backend, self(), backend_pid})
          send(parent, {:worker_result, self(), work.()})
        after
          :ok = Sandbox.checkin(Repo)
        end
      end)

    on_exit(fn -> stop_process(pid) end)

    try do
      during.({pid, ref})
    after
      stop_process(pid)
    end
  end

  defp await_worker({pid, ref}) do
    assert_receive {:worker_result, ^pid, result}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    result
  end

  defp stop_process(pid) do
    ref = Process.monitor(pid)
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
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

  defp cleanup_fixture(fixture) do
    agent_ids = Enum.map(fixture.agents, & &1.id)
    Enum.each(agent_ids, &Cympho.AgentHeartbeat.stop_for_agent/1)

    Sandbox.unboxed_run(Repo, fn ->
      {:ok, _} =
        Repo.transaction(fn ->
          # The two audit writers stay mocked until every worker exits, so no
          # immutable audit row needs deleting and its trigger stays enabled.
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
end
