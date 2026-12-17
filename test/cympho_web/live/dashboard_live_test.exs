defmodule CymphoWeb.DashboardLiveTest do
  use CymphoWeb.LiveCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Cympho.AgentActions
  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Comments
  alias Cympho.Companies
  alias Cympho.Dashboard
  alias Cympho.Finances.BudgetIncident
  alias Cympho.Finances.BudgetPolicy
  alias Cympho.Finances.TokenUsage
  alias Cympho.Goals
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.OwnerAttention
  alias Cympho.Projects
  alias Cympho.R3Fixtures
  alias Cympho.Repo
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake
  alias CymphoWeb.ConnCase

  defp create_agent(attrs), do: Agents.create_agent(scoped_attrs(attrs))
  defp create_issue(attrs), do: Issues.create_issue(scoped_attrs(attrs))

  defp element_attrs(html, selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> case do
      [{_tag, attrs, _children} | _rest] -> Map.new(attrs)
      [] -> %{}
    end
  end

  defp element_text(html, selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> Floki.text()
  end

  describe "Dashboard page" do
    test "root route redirects to dashboard", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/")

      # r3: the page is called Home (N3); the Advanced panels stay below it.
      assert html =~ "<title data-suffix=\" · Cympho\">Home · Cympho</title>"
      assert html =~ "Active Agents"
    end

    test "a run_status broadcast keeps the dashboard alive", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard")

      # Regression: the dashboard subscribes to company runs but had no clause
      # for the %Phoenix.Socket.Broadcast{event: "run_status"} struct and no
      # catch-all, so any run start/fail crashed it.
      payload = %{
        event_type: :run_failed,
        resource_id: Ecto.UUID.generate(),
        issue_id: Ecto.UUID.generate(),
        agent_id: Ecto.UUID.generate(),
        status: "failed",
        adapter: "claude_code",
        timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      CymphoWeb.Endpoint.broadcast("company:#{current_company_id()}:runs", "run_status", payload)

      assert render(view) =~ "Active Agents"
    end

    # r3: the Simple glance (prompt bar and the Active / Waiting / Agents tiles)
    # and its Simple Needs-you cards are replaced by the r3 Home (plan §0.2):
    # one H1, the Next step, Needs you, Last 24 hours.
    test "renders the r3 Home", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard")
      main = main_doc(view)

      assert [{"div", _, _}] = Floki.find(main, "div.frame[data-page='home']")
      assert text(main, "h1") == "Home"
      assert [_] = Floki.find(main, "section.next")
      assert text(main, "section[aria-labelledby='day-t'] h2") == "Last 24 hours"
      assert length(Floki.find(main, ".pw")) == 1
    end

    test "Home's decisions match OwnerAttention.unresolved_count (nav parity)", %{
      conn: conn
    } do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      # Blocked work is human-action membership for every owner — creates OA
      # items without forcing a next_actions card collapse edge case alone.
      {:ok, _blocked} =
        create_issue(%{
          title: "Owner must decide",
          status: :blocked,
          company_id: company.id,
          assignee_user_id: user.id
        })

      {:ok, _approval} =
        Cympho.BoardApprovals.create_board_approval(%{
          title: "Approve hire for count parity",
          category: "agent_hire",
          company_id: company.id
        })

      oa_count = Cympho.OwnerAttention.unresolved_count(company.id, user)
      assert oa_count >= 2

      expected = min(99, oa_count)

      {:ok, view, html} = live(conn, "/dashboard")

      # r3: the Waiting tile is gone; Home lists the same decisions the nav badge
      # counts, the first as the Next step and the rest as Needs-you rows.
      main = main_doc(view)
      decisions = 1 + length(Floki.find(main, "section[aria-labelledby='ny-t'] li.row"))
      assert decisions == expected

      badge =
        html
        |> Floki.parse_document!()
        |> Floki.find("[data-testid='nav-badge-inbox']")
        |> Floki.text()
        |> String.trim()

      assert badge == Integer.to_string(expected)
    end

    test "the Simple view never deep-links advanced-only /operations#*", %{
      conn: conn
    } do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, agent} =
        create_agent(%{
          name: "Fail Agent",
          role: :engineer,
          status: :idle,
          adapter: :codex,
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Failed run issue",
          status: :todo,
          company_id: company.id,
          assignee_id: agent.id
        })

      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: issue.id,
        status: "failed",
        adapter: "codex",
        error_reason: "OPENAI_API_KEY not set"
      })

      {:ok, view, html} = live(conn, "/dashboard")

      # Advanced still deep-links the ops console.
      assert html =~ ~s(href="/operations#runtime-failures")

      # r3: the Simple view is the r3 Home (the Simple cards are gone). Its links
      # land on owner-visible routes — never /operations#*, which is advanced-only.
      simple_hrefs =
        view
        |> main_doc()
        |> Floki.filter_out(".ui-advanced-only")
        |> Floki.find("a[href]")
        |> hrefs()

      assert simple_hrefs != []

      for href <- simple_hrefs do
        refute String.starts_with?(href, "/operations"),
               "Simple Home must not target advanced-only ops: #{href}"
      end

      # The failed run is the Next step, opened on its task.
      assert "/issues/#{issue.id}?from=/" in simple_hrefs
    end

    test "Needs you surfaces stuck in_progress work even with zero blocked or failures", %{
      conn: conn,
      current_company: company
    } do
      {:ok, agent} =
        create_agent(%{
          name: "Stuck Engineer",
          role: :engineer,
          status: :idle,
          url_key: "stuck-eng"
        })

      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, issue} =
        create_issue(%{
          title: "Swarm task never finished",
          description: "in progress past threshold",
          status: :in_progress,
          assignee_id: agent.id,
          checked_out_at: stale_at
        })

      # Confirm patrol sees the stall and there are no blocked/failure signals.
      patrol = Dashboard.patrol_summary(company.id)
      assert patrol.stuck_count > 0
      assert patrol.blocked_count == 0

      {:ok, view, html} = live(conn, "/dashboard")

      assert html =~ "Swarm task never finished"
      assert html =~ ~s(href="/issues/#{issue.id}")
      refute html =~ "Nothing needs you. The team is working."
      # Dual-mode copy: advanced keeps patrol vocabulary; simple stays plain.
      assert html =~ "patrol thresholds"
      # r3: the Simple words are the Next step's (the stall is the first problem).
      main = main_doc(view)
      assert text(main, ".next .paper .nt") == "Check on #{issue.identifier}"
      assert text(main, ".next .paper .obj") =~ "Work stalled"
      refute text(main, ".next") =~ "patrol"
    end

    test "app shell exposes clear desktop and mobile mode controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      document = Floki.parse_document!(html)

      # r3: the one Simple/Advanced control is the account row's segment (n2);
      # the old phone header toggle went with the phone header (D10).
      assert Floki.find(document, "[data-ui-mode-toggle]") == []
      assert Floki.find(document, "[data-sidebar-ui-mode-switch]") != []
      assert length(Floki.find(document, "[data-ui-mode-option]")) == 2
      assert Floki.text(Floki.find(document, "[data-sidebar-ui-mode-switch]")) =~ "Simple"
      assert Floki.text(Floki.find(document, "[data-sidebar-ui-mode-switch]")) =~ "Advanced"

      assert html =~ ~s(aria-describedby="interface-mode-help")
      assert html =~ "Simple shows guided essentials"
      assert html =~ "Advanced shows full controls and diagnostics"
      [mode_status] = Floki.find(document, "[data-ui-mode-status]")
      assert Floki.attribute(mode_status, "aria-live") == ["polite"]
      assert Floki.attribute(mode_status, "aria-atomic") == ["true"]
      assert Floki.find(document, "aside.rail #interface-mode-help") == []
      assert Floki.find(document, "header [data-ui-mode-status]") == []
    end

    test "client mode control announces the action and resulting mode" do
      source = File.read!(Path.join([File.cwd!(), "assets/js/app.js"]))

      assert source =~ ~s|toggle.setAttribute("aria-label", `Switch to ${nextLabel} view`)|
      assert source =~ ~s|status.textContent = `${activeLabel} view enabled`|
    end

    test "renders dashboard with metric cards", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Active Agents"
      assert html =~ "Agents"
      assert html =~ "Closed 7d"
      assert html =~ "Runtime capacity"
      assert html =~ "Autonomy readiness"
      assert html =~ "Runtime"
      assert html =~ "Agent guides"
      assert html =~ "Autonomous operating readiness"
      refute html =~ "Paperclip operating parity"
      refute html =~ "Paperclip"
      refute html =~ "Parity"
      refute html =~ "parity"
      assert html =~ "operating primitives"
      assert html =~ "Mission links"
      assert html =~ "Cost guardrails"
      assert html =~ "Extension surface"

      # Readiness renders one card per concern: the org, runtime, and agent
      # guide primitives restated their signal card's summary verbatim.
      refute html =~ "Org hierarchy"
      refute html =~ "Wake loop"
      refute html =~ "Issue memory"

      readiness = element_text(html, "[data-testid='autonomy-readiness']")

      assert readiness =~ "Create mission"
      assert readiness =~ "Create budget"
      assert html =~ ~s(href="/budgets/new")
    end

    test "owner sees global runtime controls in the app shell" do
      conn = authenticated_conn(%{role: "owner", is_board_member: true})
      {:ok, view, html} = live(conn, "/dashboard")

      assert html =~ ~s(data-testid="runtime-controls")
      assert has_element?(view, "summary[aria-label='Company controls']")
      assert html =~ ~s(data-testid="runtime-status-trigger")
      # r3: the power line shows the company state; that agents are off on this
      # server is the first line of the company switch's menu (D1).
      assert html =~ ~s(title="Runtime: Full power")
      assert html =~ "Agents are switched off on this server"
      assert html =~ "Pause"
      assert html =~ "Stop"
      assert html =~ ~s(action="/runtime-control/pause")
      assert html =~ ~s(action="/runtime-control/stop")
      assert html =~ ~s(data-runtime-menu-close)
      refute html =~ ~s(data-testid="desktop-runtime-topbar")
      # r3: the n2 rail and phone top bar replace the drawer sidebar (D10).
      assert html =~ ~s(aria-label="Company and navigation")
      assert html =~ ~s(aria-label="Company and quick actions")
      refute html =~ ~s(id="sidebar")
    end

    test "members and viewers cannot see or forge dashboard company controls" do
      for role <- ["member", "viewer"] do
        conn = authenticated_conn(%{role: role, is_board_member: false})
        company = current_company()

        {:ok, view, _html} = live(conn, "/dashboard")

        refute has_element?(view, "summary[aria-label='Company controls']")

        render_click(view, "low_power_company")
        reloaded = Companies.get_company!(company.id)
        refute Companies.low_power?(reloaded)

        render_click(view, "pause_company")
        assert Companies.get_company!(company.id).status == "active"

        {:ok, _paused} =
          Companies.execute_company_update(reloaded, %{
            status: "paused",
            paused_at: DateTime.utc_now() |> DateTime.truncate(:second),
            paused_reason: "authorization test setup"
          })

        render_click(view, "resume_company")
        assert Companies.get_company!(company.id).status == "paused"
      end
    end

    test "paused company shell topbar offers resume instead of pause" do
      conn = authenticated_conn(%{role: "owner", is_board_member: true})

      {:ok, _company} =
        Companies.execute_company_update(current_company(), %{
          status: "paused",
          paused_at: DateTime.utc_now() |> DateTime.truncate(:second),
          paused_reason: "maintenance"
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      # r3: company state in the power line, the server fact in the menu (D1).
      assert html =~ ~s(title="Runtime: Paused")
      assert html =~ "Agents are switched off on this server"
      assert html =~ "Resume"
      assert html =~ ~s(action="/runtime-control/resume")
      refute html =~ ~s(action="/runtime-control/pause")
    end

    test "low power company shell topbar offers full power instead of low power" do
      conn = authenticated_conn(%{role: "owner", is_board_member: true})
      {:ok, _company} = Companies.enter_low_power_mode(current_company(), "after hours")

      {:ok, _view, html} = live(conn, "/dashboard")

      # r3: company state in the power line, the server fact in the menu (D1).
      assert html =~ ~s(title="Runtime: Low power")
      assert html =~ "Agents are switched off on this server"
      assert html =~ "Full power"
      assert html =~ ~s(action="/runtime-control/resume")
      refute html =~ ~s(action="/runtime-control/low-power")
    end

    test "renders spend posture and budget next action", %{
      conn: conn,
      current_company: company
    } do
      %BudgetPolicy{}
      |> BudgetPolicy.changeset(%{
        company_id: company.id,
        scope: "company",
        period: "monthly",
        budget_limit_usd: Decimal.new("100.00"),
        warning_threshold_pct: Decimal.new("80.0")
      })
      |> Repo.insert!()

      Repo.insert!(%Run{
        company_id: company.id,
        status: "completed",
        adapter: "codex",
        cost_usd: Decimal.new("85.00"),
        input_tokens: 100,
        output_tokens: 50,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "30d cost"
      assert html =~ "$85.00"
      assert html =~ "Watch spend"
      assert html =~ "Budget spend needs review"
      assert html =~ "Review budget"
      assert html =~ ~s(href="/budgets")
    end

    test "warns when dashboard spend has unpriced token usage", %{
      conn: conn,
      current_company: company
    } do
      Repo.insert!(%Run{
        company_id: company.id,
        status: "completed",
        adapter: "codex",
        cost_usd: Decimal.new("0.00"),
        input_tokens: 1_000_000,
        output_tokens: 500_000,
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "+ unpriced"
      assert html =~ "Pricing missing for token usage"
      assert html =~ ~s(href="/costs")
    end

    test "renders goal alignment coverage and next action", %{
      conn: conn,
      current_company: company
    } do
      {:ok, project} =
        Projects.create_project(%{
          name: "Dashboard Strategy Project",
          prefix: "DSP",
          company_id: company.id
        })

      {:ok, mission} =
        Goals.create_goal(%{
          title: "Dashboard Mission",
          company_id: company.id,
          project_id: project.id,
          goal_type: :mission
        })

      {:ok, _aligned} =
        Issues.create_issue(%{
          title: "Aligned dashboard work",
          company_id: company.id,
          project_id: project.id,
          goal_id: mission.id,
          status: :todo
        })

      {:ok, _floating} =
        Issues.create_issue(%{
          title: "Floating dashboard work",
          company_id: company.id,
          status: :todo,
          priority: :critical
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Goal links"
      assert html =~ "50"
      assert html =~ "1 floating"
      assert html =~ "Some work has no goal"
      assert html =~ ~s(href="/goals")
    end

    test "shows runtime capacity pressure from local CLI slots", %{conn: conn} do
      {:ok, _agent} =
        create_agent(%{
          name: "Fanout Agent",
          role: :engineer,
          adapter: :codex,
          status: :idle,
          max_concurrent_jobs: 6
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "High pressure"
      assert html =~ "running now"
      assert html =~ "Runtime capacity"
    end

    test "renders all computed next actions", %{conn: conn} do
      {:ok, _} = create_issue(%{title: "Blocked work", status: :blocked})

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Needs you"
      assert html =~ "Needs setup"
      assert html =~ "Review mode is on"
      assert html =~ "Nothing runs or spends money — it is safe to inspect and edit the company."
      assert html =~ "Go live when ready"
      assert html =~ ~s(href="/operations#runtime-launch-checklist")
      assert html =~ "Later"
      assert html =~ "blocked issue"
      assert html =~ "Review blockers"
      assert html =~ ~s(href="/kanban")
    end

    test "renders owner execution health from operations signals", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, agent} =
        create_agent(%{
          name: "Dashboard Runtime Agent",
          role: :engineer,
          status: :idle,
          adapter: :codex,
          max_concurrent_jobs: 6,
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Needs owner brief",
          description: "Prepare the CEO-facing update.",
          status: :in_review,
          priority: :high,
          company_id: company.id,
          assignee_id: agent.id
        })

      {:ok, wake} =
        Wakes.do_wake_agent(agent.id, issue.id, "manual_dispatch", "system", "test", %{
          "source" => "review_nudge",
          "nudge_group_key" => "owner:#{issue.id}:#{agent.id}",
          "blocker_keys" => ["ceo_owner_update"],
          "blocker_labels" => ["CEO owner update"],
          "summary" => "Ask the CEO agent to leave an owner-ready update."
        })

      stale_time =
        DateTime.utc_now()
        |> DateTime.add(-3600, :second)
        |> DateTime.truncate(:second)

      Repo.update_all(from(w in AgentWake, where: w.id == ^wake.id),
        set: [inserted_at: stale_time]
      )

      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: agent.id,
        issue_id: issue.id,
        status: "failed",
        adapter: "codex",
        error_reason: "OPENAI_API_KEY not set",
        log_excerpt: "missing OPENAI_API_KEY"
      })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Execution health"
      assert html =~ "Owner morning brief"
      assert html =~ "Review nudges"
      assert html =~ "Stale nudges"
      assert html =~ "CTO review"
      assert html =~ "Owner updates"
      assert html =~ "Runtime failures"
      assert html =~ "CLI pressure"
      assert html =~ ~s(href="/operations#review-nudges")
      assert html =~ ~s(href="/operations#runtime-failures")
      assert html =~ ~s(href="/operations#runtime-capacity")
    end

    test "promotes CEO owner signoff decisions on dashboard", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, issue, _ceo} =
        create_dashboard_owner_signoff(company, "Owner signs off from dashboard")

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Needs you"
      # r3: the sign-off is the Next step, a review the owner accepts or sends
      # back (plan P1); the old "Owner decision" card badge went with the card.
      assert text(Floki.parse_document!(html), ".next .paper .eyebrow") =~ "Review"
      assert html =~ "CEO owner update needs decision"
      assert html =~ "1 CEO owner update is ready for acceptance or revision."
      assert html =~ "Review signoff"
      assert html =~ ~s(href="/operations#owner-signoff-queue")
      assert html =~ "Owner updates"
      assert html =~ "Awaiting acceptance"
      assert html =~ ~s(data-testid="dashboard-owner-signoff-actions")
      assert html =~ "Owner signs off from dashboard"
      assert html =~ "Accept and close"
      assert html =~ "Request revision"

      assert Issues.get_issue!(issue.id).status == :blocked
    end

    test "a question on the sign-off task comes before the sign-off", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, issue, ceo} =
        create_dashboard_owner_signoff(company, "Owner answers before signing off")

      {:ok, question} =
        Cympho.IssueThreadInteractions.create_interaction(%{
          issue_id: issue.id,
          kind: :ask_user_questions,
          payload: %{"questions" => [%{"question" => "Ship it this week?"}]},
          created_by_agent_id: ceo.id
        })

      {:ok, _view, html} = live(conn, "/dashboard")
      doc = Floki.parse_document!(html)

      assert [_] = Floki.find(doc, ".next form#ns-answer[phx-submit='respond_questions']")
      assert Floki.attribute(doc, ".next #ns-answer input[name='_id']", "value") == [question.id]
      assert text(doc, ".next #ns-q") == "Ship it this week?"
      assert Floki.find(doc, ".next [phx-click='accept_owner_verification']") == []
    end

    test "accepts CEO owner signoff from dashboard", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, issue, _ceo} =
        create_dashboard_owner_signoff(company, "Owner accepts from dashboard")

      {:ok, view, html} = live(conn, "/dashboard")

      assert html =~ "Accept and close"

      html =
        view
        |> element(
          "button[phx-click='accept_owner_verification'][phx-value-issue-id='#{issue.id}']",
          "Accept and close"
        )
        |> render_click()

      refute html =~ "CEO owner update needs decision"
      refute html =~ "Accept and close"
      # r3: the decision is gone from the Next step and Needs you; the task now
      # shows where finished work is listed (Last 24 hours).
      doc = Floki.parse_fragment!(html)
      refute text(doc, ".next") =~ "Owner accepts from dashboard"
      refute text(doc, "section[aria-labelledby='ny-t']") =~ "Owner accepts from dashboard"
      assert text(doc, "section[aria-labelledby='day-t'] .fin") =~ "Owner accepts from dashboard"

      updated = Issues.get_issue!(issue.id)
      assert updated.status == :done
      assert is_nil(updated.assignee_id)
    end

    test "requests CEO owner revision from dashboard", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, issue, ceo} =
        create_dashboard_owner_signoff(company, "Owner requests revision from dashboard")

      {:ok, view, html} = live(conn, "/dashboard")

      assert html =~ "Request revision"

      html =
        view
        |> element(
          "button[phx-click='request_owner_revision'][phx-value-issue-id='#{issue.id}']",
          "Request revision"
        )
        |> render_click()

      assert html =~ "Review mode is on"
      assert html =~ "Owner requests revision from dashboard"

      updated = Issues.get_issue!(issue.id)
      assert updated.status == :todo
      assert updated.assignee_id == ceo.id
      assert Issues.dispatch_pinned?(updated)
    end

    test "does not mix owner signoff action with a separate draft CEO candidate", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, _signoff_issue, ceo} =
        create_dashboard_owner_signoff(company, "Owner signoff stays primary")

      {:ok, _candidate} =
        create_issue(%{
          title: "Dashboard hidden draft candidate",
          description: """
          Context: signup activation drops after project creation.
          Constraints / risks: must not slow first project creation.
          CEO first output ([owner_update], [handoff], or [blocked]): handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          status: :todo,
          priority: :critical,
          company_id: company.id,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      lane_text =
        html
        |> Floki.parse_document!()
        |> Floki.find("[data-testid='dashboard-ceo-command-lane']")
        |> Floki.text()

      assert lane_text =~ "Owner signoff"
      assert lane_text =~ "Review owner signoff"
      refute lane_text =~ "Dashboard hidden draft candidate"
      refute lane_text =~ "Focused command"
    end

    test "renders autonomy patrol candidates and supervisor wake pressure", %{conn: conn} do
      {:ok, cto} =
        create_agent(%{
          name: "Patrol CTO",
          role: :cto,
          status: :idle
        })

      {:ok, engineer} =
        create_agent(%{
          name: "Patrol Engineer",
          role: :engineer,
          status: :idle,
          parent_id: cto.id
        })

      stale_time =
        DateTime.utc_now()
        |> DateTime.add(-3 * 3600, :second)
        |> DateTime.truncate(:second)

      {:ok, issue} =
        create_issue(%{
          title: "Silent checkout",
          description: "This issue stopped moving.",
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_time
        })

      Repo.update_all(from(i in Cympho.Issues.Issue, where: i.id == ^issue.id),
        set: [updated_at: stale_time, checked_out_at: stale_time]
      )

      {:ok, _wake} = Wakes.wake_for_stalled_issue(cto.id, issue.id, %{})

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Stuck work"
      assert html =~ "Intervention ready"
      assert html =~ "1 stalled issue needs supervisor intervention."
      assert html =~ "1 supervisor wake already queued."
      assert html =~ "Silent checkout"
      assert html =~ "Wake CTO: Patrol CTO"
    end

    test "points pre-runtime review nudges at launch instead of evidence follow-up", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, agent} =
        create_agent(%{
          name: "Dashboard CEO",
          role: :ceo,
          status: :idle,
          adapter: :claude_code,
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Define the operating issue",
          description: "Capture the first CEO-owned issue.",
          status: :todo,
          priority: :high,
          company_id: company.id,
          assignee_id: agent.id
        })

      {:ok, wake} =
        Wakes.do_wake_agent(agent.id, issue.id, "manual_dispatch", "system", "test", %{
          "source" => "review_nudge",
          "nudge_group_key" => "owner:#{issue.id}:#{agent.id}",
          "blocker_keys" => ["runtime_verification", "agent_note", "work_product"],
          "blocker_labels" => ["Runtime verification", "Agent note", "Work product"],
          "summary" => "Ask for evidence after runtime starts."
        })

      stale_time =
        DateTime.utc_now()
        |> DateTime.add(-3600, :second)
        |> DateTime.truncate(:second)

      Repo.update_all(from(w in AgentWake, where: w.id == ^wake.id),
        set: [inserted_at: stale_time]
      )

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Runtime launch is waiting"
      assert html =~ "Open launch checklist"
      assert html =~ "Launch nudges"
      assert html =~ "Launch waits"
      assert html =~ "Runtime not started"
      assert html =~ ~s(href="/operations#runtime-launch-checklist")
      refute html =~ "Review nudges are stale"
    end

    test "surfaces CEO outcome attention in next actions", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, ceo} =
        create_agent(%{
          name: "Dashboard Outcome CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"},
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "CEO outcome needs owner follow-up",
          description: "CEO turn failed before the owner signal landed.",
          status: :todo,
          priority: :critical,
          company_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      Repo.insert!(%Run{
        company_id: company.id,
        agent_id: ceo.id,
        issue_id: issue.id,
        status: "failed",
        adapter: "process",
        error_reason: "provider timeout"
      })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "CEO outcomes need attention"
      assert html =~ "1 CEO outcome needs owner follow-up after failed or silent turns."
      assert html =~ "Open CEO monitor"
      assert html =~ ~s(href="/operations#ceo-outcome-monitor")
    end

    test "surfaces launch-ready executive overview on dashboard", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, ceo} =
        create_agent(%{
          name: "Dashboard Launch CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"},
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Dashboard CEO launch packet",
          description: """
          Context: signup activation drops after project creation.
          Constraints / risks: must not slow first project creation.
          Definition of done: CEO creates a plan or handoff with acceptance criteria.
          CEO first output ([owner_update] or [handoff]): handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          status: :todo,
          priority: :high,
          company_id: company.id,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ ~s(data-testid="dashboard-ceo-command-lane")
      assert html =~ "Executive Overview"
      assert html =~ "Ready to launch"
      assert html =~ "First useful CEO result"
      assert html =~ "Dashboard CEO launch packet"
      assert html =~ "Owner brief 6/6"
      assert html =~ "Ready for CEO launch"
      assert html =~ "Run focused CEO issue"
      assert html =~ "Focused command"
      assert html =~ "Copy command"
      assert html =~ ~s(data-testid="dashboard-ceo-focused-command")
      assert html =~ ~s(href="/operations#runtime-launch-checklist")
      assert html =~ ~s(href="/operations#ceo-flow-verifier")
      assert html =~ ~s(href="/issues/#{issue.id}")

      command_attrs =
        element_attrs(
          html,
          "#dashboard-ceo-focused-command button[data-copy-label='Copy command']"
        )

      assert command_attrs["data-copy-text"] =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      assert command_attrs["data-copy-text"] =~ "mise exec -- mix phx.server"
    end

    test "does not expose dashboard focused command before owner brief is ready", %{conn: conn} do
      {conn, user, company} = ConnCase.register_and_log_in_user(conn)
      conn = live_session_conn(conn, user, company)

      {:ok, ceo} =
        create_agent(%{
          name: "Dashboard Draft CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"},
          company_id: company.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Dashboard CEO draft launch packet",
          description: """
          Context: signup activation drops after project creation.
          Constraints / risks: must not slow first project creation.
          CEO first output ([owner_update], [handoff], or [blocked]): handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          status: :todo,
          priority: :high,
          company_id: company.id,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ ~s(data-testid="dashboard-ceo-command-lane")
      assert html =~ "Dashboard CEO draft launch packet"
      assert html =~ "Owner brief 5/6"
      assert html =~ "Needs one more pass"
      assert html =~ ~s(href="/issues/#{issue.id}")
      refute html =~ ~s(data-testid="dashboard-ceo-focused-command")
      refute html =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
    end

    test "shows agent count from database", %{conn: conn} do
      {:ok, _} =
        create_agent(%{
          name: "Test Agent",
          role: :engineer,
          status: :idle,
          url_key: "test1"
        })

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Test Agent"
    end

    test "shows issue status breakdown", %{conn: conn} do
      {:ok, _} = create_issue(%{title: "Dash Issue", description: "d", status: :backlog})

      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Issues by Status"
    end

    test "shows bottleneck section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Bottlenecks"
    end

    test "shows throughput chart section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Issue Throughput"
    end

    test "shows agent status breakdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Agents by Status"
    end

    test "shows routine health section", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/dashboard")

      assert html =~ "Routine Health"
    end
  end

  describe "r3 Home" do
    setup do
      nw = R3Fixtures.northwind!()
      %{nw: nw, conn: live_session_conn(Phoenix.ConnTest.build_conn(), nw.user, nw.company)}
    end

    test "the Next step is the problem first: Resume Mira", %{conn: conn, nw: nw} do
      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, "h1") == "Home"
      assert text(main, ".next .paper .nt") == "Resume Mira"
      assert text(main, ".next .paper .eyebrow") =~ "Problem"
      assert text(main, ".next .paper .obj") =~ "Mira stopped after 3 failed attempts"
      assert length(Floki.find(main, ".next figure.rb .rb-bar")) == 3

      foot = text(main, ".next .paper .pf")
      assert foot =~ "NW-10"
      assert foot =~ "$3.68"

      assert [primary] = Floki.find(main, ".pw")
      assert Floki.text(primary) =~ "Resume Mira"
      assert Floki.attribute(primary, "phx-click") == ["resume_agent"]
      assert Floki.attribute(primary, "phx-value-id") == [nw.agents["Mira"].id]

      ink = text(main, ".next .ink")
      assert ink =~ "After you resume"
      assert ink =~ "Mira can take new work."
      assert ink =~ "NW-10 stays unassigned until someone retries it."

      assert Floki.attribute(Floki.find(main, ".next .ink a.pd"), "href") == [
               "/issues/#{nw.issues["NW-10"].id}?from=/"
             ]
    end

    test "Needs you lists the other decisions in the owner's order", %{conn: conn, nw: nw} do
      {:ok, view, _html} = live(conn, "/")
      rows = Floki.find(main_doc(view), "section[aria-labelledby='ny-t'] li.row")

      assert Enum.map(rows, &text(&1, ".rt")) == [
               "Answer Ravi's question",
               "Answer Priya's question",
               "Review Ravi's work",
               "Hire a QA engineer"
             ]

      assert Enum.map(rows, &text(&1, "a.go")) == ["Answer", "Answer", "Review", "Open vote"]

      assert Enum.flat_map(rows, &Floki.attribute(Floki.find(&1, "a.go"), "href")) == [
               "/issues/#{nw.issues["NW-6"].id}?from=/",
               "/issues/#{nw.issues["NW-7"].id}?from=/",
               "/issues/#{nw.issues["NW-4"].id}?from=/",
               "/board-approvals/#{nw.hire.id}?from=/"
             ]

      first_meta = text(hd(rows), ".rm")
      assert first_meta =~ "Question"
      assert first_meta =~ "NW-6"
      assert first_meta =~ "Ravi"
      assert first_meta =~ hhmm(nw, 208)

      assert main_doc(view) |> Floki.find("section[aria-labelledby='ny-t'] a.lnk") |> hrefs() ==
               ["/inbox"]
    end

    test "the paused time is said once in the Simple view", %{conn: conn, nw: nw} do
      {:ok, view, _html} = live(conn, "/")

      simple =
        view
        |> main_doc()
        |> Floki.filter_out(".ui-advanced-only")
        |> Floki.raw_html()

      assert length(String.split(simple, hhmm(nw, 228))) == 2
    end

    test "Last 24 hours: what finished, what it cost, and the limit", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      [day] = Floki.find(main_doc(view), "section[aria-labelledby='day-t']")

      assert text(day, ".strip .cell:first-child .v") == "2"
      assert text(day, ".strip .cell:first-child .l") == "tasks finished"
      assert text(day, ".strip .cell:last-child .v") == "$14.82"

      assert Enum.map(Floki.find(day, ".fin li"), &text(&1, ".mono")) == ["NW-3", "NW-8"]

      assert text(day, ".lim-line") ==
               "$186.50 of $300 in the last 30 days (62%)"

      assert [meter] = Floki.find(day, ".lim .tk")
      assert Floki.attribute(meter, "data-ticks") == ["60"]
      assert hrefs(Floki.find(day, ".cf a")) == ["/activity", "/costs"]
    end

    test "the phone team block shows the team and what Theo is doing", %{conn: conn, nw: nw} do
      started_at = nw.runs[14].started_at
      min_minutes = DateTime.diff(DateTime.utc_now(), started_at, :minute)
      {:ok, view, _html} = live(conn, "/")
      [team] = Floki.find(main_doc(view), "section.team-m")
      max_minutes = DateTime.diff(DateTime.utc_now(), started_at, :minute)

      assert length(Floki.find(team, ".roster li")) == 7

      theo =
        team
        |> Floki.find(".roster li")
        |> Enum.find(&(text(&1, ".m-name") == "Theo"))

      assert text(theo, ".m-word") =~ "reviewing NW-9"
      assert [_, minutes] = Regex.run(~r/ · (\d+) min$/, text(theo, ".m-word"))
      assert String.to_integer(minutes) in min_minutes..max_minutes
      assert hrefs(Floki.find(team, ".card-h a")) == ["/agents"]
    end

    test "the rail's for-you chips add up to the Inbox badge", %{conn: conn, nw: nw} do
      {:ok, _view, html} = live(conn, "/")
      doc = Floki.parse_document!(html)

      badge =
        doc |> Floki.find("[data-testid='nav-badge-inbox']") |> Floki.text() |> String.trim()

      chips =
        doc
        |> Floki.find("#team-roster li")
        |> Map.new(fn li -> {text(li, ".m-name"), chip_count(li)} end)

      assert badge == "5"
      assert Enum.sum(Map.values(chips)) == 5

      assert chips == %{
               "Mira" => 1,
               "Priya" => 1,
               "Ravi" => 2,
               "Theo" => 1,
               "Ada" => 0,
               "Jun" => 0,
               "Sol" => 0
             }

      assert OwnerAttention.unresolved_count(nw.company.id, nw.user) == 5
    end

    test "Resume Mira resumes her; the task she left is the next problem", %{
      conn: conn,
      nw: nw
    } do
      {:ok, view, _html} = live(conn, "/")

      view |> element(".next .ink button.pw") |> render_click()

      assert Repo.get!(Agent, nw.agents["Mira"].id).status == :idle
      # Her timed-out run on NW-10 is now the task's own problem (B1: a failed run
      # outranks the blocked task on one row).
      assert text(main_doc(view), ".next .paper .nt") == "See why NW-10 stopped"
      assert text(main_doc(view), ".next .paper .eyebrow") =~ "Problem"
    end

    test "resume refuses another company's agent", %{conn: conn} do
      other = R3Fixtures.northwind!()
      {:ok, view, _html} = live(conn, "/")

      render_click(view, "resume_agent", %{"id" => other.agents["Mira"].id})

      assert Repo.get!(Agent, other.agents["Mira"].id).status == :paused
    end

    test "a member cannot resume an agent", %{nw: nw} do
      member = member_conn(nw.company)
      {:ok, view, _html} = live(member, "/")

      render_click(view, "resume_agent", %{"id" => nw.agents["Mira"].id})

      assert Repo.get!(Agent, nw.agents["Mira"].id).status == :paused
    end

    test "with no problem, the first question is the Next step and is answered inline", %{
      conn: conn,
      nw: nw
    } do
      clear_problem!(nw)
      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, ".next .paper .nt") == "Answer Ravi's question"
      assert text(main, ".next .paper .eyebrow") =~ "Question"
      assert text(main, ".next .paper .quote") =~ "what should happen first?"

      assert Enum.map(Floki.find(main, ".next .ink .opt .ot"), &Floki.text/1) == [
               "Retry automatically after 3 days",
               "Email the customer first",
               "Both: email now, retry in 3 days",
               "Or write your own answer"
             ]

      assert Floki.find(main, ".next .ink input.opt-in[checked]") == []
      assert [_] = Floki.find(main, ".next .ink textarea[name='own_response']")

      assert text(main, ".next .ink .ink-note") ==
               "After you send: Ravi gets your answer as a comment and is asked to carry on with NW-6."

      assert [primary] = Floki.find(main, ".pw")
      assert Floki.text(primary) =~ "Send answer"

      view
      |> form(".next form.ink", %{"response" => "Email the customer first"})
      |> render_submit()

      assert Repo.get!(IssueThreadInteraction, nw.questions["Q1"].id).status == :responded
      assert "Email the customer first" in user_comments(nw.issues["NW-6"])
      assert Repo.get!(Cympho.Issues.Issue, nw.issues["NW-6"].id).status == :todo
      assert text(main_doc(view), ".next .paper .nt") == "Answer Priya's question"
    end

    test "an own answer is sent as written", %{conn: conn, nw: nw} do
      clear_problem!(nw)
      {:ok, view, _html} = live(conn, "/")

      view
      |> form(".next form.ink", %{
        "response" => "own",
        "own_response" => "Retry once, then email them"
      })
      |> render_submit()

      assert Repo.get!(IssueThreadInteraction, nw.questions["Q1"].id).status == :responded
      assert "Retry once, then email them" in user_comments(nw.issues["NW-6"])
    end

    test "an empty answer is refused", %{conn: conn, nw: nw} do
      clear_problem!(nw)
      {:ok, view, _html} = live(conn, "/")

      render_submit(view, "respond_questions", %{"_id" => nw.questions["Q1"].id})

      assert_push_event(view, "toast", %{
        message: "Choose an answer or write your own.",
        type: "error"
      })

      assert Repo.get!(IssueThreadInteraction, nw.questions["Q1"].id).status == :pending
    end

    test "an answer to another company's question is refused", %{conn: conn, nw: nw} do
      other = R3Fixtures.northwind!()
      clear_problem!(nw)
      {:ok, view, _html} = live(conn, "/")

      render_submit(view, "respond_questions", %{
        "_id" => other.questions["Q1"].id,
        "response" => "Email the customer first"
      })

      assert Repo.get!(IssueThreadInteraction, other.questions["Q1"].id).status == :pending
    end

    test "a review is opened to decide (S7)", %{conn: conn, nw: nw} do
      clear_problem!(nw)
      clear_questions!(nw)
      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, ".next .paper .nt") == "Review Ravi's work"
      assert text(main, ".next .paper .eyebrow") =~ "Review"
      assert text(main, ".next .ink") =~ "After you accept: NW-4 is marked Done."
      assert [primary] = Floki.find(main, ".pw")
      assert Floki.text(primary) =~ "Open NW-4 to decide"
      assert hrefs([primary]) == ["/issues/#{nw.issues["NW-4"].id}?from=/"]
    end

    test "an approval opens the vote", %{conn: conn, nw: nw} do
      clear_problem!(nw)
      clear_questions!(nw)
      # NW-4's review wake is done and the task moved just now (not a stalled review).
      Repo.update!(Ecto.Changeset.change(nw.review_wake, status: "completed"))

      Repo.update!(
        Ecto.Changeset.change(nw.issues["NW-4"],
          updated_at: DateTime.truncate(DateTime.utc_now(), :second)
        )
      )

      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, ".next .paper .nt") == "Hire a QA engineer"
      assert text(main, ".next .paper .eyebrow") =~ "Approval"
      # The vote page keeps the reason (work track), so the library sentence holds (ground H7).
      assert text(main, ".next .ink .ink-note") ==
               "On the vote page you approve or deny; your reason is saved with your vote."

      assert [primary] = Floki.find(main, ".pw")
      assert Floki.text(primary) =~ "Open vote"
      assert hrefs([primary]) == ["/board-approvals/#{nw.hire.id}?from=/"]
    end

    test "Home follows owner-attention changes live", %{conn: conn, nw: nw} do
      {:ok, view, _html} = live(conn, "/")

      {:ok, _} = Agents.resume_agent(nw.agents["Mira"])

      wait_until(fn ->
        assert text(main_doc(view), ".next .paper .nt") == "See why NW-10 stopped"
      end)
    end
  end

  describe "r3 Home company-wide states" do
    test "agents switched off with nothing to decide: Turn agents on", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, ".next .paper .nt") == "Turn agents on"
      assert text(main, ".next .paper .obj") =~ "Agents are switched off on this server."
      assert [summary] = Floki.find(main, ".next .ink details.howto summary.pw")
      assert Floki.text(summary) =~ "How to turn agents on"
      assert length(Floki.find(main, ".pw")) == 1
      assert Floki.find(main, "section[aria-labelledby='ny-t']") == []
    end

    test "paused at the spending limit: Raise the spending limit", %{
      conn: conn,
      current_company: company
    } do
      policy =
        %BudgetPolicy{}
        |> BudgetPolicy.changeset(%{
          company_id: company.id,
          scope: "company",
          period: "monthly",
          budget_limit_usd: Decimal.new("300.00"),
          warning_threshold_pct: Decimal.new("80.0"),
          action_on_exceed: "block"
        })
        |> Repo.insert!()

      Repo.insert!(%TokenUsage{
        company_id: company.id,
        provider: "test",
        model: "test",
        input_tokens: 1,
        output_tokens: 1,
        total_tokens: 2,
        cost_usd: Decimal.new("300.00")
      })

      Repo.insert!(%BudgetIncident{
        company_id: company.id,
        budget_policy_id: policy.id,
        event_type: "budget_exceeded",
        spend_usd: Decimal.new("300.00"),
        budget_limit_usd: Decimal.new("300.00")
      })

      {:ok, view, _html} = live(conn, "/")
      main = main_doc(view)

      assert text(main, ".next .paper .eyebrow") =~ "Company paused"
      assert text(main, ".next .paper .nt") == "Raise the spending limit"

      assert text(main, ".next .paper .obj") ==
               "Agents stopped: the $300 limit for the last 30 days was reached."

      assert [_] = Floki.find(main, ".next .paper .tk.full")
      assert text(main, ".next .ink") =~ "Press Resume agents to start work again."
      assert [primary] = Floki.find(main, ".pw")
      assert Floki.text(primary) =~ "Change limit"
      assert hrefs([primary]) == ["/costs"]
      assert hrefs(Floki.find(main, ".next .ink a.pd")) == ["/costs"]
    end
  end

  defp main_doc(view), do: view |> render() |> Floki.parse_fragment!()

  defp text(node, selector), do: node |> Floki.find(selector) |> Floki.text() |> squish()

  defp squish(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  defp hrefs(nodes), do: Enum.flat_map(nodes, &Floki.attribute(&1, "href"))

  defp hhmm(nw, minutes),
    do: nw.anchor |> R3Fixtures.at(minutes) |> Calendar.strftime("%H:%M")

  defp chip_count(li) do
    case li |> Floki.find(".fy") |> Floki.text() |> String.split(" ") do
      [n | _] when n != "" -> String.to_integer(n)
      _ -> 0
    end
  end

  defp user_comments(issue) do
    Repo.all(
      from(c in Cympho.Comments.Comment,
        where: c.issue_id == ^issue.id and c.author_type == "user",
        select: c.body
      )
    )
  end

  defp member_conn(company) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Cympho.Users.create_user(%{
        email: "home-member-#{unique}@example.com",
        name: "Home Member",
        password: "password1234"
      })

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: "member"})

    live_session_conn(Phoenix.ConnTest.build_conn(), user, company)
  end

  # No problem left: Mira resumed and the task she left (NW-10) called off.
  defp clear_problem!(nw) do
    {:ok, _} = Agents.resume_agent(nw.agents["Mira"])
    Repo.update!(Ecto.Changeset.change(nw.issues["NW-10"], status: :cancelled))
  end

  # Both questions answered: their tasks are back in To do.
  defp clear_questions!(nw) do
    for {question, task} <- [{"Q1", "NW-6"}, {"Q2", "NW-7"}] do
      Repo.update!(Ecto.Changeset.change(nw.questions[question], status: :responded))
      Repo.update!(Ecto.Changeset.change(nw.issues[task], status: :todo))
    end
  end

  defp create_dashboard_owner_signoff(company, title) do
    {:ok, ceo} =
      create_agent(%{
        name: "Dashboard Signoff CEO",
        role: :ceo,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom"},
        company_id: company.id
      })

    {:ok, issue} =
      create_issue(%{
        title: title,
        status: :in_progress,
        priority: :critical,
        assigned_role: "ceo",
        company_id: company.id,
        assignee_id: ceo.id
      })

    Repo.insert!(%Run{
      company_id: company.id,
      agent_id: ceo.id,
      issue_id: issue.id,
      adapter: "process",
      status: "completed"
    })

    assert {:ok, _comment} =
             Comments.create_comment(%{
               issue_id: issue.id,
               author_type: "agent",
               author_id: ceo.id,
               body:
                 "[owner_update] What happened: CEO verified the business outcome. Business status: ready for owner signoff. Evidence inspected: completed child issues. Verification: reviewed the evidence packet. Remaining risk: low. Current state: waiting for owner verification. Next decision: owner accepts or requests revision. Owner decision needed: verify or request revision."
             })

    assert {:ok, _result} =
             AgentActions.execute(issue, ceo, [
               %{
                 "type" => "block_issue",
                 "reason" => owner_signoff_block_reason()
               }
             ])

    {:ok, Issues.get_issue!(issue.id), ceo}
  end

  defp live_session_conn(conn, user, company) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end

  defp owner_signoff_block_reason do
    """
    Cause: CEO is handing this back for owner verification.
    Attempted fix: inspected the CEO owner update and confirmed no agent work remains.
    Needs: owner must verify the CEO owner update before closure.
    Current state: no agent work remains; issue is waiting on owner acceptance or revision.
    Next decision: owner accepts the update or reopens it for revision.
    Restart packet: open the CEO owner update, inspect evidence, then accept or request revision.
    """
    |> String.trim()
  end
end

defmodule CymphoWeb.DashboardLiveGoalRunTest do
  @moduledoc """
  Home and Inbox with a hands-off run (spec 1.16, 8.5): the ended run as the
  Next step, Simple and Advanced Inbox rendering, the Hands-off band while a
  run is open, and the team block's Working words from running agent runs (N1).
  """
  use CymphoWeb.LiveCase, async: false

  import Mock
  import Ecto.Query, only: [from: 2]
  import Cympho.GoalRunsFixtures
  import CymphoWeb.R3PageHelpers

  alias Cympho.Agents
  alias Cympho.Companies
  alias Cympho.Finances.BudgetIncident
  alias Cympho.Finances.BudgetPolicy
  alias Cympho.GoalRuns
  alias Cympho.Issues
  alias Cympho.OwnerAttention
  alias Cympho.Repo

  setup do
    enable_goal_run_activation!()
    ctx = mission_company!()

    ctx
    |> Map.put(:engineer, Enum.find(ctx.agents, &(&1.role == :engineer)))
    |> Map.put(:conn, live_session_conn(Phoenix.ConnTest.build_conn(), ctx.user, ctx.company))
  end

  describe "an ended run" do
    test "is Home's Next step, with Open the report as the one primary", ctx do
      %{company: company, goal: goal} = ctx
      {:ok, _ended} = company |> goal_run!(goal) |> GoalRuns.finish(:spend_limit)

      {:ok, view, _html} = live(ctx.conn, "/")
      doc = main_doc(view)

      assert_r3_page(doc, page: "home", h1: "Home", kind: :root, primaries: 1)
      assert text(doc, ".next .paper .eyebrow") =~ "Run ended"
      assert text(doc, ".next .paper .nt") == "Raise this goal's spending limit"
      assert text(doc, ".next .paper .obj") == "Stopped at the spending limit."
      assert "This hands-off run has ended." in texts(doc, ".next .ink .conseq li")
      assert [primary] = Floki.find(doc, ".pw")
      assert squish(Floki.text(primary)) == "Open the report"
      assert Floki.attribute(primary, "href") == ["/goals/#{goal.id}/run?from=/"]
    end

    test "shows in Inbox Simple Next step and Advanced list without fallback", ctx do
      %{company: company, goal: goal, ceo: ceo} = ctx
      run = goal_run!(company, goal)
      report = "/goals/#{goal.id}/run?from=/inbox"
      {:ok, view, _html} = live(ctx.conn, "/inbox")
      refute has_element?(view, "a", "Open the report")

      {:ok, ended} = GoalRuns.finish(run, :spend_limit)

      wait_until(fn ->
        assert has_element?(view, ".next .ink .pw[href='#{report}']", "Open the report")
      end)

      simple = view |> main_doc() |> Floki.filter_out(".ui-advanced-only")
      assert text(simple, ".next .paper .nt") == "Raise this goal's spending limit"
      assert [primary] = Floki.find(simple, ".next .ink .pw")
      assert squish(Floki.text(primary)) == "Open the report"
      assert Floki.attribute(primary, "href") == [report]
      assert [footer] = Floki.find(simple, ".next .paper .pf a.ul")
      assert squish(Floki.text(footer)) == "Open the goal"
      assert Floki.attribute(footer, "href") == ["/goals/#{goal.id}?from=/inbox"]

      {:ok, met_goal} =
        Cympho.Goals.create_goal(%{company_id: company.id, title: "Second mission"})

      planning =
        goal_task!(company, met_goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      met =
        goal_run!(company, met_goal, %{
          started_at: ended.ended_at,
          planning_issue_id: planning.id
        })

      {:ok, done} = company |> goal_task!(met_goal) |> Issues.update_issue(%{status: :done})
      {:ok, _} = Cympho.Goals.update_goal(met_goal, %{status: "completed"})
      {:ok, _} = Issues.update_issue(planning, %{status: :done, assignee_id: nil})

      {:ok, _} =
        GoalRuns.finish(met, :goal_met,
          summary: "#{done.identifier} is live.",
          actor: {:agent, ceo.id}
        )

      doc = view |> render_patch("/inbox?density=detailed") |> main_doc()
      assert [advanced] = Floki.find(doc, "section.ui-advanced-only[aria-label='Inbox lanes']")
      refute Floki.text(advanced) =~ "Issue removed"
      focus = texts(advanced, "[data-testid='inbox-command'] span")
      assert "Stopped at the spending limit" in focus

      for {id, chip, title} <- [
            {ended.id, "Run needs attention", goal.title},
            {met.id, "Your review", met_goal.title}
          ] do
        row = "#inbox-list #inbox_items-goal-run-#{id}"
        assert chip in texts(advanced, "#{row} span.ui-advanced-only")
        assert text(advanced, "#{row} p.pn-wrap") == title
      end

      links = Floki.find(advanced, "#inbox-list a[href='#{report}']")
      link_texts = Enum.map(links, &squish(Floki.text(&1)))
      assert "Stopped at the spending limit" in link_texts
      assert "Open the report" in link_texts
    end

    test "as a closed Inbox row behind a budget-exceeded Inbox item, reads Run ended and opens in place",
         ctx do
      %{company: company, goal: goal} = ctx

      {:ok, ended} =
        company
        |> goal_run!(goal, %{stop_on: DateTime.utc_now(:second)})
        |> GoalRuns.finish(:deadline)

      {:ok, policy} =
        %BudgetPolicy{}
        |> BudgetPolicy.changeset(%{
          company_id: company.id,
          scope: "company",
          period: "monthly",
          budget_limit_usd: "100",
          warning_threshold_pct: "80",
          action_on_exceed: "warn"
        })
        |> Repo.insert()

      {:ok, _incident} =
        %BudgetIncident{}
        |> BudgetIncident.changeset(%{
          budget_policy_id: policy.id,
          company_id: company.id,
          event_type: "budget_exceeded",
          spend_usd: "120",
          budget_limit_usd: "100",
          threshold_pct: "120"
        })
        |> Repo.insert()

      {:ok, view, _html} = live(ctx.conn, "/inbox")
      doc = main_doc(view)

      assert text(doc, ".next .paper .nt") == "Raise the spending limit"
      assert [row] = Floki.find(doc, "section[aria-labelledby='ny-t'] li.row")
      assert text(row, ".rt") == "Stopped on the stop date"
      assert text(row, ".rm") =~ "Run ended"
      assert text(row, ".rm .pn-wrap") == goal.title
      assert [go] = Floki.find(row, "a.go")
      assert squish(Floki.text(go)) == "Open"

      view |> element("section[aria-labelledby='ny-t'] a.go") |> render_click()
      assert_patch(view, "/inbox?item=goal-run-#{ended.id}")
      assert text(main_doc(view), ".next .paper .nt") == "Set a new stop date"
    end

    test "with over 200 newer critical items, still shows the ended run on Home and Inbox",
         ctx do
      %{company: company, goal: goal} = ctx
      older = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      started = DateTime.add(older, -60, :second)

      _ended =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: started,
          inserted_at: started,
          idle_since: older,
          last_ticked_at: older,
          ended_at: older,
          updated_at: older
        })

      for n <- 1..205 do
        {:ok, _} =
          Issues.create_issue(%{
            title: "Home Inbox overload #{n}",
            company_id: company.id,
            status: :blocked,
            priority: :critical
          })
      end

      {:ok, home_view, _html} = live(ctx.conn, "/")
      home = main_doc(home_view)
      assert text(home, ".next .paper .nt") == "Choose what happens next"
      assert Floki.attribute(home, ".next .ink .pw", "href") == ["/goals/#{goal.id}/run?from=/"]

      {:ok, inbox_view, _html} = live(ctx.conn, "/inbox")
      inbox = main_doc(inbox_view)
      assert text(inbox, ".next .paper .nt") == "Choose what happens next"

      assert Floki.attribute(inbox, ".next .ink .pw", "href") == [
               "/goals/#{goal.id}/run?from=/inbox"
             ]
    end
  end

  describe "the team block" do
    test "an idle agent with a running agent run shows Working and its task", ctx do
      %{company: company, goal: goal, engineer: engineer} = ctx
      task = goal_task!(company, goal, %{assignee_id: engineer.id})
      started_at = DateTime.utc_now() |> DateTime.add(-120, :second) |> DateTime.truncate(:second)
      agent_run!(engineer, task, %{status: "running", started_at: started_at, completed_at: nil})
      later_task = goal_task!(company, goal, %{assignee_id: engineer.id})
      later_now = DateTime.utc_now() |> DateTime.truncate(:second)

      agent_run!(engineer, later_task, %{
        status: "completed",
        started_at: later_now,
        completed_at: later_now
      })

      with_mock Cympho.HeartbeatEngine, [:passthrough],
        get_active_run_for_agent: fn _agent_id -> {:error, :not_found} end do
        before_mount = DateTime.utc_now()
        {:ok, view, _html} = live(ctx.conn, "/")
        [team] = Floki.find(main_doc(view), "section.team-m")
        after_render = DateTime.utc_now()

        row =
          team
          |> Floki.find(".roster li")
          |> Enum.find(&(text(&1, ".m-name") == engineer.name))

        [word | detail] = String.split(text(row, ".m-word"), " · ")
        assert word == "Working"
        assert ["on " <> identifier, minutes] = detail
        assert identifier == task.identifier

        assert minutes in for(
                 min <- elapsed_minutes(started_at, before_mount, after_render),
                 do: "#{min} min"
               )
      end
    end

    test "a chat reply lights the row's dot live, before the 30 s refresh", ctx do
      %{company: company, user: user, engineer: engineer} = ctx

      dotted = fn view ->
        main_doc(view)
        |> Floki.find(~s(section.team-m .roster li))
        |> Enum.filter(&(Floki.find(&1, ~s(.m-name .m-dot[aria-label="new reply"])) != []))
        |> Enum.map(&text(&1, ".m-name"))
      end

      {:ok, view, _html} = live(ctx.conn, "/")
      assert dotted.(view) == []

      {:ok, question} = Cympho.Chat.send_message(company.id, engineer, user, "How is it going?")
      turn_id = Ecto.UUID.generate()
      [_] = Cympho.Chat.claim([question.id], turn_id)
      {:ok, _reply} = Cympho.Chat.complete_turn(turn_id, %{body: "On track."})

      wait_until(fn -> assert dotted.(view) == [engineer.name] end)
    end
  end

  describe "the Hands-off band" do
    test "a company with no open run has no band", ctx do
      ended_at = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(ended_at, -60, :second)

      goal_run!(ctx.company, ctx.goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        started_at: started_at,
        inserted_at: started_at,
        idle_since: started_at,
        last_ticked_at: started_at,
        ended_at: ended_at,
        updated_at: ended_at
      })

      other = mission_company!()
      goal_run!(other.company, other.goal)
      {:ok, view, _html} = live(ctx.conn, "/")

      assert Floki.find(main_doc(view), "#hands-off") == []
    end

    test "a run whose goal is another company's draws no band", ctx do
      other = mission_company!()
      goal_run!(ctx.company, other.goal)
      {:ok, view, _html} = live(ctx.conn, "/")

      assert Floki.find(main_doc(view), "#hands-off") == []
    end

    test "a running run: the goal, the day, seats, who works, the spend and the stop line", ctx do
      %{company: company, goal: goal, ceo: ceo, engineer: engineer} = ctx

      started_at =
        DateTime.utc_now()
        |> DateTime.add(-2 * 86_400, :second)
        |> DateTime.truncate(:second)

      stop_on = DateTime.add(started_at, 14 * 86_400, :second)

      goal_run!(company, goal, %{
        max_agents: 4,
        max_runs: 400,
        spend_limit_usd: Decimal.new("1500"),
        started_at: started_at,
        inserted_at: started_at,
        stop_on: stop_on
      })

      # The owner's own hire counts even when it takes the roster above the run's cap (D68).
      {:ok, _hire} =
        Agents.create_agent(%{
          company_id: company.id,
          name: "Owner hire",
          role: :engineer,
          status: :idle
        })

      task = goal_task!(company, goal, %{assignee_id: engineer.id})
      outside = goal_task!(company, goal, %{goal_id: nil})
      spend!(task, ceo, "412.60")
      spend!(outside, ceo, "87.40")
      agent_run!(engineer, task, %{status: "running", completed_at: nil})

      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(ctx.conn, "/")
      doc = main_doc(view)
      after_render = DateTime.utc_now()

      assert_r3_page(doc, page: "home", h1: "Home", kind: :root, primaries: 1)
      assert [band] = Floki.find(doc, "section#hands-off")
      assert text(band, "#hof-t") == "Hands-off"

      assert Floki.attribute(Floki.find(band, ".card-h a.lnk"), "href") == [
               "/goals/#{goal.id}/run?from=/"
             ]

      assert text(band, ".card-h a.lnk") == "Open the control room"
      assert text(band, "a.hof-t") == goal.title
      assert Floki.attribute(Floki.find(band, "a.hof-t"), "href") == ["/goals/#{goal.id}?from=/"]

      # Normally Day 3 of 14; the page can be drawn on either side of UTC midnight.
      assert [day_and_seats, "1 working"] = texts(band, ".hof-m > span")

      assert Enum.any?([before_mount, after_render], fn at ->
               day = Date.diff(DateTime.to_date(at), DateTime.to_date(started_at)) + 1
               day_and_seats == "Day #{day} of 14 · 5 of 4 seats ·"
             end)

      assert [_] = Floki.find(band, ".hof-m > .wk svg.spin use[href='#g-work']")
      assert text(band, ".lim .lim-line") == "$412.60 of $1,500 spent on this goal"
      assert ["width:27.51%;" <> _] = Floki.attribute(band, ".lim .tk-fill", "style")

      assert text(band, ".hof-f .lim-line") ==
               "Stops at $1,500, after 400 runs or on #{Calendar.strftime(stop_on, "%a %-d %b")}."

      assert texts(band, ".hof-acts .pl") == ["Pause run", "Stop run"]
      assert [stop] = Floki.find(band, ".hof-acts button.pl.warn")

      assert Floki.attribute(stop, "data-confirm") == [
               "Stop this run? Work under this goal is asked to stop."
             ]

      assert Floki.find(band, ".hof-st") == []
      assert Floki.find(band, ".strip") == []
      assert Floki.find(band, ".pw") == []
    end

    test "spend over a tiny limit fills the Home meter", ctx do
      goal_run!(ctx.company, ctx.goal, %{spend_limit_usd: Decimal.new("1e-309")})
      spend!(goal_task!(ctx.company, ctx.goal), ctx.ceo, "1")

      {:ok, view, _html} = live(ctx.conn, "/")

      assert ["width:100%;" <> _] =
               Floki.attribute(main_doc(view), "#hands-off .lim .tk-fill", "style")
    end

    test "working includes the CEO and excludes temporary workers and paused agents", ctx do
      %{company: company, goal: goal, ceo: ceo, engineer: engineer} = ctx
      started_at = DateTime.utc_now() |> DateTime.truncate(:second)

      goal_run!(company, goal, %{
        max_agents: 8,
        started_at: started_at,
        stop_on: DateTime.add(started_at, 14 * 86_400, :second)
      })

      task = goal_task!(company, goal, %{assignee_id: ceo.id})
      outside = goal_task!(company, goal, %{goal_id: nil, assignee_id: ceo.id})

      variants = [
        %{config: %{"temporary" => true}},
        %{runtime_config: %{"temporary" => true}},
        %{runtime_config: %{"one_time" => true}}
      ]

      temps =
        for {flags, index} <- Enum.with_index(variants, 1) do
          {:ok, temp} =
            Agents.create_agent(
              Map.merge(flags, %{
                name: "Temp Worker #{index}",
                role: :engineer,
                status: :idle,
                company_id: company.id
              })
            )

          temp
        end

      running = %{
        status: "running",
        started_at: DateTime.utc_now() |> DateTime.truncate(:second),
        completed_at: nil
      }

      {:ok, paused_eng} = Agents.pause_agent(engineer, "Paused before handoff")
      for agent <- [paused_eng | temps], do: agent_run!(agent, task, running)

      seats = GoalRuns.seats_filled(company.id)
      assert seats == 4

      mount_band = fn expected_work ->
        before_mount = DateTime.utc_now()
        {:ok, view, _html} = live(ctx.conn, "/")
        doc = main_doc(view)
        after_render = DateTime.utc_now()
        assert [band] = Floki.find(doc, "section#hands-off")
        assert [day_and_seats, ^expected_work] = texts(band, ".hof-m > span")

        assert Enum.any?([before_mount, after_render], fn at ->
                 day = Date.diff(DateTime.to_date(at), DateTime.to_date(started_at)) + 1
                 day_and_seats == "Day #{day} of 14 · #{seats} of 8 seats ·"
               end)

        {view, band}
      end

      {_view, idle_band} = mount_band.("0 working")
      assert Floki.find(idle_band, ".hof-m svg") == []

      agent_run!(ceo, outside, running)
      {view, band} = mount_band.("1 working")
      assert [_] = Floki.find(band, ".hof-m > .wk svg.spin use[href='#g-work']")

      for temp <- temps do
        refute has_element?(view, ~s(a[href="/agents/#{temp.id}"]))
      end
    end

    test "with Needs you empty the band takes its place beside Last 24 hours", ctx do
      _run = goal_run!(ctx.company, ctx.goal)
      assert length(OwnerAttention.list_items(ctx.company.id, ctx.user)) <= 1

      {:ok, view, _html} = live(ctx.conn, "/")
      doc = main_doc(view)

      # These selectors prove DOM order and the adjacent Last 24 hours card,
      # not rendered width or grid geometry.
      assert Floki.find(doc, "section[aria-labelledby='ny-t']") == []

      assert [_] =
               Floki.find(
                 doc,
                 ".next + .lower > #hands-off:first-child + section[aria-labelledby='day-t']"
               )

      assert [{"section", _, _}] = Floki.find(doc, "#hands-off")
    end

    test "with Needs you present the band sits full width above it", ctx do
      _run = goal_run!(ctx.company, ctx.goal)

      for title <- ["Outside one", "Outside two"] do
        {:ok, _} =
          Issues.create_issue(%{title: title, company_id: ctx.company.id, status: :blocked})
      end

      {:ok, view, _html} = live(ctx.conn, "/")
      doc = main_doc(view)

      assert [_] =
               Floki.find(
                 doc,
                 ".next + #hands-off + .lower > section[aria-labelledby='ny-t']:first-child" <>
                   " + section[aria-labelledby='day-t']"
               )

      assert [{"section", _, _}] = Floki.find(doc, "#hands-off")
      assert Floki.find(doc, ".lower section#hands-off") == []
    end

    test "the band follows its run live", ctx do
      run = goal_run!(ctx.company, ctx.goal)
      held = goal_task!(ctx.company, ctx.goal, %{status: :blocked})
      {:ok, view, _html} = live(ctx.conn, "/")
      assert texts(main_doc(view), "#hands-off .hof-acts .pl") == ["Pause run", "Stop run"]
      refute render(view) =~ "Unblock #{held.identifier}"

      {:ok, paused} = GoalRuns.pause(run, ctx.user)

      wait_until(fn ->
        assert texts(main_doc(view), "#hands-off .hof-acts .pl") == ["Resume run", "Stop run"]
      end)

      # The run ends outside this page: the report leads, the task the run held
      # back returns under Needs you, and the band goes (D96).
      {:ok, _ended} = GoalRuns.finish(paused, :spend_limit)

      wait_until(fn ->
        doc = main_doc(view)

        assert Floki.attribute(doc, ".next .ink .pw", "href") == [
                 "/goals/#{ctx.goal.id}/run?from=/"
               ]

        assert text(doc, "section[aria-labelledby='ny-t']") =~ "Unblock #{held.identifier}"
        assert Floki.find(doc, "#hands-off") == []
      end)
    end

    test "a limit of one reads in the singular", ctx do
      goal_run!(ctx.company, ctx.goal, %{max_agents: 1, max_runs: 1})
      {:ok, view, _html} = live(ctx.conn, "/")
      [band] = Floki.find(main_doc(view), "section#hands-off")

      assert [day_and_seats, _working] = texts(band, ".hof-m > span")
      assert String.ends_with?(day_and_seats, " of 1 seat ·")
      assert text(band, ".hof-f .lim-line") =~ ", after 1 run or on "
    end

    test "Home redraws the team on company pause and resume", ctx do
      %{company: company, engineer: engineer} = ctx
      word = ".team-m a[href='/agents/#{engineer.id}'] .m-word"
      {:ok, view, _html} = live(ctx.conn, "/")
      assert text(main_doc(view), word) == "Idle"

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      reason = "Paused from global runtime controls"
      paused_company = %{company | status: "paused", paused_at: now, paused_reason: reason}

      paused =
        engineer
        |> Ecto.Changeset.change(
          status: :paused,
          governance_status: "paused",
          paused_at: now,
          pause_reason: reason
        )
        |> Repo.update!()

      Cympho.PubSubGuard.company_broadcast(
        company.id,
        "company",
        {:company_paused, paused_company}
      )

      wait_until(fn -> assert text(main_doc(view), word) == "Paused" end)

      resumed = %{status: :idle, governance_status: "active", paused_at: nil, pause_reason: nil}
      Repo.update!(Ecto.Changeset.change(paused, resumed))
      Cympho.PubSubGuard.company_broadcast(company.id, "company", {:company_resumed, company})
      wait_until(fn -> assert text(main_doc(view), word) == "Idle" end)
    end
  end

  @provider_pause_reason "Provider circuit breaker paused this agent after a provider outage. " <>
                           "The hands-off run resumes this agent automatically; check credentials, " <>
                           "quota or fallback profiles if it keeps happening."

  describe "the Hands-off band's states" do
    test "paused: shows the pause time and Resume run instead of Pause run", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -10, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :paused,
          started_at: started_at,
          inserted_at: started_at,
          idle_since: started_at,
          last_ticked_at: DateTime.add(now, -6, :minute),
          paused_at: DateTime.add(now, -5, :minute)
        })

      {:ok, view, _html} = live(ctx.conn, "/")
      [band] = Floki.find(main_doc(view), "section#hands-off")

      assert texts(band, ".hof-st") == ["Paused at #{Calendar.strftime(run.paused_at, "%H:%M")}"]
      assert [_] = Floki.find(band, ".hof-st svg.g.c-stop")
      assert texts(band, ".hof-acts .pl") == ["Resume run", "Stop run"]
    end

    test "waiting for the model provider: the next try", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -10, :minute)

      goal_run!(ctx.company, ctx.goal, %{
        started_at: started_at,
        inserted_at: started_at,
        idle_since: started_at,
        last_ticked_at: DateTime.add(started_at, 1, :minute),
        auto_resumes: %{}
      })

      {:ok, worker} =
        Agents.create_agent(%{
          name: "Temp Worker",
          role: :engineer,
          status: :idle,
          company_id: ctx.company.id,
          config: %{"temporary" => true}
        })

      queued = goal_task!(ctx.company, ctx.goal, %{assignee_id: worker.id})
      {:ok, paused} = Agents.pause_agent(worker, @provider_pause_reason, rehome?: false)
      assert Issues.get_issue!(queued.id).assignee_id == worker.id

      paused_at = DateTime.add(now, -5, :minute)

      paused =
        paused
        |> Ecto.Changeset.change(inserted_at: started_at, paused_at: paused_at)
        |> Repo.update!()

      next_try = paused.paused_at |> DateTime.add(15, :minute) |> Calendar.strftime("%H:%M")

      snapshot =
        Map.merge(Cympho.RuntimeAdmission.snapshot(), %{
          last_denial_reason: :host_memory_low,
          last_denial_age_ms: 0
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        {:ok, view, _html} = live(ctx.conn, "/")
        [band] = Floki.find(main_doc(view), "section#hands-off")

        assert texts(band, ".hof-st") == [
                 "Waiting for the model provider. Next try #{next_try}."
               ]

        assert [_] = Floki.find(band, ".hof-st svg.g.c-wait")
      end
    end

    test "waiting for memory", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -30, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: started_at,
          inserted_at: started_at,
          idle_since: started_at,
          last_ticked_at: DateTime.add(now, -5, :minute)
        })

      {:ok, paused} = Agents.pause_agent(ctx.engineer, @provider_pause_reason, rehome?: false)

      paused_at = DateTime.add(now, -16, :minute)

      paused =
        paused
        |> Ecto.Changeset.change(inserted_at: started_at, paused_at: paused_at)
        |> Repo.update!()

      due = DateTime.add(paused.paused_at, 15, :minute)
      assert GoalRuns.provider_wait_until(run, now) == due
      assert DateTime.compare(due, now) == :lt

      snapshot =
        Map.put(Cympho.RuntimeAdmission.snapshot(), :last_denial_reason, :host_memory_low)

      for {age, expected} <- [{600_001, []}, {0, ["New runs are waiting for memory."]}] do
        with_mock Cympho.RuntimeAdmission, [:passthrough],
          snapshot: fn -> %{snapshot | last_denial_age_ms: age} end do
          {:ok, view, _html} = live(ctx.conn, "/")
          [band] = Floki.find(main_doc(view), "section#hands-off")
          assert texts(band, ".hof-st") == expected
          assert length(Floki.find(band, ".hof-st svg.g.c-wait")) == length(expected)
        end
      end
    end

    test "a provider estimate due at the page clock falls through to memory", ctx do
      goal_run!(ctx.company, ctx.goal)

      snapshot =
        Map.merge(Cympho.RuntimeAdmission.snapshot(), %{
          last_denial_reason: :host_memory_low,
          last_denial_age_ms: 0
        })

      # The page captures its own now; return that very instant at the estimate boundary.
      with_mocks([
        {GoalRuns, [:passthrough], [provider_wait_until: fn _run, now -> now end]},
        {Cympho.RuntimeAdmission, [:passthrough], [snapshot: fn -> snapshot end]}
      ]) do
        {:ok, view, _html} = live(ctx.conn, "/")
        assert texts(main_doc(view), "#hands-off .hof-st") == ["New runs are waiting for memory."]
      end
    end

    test "the company pause takes precedence until the company resumes", ctx do
      goal_run!(ctx.company, ctx.goal)
      {:ok, paused} = Agents.pause_agent(ctx.cto, @provider_pause_reason, rehome?: false)
      next_try = paused.paused_at |> DateTime.add(15, :minute) |> Calendar.strftime("%H:%M")
      provider_line = "Waiting for the model provider. Next try #{next_try}."
      company_line = "#{ctx.company.name} is paused."
      engineer_word = ".team-m a[href='/agents/#{ctx.engineer.id}'] .m-word"
      {:ok, view, _html} = live(ctx.conn, "/")

      assert_home = fn state, word ->
        wait_until(fn ->
          doc = main_doc(view)
          assert texts(doc, "#hands-off .hof-st") == [state]
          assert texts(doc, engineer_word) == [word]
        end)
      end

      assert_home.(provider_line, "Idle")

      company_id = ctx.company.id

      # Render the early update before the agent writes. Only then let Pause/Resume
      # finish and publish the completion message that must redraw the team.
      with_mock Cympho.PubSubGuard, [:passthrough],
        company_broadcast: fn
          ^company_id, "company", {:company_updated, changed} = message ->
            result = :meck.passthrough([company_id, "company", message])

            case changed.status do
              "paused" -> assert_home.(company_line, "Idle")
              "active" -> assert_home.(provider_line, "Paused")
            end

            result

          id, topic, message ->
            :meck.passthrough([id, topic, message])
        end do
        {:ok, paused_company} = Companies.pause_company(ctx.company, "Paused from the test")
        assert_home.(company_line, "Paused")
        assert [_] = Floki.find(main_doc(view), "#hands-off .hof-st svg.g.c-stop")

        {:ok, _active} = Companies.resume_company(paused_company)
        assert_home.(provider_line, "Idle")
      end

      {:ok, _archived} = Companies.execute_company_update(ctx.company, %{status: "archived"})
      {:ok, archived_view, _html} = live(ctx.conn, "/")
      assert texts(main_doc(archived_view), "#hands-off .hof-st") == [provider_line]
    end

    test "checks late: a Stopped line says limit checks have not run", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      ticked = DateTime.add(now, -20, :minute)
      started_at = DateTime.add(ticked, -1, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          started_at: started_at,
          inserted_at: started_at,
          idle_since: started_at,
          last_ticked_at: ticked
        })

      assert GoalRuns.checks_late?(run, now)

      snapshot = %{
        Cympho.RuntimeAdmission.snapshot()
        | last_denial_reason: nil,
          last_denial_age_ms: nil
      }

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        before_mount = DateTime.utc_now()
        {:ok, view, _html} = live(ctx.conn, "/")
        [band] = Floki.find(main_doc(view), "section#hands-off")
        after_render = DateTime.utc_now()

        assert [late] = texts(band, ".hof-st")
        assert late in late_lines(ticked, before_mount, after_render)
        assert [_] = Floki.find(band, ".hof-st svg.g.c-stop")
      end
    end

    test "checks late while paused: shows both lines and keeps Resume run and Stop run", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -30, :minute)
      ticked = DateTime.add(now, -20, :minute)
      paused_at = DateTime.add(ticked, 1, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :paused,
          started_at: started_at,
          inserted_at: started_at,
          idle_since: started_at,
          last_ticked_at: ticked,
          paused_at: paused_at
        })

      assert GoalRuns.checks_late?(run, now)
      {:ok, _paused_company} = Companies.pause_company(ctx.company, "Paused from the test")
      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(ctx.conn, "/")
      [band] = Floki.find(main_doc(view), "section#hands-off")
      after_render = DateTime.utc_now()

      assert [paused_line, late] = texts(band, ".hof-st")
      assert paused_line == "Paused at #{Calendar.strftime(run.paused_at, "%H:%M")}"
      assert late in late_lines(ticked, before_mount, after_render)

      assert texts(band, ".hof-acts .pl") == ["Resume run", "Stop run"]
      assert [_] = Floki.find(band, ".hof-acts button[phx-click='resume_run']:not([disabled])")
      assert [_] = Floki.find(band, ".hof-acts button[phx-click='stop_run']:not([disabled])")
    end

    test "before the first watchdog tick the late line counts from Start", ctx do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      started_at = DateTime.add(now, -37, :minute)

      run =
        goal_run!(ctx.company, ctx.goal, %{
          status: :paused,
          started_at: started_at,
          inserted_at: started_at,
          idle_since: started_at,
          last_ticked_at: nil,
          paused_at: DateTime.add(now, -3, :minute)
        })

      assert GoalRuns.checks_late?(run, now)
      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(ctx.conn, "/")
      doc = main_doc(view)
      after_render = DateTime.utc_now()

      assert [paused_line, late] = texts(doc, "#hands-off .hof-st")
      assert paused_line == "Paused at #{Calendar.strftime(run.paused_at, "%H:%M")}"
      assert late in late_lines(started_at, before_mount, after_render)
    end
  end

  describe "Pause run and Stop run" do
    test "Pause run pauses the run and Resume run resumes it", ctx do
      _run = goal_run!(ctx.company, ctx.goal)
      {:ok, view, _html} = live(ctx.conn, "/")

      view |> element("#hands-off .hof-acts .pl", "Pause run") |> render_click()

      assert GoalRuns.latest_run(ctx.goal.id).status == :paused

      assert_push_event(view, "toast", %{
        message: "Run paused. Work in flight finishes; nothing new starts under this goal.",
        type: "success"
      })

      view |> element("#hands-off .hof-acts .pl", "Resume run") |> render_click()

      assert GoalRuns.latest_run(ctx.goal.id).status == :running
      assert_push_event(view, "toast", %{message: "Run resumed.", type: "success"})
    end

    @tag :goal_activation_gate
    test "switched off: no Resume run, a stale Resume changes nothing, Stop run works", ctx do
      paused_at = DateTime.utc_now() |> DateTime.truncate(:second)
      run = goal_run!(ctx.company, ctx.goal, %{status: :paused, paused_at: paused_at})
      {:ok, stale, _html} = live(ctx.conn, "/")
      assert texts(main_doc(stale), "#hands-off .hof-acts .pl") == ["Resume run", "Stop run"]

      Application.put_env(:cympho, :goal_run_activation_enabled?, false)
      render_click(stale, "resume_run", %{"id" => run.id})
      assert Repo.reload!(run).status == :paused
      assert texts(main_doc(stale), "#hands-off .hof-acts .pl") == ["Stop run"]

      assert_push_event(stale, "toast", %{
        message: "Hands-off runs are turned off on this server.",
        type: "error"
      })

      {:ok, view, _html} = live(ctx.conn, "/")
      assert texts(main_doc(view), "#hands-off .hof-acts .pl") == ["Stop run"]
      view |> element("#hands-off button.pl.warn", "Stop run") |> render_click()
      assert %{status: :ended, stop_reason: :owner_stopped} = Repo.reload!(run)
    end

    test "Stop run ends the run; the band goes and the run is the Next step", ctx do
      goal_run!(ctx.company, ctx.goal)
      other = mission_company!()
      run = goal_run!(other.company, other.goal)
      assert {:ok, %{status: :paused}} = GoalRuns.pause(run, other.user)
      paused_conn = live_session_conn(Phoenix.ConnTest.build_conn(), other.user, other.company)

      for {conn, goal} <- [{ctx.conn, ctx.goal}, {paused_conn, other.goal}] do
        {:ok, view, _html} = live(conn, "/")
        html = view |> element("#hands-off button.pl.warn", "Stop run") |> render_click()
        assert_push_event(view, "toast", %{message: "Run stopped.", type: "success"})

        ended = GoalRuns.latest_run(goal.id)
        assert ended.status == :ended
        assert ended.stop_reason == :owner_stopped

        doc = main_doc(html)
        assert Floki.find(doc, "section#hands-off") == []
        assert text(doc, ".next .paper .nt") == "Choose what happens next"
        assert [primary] = Floki.find(doc, ".pw")
        assert squish(Floki.text(primary)) == "Open the report"
        assert Floki.attribute(primary, "href") == ["/goals/#{goal.id}/run?from=/"]
      end
    end

    test "a stale or unknown run id changes nothing", ctx do
      run = goal_run!(ctx.company, ctx.goal)
      other = mission_company!()
      foreign = goal_run!(other.company, other.goal)

      {:ok, _} =
        Companies.create_membership(%{
          user_id: ctx.user.id,
          company_id: other.company.id,
          role: "admin",
          is_board_member: false
        })

      {:ok, view, _html} = live(ctx.conn, "/")

      for id <- [Ecto.UUID.generate(), foreign.id] do
        render_click(view, "stop_run", %{"id" => id})
        assert_push_event(view, "toast", %{message: "Could not change the run.", type: "error"})
        assert GoalRuns.latest_run(ctx.goal.id).status == :running
        assert GoalRuns.latest_run(other.goal.id).status == :running
      end

      stop = "#hands-off button.pl.warn[phx-value-id='#{run.id}']"
      assert has_element?(view, stop, "Stop run")

      # End the displayed row without broadcasting; the click must refresh the band itself.
      now = DateTime.utc_now(:second)
      open = from(r in Cympho.GoalRuns.GoalRun, where: r.id == ^run.id and r.status == ^:running)

      {1, _} =
        Repo.update_all(open,
          set: [status: :ended, stop_reason: :owner_stopped, ended_at: now, updated_at: now]
        )

      doc = view |> element(stop, "Stop run") |> render_click() |> main_doc()
      assert_push_event(view, "toast", %{message: "Could not change the run.", type: "error"})
      assert Floki.find(doc, "section#hands-off") == []
    end

    test "a member sees the band without its controls and cannot forge one", ctx do
      for {mission, event, status} <- [
            {ctx, "stop_run", :running},
            {mission_company!(), "pause_run", :running},
            {mission_company!(), "resume_run", :paused}
          ] do
        run = goal_run!(mission.company, mission.goal)

        if status == :paused do
          assert {:ok, %{status: :paused}} = GoalRuns.pause(run, mission.user)
        end

        {:ok, view, _html} = live(member_conn(mission.company), "/")
        assert has_element?(view, "section#hands-off")
        refute has_element?(view, "#hands-off .hof-acts")

        render_click(view, event, %{"id" => run.id})

        assert_push_event(view, "toast", %{
          message: "Only owners, admins, or board members can control runtime.",
          type: "error"
        })

        assert GoalRuns.latest_run(mission.goal.id).status == status
      end
    end

    test "an admin without a board seat and a writable board member can stop a run", ctx do
      for {mission, attrs} <- [
            {ctx, %{role: "admin", is_board_member: false}},
            {mission_company!(), %{role: "member", is_board_member: true}}
          ] do
        goal_run!(mission.company, mission.goal)
        {:ok, view, _html} = live(member_conn(mission.company, attrs), "/")

        view |> element("#hands-off button.pl.warn", "Stop run") |> render_click()
        assert_push_event(view, "toast", %{message: "Run stopped.", type: "success"})

        assert %{status: :ended, stop_reason: :owner_stopped} =
                 GoalRuns.latest_run(mission.goal.id)
      end
    end
  end

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  # Home counts elapsed minutes on its own clock: every minute it could have
  # read between the two instants around the render.
  defp elapsed_minutes(from, before_mount, after_render),
    do: DateTime.diff(before_mount, from, :minute)..DateTime.diff(after_render, from, :minute)

  defp late_lines(from, before_mount, after_render) do
    for min <- elapsed_minutes(from, before_mount, after_render),
        do: "Limit checks have not run for #{min} min. Nothing new starts past a limit."
  end

  defp member_conn(company, attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Cympho.Users.create_user(%{
        email: "hands-off-member-#{unique}@example.com",
        name: "Hands-off Member",
        password: "password1234"
      })

    {:ok, _} =
      Companies.create_membership(%{
        user_id: user.id,
        company_id: company.id,
        role: Map.get(attrs, :role, "member"),
        is_board_member: Map.get(attrs, :is_board_member, false)
      })

    live_session_conn(Phoenix.ConnTest.build_conn(), user, company)
  end

  defp live_session_conn(conn, user, company) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end
end
