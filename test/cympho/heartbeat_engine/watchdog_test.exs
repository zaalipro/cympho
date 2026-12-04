defmodule Cympho.HeartbeatEngine.WatchdogTest do
  # async: false so we can grant the global watchdog process access to our
  # sandbox connection without contention with other tests.
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.Agents
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.HeartbeatEngine.Watchdog
  alias Cympho.Issues
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Recovery.RecoveryAttempt
  alias Cympho.Recovery.RecoveryCase

  setup do
    pid =
      case start_supervised(Cympho.HeartbeatEngine.Watchdog) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    Ecto.Adapters.SQL.Sandbox.allow(Cympho.Repo, self(), pid)
    :ok
  end

  describe "start_link/1" do
    test "starts the watchdog process" do
      assert Process.whereis(Cympho.HeartbeatEngine.Watchdog)
    end
  end

  describe "last_results/0" do
    test "returns initial empty results" do
      results = Watchdog.last_results()
      assert is_map(results)
    end
  end

  describe "check_now/0" do
    test "triggers a check without error" do
      assert :ok = Watchdog.check_now()
      # Sync through the GenServer so the check_now cast has been processed.
      _ = :sys.get_state(Process.whereis(Watchdog))
    end

    test "default due pass honors a persisted five-minute case threshold" do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog case threshold #{System.unique_integer([:positive])}",
          slug: "wd-case-threshold-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog threshold agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog five-minute child",
          status: :todo,
          assignee_id: agent.id,
          company_id: company.id
        })

      {:ok, run} =
        HeartbeatEngine.create_run(%{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: issue.id,
          adapter: "process"
        })

      {:ok, started} = HeartbeatEngine.start_run(run)
      old = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.truncate(:second)

      Repo.update_all(Ecto.Query.from(r in Run, where: r.id == ^started.id),
        set: [last_heartbeat_at: old]
      )

      assert {:ok, case_row} =
               Cympho.Recovery.ensure_case(%{
                 source_type: "heartbeat_run",
                 issue: issue,
                 run: Repo.get!(Run, run.id),
                 stale_threshold_minutes: 5
               })

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      assert Repo.get!(RecoveryCase, case_row.id).state == "recovered"
      assert Repo.get!(Run, run.id).status == "failed"
    end

    test "skips never-started orphaned runs without a company scope" do
      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog Orphan Agent",
          role: :engineer,
          status: :idle
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog orphan run",
          status: :todo,
          assignee_id: agent.id
        })

      {:ok, run} =
        HeartbeatEngine.create_run(%{
          agent_id: agent.id,
          issue_id: issue.id,
          adapter: "process"
        })

      old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
      run |> Ecto.Changeset.change(inserted_at: old) |> Repo.update!()

      assert :ok = Watchdog.check_now()
      # Sync through the GenServer so the check_now cast has been processed.
      _ = :sys.get_state(Process.whereis(Watchdog))

      reloaded = Repo.get!(Run, run.id)
      assert reloaded.status == "pending"
      assert is_nil(reloaded.error_reason)
    end

    test "counts durable checkout recovery once across Watchdog and Dispatcher" do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog Checkout Co #{System.unique_integer([:positive])}",
          slug: "wd-checkout-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog Checkout Agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog durable checkout",
          status: :todo,
          assignee_id: agent.id,
          company_id: company.id
        })

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
      checked_out |> Ecto.Changeset.change(checked_out_at: old) |> Repo.update!()

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      results = Watchdog.last_results()
      assert results.recovery_cases_created == 1
      assert results.recovery_attempts == 1
      assert results.orphaned_issues_recovered >= 1

      recovery_case =
        Repo.one!(
          Ecto.Query.from(c in RecoveryCase,
            where: c.source_type == "issue_checkout" and c.source_id == ^issue.id
          )
        )

      assert Repo.aggregate(
               Ecto.Query.from(a in RecoveryAttempt,
                 where: a.recovery_case_id == ^recovery_case.id
               ),
               :count
             ) == 1

      # A duplicate dispatcher sweep sees no stale source and cannot claim a
      # second attempt or mutate the recovered checkout.
      _ = Dispatcher.recover_orphaned_in_progress()
      _ = Dispatcher.recover_stale_checkouts()

      assert Repo.aggregate(
               Ecto.Query.from(a in RecoveryAttempt,
                 where: a.recovery_case_id == ^recovery_case.id
               ),
               :count
             ) == 1
    end

    test "skips stale runs whose company does not match the issue" do
      {:ok, issue_company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog Issue Scope Co #{System.unique_integer([:positive])}",
          slug: "wd-issue-scope-#{System.unique_integer([:positive])}"
        })

      {:ok, run_company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog Run Scope Co #{System.unique_integer([:positive])}",
          slug: "wd-run-scope-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog Scope Agent",
          role: :engineer,
          status: :idle,
          company_id: issue_company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog mismatched stale run",
          status: :todo,
          assignee_id: agent.id,
          company_id: issue_company.id
        })

      {:ok, run} =
        HeartbeatEngine.create_run(%{
          company_id: issue_company.id,
          agent_id: agent.id,
          issue_id: issue.id,
          adapter: "process"
        })

      # Simulate a corrupted cross-tenant source row at rest; create_run/1
      # correctly rejects this combination at the API boundary.
      run = run |> Ecto.Changeset.change(company_id: run_company.id) |> Repo.update!()

      old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
      run |> Ecto.Changeset.change(inserted_at: old) |> Repo.update!()

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      assert Repo.get!(Run, run.id).status == "pending"

      refute Repo.exists?(
               Ecto.Query.from(c in RecoveryCase,
                 where: c.source_type == "heartbeat_run" and c.source_id == ^run.id
               )
             )
    end

    test "counts run and unbound-checkout recovery cases and attempts" do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog Recovery Co #{System.unique_integer([:positive])}",
          slug: "wd-recovery-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog Recovery Agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog durable stale run",
          status: :todo,
          assignee_id: agent.id,
          company_id: company.id
        })

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)

      {:ok, run} =
        HeartbeatEngine.create_run(%{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: checked_out.id,
          adapter: "process"
        })

      old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
      run |> Ecto.Changeset.change(inserted_at: old) |> Repo.update!()

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      results = Watchdog.last_results()
      assert results.recovery_cases_created == 2
      assert results.recovery_attempts == 2
      assert results.recovery_exhausted == 0

      recovery_case =
        Repo.one!(
          Ecto.Query.from(c in RecoveryCase,
            where: c.source_type == "heartbeat_run" and c.source_id == ^run.id
          )
        )

      assert recovery_case.state == "recovered"

      assert Repo.aggregate(
               Ecto.Query.from(a in RecoveryAttempt,
                 where: a.recovery_case_id == ^recovery_case.id
               ),
               :count
             ) == 1

      checkout_case =
        Repo.one!(
          Ecto.Query.from(c in RecoveryCase,
            where: c.source_type == "issue_checkout" and c.source_id == ^issue.id
          )
        )

      assert checkout_case.state == "recovered"
      assert Repo.get!(Cympho.Issues.Issue, issue.id).status == :todo

      # The dispatcher scanner sees the same source after Watchdog has
      # terminalized it; durable source CAS prevents a duplicate attempt.
      _ = Dispatcher.recover_orphaned_in_progress()
      _ = Dispatcher.recover_stale_checkouts()

      assert Repo.aggregate(
               Ecto.Query.from(a in RecoveryAttempt,
                 where: a.recovery_case_id == ^recovery_case.id
               ),
               :count
             ) == 1
    end

    test "counts a persisted post-claim deferral but not a preflight deferral" do
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog deferred telemetry #{System.unique_integer([:positive])}",
          slug: "wd-deferred-telemetry-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog deferred telemetry agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      make_stale_run = fn suffix ->
        {:ok, issue} =
          Issues.create_issue(%{
            title: "Watchdog deferred #{suffix}",
            status: :todo,
            assignee_id: agent.id,
            company_id: company.id
          })

        {:ok, run} =
          HeartbeatEngine.create_run(%{
            company_id: company.id,
            agent_id: agent.id,
            issue_id: issue.id,
            adapter: "process"
          })

        {:ok, started} = HeartbeatEngine.start_run(run)
        old = DateTime.utc_now() |> DateTime.add(-20, :minute) |> DateTime.truncate(:second)

        Repo.update_all(Ecto.Query.from(r in Run, where: r.id == ^started.id),
          set: [last_heartbeat_at: old]
        )

        {issue, Repo.get!(Run, run.id)}
      end

      {persisted_issue, persisted_run} = make_stale_run.("persisted")
      {_preflight_issue, preflight_run} = make_stale_run.("preflight")

      assert {:ok, persisted_case} =
               Cympho.Recovery.ensure_case(%{
                 source_type: "heartbeat_run",
                 issue: persisted_issue,
                 run: persisted_run
               })

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      assert {:ok, _lease} = Cympho.Recovery.claim_case(persisted_case, now: now)
      persisted_case = Repo.get!(RecoveryCase, persisted_case.id)

      with_mock Cympho.Recovery, [:passthrough],
        recover_stale_run: fn run, _opts ->
          if run.id == persisted_run.id do
            {:ok,
             %{
               run: run,
               outcome: :deferred,
               case: persisted_case,
               recovery: %{cases_created: 0, attempts: 0, outcome: :deferred}
             }}
          else
            assert run.id == preflight_run.id

            {:ok,
             %{
               run: run,
               outcome: :deferred,
               case: nil,
               recovery: %{cases_created: 0, attempts: 0, outcome: :deferred}
             }}
          end
        end do
        assert :ok = Watchdog.check_now()
        _ = :sys.get_state(Process.whereis(Watchdog))
      end

      results = Watchdog.last_results()
      assert results.recovery_attempts == 1
      assert results.recovery_cases_created == 0

      assert Repo.aggregate(
               Ecto.Query.from(a in RecoveryAttempt,
                 where: a.recovery_case_id == ^persisted_case.id
               ),
               :count
             ) == 1
    end

    test "reclaims orphaned :in_progress issues and records results" do
      # Fail-closed same_company? requires a shared non-nil company_id for checkout.
      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Watchdog Orphan Co #{System.unique_integer([:positive])}",
          slug: "wd-orphan-#{System.unique_integer([:positive])}"
        })

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Watchdog Issue Orphan Agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Watchdog orphaned in_progress",
          status: :todo,
          assignee_id: agent.id,
          company_id: company.id
        })

      {:ok, checked_out} = Issues.checkout_issue(issue, agent)
      assert checked_out.status == :in_progress
      assert is_nil(Cympho.Orchestrator.whereis(checked_out.id))

      old = DateTime.utc_now() |> DateTime.add(-16 * 60, :second) |> DateTime.truncate(:second)
      checked_out |> Ecto.Changeset.change(checked_out_at: old) |> Repo.update!()

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.status == :todo
      assert reloaded.assignee_id == agent.id

      results = Watchdog.last_results()
      assert results.orphaned_issues_recovered >= 1
    end
  end

  describe "stranded wake recovery" do
    test "reclaims an expired running wake claim and re-triggers its agent" do
      case start_supervised({Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry}) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Expired Wake Claim Agent",
          role: :engineer,
          status: :idle
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Expired running wake",
          status: :todo,
          assignee_id: agent.id
        })

      {:ok, _wake} =
        Cympho.HeartbeatEngine.WakeupQueue.enqueue(%{
          agent_id: agent.id,
          issue_id: issue.id,
          reason: "issue_commented"
        })

      {:ok, claimed} = Cympho.HeartbeatEngine.WakeupQueue.dequeue(agent.id)

      claimed
      |> Ecto.Changeset.change(%{
        claimed_at: DateTime.add(DateTime.utc_now(), -60 * 60, :second)
      })
      |> Repo.update!()

      {:ok, _} = Registry.register(Cympho.AgentHeartbeat.Registry, agent.id, nil)

      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      assert_receive :heartbeat, 2_000

      reloaded = Repo.get!(Cympho.Wakes.AgentWake, claimed.id)
      assert reloaded.status == "pending"
      assert is_nil(reloaded.claim_token)
      assert Watchdog.last_results().stale_wake_claims_recovered >= 1
    end

    test "re-triggers heartbeats for agents with old pending wakes" do
      case start_supervised({Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry}) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Stranded Wake Agent",
          role: :engineer,
          status: :idle
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Stranded wake issue",
          status: :todo,
          assignee_id: agent.id
        })

      {:ok, wake} =
        Cympho.HeartbeatEngine.WakeupQueue.enqueue(%{
          agent_id: agent.id,
          issue_id: issue.id,
          reason: "issue_commented"
        })

      # Age the wake past the stale threshold — the enqueue broadcast went
      # nowhere because no heartbeat process exists.
      old_time =
        DateTime.utc_now()
        |> DateTime.add(-60 * 60, :second)
        |> DateTime.truncate(:second)

      wake
      |> Ecto.Changeset.change(%{inserted_at: old_time})
      |> Repo.update!()

      # Register self() as the agent's heartbeat process so the watchdog's
      # re-trigger lands here.
      {:ok, _} = Registry.register(Cympho.AgentHeartbeat.Registry, agent.id, nil)

      assert :ok = Watchdog.check_now()

      assert_receive :heartbeat, 2_000
    end

    test "skips paused agents when sweeping stranded wakes" do
      {:ok, agent} =
        Agents.create_agent(%{
          name: "Paused Stranded Agent",
          role: :engineer,
          status: :idle
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Paused stranded issue",
          status: :todo,
          assignee_id: agent.id
        })

      {:ok, wake} =
        Cympho.HeartbeatEngine.WakeupQueue.enqueue(%{
          agent_id: agent.id,
          issue_id: issue.id,
          reason: "issue_commented"
        })

      old_time =
        DateTime.utc_now()
        |> DateTime.add(-60 * 60, :second)
        |> DateTime.truncate(:second)

      wake
      |> Ecto.Changeset.change(%{inserted_at: old_time})
      |> Repo.update!()

      {:ok, _paused} = Agents.pause_agent(agent.id, "operator pause")

      assert Cympho.HeartbeatEngine.WakeupQueue.agent_ids_with_stale_pending(15) == []
    end
  end

  describe "crash resilience" do
    test "a check that raises does not kill the watchdog" do
      pid = Process.whereis(Cympho.HeartbeatEngine.Watchdog)
      assert is_pid(pid)

      # Revoke the watchdog's sandbox access so its DB queries raise, then
      # trigger a check — the rescue in do_check must keep it alive.
      Ecto.Adapters.SQL.Sandbox.mode(Cympho.Repo, :manual)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Watchdog.check_now()
          # Sync through the GenServer to ensure the cast was processed.
          _ = :sys.get_state(pid)
        end)

      Ecto.Adapters.SQL.Sandbox.mode(Cympho.Repo, {:shared, self()})

      assert Process.alive?(pid)
      assert log =~ "check failed"
    end
  end

  describe "unexpected messages" do
    test "catch-all handle_info and handle_cast keep the watchdog alive" do
      pid = Process.whereis(Cympho.HeartbeatEngine.Watchdog)
      assert is_pid(pid)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(pid, :random_garbage_msg)
          GenServer.cast(pid, :random_garbage_cast)
          # Sync through the GenServer so both messages have been processed.
          _ = :sys.get_state(pid)
        end)

      assert Process.alive?(pid)
      assert log =~ "unexpected message"
      assert log =~ "unexpected cast"
      assert log =~ "random_garbage_msg"
      assert log =~ "random_garbage_cast"
    end
  end

  describe "terminated agent heartbeat recovery guard" do
    setup do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Cympho.Companies.create_company(%{
          name: "Terminated recovery #{unique}",
          slug: "terminated-recovery-#{unique}"
        })

      {:ok, issue} =
        Issues.create_issue(%{title: "Terminated recovery task", company_id: company.id})

      %{company: company, issue: issue}
    end

    test "does not restart a missing heartbeat when status is :terminated", %{
      company: company,
      issue: issue
    } do
      start_heartbeat_infra()

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Status Terminated Recovery",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      on_exit(fn -> _ = Cympho.AgentHeartbeat.stop_for_agent(agent.id) end)
      enqueue_stale_running_wake!(agent.id, issue.id)

      agent
      |> Ecto.Changeset.change(status: :terminated)
      |> Repo.update!()

      assert :error = Cympho.AgentHeartbeat.whereis(agent.id)
      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      assert :error = Cympho.AgentHeartbeat.whereis(agent.id)
    end

    test "does not restart a missing heartbeat when governance_status is terminated", %{
      company: company,
      issue: issue
    } do
      start_heartbeat_infra()

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Gov Terminated Recovery",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      on_exit(fn -> _ = Cympho.AgentHeartbeat.stop_for_agent(agent.id) end)
      enqueue_stale_running_wake!(agent.id, issue.id)

      agent
      |> Ecto.Changeset.change(governance_status: "terminated")
      |> Repo.update!()

      assert :error = Cympho.AgentHeartbeat.whereis(agent.id)
      assert :ok = Watchdog.check_now()
      _ = :sys.get_state(Process.whereis(Watchdog))

      assert :error = Cympho.AgentHeartbeat.whereis(agent.id)
    end
  end

  describe "goal run tick" do
    alias Cympho.GoalRuns.GoalRun
    alias Cympho.GoalRunsFixtures

    test "a raising check does not stop the tick from ending a run past its stop date" do
      pid = Process.whereis(Watchdog)
      test_pid = self()

      if ref = Map.get(:sys.get_state(pid), :goal_run_tick_ref) do
        assert is_integer(Process.cancel_timer(ref))
      end

      ctx = GoalRunsFixtures.mission_company!()
      user_id = ctx.user.id
      Cympho.Users.ensure_default_prefs(user_id)
      subject = "Hands-off run ended: " <> GoalRun.reason_label(:deadline)
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        GoalRunsFixtures.goal_run!(ctx.company, ctx.goal, %{
          started_at: DateTime.add(now, -120, :second),
          stop_on: DateTime.add(now, -60, :second)
        })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mocks([
            {Cympho.Recovery, [:passthrough],
             [
               process_due: fn _opts ->
                 send(test_pid, {:process_due_entered, self()})
                 raise "boom"
               end
             ]},
            {Cympho.Notifications, [:passthrough],
             [
               notify_async: fn notification_subject, _body, target_user_id, _metadata ->
                 send(test_pid, {:notify_enqueued, target_user_id, notification_subject})
                 {:ok, self()}
               end
             ]}
          ]) do
            assert :ok = Watchdog.check_now()
            _ = :sys.get_state(pid, :infinity)
            assert_received {:process_due_entered, ^pid}
            assert %GoalRun{status: :running} = Repo.get!(GoalRun, run.id)

            send(pid, :goal_run_tick)
            _ = :sys.get_state(pid, :infinity)
          end
        end)

      assert_received {:notify_enqueued, ^user_id, ^subject}
      refute_received {:notify_enqueued, _, _}
      assert log =~ "check failed"
      assert Process.alive?(pid)
      assert %GoalRun{status: :ended, stop_reason: :deadline} = Repo.get!(GoalRun, run.id)
    end

    test "init schedules the first tick in 30 s and each tick re-arms at 60 s, even on failure" do
      pid = Process.whereis(Watchdog)

      init_ref = :sys.get_state(pid).goal_run_tick_ref
      assert is_reference(init_ref)
      assert Process.read_timer(init_ref) in 25_001..30_000

      with_mock Cympho.GoalRuns, [:passthrough], tick_all: fn -> :ok end do
        send(pid, :goal_run_tick)
        ok_ref = :sys.get_state(pid).goal_run_tick_ref
        assert Process.read_timer(init_ref) == false
        assert is_reference(ok_ref)
        assert ok_ref != init_ref
        assert Process.read_timer(ok_ref) in 55_001..60_000
      end

      for {failure, phrase} <- [
            {fn -> raise "boom" end, "Watchdog: goal run tick failed, will retry next tick"},
            {fn -> exit(:boom) end, "Watchdog: goal run tick aborted, will retry next tick"},
            {fn -> throw(:boom) end, "Watchdog: goal run tick aborted, will retry next tick"}
          ] do
        previous_ref = :sys.get_state(pid).goal_run_tick_ref

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            with_mock Cympho.GoalRuns, [:passthrough], tick_all: failure do
              send(pid, :goal_run_tick)
              ref = :sys.get_state(pid).goal_run_tick_ref
              assert Process.read_timer(previous_ref) == false
              assert is_reference(ref)
              assert ref != previous_ref
              assert Process.read_timer(ref) in 55_001..60_000
            end
          end)

        assert log =~ phrase
      end

      assert Process.alive?(pid)
    end

    test "tick cancels and re-arms before sweeping once, and stays separate from ordinary checks" do
      pid = Process.whereis(Watchdog)
      test_pid = self()

      with_mock Cympho.GoalRuns, [:passthrough],
        tick_all: fn ->
          send(test_pid, {:tick_all_called, self()})
          :ok
        end do
        assert :ok = Watchdog.check_now()
        _ = :sys.get_state(pid, :infinity)
        send(pid, :check)
        _ = :sys.get_state(pid, :infinity)
        refute_received {:tick_all_called, _}, "ordinary check must not call GoalRuns.tick_all/0"

        send(pid, :goal_run_tick)
        _ = :sys.get_state(pid, :infinity)
        assert_received {:tick_all_called, ^pid}
        refute_received {:tick_all_called, _}, "goal_run_tick must call GoalRuns.tick_all/0 once"
      end

      before_state = :sys.get_state(pid, :infinity)
      live_ref = before_state.goal_run_tick_ref
      assert before_state.check_count >= 2
      assert before_state.last_results != %{}
      assert is_integer(Process.read_timer(live_ref))

      with_mock Cympho.GoalRuns, [:passthrough],
        tick_all: fn ->
          entered_ms = System.monotonic_time(:millisecond)
          old_remaining = Process.read_timer(live_ref)
          Process.sleep(300)
          send(test_pid, {:tick_entered, self(), old_remaining, entered_ms})
          :ok
        end do
        send(pid, :goal_run_tick)
        after_state = :sys.get_state(pid, :infinity)
        t_before_read = System.monotonic_time(:millisecond)
        new_remaining = Process.read_timer(after_state.goal_run_tick_ref)

        assert_received {:tick_entered, ^pid, false, entered_ms}

        refute_received {:tick_entered, _, _, _},
                        "goal_run_tick must call GoalRuns.tick_all/0 once"

        assert after_state.goal_run_tick_ref != live_ref
        assert is_integer(new_remaining)
        assert t_before_read + new_remaining <= entered_ms + 60_050
        assert after_state.check_count == before_state.check_count
        assert after_state.last_results == before_state.last_results
      end
    end

    test "tick failure and abort logs emit error level with goal_runs metadata" do
      pid = Process.whereis(Watchdog)

      log_opts = [
        format: "[$level] $message $metadata\n",
        metadata: [:component, :kind, :error]
      ]

      raise_log =
        ExUnit.CaptureLog.capture_log(log_opts, fn ->
          with_mock Cympho.GoalRuns, [:passthrough], tick_all: fn -> raise "tick boom" end do
            send(pid, :goal_run_tick)
            _ = :sys.get_state(pid, :infinity)
          end
        end)

      assert raise_log =~ "[error] Watchdog: goal run tick failed, will retry next tick"
      assert raise_log =~ "component=goal_runs"
      assert raise_log =~ "error="
      assert raise_log =~ "tick boom"

      for {abort, expected_kind} <- [
            {fn -> exit(:boom_exit) end, "exit"},
            {fn -> throw(:boom_throw) end, "throw"}
          ] do
        abort_log =
          ExUnit.CaptureLog.capture_log(log_opts, fn ->
            with_mock Cympho.GoalRuns, [:passthrough], tick_all: abort do
              send(pid, :goal_run_tick)
              _ = :sys.get_state(pid, :infinity)
            end
          end)

        assert abort_log =~ "[error] Watchdog: goal run tick aborted, will retry next tick"
        assert abort_log =~ "component=goal_runs"
        assert abort_log =~ "kind=#{expected_kind}"
        assert abort_log =~ "error=:boom_#{expected_kind}"
      end

      assert Process.alive?(pid)
    end

    test "the tick is its own message, not an unexpected one" do
      pid = Process.whereis(Watchdog)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(pid, :goal_run_tick)
          _ = :sys.get_state(pid, :infinity)
        end)

      assert Process.alive?(pid)
      refute log =~ "unexpected message"
    end
  end

  defp enqueue_stale_running_wake!(agent_id, issue_id) do
    {:ok, _wake} =
      Cympho.HeartbeatEngine.WakeupQueue.enqueue(%{
        agent_id: agent_id,
        issue_id: issue_id,
        reason: "issue_commented"
      })

    {:ok, claimed} = Cympho.HeartbeatEngine.WakeupQueue.dequeue(agent_id)
    old_time = DateTime.utc_now() |> DateTime.add(-60, :minute)

    claimed
    |> Ecto.Changeset.change(%{claimed_at: old_time})
    |> Repo.update!()
  end

  defp start_heartbeat_infra do
    case start_supervised({Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    case start_supervised(
           {DynamicSupervisor, strategy: :one_for_one, name: Cympho.AgentHeartbeat.Supervisor}
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end
end

defmodule Cympho.HeartbeatEngine.WatchdogConcurrencyTest do
  use ExUnit.Case, async: false

  import Cympho.WaitHelpers
  import Ecto.Query
  import Mock
  alias Cympho.{AgentHeartbeat, Agents, Companies, Issues, Repo}
  alias Cympho.Agents.Agent
  alias Cympho.HeartbeatEngine.{WakeupQueue, Watchdog}
  alias Cympho.Wakes.AgentWake

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    # Register restore first so row cleanup runs before it in reverse on_exit order.
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual) end)

    case start_supervised({Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    case start_supervised(
           {DynamicSupervisor, strategy: :one_for_one, name: Cympho.AgentHeartbeat.Supervisor}
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    case start_supervised(Watchdog) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{
        name: "Watchdog Race Co #{unique}",
        slug: "watchdog-race-#{unique}"
      })

    on_exit(fn ->
      issue_ids = from(i in Issues.Issue, where: i.company_id == ^company.id, select: i.id)
      Repo.delete_all(from(w in AgentWake, where: w.issue_id in subquery(issue_ids)))
      Repo.delete_all(from(i in Issues.Issue, where: i.company_id == ^company.id))
      Repo.delete_all(from(a in Agent, where: a.company_id == ^company.id))
      Repo.delete_all(from(c in Companies.Company, where: c.id == ^company.id))
    end)

    {:ok, issue} = Issues.create_issue(%{title: "Watchdog race issue", company_id: company.id})

    %{company: company, issue: issue}
  end

  test "watchdog restart_heartbeat blocks on row lock and skips terminated agents after commit",
       %{company: company, issue: issue} do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Watchdog Race Agent A",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    on_exit(fn -> _ = AgentHeartbeat.stop_for_agent(agent.id) end)

    {:ok, _} =
      WakeupQueue.enqueue(%{agent_id: agent.id, issue_id: issue.id, reason: "issue_commented"})

    {:ok, claimed} = WakeupQueue.dequeue(agent.id)
    old_time = DateTime.utc_now() |> DateTime.add(-60, :minute)
    claimed |> Ecto.Changeset.change(%{claimed_at: old_time}) |> Repo.update!()

    parent = self()

    locker =
      spawn_link(fn ->
        Repo.transaction(fn ->
          locked = Repo.one!(from(a in Agent, where: a.id == ^agent.id, lock: "FOR UPDATE"))
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:locker_ready, backend_pid})

          receive do
            :commit_termination ->
              now = DateTime.utc_now() |> DateTime.truncate(:second)

              locked
              |> Ecto.Changeset.change(%{
                status: :terminated,
                governance_status: "terminated",
                terminated_at: now
              })
              |> Repo.update!()
          end
        end)

        send(parent, :locker_committed)
      end)

    assert_receive {:locker_ready, blocker_pid}, 5_000
    assert :ok = Watchdog.check_now()

    await_blocked_by(blocker_pid, 5_000)
    send(locker, :commit_termination)
    assert_receive :locker_committed, 5_000

    _ = :sys.get_state(Process.whereis(Watchdog))
    assert :error = AgentHeartbeat.whereis(agent.id)
  end

  test "concurrent terminate waits behind heartbeat start lock and stops the new child", %{
    company: company,
    issue: issue
  } do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Watchdog Race Agent B",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    on_exit(fn -> _ = AgentHeartbeat.stop_for_agent(agent.id) end)

    {:ok, _} =
      WakeupQueue.enqueue(%{agent_id: agent.id, issue_id: issue.id, reason: "issue_commented"})

    {:ok, claimed} = WakeupQueue.dequeue(agent.id)
    old_time = DateTime.utc_now() |> DateTime.add(-60, :minute)
    claimed |> Ecto.Changeset.change(%{claimed_at: old_time}) |> Repo.update!()
    parent = self()

    with_mock AgentHeartbeat, [:passthrough],
      start_for_agent: fn agent_id ->
        result = apply(:meck_util.original_name(AgentHeartbeat), :start_for_agent, [agent_id])

        if agent_id == agent.id do
          %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:starter_ready, self(), backend_pid})

          receive do
            :release_start -> :ok
          end
        end

        result
      end do
      assert :ok = Watchdog.check_now()
      assert_receive {:starter_ready, starter, blocker_pid}, 5_000
      assert {:ok, pid} = AgentHeartbeat.whereis(agent.id)
      ref = Process.monitor(pid)

      terminator = Task.async(fn -> Agents.terminate_agent(agent) end)

      try do
        await_blocked_by(blocker_pid, 5_000)
      after
        send(starter, :release_start)
        _ = :sys.get_state(Process.whereis(Watchdog))
      end

      assert {:ok, terminated} = Task.await(terminator, 5_000)
      assert terminated.status == :terminated
      assert terminated.governance_status == "terminated"
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
      wait_until(fn -> assert :error = AgentHeartbeat.whereis(agent.id) end)
    end
  end

  test "stops a heartbeat started before a lost restart transaction", %{
    company: company,
    issue: issue
  } do
    {:ok, agent} =
      Agents.create_agent(%{
        name: "Watchdog Lost Transaction Agent",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    on_exit(fn -> _ = AgentHeartbeat.stop_for_agent(agent.id) end)

    {:ok, _} =
      WakeupQueue.enqueue(%{agent_id: agent.id, issue_id: issue.id, reason: "issue_commented"})

    {:ok, claimed} = WakeupQueue.dequeue(agent.id)
    old_time = DateTime.utc_now() |> DateTime.add(-60, :minute)
    claimed |> Ecto.Changeset.change(%{claimed_at: old_time}) |> Repo.update!()
    parent = self()
    watchdog = Process.whereis(Watchdog)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        with_mock AgentHeartbeat, [:passthrough],
          start_for_agent: fn agent_id ->
            if agent_id == agent.id do
              %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:starter_ready, self(), backend_pid})

              receive do
                :release_start -> :ok
              end

              result =
                apply(:meck_util.original_name(AgentHeartbeat), :start_for_agent, [agent_id])

              send(parent, {:heartbeat_started, result})

              receive do
                :finish_start -> result
              end
            else
              apply(:meck_util.original_name(AgentHeartbeat), :start_for_agent, [agent_id])
            end
          end do
          assert :ok = Watchdog.check_now()
          assert_receive {:starter_ready, ^watchdog, blocker_pid}, 5_000

          {started_pid, ref} =
            try do
              try do
                assert :error = AgentHeartbeat.whereis(agent.id)
                terminate_backend!(blocker_pid)
                terminator = Task.async(fn -> Agents.terminate_agent(agent) end)
                assert {:ok, terminated} = Task.await(terminator, 5_000)
                assert terminated.status == :terminated
                assert terminated.governance_status == "terminated"
              after
                send(watchdog, :release_start)
              end

              assert_receive {:heartbeat_started, {:ok, started_pid}}, 5_000
              {started_pid, Process.monitor(started_pid)}
            after
              send(watchdog, :finish_start)
              _ = :sys.get_state(watchdog)
            end

          refute Process.alive?(started_pid), "started heartbeat survived transaction failure"
          assert_receive {:DOWN, ^ref, :process, ^started_pid, _reason}, 1_000
          wait_until(fn -> assert :error = AgentHeartbeat.whereis(agent.id) end)
          assert Repo.get!(Agent, agent.id).status == :terminated
          assert Repo.get!(Agent, agent.id).governance_status == "terminated"
          assert Process.alive?(watchdog)
          assert :ok = Watchdog.check_now()
          _ = :sys.get_state(watchdog)
        end
      end)

    assert log =~ "Watchdog: failed to restart heartbeat process"
    refute log =~ "Watchdog: check failed"
  end

  defp terminate_backend!(backend_pid) do
    %{rows: [[true]]} = Repo.query!("SELECT pg_terminate_backend($1)", [backend_pid])

    wait_until(fn ->
      assert %{rows: [[0]]} =
               Repo.query!("SELECT count(*) FROM pg_stat_activity WHERE pid = $1", [backend_pid])
    end)
  end

  defp await_blocked_by(blocker_pid, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_blocked_by(blocker_pid, deadline)
  end

  defp do_await_blocked_by(blocker_pid, deadline) do
    # Deliberately match the adapter's SQL: any blocked backend is not proof of this lock.
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*) FROM pg_stat_activity
        WHERE datname = current_database() AND state = 'active'
          AND $1 = ANY(pg_blocking_pids(pid))
          AND query LIKE 'SELECT % FROM "agents" AS % WHERE % FOR UPDATE'
        """,
        [blocker_pid]
      )

    cond do
      count > 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("worker did not block on row lock")

      true ->
        Process.sleep(10)
        do_await_blocked_by(blocker_pid, deadline)
    end
  end
end
