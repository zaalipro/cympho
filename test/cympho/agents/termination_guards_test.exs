defmodule Cympho.Agents.TerminationGuardsTest do
  use Cympho.DataCase, async: false
  import Mock
  import ExUnit.CaptureLog, only: [with_log: 1]
  alias Cympho.{Agents, AgentGovernance}
  alias Cympho.Agents.Agent
  alias Cympho.AuditTrail.AuditEvent
  alias Cympho.Companies.Company
  alias Cympho.Decisions.{Decision, Executor}
  alias Cympho.GovernanceAuditLogs.GovernanceAuditLog
  alias Cympho.Issues.RehomePaused
  alias Cympho.Notifications.Dispatcher
  alias Cympho.OwnerAttention

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    company = Repo.insert!(%Company{name: "Guards", slug: Ecto.UUID.generate()})

    agent =
      Repo.insert!(%Agent{
        name: "Guarded",
        role: :engineer,
        status: :error,
        company_id: company.id,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    %{company: company, agent: agent}
  end

  for termination_kind <- [:both, :status_only, :governance_only],
      writer <- [:pause, :resume, :governance_pause, :governance_resume, :decision, :status],
      not (writer == :status and termination_kind == :governance_only) do
    @tag writer: writer, termination_kind: termination_kind
    test "#{writer} refuses a #{termination_kind} pretermination snapshot without effects", ctx do
      stale =
        if ctx.writer in [:resume, :governance_resume] do
          ctx.agent
          |> change(
            status: :paused,
            governance_status: "paused",
            pause_reason: "Before",
            paused_at: DateTime.utc_now() |> DateTime.truncate(:second)
          )
          |> Repo.update!()
        else
          ctx.agent
        end

      case ctx.termination_kind do
        :both ->
          assert {:ok, _} = Agents.terminate_agent(stale)

        :status_only ->
          stale |> change(status: :terminated, governance_status: "paused") |> Repo.update!()

        :governance_only ->
          stale |> change(governance_status: "terminated") |> Repo.update!()
      end

      before = Repo.get!(Agent, stale.id)

      case ctx.termination_kind do
        :both ->
          assert before.status == :terminated
          assert before.governance_status == "terminated"

        :status_only ->
          assert before.status == :terminated
          assert before.governance_status == "paused"

        :governance_only ->
          assert before.status == stale.status
          refute before.status == :terminated
          assert before.governance_status == "terminated"
      end

      counts_before = effect_counts(ctx.company.id)
      Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{ctx.company.id}:agents")

      {result, log} =
        with_mocks([
          {RehomePaused, [:passthrough], []},
          {OwnerAttention, [:passthrough], []},
          {Dispatcher, [:passthrough], []}
        ]) do
          result = with_log(fn -> invoke(ctx.writer, stale) end)
          assert_not_called(RehomePaused.rehome_for_paused_agent(:_, :_))
          assert_not_called(OwnerAttention.notify_changed(ctx.company.id))
          assert_not_called(Dispatcher.notify_company_opt_in(ctx.company.id, :_, :_))
          result
        end

      assert result == {:error, :terminated}
      assert Repo.get!(Agent, stale.id) == before
      assert effect_counts(ctx.company.id) == counts_before
      id = stale.id

      refute_receive {event, %Agent{id: ^id}}
                     when event in [:agent_updated, :agent_paused, :agent_resumed],
                     50,
                     "Terminated writer emitted a success event"

      refute log =~ "pause_engineer executed for agent=#{id}"
    end
  end

  test "a status write settles the runtime status of an agent terminated through governance only",
       ctx do
    agent =
      ctx.agent |> change(status: :running, governance_status: "terminated") |> Repo.update!()

    assert {:ok, updated} = Agents.update_agent_status(agent, %{status: :idle})
    assert updated.status == :idle

    stored = Repo.get!(Agent, agent.id)
    assert stored.status == :idle
    assert stored.governance_status == "terminated"

    refute Enum.any?(
             Agents.list_eligible_agents(:engineer, ctx.company.id, []),
             &(&1.id == agent.id)
           )
  end

  test "error recovery heals an agent terminated through governance only, once", ctx do
    agent = ctx.agent |> change(status: :error, governance_status: "terminated") |> Repo.update!()

    assert {:ok, recovered} = Agents.recover_error_status(agent)
    assert recovered.status == :idle

    stored = Repo.get!(Agent, agent.id)
    assert stored.governance_status == "terminated"

    refute Enum.any?(
             Agents.list_eligible_agents(:engineer, ctx.company.id, []),
             &(&1.id == agent.id)
           )
  end

  test "the owner can terminate an agent the board terminated while it was running", ctx do
    agent =
      ctx.agent |> change(status: :running, governance_status: "terminated") |> Repo.update!()

    assert {:ok, _updated} = Agents.update_agent_status(agent, %{status: :idle})
    assert {:ok, terminated} = Agents.terminate_agent(Repo.get!(Agent, agent.id))
    assert terminated.status == :terminated
    assert terminated.governance_status == "terminated"
  end

  test "terminate, pause by id, resume remains terminated and ineligible", ctx do
    assert {:ok, _} = Agents.terminate_agent(ctx.agent)
    before = Repo.get!(Agent, ctx.agent.id)
    pause = Agents.pause_agent(ctx.agent.id, "Late adapter circuit breaker")
    resume = Agents.resume_agent(ctx.agent.id)
    assert pause == {:error, :terminated}
    assert resume == {:error, :terminated}
    assert Repo.get!(Agent, ctx.agent.id) == before
    assert before.status == :terminated
    assert before.governance_status == "terminated"

    refute Enum.any?(
             Agents.list_eligible_agents(:engineer, ctx.company.id, []),
             &(&1.id == ctx.agent.id)
           )
  end

  test "handled refusal permits a later write in the same transaction", ctx do
    assert {:ok, _} = Agents.terminate_agent(ctx.agent)
    before = Repo.get!(Agent, ctx.agent.id)

    assert {:ok, :continued} =
             Repo.transaction(fn ->
               assert {:error, :terminated} =
                        Agents.update_agent_status(ctx.agent, %{status: :idle})

               ctx.company |> change(name: "Continued") |> Repo.update!()
               :continued
             end)

    assert Repo.get!(Company, ctx.company.id).name == "Continued"
    assert Repo.get!(Agent, ctx.agent.id) == before
  end

  defp invoke(:pause, stale), do: Agents.pause_agent(stale, "Late pause", [])
  defp invoke(:resume, stale), do: Agents.resume_agent(stale)
  defp invoke(:status, stale), do: Agents.update_agent_status(stale, %{status: :idle})

  defp invoke(writer, stale) when writer in [:governance_pause, :governance_resume] do
    # A nil actor cannot persist a decision: its changeset requires actor_id.
    actor = {"system", "00000000-0000-0000-0000-000000000000"}

    with_mock Cympho.Repo, [:passthrough],
      get!: fn schema, id ->
        if schema == Agent and id == stale.id, do: stale, else: :meck.passthrough([schema, id])
      end do
      result =
        if writer == :governance_pause,
          do: AgentGovernance.pause_agent(stale.id, [reason: "Late pause"], actor),
          else: AgentGovernance.resume_agent(stale.id, "Late resume", actor)

      assert_called(Cympho.Repo.get!(Agent, stale.id))
      result
    end
  end

  defp invoke(:decision, stale) do
    with_mock Agents, [:passthrough],
      get_agent: fn id ->
        if id == stale.id, do: {:ok, stale}, else: :meck.passthrough([id])
      end do
      result =
        Executor.execute(%Decision{
          id: Ecto.UUID.generate(),
          company_id: stale.company_id,
          decision_key: "pause_engineer:" <> stale.id,
          decision_type: "governance",
          outcome: "paused",
          reasoning: "Late decision"
        })

      assert_called(Agents.get_agent(stale.id))
      result
    end
  end

  defp effect_counts(company_id) do
    %{
      governance_audit_logs:
        Repo.aggregate(
          from(log in GovernanceAuditLog, where: log.company_id == ^company_id),
          :count
        ),
      decisions:
        Repo.aggregate(
          from(decision in Decision, where: decision.company_id == ^company_id),
          :count
        ),
      audit_events:
        Repo.aggregate(from(event in AuditEvent, where: event.company_id == ^company_id), :count)
    }
  end
end

defmodule Cympho.Agents.TerminationGuardContentionTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Cympho.{Agents, Repo}
  alias Cympho.Agents.Agent
  alias Cympho.Companies.Company
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    company_id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(a in Agent, where: a.company_id == ^company_id))
        Repo.delete_all(from(c in Company, where: c.id == ^company_id))
      end)
    end)

    Repo.insert!(%Company{id: company_id, name: "Guard race", slug: company_id})

    agent =
      Repo.insert!(%Agent{
        name: "Contender",
        role: :engineer,
        status: :error,
        company_id: company_id,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    %{agent: agent}
  end

  test "status waits for termination, then refuses the committed row", %{agent: agent} do
    parent = self()

    terminator =
      isolated_task(fn ->
        Repo.transaction(fn ->
          assert {:ok, terminated} = Agents.terminate_agent(agent)
          send(parent, {:termination_written, self()})

          receive do
            :commit -> terminated
          after
            10_000 -> raise "termination barrier timed out"
          end
        end)
      end)

    terminator_pid = terminator.pid

    try do
      assert_receive {:backend, ^terminator_pid, blocker}, 5_000
      assert_receive {:termination_written, ^terminator_pid}, 5_000

      contender =
        isolated_task(fn ->
          Agents.update_agent_status(agent, %{status: :idle})
        end)

      contender_pid = contender.pid

      try do
        assert_receive {:backend, ^contender_pid, worker}, 5_000
        await_blocked(worker, blocker, System.monotonic_time(:millisecond) + 5_000)
        send(terminator_pid, :commit)
        assert {:ok, terminated} = Task.await(terminator, 5_000)
        assert {:error, :terminated} = Task.await(contender, 5_000)
        assert Repo.get!(Agent, agent.id) == terminated
        assert terminated.status == :terminated
        assert terminated.governance_status == "terminated"
      after
        stop_task(contender)
      end
    after
      send(terminator_pid, :commit)
      stop_task(terminator)
    end
  end

  test "eligibility excludes governance termination committed after candidate selection", %{
    agent: agent
  } do
    parent = self()

    terminator =
      isolated_task(fn ->
        Repo.transaction(fn ->
          agent |> Ecto.Changeset.change(governance_status: "terminated") |> Repo.update!()
          send(parent, :termination_written)
          assert_receive :commit, 10_000
        end)
      end)

    contender =
      isolated_task(fn ->
        assert_receive :select, 10_000
        Agents.list_eligible_agents(:engineer, agent.company_id, [])
      end)

    terminator_pid = terminator.pid
    contender_pid = contender.pid

    try do
      assert_receive {:backend, ^terminator_pid, blocker}, 5_000
      assert_receive :termination_written, 5_000
      assert_receive {:backend, ^contender_pid, worker}, 5_000
      send(contender_pid, :select)
      await_blocked(worker, blocker, System.monotonic_time(:millisecond) + 5_000)
      send(terminator_pid, :commit)
      assert {:ok, :commit} = Task.await(terminator, 5_000)
      eligible = Task.await(contender, 5_000)
      stored = Repo.get!(Agent, agent.id)
      assert stored.status == :idle
      assert stored.governance_status == "terminated"
      refute Enum.any?(eligible, &(&1.id == agent.id))
    after
      send(terminator_pid, :commit)
      stop_task(contender)
      stop_task(terminator)
    end
  end

  defp isolated_task(fun) do
    parent = self()

    Task.async(fn ->
      Process.delete(:"$callers")
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
        send(parent, {:backend, self(), backend})
        fun.()
      after
        Sandbox.checkin(Repo)
      end
    end)
  end

  defp await_blocked(worker, blocker, deadline) do
    %{rows: [[blocked]]} =
      Repo.query!(
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_stat_activity
          WHERE datname = current_database() AND pid = $1 AND state = 'active'
            AND $2 = ANY(pg_blocking_pids(pid))
            AND (query LIKE 'SELECT % FROM "agents" AS % WHERE % FOR NO KEY UPDATE'
                 OR query LIKE 'UPDATE "agents" SET %')
        )
        """,
        [worker, blocker]
      )

    cond do
      blocked ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("status writer did not block on the termination transaction")

      true ->
        Process.sleep(10)
        await_blocked(worker, blocker, deadline)
    end
  end

  defp stop_task(task) do
    if Process.alive?(task.pid), do: Task.shutdown(task, :brutal_kill)
  end
end
