defmodule Cympho.GoalRunsTest do
  use Cympho.DataCase, async: false

  import Cympho.GoalRunsFixtures
  import ExUnit.CaptureLog
  import Mock

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.AuditTrail
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Goals.Goal
  alias Cympho.HeartbeatEngine
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.OwnerAttention
  alias Cympho.Users
  alias Cympho.Wakes.AgentWake
  alias Cympho.Workspaces
  alias Cympho.Workspaces.Drivers.Fake

  setup do
    enable_goal_run_activation!()
    mission_company!()
  end

  describe "start/3" do
    setup do
      stand_in_stops!()
      :ok
    end

    @tag :goal_activation_gate
    test "disabled activation refuses Start without acknowledging, lifting the CEO or planning",
         %{company: company, goal: goal, user: user, ceo: ceo} do
      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: DateTime.add(now(), -30, :second)
        })

      pause!(ceo, "Provider circuit breaker paused this agent after rate limits.")
      member = member!(company)
      assert GoalRuns.start_blocker(goal, user) == nil
      Application.put_env(:cympho, :goal_run_activation_enabled?, false)

      assert GoalRuns.start_blocker(goal, member) == :forbidden
      assert {:error, :forbidden} = GoalRuns.start(goal, member, valid_attrs())
      assert {:error, :goal_runs_off} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :goal_runs_off
      assert [persisted] = Repo.all(from(r in GoalRun, where: r.company_id == ^company.id))
      assert persisted.id == old.id
      assert persisted.acknowledged_at == nil
      assert Repo.reload!(ceo).status == :paused
      refute_received {:plan_company, _}

      for event <- ["goal_run_started", "goal_run_acknowledged"] do
        assert {[], 0} = AuditTrail.list_company_events(company.id, event_type: event)
      end
    end

    @tag :goal_activation_gate
    test "Start fails closed when activation config is absent", %{goal: goal, user: user} do
      Application.delete_env(:cympho, :goal_run_activation_enabled?)
      assert GoalRuns.start_blocker(goal, user) == :goal_runs_off
      assert {:error, :goal_runs_off} = GoalRuns.start(goal, user, valid_attrs())
    end

    @tag :goal_activation_gate
    test "Start rechecks activation after acquiring the company lock", %{goal: goal, user: user} do
      capture_repo_queries(
        fn ->
          assert {:error, :goal_runs_off} = GoalRuns.start(goal, user, valid_attrs())
        end,
        fn sql ->
          if sql =~ ~s(FROM "companies") and sql =~ "FOR NO KEY UPDATE" do
            Application.put_env(:cympho, :goal_run_activation_enabled?, false)
          end
        end
      )
    end

    test "inserts a running run, acknowledges the goal's ended run, audits, broadcasts and kicks the planner",
         %{company: company, project: project, goal: goal, user: user} do
      company_id = company.id

      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now(), -30 * 86_400, :second),
          ended_at: DateTime.add(now(), -86_400, :second)
        })

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other historical mission",
          company_id: company.id,
          project_id: project.id
        })

      other_goal_run =
        goal_run!(company, other_goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now(), -20 * 86_400, :second),
          ended_at: DateTime.add(now(), -2 * 86_400, :second)
        })

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign #{unique}", slug: "foreign-ack-#{unique}"})

      # A historical cross-company goal link must not be acknowledged by this Start.
      foreign =
        goal_run!(foreign_company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now()
        })

      :ok = GoalRuns.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)

      assert GoalRuns.start_blocker(goal, user) == nil
      assert {:ok, %GoalRun{} = run} = GoalRuns.start(goal, user, valid_attrs())

      assert run.status == :running
      assert run.company_id == company.id
      assert run.goal_id == goal.id
      assert run.started_by_user_id == user.id
      assert run.max_agents == 6
      assert run.max_runs == 100
      assert Decimal.eq?(run.spend_limit_usd, Decimal.new("50"))
      assert run.idle_since == run.started_at
      assert run.last_ticked_at == run.started_at
      assert run.cycle_count == 0
      assert run.planning_issue_id == nil

      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.get!(GoalRun, old.id)
      assert Repo.get!(GoalRun, foreign.id).acknowledged_at == nil
      assert Repo.get!(GoalRun, other_goal_run.id).acknowledged_at == nil

      run_id = run.id
      old_id = old.id
      other_goal_run_id = other_goal_run.id
      assert_receive {:plan_company, ^company_id}
      assert_receive {:goal_run_changed, ^old_id}
      assert_receive {:goal_run_changed, ^run_id}
      refute_receive {:goal_run_changed, ^other_goal_run_id}
      assert_receive {:owner_attention_changed, ^company_id}

      assert {[started], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_started")

      assert started.actor_type == "user"
      assert started.actor_id == user.id
      assert started.resource_id == goal.id
      assert started.payload["run_id"] == run.id

      assert {[acknowledged], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_acknowledged")

      assert acknowledged.payload["run_id"] == old.id
    end

    test "acknowledges all unseen ends of this goal and preserves an earlier acknowledgement",
         %{company: company, goal: goal, user: user} do
      t = now()
      seen_at = DateTime.add(t, -9_000, :second)

      seen =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -10_000, :second),
          ended_at: seen_at,
          acknowledged_at: seen_at
        })

      unseen =
        for start_offset <- [-8_000, -6_000] do
          goal_run!(company, goal, %{
            status: :ended,
            stop_reason: :deadline,
            started_at: DateTime.add(t, start_offset, :second),
            ended_at: DateTime.add(t, start_offset + 1_000, :second)
          })
        end

      assert {:ok, run} = GoalRuns.start(goal, user, valid_attrs())
      assert Repo.reload!(seen).acknowledged_at == seen_at
      for older <- unseen, do: assert(Repo.reload!(older).acknowledged_at == run.started_at)
    end

    test "takes YYYY-MM-DD and Date stop dates at the start's time of day",
         %{goal: goal, user: user} do
      date = Date.add(Date.utc_today(), 14)

      assert {:ok, run} =
               GoalRuns.start(goal, user, valid_attrs(%{"stop_on" => Date.to_iso8601(date)}))

      assert DateTime.to_date(run.stop_on) == date
      assert DateTime.to_time(run.stop_on) == DateTime.to_time(run.started_at)

      Repo.delete!(run)

      assert {:ok, dated} = GoalRuns.start(goal, user, valid_attrs(%{"stop_on" => date}))
      assert DateTime.to_date(dated.stop_on) == date
      assert DateTime.to_time(dated.stop_on) == DateTime.to_time(dated.started_at)
    end

    test "resumes a CEO paused by a circuit breaker", %{
      company: company,
      goal: goal,
      user: user,
      ceo: ceo
    } do
      ceo_id = ceo.id
      :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company.id}:agents")

      pause!(
        ceo,
        "No-progress circuit breaker paused this agent after 3 consecutive action-contract failures."
      )

      assert {:ok, _run} = GoalRuns.start(goal, user, valid_attrs())

      assert %Agent{status: :idle, governance_status: "active", pause_reason: nil} =
               Repo.get!(Agent, ceo.id)

      assert_receive {:agent_updated,
                      %Agent{id: ^ceo_id, status: :idle, governance_status: "active"}}
    end

    test "locks the company before the open-run recheck and the CEO before resuming it",
         %{goal: goal, user: user, ceo: ceo} do
      pause!(ceo, "Provider circuit breaker paused this agent after rate limits.")

      queries =
        capture_repo_queries(
          fn ->
            assert {:ok, %GoalRun{status: :running}} = GoalRuns.start(goal, user, valid_attrs())
          end,
          fn sql -> {sql, Repo.in_transaction?()} end
        )

      assert %Agent{status: :idle, governance_status: "active", pause_reason: nil} =
               Repo.reload!(ceo)

      # Group before filtering: a commit between the lock and resume would split the steps.
      phases =
        for phase <- Enum.chunk_by(queries, &elem(&1, 1)) do
          Enum.flat_map(phase, fn {sql, in_transaction?} ->
            cond do
              sql =~ ~s(FROM "companies") and sql =~ "FOR NO KEY UPDATE" ->
                [company_lock: in_transaction?]

              sql =~ ~s(FROM "goal_runs") and sql =~ ~s("status" = ANY) ->
                [open_run: in_transaction?]

              sql =~ ~s(FROM "agents") and sql =~ "FOR UPDATE" ->
                [agent_lock: in_transaction?]

              sql =~ ~s(UPDATE "agents") and sql =~ ~s("pause_reason" =) ->
                [resume: in_transaction?]

              true ->
                []
            end
          end)
        end

      # The first open-run read is the unlocked preflight; the second is the recheck.
      assert Enum.reject(phases, &(&1 == [])) == [
               [open_run: false],
               [company_lock: true, open_run: true, agent_lock: true, resume: true]
             ]
    end

    test "start_blocker/2 does not resume a CEO paused by a circuit breaker",
         %{goal: goal, user: user, ceo: ceo} do
      paused =
        pause!(
          ceo,
          "No-progress circuit breaker paused this agent after 3 consecutive action-contract failures."
        )

      assert GoalRuns.start_blocker(goal, user) == nil
      assert %Agent{status: :paused} = persisted = Repo.reload!(ceo)
      assert persisted == paused
    end

    test "rolls back a breaker resume if only the observed CEO's role changed",
         %{company: company, goal: goal, user: user, ceo: ceo} do
      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now(), -600, :second),
          ended_at: DateTime.add(now(), -300, :second)
        })

      observed = pause!(ceo, "Provider circuit breaker paused this agent after rate limits.")
      ceo_id = ceo.id
      company_id = company.id
      :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company.id}:agents")
      :ok = GoalRuns.subscribe(company.id)
      Process.put(:active_calls, 0)

      with_mock Companies, [:passthrough],
        active?: fn comp ->
          call = Process.get(:active_calls, 0) + 1
          Process.put(:active_calls, call)

          if comp.id == company.id and call == 2 do
            Repo.get!(Agent, ceo.id) |> Ecto.Changeset.change(role: :engineer) |> Repo.update!()
            assert Repo.get!(Agent, ceo.id).role == :engineer
          end

          :meck.passthrough([comp])
        end do
        assert {:error, :stale_state} = GoalRuns.start(goal, user, valid_attrs())
      end

      # The role-only injection shares Start's transaction and must roll back too.
      fields = [
        :role,
        :status,
        :governance_status,
        :governance_reasoning,
        :paused_at,
        :pause_reason,
        :paused_by_user_id,
        :runtime_config
      ]

      assert Map.take(Repo.get!(Agent, ceo.id), fields) == Map.take(observed, fields)
      assert company_run_count(goal.company_id) == 1
      assert Repo.get!(GoalRun, old.id).acknowledged_at == nil
      refute_receive {:agent_updated, %Agent{id: ^ceo_id}}
      refute_received {:goal_run_changed, _}
      refute_received {:plan_company, ^company_id}
      assert {[], 0} = AuditTrail.list_company_events(company.id, event_type: "goal_run_started")

      assert {[], 0} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_acknowledged")
    end

    test "resumes the same breaker pause after unrelated config or reasoning edits",
         %{company: company, goal: goal, user: user, ceo: ceo} do
      ceo_id = ceo.id
      :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company.id}:agents")

      for field <- [:runtime_config, :governance_reasoning] do
        observed =
          pause!(
            Repo.get!(Agent, ceo.id),
            "Provider circuit breaker paused this agent after rate limits."
          )

        changes =
          case field do
            :runtime_config ->
              %{runtime_config: Map.put(observed.runtime_config, "unrelated_setting", "kept")}

            :governance_reasoning ->
              %{governance_reasoning: "Updated explanation of the same pause"}
          end

        Process.put(:active_calls, 0)

        with_mock Companies, [:passthrough],
          active?: fn comp ->
            call = Process.get(:active_calls, 0) + 1
            Process.put(:active_calls, call)

            if comp.id == company.id and call == 2 do
              Repo.get!(Agent, ceo.id) |> Ecto.Changeset.change(changes) |> Repo.update!()
              assert Map.take(Repo.get!(Agent, ceo.id), Map.keys(changes)) == changes
            end

            :meck.passthrough([comp])
          end do
          assert {:ok, %GoalRun{status: :running} = run} =
                   GoalRuns.start(goal, user, valid_attrs())

          resumed = Repo.get!(Agent, ceo.id)
          assert resumed.status == :idle
          assert resumed.governance_status == "active"
          assert resumed.governance_reasoning == nil
          assert resumed.paused_at == nil
          assert resumed.pause_reason == nil
          assert resumed.paused_by_user_id == nil

          assert resumed.runtime_config ==
                   Map.get(changes, :runtime_config, observed.runtime_config)

          assert_receive {:agent_updated, %Agent{id: ^ceo_id, status: :idle}}
          Repo.delete!(run)
        end
      end
    end

    test "refuses while another goal of the company has an open run",
         %{company: company, project: project, goal: goal, user: user} do
      {:ok, other} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      open = goal_run!(company, other, %{status: :paused, paused_at: now()})

      assert {:error, {:run_open, %GoalRun{id: open_id, goal: %Goal{id: other_id}}}} =
               GoalRuns.start(goal, user, valid_attrs())

      assert {:run_open, %GoalRun{id: ^open_id, goal: %Goal{id: ^other_id}}} =
               GoalRuns.start_blocker(goal, user)

      assert open_id == open.id
      assert other_id == other.id
    end

    test "a running run of another goal blocks Start and identifies that goal",
         %{company: company, goal: goal, user: user} do
      {:ok, other} = Goals.create_goal(%{title: "Other mission", company_id: company.id})
      open = goal_run!(company, other, %{status: :running})
      open_id = open.id
      other_id = other.id

      assert {:run_open, %GoalRun{id: ^open_id, goal: %Goal{id: ^other_id}}} =
               GoalRuns.start_blocker(goal, user)

      assert {:error, {:run_open, %GoalRun{id: ^open_id}}} =
               GoalRuns.start(goal, user, valid_attrs())

      assert company_run_count(company.id) == 1
    end

    test "refuses Most agents below the seats filled today", %{goal: goal, user: user} do
      assert {:error, %Ecto.Changeset{action: :insert} = changeset} =
               GoalRuns.start(goal, user, valid_attrs(%{"max_agents" => "3"}))

      assert "must be at least 4, the seats filled today" in errors_on(changeset).max_agents
      assert company_run_count(goal.company_id) == 0
    end

    test "refuses a stop date in the past", %{goal: goal, user: user} do
      assert {:error, changeset} =
               GoalRuns.start(
                 goal,
                 user,
                 valid_attrs(%{"stop_on" => DateTime.add(now(), -3_600, :second)})
               )

      assert "must be in the future" in errors_on(changeset).stop_on
    end

    test "refuses zero runs and a zero spending limit", %{goal: goal, user: user} do
      assert {:error, changeset} =
               GoalRuns.start(
                 goal,
                 user,
                 valid_attrs(%{"max_runs" => "0", "spend_limit_usd" => "0"})
               )

      assert "must be greater than 0" in errors_on(changeset).max_runs
      assert "must be greater than 0" in errors_on(changeset).spend_limit_usd
    end

    test "refuses a spending limit above the company's headroom and names both numbers",
         %{goal: goal, user: user} do
      assert {:error, changeset} =
               GoalRuns.start(goal, user, valid_attrs(%{"spend_limit_usd" => "150"}))

      assert "is $150.00, more than the $100.00 left of the company's own limit for 30 days" in errors_on(
               changeset
             ).spend_limit_usd
    end

    test "refuses a spending limit of $1,000,000,000 or more before the headroom comparison",
         %{goal: goal, user: user} do
      attrs = valid_attrs(%{"spend_limit_usd" => "1e400"})

      assert {:error, changeset} = GoalRuns.start(goal, user, attrs)
      assert errors_on(changeset).spend_limit_usd == ["must be less than $1,000,000,000"]
      assert %Ecto.Changeset{valid?: false} = GoalRuns.change_start(goal, attrs)
      assert company_run_count(goal.company_id) == 0
    end

    test "refuses a paused company", %{company: company, goal: goal, user: user} do
      company |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
      assert {:error, :company_paused} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :company_paused
      assert %Ecto.Changeset{valid?: true} = GoalRuns.change_start(goal, valid_attrs())
      assert company_run_count(goal.company_id) == 0
    end

    test "refuses when the Watchdog is not running", %{goal: goal, user: user} do
      Process.unregister(Cympho.HeartbeatEngine.Watchdog)
      assert {:error, :agents_off} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :agents_off
    end

    test "refuses when the planner is not running", %{goal: goal, user: user} do
      Process.unregister(Cympho.Orchestrator.BacklogPlanner)
      assert {:error, :agents_off} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :agents_off
    end

    test "refuses when the Dispatcher is disabled", %{goal: goal, user: user} do
      Application.put_env(
        :cympho,
        :orchestrator,
        Keyword.put(Application.get_env(:cympho, :orchestrator, []), :enabled, false)
      )

      assert {:error, :agents_off} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :agents_off
    end

    test "refuses when heartbeats do not delegate to the Dispatcher", %{goal: goal, user: user} do
      previous = Application.get_env(:cympho, :agent_heartbeat)
      Application.put_env(:cympho, :agent_heartbeat, delegate_to_dispatcher: false)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:cympho, :agent_heartbeat, previous),
          else: Application.delete_env(:cympho, :agent_heartbeat)
      end)

      assert {:error, :agents_off} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :agents_off
    end

    test "refuses a user who may not control runtime", %{company: company, goal: goal} do
      member = member!(company)
      assert {:error, :forbidden} = GoalRuns.start(goal, member, valid_attrs())
      assert GoalRuns.start_blocker(goal, member) == :forbidden
    end

    test "refuses a goal that is not an active mission",
         %{company: company, project: project, goal: goal, user: user} do
      {:ok, child} =
        Goals.create_goal(%{
          title: "Child",
          company_id: company.id,
          project_id: project.id,
          parent_id: goal.id
        })

      assert child.goal_type == :initiative
      assert {:error, :not_active_mission} = GoalRuns.start(child, user, valid_attrs())
      assert GoalRuns.start_blocker(child, user) == :not_active_mission

      {:ok, done} = Goals.update_goal(goal, %{status: "completed"})
      assert {:error, :not_active_mission} = GoalRuns.start(done, user, valid_attrs())
      assert GoalRuns.start_blocker(done, user) == :not_active_mission
    end

    test "a stale active goal cannot start a run once the mission is completed",
         %{goal: goal, user: user} do
      {:ok, _completed} = Goals.update_goal(goal, %{status: "completed"})
      assert goal.status == "active"
      assert GoalRuns.start_blocker(goal, user) == :not_active_mission
      assert {:error, :not_active_mission} = GoalRuns.start(goal, user, valid_attrs())
      assert company_run_count(goal.company_id) == 0
    end

    test "a goal can be stored without a company" do
      assert {:ok, goal} = Goals.create_goal(%{title: "No company"})
      assert Repo.reload!(goal).company_id == nil
    end

    test "company_headroom/1 requires a company id" do
      assert_raise FunctionClauseError, fn -> GoalRuns.company_headroom(nil) end
    end

    test "change_start/2 validates limits without a company" do
      {:ok, goal} = Goals.create_goal(%{title: "No company"})
      attrs = valid_attrs(%{"stop_on" => Date.add(Date.utc_today(), 7)})
      assert %Ecto.Changeset{valid?: true, errors: []} = GoalRuns.change_start(goal, attrs)

      assert %Ecto.Changeset{valid?: false} =
               GoalRuns.change_start(goal, Map.put(attrs, "max_agents", 0))
    end

    test "start_blocker/2 and start/3 refuse a goal without a company and write no run",
         %{company: company, user: user} do
      {:ok, goal} = Goals.create_goal(%{title: "No company"})
      assert GoalRuns.start_blocker(goal, user) == :not_active_mission
      assert {:error, :not_active_mission} = GoalRuns.start(goal, user, valid_attrs())
      refute Repo.exists?(from(r in GoalRun, where: r.goal_id == ^goal.id))
      assert company_run_count(company.id) == 0
    end

    test "change_start/2 still checks headroom when the goal has a company", %{goal: goal} do
      changeset = GoalRuns.change_start(goal, valid_attrs(%{"spend_limit_usd" => "150"}))
      assert [message] = errors_on(changeset).spend_limit_usd
      assert message =~ "more than the $100.00 left"
    end

    test "refuses when the company has no usable CEO", %{goal: goal, user: user, ceo: ceo} do
      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert {:error, :no_ceo} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :no_ceo

      {1, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^ceo.id),
          set: [status: :pending_approval, governance_status: "active"]
        )

      assert {:error, :no_ceo} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :no_ceo

      {1, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^ceo.id),
          set: [status: :idle, governance_status: "pending_approval"]
        )

      assert {:error, :no_ceo} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :no_ceo

      {1, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^ceo.id),
          set: [status: :idle, governance_status: "terminated"]
        )

      assert {:error, :no_ceo} = GoalRuns.start(goal, user, valid_attrs())
      assert GoalRuns.start_blocker(goal, user) == :no_ceo
    end

    test "refuses a CEO paused by a person, a budget stop or a company pause",
         %{goal: goal, user: user, ceo: ceo} do
      ceo_id = ceo.id
      ceo = pause!(ceo, "Paused by the owner", user.id)

      assert {:error, {:ceo_paused, %Agent{id: ^ceo_id}}} =
               GoalRuns.start(goal, user, valid_attrs())

      assert {:ceo_paused, %Agent{id: ^ceo_id}} = GoalRuns.start_blocker(goal, user)
      assert %Ecto.Changeset{valid?: true} = GoalRuns.change_start(goal, valid_attrs())

      # `ceo` now carries paused_by_user_id, so this change clears it.
      ceo = pause!(ceo, "Budget hard stop abc: company spend 100 USD reached 100 USD.")

      assert {:error, {:ceo_paused, %Agent{id: ^ceo_id}}} =
               GoalRuns.start(goal, user, valid_attrs())

      assert {:ceo_paused, %Agent{id: ^ceo_id}} = GoalRuns.start_blocker(goal, user)

      {1, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^ceo.id),
          set: [
            pause_reason: "Provider circuit breaker paused this agent after rate limits.",
            runtime_config: %{"company_runtime_pause" => %{"reason" => "company paused"}}
          ]
        )

      assert {:error, {:ceo_paused, %Agent{id: ^ceo_id}}} =
               GoalRuns.start(goal, user, valid_attrs())

      assert {:ceo_paused, %Agent{id: ^ceo_id}} = GoalRuns.start_blocker(goal, user)

      assert company_run_count(goal.company_id) == 0
    end

    test "change_start/2 checks the limits without writing", %{goal: goal} do
      assert %Ecto.Changeset{valid?: true} = GoalRuns.change_start(goal, valid_attrs())

      changeset = GoalRuns.change_start(goal, valid_attrs(%{"max_agents" => "2"}))
      refute changeset.valid?
      assert "must be at least 4, the seats filled today" in errors_on(changeset).max_agents

      assert %Ecto.Changeset{valid?: false} = GoalRuns.change_start(goal)
      assert company_run_count(goal.company_id) == 0
    end

    test "checks limits before CEO so invalid limits beat a missing or paused CEO",
         %{goal: goal, user: user, ceo: ceo} do
      pause!(ceo, "Paused by the owner", user.id)
      assert {:ceo_paused, _} = GoalRuns.start_blocker(goal, user)

      assert {:error, %Ecto.Changeset{action: :insert} = changeset} =
               GoalRuns.start(goal, user, valid_attrs(%{"max_agents" => "2"}))

      assert "must be at least 4, the seats filled today" in errors_on(changeset).max_agents

      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert GoalRuns.start_blocker(goal, user) == :no_ceo

      assert {:error, %Ecto.Changeset{action: :insert} = past} =
               GoalRuns.start(
                 goal,
                 user,
                 valid_attrs(%{"stop_on" => DateTime.add(now(), -60, :second)})
               )

      assert "must be in the future" in errors_on(past).stop_on
    end

    test "start_blocker returns the first of simultaneous blockers in contract order",
         %{company: company, goal: goal, user: user, ceo: ceo} do
      member = member!(company)
      {:ok, inactive} = Goals.update_goal(goal, %{status: "completed"})
      paused_company = company |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
      open = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      open_id = open.id
      ceo_id = ceo.id
      ceo |> Ecto.Changeset.change(status: :terminated) |> Repo.update!()
      orchestrator = Application.get_env(:cympho, :orchestrator, [])
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, orchestrator) end)
      Application.put_env(:cympho, :orchestrator, Keyword.put(orchestrator, :enabled, false))

      assert GoalRuns.start_blocker(inactive, member) == :not_active_mission
      {:ok, active} = Goals.update_goal(inactive, %{status: "active"})
      assert GoalRuns.start_blocker(active, member) == :forbidden
      assert GoalRuns.start_blocker(active, user) == :company_paused

      paused_company |> Ecto.Changeset.change(status: "active") |> Repo.update!()
      assert {:run_open, %GoalRun{id: ^open_id}} = GoalRuns.start_blocker(active, user)
      Repo.delete!(open)
      assert GoalRuns.start_blocker(active, user) == :agents_off

      Application.put_env(:cympho, :orchestrator, orchestrator)
      assert GoalRuns.start_blocker(active, user) == :no_ceo
      paused_ceo = pause!(Repo.get!(Agent, ceo.id), "Paused by the owner", user.id)
      assert {:ceo_paused, %Agent{id: ^ceo_id}} = GoalRuns.start_blocker(active, user)

      paused_ceo
      |> Ecto.Changeset.change(
        status: :idle,
        governance_status: "active",
        pause_reason: nil,
        paused_at: nil,
        paused_by_user_id: nil
      )
      |> Repo.update!()

      assert GoalRuns.start_blocker(active, user) == nil
      assert company_run_count(goal.company_id) == 0
    end

    test "rejects non-finite or trailing-junk spend_limit_usd in change_start/2 and start/3",
         %{goal: goal, user: user} do
      for bad <- ["Infinity", "-Infinity", "NaN", "50abc", Decimal.new("Inf"), Decimal.new("NaN")] do
        changeset = GoalRuns.change_start(goal, valid_attrs(%{"spend_limit_usd" => bad}))
        refute changeset.valid?, "expected #{inspect(bad)} to fail change_start/2"
        assert errors_on(changeset).spend_limit_usd != []

        assert {:error, %Ecto.Changeset{action: :insert} = failed} =
                 GoalRuns.start(goal, user, valid_attrs(%{"spend_limit_usd" => bad}))

        assert errors_on(failed).spend_limit_usd != []
      end

      assert company_run_count(goal.company_id) == 0
    end

    test "refuses non-increasing start second as :start_too_soon without acknowledging, and lets a strictly later start replace it",
         %{company: company, goal: goal, user: user, cto: cto} do
      t = now()

      # Freeze the clock at `t`: equality must be refused, while the next second is accepted.
      non_later =
        goal_run!(company, goal, %{
          id: "00000000-0000-4000-8000-000000000001",
          status: :ended,
          stop_reason: :deadline,
          started_at: t,
          ended_at: t
        })

      with_mock DateTime, [:passthrough], utc_now: fn -> t end do
        assert {:error, :start_too_soon} = GoalRuns.start(goal, user, valid_attrs())
        assert GoalRuns.latest_run(goal.id).id == non_later.id
        assert GoalRuns.seat_cap(company.id) == non_later.max_agents
        assert goal.id in GoalRuns.closed_goal_ids()
      end

      assert %GoalRun{acknowledged_at: nil} = Repo.get!(GoalRun, non_later.id)

      older_high_uuid =
        goal_run!(company, goal, %{
          id: "ffffffff-ffff-4fff-bfff-ffffffffffff",
          status: :ended,
          stop_reason: :stalled,
          started_at: DateTime.add(t, -2, :second),
          ended_at: DateTime.add(t, -1, :second)
        })

      with_mock DateTime, [:passthrough], utc_now: fn -> DateTime.add(t, 1, :second) end do
        assert {:ok, %GoalRun{} = started} =
                 GoalRuns.start(goal, user, valid_attrs(%{"max_runs" => "1"}))

        assert started.started_at == DateTime.add(t, 1, :second)
        assert GoalRuns.latest_run(goal.id).id == started.id
        assert GoalRuns.seat_cap(company.id) == started.max_agents
        refute goal.id in GoalRuns.closed_goal_ids()

        task = goal_task!(company, goal, %{assignee_id: cto.id})
        agent_run!(cto, task, %{started_at: started.started_at, completed_at: started.started_at})
        assert goal.id in GoalRuns.closed_goal_ids()
      end

      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.get!(GoalRun, non_later.id)
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.get!(GoalRun, older_high_uuid.id)

      Repo.delete_all(from(r in GoalRun, where: r.company_id == ^company.id))
      {:ok, cross_goal} = Goals.create_goal(%{title: "Cross-goal target", company_id: company.id})

      cross_goal_run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: t,
          ended_at: t
        })

      for proposed <- [DateTime.add(t, -1, :second), t] do
        with_mock DateTime, [:passthrough], utc_now: fn -> proposed end do
          assert {:error, :start_too_soon} =
                   GoalRuns.start(cross_goal, user, valid_attrs())
        end
      end

      with_mock DateTime, [:passthrough], utc_now: fn -> DateTime.add(t, 1, :second) end do
        assert {:ok, %GoalRun{started_at: started_at}} =
                 GoalRuns.start(cross_goal, user, valid_attrs())

        assert started_at == DateTime.add(t, 1, :second)
      end

      assert Repo.get!(GoalRun, cross_goal_run.id).acknowledged_at == nil
    end

    test "uses the second after the locked recheck for the run, its limits and its acknowledgement",
         %{company: company, goal: goal, user: user, cto: cto} do
      early = ~U[2026-11-23 12:00:00Z]
      ended_at = DateTime.add(early, 2, :second)
      locked = DateTime.add(early, 5, :second)

      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: early,
          ended_at: ended_at
        })

      task = goal_task!(company, goal)
      agent_run!(cto, task, %{started_at: ended_at, completed_at: ended_at})
      charge = spend!(task, cto, "1")
      Repo.update!(Ecto.Changeset.change(charge, inserted_at: ended_at))
      attrs = valid_attrs(%{"stop_on" => ~D[2026-11-24], "max_runs" => "1"})

      with_recheck_clock(early, locked, fn ->
        assert {:ok, run} = GoalRuns.start(goal, user, attrs)

        assert %GoalRun{
                 started_at: ^locked,
                 idle_since: ^locked,
                 last_ticked_at: ^locked,
                 stop_on: ~U[2026-11-24 12:00:05Z]
               } = Repo.reload!(run)

        assert %GoalRun{acknowledged_at: ^locked, updated_at: ^locked} = Repo.reload!(old)
        assert %{runs: 0, spent: spent} = GoalRuns.usage(run)
        assert Decimal.eq?(spent, 0)
        refute goal.id in GoalRuns.closed_goal_ids()
      end)
    end

    test "rejects a stop date that expires between preflight and the locked recheck without acknowledging",
         %{company: company, goal: goal, user: user} do
      early = ~U[2026-11-23 23:59:58Z]
      locked = ~U[2026-11-24 00:00:03Z]

      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(early, -60, :second),
          ended_at: DateTime.add(early, -1, :second)
        })

      for stop_on <- [locked, ~D[2026-11-24]] do
        attrs = valid_attrs(%{"stop_on" => stop_on})

        with_recheck_clock(early, locked, fn ->
          assert {:error, %Ecto.Changeset{action: :insert} = changeset} =
                   GoalRuns.start(goal, user, attrs)

          assert errors_on(changeset).stop_on == ["must be in the future"]
        end)

        assert company_run_count(company.id) == 1
        assert Repo.reload!(old).acknowledged_at == nil
      end
    end

    test "only this goal's end second blocks Start, even after acknowledgement",
         %{company: company, goal: goal, user: user} do
      t = ~U[2026-11-23 12:00:00Z]

      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -60, :second),
          ended_at: t
        })

      {:ok, other_goal} = Goals.create_goal(%{title: "Other mission", company_id: company.id})

      with_mock DateTime, [:passthrough], utc_now: fn -> t end do
        assert {:error, :start_too_soon} = GoalRuns.start(goal, user, valid_attrs())
        assert Repo.reload!(old).acknowledged_at == nil

        {1, _} =
          Repo.update_all(from(r in GoalRun, where: r.id == ^old.id), set: [acknowledged_at: t])

        assert {:error, :start_too_soon} = GoalRuns.start(goal, user, valid_attrs())
        assert company_run_count(company.id) == 1
        refute_received {:plan_company, _}

        {1, _} =
          Repo.update_all(from(r in GoalRun, where: r.id == ^old.id), set: [acknowledged_at: nil])

        assert {:ok, %GoalRun{started_at: ^t}} = GoalRuns.start(other_goal, user, valid_attrs())
        assert Repo.reload!(old).acknowledged_at == nil
      end
    end

    test "rechecks seats under the company lock and rolls back with field errors if a concurrent hire raised the floor",
         %{company: company, goal: goal, user: user} do
      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now(), -600, :second),
          ended_at: DateTime.add(now(), -300, :second)
        })

      Process.put(:seat_calls, 0)

      queries =
        capture_repo_queries(fn ->
          with_mock Agents, [:passthrough],
            list_agents_by_company: fn c_id ->
              call = Process.get(:seat_calls, 0) + 1
              Process.put(:seat_calls, call)

              if c_id == company.id and call == 2 do
                assert Repo.in_transaction?()

                Repo.insert!(%Agent{
                  company_id: company.id,
                  name: "Concurrent Eng",
                  role: :engineer,
                  adapter: :claude_code
                })
              end

              :meck.passthrough([c_id])
            end do
            assert {:error, %Ecto.Changeset{action: :insert} = changeset} =
                     GoalRuns.start(goal, user, valid_attrs(%{"max_agents" => "4"}))

            assert "must be at least 5, the seats filled today" in errors_on(changeset).max_agents
          end
        end)

      company_lock_idx =
        Enum.find_index(queries, fn query ->
          String.contains?(query, ~s(FROM "companies")) and
            String.contains?(query, "FOR NO KEY UPDATE")
        end)

      agent_list_indices =
        queries
        |> Enum.with_index()
        |> Enum.filter(fn {query, _idx} ->
          String.contains?(query, ~s(FROM "agents")) and
            String.contains?(query, "WHEN 'ceo' THEN 0 WHEN 'cto' THEN 1 ELSE 2 END")
        end)
        |> Enum.map(&elem(&1, 1))

      assert is_integer(company_lock_idx)
      assert length(agent_list_indices) == 2
      assert company_lock_idx < Enum.at(agent_list_indices, 1)
      # This same-connection test proves ordering only; Part 3 owns separate-backend
      # Start-versus-hire blocking coverage.

      assert company_run_count(goal.company_id) == 1
      assert %GoalRun{acknowledged_at: nil} = Repo.get!(GoalRun, old.id)
    end

    test "rechecks CEO inside the lock and rolls back with :stale_state if a pause arrives before commit",
         %{company: company, goal: goal, user: user, ceo: ceo} do
      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now(), -600, :second),
          ended_at: DateTime.add(now(), -300, :second)
        })

      paused_ceo =
        pause!(
          ceo,
          "No-progress circuit breaker paused this agent after 3 consecutive action-contract failures."
        )

      ceo_id = ceo.id
      :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company.id}:agents")
      :ok = GoalRuns.subscribe(company.id)

      # Reasoning-only and unrelated-config edits succeed in the separate resume test.
      # This matrix changes one eligibility or observed-pause field per attempt.
      for changes <- [
            %{pause_reason: "Paused by the owner"},
            %{paused_by_user_id: user.id},
            %{paused_at: DateTime.add(paused_ceo.paused_at, 1, :second)},
            %{pause_reason: "Provider circuit breaker paused this agent after rate limits."},
            %{pause_reason: "Budget hard stop abc: company spend 100 USD reached 100 USD."},
            %{
              runtime_config:
                Map.put(paused_ceo.runtime_config, "company_runtime_pause", %{
                  "reason" => "company paused"
                })
            },
            %{status: :terminated},
            %{governance_status: "terminated"},
            %{governance_status: "pending_approval"}
          ] do
        observed = Repo.get!(Agent, ceo.id)
        Process.put(:active_calls, 0)

        with_mock Companies, [:passthrough],
          active?: fn comp ->
            call = Process.get(:active_calls, 0) + 1
            Process.put(:active_calls, call)

            if comp.id == company.id and call == 2 do
              Repo.get!(Agent, ceo.id) |> Ecto.Changeset.change(changes) |> Repo.update!()
              assert Map.take(Repo.get!(Agent, ceo.id), Map.keys(changes)) == changes
            end

            :meck.passthrough([comp])
          end do
          assert {:error, :stale_state} = GoalRuns.start(goal, user, valid_attrs())
        end

        # These same-connection writes test predicates and rollback, not lock blocking.
        fields = [
          :status,
          :governance_status,
          :governance_reasoning,
          :paused_at,
          :pause_reason,
          :paused_by_user_id,
          :runtime_config
        ]

        assert Map.take(Repo.get!(Agent, ceo.id), fields) == Map.take(observed, fields)
        assert company_run_count(goal.company_id) == 1
        assert %GoalRun{acknowledged_at: nil} = Repo.get!(GoalRun, old.id)
        refute_receive {:agent_updated, %Agent{id: ^ceo_id}}
        refute_received {:goal_run_changed, _}
      end

      {1, _} =
        Repo.update_all(
          from(a in Agent, where: a.id == ^ceo.id),
          set: [
            status: :idle,
            governance_status: "active",
            pause_reason: nil,
            paused_at: nil,
            paused_by_user_id: nil
          ]
        )

      for changes <- [
            %{status: :paused},
            %{status: :terminated},
            %{status: :pending_approval},
            %{governance_status: "paused"},
            %{governance_status: "terminated"},
            %{governance_status: "pending_approval"}
          ] do
        observed = Repo.get!(Agent, ceo.id)
        Process.put(:active_calls, 0)

        with_mock Companies, [:passthrough],
          active?: fn comp ->
            call = Process.get(:active_calls, 0) + 1
            Process.put(:active_calls, call)

            if comp.id == company.id and call == 2 do
              Repo.get!(Agent, ceo.id) |> Ecto.Changeset.change(changes) |> Repo.update!()
              assert Map.take(Repo.get!(Agent, ceo.id), Map.keys(changes)) == changes
            end

            :meck.passthrough([comp])
          end do
          assert {:error, :stale_state} = GoalRuns.start(goal, user, valid_attrs())
        end

        fields = [
          :status,
          :governance_status,
          :governance_reasoning,
          :paused_at,
          :pause_reason,
          :paused_by_user_id,
          :runtime_config
        ]

        assert Map.take(Repo.get!(Agent, ceo.id), fields) == Map.take(observed, fields)
        assert company_run_count(goal.company_id) == 1
        assert %GoalRun{acknowledged_at: nil} = Repo.get!(GoalRun, old.id)
        refute_receive {:agent_updated, %Agent{id: ^ceo_id}}
        refute_received {:goal_run_changed, _}
      end

      assert {[], 0} = AuditTrail.list_company_events(company.id, event_type: "goal_run_started")

      assert {[], 0} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_acknowledged")
    end

    test "continues later start effects even if audit or owner notification raises or exits",
         %{company: company, goal: goal, user: user} do
      company_id = company.id
      :ok = GoalRuns.subscribe(company_id)

      for {module, function} <- [{AuditTrail, :record_event}, {OwnerAttention, :notify_changed}],
          failure <- [:raise, :exit] do
        fail = fn _arg ->
          case failure do
            :raise -> raise "effect unavailable"
            :exit -> exit(:effect_unavailable)
          end
        end

        log =
          capture_log(fn ->
            with_mocks [{module, [:passthrough], [{function, fail}]}] do
              assert {:ok, %GoalRun{id: run_id} = run} = GoalRuns.start(goal, user, valid_attrs())
              assert_receive {:goal_run_changed, ^run_id}
              assert_receive {:plan_company, ^company_id}
              assert Repo.get!(GoalRun, run_id).status == :running
              Repo.delete!(run)
            end
          end)

        message =
          if failure == :raise, do: "goal run effect failed", else: "goal run effect exited"

        assert log =~ message
      end
    end

    for failure <- [:raise, :exit] do
      test "isolates an acknowledgement audit #{failure} from every later Start effect",
           %{company: company, goal: goal, user: user} do
        company_id = company.id

        older_runs =
          for age <- [600, 300] do
            goal_run!(company, goal, %{
              status: :ended,
              stop_reason: :deadline,
              started_at: DateTime.add(now(), -age, :second),
              ended_at: DateTime.add(now(), -60, :second)
            })
          end

        :ok = GoalRuns.subscribe(company.id)
        :ok = OwnerAttention.subscribe(company.id)
        Process.delete(:failed_ack_id)

        log =
          capture_log(fn ->
            with_mock AuditTrail, [:passthrough],
              record_event: fn attrs ->
                if attrs.event_type == "goal_run_acknowledged" and
                     is_nil(Process.get(:failed_ack_id)) do
                  # Fail the first acknowledgement, regardless of UPDATE RETURNING order.
                  Process.put(:failed_ack_id, attrs.payload["run_id"])

                  case unquote(failure) do
                    :raise -> raise "acknowledgement audit unavailable"
                    :exit -> exit(:acknowledgement_audit_unavailable)
                  end
                else
                  :meck.passthrough([attrs])
                end
              end do
              assert {:ok, %GoalRun{id: run_id}} = GoalRuns.start(goal, user, valid_attrs())
              failed_ack_id = Process.get(:failed_ack_id)
              assert failed_ack_id in Enum.map(older_runs, & &1.id)
              other_ack = Enum.find(older_runs, &(&1.id != failed_ack_id))
              other_ack_id = other_ack.id

              assert %DateTime{} = Repo.get!(GoalRun, failed_ack_id).acknowledged_at
              assert %DateTime{} = Repo.get!(GoalRun, other_ack.id).acknowledged_at
              assert Repo.get!(GoalRun, run_id).status == :running

              assert {[acknowledged], 1} =
                       AuditTrail.list_company_events(company.id,
                         event_type: "goal_run_acknowledged"
                       )

              assert acknowledged.payload["run_id"] == other_ack.id

              assert {[started], 1} =
                       AuditTrail.list_company_events(company.id, event_type: "goal_run_started")

              assert started.payload["run_id"] == run_id
              assert_receive {:goal_run_changed, ^failed_ack_id}
              assert_receive {:goal_run_changed, ^other_ack_id}
              assert_receive {:goal_run_changed, ^run_id}
              assert_receive {:owner_attention_changed, ^company_id}
              assert_receive {:plan_company, ^company_id}
            end
          end)

        message =
          if unquote(failure) == :raise,
            do: "goal run effect failed",
            else: "goal run effect exited"

        assert log =~ message
      end
    end

    test "rechecks goal inside the company lock and rolls back with :not_active_mission if deleted before commit",
         %{company: company, goal: goal, user: user} do
      :ok = GoalRuns.subscribe(company.id)
      Process.put(:goal_lookup_calls, 0)

      with_mock Goals, [:passthrough],
        get_company_goal: fn c_id, g_id ->
          call = Process.get(:goal_lookup_calls, 0) + 1
          Process.put(:goal_lookup_calls, call)

          if c_id == company.id and g_id == goal.id and call == 2 do
            assert {:ok, _deleted} = Goals.delete_goal(goal)
          end

          # Not :meck.passthrough/1: the nested Goals call above clears meck's current-call context.
          apply(:meck_util.original_name(Goals), :get_company_goal, [c_id, g_id])
        end do
        assert {:error, :not_active_mission} = GoalRuns.start(goal, user, valid_attrs())
      end

      assert company_run_count(goal.company_id) == 0
      refute_received {:goal_run_changed, _}

      # The outer transaction's rollback also undoes the nested delete; deleting afterwards succeeds.
      assert {:ok, _goal} = Goals.get_company_goal(company.id, goal.id)
      assert {:ok, _deleted} = Goals.delete_goal(goal)
    end
  end

  describe "pause, resume, stop" do
    @tag :goal_activation_gate
    test "disabled activation blocks Resume but permits Pause, Stop and acknowledgement",
         %{company: company, goal: goal, user: user} do
      Process.register(self(), Cympho.Orchestrator.BacklogPlanner)
      run = goal_run!(company, goal)
      Application.put_env(:cympho, :goal_run_activation_enabled?, false)

      assert {:ok, paused} = GoalRuns.pause(run, user)
      assert {:error, :forbidden} = GoalRuns.resume(paused, member!(company))
      assert {:error, :goal_runs_off} = GoalRuns.resume(paused, user)
      assert Repo.reload!(paused) == paused
      assert {[], 0} = AuditTrail.list_company_events(company.id, event_type: "goal_run_resumed")
      refute_received {:plan_company, _}

      assert {:ok, %GoalRun{status: :ended} = ended} = GoalRuns.stop(paused, user)
      assert {:ok, %GoalRun{acknowledged_at: %DateTime{}}} = GoalRuns.acknowledge(ended, user)
    end

    test "pause/2 pauses a running run once and audits it",
         %{company: company, goal: goal, user: user} do
      run = goal_run!(company, goal)
      run_id = run.id
      :ok = GoalRuns.subscribe(company.id)

      assert {:ok, %GoalRun{status: :paused, paused_at: %DateTime{}}} = GoalRuns.pause(run, user)
      assert_receive {:goal_run_changed, ^run_id}
      assert {:error, :not_running} = GoalRuns.pause(run, user)
      refute_received {:goal_run_changed, _}

      assert {[%{actor_type: "user", actor_id: actor_id}], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_paused")

      assert actor_id == user.id
    end

    test "resume/2 restarts the stall clock and asks the planner to plan",
         %{company: company, goal: goal, user: user} do
      Process.register(self(), Cympho.Orchestrator.BacklogPlanner)
      company_id = company.id
      old = DateTime.add(now(), -3 * 3_600, :second)
      run = goal_run!(company, goal, %{status: :paused, paused_at: old, idle_since: old})
      run_id = run.id
      :ok = GoalRuns.subscribe(company.id)

      assert {:ok, resumed} = GoalRuns.resume(run, user)
      assert resumed.status == :running
      assert resumed.paused_at == nil
      assert DateTime.compare(resumed.idle_since, old) == :gt
      persisted = Repo.get!(GoalRun, run.id)
      assert persisted.status == :running
      assert persisted.paused_at == nil
      assert persisted.idle_since == resumed.idle_since
      assert_receive {:goal_run_changed, ^run_id}
      assert_receive {:plan_company, ^company_id}
      assert {:error, :not_paused} = GoalRuns.resume(run, user)
      refute_received {:goal_run_changed, _}
      refute_received {:plan_company, _}

      assert {[_], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_resumed")
    end

    test "stop/2 ends the run as owner_stopped, once",
         %{company: company, goal: goal, user: user} do
      run = goal_run!(company, goal)

      assert {:ok, %GoalRun{status: :ended, stop_reason: :owner_stopped}} =
               GoalRuns.stop(run, user)

      assert {:error, :already_ended} = GoalRuns.stop(run, user)

      assert {[%{actor_type: "user", actor_id: actor_id}], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")

      assert actor_id == user.id
    end

    test "stop/2 refuses a run id belonging to a different company",
         %{company: company, user: user} do
      %{company: other_company, goal: other_goal, cto: other_cto} = mission_company!()
      working = goal_task!(other_company, other_goal, %{assignee_id: other_cto.id})
      heartbeat = agent_run!(other_cto, working, %{status: "running", completed_at: nil})
      {:ok, working} = Issues.bind_checkout_run(working.id, other_cto.id, heartbeat.id)
      planning = goal_task!(other_company, other_goal, %{origin_type: "backlog_planner"})
      run = goal_run!(other_company, other_goal, %{planning_issue_id: planning.id})
      :ok = GoalRuns.subscribe(other_company.id)
      :ok = OwnerAttention.subscribe(other_company.id)

      assert Cympho.CompanyRBAC.manager?(user.id, company.id)
      refute Cympho.CompanyRBAC.manager?(user.id, other_company.id)
      mismatched = %{run | company_id: company.id}
      assert {:error, :already_ended} = GoalRuns.stop(mismatched, user)
      assert Repo.get!(GoalRun, run.id).status == :running
      ownership = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
      assert Map.take(Repo.get!(Issue, working.id), ownership) == Map.take(working, ownership)
      assert Repo.get!(Issue, planning.id).status == :todo
      assert Repo.get!(Run, heartbeat.id).status == "running"
      refute_received {:goal_run_changed, _}
      refute_received {:owner_attention_changed, _}

      assert {[], 0} =
               AuditTrail.list_company_events(other_company.id, event_type: "goal_run_ended")

      assert {[], 0} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
    end

    test "only an owner, an admin or a board member may control a run",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      member = member!(company)

      assert {:error, :forbidden} = GoalRuns.pause(run, member)
      assert {:error, :forbidden} = GoalRuns.resume(run, member)
      assert {:error, :forbidden} = GoalRuns.stop(run, member)
      assert {:error, :forbidden} = GoalRuns.acknowledge(run, member)
      assert {:error, :forbidden} = GoalRuns.pause(run, nil)
      assert Repo.get!(GoalRun, run.id).status == :running

      board_member = member!(company, %{is_board_member: true})
      assert {:ok, %GoalRun{status: :paused}} = GoalRuns.pause(run, board_member)
    end
  end

  describe "finish/3" do
    test "the first reason wins; a second finish with another reason changes nothing",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)

      assert {:ok, %GoalRun{status: :ended, stop_reason: :deadline, ended_at: %DateTime{}}} =
               GoalRuns.finish(run, :deadline)

      assert {:error, :already_ended} = GoalRuns.finish(run.id, :spend_limit)
      assert %GoalRun{stop_reason: :deadline} = Repo.get!(GoalRun, run.id)

      assert {[_one], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
    end

    test "ends a paused run", %{company: company, goal: goal} do
      run = goal_run!(company, goal, %{status: :paused, paused_at: now()})

      assert {:ok, %GoalRun{status: :ended, stop_reason: :owner_stopped}} =
               GoalRuns.finish(run, :owner_stopped)
    end

    test "keeps the summary at 4 KB or less, cut on a character boundary",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      summary = "a" <> String.duplicate("é", 3_000)

      assert {:ok, ended} = GoalRuns.finish(run, :goal_met, summary: summary)
      assert byte_size(ended.summary) == 4_095
      assert String.valid?(ended.summary)
      assert String.starts_with?(summary, ended.summary)
    end

    test "refuses a reason that is not a stop reason", %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      assert_raise ArgumentError, fn -> GoalRuns.finish(run, :bored) end
      assert Repo.get!(GoalRun, run.id).status == :running
    end

    test "expected option guards finish/3 against stale state (including nil fields)",
         %{company: company, goal: goal} do
      t = now()
      paused = goal_run!(company, goal, %{status: :paused, paused_at: t, idle_since: nil})

      assert {:error, :stale_state} =
               GoalRuns.finish(paused, :stalled, expected: [status: :running])

      assert Repo.get!(GoalRun, paused.id).status == :paused

      Repo.delete!(paused)

      for {field, captured, changed} <- [
            {:paused_at, nil, t},
            {:paused_at, t, nil},
            {:last_ticked_at, nil, t},
            {:last_ticked_at, t, nil},
            {:zero_progress_cycles, 0, 1}
          ] do
        observed = goal_run!(company, goal, %{field => captured})

        {1, _} =
          Repo.update_all(from(r in GoalRun, where: r.id == ^observed.id),
            set: [{field, changed}]
          )

        assert {:error, :stale_state} =
                 GoalRuns.finish(observed, :stalled, expected: [{field, captured}])

        assert Repo.get!(GoalRun, observed.id).status == :running
        Repo.delete!(observed)
      end

      running =
        goal_run!(company, goal, %{
          status: :running,
          idle_since: nil,
          last_ticked_at: t,
          zero_progress_cycles: 0
        })

      assert_raise ArgumentError, "unsupported expected field: :cycle_count", fn ->
        GoalRuns.finish(running, :stalled, expected: [cycle_count: running.cycle_count])
      end

      assert Repo.get!(GoalRun, running.id).status == :running

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^running.id),
          set: [idle_since: DateTime.add(t, 10, :second)]
        )

      assert {:error, :stale_state} =
               GoalRuns.finish(running, :stalled,
                 expected: [
                   status: :running,
                   idle_since: nil,
                   last_ticked_at: t,
                   zero_progress_cycles: 0
                 ]
               )

      assert {:ok, %GoalRun{status: :ended, stop_reason: :stalled}} =
               GoalRuns.finish(running, :stalled,
                 expected: [
                   status: :running,
                   idle_since: DateTime.add(t, 10, :second),
                   last_ticked_at: t,
                   zero_progress_cycles: 0
                 ]
               )

      assert {:error, :stale_state} =
               GoalRuns.finish(running, :deadline, expected: [status: :running])

      assert {:error, :stale_state} = GoalRuns.finish(running, :deadline, expected: [])
      assert {:error, :already_ended} = GoalRuns.finish(running, :deadline)

      missing_id = Ecto.UUID.generate()
      assert {:error, :stale_state} = GoalRuns.finish(missing_id, :deadline, expected: [])

      assert {:error, :stale_state} =
               GoalRuns.finish(missing_id, :deadline, expected: [status: :running])

      assert {:error, :already_ended} = GoalRuns.finish(missing_id, :deadline)
    end

    test "stops goal work and planning, cancels planning wakes and keeps goal-work wakes",
         %{company: company, user: user, goal: goal, ceo: ceo, cto: cto} do
      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      working = goal_task!(company, goal, %{assignee_id: cto.id})

      {:ok, working} =
        Issues.update_issue(working, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      live_run =
        agent_run!(cto, working, %{status: "running", started_at: now(), completed_at: nil})

      {:ok, working} = Issues.bind_checkout_run(working.id, cto.id, live_run.id)

      {:ok, paused_agent} =
        Repo.insert(%Cympho.Agents.Agent{
          company_id: company.id,
          name: "Human Paused Eng",
          role: :engineer,
          adapter: :claude_code,
          status: :paused,
          governance_status: "paused",
          paused_at: now(),
          pause_reason: "Paused by the owner",
          paused_by_user_id: user.id
        })

      human_paused_task = goal_task!(company, goal, %{assignee_id: paused_agent.id})

      {:ok, human_paused_task} =
        Issues.update_issue(human_paused_task, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      paused_task_run =
        agent_run!(paused_agent, human_paused_task, %{
          status: "running",
          started_at: now(),
          completed_at: nil
        })

      {:ok, _human_paused_task} =
        Issues.bind_checkout_run(human_paused_task.id, paused_agent.id, paused_task_run.id)

      unbound = goal_task!(company, goal, %{assignee_id: cto.id})

      {:ok, unbound} =
        Issues.update_issue(unbound, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      outside = goal_task!(company, goal, %{goal_id: nil, assignee_id: cto.id})

      {:ok, outside} =
        Issues.update_issue(outside, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      parked = goal_task!(company, goal, %{status: :blocked, assignee_id: cto.id})

      wake_parked =
        Repo.insert!(%AgentWake{
          agent_id: cto.id,
          issue_id: parked.id,
          reason: "issue_children_completed",
          status: "pending"
        })

      wake_working =
        Repo.insert!(%AgentWake{
          agent_id: cto.id,
          issue_id: working.id,
          reason: "manual_dispatch",
          status: "pending"
        })

      planning_wakes =
        for status <- ["pending", "running"] do
          Repo.insert!(%AgentWake{
            agent_id: ceo.id,
            issue_id: planning.id,
            reason: "manual_dispatch",
            status: status,
            claim_token: if(status == "running", do: Ecto.UUID.generate()),
            claimed_at: if(status == "running", do: DateTime.utc_now())
          })
        end

      run = goal_run!(company, goal, %{planning_issue_id: planning.id})
      run_id = run.id
      company_id = company.id
      :ok = GoalRuns.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)

      assert {:ok, %GoalRun{stop_reason: :spend_limit}} = GoalRuns.finish(run, :spend_limit)

      reloaded_working = Repo.get!(Issue, working.id)
      assert reloaded_working.status == :todo
      assert reloaded_working.assignee_id == cto.id

      reloaded_human_paused = Repo.get!(Issue, human_paused_task.id)
      assert reloaded_human_paused.status == :todo
      assert reloaded_human_paused.assignee_id == paused_agent.id

      pause_fields = [
        :status,
        :governance_status,
        :governance_reasoning,
        :paused_at,
        :pause_reason,
        :paused_by_user_id,
        :runtime_config
      ]

      assert Map.take(Repo.get!(Agent, paused_agent.id), pause_fields) ==
               Map.take(paused_agent, pause_fields)

      reloaded_unbound = Repo.get!(Issue, unbound.id)
      assert reloaded_unbound.status == :todo
      assert reloaded_unbound.assignee_id == nil

      assert Repo.get!(Run, live_run.id).status == "cancelled"
      assert Repo.get!(Run, paused_task_run.id).status == "cancelled"
      assert Repo.get!(Issue, planning.id).status == :cancelled
      assert Repo.get!(Issue, outside.id).status == :in_progress
      assert Repo.get!(AgentWake, wake_parked.id) == wake_parked
      assert Repo.get!(AgentWake, wake_working.id) == wake_working

      for wake <- planning_wakes do
        cancelled = Repo.get!(AgentWake, wake.id)
        assert cancelled.status == "cancelled"
        assert cancelled.claim_token == nil
        assert cancelled.claimed_at == nil
      end

      assert_receive {:goal_run_changed, ^run_id}
      assert_receive {:owner_attention_changed, ^company_id}

      assert {[ended], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")

      assert ended.actor_type == "system"
      assert ended.resource_type == "goal"
      assert ended.resource_id == goal.id
      assert ended.payload["run_id"] == run.id
      assert ended.payload["stop_reason"] == "spend_limit"
    end

    for {release, final_status} <- [
          exact: :cancelled,
          extra_heartbeat: :cancelled,
          second_write: :todo,
          unassigned: :todo,
          blocked: :blocked,
          workspace_changed: :todo,
          ordinary_task: :todo
        ] do
      @tag release: release, final_status: final_status
      test "only the planning task's exact controller release is cancelled: #{release}", %{
        company: company,
        goal: goal,
        ceo: ceo,
        release: release,
        final_status: final_status
      } do
        planning? = release != :ordinary_task

        task =
          goal_task!(company, goal, %{
            assignee_id: ceo.id,
            project_id: goal.project_id,
            origin_type: if(planning?, do: "backlog_planner")
          })

        heartbeat = agent_run!(ceo, task, %{status: "running", completed_at: nil})

        extra =
          if release == :extra_heartbeat do
            agent_run!(ceo, task, %{status: "running", completed_at: nil})
          end

        replacement_workspace_id =
          if release == :workspace_changed do
            attrs = %{company_id: company.id, project_id: goal.project_id, name: "Successor"}
            {:ok, pw} = Workspaces.create_project_workspace(attrs)

            {:ok, ew} =
              Workspaces.create_execution_workspace(Map.put(attrs, :project_workspace_id, pw.id))

            ew.id
          end

        {:ok, bound} = Issues.bind_checkout_run(task.id, ceo.id, heartbeat.id)
        assert bound.status == :in_progress
        run = goal_run!(company, goal, %{planning_issue_id: if(planning?, do: task.id)})
        parent = self()
        agent_id = ceo.id
        run_id = heartbeat.id

        controller =
          spawn(fn ->
            {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)
            send(parent, {:registered, self()})

            receive do
              {:"$gen_call", from, {:stop_if_owner, ^agent_id, ^run_id, _reason}} ->
                GenServer.reply(from, :ok)

                # In these controls the release differs in one field, not in the version increment.
                case release do
                  :unassigned ->
                    {:ok, _} = Issues.release_issue(bound)

                  :blocked ->
                    {:ok, _} =
                      Issues.clear_checkout_lock_for_run(task.id, agent_id, run_id, :blocked)

                  :workspace_changed ->
                    {1, _} =
                      Repo.update_all(from(i in Issue, where: i.id == ^task.id),
                        set: [
                          status: :todo,
                          checkout_run_id: nil,
                          checked_out_at: nil,
                          execution_workspace_id: replacement_workspace_id
                        ],
                        inc: [lock_version: 1]
                      )

                  _ ->
                    :ok
                end

                {:ok, _} = HeartbeatEngine.cancel_run(heartbeat)

                if release == :second_write do
                  {:ok, _} =
                    Issues.update_issue(Repo.get!(Issue, task.id), %{
                      title: "Edited after release"
                    })
                end

                send(parent, {:released, self(), Repo.get!(Issue, task.id)})
            end
          end)

        on_exit(fn -> Process.exit(controller, :kill) end)
        assert_receive {:registered, ^controller}, 1_000

        log = capture_log(fn -> assert {:ok, _} = GoalRuns.finish(run, :deadline) end)
        assert_received {:released, ^controller, released}
        assert released.status == if(release == :blocked, do: :blocked, else: :todo)
        assert released.assignee_id == if(release == :unassigned, do: nil, else: agent_id)

        assert released.lock_version ==
                 bound.lock_version + if(release == :second_write, do: 2, else: 1)

        assert is_nil(released.checkout_run_id) and is_nil(released.checked_out_at)

        if release == :workspace_changed,
          do: assert(released.execution_workspace_id != bound.execution_workspace_id)

        current = Repo.get!(Issue, task.id)
        assert current.status == final_status
        if final_status != :cancelled, do: assert(current == released)
        assert Repo.get!(Run, heartbeat.id).status == "cancelled"
        if extra, do: assert(Repo.reload!(extra).status == "cancelled")
        refute log =~ "goal run effect"
      end
    end

    test "stops owners, protects planning successors, and respects closed re-drive windows",
         %{company: company, project: project, goal: goal, cto: cto} do
      unless Process.whereis(Cympho.OrchestratorRegistry) do
        start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
      end

      {:ok, pw} =
        Workspaces.create_project_workspace(%{
          name: "Stop Test PW #{System.unique_integer([:positive])}",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          is_primary: true,
          source_type: "local"
        })

      test_pid = self()

      spawn_controller = fn issue_id, reply_fun ->
        ready = make_ref()

        pid =
          spawn(fn ->
            {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, issue_id, nil)
            send(test_pid, {ready, self()})

            receive do
              {:"$gen_call", from, {:stop_if_owner, agent_id, run_id, reason}} ->
                reply_fun.(from, agent_id, run_id, reason)
            end
          end)

        on_exit(fn ->
          ref = Process.monitor(pid)
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            1_000 -> raise "orchestrator test controller did not stop"
          end
        end)

        receive do
          {^ready, ^pid} -> pid
        after
          1_000 -> raise "orchestrator test controller did not become ready"
        end
      end

      # 1. Exact owning controller receives stop_if_owner and cleanly exits
      owned_task = goal_task!(company, goal, %{assignee_id: cto.id})

      owned_run =
        agent_run!(cto, owned_task, %{status: "running", started_at: now(), completed_at: nil})

      {:ok, _} = Issues.bind_checkout_run(owned_task.id, cto.id, owned_run.id)

      _owned_pid =
        spawn_controller.(owned_task.id, fn from, aid, rid, reason ->
          send(test_pid, {:stop_if_owner_called, aid, rid, reason})
          {:ok, _} = HeartbeatEngine.cancel_run(owned_run)
          GenServer.reply(from, :ok)
        end)

      # 2. Orphan issue (no controller PID) releases its Fake ExecutionWorkspace under Issue lock
      {:ok, orphan_handle} = Fake.acquire(%{company_id: company.id}, %{})

      {:ok, orphan_ew} =
        Workspaces.create_execution_workspace(%{
          name: "Orphan EW",
          status: "open",
          company_id: company.id,
          project_id: project.id,
          project_workspace_id: pw.id,
          provider_type: "fake",
          provider_ref: orphan_handle.provider_ref
        })

      orphan_task =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          execution_workspace_id: orphan_ew.id
        })

      orphan_run =
        agent_run!(cto, orphan_task, %{status: "running", started_at: now(), completed_at: nil})

      {:ok, _} = Issues.bind_checkout_run(orphan_task.id, cto.id, orphan_run.id)

      # 3. The captured planning controller exits after a successor takes its checkout/workspace.
      {:ok, successor_handle} = Fake.acquire(%{company_id: company.id}, %{})

      {:ok, successor_ew} =
        Workspaces.create_execution_workspace(%{
          name: "Successor EW",
          status: "open",
          company_id: company.id,
          project_id: project.id,
          project_workspace_id: pw.id,
          provider_type: "fake",
          provider_ref: successor_handle.provider_ref
        })

      taken_task =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          origin_type: "backlog_planner"
        })

      old_run =
        agent_run!(cto, taken_task, %{status: "running", started_at: now(), completed_at: nil})

      {:ok, _} = Issues.bind_checkout_run(taken_task.id, cto.id, old_run.id)
      # Capture both IDs: an uncaptured heartbeat must not independently exclude cleanup here.
      successor_run =
        agent_run!(cto, taken_task, %{status: "running", started_at: now(), completed_at: nil})

      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(taken_task.id)

      taken_pid =
        spawn_controller.(taken_task.id, fn from, _aid, _rid, _reason ->
          {1, _} =
            Repo.update_all(from(i in Issue, where: i.id == ^taken_task.id),
              set: [checkout_run_id: successor_run.id, execution_workspace_id: successor_ew.id],
              inc: [lock_version: 1]
            )

          Registry.unregister(Cympho.OrchestratorRegistry, taken_task.id)
          # stop_owned/4 waits for this captured controller to exit after an :ok reply.
          GenServer.reply(from, :ok)
        end)

      run = goal_run!(company, goal, %{planning_issue_id: taken_task.id})
      assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run, :deadline)

      cto_id = cto.id
      owned_run_id = owned_run.id
      assert_receive {:stop_if_owner_called, ^cto_id, ^owned_run_id, {:shutdown, _}}
      assert Repo.get!(Run, orphan_run.id).status == "cancelled"
      assert is_nil(Workspaces.get_execution_workspace!(orphan_ew.id).provider_ref)
      assert {:error, :released} = Fake.execute(orphan_handle, "echo x", %{})

      refute Process.alive?(taken_pid)
      successor_issue = Repo.get!(Issue, taken_task.id)
      assert successor_issue.status == :in_progress
      assert successor_issue.assignee_id == cto.id
      assert successor_issue.checkout_run_id == successor_run.id
      assert successor_issue.execution_workspace_id == successor_ew.id
      assert Repo.get!(Run, successor_run.id).status == "running"

      assert Workspaces.get_execution_workspace!(successor_ew.id).provider_ref ==
               successor_handle.provider_ref

      assert {:ok, _} = Fake.execute(successor_handle, "echo ok", %{})

      # 4. Delayed finish effects skip a superseded run (acknowledgement is tested separately).
      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: [acknowledged_at: now()])

      delayed_task =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          execution_workspace_id: successor_ew.id
        })

      {:ok, delayed_task} =
        Issues.update_issue(delayed_task, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      delayed_run =
        agent_run!(cto, delayed_task, %{status: "running", started_at: now(), completed_at: nil})

      {:ok, _} = Issues.bind_checkout_run(delayed_task.id, cto.id, delayed_run.id)
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: nil})
      run2 = goal_run!(company, goal, %{planning_issue_id: planning.id})

      Process.put(:cympho_agent_actions_defer_terminal_effects, true)

      try do
        assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run2, :deadline)
      after
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
      end

      # Simulate replacement run starting before delayed effects flush
      newer_run =
        goal_run!(company, goal, %{started_at: DateTime.add(now(), 60, :second)})

      HeartbeatEngine.flush_deferred_terminal_effects()

      assert Repo.get!(Issue, delayed_task.id).status == :in_progress
      assert Repo.get!(Run, delayed_run.id).status == "running"
      assert Repo.get!(Issue, planning.id).status == :todo
      assert {:ok, _} = Fake.execute(successor_handle, "echo still_open", %{})

      # 5. Delayed finish effects also skip when ended_at falls past the 15-minute window
      Repo.update_all(from(r in GoalRun, where: r.id == ^newer_run.id),
        set: [status: :ended, stop_reason: :deadline, ended_at: now(), acknowledged_at: now()]
      )

      planning3 = goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: nil})

      run3 =
        goal_run!(company, goal, %{
          planning_issue_id: planning3.id,
          started_at: DateTime.add(now(), 120, :second)
        })

      Process.put(:cympho_agent_actions_defer_terminal_effects, true)

      try do
        assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run3, :deadline)
      after
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
      end

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run3.id),
          set: [ended_at: DateTime.add(now(), -16 * 60, :second)]
        )

      HeartbeatEngine.flush_deferred_terminal_effects()

      assert Repo.get!(Issue, delayed_task.id).status == :in_progress
      assert Repo.get!(Run, delayed_run.id).status == "running"
      assert Repo.get!(Issue, planning3.id).status == :todo
    end

    test "an uncaptured heartbeat inserted after snapshot selection retains orphan ownership",
         %{company: company, project: project, goal: goal, cto: cto} do
      {:ok, pw} =
        Workspaces.create_project_workspace(%{
          name: "Uncaptured heartbeat PW",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          source_type: "local"
        })

      {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

      {:ok, workspace} =
        Workspaces.create_execution_workspace(%{
          name: "Uncaptured heartbeat EW",
          status: "open",
          company_id: company.id,
          project_id: project.id,
          project_workspace_id: pw.id,
          provider_type: "fake",
          provider_ref: handle.provider_ref
        })

      task =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          execution_workspace_id: workspace.id
        })

      bound = agent_run!(cto, task, %{status: "running", completed_at: nil})
      {:ok, snapshot} = Issues.bind_checkout_run(task.id, cto.id, bound.id)
      run = goal_run!(company, goal)
      late_id = Ecto.UUID.generate()
      injections = :counters.new(1, [])
      assert Cympho.Orchestrator.whereis(task.id) == nil
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id)

      with_mock Cympho.Orchestrator, [:passthrough],
        whereis: fn issue_id ->
          if issue_id == task.id and :counters.get(injections, 1) == 0 do
            :counters.add(injections, 1, 1)
            # Snapshot selection has read issues and heartbeat IDs before it resolves each PID.
            # Insert only the heartbeat row: no binding, issue mutation, controller or worker.
            agent_run!(cto, task, %{
              id: late_id,
              status: "pending",
              started_at: nil,
              completed_at: nil
            })
          end

          :meck.passthrough([issue_id])
        end do
        log = capture_log(fn -> assert {:ok, _} = GoalRuns.finish(run, :deadline) end)
        assert log =~ "goal run effect failed"
      end

      assert :counters.get(injections, 1) == 1

      fields = [
        :company_id,
        :goal_id,
        :status,
        :assignee_id,
        :checkout_run_id,
        :checked_out_at,
        :execution_workspace_id,
        :lock_version
      ]

      assert Map.take(Repo.get!(Issue, task.id), fields) == Map.take(snapshot, fields)
      assert Repo.get!(Run, bound.id).status == "running"
      assert Repo.get!(Run, late_id).status == "pending"
      assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == handle.provider_ref
      assert {:ok, _} = Fake.execute(handle, "echo retained", %{})
    end

    test "releases manually promoted work without checkout metadata and preserves its assignee",
         %{company: company, project: project, goal: goal, cto: cto} do
      {:ok, pw} =
        Workspaces.create_project_workspace(%{
          name: "Manual work PW",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          source_type: "local"
        })

      {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

      {:ok, workspace} =
        Workspaces.create_execution_workspace(%{
          name: "Manual work EW",
          status: "open",
          company_id: company.id,
          project_id: project.id,
          project_workspace_id: pw.id,
          provider_type: "fake",
          provider_ref: handle.provider_ref
        })

      task =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          execution_workspace_id: workspace.id
        })

      {:ok, task} = Issues.update_issue(task, %{status: :in_progress})
      assert task.checkout_run_id == nil
      assert task.checked_out_at == nil
      refute Repo.exists?(from(h in Run, where: h.issue_id == ^task.id))
      assert Cympho.Orchestrator.whereis(task.id) == nil
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id)
      run = goal_run!(company, goal)

      assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run, :deadline)
      released = Repo.get!(Issue, task.id)
      assert released.status == :todo
      assert released.assignee_id == cto.id
      assert released.checkout_run_id == nil
      assert released.checked_out_at == nil
      assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == nil
      assert {:error, :released} = Fake.execute(handle, "echo released", %{})
    end

    test "delayed cleanup skips an acknowledged run without a newer run or expired window",
         %{company: company, project: project, goal: goal, ceo: ceo, cto: cto} do
      {:ok, pw} =
        Workspaces.create_project_workspace(%{
          name: "Acknowledged PW",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          source_type: "local"
        })

      {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

      {:ok, workspace} =
        Workspaces.create_execution_workspace(%{
          name: "Acknowledged EW",
          status: "open",
          company_id: company.id,
          project_id: project.id,
          project_workspace_id: pw.id,
          provider_type: "fake",
          provider_ref: handle.provider_ref
        })

      working =
        goal_task!(company, goal, %{
          assignee_id: cto.id,
          project_id: project.id,
          execution_workspace_id: workspace.id
        })

      heartbeat = agent_run!(cto, working, %{status: "running", completed_at: nil})
      {:ok, snapshot} = Issues.bind_checkout_run(working.id, cto.id, heartbeat.id)
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: ceo.id})
      run = goal_run!(company, goal, %{planning_issue_id: planning.id})
      assert Cympho.Orchestrator.whereis(working.id) == nil
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(working.id)
      assert Cympho.Orchestrator.whereis(planning.id) == nil
      assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(planning.id)
      Process.put(:cympho_agent_actions_defer_terminal_effects, true)

      try do
        assert {:ok, ended} = GoalRuns.finish(run, :deadline)
        assert DateTime.diff(now(), ended.ended_at) < 15 * 60
      after
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
      end

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [acknowledged_at: now()]
        )

      assert Repo.aggregate(from(r in GoalRun, where: r.goal_id == ^goal.id), :count) == 1
      HeartbeatEngine.flush_deferred_terminal_effects()

      fields = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
      assert Map.take(Repo.get!(Issue, working.id), fields) == Map.take(snapshot, fields)
      assert Repo.get!(Run, heartbeat.id).status == "running"
      assert Repo.get!(Issue, planning.id).status == :todo
      assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == handle.provider_ref
      assert {:ok, _} = Fake.execute(handle, "echo retained", %{})
    end

    test "planning cancellation retries once and logs failures without blocking audit or notify",
         %{company: company, goal: goal, ceo: ceo} do
      planning1 =
        goal_task!(company, goal, %{
          origin_type: "backlog_planner",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      run1 = goal_run!(company, goal, %{planning_issue_id: planning1.id})
      attempts = :counters.new(1, [])

      with_mock Issues, [:passthrough],
        transition_issue: fn issue, status ->
          :counters.add(attempts, 1, 1)
          assert :counters.get(attempts, 1) <= 2

          if :counters.get(attempts, 1) == 1 do
            stale =
              Ecto.Changeset.add_error(Ecto.Changeset.change(issue), :lock_version, "stale",
                stale: true
              )

            {:error, stale}
          else
            :meck.passthrough([issue, status])
          end
        end do
        assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run1, :deadline)
      end

      assert :counters.get(attempts, 1) == 2
      assert Repo.get!(Issue, planning1.id).status == :cancelled

      Repo.update_all(from(r in GoalRun, where: r.id == ^run1.id), set: [acknowledged_at: now()])

      planning2 =
        goal_task!(company, goal, %{
          origin_type: "backlog_planner",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      run2 =
        goal_run!(company, goal, %{
          planning_issue_id: planning2.id,
          started_at: DateTime.add(now(), 10, :second)
        })

      :ok = OwnerAttention.subscribe(company.id)
      company_id = company.id
      stale_attempts = :counters.new(1, [])

      log =
        capture_log(fn ->
          with_mock Issues, [:passthrough],
            transition_issue: fn issue, _status ->
              :counters.add(stale_attempts, 1, 1)
              assert :counters.get(stale_attempts, 1) <= 2

              stale =
                Ecto.Changeset.add_error(Ecto.Changeset.change(issue), :lock_version, "stale",
                  stale: true
                )

              {:error, stale}
            end do
            assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run2, :stalled)
          end
        end)

      assert log =~ "goal run planning task not cancelled"
      assert :counters.get(stale_attempts, 1) == 2
      assert Repo.get!(Issue, planning2.id).status == :todo
      assert_receive {:owner_attention_changed, ^company_id}
      assert {_, 2} = AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")

      planning3 =
        goal_task!(company, goal, %{
          origin_type: "backlog_planner",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      run3 =
        goal_run!(company, goal, %{
          planning_issue_id: planning3.id,
          started_at: DateTime.add(now(), 20, :second)
        })

      with_mock Issues, [:passthrough],
        transition_issue: fn _issue, _status -> {:error, :cannot_transition} end do
        log =
          capture_log(fn ->
            assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run3, :stalled)
          end)

        assert log =~ "goal run planning task not cancelled"
      end

      assert Repo.get!(Issue, planning3.id).status == :todo
      assert_receive {:owner_attention_changed, ^company_id}
      assert {_, 3} = AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
    end

    test "keeps failed cancellations and environment releases retryable while later effects run",
         %{company: company, project: project, cto: cto, ceo: ceo} do
      {:ok, pw} =
        Workspaces.create_project_workspace(%{
          name: "Retry PW",
          company_id: company.id,
          project_id: project.id,
          default_ref: "main",
          is_primary: true,
          source_type: "local"
        })

      cases = [
        :cancel_error,
        :cancel_raise,
        :cancel_exit,
        :active_release,
        :bound_release,
        :unbound_release
      ]

      company_id = company.id
      :ok = GoalRuns.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)

      for {failure, index} <- Enum.with_index(cases) do
        {:ok, goal} =
          Goals.create_goal(%{
            title: "Retry #{failure}",
            company_id: company.id,
            project_id: project.id
          })

        {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

        {:ok, workspace} =
          Workspaces.create_execution_workspace(%{
            name: "Retry EW",
            status: "open",
            company_id: company.id,
            project_id: project.id,
            project_workspace_id: pw.id,
            provider_type: "fake",
            provider_ref: handle.provider_ref
          })

        failed =
          Repo.insert!(%Issue{
            id: "00000000-0000-4000-8000-00000000000#{index}",
            title: "Failed cleanup",
            company_id: company.id,
            project_id: project.id,
            goal_id: goal.id,
            status: :todo,
            assignee_id: cto.id,
            execution_workspace_id: workspace.id
          })

        {:ok, failed} =
          Issues.update_issue(failed, %{status: :in_progress, checked_out_at: now()})

        heartbeat =
          if failure != :unbound_release do
            status = if failure == :bound_release, do: "completed", else: "running"
            hb = agent_run!(cto, failed, %{status: status, started_at: now(), completed_at: nil})
            {:ok, _} = Issues.bind_checkout_run(failed.id, cto.id, hb.id)
            hb
          end

        failed = Repo.get!(Issue, failed.id)

        later =
          Repo.insert!(%Issue{
            id: "ffffffff-ffff-4fff-bfff-fffffffffff#{index}",
            title: "Later cleanup",
            company_id: company.id,
            goal_id: goal.id,
            status: :todo,
            assignee_id: cto.id
          })

        later_hb = agent_run!(cto, later, %{status: "running", completed_at: nil})
        {:ok, _} = Issues.bind_checkout_run(later.id, cto.id, later_hb.id)

        planning =
          goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: ceo.id})

        run =
          goal_run!(company, goal, %{
            planning_issue_id: planning.id,
            started_at: DateTime.add(now(), -100 + index, :second)
          })

        run_id = run.id

        # Retain the real deferred callback to replay the shared cleanup before Part 4 exists.
        Process.put(:cympho_agent_actions_defer_terminal_effects, true)

        callback =
          try do
            assert {:ok, _} = GoalRuns.finish(run, :deadline)
            [callback] = Process.get(:cympho_deferred_post_commit_callbacks)
            callback
          after
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
          end

        log =
          capture_log(fn ->
            with_mocks [
              {HeartbeatEngine, [:passthrough],
               [
                 cancel_run: fn hb ->
                   if not is_nil(heartbeat) and hb.id == heartbeat.id and
                        failure in [:cancel_error, :cancel_raise, :cancel_exit] do
                     case failure do
                       :cancel_error -> {:error, :cancel_failed}
                       :cancel_raise -> raise "cancel failed"
                       :cancel_exit -> exit(:cancel_failed)
                     end
                   else
                     :meck.passthrough([hb])
                   end
                 end
               ]},
              {Workspaces, [:passthrough],
               [
                 cancel_and_release_for_issue: fn issue_or_id, opts ->
                   issue_id =
                     case issue_or_id do
                       %Issue{id: id} -> id
                       id when is_binary(id) -> id
                       _ -> nil
                     end

                   if issue_id == failed.id and
                        failure in [:active_release, :bound_release, :unbound_release] do
                     {:error, :release_failed}
                   else
                     :meck.passthrough([issue_or_id, opts])
                   end
                 end
               ]}
            ] do
              HeartbeatEngine.flush_deferred_terminal_effects()
            end
          end)

        assert log =~ "goal run effect"
        ownership = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
        assert Map.take(Repo.get!(Issue, failed.id), ownership) == Map.take(failed, ownership)

        if failure in [:cancel_error, :cancel_raise, :cancel_exit] do
          assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == nil
          assert {:error, :released} = Fake.execute(handle, "echo x", %{})
        else
          assert Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                   handle.provider_ref

          assert {:ok, _} = Fake.execute(handle, "echo retryable", %{})
        end

        if heartbeat, do: assert(Repo.get!(Run, heartbeat.id).status == heartbeat.status)
        assert Repo.get!(Issue, later.id).status == :todo
        assert Repo.get!(Run, later_hb.id).status == "cancelled"
        assert Repo.get!(Issue, planning.id).status == :cancelled

        assert {_, index_count} =
                 AuditTrail.list_company_events(company_id, event_type: "goal_run_ended")

        assert index_count == index * 2 + 1
        assert_receive {:owner_attention_changed, ^company_id}
        assert_receive {:goal_run_changed, ^run_id}

        # Replays cleanup under its current eligibility checks; audit also runs again here.
        HeartbeatEngine.defer_post_commit(callback)
        HeartbeatEngine.flush_deferred_terminal_effects()
        released = Repo.get!(Issue, failed.id)
        assert released.status == :todo
        assert released.checkout_run_id == nil
        assert released.checked_out_at == nil
        assert released.assignee_id == if(failure == :unbound_release, do: nil, else: cto.id)
        assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == nil
        assert {:error, :released} = Fake.execute(handle, "echo x", %{})

        if not is_nil(heartbeat) and failure != :bound_release do
          assert Repo.get!(Run, heartbeat.id).status == "cancelled"
        end

        assert_receive {:owner_attention_changed, ^company_id}
        assert_receive {:goal_run_changed, ^run_id}
      end
    end

    for {planning?, task_status} <- [
          {false, :in_progress},
          {true, :in_progress},
          {true, :blocked}
        ] do
      test "retains live-worker ownership; planning=#{planning?}, status=#{task_status}",
           %{company: company, project: project, goal: goal, cto: cto} do
        {:ok, pw} =
          Workspaces.create_project_workspace(%{
            name: "Retained worker PW",
            company_id: company.id,
            project_id: project.id,
            default_ref: "main",
            source_type: "local"
          })

        {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

        {:ok, workspace} =
          Workspaces.create_execution_workspace(%{
            name: "Retained worker EW",
            status: "open",
            company_id: company.id,
            project_id: project.id,
            project_workspace_id: pw.id,
            provider_type: "fake",
            provider_ref: handle.provider_ref
          })

        task =
          Repo.insert!(%Issue{
            id: "00000000-0000-4000-8000-000000000001",
            title: "Retained worker cleanup first",
            company_id: company.id,
            project_id: project.id,
            goal_id: goal.id,
            status: :todo,
            assignee_id: cto.id,
            execution_workspace_id: workspace.id
          })

        heartbeat = agent_run!(cto, task, %{status: "running", completed_at: nil})
        {:ok, snapshot} = Issues.bind_checkout_run(task.id, cto.id, heartbeat.id)

        snapshot =
          if unquote(task_status) == :blocked do
            {:ok, blocked} = Issues.transition_issue(snapshot, :blocked)
            blocked
          else
            snapshot
          end

        later =
          Repo.insert!(%Issue{
            id: "ffffffff-ffff-4fff-bfff-ffffffffffff",
            title: "Later cleanup",
            company_id: company.id,
            project_id: project.id,
            goal_id: goal.id,
            status: :todo,
            assignee_id: cto.id
          })

        later_hb = agent_run!(cto, later, %{status: "running", completed_at: nil})
        {:ok, _} = Issues.bind_checkout_run(later.id, cto.id, later_hb.id)
        parent = self()
        session_id = make_ref()

        controller =
          spawn(fn ->
            {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)

            worker =
              Cympho.AdapterSessions.spawn_registered(
                session_id,
                [runtime_issue_id: task.id],
                fn ->
                  receive do
                    :finish_cleanup -> :ok
                  end
                end
              )

            send(parent, {:retained_worker, worker})

            receive do
              {:"$gen_call", from, {:stop_if_owner, agent_id, run_id, reason}} ->
                send(parent, {:owned_stop, agent_id, run_id, reason})
                GenServer.reply(from, :ok)
            end
          end)

        on_exit(fn ->
          controller_ref = Process.monitor(controller)
          Process.exit(controller, :kill)

          receive do
            {:DOWN, ^controller_ref, :process, ^controller, _reason} -> :ok
          after
            1_000 -> raise "retained-worker controller did not stop"
          end

          case Cympho.AdapterSessions.owner(session_id) do
            {:ok, worker} when is_pid(worker) ->
              worker_ref = Process.monitor(worker)
              Process.exit(worker, :kill)

              receive do
                {:DOWN, ^worker_ref, :process, ^worker, _reason} -> :ok
              after
                1_000 -> raise "retained worker did not stop"
              end

            {:error, :not_found} ->
              :ok
          end
        end)

        assert_receive {:retained_worker, worker}, 1_000
        worker_ref = Process.monitor(worker)
        planning? = unquote(planning?)
        run = goal_run!(company, goal, %{planning_issue_id: if(planning?, do: task.id)})
        Process.put(:cympho_agent_actions_defer_terminal_effects, true)

        callback =
          try do
            assert {:ok, _} = GoalRuns.finish(run, :deadline)
            [callback] = Process.get(:cympho_deferred_post_commit_callbacks)
            callback
          after
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
          end

        assert_retained = fn ->
          ownership = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
          assert Map.take(Repo.get!(Issue, task.id), ownership) == Map.take(snapshot, ownership)
          assert Repo.get!(Run, heartbeat.id).status == "running"

          assert Workspaces.get_execution_workspace!(workspace.id).provider_ref ==
                   handle.provider_ref

          assert {:ok, _} = Fake.execute(handle, "echo retained", %{})
        end

        log = capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
        assert log =~ "goal run effect failed"
        agent_id = cto.id
        heartbeat_id = heartbeat.id

        assert_received {:owned_stop, ^agent_id, ^heartbeat_id,
                         {:shutdown, "Hands-off run ended: deadline"}}

        refute Process.alive?(controller)
        assert {:ok, [^worker]} = Cympho.AdapterSessions.owners_for_issue(task.id)
        assert_retained.()
        assert Repo.get!(Issue, later.id).status == :todo
        assert Repo.get!(Run, later_hb.id).status == "cancelled"

        # A fresh snapshot has no controller, but the worker still owns execution.
        wait_until(fn -> assert Cympho.Orchestrator.whereis(task.id) == nil end)
        HeartbeatEngine.defer_post_commit(callback)
        capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
        assert_retained.()

        send(worker, :finish_cleanup)
        assert_receive {:DOWN, ^worker_ref, :process, ^worker, :normal}, 1_000
        wait_until(fn -> assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id) end)

        # An unavailable ledger cannot prove that execution has stopped.
        with_mock Cympho.AdapterSessions, [:passthrough],
          owners_for_issue: fn _ -> {:error, :not_started} end do
          HeartbeatEngine.defer_post_commit(callback)
          capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
          assert_retained.()
        end

        HeartbeatEngine.defer_post_commit(callback)
        HeartbeatEngine.flush_deferred_terminal_effects()
        released = Repo.get!(Issue, task.id)
        assert released.status == if(planning?, do: :cancelled, else: :todo)
        assert released.assignee_id == cto.id
        assert released.checkout_run_id == nil
        assert released.checked_out_at == nil
        assert Repo.get!(Run, heartbeat.id).status == "cancelled"
        assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == nil
        assert {:error, :released} = Fake.execute(handle, "echo released", %{})
      end
    end

    for planning? <- [false, true] do
      test "keeps unbound ownership while a controller is still alive; planning=#{planning?}",
           %{company: company, goal: goal, cto: cto} do
        task = goal_task!(company, goal, %{assignee_id: cto.id})

        {:ok, snapshot} =
          Issues.update_issue(task, %{status: :in_progress, checked_out_at: now()})

        {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)
        assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id)
        planning? = unquote(planning?)
        run = goal_run!(company, goal, %{planning_issue_id: if(planning?, do: task.id)})
        Process.put(:cympho_agent_actions_defer_terminal_effects, true)

        callback =
          try do
            assert {:ok, _} = GoalRuns.finish(run, :deadline)
            [callback] = Process.get(:cympho_deferred_post_commit_callbacks)
            callback
          after
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
          end

        capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
        refute_received {:stop_orchestrator, _reason}
        refute_received {:stop_orchestrator_if_owner, _, _, _reason}
        stored = Repo.get!(Issue, task.id)
        assert stored.status == :in_progress
        assert stored.assignee_id == snapshot.assignee_id
        assert stored.checked_out_at == snapshot.checked_out_at
        assert stored.lock_version == snapshot.lock_version

        Registry.unregister(Cympho.OrchestratorRegistry, task.id)
        HeartbeatEngine.defer_post_commit(callback)
        HeartbeatEngine.flush_deferred_terminal_effects()
        released = Repo.get!(Issue, task.id)
        assert released.status == if(planning?, do: :cancelled, else: :todo)
        assert released.assignee_id == nil
        assert released.checked_out_at == nil
      end
    end

    test "queued self-stop ignores a successor heartbeat", %{
      company: company,
      goal: goal,
      cto: cto
    } do
      task = goal_task!(company, goal, %{assignee_id: cto.id})
      heartbeat = agent_run!(cto, task, %{status: "running", completed_at: nil})
      {:ok, bound} = Issues.bind_checkout_run(task.id, cto.id, heartbeat.id)
      {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)
      run = goal_run!(company, goal)
      capture_log(fn -> assert {:ok, _} = GoalRuns.finish(run, :deadline) end)
      agent_id = cto.id
      run_id = heartbeat.id
      reason = {:shutdown, "Hands-off run ended: deadline"}
      assert_receive {:stop_orchestrator_if_owner, ^agent_id, ^run_id, ^reason} = message
      old_session = %Cympho.Orchestrator{issue: bound, agent_id: agent_id, run_id: run_id}
      successor = %{old_session | run_id: Ecto.UUID.generate()}
      assert {:noreply, ^successor} = Cympho.Orchestrator.handle_info(message, successor)
      successor_agent = %{old_session | agent_id: Ecto.UUID.generate()}

      assert {:noreply, ^successor_agent} =
               Cympho.Orchestrator.handle_info(message, successor_agent)

      assert {:stop, ^reason, ^old_session} =
               Cympho.Orchestrator.handle_info(message, old_session)

      assert Repo.get!(Run, run_id).status == "running"
      assert Repo.get!(Issue, task.id).checkout_run_id == run_id
    end

    for failure <- [:controller, :worker, :ledger, :assignee, :lock_version] do
      @tag failure: failure
      test "planning stale retry rechecks execution and ownership; failure=#{failure}",
           %{company: company, goal: goal, ceo: ceo, cto: cto, failure: failure} do
        task = goal_task!(company, goal, %{assignee_id: ceo.id})
        run = goal_run!(company, goal, %{planning_issue_id: task.id})
        attempts = :counters.new(1, [])
        parent = self()

        with_mocks([
          {Cympho.AdapterSessions, [:passthrough],
           [
             owners_for_issue: fn id ->
               if failure == :ledger and id == task.id and :counters.get(attempts, 1) > 0,
                 do: {:error, :not_started},
                 else: :meck.passthrough([id])
             end
           ]},
          {Issues, [:passthrough],
           [
             transition_issue: fn issue, status ->
               :counters.add(attempts, 1, 1)

               if :counters.get(attempts, 1) == 1 do
                 case failure do
                   :controller ->
                     {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)

                   :worker ->
                     worker =
                       Cympho.AdapterSessions.spawn_registered(
                         make_ref(),
                         [runtime_issue_id: task.id],
                         fn ->
                           receive do
                             :finish -> :ok
                           end
                         end
                       )

                     on_exit(fn ->
                       ref = Process.monitor(worker)
                       Process.exit(worker, :kill)

                       receive do
                         {:DOWN, ^ref, :process, ^worker, _reason} -> :ok
                       after
                         1_000 -> raise "stale-retry worker did not stop"
                       end
                     end)

                     send(parent, {:stale_retry_worker, worker})

                   :assignee ->
                     {1, _} =
                       Repo.update_all(from(i in Issue, where: i.id == ^task.id),
                         set: [assignee_id: cto.id]
                       )

                   :lock_version ->
                     {1, _} =
                       Repo.update_all(from(i in Issue, where: i.id == ^task.id),
                         inc: [lock_version: 1]
                       )

                   :ledger ->
                     :ok
                 end

                 {:error,
                  Ecto.Changeset.add_error(Ecto.Changeset.change(issue), :lock_version, "stale",
                    stale: true
                  )}
               else
                 :meck.passthrough([issue, status])
               end
             end
           ]}
        ]) do
          capture_log(fn -> assert {:ok, _} = GoalRuns.finish(run, :deadline) end)
          assert :counters.get(attempts, 1) == 1
          assert Repo.get!(Issue, task.id).status == :todo
          expected_agent = if failure == :assignee, do: cto.id, else: ceo.id
          assert Repo.get!(Issue, task.id).assignee_id == expected_agent
          expected_version = task.lock_version + if(failure == :lock_version, do: 1, else: 0)
          assert Repo.get!(Issue, task.id).lock_version == expected_version
        end

        Registry.unregister(Cympho.OrchestratorRegistry, task.id)

        if failure == :worker do
          assert_receive {:stale_retry_worker, worker}
          ref = Process.monitor(worker)
          send(worker, :finish)
          assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 1_000

          wait_until(fn ->
            assert {:ok, []} = Cympho.AdapterSessions.owners_for_issue(task.id)
          end)
        end
      end
    end

    for failure <- [:release, :cancel] do
      @tag failure: failure
      test "planning cleanup stays open and retryable after #{failure} failure",
           %{company: company, project: project, goal: goal, ceo: ceo, failure: failure} do
        {:ok, pw} =
          Workspaces.create_project_workspace(%{
            name: "Planning retry PW",
            company_id: company.id,
            project_id: project.id,
            default_ref: "main",
            source_type: "local"
          })

        {:ok, handle} = Fake.acquire(%{company_id: company.id}, %{})

        {:ok, workspace} =
          Workspaces.create_execution_workspace(%{
            name: "Planning retry EW",
            status: "open",
            company_id: company.id,
            project_id: project.id,
            project_workspace_id: pw.id,
            provider_type: "fake",
            provider_ref: handle.provider_ref
          })

        task =
          goal_task!(company, goal, %{
            assignee_id: ceo.id,
            project_id: project.id,
            execution_workspace_id: workspace.id
          })

        # A queued planning heartbeat is outside the in-progress orphan sweep.
        heartbeat = agent_run!(ceo, task, %{status: "queued", completed_at: nil})
        run = goal_run!(company, goal, %{planning_issue_id: task.id})
        Process.put(:cympho_agent_actions_defer_terminal_effects, true)

        callback =
          try do
            assert {:ok, _} = GoalRuns.finish(run, :deadline)
            [callback] = Process.get(:cympho_deferred_post_commit_callbacks)
            callback
          after
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
          end

        with_mocks([
          {Workspaces, [:passthrough],
           [
             cancel_and_release_for_issue: fn issue, opts ->
               if failure == :release,
                 do: {:error, :release_failed},
                 else: :meck.passthrough([issue, opts])
             end
           ]},
          {HeartbeatEngine, [:passthrough],
           [
             cancel_run: fn hb ->
               if failure == :cancel,
                 do: {:error, :cancel_failed},
                 else: :meck.passthrough([hb])
             end
           ]}
        ]) do
          capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
          assert Repo.get!(Issue, task.id).status == :todo
          assert Repo.get!(Run, heartbeat.id).status == "queued"

          if failure == :release,
            do: assert({:ok, _} = Fake.execute(handle, "echo retained", %{}))
        end

        HeartbeatEngine.defer_post_commit(callback)
        HeartbeatEngine.flush_deferred_terminal_effects()
        assert Repo.get!(Issue, task.id).status == :cancelled
        assert Repo.get!(Run, heartbeat.id).status == "cancelled"
        assert Workspaces.get_execution_workspace!(workspace.id).provider_ref == nil
        assert {:error, :released} = Fake.execute(handle, "echo released", %{})
      end
    end

    for planning? <- [false, true] do
      test "failed extra heartbeat cancellation retains bound ownership; planning=#{planning?}",
           %{company: company, goal: goal, cto: cto} do
        planning? = unquote(planning?)
        task = goal_task!(company, goal, %{assignee_id: cto.id})

        bound =
          agent_run!(cto, task, %{
            id: "00000000-0000-4000-8000-000000000001",
            status: "running",
            completed_at: nil
          })

        extra =
          agent_run!(cto, task, %{
            id: "00000000-0000-4000-8000-000000000002",
            status: "running",
            completed_at: nil
          })

        {:ok, snapshot} = Issues.bind_checkout_run(task.id, cto.id, bound.id)
        run = goal_run!(company, goal, %{planning_issue_id: if(planning?, do: task.id)})
        Process.put(:cympho_agent_actions_defer_terminal_effects, true)

        callback =
          try do
            assert {:ok, _} = GoalRuns.finish(run, :deadline)
            [callback] = Process.get(:cympho_deferred_post_commit_callbacks)
            callback
          after
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
          end

        with_mock HeartbeatEngine, [:passthrough],
          cancel_run: fn hb ->
            if hb.id == extra.id, do: {:error, :cancel_failed}, else: :meck.passthrough([hb])
          end do
          capture_log(fn -> HeartbeatEngine.flush_deferred_terminal_effects() end)
          fields = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
          assert Map.take(Repo.get!(Issue, task.id), fields) == Map.take(snapshot, fields)
          assert Repo.get!(Run, bound.id).status == "running"
          assert Repo.get!(Run, extra.id).status == "running"
        end

        HeartbeatEngine.defer_post_commit(callback)
        HeartbeatEngine.flush_deferred_terminal_effects()
        assert Repo.get!(Issue, task.id).status == if(planning?, do: :cancelled, else: :todo)
        assert Repo.get!(Issue, task.id).checkout_run_id == nil
        assert Repo.get!(Run, bound.id).status == "cancelled"
        assert Repo.get!(Run, extra.id).status == "cancelled"
      end
    end

    test "isolates post-commit effect failures and exits so later effects still run",
         %{company: company, goal: goal, ceo: ceo} do
      planning =
        goal_task!(company, goal, %{
          origin_type: "backlog_planner",
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      run1 = goal_run!(company, goal, %{planning_issue_id: planning.id})
      run1_id = run1.id
      :ok = GoalRuns.subscribe(company.id)
      log_opts = [format: "[$level] $message $metadata\n", metadata: [:step]]

      log =
        capture_log(log_opts, fn ->
          with_mock OwnerAttention, [:passthrough], notify_changed: fn _id -> raise "boom" end do
            assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run1, :deadline)
          end
        end)

      assert log =~ "[warning] goal run effect failed step=notify_changed"
      assert Repo.get!(Issue, planning.id).status == :cancelled
      assert_receive {:goal_run_changed, ^run1_id}

      run2 = goal_run!(company, goal, %{started_at: DateTime.add(now(), 10, :second)})
      run2_id = run2.id

      log =
        capture_log(log_opts, fn ->
          with_mock OwnerAttention, [:passthrough], notify_changed: fn _id -> exit(:boom) end do
            assert {:ok, %GoalRun{status: :ended}} = GoalRuns.finish(run2, :spend_limit)
          end
        end)

      assert log =~ "[warning] goal run effect exited step=notify_changed"
      assert_receive {:goal_run_changed, ^run2_id}
      assert {_, 2} = AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
    end

    test "inside the CEO's action batch, finish/3 defers outside effects until flush",
         %{company: company, goal: goal, cto: cto} do
      working = goal_task!(company, goal, %{assignee_id: cto.id})

      {:ok, working} =
        Issues.update_issue(working, %{
          status: :in_progress,
          checked_out_at: now(),
          started_at: now()
        })

      run = goal_run!(company, goal)
      run_id = run.id
      company_id = company.id
      :ok = GoalRuns.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)

      Process.put(:cympho_agent_actions_defer_terminal_effects, true)

      try do
        assert {:ok, %GoalRun{status: :ended}} =
                 GoalRuns.finish(run, :goal_met, actor: {:agent, cto.id})

        assert Repo.get!(Issue, working.id).status == :in_progress
        refute_received {:goal_run_changed, _}
        assert {[], 0} = AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
        refute_received {:owner_attention_changed, ^company_id}
      after
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
      end

      HeartbeatEngine.flush_deferred_terminal_effects()

      assert Repo.get!(Issue, working.id).status == :todo
      assert_receive {:goal_run_changed, ^run_id}
      assert_receive {:owner_attention_changed, ^company_id}

      assert {[ended], 1} =
               AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")

      assert ended.actor_type == "agent"
      assert ended.actor_id == cto.id
    end
  end

  describe "acknowledge/2" do
    test "sets acknowledged_at once and refreshes the owner's queue",
         %{company: company, goal: goal, user: user} do
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      run_id = run.id
      company_id = company.id
      :ok = GoalRuns.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)

      parent = self()

      with_mock Cympho.Orchestrator.Dispatcher, [:passthrough],
        poll_company: fn id ->
          send(parent, {:acknowledge_poll, id})
          :meck.passthrough([id])
        end do
        assert {:ok, %GoalRun{acknowledged_at: %DateTime{}}} = GoalRuns.acknowledge(run, user)
        assert_receive {:owner_attention_changed, ^company_id}
        assert_receive {:goal_run_changed, ^run_id}
        assert_receive {:acknowledge_poll, ^company_id}
        refute_received {:acknowledge_poll, _}
        assert GoalRuns.ended_unacknowledged(company.id) == []
        assert {:error, :not_ended} = GoalRuns.acknowledge(run, user)
        refute_received {:owner_attention_changed, _}
        refute_received {:goal_run_changed, _}
        refute_received {:acknowledge_poll, _}

        assert {[_], 1} =
                 AuditTrail.list_company_events(company.id, event_type: "goal_run_acknowledged")
      end
    end

    test "refuses a run that has not ended", %{company: company, goal: goal, user: user} do
      run = goal_run!(company, goal)
      :ok = GoalRuns.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)
      parent = self()

      with_mock Cympho.Orchestrator.Dispatcher, [:passthrough],
        poll_company: fn id ->
          send(parent, {:acknowledge_poll, id})
          :meck.passthrough([id])
        end do
        assert {:error, :not_ended} = GoalRuns.acknowledge(run, user)
        assert Repo.get!(GoalRun, run.id).acknowledged_at == nil
        refute_received {:owner_attention_changed, _}
        refute_received {:goal_run_changed, _}
        refute_received {:acknowledge_poll, _}
      end
    end

    test "a captured exact-owner stop may complete after acknowledgement",
         %{company: company, goal: goal, user: user, cto: cto} do
      task = goal_task!(company, goal, %{assignee_id: cto.id, origin_type: "backlog_planner"})
      heartbeat = agent_run!(cto, task, %{status: "running", completed_at: nil})
      {:ok, bound} = Issues.bind_checkout_run(task.id, cto.id, heartbeat.id)
      run = goal_run!(company, goal, %{planning_issue_id: task.id})
      parent = self()
      agent_id = cto.id
      heartbeat_id = heartbeat.id
      reason = {:shutdown, "Hands-off run ended: deadline"}
      session = %Cympho.Orchestrator{issue: bound, agent_id: agent_id, run_id: heartbeat_id}

      # The controller callback is the barrier after capture and before the stop completes.
      {controller, controller_ref} =
        spawn_monitor(fn ->
          {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, task.id, nil)
          send(parent, {:captured_controller_ready, self()})

          receive do
            {:"$gen_call", from, {:stop_if_owner, ^agent_id, ^heartbeat_id, ^reason} = request} ->
              send(parent, {:captured_stop_waiting, self()})

              receive do
                :complete_captured_stop ->
                  # Check the real ownership receiver, without the controller's terminate/2.
                  {:stop, ^reason, :ok, ^session} =
                    Cympho.Orchestrator.handle_call(request, from, session)

                  GenServer.reply(from, :ok)
              end
          end
        end)

      on_exit(fn ->
        ref = Process.monitor(controller)
        Process.exit(controller, :kill)
        assert_receive {:DOWN, ^ref, :process, ^controller, _}, 5_000
      end)

      assert_receive {:captured_controller_ready, ^controller}, 1_000

      {cleanup, cleanup_ref} =
        spawn_monitor(fn ->
          send(parent, {:captured_cleanup_finished, GoalRuns.finish(run, :deadline)})
        end)

      on_exit(fn ->
        ref = Process.monitor(cleanup)
        Process.exit(cleanup, :kill)
        assert_receive {:DOWN, ^ref, :process, ^cleanup, _}, 5_000
      end)

      assert_receive {:captured_stop_waiting, ^controller}, 1_000
      assert Repo.get!(GoalRun, run.id).status == :ended
      assert Process.alive?(controller)

      assert {:ok, %GoalRun{acknowledged_at: %DateTime{} = acknowledged_at}} =
               GoalRuns.acknowledge(run, user)

      assert Repo.get!(GoalRun, run.id).acknowledged_at == acknowledged_at
      assert Process.alive?(controller)
      send(controller, :complete_captured_stop)
      assert_receive {:DOWN, ^controller_ref, :process, ^controller, :normal}, 1_000
      assert_receive {:captured_cleanup_finished, {:ok, %GoalRun{status: :ended}}}, 1_000
      assert_receive {:DOWN, ^cleanup_ref, :process, ^cleanup, :normal}, 1_000

      # The captured stop still happened, but later database cleanup rechecks eligibility.
      assert Repo.get!(Issue, task.id).checkout_run_id == heartbeat.id
      assert Repo.get!(Run, heartbeat.id).status == "running"
      assert Repo.get!(Issue, task.id).status == :in_progress
      assert Repo.get!(GoalRun, run.id).acknowledged_at == acknowledged_at
    end
  end

  describe "record_seed/2 and put_planning_issue/2" do
    test "record_seed/2 counts cycles and zero-progress cycles",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      run_id = run.id
      :ok = GoalRuns.subscribe(company.id)

      assert {:ok, %GoalRun{cycle_count: 1, zero_progress_cycles: 0}} =
               GoalRuns.record_seed(run, true)

      assert_receive {:goal_run_changed, ^run_id}

      assert {:ok, %GoalRun{cycle_count: 1, zero_progress_cycles: 1}} =
               GoalRuns.record_seed(run, false)

      assert_receive {:goal_run_changed, ^run_id}

      assert {:ok, %GoalRun{cycle_count: 1, zero_progress_cycles: 2}} =
               GoalRuns.record_seed(run, false)

      assert_receive {:goal_run_changed, ^run_id}

      assert {:ok, %GoalRun{cycle_count: 2, zero_progress_cycles: 0}} =
               GoalRuns.record_seed(run, true)

      assert_receive {:goal_run_changed, ^run_id}
    end

    test "record_seed/2 inside the CEO's action batch broadcasts after the commit",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      run_id = run.id
      :ok = GoalRuns.subscribe(company.id)

      Process.put(:cympho_agent_actions_defer_terminal_effects, true)

      try do
        assert {:ok, %GoalRun{cycle_count: 1}} = GoalRuns.record_seed(run, true)
        refute_received {:goal_run_changed, _}
      after
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
      end

      HeartbeatEngine.flush_deferred_terminal_effects()
      assert_receive {:goal_run_changed, ^run_id}
    end

    test "put_planning_issue/2 stores the task and does not broadcast",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal)
      task = goal_task!(company, goal, %{origin_type: "backlog_planner"})
      :ok = GoalRuns.subscribe(company.id)

      assert {:ok, %GoalRun{planning_issue_id: planning_issue_id}} =
               GoalRuns.put_planning_issue(run, task.id)

      assert planning_issue_id == task.id
      refute_received {:goal_run_changed, _}
    end

    test "record_seed/2 returns :not_found when missing and :not_running when paused or ended",
         %{company: company, goal: goal} do
      :ok = GoalRuns.subscribe(company.id)
      assert {:error, :not_found} = GoalRuns.record_seed(%GoalRun{id: Ecto.UUID.generate()}, true)

      paused = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      assert {:error, :not_running} = GoalRuns.record_seed(paused, true)
      assert Repo.get!(GoalRun, paused.id).cycle_count == 0

      ended = goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      assert {:error, :not_running} = GoalRuns.record_seed(ended, false)
      assert Repo.get!(GoalRun, ended.id).zero_progress_cycles == 0
      refute_received {:goal_run_changed, _}
    end

    test "put_planning_issue/2 checks running status and expected planning_issue_id",
         %{company: company, goal: goal} do
      task1 = goal_task!(company, goal, %{origin_type: "backlog_planner"})
      task2 = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      assert {:error, :not_found} =
               GoalRuns.put_planning_issue(%GoalRun{id: Ecto.UUID.generate()}, task1.id)

      paused = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      assert {:error, :not_running} = GoalRuns.put_planning_issue(paused, task1.id)
      Repo.delete!(paused)

      run = goal_run!(company, goal)
      assert {:ok, updated} = GoalRuns.put_planning_issue(run, task1.id)
      assert updated.planning_issue_id == task1.id

      # Stale snapshot (planning_issue_id: nil) cannot overwrite an attached pointer
      assert {:error, :stale_state} = GoalRuns.put_planning_issue(run, task2.id)
      assert Repo.get!(GoalRun, run.id).planning_issue_id == task1.id

      # Current snapshot can rotate to a replacement planning task
      task2_id = task2.id

      assert {:ok, %GoalRun{planning_issue_id: ^task2_id}} =
               GoalRuns.put_planning_issue(updated, task2.id)

      before_finish = Repo.get!(GoalRun, run.id)

      # The snapshot still points at task1; it cannot replace task2.
      task3 = goal_task!(company, goal, %{origin_type: "backlog_planner"})
      assert {:error, :stale_state} = GoalRuns.put_planning_issue(updated, task3.id)
      assert Repo.reload!(before_finish) == before_finish

      assert {:ok, _ended} = GoalRuns.finish(before_finish, :deadline)
      assert {:error, :not_running} = GoalRuns.put_planning_issue(before_finish, task1.id)
      assert Repo.get!(GoalRun, run.id).planning_issue_id == task2.id
    end
  end

  describe "lookups" do
    test "ended_planning_issue_ids_query/0 keeps ended planning tasks after acknowledgement and replacement",
         %{company: company, goal: goal} do
      t = now()
      older_planning = goal_task!(company, goal)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        started_at: DateTime.add(t, -3_600, :second),
        ended_at: DateTime.add(t, -1_800, :second),
        planning_issue_id: older_planning.id
      })

      planning = goal_task!(company, goal)

      ended =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: DateTime.add(t, -2, :second),
          planning_issue_id: planning.id
        })

      query = GoalRuns.ended_planning_issue_ids_query()
      selected = Repo.all(query)
      assert planning.id in selected
      assert older_planning.id in selected

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^ended.id),
          set: [acknowledged_at: DateTime.add(t, -1, :second)]
        )

      assert planning.id in Repo.all(query)

      current = goal_task!(company, goal)
      open = goal_run!(company, goal, %{started_at: t, planning_issue_id: current.id})
      selected = Repo.all(query)
      assert planning.id in selected
      assert older_planning.id in selected
      refute current.id in selected

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^open.id),
          set: [status: :paused, paused_at: t]
        )

      refute current.id in Repo.all(query)
    end

    test "ended_planning_issue_ids_query/0 leaves a NOT IN filter safe when an ended run has no planning task",
         %{company: company, goal: goal} do
      goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      ordinary = goal_task!(company, goal)

      remaining =
        Repo.all(
          from i in Issue,
            where:
              i.company_id == ^company.id and
                i.id not in subquery(GoalRuns.ended_planning_issue_ids_query()),
            select: i.id
        )

      assert ordinary.id in remaining

      assert Repo.all(
               from(r in GoalRuns.ended_planning_issue_ids_query(),
                 where: r.company_id == ^company.id
               )
             ) == []
    end

    test "HeartbeatEngine.count_goal_runs_since/2 counts started agent runs on the goal's tasks",
         %{company: company, project: project, goal: goal, cto: cto} do
      since = DateTime.add(now(), -600, :second)
      task = goal_task!(company, goal)
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      foreign_agent =
        Repo.insert!(%Cympho.Agents.Agent{
          company_id: foreign_company.id,
          name: "Foreign Eng",
          role: :engineer,
          adapter: :claude_code
        })

      # Historical cross-company link bypassing Issue.changeset/2 company check
      foreign_task =
        Repo.insert!(%Cympho.Issues.Issue{
          company_id: foreign_company.id,
          goal_id: goal.id,
          status: :todo,
          title: "Foreign"
        })

      assert HeartbeatEngine.count_goal_runs_since(goal.id, since) == 0

      agent_run!(cto, task, %{started_at: since})
      agent_run!(cto, task, %{started_at: DateTime.add(since, 60, :second)})
      agent_run!(cto, task, %{status: "failed", started_at: DateTime.add(since, 120, :second)})
      agent_run!(cto, planning, %{started_at: DateTime.add(since, 180, :second)})

      agent_run!(cto, task, %{
        status: "running",
        started_at: DateTime.add(since, 240, :second),
        completed_at: nil
      })

      agent_run!(cto, task, %{status: "pending", started_at: nil, completed_at: nil})
      agent_run!(cto, task, %{started_at: DateTime.add(since, -60, :second)})
      agent_run!(cto, other_task, %{started_at: DateTime.add(since, 60, :second)})
      agent_run!(foreign_agent, foreign_task, %{started_at: DateTime.add(since, 60, :second)})

      agent_run!(foreign_agent, task, %{
        company_id: foreign_company.id,
        started_at: DateTime.add(since, 60, :second)
      })

      agent_run!(cto, foreign_task, %{
        company_id: company.id,
        started_at: DateTime.add(since, 60, :second)
      })

      assert HeartbeatEngine.count_goal_runs_since(goal.id, since) == 5
    end

    test "active_run/2 and running_run/1 find the company's open run",
         %{company: company, goal: goal} do
      assert GoalRuns.active_run(company.id) == nil
      assert GoalRuns.active_run(nil) == nil

      _ended =
        goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})

      assert GoalRuns.active_run(company.id) == nil

      paused = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      id = paused.id

      assert %GoalRun{id: ^id, goal: %Goal{}} =
               GoalRuns.active_run(company.id, preload: [:goal])

      assert GoalRuns.running_run(company.id) == nil

      {1, _} = Repo.update_all(from(r in GoalRun, where: r.id == ^id), set: [status: :running])
      assert %GoalRun{id: ^id} = GoalRuns.running_run(company.id)
    end

    test "company-scoped lookups do not return another company's runs or CEO",
         %{company: company, goal: goal} do
      unique = System.unique_integer([:positive])

      {:ok, other_company} =
        Companies.create_company(%{name: "Empty Co #{unique}", slug: "empty-co-#{unique}"})

      run = goal_run!(company, goal)

      assert GoalRuns.active_run(other_company.id) == nil
      assert GoalRuns.running_run(other_company.id) == nil
      assert GoalRuns.seat_cap(other_company.id) == nil
      assert GoalRuns.ceo(other_company.id) == {:error, :not_found}

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :ended, stop_reason: :deadline, ended_at: now()]
        )

      assert GoalRuns.ended_unacknowledged(other_company.id) == []
    end

    test "latest_run/2 picks the newest start even when it ended and was inserted earlier",
         %{company: company, goal: goal} do
      t = now()

      _older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -30, :second)
        })

      _acknowledged =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :stalled,
          started_at: DateTime.add(t, -9_000, :second),
          ended_at: DateTime.add(t, -8_000, :second),
          acknowledged_at: DateTime.add(t, -7_000, :second),
          inserted_at: DateTime.add(t, -45, :second)
        })

      newer =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -60, :second),
          ended_at: DateTime.add(t, -30, :second),
          inserted_at: DateTime.add(t, -60, :second)
        })

      assert GoalRuns.latest_run(goal.id).id == newer.id
      assert %GoalRun{goal: %Goal{}} = GoalRuns.latest_run(goal.id, preload: [:goal])
      assert GoalRuns.latest_run(Ecto.UUID.generate()) == nil
    end

    test "latest_run/2 breaks equal start times by newest inserted_at",
         %{company: company, goal: goal} do
      t = now()

      _older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -3_600, :second)
        })

      newer =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -1_800, :second)
        })

      assert GoalRuns.latest_run(goal.id).id == newer.id
    end

    test "ended_unacknowledged/1 lists all matching goals by newest end, with goals preloaded",
         %{company: company, goal: goal} do
      t = now()

      older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -7_200, :second)
        })

      {:ok, other_goal} = Goals.create_goal(%{title: "Other mission", company_id: company.id})

      later_ended =
        goal_run!(company, other_goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -10_800, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -10_800, :second)
        })

      _acknowledged =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :stalled,
          started_at: DateTime.add(t, -9_000, :second),
          ended_at: DateTime.add(t, -8_000, :second),
          acknowledged_at: DateTime.add(t, -7_000, :second)
        })

      _running = goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})

      assert [%GoalRun{goal: %Goal{}} = first, %GoalRun{goal: %Goal{}} = second] =
               GoalRuns.ended_unacknowledged(company.id)

      assert [first.id, second.id] == [later_ended.id, older.id]
      assert [first.goal.id, second.goal.id] == [other_goal.id, goal.id]
    end

    test "seat_cap/1 follows the newest run until it is acknowledged; running_max_agents/0 lists running runs",
         %{company: company, goal: goal} do
      assert GoalRuns.seat_cap(company.id) == nil
      t = now()

      {:ok, older_goal} = Goals.create_goal(%{title: "Older mission", company_id: company.id})

      _older =
        goal_run!(company, older_goal, %{
          status: :ended,
          stop_reason: :deadline,
          max_agents: 9,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -30, :second)
        })

      run =
        goal_run!(company, goal, %{
          max_agents: 5,
          started_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -60, :second)
        })

      assert GoalRuns.seat_cap(company.id) == 5
      assert GoalRuns.running_max_agents()[company.id] == 5

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :paused, paused_at: now()]
        )

      assert GoalRuns.seat_cap(company.id) == 5
      refute Map.has_key?(GoalRuns.running_max_agents(), company.id)

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :ended, stop_reason: :deadline, ended_at: now()]
        )

      assert GoalRuns.seat_cap(company.id) == 5

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: [acknowledged_at: now()])

      assert GoalRuns.seat_cap(company.id) == nil
    end

    test "checks_late?/2 is true for an open run whose last check is over 15 minutes old" do
      at = ~U[2026-11-13 12:00:00Z]

      run = %GoalRun{
        status: :running,
        started_at: ~U[2026-11-13 09:00:00Z],
        last_ticked_at: ~U[2026-11-13 11:50:00Z]
      }

      refute GoalRuns.checks_late?(run, at)
      assert GoalRuns.checks_late?(%{run | last_ticked_at: ~U[2026-11-13 11:44:00Z]}, at)
      assert GoalRuns.checks_late?(%{run | last_ticked_at: nil}, at)

      refute GoalRuns.checks_late?(
               %{run | last_ticked_at: nil, started_at: DateTime.add(at, -60, :second)},
               at
             )

      refute GoalRuns.checks_late?(%{run | last_ticked_at: DateTime.add(at, -900, :second)}, at)

      assert GoalRuns.checks_late?(
               %{run | status: :paused, last_ticked_at: ~U[2026-11-13 11:00:00Z]},
               at
             )

      refute GoalRuns.checks_late?(
               %{run | status: :ended, last_ticked_at: ~U[2026-11-13 11:00:00Z]},
               at
             )
    end

    test "memory_denied?/1 is true only for a memory denial under 10 minutes old" do
      assert GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_low,
               last_denial_age_ms: 30_000
             })

      assert GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_unknown,
               last_denial_age_ms: 600_000
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_low,
               last_denial_age_ms: 600_001
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :local_slots_exhausted,
               last_denial_age_ms: 1_000
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :admission_unavailable,
               last_denial_age_ms: nil
             })
    end

    test "subscribe/1 receives the company's goal run messages", %{company: company} do
      assert :ok = GoalRuns.subscribe(company.id)
      Cympho.PubSubGuard.company_broadcast(company.id, "goal_runs", {:goal_run_changed, "x"})
      assert_receive {:goal_run_changed, "x"}
    end

    test "ceo/1 picks the oldest live CEO and ignores terminated or pending-approval CEOs",
         %{company: company, ceo: ceo} do
      assert GoalRuns.ceo(nil) == {:error, :not_found}
      assert {:ok, %Agent{id: found_id}} = GoalRuns.ceo(company.id)
      assert found_id == ceo.id

      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert GoalRuns.ceo(company.id) == {:error, :not_found}

      _pending_gov =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Pending CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :paused,
          governance_status: "pending_approval"
        })

      _pending_status =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Pending Status CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :pending_approval,
          governance_status: "active"
        })

      _gov_terminated =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Gov Term CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "terminated"
        })

      assert GoalRuns.ceo(company.id) == {:error, :not_found}

      {1, _} = Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :paused])

      _backup =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Backup CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "active",
          inserted_at: DateTime.add(ceo.inserted_at, 10, :second)
        })

      assert {:ok, %Agent{id: live_id}} = GoalRuns.ceo(company.id)
      assert live_id == ceo.id
    end

    test "usage/1 counts goal spend and goal agent runs since the start, and seats",
         %{company: company, project: project, goal: goal, cto: cto} do
      t = now()
      run = goal_run!(company, goal, %{started_at: DateTime.add(t, -600, :second)})
      task = goal_task!(company, goal)

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)

      spend!(task, cto, "12.50")
      boundary = spend!(task, cto, "0.75")
      Repo.update!(Ecto.Changeset.change(boundary, inserted_at: run.started_at))
      spend!(other_task, cto, "40")
      before = spend!(task, cto, "99")

      {1, _} =
        Repo.update_all(from(u in TokenUsage, where: u.id == ^before.id),
          set: [inserted_at: DateTime.add(t, -3_600, :second)]
        )

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical usage belonging to another company but linked to this goal.
      Repo.insert!(%TokenUsage{
        company_id: foreign_company.id,
        goal_id: goal.id,
        provider: "claude_code",
        model: "unknown",
        cost_usd: Decimal.new("99"),
        inserted_at: DateTime.add(run.started_at, 1, :second)
      })

      agent_run!(cto, task, %{started_at: DateTime.add(t, -300, :second)})
      agent_run!(cto, task, %{started_at: DateTime.add(t, -3_600, :second)})
      agent_run!(cto, other_task, %{started_at: DateTime.add(t, -300, :second)})

      usage = GoalRuns.usage(run)
      assert Decimal.eq?(usage.spent, Decimal.new("13.25"))
      assert usage.runs == 1
      assert usage.seats == 4

      agent_run!(cto, task, %{started_at: run.started_at})
      assert GoalRuns.usage(run).runs == 2
    end

    test "usage/1 is zero for a run with nothing recorded", %{company: company, goal: goal} do
      usage = GoalRuns.usage(goal_run!(company, goal))
      assert Decimal.eq?(usage.spent, Decimal.new("0"))
      assert usage.runs == 0
    end

    test "seats_filled/1 leaves out the CEO, terminated agents and temporary agents",
         %{company: company} do
      %{company: other} = mission_company!(engineer_count: 2)
      assert GoalRuns.seats_filled(other.id) == 5
      assert GoalRuns.seats_filled(company.id) == 4

      for attrs <- [
            %{name: "Gone", status: :terminated},
            %{name: "Voted out", governance_status: "terminated"},
            %{name: "Swarm worker", config: %{"temporary" => true}},
            %{name: "Temporary worker", runtime_config: %{"temporary" => true}},
            %{name: "One-time worker", runtime_config: %{"one_time" => true}},
            %{name: "Second CEO", role: :ceo},
            %{name: "New hire"}
          ] do
        {:ok, _agent} =
          Agents.create_agent(Map.merge(%{role: :engineer, company_id: company.id}, attrs))
      end

      assert GoalRuns.seats_filled(company.id) == 5
    end

    test "task_counts/1 counts goal work by status and leaves out planning tasks",
         %{company: company, project: project} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Counted", company_id: company.id, project_id: project.id})

      goal_task!(company, goal, %{status: :todo, origin_type: "agent_action"})

      for status <- [:todo, :in_progress, :blocked, :done, :in_review, :backlog, :cancelled] do
        goal_task!(company, goal, %{status: status})
      end

      goal_task!(company, goal, %{status: :todo, origin_type: "backlog_planner"})

      assert GoalRuns.task_counts(goal.id) == %{
               backlog: 1,
               todo: 2,
               in_progress: 1,
               in_review: 1,
               blocked: 1,
               done: 1,
               cancelled: 1,
               open: 6
             }
    end

    test "recent_initiatives/2 lists goal work with no parent, newest first",
         %{company: company, project: project, cto: cto} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Initiatives", company_id: company.id, project_id: project.id})

      first =
        company
        |> goal_task!(goal, %{assignee_id: cto.id, origin_type: "onboarding"})
        |> backdate!(300)

      second = company |> goal_task!(goal) |> backdate!(200)
      third = company |> goal_task!(goal) |> backdate!(100)
      _child = goal_task!(company, goal, %{parent_id: first.id})
      _planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      assert Enum.map(GoalRuns.recent_initiatives(goal.id, 2), & &1.id) == [third.id, second.id]

      assert [_, _, %Issue{id: first_id, assignee: %Agent{id: assignee_id}}] =
               GoalRuns.recent_initiatives(goal.id, 10)

      assert first_id == first.id
      assert assignee_id == cto.id
    end

    test "task_counts/1 and recent_initiatives/2 ignore historical issues from another company",
         %{company: company, project: project} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Isolated", company_id: company.id, project_id: project.id})

      own_task = goal_task!(company, goal, %{status: :todo})
      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical cross-company link bypassing Issue.changeset/2 company check
      Repo.insert!(%Issue{
        company_id: foreign_company.id,
        goal_id: goal.id,
        status: :in_progress,
        title: "Foreign initiative"
      })

      assert GoalRuns.task_counts(goal.id).open == 1
      assert GoalRuns.task_counts(goal.id).in_progress == 0
      assert Enum.map(GoalRuns.recent_initiatives(goal.id, 10), & &1.id) == [own_task.id]
    end

    test "company_headroom/1 reads the company's own limit and never goes below zero",
         %{company: company, goal: goal, cto: cto} do
      assert %{limit: limit, spent: spent, left: left, days: 30} =
               GoalRuns.company_headroom(company.id)

      assert Decimal.eq?(limit, Decimal.new("100"))
      assert Decimal.eq?(spent, Decimal.new("0"))
      assert Decimal.eq?(left, Decimal.new("100"))

      task = goal_task!(company, goal)
      spend!(task, cto, "30")
      first = GoalRuns.company_headroom(company.id)
      assert Decimal.eq?(first.spent, Decimal.new("30"))
      assert Decimal.eq?(first.left, Decimal.new("70"))

      spend!(task, cto, "120")
      over_limit = GoalRuns.company_headroom(company.id)
      assert Decimal.eq?(over_limit.spent, Decimal.new("150"))
      assert Decimal.eq?(over_limit.left, Decimal.new("0"))
    end

    test "company_headroom/1 is nil when the company has no limit" do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Companies.create_company(%{name: "No limit #{unique}", slug: "no-limit-#{unique}"})

      assert GoalRuns.company_headroom(company.id) == nil
    end

    test "breaker_pause_kind/1 names the three breaker pauses and nothing else" do
      paused = %Agent{
        status: :paused,
        governance_status: "paused",
        paused_by_user_id: nil,
        runtime_config: %{}
      }

      kind = fn reason -> GoalRuns.breaker_pause_kind(%{paused | pause_reason: reason}) end

      assert kind.("Provider circuit breaker paused this agent after a rate limit.") == :provider

      assert kind.(
               "No-progress circuit breaker paused this agent after 3 consecutive action-contract failures."
             ) == :breaker

      assert kind.(
               "Adapter circuit breaker paused this agent after 3 consecutive adapter resolution failures."
             ) == :breaker

      assert kind.("Budget hard stop abc: company spend 100 USD reached 100 USD.") == nil
      assert kind.("3 failed attempts in a row on NW-10") == nil
      assert kind.(nil) == nil

      for bad_gov <- ["active", "terminated", "pending_approval"] do
        assert GoalRuns.breaker_pause_kind(%{
                 paused
                 | governance_status: bad_gov,
                   pause_reason: "Provider circuit breaker paused this agent."
               }) == nil
      end

      assert GoalRuns.breaker_pause_kind(%{
               paused
               | pause_reason: "Provider circuit breaker paused this agent.",
                 paused_by_user_id: Ecto.UUID.generate()
             }) == nil

      assert GoalRuns.breaker_pause_kind(%{
               paused
               | pause_reason: "Provider circuit breaker paused this agent.",
                 runtime_config: %{
                   "company_runtime_pause" => %{"source" => "global_runtime_control"}
                 }
             }) == nil

      assert GoalRuns.breaker_pause_kind(%Agent{
               status: :idle,
               governance_status: "paused",
               pause_reason: "Provider circuit breaker paused this agent."
             }) == nil
    end

    test "latest_ceo_update/1 is the CEO's newest plain comment on the planning task, cut to 280 characters",
         %{company: company, goal: goal, ceo: ceo, cto: cto} do
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: ceo.id})
      run = goal_run!(company, goal, %{planning_issue_id: planning.id})
      assert GoalRuns.latest_ceo_update(run) == nil

      t = DateTime.utc_now()
      comment!(planning, ceo, "  Older update \n", DateTime.add(t, -400, :second))
      other_task = goal_task!(company, goal)
      comment!(other_task, ceo, "Newer note on another task", t)
      assert %{body: "Older update"} = GoalRuns.latest_ceo_update(run)

      newest =
        comment!(planning, ceo, String.duplicate("a", 300), DateTime.add(t, -300, :second))

      comment!(
        planning,
        ceo,
        "Seeded.\n```cympho-actions\n{\"actions\": []}\n```",
        DateTime.add(t, -200, :second)
      )

      comment!(planning, cto, "CTO note", DateTime.add(t, -100, :second))

      assert %{body: body, at: at, author: %Agent{id: author_id}} =
               GoalRuns.latest_ceo_update(run)

      assert body == String.duplicate("a", 280)
      assert at == newest.inserted_at
      assert author_id == ceo.id
      assert GoalRuns.latest_ceo_update(%{run | planning_issue_id: nil}) == nil

      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert GoalRuns.latest_ceo_update(run) == nil
    end

    test "closed_goal_ids/0 leaves out goals with no run and goals under their limits",
         %{company: company, project: project, goal: goal} do
      {:ok, no_run} =
        Goals.create_goal(%{title: "No run", company_id: company.id, project_id: project.id})

      goal_run!(company, goal, %{max_runs: 5, spend_limit_usd: Decimal.new("10")})

      closed = GoalRuns.closed_goal_ids()
      refute goal.id in closed
      refute no_run.id in closed
    end

    test "closed_goal_ids/0 closes the goal of a paused run", %{company: company, goal: goal} do
      goal_run!(company, goal, %{status: :paused, paused_at: now()})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of an ended run until it is acknowledged",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      assert goal.id in GoalRuns.closed_goal_ids()

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: [acknowledged_at: now()])

      refute goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run past its stop date",
         %{company: company, goal: goal} do
      goal_run!(company, goal, %{stop_on: DateTime.add(now(), -60, :second)})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run at its run total",
         %{company: company, project: project, goal: goal, cto: cto} do
      t = now()
      goal_run!(company, goal, %{max_runs: 2, started_at: DateTime.add(t, -600, :second)})
      task = goal_task!(company, goal)

      agent_run!(cto, task, %{started_at: DateTime.add(t, -300, :second)})
      agent_run!(cto, task, %{started_at: DateTime.add(t, -3_600, :second)})
      refute goal.id in GoalRuns.closed_goal_ids()

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)
      agent_run!(cto, other_task, %{started_at: DateTime.add(t, -300, :second)})
      refute goal.id in GoalRuns.closed_goal_ids()

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Only the run's company differs; the issue still belongs to this company and goal.
      agent_run!(cto, task, %{
        company_id: foreign_company.id,
        started_at: DateTime.add(t, -300, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      # Historical cross-company link bypassing Issue.changeset/2 company check.
      foreign_task =
        Repo.insert!(%Issue{
          company_id: foreign_company.id,
          goal_id: goal.id,
          status: :todo,
          title: "Foreign initiative"
        })

      # Only the issue's company differs; this run still belongs to the target company.
      agent_run!(cto, foreign_task, %{
        company_id: company.id,
        started_at: DateTime.add(t, -300, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      agent_run!(cto, task, %{status: "failed", started_at: DateTime.add(t, -200, :second)})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run at its spend",
         %{company: company, project: project, goal: goal, cto: cto} do
      run = goal_run!(company, goal, %{spend_limit_usd: Decimal.new("10")})
      task = goal_task!(company, goal)
      before = spend!(task, cto, "99")

      {1, _} =
        Repo.update_all(from(u in TokenUsage, where: u.id == ^before.id),
          set: [inserted_at: DateTime.add(run.started_at, -1, :second)]
        )

      refute goal.id in GoalRuns.closed_goal_ids()

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)
      spend!(other_task, cto, "99")
      refute goal.id in GoalRuns.closed_goal_ids()

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical usage belonging to another company but linked to this goal.
      Repo.insert!(%TokenUsage{
        company_id: foreign_company.id,
        goal_id: goal.id,
        provider: "claude_code",
        model: "unknown",
        cost_usd: Decimal.new("99"),
        inserted_at: DateTime.add(run.started_at, 1, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      spend!(task, cto, "9.99")
      refute goal.id in GoalRuns.closed_goal_ids()

      spend!(task, cto, "0.01")
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 reads only the newest run of a goal", %{company: company, goal: goal} do
      t = now()

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        started_at: DateTime.add(t, -7_200, :second),
        ended_at: DateTime.add(t, -3_600, :second)
      })

      goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})

      refute goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 keeps a closed goal when a different goal has a newer run",
         %{company: company, goal: goal} do
      t = now()
      {:ok, other} = Goals.create_goal(%{title: "Other mission", company_id: company.id})

      goal_run!(company, other, %{
        status: :ended,
        stop_reason: :deadline,
        started_at: DateTime.add(t, -7_200, :second),
        ended_at: DateTime.add(t, -3_600, :second)
      })

      goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})
      closed = GoalRuns.closed_goal_ids()
      assert other.id in closed
      refute goal.id in closed
    end

    test "closed_goal_ids/0 uses the later insertion when starts tie, whether it opens or closes the goal",
         %{company: company, goal: goal} do
      t = now()
      start = DateTime.add(t, -7_200, :second)
      earlier = DateTime.add(t, -3_600, :second)
      later = DateTime.add(t, -1_800, :second)
      ended = %{status: :ended, stop_reason: :deadline, started_at: start, ended_at: t}

      goal_run!(
        company,
        goal,
        Map.merge(ended, %{id: "ffffffff-ffff-4fff-bfff-ffffffffffff", inserted_at: earlier})
      )

      goal_run!(company, goal, %{
        id: "00000000-0000-4000-8000-000000000001",
        started_at: start,
        inserted_at: later
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      {:ok, unseen} = Goals.create_goal(%{title: "Unseen latest end", company_id: company.id})
      goal_run!(company, unseen, Map.merge(ended, %{acknowledged_at: t, inserted_at: earlier}))
      goal_run!(company, unseen, Map.put(ended, :inserted_at, later))
      assert unseen.id in GoalRuns.closed_goal_ids()

      {:ok, seen} = Goals.create_goal(%{title: "Seen latest end", company_id: company.id})
      goal_run!(company, seen, Map.put(ended, :inserted_at, earlier))
      goal_run!(company, seen, Map.merge(ended, %{acknowledged_at: t, inserted_at: later}))
      refute seen.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 counts runs and spend at started_at but not a never-started run",
         %{company: company, goal: goal, cto: cto} do
      t = now()
      start = DateTime.add(t, -600, :second)

      run =
        goal_run!(company, goal, %{
          max_runs: 2,
          spend_limit_usd: Decimal.new("10"),
          started_at: start
        })

      task = goal_task!(company, goal)
      agent_run!(cto, task, %{started_at: start})
      agent_run!(cto, task, %{status: "pending", started_at: nil, completed_at: nil})
      refute goal.id in GoalRuns.closed_goal_ids()
      assert GoalRuns.usage(run).runs == 1

      agent_run!(cto, task, %{started_at: DateTime.add(start, 1, :second)})
      assert goal.id in GoalRuns.closed_goal_ids()
      assert GoalRuns.usage(run).runs == 2

      Repo.update!(
        Ecto.Changeset.change(run,
          status: :ended,
          stop_reason: :run_limit,
          ended_at: t,
          acknowledged_at: t
        )
      )

      {:ok, other} = Goals.create_goal(%{title: "Spend edge", company_id: company.id})

      budget =
        goal_run!(company, other, %{
          spend_limit_usd: Decimal.new("10"),
          started_at: DateTime.add(t, -300, :second)
        })

      other_task = goal_task!(company, other)
      charge = spend!(other_task, cto, "10")
      refute Decimal.lt?(GoalRuns.usage(budget).spent, Decimal.new("10"))
      at_start = Repo.update!(Ecto.Changeset.change(charge, inserted_at: budget.started_at))
      assert Decimal.eq?(GoalRuns.usage(budget).spent, Decimal.new("10"))
      assert other.id in GoalRuns.closed_goal_ids()

      Repo.update!(
        Ecto.Changeset.change(at_start, inserted_at: DateTime.add(budget.started_at, -1, :second))
      )

      refute other.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes at the stop second, not a second before",
         %{company: company, goal: goal} do
      t = now()
      run = goal_run!(company, goal, %{stop_on: DateTime.add(t, -1, :second)})

      with_mock DateTime, [:passthrough], utc_now: fn -> t end do
        assert goal.id in GoalRuns.closed_goal_ids()
        at_stop = Repo.update!(Ecto.Changeset.change(run, stop_on: t))
        assert goal.id in GoalRuns.closed_goal_ids()
        Repo.update!(Ecto.Changeset.change(at_stop, stop_on: DateTime.add(t, 1, :second)))
        refute goal.id in GoalRuns.closed_goal_ids()
      end
    end

    test "closed_goal_ids_query/0 works as a subquery of an issue query",
         %{company: company, goal: goal} do
      goal_run!(company, goal, %{status: :paused, paused_at: now()})
      inside = goal_task!(company, goal)
      outside = goal_task!(company, goal, %{goal_id: nil})

      ids =
        from(i in Issue,
          where: i.company_id == ^company.id,
          where: is_nil(i.goal_id) or i.goal_id not in subquery(GoalRuns.closed_goal_ids_query()),
          select: i.id
        )
        |> Repo.all()

      assert outside.id in ids
      refute inside.id in ids
    end
  end

  describe "GoalRun" do
    test "stop_reasons/0 lists the ten reasons in spec order" do
      assert GoalRun.stop_reasons() == [
               :goal_met,
               :spend_limit,
               :run_limit,
               :deadline,
               :stalled,
               :no_capacity,
               :ceo_unrecoverable,
               :provider_limit,
               :company_spend_limit,
               :owner_stopped
             ]
    end

    test "reason_label/2 gives the owner label of every reason" do
      expected = %{
        goal_met: "Goal met",
        spend_limit: "Stopped at the spending limit",
        run_limit: "Stopped at the run limit",
        deadline: "Stopped on the stop date",
        stalled: "Stopped: no progress",
        no_capacity: "Stopped: the server ran out of memory",
        ceo_unrecoverable: "Stopped: the CEO could not recover",
        provider_limit: "Stopped: the model provider refused work for 24 hours",
        company_spend_limit: "Stopped at the company's spending limit",
        owner_stopped: "Stopped by you"
      }

      for reason <- GoalRun.stop_reasons() do
        assert GoalRun.reason_label(reason) == Map.fetch!(expected, reason)
      end

      assert GoalRun.reason_label(:goal_met, 0) == "Goal met"
      assert GoalRun.reason_label(:goal_met, 1) == "Goal met, 1 task left open"
      assert GoalRun.reason_label(:goal_met, 3) == "Goal met, 3 tasks left open"
      assert GoalRun.reason_label(:deadline, 3) == "Stopped on the stop date"
    end

    test "days/2 counts from day 1, stops at the end date and never passes the total" do
      run = %GoalRun{started_at: ~U[2026-11-13 09:12:00Z], stop_on: ~U[2026-11-27 09:12:00Z]}

      assert GoalRun.days(run, ~U[2026-11-13 18:00:00Z]) == {1, 14}
      assert GoalRun.days(run, ~U[2026-11-14 00:00:00Z]) == {2, 14}
      assert GoalRun.days(run, ~U[2026-11-15 10:00:00Z]) == {3, 14}
      assert GoalRun.days(run, ~U[2026-12-30 10:00:00Z]) == {14, 14}

      assert GoalRun.days(%{run | stop_on: ~U[2026-11-27 09:12:01Z]}, ~U[2026-11-13 18:00:00Z]) ==
               {1, 15}

      assert GoalRun.days(%{run | ended_at: ~U[2026-11-24 16:40:00Z]}, ~U[2026-12-01 00:00:00Z]) ==
               {12, 14}

      assert GoalRun.days(%{run | stop_on: ~U[2026-11-13 21:00:00Z]}, ~U[2026-11-13 22:00:00Z]) ==
               {1, 1}
    end

    test "the database allows one open run per company; ended runs do not count",
         %{company: other_company, goal: other_company_goal} do
      now = now()

      for existing <- [:running, :paused], incoming <- [:running, :paused] do
        %{company: company, goal: goal} = mission_company!()
        {:ok, other_goal} = Goals.create_goal(%{title: "Another goal", company_id: company.id})

        _ended =
          goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now})

        _open = goal_run!(company, goal, %{status: existing})

        assert {:error, changeset} =
                 %GoalRun{
                   company_id: company.id,
                   goal_id: other_goal.id,
                   status: incoming,
                   started_at: now
                 }
                 |> GoalRun.limits_changeset(%{
                   "max_agents" => 4,
                   "spend_limit_usd" => "5",
                   "stop_on" => DateTime.add(now, 86_400, :second),
                   "max_runs" => 10
                 })
                 |> Repo.insert()

        assert {"has already been taken", opts} = changeset.errors[:company_id]
        assert opts[:constraint] == :unique
      end

      assert %GoalRun{status: :running} = goal_run!(other_company, other_company_goal)
    end

    test "limits_changeset/2 rejects non-finite or trailing-junk spend limits without crashing",
         %{company: company, goal: goal} do
      now = now()
      stop_on = DateTime.add(now, 86_400, :second)
      run = %GoalRun{company_id: company.id, goal_id: goal.id, status: :running, started_at: now}

      base = %{
        max_agents: "4",
        spend_limit_usd: "5",
        stop_on: DateTime.to_iso8601(stop_on),
        max_runs: "10"
      }

      string_base = Map.new(base, fn {key, value} -> {Atom.to_string(key), value} end)

      for attrs <- [base, string_base] do
        changeset = GoalRun.limits_changeset(run, attrs)

        assert changeset.valid?
        assert get_field(changeset, :max_agents) == 4
        assert get_field(changeset, :max_runs) == 10
        assert Decimal.equal?(get_field(changeset, :spend_limit_usd), Decimal.new("5"))
        assert get_field(changeset, :stop_on) == stop_on
      end

      for {field, bad_values} <- [
            max_agents: [0, -1, 1.5, "1.5"],
            max_runs: [0, -1, 1.5, "1.5"],
            spend_limit_usd: ["0", "-1"]
          ],
          bad <- bad_values do
        changeset = GoalRun.limits_changeset(run, Map.put(base, field, bad))

        refute changeset.valid?
        assert Map.has_key?(errors_on(changeset), field)
      end

      for field <- [:max_agents, :max_runs, :spend_limit_usd, :stop_on] do
        changeset = GoalRun.limits_changeset(run, Map.delete(base, field))

        refute changeset.valid?
        assert Map.has_key?(errors_on(changeset), field)
      end

      for bad <- [
            "Inf",
            "-Inf",
            "Infinity",
            "NaN",
            "10abc",
            Decimal.new("Inf"),
            Decimal.new("-Inf"),
            Decimal.new("NaN")
          ],
          attrs <- [
            Map.put(base, :spend_limit_usd, bad),
            Map.put(string_base, "spend_limit_usd", bad)
          ] do
        changeset = GoalRun.limits_changeset(run, attrs)

        refute changeset.valid?
        assert errors_on(changeset).spend_limit_usd != []
      end

      for bad <- ["1000000000", "1e400"] do
        changeset = GoalRun.limits_changeset(run, Map.put(base, :spend_limit_usd, bad))

        assert errors_on(changeset).spend_limit_usd == ["must be less than $1,000,000,000"]
      end

      assert GoalRun.limits_changeset(run, Map.put(base, :spend_limit_usd, "999999999.99")).valid?

      for field <- [:max_agents, :max_runs] do
        for attrs <- [
              Map.put(base, field, 2_147_483_647),
              Map.put(string_base, Atom.to_string(field), "2147483647")
            ] do
          changeset = GoalRun.limits_changeset(run, attrs)

          assert changeset.valid?
          assert get_field(changeset, field) == 2_147_483_647
        end

        for attrs <- [
              Map.put(base, field, 2_147_483_648),
              Map.put(string_base, Atom.to_string(field), "2147483648")
            ] do
          changeset = GoalRun.limits_changeset(run, attrs)

          refute changeset.valid?
          assert Map.has_key?(errors_on(changeset), field)
        end
      end
    end
  end

  describe "deletion" do
    setup do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Companies.create_company(%{name: "Deletion Co #{unique}", slug: "deletion-co-#{unique}"})

      {:ok, goal} = Goals.create_goal(%{title: "Delete me", company_id: company.id})
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now(),
          planning_issue_id: planning.id
        })

      %{plain_company: company, plain_goal: goal, ended_run: run}
    end

    test "Goals.delete_goal/1 succeeds and removes the goal's ended run",
         %{plain_goal: goal, ended_run: run} do
      assert {:ok, _deleted} = Goals.delete_goal(goal)
      assert Repo.get(GoalRun, run.id) == nil
    end

    test "Companies.delete_company/1 succeeds for a synthetic company without audit rows when an ended run exists",
         %{plain_company: company, ended_run: run} do
      assert {:ok, _deleted} = Companies.delete_company(company)
      assert Repo.get(GoalRun, run.id) == nil
    end

    test "Goals.delete_goal/1 succeeds after a real start/3 and finish/3",
         %{goal: goal, user: user} do
      stand_in_stops!()
      assert {:ok, run} = GoalRuns.start(goal, user, valid_attrs())
      assert {:ok, _ended} = GoalRuns.finish(run, :deadline)
      assert {:ok, _deleted} = Goals.delete_goal(goal)
      assert Repo.get(GoalRun, run.id) == nil
    end

    for status <- [:running, :paused] do
      test "Goals.delete_goal/1 refuses when a #{status} run exists and keeps the goal, run and task links",
           %{company: company, goal: goal, user: user} do
        stand_in_stops!()
        stale_goal = goal
        planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})
        work_task = goal_task!(company, goal, %{title: "Linked task #{unquote(status)}"})

        assert {:ok, started} = GoalRuns.start(goal, user, valid_attrs())
        assert {:ok, run} = GoalRuns.put_planning_issue(started, planning.id)

        run =
          case unquote(status) do
            :running ->
              run

            :paused ->
              assert {:ok, paused} = GoalRuns.pause(run, user)
              paused
          end

        assert run.status == unquote(status)
        assert {:error, :open_goal_run} = Goals.delete_goal(stale_goal)
        assert {:ok, _goal} = Goals.get_company_goal(company.id, goal.id)
        assert %GoalRun{status: unquote(status)} = Repo.get!(GoalRun, run.id)
        assert Repo.get!(Issue, planning.id).goal_id == goal.id
        assert Repo.get!(Issue, work_task.id).goal_id == goal.id
      end
    end

    test "Goals.delete_goal/1 locks the company before checking open runs and skips the company lock when company_id is nil",
         %{company: company, goal: goal, user: user} do
      stand_in_stops!()
      assert {:ok, _run} = GoalRuns.start(goal, user, valid_attrs())

      refused_queries =
        capture_repo_queries(fn ->
          assert {:error, :open_goal_run} = Goals.delete_goal(goal)
        end)

      refused_company_idx =
        Enum.find_index(refused_queries, fn q ->
          String.contains?(q, ~s(FROM "companies")) and String.contains?(q, "FOR NO KEY UPDATE")
        end)

      refused_run_idx =
        Enum.find_index(refused_queries, fn q ->
          String.contains?(q, ~s(FROM "goal_runs")) and String.contains?(q, "FOR UPDATE")
        end)

      assert is_integer(refused_company_idx)
      assert is_integer(refused_run_idx)
      assert refused_company_idx < refused_run_idx
      refute Enum.any?(refused_queries, &String.contains?(&1, ~s(DELETE FROM "goals")))

      {:ok, plain_goal} =
        Goals.create_goal(%{title: "Delete with no open run", company_id: company.id})

      allowed_queries =
        capture_repo_queries(fn ->
          assert {:ok, _deleted} = Goals.delete_goal(plain_goal)
        end)

      allowed_company_idx =
        Enum.find_index(allowed_queries, fn q ->
          String.contains?(q, ~s(FROM "companies")) and String.contains?(q, "FOR NO KEY UPDATE")
        end)

      allowed_run_idx =
        Enum.find_index(allowed_queries, fn q ->
          String.contains?(q, ~s(FROM "goal_runs")) and String.contains?(q, "FOR UPDATE")
        end)

      allowed_delete_idx =
        Enum.find_index(allowed_queries, &String.contains?(&1, ~s(DELETE FROM "goals")))

      assert is_integer(allowed_company_idx)
      assert is_integer(allowed_run_idx)
      assert is_integer(allowed_delete_idx)
      assert allowed_company_idx < allowed_run_idx
      assert allowed_run_idx < allowed_delete_idx
      assert {:error, :not_found} = Goals.get_company_goal(company.id, plain_goal.id)

      {:ok, nil_company_goal} = Goals.create_goal(%{title: "Nil company goal"})

      nil_queries =
        capture_repo_queries(fn ->
          assert {:ok, _deleted} = Goals.delete_goal(nil_company_goal)
        end)

      refute Enum.any?(nil_queries, fn q ->
               String.contains?(q, ~s(FROM "companies")) and
                 String.contains?(q, "FOR NO KEY UPDATE")
             end)

      assert Enum.any?(nil_queries, &String.contains?(&1, ~s(DELETE FROM "goals")))
      assert {:error, :not_found} = Goals.get_goal(nil_company_goal.id)
    end
  end

  describe "next_resume_at/3" do
    setup %{agents: agents} do
      %{engineer: Enum.find(agents, &(&1.role == :engineer))}
    end

    test "a provider pause waits 15 minutes, then 1 hour, then 4 hours, and is never bounded",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      paused_at = resume_minutes_ago(now, 1)
      attrs = %{started_at: resume_minutes_ago(now, 31)}
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      agent = resume_pause!(engineer, resume_reason(:provider), paused_at)

      for {resumes, minutes} <- [{0, 15}, {1, 60}, {2, 240}, {9, 240}] do
        run = %{run | auto_resumes: %{agent.id => %{"provider" => resume_stamps(now, resumes)}}}
        next = Cympho.GoalRuns.next_resume_at(run, agent, now)

        assert DateTime.compare(next, DateTime.add(paused_at, minutes * 60, :second)) == :eq
      end

      expected = DateTime.add(paused_at, 15 * 60, :second)
      assert Cympho.GoalRuns.next_resume_at(run, agent, now) == expected
      assert Cympho.GoalRuns.next_resume_at(%{run | status: :paused}, agent, now) == expected
      assert Cympho.GoalRuns.next_resume_at(%{run | status: :ended}, agent, now) == nil

      legacy_clock = resume_minutes_ago(now, 30)

      legacy =
        agent
        |> Ecto.Changeset.change(paused_at: nil, updated_at: legacy_clock)
        |> Repo.update!()

      assert Cympho.GoalRuns.next_resume_at(run, legacy, now) ==
               DateTime.add(legacy_clock, 15 * 60, :second)
    end

    test "other breaker pauses wait 15 minutes, at most 3 times in 24 hours",
         %{company: company, goal: goal, engineer: engineer, cto: cto} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      paused_at = resume_minutes_ago(now, 1)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      for reason <- [resume_reason(:no_progress), resume_reason(:adapter)] do
        agent = resume_pause!(engineer, reason, paused_at)

        for resumes <- 0..2 do
          run = %{run | auto_resumes: %{agent.id => %{"breaker" => resume_stamps(now, resumes)}}}
          next = Cympho.GoalRuns.next_resume_at(run, agent, now)

          assert DateTime.compare(next, DateTime.add(paused_at, 15 * 60, :second)) == :eq
        end

        stamps = resume_stamps(now, 3)
        mixed = %{agent.id => %{"provider" => stamps}, cto.id => %{"breaker" => stamps}}

        assert Cympho.GoalRuns.next_resume_at(%{run | auto_resumes: mixed}, agent, now) ==
                 DateTime.add(paused_at, 15 * 60, :second)

        bound_used = %{run | auto_resumes: %{agent.id => %{"breaker" => stamps}}}
        assert Cympho.GoalRuns.next_resume_at(bound_used, agent, now) == nil
      end
    end

    test "resume times older than 24 hours do not count",
         %{company: company, goal: goal, engineer: engineer, cto: cto} do
      now = ~U[2024-01-02 12:00:00Z]
      paused_at = resume_minutes_ago(now, 16)
      old = now |> DateTime.add(-25 * 3600, :second) |> DateTime.to_iso8601()
      attrs = %{started_at: resume_minutes_ago(now, 26 * 60)}
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      provider = resume_pause!(engineer, resume_reason(:provider), paused_at)
      breaker = resume_pause!(cto, resume_reason(:no_progress), paused_at)

      due = resume_minutes_ago(now, 1)
      assert Cympho.GoalRuns.next_resume_at(run, provider, now) == due
      assert Cympho.GoalRuns.next_resume_at(run, breaker, now) == due
      assert Cympho.GoalRuns.provider_wait_until(run, now) == due

      run = %{
        run
        | auto_resumes: %{
            provider.id => %{"provider" => [old, old]},
            breaker.id => %{"breaker" => [old, old, old]}
          }
      }

      fifteen = DateTime.add(paused_at, 15 * 60, :second)
      assert DateTime.compare(Cympho.GoalRuns.next_resume_at(run, provider, now), fifteen) == :eq
      assert DateTime.compare(Cympho.GoalRuns.next_resume_at(run, breaker, now), fifteen) == :eq
    end

    test "resume stamps count only in the rolling window at the supplied clock",
         %{company: company, goal: goal, engineer: engineer, cto: cto} do
      now = ~U[2024-01-02 12:00:00Z]
      paused_at = resume_minutes_ago(now, 1)
      attrs = %{started_at: resume_minutes_ago(now, 26 * 60)}
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      provider = resume_pause!(engineer, resume_reason(:provider), paused_at)
      breaker = resume_pause!(cto, resume_reason(:no_progress), paused_at)
      two = [DateTime.to_iso8601(now) | resume_stamps(now, 1)]
      fifteen = DateTime.add(paused_at, 15 * 60, :second)
      hour = DateTime.add(paused_at, 60 * 60, :second)

      for {offset, provider_at, breaker_at} <-
            [{-86_399, hour, nil}, {-86_400, fifteen, fifteen}, {1, fifteen, fifteen}] do
        stamp = now |> DateTime.add(offset, :second) |> DateTime.to_iso8601()

        history = %{
          provider.id => %{"provider" => [stamp]},
          breaker.id => %{"breaker" => [stamp | two]}
        }

        snapshot = %{run | auto_resumes: history}
        assert Cympho.GoalRuns.next_resume_at(snapshot, provider, now) == provider_at
        assert Cympho.GoalRuns.next_resume_at(snapshot, breaker, now) == breaker_at
      end
    end

    test "never for a person's pause, a budget pause, a company pause, or a governance-terminated or pending-approval agent",
         %{company: company, goal: goal, agents: agents, user: user} do
      [ceo, cto, engineer | rest] = agents
      extra = hd(rest)
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      paused_at = resume_minutes_ago(now, 24 * 60)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      person =
        resume_pause!(engineer, resume_reason(:no_progress), paused_at,
          paused_by_user_id: user.id
        )

      budget = resume_pause!(cto, resume_reason(:budget), paused_at)

      company_paused =
        ceo
        |> resume_pause!(resume_reason(:no_progress), paused_at)
        |> Ecto.Changeset.change(
          runtime_config:
            Map.put(ceo.runtime_config || %{}, "company_runtime_pause", %{
              "source" => "global_runtime_control"
            })
        )
        |> Repo.update!()

      eligible = resume_pause!(extra, resume_reason(:provider), paused_at)

      assert Cympho.GoalRuns.next_resume_at(run, eligible, now) ==
               DateTime.add(paused_at, 15 * 60, :second)

      assert Cympho.GoalRuns.next_resume_at(run, %{eligible | status: :terminated}, now) == nil

      terminated =
        eligible
        |> Ecto.Changeset.change(governance_status: "terminated")
        |> Repo.update!()

      pending =
        terminated
        |> Ecto.Changeset.change(governance_status: "pending_approval")
        |> Repo.update!()

      assert Cympho.GoalRuns.next_resume_at(run, person, now) == nil
      assert Cympho.GoalRuns.next_resume_at(run, budget, now) == nil
      assert Cympho.GoalRuns.next_resume_at(run, company_paused, now) == nil
      assert Cympho.GoalRuns.next_resume_at(run, terminated, now) == nil
      assert Cympho.GoalRuns.next_resume_at(run, pending, now) == nil
    end

    test "provider_wait_until/2 is the earliest provider resume, nil with none",
         %{company: company, goal: goal, engineer: engineer, cto: cto, ceo: ceo} do
      now = ~U[2024-01-02 12:00:00Z]
      attrs = %{started_at: resume_minutes_ago(now, 60)}
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal, attrs)
      other = Cympho.GoalRunsFixtures.mission_company!()
      other_run = Cympho.GoalRunsFixtures.goal_run!(other.company, other.goal, attrs)
      foreign = resume_pause!(other.cto, resume_reason(:provider), resume_minutes_ago(now, 20))

      assert Cympho.GoalRuns.next_resume_at(other_run, foreign, now) == resume_minutes_ago(now, 5)
      assert Cympho.GoalRuns.next_resume_at(run, foreign, now) == nil
      assert Cympho.GoalRuns.provider_wait_until(run, now) == nil

      [first, last] = Enum.sort_by([engineer, cto], & &1.id)

      winner =
        last
        |> Ecto.Changeset.change(config: Map.put(last.config || %{}, "temporary", true))
        |> Repo.update!()
        |> resume_pause!(resume_reason(:provider), resume_minutes_ago(now, 5))

      # Only the temporary provider waits in this company; both clocks see empty history.
      wait = DateTime.add(now, 10 * 60, :second)
      assert Cympho.GoalRuns.next_resume_at(run, winner, now) == wait
      assert Cympho.GoalRuns.provider_wait_until(run, now) == wait
      assert Cympho.GoalRuns.next_resume_at(run, winner) == wait
      assert Cympho.GoalRuns.provider_wait_until(run) == wait

      # The lower-id provider paused first, but its one stamp puts its estimate at T+48m.
      resume_pause!(first, resume_reason(:provider), resume_minutes_ago(now, 12))
      stamp = now |> resume_minutes_ago(30) |> DateTime.to_iso8601()
      run = %{run | auto_resumes: %{first.id => %{"provider" => [stamp]}}}
      # A breaker pause is not a provider wait.
      resume_pause!(ceo, resume_reason(:no_progress), resume_minutes_ago(now, 14))

      ids = Enum.map(Cympho.Agents.list_paused_agents(company.id), & &1.id)
      assert ids == Enum.sort([first.id, winner.id, ceo.id])
      assert Cympho.GoalRuns.provider_wait_until(run, now) == wait
    end
  end

  describe "auto_resume/2" do
    setup %{agents: agents} do
      %{engineer: Enum.find(agents, &(&1.role == :engineer))}
    end

    test "lifts a no-progress pause after 15 minutes; keeps tasks and wakes and broadcasts after commit",
         %{company: company, goal: goal, engineer: engineer} do
      now = ~U[2026-11-13 12:00:00Z]

      task =
        Cympho.GoalRunsFixtures.goal_task!(company, goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      {:ok, wake} =
        Cympho.Wakes.do_wake_agent(engineer.id, task.id, "manual_dispatch", "system", nil, %{
          "source" => "test"
        })

      run = goal_run!(company, goal, %{started_at: resume_minutes_ago(now, 60)})
      reason = resume_reason(:no_progress)
      paused = resume_pause!(engineer, reason, resume_minutes_ago(now, 15))
      assert paused.governance_reasoning == reason
      :ok = Agents.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)
      :ok = Cympho.GoalRuns.subscribe(company.id)

      assert :ok = Cympho.GoalRuns.auto_resume(run, DateTime.add(now, -1, :second))
      assert Repo.get!(Agent, engineer.id).status == :paused
      assert Repo.get!(GoalRun, run.id).auto_resumes == %{}
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}

      # The caller's clock has microseconds; the stored stamp is to the second.
      clock = %{now | microsecond: {654_321, 6}}

      resume_with_effect_scope(fn ->
        assert {:ok, :ok} =
                 Repo.transaction(fn ->
                   assert :ok = Cympho.GoalRuns.auto_resume(run, clock)
                   refute_received {:agent_updated, _}
                   refute_received {:owner_attention_changed, _}
                   :ok
                 end)

        refute_received {:agent_updated, _}
        refute_received {:owner_attention_changed, _}
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
        HeartbeatEngine.flush_deferred_terminal_effects()
      end)

      assert %Agent{
               status: :idle,
               governance_status: "active",
               governance_reasoning: nil,
               paused_at: nil,
               pause_reason: nil,
               paused_by_user_id: nil
             } = Repo.get!(Agent, engineer.id)

      assert Issues.get_issue!(task.id).assignee_id == engineer.id
      assert Repo.get!(AgentWake, wake.id).status == "pending"

      assert Repo.get!(GoalRun, run.id).auto_resumes ==
               %{engineer.id => %{"breaker" => [DateTime.to_iso8601(now)]}}

      engineer_id = engineer.id
      company_id = company.id
      assert_receive {:agent_updated, %Agent{id: ^engineer_id, status: :idle}}
      assert_receive {:owner_attention_changed, ^company_id}
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}
    end

    test "trims resume times older than 24 hours when it records a new one",
         %{company: company, goal: goal, engineer: engineer, cto: cto, ceo: ceo} do
      now = ~U[2026-11-13 12:00:00Z]
      iso = fn seconds -> now |> DateTime.add(seconds, :second) |> DateTime.to_iso8601() end
      old = iso.(-86_401)
      cutoff = iso.(-86_400)
      inside = iso.(-86_399)
      recent = iso.(-3600)
      future = iso.(1)

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 26 * 60),
          auto_resumes: %{
            engineer.id => %{
              "breaker" => [old, cutoff, inside, recent, future],
              "provider" => [old, inside]
            },
            # An emptied kind and an agent whose stamps have all expired leave nothing behind.
            cto.id => %{"breaker" => [cutoff, recent], "provider" => [old]},
            ceo.id => %{"breaker" => [old, cutoff]}
          }
        })

      # Only two breaker stamps count at now. A later committed stamp still survives pruning.
      resume_pause!(engineer, resume_reason(:adapter), resume_minutes_ago(now, 16))
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(Agent, engineer.id).status == :idle

      assert Repo.get!(GoalRun, run.id).auto_resumes == %{
               engineer.id => %{
                 "breaker" => [inside, recent, future, DateTime.to_iso8601(now)],
                 "provider" => [inside]
               },
               cto.id => %{"breaker" => [recent]}
             }
    end

    test "the fourth breaker resume in 24 hours does not happen",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          auto_resumes: %{engineer.id => %{"breaker" => resume_stamps(now, 3)}}
        })

      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 60))
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)

      assert Repo.get!(Agent, engineer.id).status == :paused
      assert Repo.get!(GoalRun, run.id).status == :running
      assert Repo.get!(GoalRun, run.id).auto_resumes == run.auto_resumes
    end

    test "resumes a non-CEO agent whose breaker pause started before the run when within its bound",
         %{company: company, goal: goal, engineer: engineer, cto: cto} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 5)
        })

      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 20))
      resume_pause!(cto, resume_reason(:adapter), resume_minutes_ago(now, 18))
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)

      assert Repo.get!(Agent, engineer.id).status == :idle
      assert Repo.get!(Agent, cto.id).status == :idle
      current = Repo.get!(GoalRun, run.id)
      assert current.status == :running
      stamp = DateTime.to_iso8601(now)

      assert current.auto_resumes == %{
               engineer.id => %{"breaker" => [stamp]},
               cto.id => %{"breaker" => [stamp]}
             }
    end

    test "a provider pause is lifted after its wait however often it was lifted before",
         %{company: company, goal: goal, engineer: engineer} do
      now = ~U[2026-11-13 12:00:00Z]

      history =
        for minutes <- [1360, 1280, 1030, 780, 530, 280] do
          now |> resume_minutes_ago(minutes) |> DateTime.to_iso8601()
        end

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 23 * 60),
          auto_resumes: %{engineer.id => %{"provider" => history}}
        })

      worker =
        engineer
        |> Ecto.Changeset.change(config: Map.put(engineer.config || %{}, "temporary", true))
        |> Repo.update!()
        |> resume_pause!(resume_reason(:provider), resume_minutes_ago(now, 240))

      worker_id = worker.id
      company_id = company.id
      assert worker.config["temporary"] == true
      assert Cympho.GoalRuns.next_resume_at(run, worker, now) == now
      assert Cympho.GoalRuns.provider_wait_until(run, now) == now
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)

      assert %Agent{
               status: :idle,
               governance_status: "active",
               governance_reasoning: nil,
               paused_at: nil,
               pause_reason: nil,
               paused_by_user_id: nil
             } = Repo.get!(Agent, worker_id)

      current = Repo.get!(GoalRun, run.id)
      assert current.status == :running

      assert current.auto_resumes == %{
               worker_id => %{"provider" => history ++ [DateTime.to_iso8601(now)]}
             }

      assert_receive {:agent_updated, %Agent{id: ^worker_id, status: :idle}}
      assert_receive {:owner_attention_changed, ^company_id}
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}
    end

    test "a CEO inside its bound is resumed", %{company: company, goal: goal, ceo: ceo} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          auto_resumes: %{ceo.id => %{"breaker" => resume_stamps(now, 2)}}
        })

      resume_pause!(ceo, resume_reason(:adapter), resume_minutes_ago(now, 16))
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)

      assert Repo.get!(Agent, ceo.id).status == :idle
      assert Repo.get!(GoalRun, run.id).status == :running
    end

    test "a CEO with its 3 breaker resumes used ends the run as ceo_unrecoverable",
         %{company: company, goal: goal, ceo: ceo, engineer: engineer, cto: cto} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 25 * 60),
          auto_resumes: %{ceo.id => %{"breaker" => resume_stamps(now, 3)}}
        })

      resume_pause!(ceo, resume_reason(:adapter), now)
      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))
      resume_pause!(cto, resume_reason(:provider), resume_minutes_ago(now, 16))
      :ok = Agents.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)
      :ok = Cympho.GoalRuns.subscribe(company.id)
      company_id = company.id
      run_id = run.id

      resume_with_effect_scope(fn ->
        HeartbeatEngine.defer_post_commit(fn -> send(self(), :outer_finish_callback) end)

        assert {:ok, {:ended, :ceo_unrecoverable}} =
                 Repo.transaction(fn ->
                   result = Cympho.GoalRuns.auto_resume(run, now)
                   refute_received :outer_finish_callback
                   refute_received {:goal_run_changed, _}
                   refute_received {:owner_attention_changed, _}
                   result
                 end)

        refute_received :outer_finish_callback
        refute_received {:goal_run_changed, _}
        refute_received {:owner_attention_changed, _}
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
        HeartbeatEngine.flush_deferred_terminal_effects()
        assert_received :outer_finish_callback
        assert_receive {:goal_run_changed, ^run_id}
        assert_receive {:owner_attention_changed, ^company_id}
        refute_received {:goal_run_changed, _}
        refute_received {:owner_attention_changed, _}
      end)

      ended = Repo.get!(GoalRun, run.id)
      assert ended.status == :ended
      assert ended.stop_reason == :ceo_unrecoverable
      assert ended.auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, ceo.id).status == :paused
      assert Repo.get!(Agent, engineer.id).status == :paused
      assert Repo.get!(Agent, cto.id).status == :paused
      refute_received {:agent_updated, _}
    end

    test "an exhausted backup CEO does not end the selected CEO's run",
         %{company: company, goal: goal, ceo: ceo} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      ceo = Repo.update!(Ecto.Changeset.change(ceo, inserted_at: resume_minutes_ago(now, 100)))

      backup =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Backup CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "active",
          inserted_at: DateTime.add(ceo.inserted_at, 10, :second)
        })

      stamps = for m <- [75, 50, 25], do: now |> resume_minutes_ago(m) |> DateTime.to_iso8601()

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 90),
          auto_resumes: %{backup.id => %{"breaker" => stamps}}
        })

      paused = resume_pause!(backup, resume_reason(:adapter), now)
      selected_id = ceo.id
      backup_id = backup.id
      assert {:ok, %Agent{id: ^selected_id}} = Cympho.GoalRuns.ceo(company.id)
      :ok = Agents.subscribe(company.id)
      :ok = OwnerAttention.subscribe(company.id)
      :ok = Cympho.GoalRuns.subscribe(company.id)
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(GoalRun, run.id).status == :running
      assert Repo.get!(GoalRun, run.id).auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, backup_id).status == :paused
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}

      # Change only selection order: the same exhausted pause now belongs to the selected CEO.
      paused
      |> Ecto.Changeset.change(inserted_at: DateTime.add(ceo.inserted_at, -10, :second))
      |> Repo.update!()

      assert {:ok, %Agent{id: ^backup_id}} = Cympho.GoalRuns.ceo(company.id)
      assert {:ended, :ceo_unrecoverable} = Cympho.GoalRuns.auto_resume(run, now)
      ended = Repo.get!(GoalRun, run.id)
      assert {ended.status, ended.stop_reason} == {:ended, :ceo_unrecoverable}
      assert ended.auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, backup_id).status == :paused
      refute_received {:agent_updated, _}
    end

    test "a terminated or pending_approval CEO never triggers ceo_unrecoverable",
         %{company: company, goal: goal, ceo: ceo, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      stamps = for m <- [75, 50, 25], do: now |> resume_minutes_ago(m) |> DateTime.to_iso8601()
      spent = %{ceo.id => %{"breaker" => stamps}}

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 90),
          auto_resumes: spent
        })

      paused = resume_pause!(ceo, resume_reason(:adapter), resume_minutes_ago(now, 16))

      for history <- [spent, %{}] do
        Repo.get!(GoalRun, run.id)
        |> Ecto.Changeset.change(auto_resumes: history)
        |> Repo.update!()

        for {status, gov} <- [
              {:paused, "terminated"},
              {:paused, "pending_approval"},
              {:terminated, "paused"},
              {:pending_approval, "paused"}
            ] do
          Repo.get!(Agent, ceo.id)
          |> Ecto.Changeset.change(status: status, governance_status: gov)
          |> Repo.update!()

          assert :ok = Cympho.GoalRuns.auto_resume(run, now)
          current = Repo.get!(Agent, ceo.id)
          assert {current.status, current.governance_status} == {status, gov}

          assert {current.paused_at, current.pause_reason} ==
                   {paused.paused_at, paused.pause_reason}

          assert Repo.get!(GoalRun, run.id).status == :running
          assert Repo.get!(GoalRun, run.id).auto_resumes == history
        end
      end

      # No live CEO rules out only that stop reason; another due worker can still recover.
      assert {:error, :not_found} = Cympho.GoalRuns.ceo(company.id)
      resume_pause!(engineer, resume_reason(:adapter), resume_minutes_ago(now, 16))
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(Agent, engineer.id).status == :idle
      assert Repo.get!(Agent, ceo.id).status == :pending_approval

      assert Repo.get!(GoalRun, run.id).auto_resumes == %{
               engineer.id => %{"breaker" => [DateTime.to_iso8601(now)]}
             }

      # Restore the one runtime field that blocked the last unspent case.
      Repo.get!(Agent, ceo.id) |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(Agent, ceo.id).status == :idle

      assert Repo.get!(GoalRun, run.id).auto_resumes[ceo.id] == %{
               "breaker" => [DateTime.to_iso8601(now)]
             }
    end

    test "a provider pause with no goal work completed for 24 hours ends the run as provider_limit",
         %{company: company, goal: goal, engineer: engineer} do
      now = ~U[2026-11-13 12:00:00Z]
      run = goal_run!(company, goal, %{started_at: DateTime.add(now, -86_400, :second)})

      foreign = Cympho.GoalRunsFixtures.mission_company!()
      foreign_task = Cympho.GoalRunsFixtures.goal_task!(foreign.company, foreign.goal)

      # Reproduce a historical foreign issue linked to this goal without context validation.
      foreign_task = foreign_task |> Ecto.Changeset.change(goal_id: goal.id) |> Repo.update!()
      local = goal_task!(company, goal)
      outside = goal_task!(company, goal, %{goal_id: nil})
      assert is_nil(outside.goal_id)

      {:ok, other_goal} = Goals.create_goal(%{title: "Another goal", company_id: company.id})
      sibling = goal_task!(company, other_goal)

      recent = %{
        started_at: resume_minutes_ago(now, 121),
        completed_at: resume_minutes_ago(now, 120)
      }

      # Each recent completion misses just one predicate of the qualifying join.
      agent_run!(engineer, foreign_task, Map.put(recent, :company_id, company.id))
      agent_run!(engineer, local, Map.put(recent, :company_id, foreign.company.id))
      agent_run!(engineer, outside, recent)
      agent_run!(engineer, sibling, recent)
      agent_run!(engineer, local, Map.put(recent, :status, "failed"))

      # A completion from before the run started does not move the 24 hours back.
      agent_run!(engineer, local, %{
        started_at: DateTime.add(run.started_at, -120, :second),
        completed_at: DateTime.add(run.started_at, -1, :second)
      })

      # Age alone is not a stop reason.
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(GoalRun, run.id).status == :running

      provider = resume_pause!(engineer, resume_reason(:provider), resume_minutes_ago(now, 15))
      assert Cympho.GoalRuns.next_resume_at(run, provider, now) == now
      :ok = Agents.subscribe(company.id)
      assert :ok = Cympho.GoalRuns.auto_resume(run, DateTime.add(now, -1, :second))
      assert Repo.get!(GoalRun, run.id).status == :running
      assert Repo.get!(Agent, engineer.id).status == :paused

      assert {:ended, :provider_limit} = Cympho.GoalRuns.auto_resume(run, now)
      ended = Repo.get!(GoalRun, run.id)
      assert ended.status == :ended
      assert ended.stop_reason == :provider_limit
      assert ended.auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, engineer.id).status == :paused
      refute_received {:agent_updated, _}
    end

    test "goal work completed in the last 24 hours keeps a provider-paused run going",
         %{company: company, goal: goal, engineer: engineer} do
      now = ~U[2026-11-13 12:00:00Z]
      run = goal_run!(company, goal, %{started_at: resume_minutes_ago(now, 27 * 60)})
      task = goal_task!(company, goal)

      agent_run!(engineer, task, %{
        started_at: resume_minutes_ago(now, 26 * 60),
        completed_at: resume_minutes_ago(now, 25 * 60)
      })

      recent =
        agent_run!(engineer, task, %{
          started_at: resume_minutes_ago(now, 25 * 60),
          completed_at: resume_minutes_ago(now, 120)
        })

      resume_pause!(engineer, resume_reason(:provider), resume_minutes_ago(now, 1))

      # Only the recent row can prevent the stop; test each qualifying status on its own.
      for status <- ["completed", "succeeded"] do
        recent |> Ecto.Changeset.change(status: status) |> Repo.update!()
        assert :ok = Cympho.GoalRuns.auto_resume(run, now)
        assert Repo.get!(GoalRun, run.id).status == :running
        assert Repo.get!(Agent, engineer.id).status == :paused
      end

      # The same completion stops protecting the run once it is 24 hours old.
      starved_at = DateTime.add(recent.completed_at, 86_400, :second)
      assert {:ended, :provider_limit} = Cympho.GoalRuns.auto_resume(run, starved_at)
    end

    test "a person's pause and a budget pause are never lifted",
         %{company: company, goal: goal, engineer: engineer, cto: cto, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      day_ago = resume_minutes_ago(now, 24 * 60)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      resume_pause!(engineer, resume_reason(:no_progress), day_ago, paused_by_user_id: user.id)
      resume_pause!(cto, resume_reason(:budget), day_ago)

      assert :ok = Cympho.GoalRuns.auto_resume(run, now)

      assert Repo.get!(Agent, engineer.id).status == :paused
      assert Repo.get!(Agent, cto.id).status == :paused
      assert Repo.get!(GoalRun, run.id).auto_resumes == %{}
    end

    test "returns :skipped and lifts nothing when the run is paused, ended, or the company is paused",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      missing = %GoalRun{id: Ecto.UUID.generate(), company_id: company.id, status: :running}
      assert :skipped = Cympho.GoalRuns.auto_resume(missing, now)

      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))
      paused_run = goal_run!(company, goal, %{status: :paused, paused_at: now})
      assert :skipped = Cympho.GoalRuns.auto_resume(%{paused_run | status: :running}, now)
      assert Repo.get!(Agent, engineer.id).status == :paused

      paused_run
      |> Ecto.Changeset.change(status: :ended, stop_reason: :owner_stopped, ended_at: now)
      |> Repo.update!()

      ended_run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: resume_minutes_ago(now, 60),
          ended_at: resume_minutes_ago(now, 5)
        })

      assert :skipped = Cympho.GoalRuns.auto_resume(%{ended_run | status: :running}, now)
      assert Repo.get!(Agent, engineer.id).status == :paused

      running_run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 30)
        })

      foreign = Cympho.GoalRunsFixtures.mission_company!()

      assert :skipped =
               Cympho.GoalRuns.auto_resume(%{running_run | company_id: foreign.company.id}, now)

      assert Repo.get!(Agent, engineer.id).status == :paused
      assert Repo.get!(GoalRun, running_run.id).auto_resumes == %{}

      company
      |> Ecto.Changeset.change(status: "paused")
      |> Repo.update!()

      assert :skipped = Cympho.GoalRuns.auto_resume(running_run, now)
      assert Repo.get!(Agent, engineer.id).status == :paused
    end

    test "empty discovery rechecks the run and the company independently",
         %{company: company, goal: goal, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      other = mission_company!()

      for {guard, company, goal, owner} <- [
            {:run, company, goal, user},
            {:company, other.company, other.goal, other.user}
          ] do
        run = goal_run!(company, goal)
        run_id = run.id
        company_id = company.id
        assert [] = Agents.list_paused_agents(company_id)
        :ok = Agents.subscribe(company_id)
        :ok = OwnerAttention.subscribe(company_id)
        :ok = Cympho.GoalRuns.subscribe(company_id)
        assert :ok = Cympho.GoalRuns.auto_resume(run, now)
        refute_received {:goal_run_changed, ^run_id}
        refute_received {:owner_attention_changed, ^company_id}

        with_mock Agents, [:passthrough],
          list_paused_agents: fn
            ^company_id ->
              assert [] = :meck.passthrough([company_id])

              case guard do
                :run ->
                  assert {:ok, %GoalRun{status: :paused}} = Cympho.GoalRuns.pause(run, owner)

                :company ->
                  # Change only the company guard; there is no due agent or run transition.
                  company |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
              end

              send(self(), {:empty_discovery, company_id})
              []

            id ->
              :meck.passthrough([id])
          end do
          assert :skipped = Cympho.GoalRuns.auto_resume(run, now)
        end

        assert_received {:empty_discovery, ^company_id}
        current = Repo.get!(GoalRun, run_id)
        assert current.auto_resumes == run.auto_resumes

        if guard == :run do
          assert current.status == :paused
          assert Repo.get!(Cympho.Companies.Company, company_id).status == "active"
          assert_receive {:goal_run_changed, ^run_id}
        else
          assert current.status == :running
          assert Repo.get!(Cympho.Companies.Company, company_id).status == "paused"
        end

        refute_received {:goal_run_changed, ^run_id}
        refute_received {:owner_attention_changed, ^company_id}
        refute_received {:agent_updated, _}
        assert {[], 0} = AuditTrail.list_company_events(company_id, event_type: "goal_run_ended")
      end
    end

    test "skips an agent without broadcasting when a human pause lands between discovery and lock",
         %{company: company, goal: goal, engineer: engineer, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      paused = resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))

      company_id = company.id
      engineer_id = engineer.id
      assert [%Agent{id: ^engineer_id}] = observed = Agents.list_paused_agents(company_id)
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)

      # Sample first, let the real owner pause win, then replay that discovery result at the seam.
      owned =
        resume_pause!(paused, paused.pause_reason, paused.paused_at, paused_by_user_id: user.id)

      assert {owned.paused_at, owned.pause_reason} == {paused.paused_at, paused.pause_reason}
      assert is_nil(paused.paused_by_user_id)

      assert_receive {:agent_paused, %Agent{id: ^engineer_id, paused_by_user_id: owner_id}}
      assert owner_id == user.id
      assert_receive {:owner_attention_changed, ^company_id}

      with_mock Agents, [:passthrough],
        list_paused_agents: fn
          ^company_id -> observed
          id -> :meck.passthrough([id])
        end do
        assert :ok = Cympho.GoalRuns.auto_resume(run, now)
        assert_called(Agents.list_paused_agents(company_id))
      end

      reloaded = Repo.get!(Agent, engineer.id)
      assert reloaded.status == :paused
      assert reloaded.paused_by_user_id == user.id

      assert {reloaded.paused_at, reloaded.pause_reason} ==
               {paused.paused_at, paused.pause_reason}

      assert Repo.get!(GoalRun, run.id).auto_resumes == %{}
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
    end

    test "the locked allowance can become spent without a change to the agent's pause",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      history = for m <- [90, 60], do: now |> resume_minutes_ago(m) |> DateTime.to_iso8601()

      spent = %{
        engineer.id => %{
          "breaker" => history ++ [DateTime.to_iso8601(resume_minutes_ago(now, 30))]
        }
      }

      run =
        goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 120),
          auto_resumes: %{engineer.id => %{"breaker" => history}}
        })

      paused = resume_pause!(engineer, resume_reason(:adapter), resume_minutes_ago(now, 16))
      assert Cympho.GoalRuns.next_resume_at(run, paused, now) == resume_minutes_ago(now, 1)
      company_id = company.id
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)

      with_mock Agents, [:passthrough],
        list_paused_agents: fn
          ^company_id ->
            agents = :meck.passthrough([company_id])
            run |> Ecto.Changeset.change(auto_resumes: spent) |> Repo.update!()
            agents

          id ->
            :meck.passthrough([id])
        end do
        assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      end

      current = Repo.get!(Agent, engineer.id)
      assert current.status == :paused
      assert {current.paused_at, current.pause_reason} == {paused.paused_at, paused.pause_reason}
      assert Repo.get!(GoalRun, run.id).auto_resumes == spent
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}
    end

    test "stale discovery after another recovery keeps one stamp and one broadcast",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)
      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))
      [observed] = Agents.list_paused_agents(company.id)
      assert observed.id == engineer.id
      assert observed.status == :paused
      later = goal_task!(company, goal, %{goal_id: nil})
      company_id = company.id
      engineer_id = engineer.id
      expected = %{engineer_id => %{"breaker" => [DateTime.to_iso8601(now)]}}
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)

      # The real winner commits before we install the mock. Replay its original due snapshot.
      assert :ok = Cympho.GoalRuns.auto_resume(run, now)
      assert Repo.get!(Agent, engineer_id).status == :idle
      assert Repo.get!(GoalRun, run.id).auto_resumes == expected

      resume_with_effect_scope(fn ->
        with_mock Agents, [:passthrough],
          list_paused_agents: fn
            ^company_id ->
              send(self(), :observed_already_lifted_agent)
              [observed]

            id ->
              :meck.passthrough([id])
          end do
          assert {:ok, :still_usable} =
                   Repo.transaction(fn ->
                     assert :ok = Cympho.GoalRuns.auto_resume(run, now)

                     later
                     |> Ecto.Changeset.change(title: "After stale discovery")
                     |> Repo.update!()

                     :still_usable
                   end)
        end

        Process.delete(:cympho_agent_actions_defer_terminal_effects)
        HeartbeatEngine.flush_deferred_terminal_effects()
      end)

      assert_received :observed_already_lifted_agent
      assert Repo.get!(Issue, later.id).title == "After stale discovery"
      assert Repo.get!(GoalRun, run.id).auto_resumes == expected
      assert_receive {:agent_updated, %Agent{id: ^engineer_id, status: :idle}}
      assert_receive {:owner_attention_changed, ^company_id}
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}
    end

    test "a lost run guard before a due lift leaves the caller's transaction usable",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      run = goal_run!(company, goal)
      later = goal_task!(company, goal, %{goal_id: nil})
      paused = resume_pause!(engineer, resume_reason(:adapter), resume_minutes_ago(now, 16))
      assert Cympho.GoalRuns.next_resume_at(run, paused, now) == resume_minutes_ago(now, 1)
      company_id = company.id
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)

      resume_with_effect_scope(fn ->
        with_mock Agents, [:passthrough],
          list_paused_agents: fn
            ^company_id ->
              agents = :meck.passthrough([company_id])
              company |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
              agents

            id ->
              :meck.passthrough([id])
          end do
          assert {:ok, :still_usable} =
                   Repo.transaction(fn ->
                     assert :skipped = Cympho.GoalRuns.auto_resume(run, now)

                     later
                     |> Ecto.Changeset.change(title: "After lost run guard")
                     |> Repo.update!()

                     :still_usable
                   end)
        end

        Process.delete(:cympho_agent_actions_defer_terminal_effects)
        HeartbeatEngine.flush_deferred_terminal_effects()
      end)

      assert Repo.get!(Issue, later.id).title == "After lost run guard"
      assert Repo.get!(Cympho.Companies.Company, company_id).status == "paused"
      assert Repo.get!(GoalRun, run.id).status == :running
      assert Repo.get!(GoalRun, run.id).auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, engineer.id).status == :paused
      refute_received {:agent_updated, _}
      refute_received {:owner_attention_changed, _}
      refute_received {:goal_run_changed, _}
    end

    test "a real Pause after the first committed resume keeps its stamp and skips remaining agents",
         %{company: company, goal: goal, engineer: engineer, cto: cto, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      run = Cympho.GoalRunsFixtures.goal_run!(company, goal)

      resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))
      resume_pause!(cto, resume_reason(:no_progress), resume_minutes_ago(now, 16))
      company_id = company.id

      # Pause through the owner sender, which GoalRuns.pause/2 does not call. The agent
      # broadcast has already returned; the real Pause may freely broadcast its run event.
      with_mock OwnerAttention, [:passthrough],
        notify_changed: fn
          ^company_id ->
            result = :meck.passthrough([company_id])
            refute Repo.in_transaction?()
            current = Repo.get!(GoalRun, run.id)
            [id] = Map.keys(current.auto_resumes)
            assert current.auto_resumes[id]["breaker"] == [DateTime.to_iso8601(now)]
            assert Repo.get!(Agent, id).status == :idle
            assert {:ok, %GoalRun{status: :paused}} = Cympho.GoalRuns.pause(run, user)
            send(self(), {:paused_after_resume, id})
            result

          id ->
            :meck.passthrough([id])
        end do
        assert :skipped = Cympho.GoalRuns.auto_resume(run, now)
      end

      assert_received {:paused_after_resume, first_id}
      assert first_id in [engineer.id, cto.id]
      other_id = Enum.find([engineer.id, cto.id], &(&1 != first_id))
      assert Repo.get!(Agent, first_id).status == :idle
      assert Repo.get!(Agent, other_id).status == :paused
      current = Repo.get!(GoalRun, run.id)
      assert current.status == :paused
      assert current.auto_resumes == %{first_id => %{"breaker" => [DateTime.to_iso8601(now)]}}
    end

    test "a real Pause between recovery discovery and finish leaves the run paused",
         %{company: company, goal: goal, ceo: ceo, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: resume_minutes_ago(now, 5),
          auto_resumes: %{ceo.id => %{"breaker" => resume_stamps(now, 3)}}
        })

      resume_pause!(ceo, resume_reason(:adapter), resume_minutes_ago(now, 1))
      :ok = Cympho.GoalRuns.subscribe(company.id)
      Process.put(:list_calls, 0)

      with_mock Agents, [:passthrough],
        list_paused_agents: fn c_id ->
          call = Process.get(:list_calls, 0) + 1
          Process.put(:list_calls, call)
          agents = :meck.passthrough([c_id])

          if c_id == company.id and call == 1 do
            refute Repo.in_transaction?()
            assert {:ok, %GoalRun{status: :paused}} = Cympho.GoalRuns.pause(run, user)
          end

          agents
        end do
        assert :skipped = Cympho.GoalRuns.auto_resume(run, now)
      end

      current = Repo.get!(GoalRun, run.id)
      assert current.status == :paused
      assert current.stop_reason == nil
      assert current.ended_at == nil
      assert current.auto_resumes == run.auto_resumes
      run_id = run.id
      assert_receive {:goal_run_changed, ^run_id}
      refute_receive {:goal_run_changed, _}
    end

    test "the locked finish recheck selects the current reason in CEO-first order",
         %{company: company, goal: goal, ceo: ceo, engineer: engineer, user: user} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      resume_pause!(engineer, resume_reason(:provider), resume_minutes_ago(now, 16))
      resume_pause!(ceo, resume_reason(:adapter), now)
      company_id = company.id
      :ok = Agents.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)

      # Provider starvation is constant. Change only the selected CEO's eligibility between
      # discovery and the locked list read. A direct marker edit has no fixture broadcasts.
      for {first_owner, locked_owner, reason} <- [
            {user.id, nil, :ceo_unrecoverable},
            {nil, user.id, :provider_limit}
          ] do
        run =
          goal_run!(company, goal, %{
            started_at: resume_minutes_ago(now, 25 * 60),
            auto_resumes: %{ceo.id => %{"breaker" => resume_stamps(now, 3)}}
          })

        Repo.get!(Agent, ceo.id)
        |> Ecto.Changeset.change(paused_by_user_id: first_owner)
        |> Repo.update!()

        reads = make_ref()

        with_mock Agents, [:passthrough],
          list_paused_agents: fn
            ^company_id ->
              count = Process.get(reads, 0) + 1
              Process.put(reads, count)

              if count == 2 do
                assert Repo.in_transaction?()

                Repo.get!(Agent, ceo.id)
                |> Ecto.Changeset.change(paused_by_user_id: locked_owner)
                |> Repo.update!()
              end

              :meck.passthrough([company_id])

            id ->
              :meck.passthrough([id])
          end do
          assert {:ended, ^reason} = Cympho.GoalRuns.auto_resume(run, now)
        end

        assert Process.delete(reads) == 2
        ended = Repo.get!(GoalRun, run.id)
        assert {ended.status, ended.stop_reason} == {:ended, reason}
        assert ended.auto_resumes == run.auto_resumes
        assert Repo.get!(Agent, ceo.id).status == :paused
        assert Repo.get!(Agent, engineer.id).status == :paused
        run_id = run.id
        assert_receive {:goal_run_changed, ^run_id}
        assert_receive {:owner_attention_changed, ^company_id}
        refute_received {:goal_run_changed, _}
        refute_received {:owner_attention_changed, _}
        refute_received {:agent_updated, _}
      end
    end

    test "a lost finish claim returns skipped without end effects",
         %{company: company, goal: goal, engineer: engineer} do
      now = ~U[2026-11-13 12:00:00Z]
      run = goal_run!(company, goal, %{started_at: resume_minutes_ago(now, 25 * 60)})
      task = goal_task!(company, goal)
      paused = resume_pause!(engineer, resume_reason(:provider), resume_minutes_ago(now, 16))
      assert Cympho.GoalRuns.next_resume_at(run, paused, now) == resume_minutes_ago(now, 1)
      company_id = company.id
      :ok = Agents.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      reads = make_ref()

      resume_with_effect_scope(fn ->
        HeartbeatEngine.defer_post_commit(fn -> send(self(), :outer_resume_callback) end)
        assert {:ok, _} = Issues.update_issue(task, %{title: "Pending at lost finish"})
        outer = HeartbeatEngine.deferred_terminal_effects_snapshot()
        assert [_queued_update] = outer.issue_updates
        assert [_sentinel] = outer.callbacks

        with_mock Agents, [:passthrough],
          list_paused_agents: fn
            ^company_id ->
              count = Process.get(reads, 0) + 1
              Process.put(reads, count)

              if count == 2 do
                assert Repo.in_transaction?()

                agent_run!(engineer, task, %{
                  started_at: resume_minutes_ago(now, 121),
                  completed_at: resume_minutes_ago(now, 120)
                })
              end

              :meck.passthrough([company_id])

            id ->
              :meck.passthrough([id])
          end do
          assert :skipped = Cympho.GoalRuns.auto_resume(run, now)
        end

        assert Process.get(:cympho_agent_actions_defer_terminal_effects) == true
        assert HeartbeatEngine.deferred_terminal_effects_snapshot() == outer
        refute_received :outer_resume_callback
        Process.delete(:cympho_agent_actions_defer_terminal_effects)
        HeartbeatEngine.flush_deferred_terminal_effects()
        assert_received :outer_resume_callback
      end)

      assert Process.delete(reads) == 2

      assert Repo.get_by!(Run, issue_id: task.id, agent_id: engineer.id).completed_at ==
               resume_minutes_ago(now, 120)

      current = Repo.get!(GoalRun, run.id)
      assert current.status == :running
      assert is_nil(current.stop_reason)
      assert is_nil(current.ended_at)
      assert current.auto_resumes == run.auto_resumes
      assert Repo.get!(Agent, engineer.id).status == :paused
      assert {[], 0} = AuditTrail.list_company_events(company_id, event_type: "goal_run_ended")
      refute_received {:agent_updated, _}
      refute_received {:goal_run_changed, _}
      refute_received {:owner_attention_changed, _}
    end

    test "a rolled-back recovery finish discards its callback and restores the outer effect scope",
         %{company: company, goal: goal, engineer: engineer, cto: cto} do
      now = ~U[2026-11-13 12:00:00Z]
      before_cutoff = DateTime.add(now, -1, :second)
      run = goal_run!(company, goal, %{started_at: DateTime.add(now, -86_400, :second)})
      outer_task = goal_task!(company, goal, %{goal_id: nil})
      task_id = outer_task.id
      paused = resume_pause!(engineer, resume_reason(:adapter), resume_minutes_ago(now, 16))
      resume_pause!(cto, resume_reason(:provider), resume_minutes_ago(now, 1))
      company_id = company.id
      :ok = Agents.subscribe(company_id)
      :ok = Cympho.GoalRuns.subscribe(company_id)
      :ok = OwnerAttention.subscribe(company_id)
      :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:issues")

      # Test config normally suppresses info; make a premature success log observable.
      previous_level = Logger.get_module_level(Cympho.GoalRuns)

      on_exit(fn ->
        case previous_level do
          [] -> Logger.delete_module_level(Cympho.GoalRuns)
          [{module, level}] -> Logger.put_module_level(module, level)
        end
      end)

      :ok = Logger.put_module_level(Cympho.GoalRuns, :info)
      log_opts = [format: "$metadata$message\n", metadata: [:goal_run_id]]

      log =
        capture_log(log_opts, fn ->
          resume_with_effect_scope(fn ->
            HeartbeatEngine.defer_post_commit(fn -> send(self(), :outer_resume_callback) end)
            assert {:ok, _} = Issues.update_issue(outer_task, %{title: "Queued outer update"})
            outer = HeartbeatEngine.deferred_terminal_effects_snapshot()
            assert [sentinel] = outer.callbacks

            assert [{old_issue, updated, _}] = outer.issue_updates
            assert old_issue.id == task_id
            assert {updated.id, updated.title} == {task_id, "Queued outer update"}

            assert {:error, :discard_recovery} =
                     Repo.transaction(fn ->
                       # Before the provider cutoff only the engineer is due; one second later
                       # the same run is eligible to finish. Roll both operations back together.
                       assert :ok = Cympho.GoalRuns.auto_resume(run, before_cutoff)
                       assert Repo.get!(Agent, engineer.id).status == :idle

                       stamps = %{
                         engineer.id => %{"breaker" => [DateTime.to_iso8601(before_cutoff)]}
                       }

                       assert Repo.get!(GoalRun, run.id).auto_resumes == stamps

                       assert [lift, ^sentinel] =
                                HeartbeatEngine.deferred_terminal_effects_snapshot().callbacks

                       refute_received {:agent_updated, _}
                       refute_received {:owner_attention_changed, _}

                       reads = make_ref()

                       with_mock Agents, [:passthrough],
                         list_paused_agents: fn
                           ^company_id ->
                             count = Process.get(reads, 0) + 1
                             Process.put(reads, count)

                             if count == 2 do
                               inside = HeartbeatEngine.deferred_terminal_effects_snapshot()
                               assert inside.issue_updates == []
                               assert inside.callbacks == []
                             end

                             :meck.passthrough([company_id])

                           id ->
                             :meck.passthrough([id])
                         end do
                         assert {:ended, :provider_limit} = Cympho.GoalRuns.auto_resume(run, now)
                       end

                       assert Process.delete(reads) == 2
                       merged = HeartbeatEngine.deferred_terminal_effects_snapshot()
                       assert [finish, ^lift, ^sentinel] = merged.callbacks
                       assert is_function(finish, 0)
                       assert %{merged | callbacks: outer.callbacks} == outer
                       assert Process.get(:cympho_agent_actions_defer_terminal_effects) == true
                       refute_received {:goal_run_changed, _}
                       refute_received {:owner_attention_changed, _}
                       refute_received {:agent_updated, _}
                       Repo.rollback(:discard_recovery)
                     end)

            # As in AgentActions, the owner of the aborted transaction discards its callbacks;
            # a bare Repo.rollback/1 does not roll back process dictionary entries.
            HeartbeatEngine.restore_deferred_terminal_effects(outer)
            current = Repo.get!(Agent, engineer.id)
            assert {current.status, current.governance_status} == {:paused, "paused"}

            assert {current.paused_at, current.pause_reason} ==
                     {paused.paused_at, paused.pause_reason}

            assert Repo.get!(GoalRun, run.id).status == :running
            assert Repo.get!(GoalRun, run.id).auto_resumes == run.auto_resumes

            assert {[], 0} =
                     AuditTrail.list_company_events(company_id, event_type: "goal_run_ended")

            refute_received {:issue_updated, %{id: ^task_id}}
            refute_received :outer_resume_callback
            Process.delete(:cympho_agent_actions_defer_terminal_effects)
            HeartbeatEngine.flush_deferred_terminal_effects()
            assert_received :outer_resume_callback
            assert_receive {:issue_updated, %{id: ^task_id, title: "Queued outer update"}}
            refute_received {:goal_run_changed, _}
            refute_received {:owner_attention_changed, _}
            refute_received {:agent_updated, _}
          end)
        end)

      refute log =~ "goal run lifted a breaker pause"

      # Positive log control on the restored, still-due row, this time committing the lift.
      committed =
        capture_log(log_opts, fn ->
          assert :ok = Cympho.GoalRuns.auto_resume(run, before_cutoff)
        end)

      assert committed =~ "goal_run_id=#{run.id} goal run lifted a breaker pause"
    end

    test "isolates post-commit broadcast failures so the resumed agent and stamp commit",
         %{company: company, goal: goal, engineer: engineer} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      other = mission_company!()
      other_engineer = Enum.find(other.agents, &(&1.role == :engineer))

      for {failed, company, goal, engineer} <- [
            {:owner, company, goal, engineer},
            {:agent, other.company, other.goal, other_engineer}
          ] do
        run = goal_run!(company, goal)
        resume_pause!(engineer, resume_reason(:no_progress), resume_minutes_ago(now, 16))
        company_id = company.id
        id = engineer.id
        :ok = Agents.subscribe(company_id)
        :ok = OwnerAttention.subscribe(company_id)
        :ok = Cympho.GoalRuns.subscribe(company_id)

        mocks =
          case failed do
            :owner ->
              [
                {OwnerAttention, [:passthrough],
                 notify_changed: fn
                   ^company_id -> raise "owner notification unavailable"
                   other_id -> :meck.passthrough([other_id])
                 end}
              ]

            :agent ->
              [
                {Cympho.PubSubGuard, [:passthrough],
                 company_broadcast: fn
                   ^company_id, "agents", {:agent_updated, %Agent{id: ^id}} ->
                     exit(:agent_broadcast_unavailable)

                   c_id, suffix, message ->
                     :meck.passthrough([c_id, suffix, message])
                 end}
              ]
          end

        log =
          capture_log([format: "$metadata$message\n", metadata: [:goal_run_id]], fn ->
            with_mocks mocks do
              assert :ok = Cympho.GoalRuns.auto_resume(run, now)
            end
          end)

        assert log =~ "goal_run_id=#{run.id} goal run auto_resume broadcast failed"
        assert Repo.get!(Agent, id).status == :idle

        assert Repo.get!(GoalRun, run.id).auto_resumes == %{
                 id => %{"breaker" => [DateTime.to_iso8601(now)]}
               }

        case failed do
          :owner -> assert_receive {:agent_updated, %Agent{id: ^id, status: :idle}}
          :agent -> assert_receive {:owner_attention_changed, ^company_id}
        end

        refute_received {:agent_updated, %Agent{id: ^id}}
        refute_received {:owner_attention_changed, ^company_id}
        refute_received {:goal_run_changed, _}
      end
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp company_run_count(company_id) do
    Repo.aggregate(from(r in GoalRun, where: r.company_id == ^company_id), :count)
  end

  defp with_recheck_clock(early, locked, fun) do
    Process.put(:start_clock, early)

    # The locked service check follows the no-open-run query. A sample just after
    # taking the lock is still too early, even though it is inside the transaction.
    with_mocks [
      {DateTime, [:passthrough], [utc_now: fn -> Process.get(:start_clock, early) end]},
      {Cympho.Orchestrator.Dispatcher, [:passthrough],
       [
         enabled?: fn ->
           if Repo.in_transaction?(), do: Process.put(:start_clock, locked)
           :meck.passthrough([])
         end
       ]}
    ] do
      fun.()
    end
  after
    Process.delete(:start_clock)
  end

  defp backdate!(%Issue{id: id} = issue, seconds) do
    at = DateTime.add(now(), -seconds, :second)
    {1, _} = Repo.update_all(from(i in Issue, where: i.id == ^id), set: [inserted_at: at])
    %{issue | inserted_at: at}
  end

  defp comment!(issue, agent, body, at) do
    Repo.insert!(%Comment{
      issue_id: issue.id,
      author_type: "agent",
      author_id: agent.id,
      body: body,
      inserted_at: at,
      updated_at: at
    })
  end

  defp member!(company, attrs \\ %{}) do
    {:ok, user} =
      Users.create_user(%{
        email: "member-#{System.unique_integer([:positive])}@example.com",
        name: "Member"
      })

    {:ok, _membership} =
      Companies.create_membership(
        Map.merge(
          %{user_id: user.id, company_id: company.id, role: "member", is_board_member: false},
          attrs
        )
      )

    user
  end

  defp valid_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        "max_agents" => "6",
        "spend_limit_usd" => "50",
        "stop_on" => DateTime.add(now(), 14 * 86_400, :second),
        "max_runs" => "100"
      },
      overrides
    )
  end

  defp pause!(agent, reason, user_id \\ nil) do
    agent
    |> Ecto.Changeset.change(
      status: :paused,
      governance_status: "paused",
      pause_reason: reason,
      paused_at: now(),
      paused_by_user_id: user_id
    )
    |> Repo.update!()
  end

  defp capture_repo_queries(fun, record \\ &Function.identity/1) do
    parent = self()
    ref = make_ref()
    handler_id = "goal-delete-queries-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:cympho, :repo, :query],
        fn _event, _measurements, %{query: query}, {target, msg_ref} ->
          if self() == target, do: send(target, {:repo_query, msg_ref, record.(query)})
        end,
        {parent, ref}
      )

    try do
      fun.()
      drain_repo_queries(ref, [])
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_repo_queries(ref, acc) do
    receive do
      {:repo_query, ^ref, query} -> drain_repo_queries(ref, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp resume_with_effect_scope(fun) do
    marker = Process.get(:cympho_agent_actions_defer_terminal_effects, :absent)
    effects = HeartbeatEngine.deferred_terminal_effects_snapshot()
    HeartbeatEngine.clear_deferred_terminal_effects()
    Process.put(:cympho_agent_actions_defer_terminal_effects, true)

    try do
      fun.()
    after
      HeartbeatEngine.restore_deferred_terminal_effects(effects)

      case marker do
        :absent -> Process.delete(:cympho_agent_actions_defer_terminal_effects)
        value -> Process.put(:cympho_agent_actions_defer_terminal_effects, value)
      end
    end
  end

  defp resume_reason(:provider),
    do:
      "Provider circuit breaker paused this agent after provider rate limiting. " <>
        "The hands-off run resumes this agent automatically; check credentials, quota or " <>
        "fallback profiles if it keeps happening."

  defp resume_reason(:no_progress),
    do:
      "No-progress circuit breaker paused this agent after 3 consecutive no-progress turns. " <>
        "Fix its instructions, runtime profile, or model choice, then resume the agent."

  defp resume_reason(:adapter),
    do:
      "Adapter circuit breaker paused this agent after 3 consecutive adapter resolution failures. Fix the runtime/provider configuration, then resume the agent."

  defp resume_reason(:budget),
    do:
      "Budget hard stop 00000000-0000-0000-0000-000000000001: company spend 101.00 USD reached 100.00 USD. Raise or resolve the budget before resuming."

  # Pauses `agent` with `reason`, keeping its queue, then moves `paused_at` back.
  defp resume_pause!(agent, reason, paused_at, opts \\ []) do
    {:ok, paused} = Cympho.Agents.pause_agent(agent, reason, Keyword.put(opts, :rehome?, false))

    paused
    |> Ecto.Changeset.change(paused_at: paused_at)
    |> Repo.update!()
  end

  # `count` ISO 8601 stamps, one minute apart, all inside the last 24 hours.
  defp resume_stamps(now, count) do
    for i <- 1..count//1, do: now |> DateTime.add(-i * 60, :second) |> DateTime.to_iso8601()
  end

  defp resume_minutes_ago(now, minutes), do: DateTime.add(now, -minutes * 60, :second)

  describe "tick/2" do
    import Cympho.GoalRunsFixtures
    import Mock

    alias Cympho.{Goals, GoalRuns}
    alias Cympho.GoalRuns.GoalRun

    test "writes last_ticked_at and keeps the stall clock between close ticks", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: DateTime.add(now, -600, :second),
          idle_since: tick_ago(now, 30)
        })

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.last_ticked_at == now
      assert ticked.idle_since == tick_ago(now, 30)
    end

    test "a gap of more than 10 minutes since the last tick restarts the stall clock", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: DateTime.add(now, -601, :second),
          idle_since: tick_ago(now, 30)
        })

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.last_ticked_at == now
      assert ticked.idle_since == now
    end

    test "a first tick measures the gap from started_at, and its stale snapshot is skipped",
         ctx do
      now = tick_now()
      idle = tick_ago(now, 5)

      for {fixture, age, expected_idle} <- [{ctx, 600, idle}, {mission_company!(), 601, now}] do
        run =
          goal_run!(fixture.company, fixture.goal, %{
            started_at: DateTime.add(now, -age, :second),
            last_ticked_at: nil,
            idle_since: idle
          })

        assert :ok = GoalRuns.tick(run, now)

        assert %GoalRun{last_ticked_at: ^now, idle_since: ^expected_idle} =
                 Repo.get!(GoalRun, run.id)

        assert :ok = GoalRuns.tick(run, DateTime.add(now, 60, :second))
        assert Repo.get!(GoalRun, run.id).last_ticked_at == now
      end
    end

    test "a run past its stop date ends as :deadline", ctx do
      task = goal_task!(ctx.company, ctx.goal)
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: tick_ago(now, 5),
          stop_on: now,
          spend_limit_usd: Decimal.new("10"),
          max_runs: 1
        })

      spend!(task, ctx.ceo, "10")
      agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :deadline, last_ticked_at: ^now} =
               Repo.get!(GoalRun, run.id)
    end

    test "a tick that loses its ending to another finisher returns :ok and keeps that ending",
         ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{started_at: tick_ago(now, 90), stop_on: now})

      with_mock Companies, [:passthrough],
        get_company!: fn id ->
          _ = GoalRuns.finish(run.id, :owner_stopped)
          Repo.get!(Cympho.Companies.Company, id)
        end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert %GoalRun{status: :ended, stop_reason: :owner_stopped} = Repo.get!(GoalRun, run.id)
    end

    test "goal spend at the limit ends as :spend_limit", ctx do
      task = goal_task!(ctx.company, ctx.goal)
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          spend_limit_usd: Decimal.new("10"),
          max_runs: 1
        })

      spend!(task, ctx.ceo, "10")
      agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})
      {:ok, paused} = GoalRuns.pause(run, ctx.user)

      assert :ok = GoalRuns.tick(paused, tick_now())

      assert %GoalRun{status: :ended, stop_reason: :spend_limit} = Repo.get!(GoalRun, run.id)
    end

    test "agent runs on goal tasks at the limit end as :run_limit", ctx do
      task = goal_task!(ctx.company, ctx.goal)
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{max_runs: 2, started_at: tick_ago(now, 60)})
      agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})
      agent_run!(ctx.ceo, task, %{started_at: now, completed_at: now})
      {:ok, paused} = GoalRuns.pause(run, ctx.user)

      assert :ok = GoalRuns.tick(paused, tick_now())

      assert %GoalRun{status: :ended, stop_reason: :run_limit} = Repo.get!(GoalRun, run.id)
    end

    test "a running run stays open below the caps and stops at or above either cap", ctx do
      for {fixture, spent, started, expected} <- [
            {ctx, "9.99", 1, {:running, nil}},
            {mission_company!(), "10", 1, {:ended, :spend_limit}},
            {mission_company!(), "10.01", 1, {:ended, :spend_limit}},
            {mission_company!(), "9.99", 2, {:ended, :run_limit}},
            {mission_company!(), "9.99", 3, {:ended, :run_limit}}
          ] do
        task = goal_task!(fixture.company, fixture.goal)
        now = tick_now()

        run =
          goal_run!(fixture.company, fixture.goal, %{
            started_at: tick_ago(now, 60),
            spend_limit_usd: Decimal.new("10"),
            max_runs: 2
          })

        spend!(task, fixture.ceo, spent)

        for _ <- 1..started do
          agent_run!(fixture.ceo, task, %{started_at: now, completed_at: now})
        end

        assert :ok = GoalRuns.tick(run, tick_now())
        ticked = Repo.get!(GoalRun, run.id)
        assert {ticked.status, ticked.stop_reason} == expected
      end
    end

    test "a goal completed or cancelled by hand ends as :owner_stopped", ctx do
      for {fixture, status} <- [{ctx, "completed"}, {mission_company!(), "cancelled"}] do
        run = goal_run!(fixture.company, fixture.goal)
        {:ok, _goal} = Goals.update_goal(fixture.goal, %{status: status})

        if status == "cancelled" do
          fixture.ceo
          |> Ecto.Changeset.change(governance_status: "terminated")
          |> Repo.update!()

          assert {:error, :not_found} = GoalRuns.ceo(fixture.company.id)
        end

        assert :ok = GoalRuns.tick(run, tick_now())

        assert %GoalRun{status: :ended, stop_reason: :owner_stopped} =
                 Repo.get!(GoalRun, run.id)
      end
    end

    test "a company with no CEO ends as :ceo_unrecoverable", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal)
      refute ctx.ceo.status == :terminated

      ctx.ceo
      |> Ecto.Changeset.change(governance_status: "terminated")
      |> Repo.update!()

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :ceo_unrecoverable} =
               Repo.get!(GoalRun, run.id)
    end

    test "a CEO terminated by status alone ends the run as :ceo_unrecoverable", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal)

      ctx.ceo
      |> Ecto.Changeset.change(status: :terminated, governance_status: "active")
      |> Repo.update!()

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :ceo_unrecoverable} =
               Repo.get!(GoalRun, run.id)
    end

    test "a company stopped by its own spending limit ends the run as :company_spend_limit",
         ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          stop_on: tick_ago(now, 1)
        })

      assert {:error, :budget_blocked} =
               Cympho.Finances.record_token_usage(%{
                 company_id: ctx.company.id,
                 provider: "test",
                 model: "test",
                 cost_usd: Decimal.new("100")
               })

      assert Cympho.Companies.get_company!(ctx.company.id).status == "paused"
      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :company_spend_limit} =
               Repo.get!(GoalRun, run.id)
    end

    test "a not-active company ends the run only with no CEO or a reason that starts with the budget stop",
         ctx do
      budget =
        "Budget hard stop p1: company spend 100 USD reached 100 USD. Raise or resolve the budget before resuming."

      for {fixture, status, reason, ceo?, expected} <- [
            {ctx, "paused", budget, true, {:ended, :company_spend_limit}},
            {mission_company!(), "paused", "Paused from dashboard", false,
             {:ended, :ceo_unrecoverable}},
            {mission_company!(), "archived", nil, true, {:running, nil}},
            {mission_company!(), "paused", "Owner note after a Budget hard stop", true,
             {:running, nil}}
          ] do
        run = goal_run!(fixture.company, fixture.goal)
        now = tick_now()

        unless ceo? do
          fixture.ceo |> Ecto.Changeset.change(governance_status: "terminated") |> Repo.update!()
        end

        fixture.company
        |> Ecto.Changeset.change(status: status, paused_at: reason && now, paused_reason: reason)
        |> Repo.update!()

        assert :ok = GoalRuns.tick(run, now)
        ticked = Repo.get!(GoalRun, run.id)
        assert {ticked.status, ticked.stop_reason} == expected
      end
    end

    test "a paused company with work waiting for 181 minutes is not ended", ctx do
      waiting = goal_task!(ctx.company, ctx.goal)
      assert waiting.status == :todo
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181),
          last_ticked_at: tick_ago(now, 5),
          stop_on: DateTime.add(now, 1, :second),
          spend_limit_usd: Decimal.new("10"),
          max_runs: 1
        })

      spend!(waiting, ctx.ceo, "10")
      agent_run!(ctx.ceo, waiting, %{status: "failed", started_at: now, completed_at: now})

      ctx.company
      |> Ecto.Changeset.change(
        status: "paused",
        paused_at: now,
        paused_reason: "Paused from dashboard"
      )
      |> Repo.update!()

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.stop_reason == nil
      assert ticked.last_ticked_at == now
      assert ticked.idle_since == now

      assert :ok = GoalRuns.tick(ticked, DateTime.add(now, 2, :second))

      assert %GoalRun{status: :ended, stop_reason: :deadline} = Repo.get!(GoalRun, run.id)
    end

    test "a paused company's clock hold leaves a run changed during the tick alone", ctx do
      now = tick_now()
      old_idle = tick_ago(now, 30)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: tick_ago(now, 5),
          idle_since: old_idle
        })

      ctx.company
      |> Ecto.Changeset.change(
        status: "paused",
        paused_at: now,
        paused_reason: "Paused from dashboard"
      )
      |> Repo.update!()

      with_mock Companies, [:passthrough],
        get_company!: fn id ->
          _ = GoalRuns.pause(run, ctx.user)
          Repo.get!(Cympho.Companies.Company, id)
        end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert %GoalRun{status: :paused, last_ticked_at: ^now, idle_since: ^old_idle} =
               Repo.get!(GoalRun, run.id)
    end

    test "a paused company still ends on the stop date", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{started_at: tick_ago(now, 60), stop_on: now})

      ctx.company
      |> Ecto.Changeset.change(
        status: "paused",
        paused_at: now,
        paused_reason: "Paused from dashboard"
      )
      |> Repo.update!()

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :deadline} = Repo.get!(GoalRun, run.id)
    end

    test "a paused run still ends at its limits", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :paused,
          started_at: tick_ago(now, 90),
          paused_at: tick_ago(now, 10),
          stop_on: tick_ago(now, 1)
        })

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :deadline} = Repo.get!(GoalRun, run.id)
    end

    test "a second tick with an old last_ticked_at skips an otherwise due deadline", ctx do
      now = tick_now()
      old_tick = tick_ago(now, 1)
      stop_on = DateTime.add(now, 1, :second)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: old_tick,
          idle_since: old_tick,
          stop_on: stop_on
        })

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :running, last_ticked_at: ^now, idle_since: ^old_tick} =
               Repo.get!(GoalRun, run.id)

      assert :ok = GoalRuns.tick(run, stop_on)

      assert %GoalRun{status: :running, last_ticked_at: ^now, stop_reason: nil} =
               Repo.get!(GoalRun, run.id)
    end

    test "stale run snapshots after pause, resume, or changed seed count skip tick_touch", ctx do
      now = tick_now()
      old_tick = tick_ago(now, 20)
      old_idle = tick_ago(now, 30)

      stale =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 90),
          last_ticked_at: old_tick,
          idle_since: old_idle,
          zero_progress_cycles: 0
        })

      {:ok, paused} = GoalRuns.pause(stale, ctx.user)
      assert :ok = GoalRuns.tick(stale, now)

      reloaded = Repo.get!(GoalRun, stale.id)
      assert reloaded.status == :paused
      assert reloaded.last_ticked_at == paused.last_ticked_at
      assert reloaded.idle_since == paused.idle_since

      # Pause normally changes two fields together. Alter just one observed value
      # per probe; the database row stays exactly as the real Pause wrote it.
      for snapshot <- [
            %{paused | status: stale.status},
            %{paused | paused_at: tick_ago(now, 1)}
          ] do
        assert :ok = GoalRuns.tick(snapshot, now)
        assert Repo.get!(GoalRun, paused.id).last_ticked_at == old_tick
      end

      {:ok, resumed} = GoalRuns.resume(paused, ctx.user)

      # The pre-resume snapshot and the pre-pause snapshot with the old idle clock are stale.
      assert :ok = GoalRuns.tick(paused, now)
      assert :ok = GoalRuns.tick(stale, now)

      after_ticks = Repo.get!(GoalRun, stale.id)
      assert after_ticks.status == :running
      assert after_ticks.paused_at == nil
      assert after_ticks.last_ticked_at == resumed.last_ticked_at
      assert after_ticks.idle_since == resumed.idle_since

      # Of the five observed fields, a duplicate-only seed changes just the counter.
      recorded = tick_record_seed!(resumed, false)
      assert recorded.zero_progress_cycles == 1

      assert :ok = GoalRuns.tick(resumed, now)

      after_seed = Repo.get!(GoalRun, resumed.id)
      assert after_seed.status == :running
      assert after_seed.last_ticked_at == old_tick
      assert after_seed.idle_since == resumed.idle_since
      assert after_seed.zero_progress_cycles == recorded.zero_progress_cycles
    end

    test "bounded recovery resumes an overdue CEO breaker pause during tick and continues",
         ctx do
      task = goal_task!(ctx.company, ctx.goal, %{assignee_id: ctx.cto.id})
      now = DateTime.add(task.inserted_at, 6, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          idle_since: tick_ago(now, 10)
        })

      resume_pause!(ctx.ceo, resume_reason(:no_progress), tick_ago(now, 20))

      agent_run!(ctx.cto, task, %{
        status: "succeeded",
        started_at: tick_ago(now, 6),
        completed_at: tick_ago(now, 5)
      })

      assert :ok = GoalRuns.tick(run, now)

      resumed = Repo.get!(Cympho.Agents.Agent, ctx.ceo.id)
      assert resumed.status == :idle
      assert resumed.governance_status == "active"
      assert is_nil(resumed.paused_at)

      reloaded = Repo.get!(GoalRun, run.id)
      assert reloaded.status == :running
      assert reloaded.auto_resumes[ctx.ceo.id] == %{"breaker" => [DateTime.to_iso8601(now)]}
      assert reloaded.idle_since == tick_ago(now, 5)
    end

    test "provider wait past 24 hours ends the run as :provider_limit during tick", ctx do
      now = tick_now()

      # No goal task has had a qualifying completion in 25 hours; the pause is only 5 minutes old.
      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 25 * 60),
          idle_since: tick_ago(now, 5)
        })

      resume_pause!(tick_engineer(ctx), resume_reason(:provider), tick_ago(now, 5))

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :provider_limit} = Repo.get!(GoalRun, run.id)
    end

    test "two planning cycles in a row with nothing new end as :stalled", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{zero_progress_cycles: 1})

      assert :ok = GoalRuns.tick(run, now)
      ticked = Repo.get!(GoalRun, run.id)
      assert %GoalRun{status: :running, zero_progress_cycles: 1} = ticked

      advanced = tick_record_seed!(ticked, false)
      assert advanced.zero_progress_cycles == 2
      assert :ok = GoalRuns.tick(advanced, now)

      assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
    end

    test "two or more empty cycles take precedence over a memory stall", ctx do
      now = tick_now()
      other = mission_company!()

      with_mock Cympho.RuntimeAdmission, [:passthrough],
        snapshot: fn -> %{last_denial_reason: :host_memory_low, last_denial_age_ms: 60_000} end do
        for {mission, cycles} <- [{ctx, 2}, {other, 3}] do
          run =
            goal_run!(mission.company, mission.goal, %{
              started_at: tick_ago(now, 300),
              idle_since: tick_ago(now, 181),
              zero_progress_cycles: cycles
            })

          assert :ok = GoalRuns.tick(run, now)
          assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
        end
      end
    end

    test "no completed agent run on a goal task for 181 minutes ends as :stalled", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
    end

    test "a completion just before stalled finish keeps the run open", ctx do
      task = goal_task!(ctx.company, ctx.goal)
      now = DateTime.add(task.inserted_at, 1, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough],
        snapshot: fn ->
          agent_run!(ctx.ceo, task, %{started_at: tick_ago(now, 1), completed_at: now})
          send(self(), :completed_during_stall_check)
          :meck.passthrough([])
        end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert_received :completed_during_stall_check
      ticked = Repo.get!(GoalRun, run.id)
      assert %GoalRun{status: :running, stop_reason: nil} = ticked
      assert ticked.idle_since == run.idle_since
    end

    test "179 minutes is not a stall", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 179)
        })

      assert :ok = GoalRuns.tick(run, now)

      at_180 = DateTime.add(now, 60, :second)
      exact_boundary = Repo.get!(GoalRun, run.id)
      assert :ok = GoalRuns.tick(exact_boundary, at_180)

      still_running = Repo.get!(GoalRun, run.id)
      assert still_running.status == :running
      assert still_running.idle_since == tick_ago(now, 179)

      at_180_plus_one = DateTime.add(now, 61, :second)
      assert :ok = GoalRuns.tick(still_running, at_180_plus_one)

      assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
    end

    test "the same 181 minutes under a recent memory denial end as :no_capacity", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough],
        snapshot: fn -> %{last_denial_reason: :host_memory_low, last_denial_age_ms: 60_000} end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert %GoalRun{status: :ended, stop_reason: :no_capacity} = Repo.get!(GoalRun, run.id)
    end

    test "a completed agent run on a goal task moves the stall clock to its end", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 200)
        })

      task = goal_task!(ctx.company, ctx.goal)

      agent_run!(ctx.ceo, task, %{
        status: "succeeded",
        started_at: tick_ago(now, 70),
        completed_at: tick_ago(now, 60)
      })

      agent_run!(ctx.ceo, task, %{
        status: "completed",
        started_at: tick_ago(now, 40),
        completed_at: tick_ago(now, 30)
      })

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.idle_since == tick_ago(now, 30)
    end

    test "a succeeded planning run counts as goal progress", ctx do
      now = tick_now()

      planning =
        goal_task!(ctx.company, ctx.goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: ctx.company.id,
          assignee_id: ctx.ceo.id,
          assigned_role: "ceo"
        })

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 360),
          idle_since: tick_ago(now, 300),
          planning_issue_id: planning.id
        })

      agent_run!(ctx.cto, goal_task!(ctx.company, ctx.goal), %{
        started_at: tick_ago(now, 210),
        completed_at: tick_ago(now, 200)
      })

      agent_run!(ctx.ceo, planning, %{
        status: "succeeded",
        started_at: tick_ago(now, 40),
        completed_at: tick_ago(now, 30)
      })

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.idle_since == tick_ago(now, 30)
    end

    test "a failed agent run, or one outside the goal, does not move the stall clock", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      recent = %{started_at: tick_ago(now, 40), completed_at: tick_ago(now, 30)}
      local = goal_task!(ctx.company, ctx.goal)
      agent_run!(ctx.ceo, local, Map.put(recent, :status, "failed"))

      {:ok, outside} =
        Cympho.Issues.create_issue(%{
          title: "Outside the goal",
          company_id: ctx.company.id,
          status: :todo
        })

      agent_run!(ctx.ceo, outside, recent)

      {:ok, other_goal} =
        Goals.create_goal(%{
          company_id: ctx.company.id,
          parent_id: ctx.goal.id,
          title: "Other goal"
        })

      agent_run!(ctx.ceo, goal_task!(ctx.company, other_goal), recent)

      foreign = mission_company!()
      foreign_issue = goal_task!(foreign.company, foreign.goal)

      # Historical links: only the issue company, then only the heartbeat company, is wrong.
      foreign_issue =
        foreign_issue |> Ecto.Changeset.change(goal_id: ctx.goal.id) |> Repo.update!()

      agent_run!(ctx.ceo, foreign_issue, Map.put(recent, :company_id, ctx.company.id))
      agent_run!(ctx.ceo, local, Map.put(recent, :company_id, foreign.company.id))

      assert :ok = GoalRuns.tick(run, now)

      assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
    end

    test "an old completion moves the stall clock and the same tick ends the run", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 240),
          last_ticked_at: tick_ago(now, 1)
        })

      task =
        goal_task!(ctx.company, ctx.goal)
        |> Ecto.Changeset.change(inserted_at: tick_ago(now, 300))
        |> Repo.update!()

      agent_run!(ctx.cto, task, %{
        started_at: tick_ago(now, 190),
        completed_at: tick_ago(now, 181)
      })

      recent = %{started_at: tick_ago(now, 40), completed_at: tick_ago(now, 30)}
      # Not progress: a cancelled run (it has an end time), and a task and heartbeat that
      # both belong to another company although the task carries this goal.
      agent_run!(ctx.cto, task, Map.put(recent, :status, "cancelled"))
      foreign = mission_company!()

      foreign_issue =
        goal_task!(foreign.company, foreign.goal)
        |> Ecto.Changeset.change(goal_id: ctx.goal.id, inserted_at: tick_ago(now, 300))
        |> Repo.update!()

      agent_run!(foreign.ceo, foreign_issue, recent)

      assert :ok = GoalRuns.tick(run, now)

      ended = Repo.get!(GoalRun, run.id)
      assert %GoalRun{status: :ended, stop_reason: :stalled} = ended
      assert ended.idle_since == tick_ago(now, 181)
    end

    test "after a gap of 20 minutes without ticks the stall clock restarts", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181),
          last_ticked_at: tick_ago(now, 20)
        })

      agent_run!(ctx.ceo, goal_task!(ctx.company, ctx.goal), %{
        started_at: tick_ago(now, 40),
        completed_at: tick_ago(now, 30)
      })

      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.idle_since == now
    end

    test "an agent waiting on a provider backoff holds the stall clock", ctx do
      now = DateTime.add(tick_now(), -1, :second)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181),
          last_ticked_at: tick_ago(now, 1)
        })

      resume_pause!(tick_engineer(ctx), resume_reason(:provider), now)

      agent_run!(ctx.cto, goal_task!(ctx.company, ctx.goal), %{
        started_at: tick_ago(now, 40),
        completed_at: tick_ago(now, 30)
      })

      assert GoalRuns.provider_wait_until(run, now) == DateTime.add(now, 15 * 60, :second)
      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.idle_since == now

      # Resume uses wall time, so its clock is already later than this observation.
      assert {:ok, paused} = GoalRuns.pause(ticked, ctx.user)
      assert {:ok, resumed} = GoalRuns.resume(paused, ctx.user)
      assert DateTime.compare(resumed.idle_since, now) == :gt
      assert :ok = GoalRuns.tick(resumed, now)

      current = Repo.get!(GoalRun, run.id)
      assert current.status == :running
      assert current.idle_since == resumed.idle_since
    end

    test "a future provider retry alone holds an overdue stall clock", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181),
          last_ticked_at: tick_ago(now, 1)
        })

      resume_pause!(tick_engineer(ctx), resume_reason(:provider), now)
      assert GoalRuns.provider_wait_until(run, now) == DateTime.add(now, 15 * 60, :second)
      assert :ok = GoalRuns.tick(run, now)

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :running
      assert ticked.idle_since == now
    end

    test "a due or overdue provider retry does not hold the stall clock", ctx do
      other = mission_company!()
      now = tick_now()

      # A due lift can lose its guard. Keep the pause visible after recovery returns :ok.
      with_mock GoalRuns, [:passthrough], auto_resume: fn _run, _at -> :ok end do
        for {mission, retry_at} <- [{ctx, now}, {other, DateTime.add(now, -1, :second)}] do
          run =
            goal_run!(mission.company, mission.goal, %{
              started_at: tick_ago(now, 300),
              idle_since: tick_ago(now, 181),
              last_ticked_at: tick_ago(now, 1)
            })

          resume_pause!(tick_engineer(mission), resume_reason(:provider), tick_ago(retry_at, 15))
          assert GoalRuns.provider_wait_until(run, now) == retry_at
          assert :ok = GoalRuns.tick(run, now)
          assert %GoalRun{status: :ended, stop_reason: :stalled} = Repo.get!(GoalRun, run.id)
        end
      end
    end

    test "a paused run skips recovery and the stall rules", ctx do
      now = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :paused,
          paused_at: tick_ago(now, 10),
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181),
          zero_progress_cycles: 2
        })

      with_mock GoalRuns, [:passthrough], [] do
        assert :ok = GoalRuns.tick(run, now)
        assert_not_called(GoalRuns.auto_resume(:_, :_))
      end

      ticked = Repo.get!(GoalRun, run.id)
      assert ticked.status == :paused
      assert ticked.stop_reason == nil
    end

    test "auto_resume returning :skipped stops the tick before stall checks", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{zero_progress_cycles: 2})
      run_id = run.id
      test_pid = self()

      with_mock GoalRuns, [:passthrough],
        auto_resume: fn observed, at ->
          send(test_pid, {:auto_resume, observed.id, at})
          :skipped
        end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert_received {:auto_resume, ^run_id, ^now}

      assert %GoalRun{status: :running, stop_reason: nil, zero_progress_cycles: 2} =
               Repo.get!(GoalRun, run.id)
    end

    test "a seed recorded during recovery is read back for the empty-cycle stop", ctx do
      now = tick_now()
      run = goal_run!(ctx.company, ctx.goal, %{zero_progress_cycles: 1})
      test_pid = self()

      with_mock GoalRuns, [:passthrough],
        auto_resume: fn observed, _at ->
          seeded = Task.async(fn -> tick_record_seed!(observed, false) end) |> Task.await()
          send(test_pid, {:seeded_during_recovery, seeded.zero_progress_cycles})
          :ok
        end do
        assert :ok = GoalRuns.tick(run, now)
      end

      assert_received {:seeded_during_recovery, 2}

      assert %GoalRun{status: :ended, stop_reason: :stalled, zero_progress_cycles: 2} =
               Repo.get!(GoalRun, run.id)
    end

    test "a real Pause during recovery discovery prevents recovery and stall finishes", ctx do
      now = tick_now()

      stamps =
        Enum.map([30, 20, 10], fn minutes -> DateTime.to_iso8601(tick_ago(now, minutes)) end)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          last_ticked_at: tick_ago(now, 1),
          zero_progress_cycles: 2,
          auto_resumes: %{ctx.ceo.id => %{"breaker" => stamps}}
        })

      resume_pause!(ctx.ceo, resume_reason(:adapter), tick_ago(now, 1))
      assert Repo.get!(GoalRun, run.id).last_ticked_at == tick_ago(now, 1)
      pause_marker = make_ref()

      try do
        with_mock Cympho.Agents, [:passthrough],
          list_paused_agents: fn company_id ->
            agents = :meck.passthrough([company_id])

            # `usage/1` reads the company roster for seats; recovery discovery reads
            # `list_paused_agents/1`. The Pause is injected on that first read,
            # during unlocked discovery.
            if company_id == ctx.company.id and not Process.get(pause_marker, false) do
              Process.put(pause_marker, true)
              refute Repo.in_transaction?()
              assert Repo.get!(GoalRun, run.id).last_ticked_at == now
              assert {:ok, %GoalRun{status: :paused}} = GoalRuns.pause(run, ctx.user)
            end

            agents
          end do
          assert :ok = GoalRuns.tick(run, now)
        end

        assert Process.get(pause_marker) == true
      after
        Process.delete(pause_marker)
      end

      current = Repo.get!(GoalRun, run.id)
      assert current.status == :paused
      assert current.stop_reason == nil
      assert current.ended_at == nil
      assert current.auto_resumes == run.auto_resumes
      assert current.zero_progress_cycles == 2
      assert Repo.get!(Cympho.Agents.Agent, ctx.ceo.id).status == :paused
    end

    test "concurrent pause during recovery or stall check aborts stall writes and finishes",
         ctx do
      now = tick_now()
      zero_run = goal_run!(ctx.company, ctx.goal, %{zero_progress_cycles: 2})

      # 1) Pause commits before auto_resume reload: reload sees :paused and skips stall finish.
      with_mock GoalRuns, [:passthrough],
        auto_resume: fn r, _now ->
          {:ok, _} = GoalRuns.pause(r, ctx.user)
          :ok
        end do
        assert :ok = GoalRuns.tick(zero_run, now)
        assert_not_called(GoalRuns.finish(:_, :stalled, :_))
      end

      assert %GoalRun{status: :paused, stop_reason: nil} = Repo.get!(GoalRun, zero_run.id)

      # 2) A seed changes only the cycle count among the fields guarding the idle-clock write.
      {:ok, _} = GoalRuns.finish(zero_run, :owner_stopped)
      hold_idle = tick_ago(now, 10)

      wait_run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          idle_since: hold_idle,
          zero_progress_cycles: 1
        })

      with_mock GoalRuns, [:passthrough],
        provider_wait_until: fn r, _now ->
          Task.async(fn -> tick_record_seed!(r, true) end) |> Task.await()
          DateTime.add(now, 900, :second)
        end do
        assert :ok = GoalRuns.tick(wait_run, now)
      end

      seeded_wait = Repo.get!(GoalRun, wait_run.id)
      assert seeded_wait.status == :running
      assert seeded_wait.zero_progress_cycles == 0
      assert seeded_wait.idle_since == hold_idle

      # A Pause before the same write also leaves the idle clock untouched.
      with_mock GoalRuns, [:passthrough],
        provider_wait_until: fn r, _now ->
          {:ok, _} = GoalRuns.pause(r, ctx.user)
          DateTime.add(now, 900, :second)
        end do
        assert :ok = GoalRuns.tick(seeded_wait, now)
      end

      paused_wait = Repo.get!(GoalRun, wait_run.id)
      assert paused_wait.status == :paused
      assert paused_wait.idle_since == hold_idle

      # 3) Pause commits before stall finish: expected: rejects with :stale_state, run stays :paused.
      {:ok, _} = GoalRuns.finish(wait_run, :owner_stopped)

      stall_run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough],
        snapshot: fn ->
          {:ok, _} = GoalRuns.pause(stall_run, ctx.user)
          %{last_denial_reason: :host_memory_low, last_denial_age_ms: 60_000}
        end do
        assert :ok = GoalRuns.tick(stall_run, now)
      end

      assert %GoalRun{status: :paused, stop_reason: nil} = Repo.get!(GoalRun, stall_run.id)

      # 4) Pause -> Resume commits before stall finish: expected `idle_since` rejects stale
      # finish and preserves `resumed.idle_since`.
      {:ok, _} = GoalRuns.finish(stall_run, :owner_stopped)

      reopened_run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 300),
          idle_since: tick_ago(now, 181)
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough],
        snapshot: fn ->
          {:ok, paused} = GoalRuns.pause(reopened_run, ctx.user)
          {:ok, resumed} = GoalRuns.resume(paused, ctx.user)
          send(self(), {:resumed_after_pause, resumed.idle_since})
          %{last_denial_reason: :host_memory_low, last_denial_age_ms: 60_000}
        end do
        assert :ok = GoalRuns.tick(reopened_run, now)
      end

      assert_received {:resumed_after_pause, resumed_idle_since}
      after_reopen = Repo.get!(GoalRun, reopened_run.id)
      assert after_reopen.status == :running
      assert after_reopen.stop_reason == nil
      assert after_reopen.idle_since == resumed_idle_since

      # 5) A seed commits after the tick observed two empty cycles, just before the real finish.
      {:ok, _} = GoalRuns.finish(reopened_run, :owner_stopped)
      seeded_run = goal_run!(ctx.company, ctx.goal, %{zero_progress_cycles: 2})
      seeded_id = seeded_run.id
      test_pid = self()

      with_mock GoalRuns, [:passthrough],
        finish: fn
          %GoalRun{id: ^seeded_id} = observed_run, :stalled, opts ->
            refute Repo.in_transaction?()
            Task.async(fn -> tick_record_seed!(observed_run, true) end) |> Task.await()
            result = :meck.passthrough([observed_run, :stalled, opts])
            send(test_pid, {:seed_interleaved_after_reload, result})
            result

          run, reason, opts ->
            :meck.passthrough([run, reason, opts])
        end do
        assert :ok = GoalRuns.tick(seeded_run, now)
      end

      assert_received {:seed_interleaved_after_reload, {:error, :stale_state}}

      assert %GoalRun{
               status: :running,
               stop_reason: nil,
               zero_progress_cycles: 0,
               cycle_count: 1
             } = Repo.get!(GoalRun, seeded_run.id)
    end
  end

  describe "tick_all/1" do
    import Cympho.GoalRunsFixtures
    import Mock

    alias Cympho.{GoalRuns, HeartbeatEngine, Issues}
    alias Cympho.GoalRuns.GoalRun

    test "a company with no run is left as it is", ctx do
      now = tick_now()
      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id, :lock_version]
      company_id = ctx.company.id
      agent_ids = Enum.map(ctx.agents, & &1.id)
      wakes = from(w in Cympho.Wakes.AgentWake, where: w.agent_id in ^agent_ids)
      activities = from(a in Cympho.Activities.Activity, where: a.company_id == ^company_id)
      issues = from(i in Issue, where: i.company_id == ^company_id)

      snapshot = fn ->
        company = Cympho.Companies.get_company!(company_id)

        %{
          company: Map.take(company, Cympho.Companies.Company.__schema__(:fields)),
          seed_issues: Enum.map(ctx.seed_issues, &Map.take(Issues.get_issue!(&1.id), fields)),
          runs: Repo.aggregate(from(r in GoalRun, where: r.company_id == ^company_id), :count),
          issues: Repo.aggregate(issues, :count),
          wakes: Repo.aggregate(wakes, :count),
          activities: Repo.aggregate(activities, :count)
        }
      end

      before = snapshot.()
      assert before.runs == 0
      assert before.company.status == "active"
      assert :ok = GoalRuns.tick_all(now)
      assert snapshot.() == before
    end

    test "one failing run is logged and the other runs are still ticked", ctx do
      now = tick_now()
      other = mission_company!()
      third = mission_company!()

      # The failing run starts earlier than either healthy run, regardless of UUID order.
      failing =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 120),
          stop_on: tick_ago(now, 1)
        })

      passing =
        goal_run!(other.company, other.goal, %{
          status: :paused,
          started_at: tick_ago(now, 60),
          paused_at: tick_ago(now, 10),
          stop_on: tick_ago(now, 1)
        })

      passing_after_exit =
        goal_run!(third.company, third.goal, %{
          started_at: tick_ago(now, 60),
          stop_on: tick_ago(now, 1)
        })

      failing_company_id = ctx.company.id

      raise_log =
        ExUnit.CaptureLog.capture_log(fn ->
          with_mock Cympho.Companies, [:passthrough],
            get_company!: fn
              ^failing_company_id -> raise "boom"
              id -> :meck.passthrough([id])
            end do
            assert :ok = GoalRuns.tick_all(now)
          end
        end)

      assert raise_log =~ "GoalRuns: tick failed for a run, will retry next tick"
      assert Repo.get!(GoalRun, failing.id).status == :running
      assert %GoalRun{status: :ended, stop_reason: :deadline} = Repo.get!(GoalRun, passing.id)

      assert %GoalRun{status: :ended, stop_reason: :deadline} =
               Repo.get!(GoalRun, passing_after_exit.id)

      for abort <- [fn -> exit(:boom) end, fn -> throw(:boom) end] do
        passing_after_exit
        |> Repo.reload!()
        |> Ecto.Changeset.change(status: :running, stop_reason: nil, ended_at: nil)
        |> Repo.update!()

        assert Repo.get!(GoalRun, passing_after_exit.id).status == :running

        abort_log =
          ExUnit.CaptureLog.capture_log(fn ->
            with_mock Cympho.Companies, [:passthrough],
              get_company!: fn
                ^failing_company_id -> abort.()
                id -> :meck.passthrough([id])
              end do
              assert :ok = GoalRuns.tick_all(now)
            end
          end)

        assert abort_log =~ "GoalRuns: tick aborted for a run, will retry next tick"
        assert Repo.get!(GoalRun, failing.id).status == :running

        assert %GoalRun{status: :ended, stop_reason: :deadline} =
                 Repo.get!(GoalRun, passing_after_exit.id)
      end
    end

    test "tick_all/1 ticks outside a transaction using the supplied clock", ctx do
      now = tick_now()
      future = DateTime.add(now, 300, :second)
      company_id = ctx.company.id
      test_pid = self()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          last_ticked_at: tick_ago(now, 5),
          idle_since: tick_ago(now, 5),
          stop_on: DateTime.add(now, 120, :second)
        })

      with_mock Cympho.Companies, [:passthrough],
        get_company!: fn
          ^company_id ->
            send(test_pid, {:in_transaction, Repo.in_transaction?()})
            :meck.passthrough([company_id])

          id ->
            :meck.passthrough([id])
        end do
        assert :ok = GoalRuns.tick_all(future)
      end

      assert_received {:in_transaction, false}
      ended = Repo.get!(GoalRun, run.id)
      assert ended.status == :ended
      assert ended.stop_reason == :deadline
      assert ended.last_ticked_at == future
    end

    test "failure and abort logs emit error level with run identifiers and details", ctx do
      now = tick_now()
      company_id = ctx.company.id

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: tick_ago(now, 60),
          stop_on: tick_ago(now, 1)
        })

      run_id = run.id

      log_opts = [
        format: "[$level] $message $metadata\n",
        metadata: [:component, :company_id, :goal_run_id, :kind, :error]
      ]

      raise_log =
        capture_log(log_opts, fn ->
          with_mock Cympho.Companies, [:passthrough],
            get_company!: fn
              ^company_id -> raise "tick boom"
              id -> :meck.passthrough([id])
            end do
            assert :ok = GoalRuns.tick_all(now)
          end
        end)

      assert raise_log =~ "[error] GoalRuns: tick failed for a run, will retry next tick"
      assert raise_log =~ "component=goal_runs"
      assert raise_log =~ "company_id=#{company_id}"
      assert raise_log =~ "goal_run_id=#{run_id}"
      assert raise_log =~ "tick boom"
      assert raise_log =~ "goal_runs.ex"

      for {abort, expected_kind} <- [
            {fn -> exit(:boom_exit) end, "exit"},
            {fn -> throw(:boom_throw) end, "throw"}
          ] do
        abort_log =
          capture_log(log_opts, fn ->
            with_mock Cympho.Companies, [:passthrough],
              get_company!: fn
                ^company_id -> abort.()
                id -> :meck.passthrough([id])
              end do
              assert :ok = GoalRuns.tick_all(now)
            end
          end)

        assert abort_log =~ "[error] GoalRuns: tick aborted for a run, will retry next tick"
        assert abort_log =~ "component=goal_runs"
        assert abort_log =~ "company_id=#{company_id}"
        assert abort_log =~ "goal_run_id=#{run_id}"
        assert abort_log =~ "kind=#{expected_kind}"
        assert abort_log =~ ":boom_#{expected_kind}"
      end
    end

    test "for 15 minutes after the end, goal work, planning task, and manual checkouts are stopped",
         ctx do
      now = tick_now()
      ended_at = tick_ago(now, 5)
      before_end = tick_ago(now, 6)
      engineer = tick_engineer(ctx)

      task =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      {:ok, checked_out} = Issues.checkout_issue(task, engineer)

      checked_out =
        checked_out
        |> Ecto.Changeset.change(
          inserted_at: before_end,
          started_at: before_end,
          checked_out_at: before_end,
          updated_at: before_end
        )
        |> Repo.update!()

      assert checked_out.status == :in_progress
      assert checked_out.assignee_id == engineer.id
      assert checked_out.checkout_run_id == nil
      assert DateTime.compare(checked_out.checked_out_at, ended_at) == :lt

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          description:
            "Synthetic planning issue. Cympho re-uses this issue whenever the company " <>
              "is idle but has live mission goals — the CEO operates on it to seed the " <>
              "next initiatives. Do NOT close this issue manually; the planner will " <>
              "clear and re-use it.",
          company_id: ctx.company.id,
          project_id: ctx.project.id,
          goal_id: ctx.goal.id,
          origin_type: "backlog_planner",
          origin_id: ctx.company.id,
          assignee_id: ctx.ceo.id,
          assigned_role: "ceo",
          priority: "high",
          actor_type: "system",
          status: :todo
        })

      planning =
        planning
        |> Ecto.Changeset.change(inserted_at: before_end, updated_at: before_end)
        |> Repo.update!()

      assert planning.status == :todo
      assert DateTime.compare(planning.inserted_at, ended_at) == :lt

      %{id: run_id} =
        goal_run!(ctx.company, ctx.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(now, 60),
          last_ticked_at: before_end,
          idle_since: before_end,
          ended_at: ended_at,
          planning_issue_id: planning.id
        })

      Cympho.Users.ensure_default_prefs(ctx.user.id)
      test_pid = self()

      with_mock Cympho.Notifications, [:passthrough],
        notify_async: fn subject, body, target_user_id, metadata ->
          send(test_pid, {:notify_enqueued, target_user_id, subject, body, metadata})
          {:ok, self()}
        end do
        assert :ok = GoalRuns.tick_all(now)

        released = Issues.get_issue!(task.id)
        assert released.status == :todo
        assert released.assignee_id == nil
        assert released.checked_out_at == nil
        assert released.checkout_run_id == nil
        assert released.lock_version == checked_out.lock_version + 1
        cancelled = Issues.get_issue!(planning.id)
        assert cancelled.status == :cancelled
        assert cancelled.lock_version > planning.lock_version

        # Re-driving while unacknowledged within 15 min also stops a manual checkout (D37).
        {:ok, manual} = Issues.checkout_issue(released, engineer)
        assert manual.status == :in_progress
        assert manual.assignee_id == engineer.id
        assert manual.checkout_run_id == nil
        assert DateTime.compare(manual.checked_out_at, ended_at) == :gt

        assert :ok = GoalRuns.tick_all(DateTime.add(ended_at, 14 * 60, :second))
        released = Issues.get_issue!(task.id)
        assert released.status == :todo
        assert released.assignee_id == nil
        assert released.checked_out_at == nil
        assert released.checkout_run_id == nil
        assert released.lock_version == manual.lock_version + 1
      end

      refute_received {:notify_enqueued, _, _, _, %{goal_run_id: ^run_id}}
    end

    test "an acknowledged run, or one that ended over 15 minutes ago, is left alone", ctx do
      now = tick_now()
      ended_at = tick_ago(now, 5)
      engineer = tick_engineer(ctx)
      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id, :lock_version]

      task =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      {:ok, checked_out} = Issues.checkout_issue(task, engineer)
      assert checked_out.status == :in_progress
      assert checked_out.assignee_id == engineer.id
      assert %DateTime{} = checked_out.checked_out_at
      assert checked_out.checkout_run_id == nil
      before = Map.take(checked_out, fields)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(now, 60),
          ended_at: ended_at
        })

      # Still recent on part 1's wall clock; only the supplied tick time is outside the window.
      late = DateTime.add(ended_at, 16 * 60, :second)
      assert :ok = GoalRuns.tick_all(late)
      assert Map.take(Issues.get_issue!(task.id), fields) == before
      assert :ok = GoalRuns.tick(run, late)
      assert Map.take(Issues.get_issue!(task.id), fields) == before

      # Same row and checkout: exactly 15 minutes, unlike 16, is eligible.
      edge = DateTime.add(ended_at, 15 * 60, :second)
      assert :ok = GoalRuns.tick_all(edge)
      released = Issues.get_issue!(task.id)
      assert released.status == :todo
      assert released.assignee_id == nil
      assert released.checked_out_at == nil
      assert released.checkout_run_id == nil
      assert released.lock_version == checked_out.lock_version + 1

      run
      |> Ecto.Changeset.change(acknowledged_at: tick_ago(now, 1))
      |> Repo.update!()

      {:ok, manual} = Issues.checkout_issue(released, engineer)
      assert manual.status == :in_progress
      assert :ok = GoalRuns.tick_all(edge)
      assert Map.take(Issues.get_issue!(task.id), fields) == Map.take(manual, fields)
    end

    test "an end one minute after the tick is left alone until its end time", ctx do
      engineer = tick_engineer(ctx)
      task = goal_task!(ctx.company, ctx.goal, %{assignee_id: engineer.id})
      {:ok, checked_out} = Issues.checkout_issue(task, engineer)
      ended_at = tick_now()

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(ended_at, 60),
          ended_at: ended_at
        })

      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id, :lock_version]
      assert checked_out.status == :in_progress
      assert checked_out.assignee_id == engineer.id
      assert %DateTime{} = checked_out.checked_out_at
      assert checked_out.checkout_run_id == nil
      before = Map.take(checked_out, fields)
      early = tick_ago(ended_at, 1)

      assert :ok = GoalRuns.tick(run, early)
      assert Map.take(Issues.get_issue!(task.id), fields) == before
      assert :ok = GoalRuns.tick_all(early)
      assert Map.take(Issues.get_issue!(task.id), fields) == before

      assert :ok = GoalRuns.tick_all(ended_at)
      released = Issues.get_issue!(task.id)
      assert released.status == :todo
      assert released.assignee_id == nil
      assert released.checked_out_at == nil
      assert released.checkout_run_id == nil
      assert released.lock_version == checked_out.lock_version + 1
    end

    test "re-drive excludes one second before end and one second past 15 minutes", ctx do
      ended_at = tick_now()
      before_end = DateTime.add(ended_at, -60, :second)
      engineer = tick_engineer(ctx)
      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id, :lock_version]

      task =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      {:ok, checked_out} = Issues.checkout_issue(task, engineer)
      before = Map.take(checked_out, fields)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(ended_at, 60),
          last_ticked_at: before_end,
          idle_since: before_end,
          ended_at: ended_at
        })

      too_early = DateTime.add(ended_at, -1, :second)
      too_late = DateTime.add(ended_at, 901, :second)
      edge = DateTime.add(ended_at, 900, :second)

      assert :ok = GoalRuns.tick(run, too_early)
      assert Map.take(Issues.get_issue!(task.id), fields) == before
      assert :ok = GoalRuns.tick_all(too_early)
      assert Map.take(Issues.get_issue!(task.id), fields) == before

      assert :ok = GoalRuns.tick(run, too_late)
      assert Map.take(Issues.get_issue!(task.id), fields) == before
      assert :ok = GoalRuns.tick_all(too_late)
      assert Map.take(Issues.get_issue!(task.id), fields) == before

      assert :ok = GoalRuns.tick_all(edge)
      released = Issues.get_issue!(task.id)
      assert released.status == :todo
      assert released.assignee_id == nil
      assert released.checked_out_at == nil
      assert released.checkout_run_id == nil
      assert released.lock_version == checked_out.lock_version + 1
    end

    test "a stale ended snapshot after acknowledge or replacement start leaves new work untouched",
         ctx do
      now = tick_now()
      engineer = tick_engineer(ctx)

      stale_ended =
        goal_run!(ctx.company, ctx.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(now, 120),
          ended_at: tick_ago(now, 5)
        })

      {:ok, _acked} = GoalRuns.acknowledge(stale_ended, ctx.user)

      acked_task =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      fields = [:status, :assignee_id, :checked_out_at, :checkout_run_id, :lock_version]
      {:ok, acked_checkout} = Issues.checkout_issue(acked_task, engineer)
      assert acked_checkout.status == :in_progress
      assert :ok = GoalRuns.tick(stale_ended, now)

      assert Map.take(Issues.get_issue!(acked_task.id), fields) ==
               Map.take(acked_checkout, fields)

      other = mission_company!()
      other_engineer = tick_engineer(other)

      # Even without acknowledged_at, a newer run of this goal disqualifies the ended run.
      unacked_stale =
        goal_run!(other.company, other.goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: tick_ago(now, 120),
          ended_at: tick_ago(now, 5)
        })

      _replacement =
        goal_run!(other.company, other.goal, %{
          status: :running,
          started_at: tick_ago(now, 1),
          stop_on: DateTime.add(now, 14 * 86_400, :second)
        })

      new_task =
        goal_task!(other.company, other.goal, %{
          assignee_id: other_engineer.id,
          assigned_role: "engineer"
        })

      {:ok, checkout} = Issues.checkout_issue(new_task, other_engineer)

      successor =
        agent_run!(other_engineer, new_task, %{
          status: "running",
          started_at: checkout.checked_out_at,
          completed_at: nil
        })

      {:ok, bound} = Issues.bind_checkout_run(new_task.id, other_engineer.id, successor.id)
      assert bound.status == :in_progress
      assert bound.checkout_run_id == successor.id
      assert :ok = GoalRuns.tick(unacked_stale, now)
      assert Map.take(Issues.get_issue!(new_task.id), fields) == Map.take(bound, fields)
      assert Repo.get!(HeartbeatEngine.Run, successor.id).status == "running"
    end

    test "re-drive retains a live planning worker then retries release and cancellation", ctx do
      planning =
        goal_task!(ctx.company, ctx.goal, %{
          title: "Mission Planning",
          description:
            "Synthetic planning issue. Cympho re-uses this issue whenever the company " <>
              "is idle but has live mission goals — the CEO operates on it to seed the " <>
              "next initiatives. Do NOT close this issue manually; the planner will " <>
              "clear and re-use it.",
          project_id: ctx.project.id,
          origin_type: "backlog_planner",
          origin_id: ctx.company.id,
          assignee_id: ctx.ceo.id,
          assigned_role: "ceo",
          priority: "high",
          actor_type: "system",
          status: :todo
        })

      {:ok, checkout} = Issues.checkout_issue(planning, ctx.ceo)

      heartbeat =
        agent_run!(ctx.ceo, planning, %{
          status: "running",
          started_at: checkout.checked_out_at,
          completed_at: nil
        })

      {:ok, snapshot} = Issues.bind_checkout_run(planning.id, ctx.ceo.id, heartbeat.id)
      ended_at = tick_now()
      now = DateTime.add(ended_at, 5 * 60, :second)

      goal_run!(ctx.company, ctx.goal, %{
        status: :ended,
        stop_reason: :deadline,
        started_at: tick_ago(ended_at, 60),
        ended_at: ended_at,
        planning_issue_id: planning.id
      })

      audit_opts = [event_type: "goal_run_ended"]
      assert {[], 0} = Cympho.AuditTrail.list_company_events(ctx.company.id, audit_opts)

      worker =
        Cympho.AdapterSessions.spawn_registered(make_ref(), [runtime_issue_id: planning.id], fn ->
          receive do
            :finish -> :ok
          end
        end)

      on_exit(fn ->
        cleanup_ref = Process.monitor(worker)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^cleanup_ref, :process, ^worker, _reason}, 1_000
      end)

      ref = Process.monitor(worker)
      fields = [:status, :assignee_id, :checkout_run_id, :checked_out_at, :lock_version]
      test_pid = self()
      planning_id = planning.id
      heartbeat_id = heartbeat.id

      with_mock Cympho.Workspaces, [:passthrough],
        cancel_and_release_for_issue: fn issue, _opts ->
          send(test_pid, {:release_attempt, issue.id})
          {:error, :release_failed}
        end do
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = GoalRuns.tick_all(now) end)
        refute_received {:release_attempt, ^planning_id}
        assert Map.take(Repo.get!(Issue, planning_id), fields) == Map.take(snapshot, fields)
        assert Repo.get!(HeartbeatEngine.Run, heartbeat_id).status == "running"

        send(worker, :finish)
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 1_000

        ExUnit.CaptureLog.capture_log(fn -> assert :ok = GoalRuns.tick_all(now) end)
        assert_received {:release_attempt, ^planning_id}
        assert Map.take(Repo.get!(Issue, planning_id), fields) == Map.take(snapshot, fields)
        assert Repo.get!(HeartbeatEngine.Run, heartbeat_id).status == "running"
      end

      with_mock HeartbeatEngine, [:passthrough],
        cancel_run: fn run ->
          send(test_pid, {:cancel_attempt, run.id})
          {:error, :cancel_failed}
        end do
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = GoalRuns.tick_all(now) end)
        assert_received {:cancel_attempt, ^heartbeat_id}
        assert Map.take(Repo.get!(Issue, planning_id), fields) == Map.take(snapshot, fields)
        assert Repo.get!(HeartbeatEngine.Run, heartbeat_id).status == "running"
      end

      # Exactly 15 minutes old to the sweep, but still recent on part 1's wall clock.
      assert :ok = GoalRuns.tick_all(DateTime.add(ended_at, 15 * 60, :second))
      cancelled = Repo.get!(Issue, planning_id)
      assert cancelled.status == :cancelled
      assert cancelled.assignee_id == ctx.ceo.id
      assert cancelled.checkout_run_id == nil
      assert cancelled.checked_out_at == nil
      assert cancelled.lock_version > snapshot.lock_version
      assert Repo.get!(HeartbeatEngine.Run, heartbeat_id).status == "cancelled"
      assert {[], 0} = Cympho.AuditTrail.list_company_events(ctx.company.id, audit_opts)
    end

    test "one failing cleanup call does not skip the remaining goal tasks", ctx do
      engineer = tick_engineer(ctx)

      task1 =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      hb_run1 = agent_run!(engineer, task1, %{status: "running", completed_at: nil})
      {:ok, bound1} = Issues.bind_checkout_run(task1.id, engineer.id, hb_run1.id)

      task2 =
        goal_task!(ctx.company, ctx.goal, %{
          assignee_id: ctx.cto.id,
          assigned_role: "cto"
        })

      hb_run2 = agent_run!(ctx.cto, task2, %{status: "running", completed_at: nil})
      {:ok, bound2} = Issues.bind_checkout_run(task2.id, ctx.cto.id, hb_run2.id)
      ended_at = tick_now()
      now = DateTime.add(ended_at, 5 * 60, :second)

      goal_run!(ctx.company, ctx.goal, %{
        status: :ended,
        stop_reason: :spend_limit,
        started_at: tick_ago(ended_at, 60),
        ended_at: ended_at
      })

      {:ok, seen} = Elixir.Agent.start_link(fn -> [] end)

      try do
        log_opts = [format: "$message $metadata\n", metadata: [:error]]

        log =
          ExUnit.CaptureLog.capture_log(log_opts, fn ->
            with_mock HeartbeatEngine, [:passthrough],
              cancel_run: fn %HeartbeatEngine.Run{id: id} = hb_run ->
                call_index =
                  Elixir.Agent.get_and_update(seen, fn ids -> {length(ids), ids ++ [id]} end)

                if call_index == 0, do: raise("boom"), else: :meck.passthrough([hb_run])
              end do
              assert :ok = GoalRuns.tick_all(now)
            end
          end)

        assert Enum.any?(String.split(log, "\n"), fn line ->
                 line =~ "goal run effect failed" and line =~ "boom"
               end)

        assert [failed_run_id, cleaned_run_id] = Elixir.Agent.get(seen, & &1)
        assert failed_run_id != cleaned_run_id

        bound_issues = %{hb_run1.id => bound1, hb_run2.id => bound2}
        failed_snapshot = Map.fetch!(bound_issues, failed_run_id)
        cleaned_snapshot = Map.fetch!(bound_issues, cleaned_run_id)

        assert Repo.get!(HeartbeatEngine.Run, failed_run_id).status == "running"
        assert Repo.get!(HeartbeatEngine.Run, cleaned_run_id).status == "cancelled"
        cleaned = Issues.get_issue!(cleaned_snapshot.id)
        assert cleaned.status == :todo
        assert cleaned.checkout_run_id == nil
        assert cleaned.checked_out_at == nil
        assert cleaned.assignee_id == cleaned_snapshot.assignee_id
        assert cleaned.lock_version > cleaned_snapshot.lock_version
        retained = Issues.get_issue!(failed_snapshot.id)
        assert retained.status == :in_progress
        assert retained.checkout_run_id == failed_run_id
        assert retained.checked_out_at == failed_snapshot.checked_out_at
        assert retained.assignee_id == failed_snapshot.assignee_id
        assert retained.lock_version == failed_snapshot.lock_version

        # Next re-drive tick retries cancelling the active run and moves its issue back to :todo.
        assert :ok = GoalRuns.tick_all(now)
        assert Repo.get!(HeartbeatEngine.Run, failed_run_id).status == "cancelled"
        retried = Issues.get_issue!(failed_snapshot.id)
        assert retried.status == :todo
        assert retried.checkout_run_id == nil
        assert retried.checked_out_at == nil
        assert retried.assignee_id == failed_snapshot.assignee_id
        assert retried.lock_version > failed_snapshot.lock_version
      after
        if Process.alive?(seen), do: Elixir.Agent.stop(seen)
      end
    end
  end

  defp tick_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp tick_ago(now, minutes), do: DateTime.add(now, -minutes * 60, :second)

  defp tick_record_seed!(run, new_task?) do
    marker = Process.get(:cympho_agent_actions_defer_terminal_effects, :absent)
    effects = HeartbeatEngine.deferred_terminal_effects_snapshot()
    HeartbeatEngine.clear_deferred_terminal_effects()
    Process.put(:cympho_agent_actions_defer_terminal_effects, true)

    try do
      assert {:ok, {:ok, recorded}} =
               Repo.transaction(fn ->
                 Repo.one!(
                   from(c in Cympho.Companies.Company,
                     where: c.id == ^run.company_id,
                     lock: "FOR NO KEY UPDATE"
                   )
                 )

                 locked =
                   Repo.one!(
                     from(r in GoalRun,
                       where: r.id == ^run.id and r.company_id == ^run.company_id,
                       lock: "FOR UPDATE"
                     )
                   )

                 GoalRuns.record_seed(locked, new_task?)
               end)

      Process.delete(:cympho_agent_actions_defer_terminal_effects)
      HeartbeatEngine.flush_deferred_terminal_effects()
      recorded
    after
      HeartbeatEngine.restore_deferred_terminal_effects(effects)

      case marker do
        :absent -> Process.delete(:cympho_agent_actions_defer_terminal_effects)
        value -> Process.put(:cympho_agent_actions_defer_terminal_effects, value)
      end
    end
  end

  defp tick_engineer(ctx), do: Enum.find(ctx.agents, &(&1.role == :engineer))
end

defmodule Cympho.GoalRunsAcknowledgementLockTest do
  use ExUnit.Case, async: false

  import Cympho.GoalRunsFixtures
  import Cympho.WaitHelpers
  import Ecto.Query

  alias Cympho.AuditTrail.AuditEvent
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.Companies.CompanyMembership
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Goals.Goal
  alias Cympho.Repo
  alias Cympho.Users.User
  alias Ecto.Adapters.SQL.Sandbox

  test "acknowledgement waits for the company mutex on another connection" do
    company_id = Ecto.UUID.generate()
    user_id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        # The transaction restores the trigger even if cleanup rolls back.
        assert {:ok, _} =
                 Repo.transaction(fn ->
                   Repo.query!(
                     "ALTER TABLE audit_events DISABLE TRIGGER audit_events_prevent_delete"
                   )

                   Repo.delete_all(from(e in AuditEvent, where: e.company_id == ^company_id))

                   Repo.query!(
                     "ALTER TABLE audit_events ENABLE TRIGGER audit_events_prevent_delete"
                   )

                   Repo.delete_all(from(r in GoalRun, where: r.company_id == ^company_id))
                   Repo.delete_all(from(g in Goal, where: g.company_id == ^company_id))

                   Repo.delete_all(
                     from(m in CompanyMembership, where: m.company_id == ^company_id)
                   )

                   Repo.delete_all(from(c in Company, where: c.id == ^company_id))
                   Repo.delete_all(from(u in User, where: u.id == ^user_id))
                 end)
      end)
    end)

    Sandbox.unboxed_run(Repo, fn ->
      company =
        %Company{id: company_id}
        |> Company.changeset(%{name: "Ack lock", slug: "ack-#{company_id}"})
        |> Repo.insert!()

      user =
        %User{id: user_id}
        |> User.changeset(%{name: "Ack owner", email: "ack-#{user_id}@example.com"})
        |> Repo.insert!()

      {:ok, _} =
        Companies.create_membership(%{
          company_id: company.id,
          user_id: user.id,
          role: "owner"
        })

      {:ok, goal} = Goals.create_goal(%{title: "Ack mission", company_id: company.id})
      ended_at = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: ended_at})

      run_id = run.id
      parent = self()

      {holder, holder_ref} =
        spawn_connection(fn ->
          result =
            Repo.transaction(fn ->
              # Company is a mutex: FOR UPDATE also blocks company-referencing inserts
              # and deadlocks with issue-lock holders inserting such rows (PG 17.11).
              # FOR NO KEY UPDATE still excludes a second locker, without that FK conflict.
              Company
              |> where([c], c.id == ^company_id)
              |> lock("FOR NO KEY UPDATE")
              |> Repo.one!()

              %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:ack_company_locked, self(), backend})

              receive do
                :release_ack_company -> :released
              end
            end)

          send(parent, {:ack_company_released, self(), result})
        end)

      assert_receive {:ack_company_locked, ^holder, holder_backend}, 5_000

      {waiter, waiter_ref} =
        spawn_connection(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:ack_waiter_backend, self(), backend})
          send(parent, {:ack_result, self(), GoalRuns.acknowledge(run, user)})
        end)

      assert_receive {:ack_waiter_backend, ^waiter, waiter_backend}, 5_000
      refute holder_backend == waiter_backend

      wait_until(
        fn ->
          assert %{rows: [[true]]} =
                   Repo.query!("SELECT $1 = ANY(pg_blocking_pids($2))", [
                     holder_backend,
                     waiter_backend
                   ])
        end,
        5_000
      )

      assert Repo.get!(GoalRun, run.id).acknowledged_at == nil
      refute_received {:ack_result, ^waiter, _}
      send(holder, :release_ack_company)
      assert_receive {:ack_company_released, ^holder, {:ok, :released}}, 5_000

      assert_receive {:ack_result, ^waiter,
                      {:ok, %GoalRun{id: ^run_id, acknowledged_at: %DateTime{} = stamp}}},
                     5_000

      assert Repo.get!(GoalRun, run.id).acknowledged_at == stamp
      assert_receive {:DOWN, ^holder_ref, :process, ^holder, :normal}, 5_000
      assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :normal}, 5_000
    end)
  end

  defp spawn_connection(fun) do
    {pid, ref} = spawn_monitor(fn -> Sandbox.unboxed_run(Repo, fun) end)

    on_exit(fn ->
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
    end)

    {pid, ref}
  end
end

defmodule Cympho.GoalRunsStartDeletionLockTest do
  use ExUnit.Case, async: false

  import Cympho.GoalRunsFixtures
  import Cympho.WaitHelpers
  import Ecto.Query

  alias Cympho.Agents.Agent
  alias Cympho.AuditTrail.AuditEvent
  alias Cympho.Companies
  alias Cympho.Companies.Company
  alias Cympho.Companies.CompanyMembership
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Goals.Goal
  alias Cympho.Repo
  alias Cympho.Users.User
  alias Ecto.Adapters.SQL.Sandbox

  test "deleting a planning task refuses without waiting for the cleanup's company and run locks" do
    alias Cympho.Issues
    alias Cympho.Issues.Issue

    company_id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.transaction(fn ->
          Repo.delete_all(from(r in GoalRun, where: r.company_id == ^company_id))
          Repo.delete_all(from(i in Issue, where: i.company_id == ^company_id))
          Repo.delete_all(from(g in Goal, where: g.company_id == ^company_id))
          Repo.delete_all(from(c in Company, where: c.id == ^company_id))
        end)
      end)
    end)

    Sandbox.unboxed_run(Repo, fn ->
      company =
        %Company{id: company_id}
        |> Company.changeset(%{name: "Cleanup lock", slug: "cleanup-#{company_id}"})
        |> Repo.insert!()

      {:ok, goal} = Goals.create_goal(%{title: "Planning mission", company_id: company.id})

      planning =
        Repo.insert!(%Issue{
          company_id: company.id,
          goal_id: goal.id,
          title: "Planning task",
          status: :todo
        })

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: DateTime.utc_now() |> DateTime.truncate(:second),
          planning_issue_id: planning.id
        })

      parent = self()

      {holder, ref} =
        spawn_connection(fn ->
          {:ok, :released} =
            Repo.transaction(fn ->
              Repo.one!(from(c in Company, where: c.id == ^company_id, lock: "FOR NO KEY UPDATE"))

              Repo.one!(
                from(r in GoalRun,
                  where: r.id == ^run.id and r.company_id == ^company_id,
                  lock: "FOR UPDATE"
                )
              )

              Repo.one!(from(i in Issue, where: i.id == ^planning.id, lock: "FOR UPDATE"))
              send(parent, {:cleanup_locked, self()})

              receive do
                :release_cleanup -> :released
              end
            end)
        end)

      try do
        assert_receive {:cleanup_locked, ^holder}, 5_000
        # Bound the real delete on this second connection; the holder releases only in `after`.
        assert {:ok, {:error, :goal_run_planning_task}} =
                 Repo.transaction(fn ->
                   Repo.query!("SET LOCAL lock_timeout = '1000ms'")
                   Issues.delete_issue(planning)
                 end)
      after
        send(holder, :release_cleanup)
        assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 5_000
      end
    end)
  end

  test "deletion holds the company mutex until Start can recheck the deleted goal" do
    company_id = Ecto.UUID.generate()
    user_id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, _} =
                 Repo.transaction(fn ->
                   # Transactional DDL restores the trigger even if cleanup rolls back.
                   Repo.query!(
                     "ALTER TABLE audit_events DISABLE TRIGGER audit_events_prevent_delete"
                   )

                   Repo.delete_all(from(e in AuditEvent, where: e.company_id == ^company_id))

                   Repo.query!(
                     "ALTER TABLE audit_events ENABLE TRIGGER audit_events_prevent_delete"
                   )

                   Repo.delete_all(from(r in GoalRun, where: r.company_id == ^company_id))
                   Repo.delete_all(from(g in Goal, where: g.company_id == ^company_id))
                   Repo.delete_all(from(a in Agent, where: a.company_id == ^company_id))

                   Repo.delete_all(
                     from(m in CompanyMembership, where: m.company_id == ^company_id)
                   )

                   Repo.delete_all(from(c in Company, where: c.id == ^company_id))
                   Repo.delete_all(from(u in User, where: u.id == ^user_id))
                 end)
      end)
    end)

    enable_goal_run_activation!()
    stand_in_stops!()

    Sandbox.unboxed_run(Repo, fn ->
      company =
        %Company{id: company_id}
        |> Company.changeset(%{name: "Delete lock", slug: "delete-#{company_id}"})
        |> Repo.insert!()

      user =
        %User{id: user_id}
        |> User.changeset(%{name: "Delete owner", email: "delete-#{user_id}@example.com"})
        |> Repo.insert!()

      {:ok, _} =
        Companies.create_membership(%{company_id: company.id, user_id: user.id, role: "owner"})

      %Agent{}
      |> Agent.changeset(%{
        name: "CEO",
        role: :ceo,
        company_id: company.id,
        adapter: :claude_code
      })
      |> Repo.insert!()

      {:ok, goal} = Goals.create_goal(%{title: "Delete mission", company_id: company.id})
      parent = self()
      handler_id = "goal-start-delete-#{company_id}"
      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok =
        :telemetry.attach(
          handler_id,
          [:cympho, :repo, :query],
          fn _event, _measurements, metadata, target ->
            if Process.get(:delete_goal_gate, false) do
              query = metadata.query

              if String.contains?(query, ~s(FROM "companies")) do
                send(target, {:delete_company_query, self(), query})
              end

              if String.contains?(query, ~s(FROM "goal_runs")) do
                send(target, {:delete_open_runs_checked, self(), metadata.result})

                receive do
                  :release_goal_delete -> :ok
                end
              end
            end
          end,
          parent
        )

      {holder, holder_ref} =
        spawn_connection(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:delete_backend, self(), backend})
          Process.put(:delete_goal_gate, true)
          send(parent, {:delete_result, self(), Goals.delete_goal(goal)})
        end)

      try do
        assert_receive {:delete_backend, ^holder, holder_backend}, 5_000
        assert_receive {:delete_company_query, ^holder, query}, 5_000
        assert String.contains?(query, "FOR NO KEY UPDATE")
        assert_receive {:delete_open_runs_checked, ^holder, {:ok, %{num_rows: 0}}}, 5_000

        {waiter, waiter_ref} =
          spawn_connection(fn ->
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:start_backend, self(), backend})

            attrs = %{
              "max_agents" => "6",
              "spend_limit_usd" => "50",
              "max_runs" => "100",
              "stop_on" =>
                DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(86_400, :second)
            }

            send(parent, {:start_result, self(), GoalRuns.start(goal, user, attrs)})
          end)

        try do
          assert_receive {:start_backend, ^waiter, waiter_backend}, 5_000
          refute holder_backend == waiter_backend

          wait_until(
            fn ->
              assert %{rows: [[true]]} =
                       Repo.query!("SELECT $1 = ANY(pg_blocking_pids($2))", [
                         holder_backend,
                         waiter_backend
                       ])
            end,
            5_000
          )

          refute_received {:start_result, ^waiter, _}
          send(holder, :release_goal_delete)
          goal_id = goal.id
          assert_receive {:delete_result, ^holder, {:ok, %Goal{id: ^goal_id}}}, 5_000
          assert_receive {:start_result, ^waiter, {:error, :not_active_mission}}, 5_000
          assert_receive {:DOWN, ^holder_ref, :process, ^holder, :normal}, 5_000
          assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :normal}, 5_000
          assert Repo.get(Goal, goal.id) == nil
          refute Repo.exists?(from(r in GoalRun, where: r.company_id == ^company_id))
          refute Repo.exists?(from(e in AuditEvent, where: e.company_id == ^company_id))
          refute_received {:plan_company, ^company_id}
        after
          send(holder, :release_goal_delete)
          stop_connection(waiter)
        end
      after
        send(holder, :release_goal_delete)
        stop_connection(holder)
        :telemetry.detach(handler_id)
      end
    end)
  end

  defp spawn_connection(fun) do
    {pid, ref} = spawn_monitor(fn -> Sandbox.unboxed_run(Repo, fun) end)
    on_exit(fn -> stop_connection(pid) end)
    {pid, ref}
  end

  defp stop_connection(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end
end

defmodule Cympho.GoalRunsRecoveryConcurrencyTest do
  use ExUnit.Case, async: false

  import Mock
  import Ecto.Query
  import Cympho.GoalRunsFixtures, only: [goal_run!: 3]

  alias Cympho.{Agents, Companies, GoalRuns, OwnerAttention, Repo}
  alias Cympho.Agents.Agent
  alias Cympho.Companies.Company
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.GovernanceAuditLogs.GovernanceAuditLog
  alias Cympho.Wakes.AgentWake
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    company_id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(
          from(w in AgentWake,
            join: a in Agent,
            on: a.id == w.agent_id,
            where: a.company_id == ^company_id
          )
        )

        Repo.delete_all(
          from(l in GovernanceAuditLog,
            where: l.resource_type == "company" and l.resource_id == ^company_id
          )
        )

        Repo.delete_all(from(c in Company, where: c.id == ^company_id))
      end)
    end)

    :ok = Sandbox.checkout(Repo, sandbox: false)
    unique = System.unique_integer([:positive])

    company =
      %Company{id: company_id}
      |> Company.changeset(%{name: "Recovery race #{unique}", slug: "recovery-race-#{unique}"})
      |> Repo.insert!()

    {:ok, goal} = Cympho.Goals.create_goal(%{title: "Recovery race", company_id: company.id})
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    agent =
      Repo.insert!(%Agent{
        name: "Paused worker",
        role: :engineer,
        company_id: company.id,
        status: :paused,
        governance_status: "paused",
        pause_reason:
          "No-progress circuit breaker paused this agent after 3 consecutive " <>
            "no-progress turns. " <>
            "Fix its instructions, runtime profile, or model choice, then resume the agent.",
        paused_at: DateTime.add(now, -16 * 60, :second)
      })

    %{company: company, goal: goal, agent: agent, now: now}
  end

  test "overlapping recoveries serialize and publish exactly one committed stamp",
       %{company: company, goal: goal, agent: agent, now: now} do
    run = goal_run!(company, goal, %{})
    other = Repo.insert!(%Agent{name: "Other worker", role: :engineer, company_id: company.id})
    recent = DateTime.to_iso8601(DateTime.add(now, -1, :second))
    existing = %{other.id => %{"breaker" => [recent]}}
    expected = Map.put(existing, agent.id, %{"breaker" => [DateTime.to_iso8601(now)]})

    recover = fn ->
      Process.put(
        :resume_write_barrier,
        {"auto_resumes", :resume_stamp_ready, :resume_stamp_continue}
      )

      GoalRuns.auto_resume(run, now)
    end

    with_resume_workers(company.id, [resume_discovery_mock(company.id)], fn ->
      {first, first_backend} = resume_db_task(recover)
      {second, second_backend} = resume_db_task(recover)
      first_pid = first.pid
      second_pid = second.pid
      assert_receive {:resume_discovered, ^first_pid}, 5_000
      assert_receive {:resume_discovered, ^second_pid}, 5_000

      # Both discovered the old run. Only the observer has committed this other agent's stamp.
      run |> Ecto.Changeset.change(auto_resumes: existing) |> Repo.update!()
      send(first_pid, :resume_discovery_continue)
      assert_receive {:resume_stamp_ready, ^first_pid}, 5_000
      assert Repo.get!(Agent, agent.id).status == :paused
      assert Repo.get!(GoalRun, run.id).auto_resumes == existing
      refute_resume_publication()

      # The second worker is still at discovery: the first holds the company row itself.
      sql = "SELECT id FROM companies WHERE id = $1 FOR NO KEY UPDATE NOWAIT"

      assert {:error, %Postgrex.Error{postgres: %{pg_code: "55P03"}}} =
               Repo.query(sql, [Ecto.UUID.dump!(company.id)])

      send(second_pid, :resume_discovery_continue)
      assert :ok = resume_wait_blocked(second_backend, first_backend)
      send(first_pid, :resume_stamp_continue)
      assert_receive {:resume_committed, ^first_pid}, 5_000
      assert Repo.get!(Agent, agent.id).status == :idle
      assert Repo.get!(GoalRun, run.id).auto_resumes == expected
      refute_resume_publication()
      send(first_pid, :resume_commit_continue)
      assert Task.await(first, 5_000) == :ok

      # The run still qualifies; the already-lifted candidate skips before any write.
      assert Task.await(second, 5_000) == :ok
      refute_received {:resume_stamp_ready, ^second_pid}
    end)

    assert Repo.get!(Agent, agent.id).status == :idle
    assert Repo.get!(GoalRun, run.id).auto_resumes == expected
    agent_id = agent.id
    company_id = company.id
    assert_receive {:agent_updated, %Agent{id: ^agent_id, status: :idle}}, 5_000
    assert_receive {:owner_attention_changed, ^company_id}, 5_000
    refute_resume_publication()
  end

  test "company Pause before recovery locks wins without a finish",
       %{company: company, goal: goal, agent: agent, now: now} do
    run = resume_provider_run(company, goal, agent, now)
    parent = self()

    with_resume_workers(company.id, [resume_discovery_mock(company.id)], fn ->
      {pause, pause_backend} =
        resume_db_task(fn ->
          Repo.transaction(
            fn ->
              {:ok, paused} = Companies.pause_company(company)
              send(parent, {:resume_pause_ready, self()})

              receive do
                :resume_pause_continue -> paused.status
              end
            end,
            timeout: :infinity
          )
        end)

      pause_pid = pause.pid
      assert_receive {:resume_pause_ready, ^pause_pid}, 5_000
      assert Companies.get_company!(company.id).status == "active"
      {recovery, recovery_backend} = resume_db_task(fn -> GoalRuns.auto_resume(run, now) end)
      recovery_pid = recovery.pid
      assert_receive {:resume_discovered, ^recovery_pid}, 5_000
      send(recovery_pid, :resume_discovery_continue)
      assert :ok = resume_wait_blocked(recovery_backend, pause_backend)
      send(pause_pid, :resume_pause_continue)
      assert {:ok, "paused"} = Task.await(pause, 5_000)
      assert Task.await(recovery, 5_000) == :skipped
    end)

    current = Repo.get!(GoalRun, run.id)
    assert current.status == :running
    assert current.stop_reason == nil
    assert current.auto_resumes == %{}
    assert Companies.get_company!(company.id).status == "paused"
    assert Repo.get!(Agent, agent.id).status == :paused
    refute_resume_publication()
  end

  test "recovery holds the company lock through finish and publishes only after commit",
       %{company: company, goal: goal, agent: agent, now: now} do
    run = resume_provider_run(company, goal, agent, now)

    with_resume_workers(company.id, [], fn ->
      {recovery, recovery_backend} =
        resume_db_task(fn ->
          Process.put(
            :resume_write_barrier,
            {"stop_reason", :resume_finish_ready, :resume_finish_continue}
          )

          GoalRuns.auto_resume(run, now)
        end)

      recovery_pid = recovery.pid
      assert_receive {:resume_finish_ready, ^recovery_pid}, 5_000
      assert Repo.get!(GoalRun, run.id).status == :running
      {pause, pause_backend} = resume_db_task(fn -> Companies.pause_company(company) end)
      assert :ok = resume_wait_blocked(pause_backend, recovery_backend)
      refute_resume_publication()
      send(recovery_pid, :resume_finish_continue)
      assert_receive {:resume_committed, ^recovery_pid}, 5_000
      assert %GoalRun{status: :ended, stop_reason: :provider_limit} = Repo.get!(GoalRun, run.id)
      refute_resume_publication()
      send(recovery_pid, :resume_commit_continue)
      assert Task.await(recovery, 5_000) == {:ended, :provider_limit}
      assert {:ok, %{status: "paused"}} = Task.await(pause, 5_000)
    end)

    assert Repo.get!(GoalRun, run.id).auto_resumes == %{}
    paused_at = agent.paused_at
    assert %Agent{status: :paused, paused_at: ^paused_at} = Repo.get!(Agent, agent.id)
    assert Companies.get_company!(company.id).status == "paused"
    company_id = company.id
    run_id = run.id
    assert_receive :resume_finish_published, 5_000
    assert_receive {:goal_run_changed, ^run_id}, 5_000
    assert_receive {:owner_attention_changed, ^company_id}, 5_000
    refute_resume_publication()
  end

  defp resume_provider_run(company, goal, agent, now) do
    agent
    |> Ecto.Changeset.change(
      pause_reason:
        "Provider circuit breaker paused this agent after provider rate limiting. " <>
          "The hands-off run resumes this agent automatically; check credentials, quota or " <>
          "fallback profiles if it keeps happening."
    )
    |> Repo.update!()

    goal_run!(company, goal, %{started_at: DateTime.add(now, -25 * 3600, :second)})
  end

  defp resume_discovery_mock(company_id) do
    parent = self()

    list = fn id ->
      agents = :meck.passthrough([id])

      if id == company_id and not Repo.in_transaction?() do
        send(parent, {:resume_discovered, self()})

        receive do
          :resume_discovery_continue -> :ok
        end
      end

      agents
    end

    {Agents, [:passthrough], [list_paused_agents: list]}
  end

  defp with_resume_workers(company_id, mocks, fun) do
    parent = self()
    :ok = Agents.subscribe(company_id)
    :ok = OwnerAttention.subscribe(company_id)
    :ok = GoalRuns.subscribe(company_id)

    record_event = fn
      %{company_id: ^company_id} = attrs ->
        in_tx? = Repo.in_transaction?()

        if attrs.event_type == "goal_run_ended" and not in_tx? do
          send(parent, :resume_finish_published)
        else
          send(parent, {:unexpected_resume_audit, attrs.event_type, in_tx?})
        end

        {:ok, attrs}

      attrs ->
        :meck.passthrough([attrs])
    end

    audit = {Cympho.AuditTrail, [:passthrough], [record_event: record_event]}
    tag = make_ref()
    on_exit(fn -> :telemetry.detach(tag) end)

    with_mocks([audit | mocks]) do
      start_supervised!({Task.Supervisor, name: __MODULE__.Workers})

      try do
        :ok = :telemetry.attach(tag, [:cympho, :repo, :query], &resume_query_barrier/4, parent)
        fun.()
      after
        # Synchronously joins all children, even a worker still checking out or holding a lock.
        stop_supervised!(__MODULE__.Workers)
      end
    end
  end

  defp resume_query_barrier(_event, _times, %{query: query, result: result}, parent) do
    case {Process.get(:resume_write_barrier), result} do
      {{column, ready, continue}, {:ok, %{num_rows: 1}}} ->
        if String.starts_with?(query, ~s(UPDATE "goal_runs" )) and
             String.contains?(query, ~s("#{column}" =)) do
          Process.put(:resume_write_barrier, :commit)
          send(parent, {ready, self()})

          receive do
            ^continue -> :ok
          end
        end

      {:commit, {:ok, _}} when query == "commit" ->
        Process.delete(:resume_write_barrier)
        send(parent, {:resume_committed, self()})

        receive do
          :resume_commit_continue -> :ok
        end

      _ ->
        :ok
    end
  end

  defp refute_resume_publication do
    refute_received :resume_finish_published
    refute_received {:unexpected_resume_audit, _, _}
    refute_received {:agent_updated, _}
    refute_received {:owner_attention_changed, _}
    refute_received {:goal_run_changed, _}
  end

  defp resume_db_task(fun) do
    parent = self()

    task =
      Task.Supervisor.async_nolink(
        __MODULE__.Workers,
        fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)

          try do
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:resume_backend, self(), backend})
            fun.()
          after
            :ok = Sandbox.checkin(Repo)
          end
        end,
        shutdown: :brutal_kill
      )

    pid = task.pid

    receive do
      {:resume_backend, ^pid, backend} -> {task, backend}
    after
      5_000 -> flunk("recovery database backend was not announced")
    end
  end

  defp resume_wait_blocked(worker, blocker) do
    resume_wait_blocked(worker, blocker, System.monotonic_time(:millisecond) + 5_000)
  end

  defp resume_wait_blocked(worker, blocker, deadline) do
    %{rows: [[blocked?]]} =
      Repo.query!("SELECT $1 = ANY(pg_blocking_pids($2))", [blocker, worker])

    cond do
      blocked? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("expected a database lock wait")

      true ->
        Process.sleep(10)
        resume_wait_blocked(worker, blocker, deadline)
    end
  end
end
