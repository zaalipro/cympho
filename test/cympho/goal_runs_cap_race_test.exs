defmodule Cympho.GoalRunsCapRaceTest do
  @moduledoc """
  The seat cap and Start's seat floor must serialize across real database
  transactions (spec section 9). In the shared sandbox every
  process uses one connection, so missing locks would go unnoticed. Each worker
  checks out its own connection with `sandbox: false`, announces its Postgres
  backend PID, and is verified to block via `pg_blocking_pids`.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Cympho.GoalRunsFixtures
  import Mock

  alias Cympho.{Agents, Companies, Goals, GoalRuns, Repo, Users}
  alias Cympho.Agents.Agent

  @moduletag :capture_log

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)
    unique = System.unique_integer([:positive])
    email = "race-owner-#{unique}@example.com"
    slug = "seat-race-#{unique}"

    # Registered before the first insert and tolerant of a partial setup; the user callback runs last.
    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from u in Cympho.Users.User, where: u.email == ^email)
      end)
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        case Repo.get_by(Cympho.Companies.Company, slug: slug) do
          nil ->
            :ok

          company ->
            agents = Repo.all(from a in Agent, where: a.company_id == ^company.id)

            for agent <- agents do
              case Cympho.AgentHeartbeat.whereis(agent.id) do
                {:ok, pid} ->
                  ref = Process.monitor(pid)
                  Cympho.AgentHeartbeat.stop_for_agent(agent.id)
                  assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

                :error ->
                  :ok
              end
            end

            agent_ids = Enum.map(agents, & &1.id)

            # agent_wakes.agent_id is NOT NULL, despite its nilifying foreign key.
            Repo.delete_all(from w in Cympho.Wakes.AgentWake, where: w.agent_id in ^agent_ids)

            # Hires reference the CEO through created_by_agent_id (no cascade),
            # so they go first; the company delete cascades the rest.
            Repo.delete_all(
              from a in Agent,
                where: a.company_id == ^company.id and not is_nil(a.created_by_agent_id)
            )

            Repo.delete!(company)
        end
      end)
    end)

    {:ok, user} =
      Users.create_user(%{name: "Race owner #{unique}", email: email, password: "password1234"})

    {:ok, company} = Companies.create_company(%{name: "Seat race #{unique}", slug: slug})

    {:ok, _membership} =
      Companies.create_membership(%{company_id: company.id, user_id: user.id, role: "owner"})

    {:ok, ceo} =
      Agents.create_agent(%{name: "Race CEO", role: :ceo, status: :idle, company_id: company.id})

    for n <- 1..2 do
      {:ok, _seat_holder} =
        Agents.create_agent(%{
          name: "Seat holder #{n}",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })
    end

    {:ok, goal} = Goals.create_goal(%{title: "Race goal", company_id: company.id})

    %{company: company, ceo: ceo, goal: goal, user: user}
  end

  test "two concurrent hires at one free seat serialize on the company lock and create one agent",
       %{company: company, ceo: ceo, goal: goal} do
    # Two seats filled, three allowed: one free seat.
    _run = goal_run!(company, goal, %{max_agents: 3})
    parent = self()

    with_mocks([
      {GoalRuns, [:passthrough],
       [
         seats_filled: fn company_id ->
           count = :meck.passthrough([company_id])

           if Process.get(:pause_at_seats_filled) do
             Process.put(:pause_at_seats_filled, false)
             send(parent, {:holder_locked_company, self()})

             receive do
               :release_holder -> :ok
             end
           end

           count
         end
       ]}
    ]) do
      holder =
        start_db_worker(parent, fn ->
          Process.put(:pause_at_seats_filled, true)
          Agents.spawn_agent(%{name: "Racer A", role: :designer, company_id: company.id}, ceo.id)
        end)

      assert_receive {:holder_locked_company, holder_pid}, 5_000
      assert holder_pid == holder.pid

      # FOR NO KEY UPDATE, not plain FOR UPDATE: rows that reference the company can still be inserted.
      assert {:ok, _company} =
               Repo.transaction(fn ->
                 Repo.one!(
                   from c in Cympho.Companies.Company,
                     where: c.id == ^company.id,
                     lock: "FOR KEY SHARE NOWAIT"
                 )
               end)

      contender =
        start_db_worker(parent, fn ->
          Agents.spawn_agent(%{name: "Racer B", role: :marketer, company_id: company.id}, ceo.id)
        end)

      assert :ok = await_process_blocked_by(contender.pid, holder.pid, 5_000)

      send(holder.pid, :release_holder)

      assert {:ok, %Agent{name: "Racer A"}} = Task.await(holder, 10_000)
      assert {:error, {:agent_limit_reached, 3, 3}} = Task.await(contender, 10_000)
    end

    assert GoalRuns.seats_filled(company.id) == 3
  end

  test "hire holds the company lock on an uncapped company while concurrent Start waits and sees the new seat count",
       %{company: company, ceo: ceo, goal: goal, user: user} do
    enable_goal_run_activation!()
    stand_in_stops!()
    parent = self()

    # Stub only audit persistence so immutable audit_events do not block fixture cleanup.
    with_mocks([
      {Cympho.AuditTrail, [:passthrough], [record_event: fn _attrs -> {:ok, :stubbed} end]},
      {GoalRuns, [:passthrough],
       [
         seat_cap: fn company_id ->
           if Process.get(:pause_at_seat_cap) do
             Process.put(:pause_at_seat_cap, false)
             send(parent, {:hire_locked_company, self()})

             receive do
               :release_holder -> :ok
             end
           end

           :meck.passthrough([company_id])
         end
       ]}
    ]) do
      try do
        hire_holder =
          start_db_worker(parent, fn ->
            Process.put(:pause_at_seat_cap, true)

            Agents.spawn_agent(
              %{name: "Uncapped First", role: :designer, company_id: company.id},
              ceo.id
            )
          end)

        assert_receive {:hire_locked_company, holder_pid}, 5_000
        assert holder_pid == hire_holder.pid

        start_waiter =
          start_db_worker(parent, fn ->
            GoalRuns.start(goal, user, race_start_attrs(2))
          end)

        assert :ok = await_process_blocked_by(start_waiter.pid, hire_holder.pid, 5_000)

        send(hire_holder.pid, :release_holder)

        assert {:ok, %Agent{name: "Uncapped First"}} = Task.await(hire_holder, 10_000)
        assert {:error, %Ecto.Changeset{} = changeset} = Task.await(start_waiter, 10_000)

        assert {"must be at least %{number}, the seats filled today", opts} =
                 changeset.errors[:max_agents]

        assert opts[:number] == 3
      after
        stop_db_workers()
      end
    end

    assert GoalRuns.active_run(company.id) == nil
    assert GoalRuns.seats_filled(company.id) == 3
  end

  test "Start holds the company lock on an uncapped company while concurrent hire waits and is refused at the new cap",
       %{company: company, ceo: ceo, goal: goal, user: user} do
    enable_goal_run_activation!()
    stand_in_stops!()
    parent = self()

    with_mocks([
      {Cympho.AuditTrail, [:passthrough], [record_event: fn _attrs -> {:ok, :stubbed} end]},
      {Agents, [:passthrough],
       [
         list_agents_by_company: fn company_id ->
           if Process.get(:pause_at_start_seats, false) and Repo.in_transaction?() do
             Process.put(:pause_at_start_seats, false)
             send(parent, {:start_locked_company, self()})

             receive do
               :release_holder -> :ok
             end
           end

           :meck.passthrough([company_id])
         end
       ]}
    ]) do
      try do
        start_holder =
          start_db_worker(parent, fn ->
            Process.put(:pause_at_start_seats, true)
            GoalRuns.start(goal, user, race_start_attrs(2))
          end)

        assert_receive {:start_locked_company, holder_pid}, 5_000
        assert holder_pid == start_holder.pid

        hire_waiter =
          start_db_worker(parent, fn ->
            Agents.spawn_agent(
              %{name: "Waiter Refused", role: :designer, company_id: company.id},
              ceo.id
            )
          end)

        assert :ok = await_process_blocked_by(hire_waiter.pid, start_holder.pid, 5_000)

        send(start_holder.pid, :release_holder)

        assert {:ok, run} = Task.await(start_holder, 10_000)
        assert run.max_agents == 2
        assert {:error, {:agent_limit_reached, 2, 2}} = Task.await(hire_waiter, 10_000)
      after
        stop_db_workers()
      end
    end

    assert GoalRuns.seats_filled(company.id) == 2
  end

  test "comment then hire waits for Company without holding the acting Issue",
       %{company: company, goal: goal, ceo: ceo} do
    parent = self()

    with_mocks([
      {Cympho.AuditTrail, [:passthrough],
       [record_event: fn _ -> {:ok, %Cympho.AuditTrail.AuditEvent{}} end]},
      {Cympho.AuditTrail.Instrumenter, [:passthrough],
       [record_agent_action: fn _, _, _ -> :ok end]}
    ]) do
      try do
        goal_run!(company, goal, %{max_agents: 3})
        task = goal_task!(company, goal, %{assignee_id: ceo.id, assigned_role: "ceo"})
        {:ok, task} = Cympho.Issues.checkout_issue(task, ceo, :ceo)

        actions = [
          %{"type" => "comment", "body" => "Hire for the launch."},
          %{"type" => "spawn_agent", "name" => "Launch Marketer", "role" => "marketing"}
        ]

        holder =
          start_db_worker(parent, fn ->
            Repo.transaction(fn ->
              Repo.one!(
                from c in Cympho.Companies.Company,
                  where: c.id == ^company.id,
                  lock: "FOR NO KEY UPDATE"
              )

              send(parent, {:holding_company, self()})

              receive do
                :probe ->
                  Repo.one!(
                    from i in Cympho.Issues.Issue,
                      where: i.id == ^task.id,
                      lock: "FOR UPDATE NOWAIT"
                  ).id
              end
            end)
          end)

        holder_pid = holder.pid
        assert_receive {:holding_company, ^holder_pid}, 5_000

        worker =
          start_db_worker(parent, fn -> Cympho.AgentActions.execute(task, ceo, actions) end)

        assert :ok = await_process_blocked_by(worker.pid, holder_pid, 5_000)
        send(holder_pid, :probe)
        task_id = task.id
        assert {:ok, ^task_id} = Task.await(holder, 5_000)

        assert {:ok,
                %{
                  results: [
                    %{type: "comment", comment_id: cid},
                    %{type: "spawn_agent", agent_id: aid}
                  ]
                }} =
                 Task.await(worker, 10_000)

        assert Repo.get!(Cympho.Comments.Comment, cid).issue_id == task_id
        hired = Repo.get!(Agent, aid)

        assert {hired.company_id, hired.created_by_agent_id, hired.role,
                hired.max_concurrent_jobs} ==
                 {company.id, ceo.id, :marketer, 1}
      after
        stop_db_workers()
      end
    end
  end

  defp start_db_worker(parent, fun) do
    task =
      Task.async(fn ->
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

        try do
          announce_backend(parent)
          fun.()
        after
          :ok = Ecto.Adapters.SQL.Sandbox.checkin(Repo)
        end
      end)

    # Unlinked: a crashed worker fails the test through Task.await/2 instead of
    # killing the test process before with_mocks/2 can stop its workers.
    Process.unlink(task.pid)
    Process.put(:db_workers, [task.pid | Process.get(:db_workers, [])])

    # Registered after fixture cleanup, so every worker is gone before row deletion.
    on_exit(fn -> stop_db_worker(task.pid) end)

    task
  end

  # Called inside with_mocks/2, so no worker outlives the audit stub even on a failed assertion.
  defp stop_db_workers, do: Enum.each(Process.get(:db_workers, []), &stop_db_worker/1)

  defp stop_db_worker(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  defp announce_backend(parent) do
    %{rows: [[backend_pid]]} = Repo.query!("SELECT pg_backend_pid()")
    send(parent, {:db_backend, self(), backend_pid})
    :ok
  end

  defp await_process_blocked_by(worker, blocker, timeout_ms) do
    worker_backend = backend_pid_for(worker, timeout_ms)
    blocker_backend = backend_pid_for(blocker, timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_process_blocked_by(worker_backend, blocker_backend, deadline)
  end

  defp backend_pid_for(process, timeout_ms) do
    key = {:db_backend, process}

    case Process.get(key) do
      nil ->
        receive do
          {:db_backend, ^process, backend_pid} ->
            Process.put(key, backend_pid)
            backend_pid
        after
          timeout_ms -> raise "database backend was not announced for #{inspect(process)}"
        end

      backend_pid ->
        backend_pid
    end
  end

  defp do_await_process_blocked_by(worker_backend, blocker_backend, deadline) do
    %{rows: [[blocked?]]} =
      Repo.query!("SELECT $1 = ANY(pg_blocking_pids($2))", [blocker_backend, worker_backend])

    cond do
      blocked? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :blocking_timeout}

      true ->
        Process.sleep(10)
        do_await_process_blocked_by(worker_backend, blocker_backend, deadline)
    end
  end

  defp race_start_attrs(max_agents) do
    stop_on = DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.truncate(:second)

    %{
      "max_agents" => max_agents,
      "max_runs" => 20,
      "spend_limit_usd" => "50",
      "stop_on" => stop_on
    }
  end
end
