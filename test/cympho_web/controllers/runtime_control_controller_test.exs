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

  describe "company targeting" do
    setup %{conn: conn} do
      {conn, user, _company} = register_and_log_in_user(conn, %{role: "owner"})
      slug = "runtime-#{System.unique_integer([:positive])}"
      {:ok, other} = Companies.create_company(%{name: "Other company", slug: slug})

      {:ok, _} =
        Companies.create_membership(%{user_id: user.id, company_id: other.id, role: "owner"})

      [a, b] = Companies.list_memberships_for_user(user.id) |> Enum.map(& &1.company)
      %{conn: put_session(conn, :company_id, a.id), user: user, a: a, b: b}
    end

    for surface <- [:menu, :settings],
        {label, action, initial, expected, event} <- [
          {"Low power", "low-power", :full, {"active", :low_power}, "company_runtime_low_power"},
          {"Pause company", "pause", :full, {"paused", :standard}, "company_runtime_paused"},
          {"Stop company", "stop", :full, {"paused", :standard}, "company_runtime_stopped"},
          {"Resume agents", "resume", :paused, {"active", :standard}, "company_runtime_resumed"},
          {"Full power", "resume", :low, {"active", :standard}, "company_runtime_resumed"}
        ] do
      test "#{surface}: #{label} works only for the company that rendered it", %{
        conn: conn,
        user: user,
        a: a,
        b: b
      } do
        set_default(user, a)

        for company <- [a, b], do: prepare_power(company, unquote(initial))

        path = "/runtime-control/" <> unquote(action)
        fields = runtime_fields(conn, unquote(surface), path, unquote(label))
        switched = get(conn, ~p"/switch-company/#{b.id}")
        assert get_session(switched, :company_id) == b.id
        before = snapshot([a, b])

        refused = post(switched, path, fields)
        assert snapshot([a, b]) == before
        assert redirected_to(refused) == "/companies"

        accepted = post(conn, path, fields)
        assert redirected_to(accepted) == "/settings/company"
        assert power(a) == unquote(expected)
        assert {[_], 1} = AuditTrail.list_company_events(a.id, event_type: unquote(event))
        assert snapshot([b]) == Map.take(before, [b.id])
      end
    end

    test "stale Stop preserves agents, checkouts, queued wakes and open goals in both companies",
         %{
           conn: conn,
           user: user,
           a: a,
           b: b
         } do
      work = Enum.flat_map([a, b], &active_work(&1, user))
      fields = runtime_fields(conn, :menu, "/runtime-control/stop", "Stop company")
      switched = get(conn, ~p"/switch-company/#{b.id}")
      before = snapshot([a, b])
      records = Enum.map(work, &Repo.reload!/1)

      refused = post(switched, ~p"/runtime-control/stop", fields)
      assert snapshot([a, b]) == before
      for record <- records, do: assert(Repo.reload!(record) == record)
      assert redirected_to(refused) == "/companies"

      main =
        refused
        |> get("/companies")
        |> html_response(200)
        |> Floki.parse_document!()
        |> Floki.find("main")
        |> Floki.text()

      assert main =~ "Nothing changed"
      assert main =~ ~r/reload/i
    end

    test "old, malformed, mismatched and query-only targets cannot change runtime", %{
      conn: conn,
      a: a,
      b: b
    } do
      path = ~p"/runtime-control/low-power"
      before = snapshot([a, b])

      for {url, fields} <- [
            {path, %{}},
            {path, %{"company_id" => ""}},
            {path, %{"company_id" => "not-a-company"}},
            {path, %{"company_id" => [a.id]}},
            {path, %{"company_id" => b.id}},
            {"#{path}?company_id=#{a.id}", %{}}
          ] do
        refused = post(conn, url, Map.put(fields, "return_to", "/dashboard"))
        assert snapshot([a, b]) == before
        assert redirected_to(refused) == "/companies"
        assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "Nothing changed"
      end
    end

    test "an unparsed text body naming the selected company is refused", %{
      conn: conn,
      b: b,
      a: a
    } do
      switched = get(conn, ~p"/switch-company/#{b.id}")
      before = snapshot([a, b])

      refused =
        switched
        |> recycle()
        |> put_req_header("content-type", "text/plain")
        |> post("/runtime-control/low-power?company_id=#{b.id}", "company_id=#{b.id}")

      assert snapshot([a, b]) == before
      assert redirected_to(refused) == "/companies"
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "Nothing changed"
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ ~r/reload/i
    end

    test "revoking the displayed membership cannot redirect its action to another company", %{
      conn: conn,
      user: user,
      a: a,
      b: b
    } do
      fields = runtime_fields(conn, :settings, "/runtime-control/pause", "Pause company")
      revoke_membership(user, a)
      before = snapshot([a, b])

      refused = post(conn, ~p"/runtime-control/pause", fields)
      assert snapshot([a, b]) == before
      assert redirected_to(refused) == "/companies"
      assert get_session(refused, :company_id) == nil
    end

    test "losing all memberships sends a stale form to onboarding without changing runtime", %{
      conn: conn,
      user: user,
      a: a,
      b: b
    } do
      fields = runtime_fields(conn, :settings, "/runtime-control/pause", "Pause company")
      for company <- [a, b], do: revoke_membership(user, company)
      before = snapshot([a, b])

      refused = post(conn, ~p"/runtime-control/pause", fields)
      assert snapshot([a, b]) == before
      assert get_session(refused, :company_id) == nil
      assert redirected_to(refused) == "/onboarding"
    end

    test "losing the saved default during the request cannot retarget an older form", %{
      conn: conn,
      user: user,
      a: a,
      b: b
    } do
      set_default(user, b)
      fields = runtime_fields(conn, :settings, "/runtime-control/low-power", "Low power")
      assert fields["company_id"] == a.id
      conn = delete_session(conn, :company_id)
      before = snapshot([a, b])

      with_mock Companies, [:passthrough],
        list_memberships_for_user: fn id ->
          rows = :meck.passthrough([id])

          if id == user.id and Enum.any?(rows, &(&1.company_id == b.id)) do
            revoke_membership(user, b)
          end

          rows
        end do
        refused = post(conn, ~p"/runtime-control/low-power", fields)
        assert Enum.any?(refused.assigns.user_companies, &(&1.id == b.id))
        assert is_nil(Companies.get_membership(user.id, b.id))
        assert snapshot([a, b]) == before
        assert redirected_to(refused) == "/companies"
      end
    end

    for surface <- [:menu, :settings] do
      test "#{surface} uses the saved second membership without a selection", %{
        conn: conn,
        user: user,
        a: a,
        b: b
      } do
        set_default(user, b)
        conn = delete_session(conn, :company_id)
        fields = runtime_fields(conn, unquote(surface), "/runtime-control/low-power", "Low power")
        before = snapshot([a])

        accepted = post(conn, ~p"/runtime-control/low-power", fields)
        assert snapshot([a]) == before
        assert power(b) == {"active", :low_power}
        assert redirected_to(accepted) == "/settings/company"

        before = snapshot([a, b])
        refused = post(conn, ~p"/runtime-control/low-power", %{"company_id" => a.id})
        assert snapshot([a, b]) == before
        assert redirected_to(refused) == "/companies"
      end
    end

    test "a valid selection wins over both the saved default and first membership", %{
      conn: conn,
      user: user,
      a: a,
      b: b
    } do
      set_default(user, a)
      switched = get(conn, ~p"/switch-company/#{b.id}")
      fields = runtime_fields(switched, :menu, "/runtime-control/pause", "Pause company")
      before = snapshot([a])
      post(switched, ~p"/runtime-control/pause", fields)
      assert power(b) == {"paused", :standard}
      assert snapshot([a]) == before
    end

    test "without a selection or default only the first membership can be confirmed", %{
      conn: conn,
      a: a,
      b: b
    } do
      conn = delete_session(conn, :company_id)
      before = snapshot([a, b])
      refused = post(conn, ~p"/runtime-control/pause", %{"company_id" => b.id})
      assert snapshot([a, b]) == before
      assert redirected_to(refused) == "/companies"

      post(conn, ~p"/runtime-control/pause", %{"company_id" => a.id})
      assert power(a) == {"paused", :standard}
      assert snapshot([b]) == Map.take(before, [b.id])
    end

    test "an inaccessible saved default falls back to the first membership", %{
      conn: conn,
      user: user,
      a: a,
      b: b
    } do
      set_default(user, b)
      revoke_membership(user, b)
      conn = delete_session(conn, :company_id)
      before = snapshot([b])
      post(conn, ~p"/runtime-control/pause", %{"company_id" => a.id})
      assert power(a) == {"paused", :standard}
      assert snapshot([b]) == before
    end
  end

  defp revoke_membership(user, company) do
    email = "peer-#{System.unique_integer([:positive])}@example.com"
    {:ok, peer} = Cympho.Users.create_user(%{name: "Peer owner", email: email})

    {:ok, _} =
      Companies.create_membership(%{user_id: peer.id, company_id: company.id, role: "owner"})

    membership = Companies.get_membership(user.id, company.id)
    {:ok, _} = Companies.delete_membership_for_actor(peer.id, company.id, membership.id)
  end

  defp set_default(user, company) do
    user |> Ecto.Changeset.change(company_id: company.id) |> Repo.update!()
  end

  defp prepare_power(_company, :full), do: :ok
  defp prepare_power(company, :paused), do: {:ok, _} = Companies.pause_company(company)
  defp prepare_power(company, :low), do: {:ok, _} = Companies.enter_low_power_mode(company)

  defp runtime_fields(conn, surface, path, label) do
    doc = conn |> get(~p"/settings/company") |> html_response(200) |> Floki.parse_document!()
    scope = if surface == :menu, do: ".menu-runtime", else: "section[aria-labelledby=po-t]"
    [form] = Floki.find(doc, ~s(#{scope} form[method=post][action="#{path}"]))
    assert Floki.text(form) =~ label

    Map.new(Floki.find(form, "input[type=hidden]"), fn input ->
      [name] = Floki.attribute(input, "name")
      [value] = Floki.attribute(input, "value")
      {name, value}
    end)
  end

  defp power(company) do
    current = Repo.reload!(company)
    {current.status, Companies.runtime_mode(current)}
  end

  defp snapshot(companies) do
    Map.new(companies, fn company ->
      {_, count} = AuditTrail.list_company_events(company.id)
      {company.id, %{power: power(company), audits: count}}
    end)
  end

  defp active_work(company, user) do
    membership = Companies.get_membership(user.id, company.id)

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Worker",
        role: :engineer,
        status: :running
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, goal} = Goals.create_goal(%{title: "Open mission", company_id: company.id})
    active = goal_task!(company, goal, assignee_id: agent.id, started_at: now)
    run = agent_run!(agent, active, status: "running", completed_at: nil, last_heartbeat_at: now)
    {:ok, active} = Issues.bind_checkout_run(active.id, agent.id, run.id)
    queued = goal_task!(company, goal, assignee_id: agent.id)
    {:ok, wake} = Wakes.do_wake_agent(agent.id, queued.id, "manual_dispatch", "system", nil, %{})
    [membership, agent, active, run, queued, wake, goal_run!(company, goal)]
  end

  defp runtime_params(company, return_to) do
    %{"company_id" => company.id, "return_to" => return_to}
  end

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

    conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/kanban"))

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

    conn = post(conn, ~p"/runtime-control/pause", runtime_params(company, "/operations"))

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

    conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/operations"))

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

    conn = post(conn, ~p"/runtime-control/low-power", runtime_params(company, "/dashboard"))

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

    conn = post(conn, ~p"/runtime-control/pause", runtime_params(company, "/kanban"))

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
      post(
        member_conn,
        ~p"/runtime-control/low-power",
        runtime_params(member_company, "/dashboard")
      )

    assert redirected_to(member_conn) == "/dashboard"
    assert Companies.low_power?(Companies.get_company!(member_company.id))

    {viewer_conn, _user, viewer_company} =
      register_and_log_in_user(build_conn(), %{role: "viewer", is_board_member: true})

    viewer_conn =
      post(
        viewer_conn,
        ~p"/runtime-control/low-power",
        runtime_params(viewer_company, "/dashboard")
      )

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

    conn = post(conn, ~p"/runtime-control/resume", runtime_params(company, "/operations"))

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

        conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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
        conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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

      conn = post(conn, ~p"/runtime-control/pause", runtime_params(company, "/dashboard"))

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

      conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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

      conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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
        conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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
        conn = post(conn, ~p"/runtime-control/stop", runtime_params(company, "/dashboard"))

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
