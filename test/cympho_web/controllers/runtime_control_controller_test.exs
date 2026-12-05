defmodule CymphoWeb.RuntimeControlControllerTest do
  use CymphoWeb.ConnCase, async: false

  import Mock
  import Cympho.GoalRunsFixtures

  alias Cympho.AuditTrail
  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Companies
  alias Cympho.GoalRuns
  alias Cympho.Goals
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Repo
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake

  test "owner stop pauses company and releases active work", %{conn: conn} do
    {conn, user, company} =
      register_and_log_in_user(conn, %{role: "owner", is_board_member: true})

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Runtime stop engineer",
        role: :engineer,
        status: :running,
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Browser stop release issue",
        company_id: company.id,
        status: :in_progress,
        assignee_id: agent.id,
        checked_out_at: now,
        started_at: now
      })

    run =
      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: issue.id,
        status: "running",
        adapter: "process",
        started_at: now,
        last_heartbeat_at: now
      })

    conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/kanban"})

    assert redirected_to(conn) == "/kanban"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "Runtime stopped. Stopped 0 harness sessions, released 1 active issue, cancelled 1 run, and cancelled 0 queued wakes."

    assert Companies.get_company!(company.id).status == "paused"

    reloaded_issue = Repo.get!(Issue, issue.id)
    assert reloaded_issue.status == :todo
    assert reloaded_issue.assignee_id == nil

    assert Repo.get!(Run, run.id).status == "cancelled"

    reloaded_agent = Repo.get!(Agent, agent.id)
    assert reloaded_agent.status == :paused
    assert reloaded_agent.governance_status == "paused"

    {[event], 1} =
      AuditTrail.list_company_events(company.id, event_type: "company_runtime_stopped")

    assert event.actor_type == "user"
    assert event.actor_id == user.id
    assert event.resource_type == "company"
    assert event.resource_id == company.id
    assert event.payload["orchestrators_stopped"] == 0
    assert event.payload["issues_released"] == 1
    assert event.payload["runs_cancelled"] == 1
    assert event.payload["wakes_cancelled"] == 0
  end

  test "owner pause releases active work and preserves queued wakes", %{conn: conn} do
    {conn, user, company} =
      register_and_log_in_user(conn, %{role: "owner", is_board_member: true})

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Runtime pause engineer",
        role: :engineer,
        status: :running,
        company_id: company.id
      })

    {:ok, active_issue} =
      Issues.create_issue(%{
        title: "Browser pause release issue",
        company_id: company.id,
        status: :in_progress,
        assignee_id: agent.id,
        checked_out_at: now,
        started_at: now
      })

    run =
      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: active_issue.id,
        status: "running",
        adapter: "process",
        started_at: now,
        last_heartbeat_at: now
      })

    {:ok, queued_issue} =
      Issues.create_issue(%{
        title: "Queued wake preserved by pause",
        company_id: company.id,
        status: :todo,
        assignee_id: agent.id
      })

    {:ok, wake} =
      Wakes.do_wake_agent(agent.id, queued_issue.id, "manual_dispatch", "system", nil, %{
        "source" => "runtime-pause-controller-test"
      })

    conn = post(conn, ~p"/runtime-control/pause", %{"return_to" => "/operations"})

    assert redirected_to(conn) == "/operations"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "Runtime paused. Stopped 0 harness sessions, released 1 active issue, cancelled 1 run, and preserved queued wakes."

    assert Companies.get_company!(company.id).status == "paused"

    reloaded_issue = Repo.get!(Issue, active_issue.id)
    assert reloaded_issue.status == :todo
    assert reloaded_issue.assignee_id == nil

    assert Repo.get!(Run, run.id).status == "cancelled"
    assert Repo.get!(AgentWake, wake.id).status == "pending"

    {[event], 1} =
      AuditTrail.list_company_events(company.id, event_type: "company_runtime_paused")

    assert event.actor_id == user.id
    assert event.resource_type == "company"
    assert event.resource_id == company.id
    assert event.payload["issues_released"] == 1
    assert event.payload["runs_cancelled"] == 1
    assert event.payload["wakes_cancelled"] == 0
  end

  test "owner stop cancels queued wakes through the global control", %{conn: conn} do
    {conn, _user, company} =
      register_and_log_in_user(conn, %{role: "owner", is_board_member: true})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Runtime stop queued agent",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Queued wake should not restart after stop",
        company_id: company.id,
        status: :todo,
        assignee_id: agent.id
      })

    {:ok, wake} =
      Wakes.do_wake_agent(agent.id, issue.id, "manual_dispatch", "system", nil, %{
        "source" => "runtime-control-test"
      })

    conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/operations"})

    assert redirected_to(conn) == "/operations"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "Runtime stopped. Stopped 0 harness sessions, released 0 active issues, cancelled 0 runs, and cancelled 1 queued wake."

    assert Companies.get_company!(company.id).status == "paused"

    reloaded_wake = Repo.get!(AgentWake, wake.id)
    assert reloaded_wake.status == "cancelled"
    assert reloaded_wake.last_error == "Stopped from global runtime controls"
  end

  test "owner can switch runtime to low power", %{conn: conn} do
    {conn, user, company} = register_and_log_in_user(conn, %{role: "owner"})
    {:ok, goal} = Goals.create_goal(%{title: "Low power mission", company_id: company.id})
    run = goal_run!(company, goal)

    conn = post(conn, ~p"/runtime-control/low-power", %{"return_to" => "/dashboard"})

    assert redirected_to(conn) == "/dashboard"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "Runtime set to low power. Only high and critical queued work will auto-dispatch."

    reloaded = Companies.get_company!(company.id)
    assert reloaded.status == "active"
    assert Companies.low_power?(reloaded)

    current = GoalRuns.latest_run(goal.id)
    assert current.id == run.id
    assert current.status == :running

    {[event], 1} =
      AuditTrail.list_company_events(company.id, event_type: "company_runtime_low_power")

    assert event.actor_id == user.id
    assert event.resource_type == "company"
    assert event.resource_id == company.id
    assert event.payload == %{"action" => "low_power"}
  end

  test "member cannot pause runtime", %{conn: conn} do
    {conn, _user, company} = register_and_log_in_user(conn, %{role: "member"})

    conn = post(conn, ~p"/runtime-control/pause", %{"return_to" => "/kanban"})

    assert redirected_to(conn) == "/kanban"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Only owners"
    assert Companies.get_company!(company.id).status == "active"
  end

  test "member board users can control runtime while viewer board users remain read-only", %{
    conn: setup_conn
  } do
    {member_conn, _user, member_company} =
      register_and_log_in_user(setup_conn, %{role: "member", is_board_member: true})

    member_conn =
      post(member_conn, ~p"/runtime-control/low-power", %{"return_to" => "/dashboard"})

    assert redirected_to(member_conn) == "/dashboard"
    assert Companies.low_power?(Companies.get_company!(member_company.id))

    {viewer_conn, _user, viewer_company} =
      register_and_log_in_user(build_conn(), %{role: "viewer", is_board_member: true})

    viewer_conn =
      post(viewer_conn, ~p"/runtime-control/low-power", %{"return_to" => "/dashboard"})

    assert redirected_to(viewer_conn) == "/dashboard"
    refute Companies.low_power?(Companies.get_company!(viewer_company.id))
  end

  test "owner can resume runtime", %{conn: conn} do
    {conn, user, company} = register_and_log_in_user(conn, %{role: "owner"})
    {:ok, goal} = Goals.create_goal(%{title: "Resume mission", company_id: company.id})
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    paused_at = DateTime.add(now, -30, :second)
    paused_run = goal_run!(company, goal, %{status: :paused, paused_at: paused_at})
    {:ok, _paused} = Companies.pause_company(company, "setup")

    conn = post(conn, ~p"/runtime-control/resume", %{"return_to" => "/operations"})

    assert redirected_to(conn) == "/operations"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) == "Runtime resumed."
    assert Companies.get_company!(company.id).status == "active"

    current = GoalRuns.latest_run(goal.id)
    assert current.id == paused_run.id
    assert current.status == :paused
    assert current.paused_at == paused_run.paused_at

    {[event], 1} =
      AuditTrail.list_company_events(company.id, event_type: "company_runtime_resumed")

    assert event.actor_id == user.id
    assert event.resource_type == "company"
    assert event.resource_id == company.id
    assert event.payload == %{"action" => "resume"}
  end

  describe "hands-off runs" do
    test "owner stop also ends the company's open hands-off run", %{conn: setup_conn} do
      for status <- [:running, :paused] do
        {conn, user, company} = register_and_log_in_user(setup_conn, %{role: "owner"})
        {:ok, goal} = Goals.create_goal(%{title: "Stopped mission", company_id: company.id})
        now = DateTime.utc_now() |> DateTime.truncate(:second)
        paused_at = if status == :paused, do: now
        run = goal_run!(company, goal, %{status: status, paused_at: paused_at})

        conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

        assert redirected_to(conn) == "/dashboard"

        assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
                 "Runtime stopped. Stopped 0 harness sessions, released 0 active issues, " <>
                   "cancelled 0 runs, and cancelled 0 queued wakes."

        assert Companies.get_company!(company.id).status == "paused"
        ended = GoalRuns.latest_run(goal.id)
        assert ended.id == run.id
        assert ended.status == :ended
        assert ended.stop_reason == :owner_stopped

        {[event], 1} = AuditTrail.list_company_events(company.id, event_type: "goal_run_ended")
        assert event.actor_type == "user"
        assert event.actor_id == user.id
      end
    end

    test "owner stop finds a run that opens just before the company stops", %{conn: conn} do
      {conn, _user, company} = register_and_log_in_user(conn, %{role: "owner"})
      {:ok, goal} = Goals.create_goal(%{title: "Opened during the stop", company_id: company.id})

      # D90: the run is looked up only after the company is stopped.
      with_mock Companies, [:passthrough],
        stop_company_runtime: fn stopping, reason ->
          goal_run!(stopping, goal)
          :meck.passthrough([stopping, reason])
        end do
        conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

        assert redirected_to(conn) == "/dashboard"
        assert Companies.get_company!(company.id).status == "paused"
        ended = GoalRuns.latest_run(goal.id)
        assert ended.status == :ended
        assert ended.stop_reason == :owner_stopped
      end
    end

    test "owner pause does not itself end the open run", %{conn: conn} do
      {conn, _user, company} = register_and_log_in_user(conn, %{role: "owner"})

      {:ok, goal} = Goals.create_goal(%{title: "Paused mission", company_id: company.id})
      run = goal_run!(company, goal)

      conn = post(conn, ~p"/runtime-control/pause", %{"return_to" => "/dashboard"})

      assert redirected_to(conn) == "/dashboard"
      assert Companies.get_company!(company.id).status == "paused"

      current = GoalRuns.latest_run(goal.id)
      assert current.id == run.id
      assert current.status == :running
    end

    test "a stop with no open run leaves an ended run as it was", %{conn: conn} do
      {conn, _user, company} = register_and_log_in_user(conn, %{role: "owner"})

      {:ok, goal} = Goals.create_goal(%{title: "Ended mission", company_id: company.id})
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -120, :second)
      ended_at = DateTime.add(now, -60, :second)

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: started_at,
          idle_since: started_at,
          stop_on: ended_at,
          last_ticked_at: ended_at,
          ended_at: ended_at,
          acknowledged_at: DateTime.add(now, -30, :second)
        })

      conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

      assert redirected_to(conn) == "/dashboard"

      assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
               "Runtime stopped. Stopped 0 harness sessions, released 0 active issues, " <>
                 "cancelled 0 runs, and cancelled 0 queued wakes."

      assert Phoenix.Flash.get(conn.assigns.flash, :error) == nil
      assert Companies.get_company!(company.id).status == "paused"

      ended = GoalRuns.latest_run(goal.id)
      assert ended.id == run.id
      assert ended.status == run.status
      assert ended.stop_reason == run.stop_reason
      assert ended.ended_at == run.ended_at
      assert ended.acknowledged_at == run.acknowledged_at
      assert ended.last_ticked_at == run.last_ticked_at
      assert ended.idle_since == run.idle_since
      assert ended.stop_on == run.stop_on
    end

    test "a member can stop neither the company nor its run", %{conn: conn} do
      {conn, _user, company} = register_and_log_in_user(conn, %{role: "member"})
      {:ok, goal} = Goals.create_goal(%{title: "Member mission", company_id: company.id})
      run = goal_run!(company, goal)

      conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "Only owners, admins, or board members can control runtime."

      assert Companies.get_company!(company.id).status == "active"
      current = GoalRuns.latest_run(goal.id)
      assert current.id == run.id
      assert current.status == :running
    end

    test "reports failure when stopping the open hands-off run returns an error", %{
      conn: conn
    } do
      {conn, _user, company} =
        register_and_log_in_user(conn, %{role: "owner", is_board_member: true})

      {:ok, goal} = Goals.create_goal(%{title: "Failing stop", company_id: company.id})
      run = goal_run!(company, goal)

      with_mock GoalRuns, [:passthrough],
        stop: fn _run, _user ->
          assert Companies.get_company!(company.id).status == "paused"
          {:error, :forbidden}
        end do
        conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

        assert redirected_to(conn) == "/dashboard"

        assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
                 "Only owners, admins, or board members can control runtime."

        assert_called(GoalRuns.stop(:_, :_))
        assert Phoenix.Flash.get(conn.assigns.flash, :info) == nil
        assert Companies.get_company!(company.id).status == "paused"

        current = GoalRuns.latest_run(goal.id)
        assert current.id == run.id
        assert current.status == :running

        assert {[], 0} =
                 AuditTrail.list_company_events(company.id, event_type: "company_runtime_stopped")
      end
    end

    test "treats :already_ended on GoalRuns.stop/2 as a successful company stop", %{
      conn: conn
    } do
      {conn, user, company} =
        register_and_log_in_user(conn, %{role: "member", is_board_member: true})

      {:ok, goal} = Goals.create_goal(%{title: "Already ended race", company_id: company.id})
      paused_at = DateTime.utc_now() |> DateTime.truncate(:second)
      run = goal_run!(company, goal, %{status: :paused, paused_at: paused_at})
      run_id = run.id
      user_id = user.id

      with_mock GoalRuns, [:passthrough],
        stop: fn %{id: ^run_id}, %{id: ^user_id} -> {:error, :already_ended} end do
        conn = post(conn, ~p"/runtime-control/stop", %{"return_to" => "/dashboard"})

        assert_called(GoalRuns.stop(:_, :_))
        assert redirected_to(conn) == "/dashboard"

        assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
                 "Runtime stopped. Stopped 0 harness sessions, released 0 active issues, " <>
                   "cancelled 0 runs, and cancelled 0 queued wakes."

        assert Phoenix.Flash.get(conn.assigns.flash, :error) == nil
        assert Companies.get_company!(company.id).status == "paused"
      end
    end
  end
end
