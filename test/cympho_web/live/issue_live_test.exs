defmodule CymphoWeb.IssueLiveTest do
  use CymphoWeb.LiveCase, async: true

  import Phoenix.LiveViewTest
  import CymphoWeb.R3PageHelpers

  alias Cympho.Issues
  alias Cympho.Comments
  alias Cympho.Agents
  alias Cympho.AuditTrail
  alias Cympho.Companies
  alias Cympho.Documents
  alias Cympho.Goals
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Inbox
  alias Cympho.Proxies
  alias Cympho.Issues.SwarmEvents
  alias Cympho.Projects
  alias Cympho.Repo
  alias Cympho.Users
  alias Cympho.Wakes
  alias Cympho.Wakes.AgentWake
  alias Cympho.WorkProducts
  alias Cympho.Workspaces

  defp create_agent(attrs), do: Agents.create_agent(scoped_attrs(attrs))
  defp create_goal(attrs), do: Goals.create_goal(scoped_attrs(attrs))
  defp create_issue(attrs), do: Issues.create_issue(scoped_attrs(attrs))
  defp create_project(attrs), do: Projects.create_project(scoped_attrs(attrs))

  defp textarea_value(html, selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> Floki.text()
  end

  defp element_attrs(html, selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> case do
      [{_tag, attrs, _children} | _rest] -> Map.new(attrs)
      [] -> %{}
    end
  end

  # The values a JS-command control pushes (`phx-click={JS.push(event, value: …)}`).
  defp pushed(node) do
    node
    |> Floki.attribute("phx-click")
    |> List.first()
    |> Jason.decode!()
    |> Enum.find_value(fn
      ["push", %{"event" => event} = push] -> {event, Map.get(push, "value", %{})}
      _op -> nil
    end)
  end

  # The sub-task row (`#subtasks li`) whose task reference links to `child`.
  defp subtask_row(doc, child) do
    doc
    |> Floki.find("#subtasks li")
    |> Enum.find(&(Floki.find(&1, ~s(a.tkt[href="/issues/#{child.id}"])) != []))
  end

  defp unique_project_prefix do
    suffix =
      System.unique_integer([:positive])
      |> Integer.digits(26)
      |> Enum.map_join(fn digit -> <<?A + digit>> end)
      |> String.slice(0, 8)

    "Q" <> suffix
  end

  setup do
    {:ok, issue} =
      create_issue(%{
        title: "Test Issue",
        description: "Test description for the issue",
        status: :backlog,
        priority: :high
      })

    %{issue: issue}
  end

  describe "PR link form repository authority" do
    test "rejects a foreign repository PR link", %{issue: issue} do
      {:ok, project} =
        create_project(%{
          name: "PR form project",
          prefix: unique_project_prefix(),
          repo_url: "https://github.com/acme/app"
        })

      {:ok, issue} = Issues.update_issue(issue, %{project_id: project.id})
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")
      render_hook(view, "resolve_review_gate", %{"action" => "code_reference"})

      # Outside review the PR form's home is Results (R-A55).
      html =
        view
        |> element("#deliverables form#res-pr")
        |> render_submit(%{"url" => "https://github.com/other/app/pull/4"})

      assert html =~ "project repository"
      assert Issues.get_issue!(issue.id).github_pr_url == nil
    end

    test "accepts a PR link in the configured repository", %{issue: issue} do
      {:ok, project} =
        create_project(%{
          name: "Valid PR form project",
          prefix: unique_project_prefix(),
          repo_url: "https://github.com/acme/app"
        })

      {:ok, issue} = Issues.update_issue(issue, %{project_id: project.id})
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # The inspector PR popover's form (R-A60).
      html =
        view
        |> element("#pop-pr form#pr-form")
        |> render_submit(%{"url" => "https://github.com/acme/app/pull/4"})

      assert html =~ "PR link saved."
      assert Issues.get_issue!(issue.id).github_pr_url == "https://github.com/acme/app/pull/4"
    end
  end

  describe "Index - Issue List" do
    test "renders all issues", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues?density=detailed")

      # r3: the page is "Tasks" (glossary: an issue is a task; plan P5).
      assert html =~ ~s(<h1 class="h1">Tasks</h1>)
      assert html =~ issue.title
    end

    @tag membership_role: "admin"
    test "deleting a hands-off run's planning task shows why it stays listed", %{
      current_company: company,
      issue: ordinary
    } do
      {:ok, goal} = create_goal(%{title: "A hands-off mission"})

      {:ok, planning} =
        create_issue(%{title: "Plan the mission", goal_id: goal.id, status: :todo})

      Cympho.GoalRunsFixtures.goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, view, _html} = live(conn(), "/issues?density=detailed")

      delete = fn issue ->
        view
        |> element("[phx-click='delete_issue'][phx-value-id='#{issue.id}']")
        |> render_click()
      end

      message = "This planning task belongs to a hands-off run and cannot be deleted."
      delete.(planning)
      assert has_element?(view, ".flash-line [role='alert']", message)
      assert has_element?(view, "a[href='/issues/#{planning.id}']", planning.title)
      refute delete.(ordinary) =~ ordinary.title
      assert Repo.reload(planning)
      refute Repo.reload(ordinary)
    end

    test "renders the accessible task view switch with list selected" do
      {:ok, _view, html} = live(conn(), "/issues")
      document = Floki.parse_document!(html)
      [switch] = Floki.find(document, "[data-testid='task-view-switch']")
      [list_link] = Floki.find(switch, "a[href='/issues']")
      [board_link] = Floki.find(switch, "a[href='/kanban']")

      assert Floki.attribute(switch, "aria-label") == ["Task view"]
      assert Floki.attribute(list_link, "aria-label") == ["List view"]
      assert Floki.attribute(list_link, "aria-current") == ["page"]
      assert Floki.attribute(list_link, "aria-pressed") == ["true"]
      assert Floki.attribute(board_link, "aria-label") == ["Board view"]
      assert Floki.attribute(board_link, "aria-current") == []
      assert Floki.attribute(board_link, "aria-pressed") == ["false"]
    end

    test "shows mission context on issue rows" do
      {:ok, mission} =
        create_goal(%{
          title: "Raise activation quality",
          goal_type: :mission
        })

      {:ok, _issue} =
        create_issue(%{
          title: "Aligned list row",
          description: "Owner needs this tied to the activation mission.",
          status: :todo,
          priority: :high,
          goal_id: mission.id
        })

      {:ok, _view, html} = live(conn(), "/issues?density=detailed")

      assert html =~ "Aligned list row"
      assert html =~ "Mission: Raise activation quality"
    end

    test "shows issue status badges", %{issue: _issue} do
      {:ok, _view, html} = live(conn(), "/issues?density=detailed")

      assert html =~ "backlog"
      assert html =~ "high"
    end

    test "shows comment count", %{issue: _issue} do
      {:ok, _view, html} = live(conn(), "/issues")

      assert html =~ "0 comments"
    end

    test "shows compact owner-flow digest on CEO-owned rows" do
      {:ok, ceo} =
        create_agent(%{
          name: "List CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, _issue} =
        create_issue(%{
          title: "List owner request",
          description: "CEO should produce the first owner signal.",
          status: :todo,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      {:ok, _view, html} = live(conn(), "/issues")

      assert html =~ "List owner request"
      assert html =~ "List CEO"
      refute html =~ "Assigned, but runtime has not started yet."
    end

    test "shows launch readiness on dispatchable rows" do
      {:ok, _agent} =
        create_agent(%{
          name: "List Launch Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom", "repo_capable" => true}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Implement list row code path",
          description: """
          Acceptance criteria: the list row shows the runtime state.
          Evidence required: issue page link and visible target agent.
          Verification required: render the issue list.
          Definition of done: the row is complete.
          """,
          status: :todo,
          priority: :high,
          assigned_role: "engineer"
        })

      {:ok, _view, html} = live(conn(), "/issues?density=detailed")

      assert html =~ "Launch"
      assert html =~ "Implement list row code path"
      assert html =~ "List Launch Engineer"
      assert html =~ ~s(href="/issues/#{issue.id}#issue-agent-panel")

      launch_text =
        html
        |> Floki.parse_document!()
        |> Floki.find("a[href='/issues/#{issue.id}#issue-agent-panel']")
        |> Floki.text()

      assert launch_text =~ "List Launch Engineer"
      assert launch_text =~ ~r/(Ready|Review mode|Needs setup|Blocked|No agent)/

      # The link's legacy anchor still exists on the task sheet (R-A67).
      {:ok, _view, sheet} = live(conn(), "/issues/#{issue.id}")
      assert [_] = Floki.find(main_doc(sheet), "span.anc#issue-agent-panel")
    end

    test "shows an attention queue with concrete next actions", %{current_company: company} do
      {:ok, ceo} =
        create_agent(%{
          name: "Queue CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id
        })

      {:ok, _ceo_issue} =
        create_issue(%{
          title: "Queue CEO launch",
          description: "CEO should provide owner signal.",
          status: :todo,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          company_id: company.id
        })

      {:ok, _blocked_issue} =
        create_issue(%{
          title: "Queue blocked release",
          description: "Needs owner intervention before agents continue.",
          status: :blocked,
          priority: :critical,
          company_id: company.id
        })

      {:ok, _unassigned_issue} =
        create_issue(%{
          title: "Queue missing owner",
          description: "Needs someone to own the next move.",
          status: :todo,
          priority: :medium,
          company_id: company.id
        })

      {:ok, _view, html} = live(conn(), "/issues?density=detailed")

      assert html =~ "Attention queue"
      assert html =~ "First concrete moves from the issues currently in view."
      assert html =~ "Queue blocked release"
      assert html =~ "Unblock"
      assert html =~ "Queue CEO launch"
      assert html =~ "Launch CEO"
      assert html =~ "Queue missing owner"
      assert html =~ "Assign owner"
      assert html =~ "Open"
    end

    test "shows owner triage lanes and filters the CEO lane", %{current_company: company} do
      {:ok, _ceo_issue} =
        create_issue(%{
          title: "CEO triage lane request",
          description: "Owner work should stay easy to find.",
          status: :todo,
          priority: :high,
          assigned_role: "ceo",
          company_id: company.id
        })

      {:ok, _engineer_issue} =
        create_issue(%{
          title: "Engineer triage lane request",
          description: "Implementation work should not appear in the CEO lane.",
          status: :todo,
          priority: :medium,
          assigned_role: "engineer",
          company_id: company.id
        })

      {:ok, view, html} = live(conn(), "/issues?density=detailed")

      assert html =~ "3 issues"
      assert html =~ "Jump straight to the queue that needs you next."
      assert html =~ "CEO lane"
      assert html =~ "Ready"
      assert html =~ "Blocked"
      assert html =~ "Unassigned"

      view
      |> element("[data-testid='issue-triage-lane-ceo']", "CEO lane")
      |> render_click()

      patch_uri = assert_patch(view) |> URI.parse()
      assert patch_uri.path == "/issues"

      assert URI.decode_query(patch_uri.query || "") == %{
               "density" => "detailed",
               "triage" => "ceo"
             }

      html = render(view)
      assert html =~ "CEO triage lane request"
      refute html =~ "Engineer triage lane request"
      assert html =~ "Show all issues"
    end
  end

  describe "New - Owner request routing" do
    test "renders a live-updating document title on first load" do
      html =
        conn()
        |> get("/issues/new")
        |> html_response(200)

      assert html =~ ~s(<title data-suffix=" · Cympho">New task · Cympho</title>)
    end

    # r3 (v7 L1): the form is a pair, the field cards beside the ink card whose
    # one primary submits; the old sticky submit bar is gone.
    test "renders the new task form as an r3 pair with one primary" do
      {:ok, view, _html} = live(conn(), "/issues/new")
      doc = main_doc(view)

      assert_r3_page(doc,
        page: "task-new",
        h1: "New task",
        kind: :deep,
        parent: "Tasks",
        primaries: 1
      )

      assert [_] = Floki.find(doc, "form#issue-form.next.fpair")
      assert [_] = Floki.find(doc, "#issue-form .ink button.pw[type=submit]")
      assert Floki.find(doc, ".sticky-above-mobile-nav") == []
      assert [_] = Floki.find(doc, "details#issue-new-more")
    end

    test "creates authenticated company issues as CEO-owned todo work" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route Co",
          slug: "owner-route-#{System.unique_integer([:positive])}"
        })

      {:ok, project} =
        create_project(%{
          name: "Operating Project",
          prefix: "OR",
          company_id: company.id
        })

      {:ok, launch_project} =
        create_project(%{
          name: "Launch Project",
          prefix: "LP",
          company_id: company.id
        })

      {:ok, mission} =
        create_goal(%{
          title: "Launch Mission",
          goal_type: :mission,
          status: "active",
          company_id: company.id,
          project_id: launch_project.id
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      {:ok, ceo} =
        create_agent(%{
          name: "CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id,
          project_id: project.id
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, html} = live(conn, "/issues/new")

      assert html =~ "New task"
      assert html =~ "What should the team do?"
      assert html =~ ~s(placeholder="What outcome do you want?")
      assert html =~ "Options"
      assert html =~ "Use a structured template"
      assert html =~ "Needs more detail"
      assert html =~ "0/6"
      assert html =~ "Outcome: Name the owner-visible result"
      assert html =~ "Add enough detail to make the brief ready."
      assert html =~ "Create task"
      queue_attrs = element_attrs(html, "input#queue-dispatch-focus")
      assert Map.has_key?(queue_attrs, "disabled")
      refute Map.has_key?(queue_attrs, "checked")
      assert html =~ "Project"
      assert html =~ "Operating Project"
      assert html =~ "Launch Project"
      assert html =~ "Mission: Launch Mission"
      refute html =~ "Owner intake"
      refute html =~ "Routing lock"
      refute html =~ "Before you launch"

      html =
        view
        |> element("button[phx-click='use_launch_scaffold']")
        |> render_click()

      assert textarea_value(html, "textarea[name='issue[description]']") =~
               "Goal: &lt;the business outcome the owner wants&gt;"

      launch_ready_description = """
      Goal: improve onboarding conversion.
      Context: activation drops after workspace setup.
      Constraints / risks: must not slow first workspace creation.
      Definition of done: CEO has split the work or produced a decision.
      CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): start with a handoff if execution is needed.
      Evidence to inspect after the run: scoped sub-issues and acceptance criteria.
      """

      html =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "false",
          "issue" => %{
            "title" => "Owner asks for onboarding",
            "description" => launch_ready_description,
            "project_id" => launch_project.id
          }
        })
        |> render_change()

      assert html =~ "Ready for CEO launch"
      assert html =~ "6/6"
      assert html =~ "Queue after creating"
      assert html =~ "Create &amp; queue"
      queue_attrs = element_attrs(html, "input#queue-dispatch-focus")
      assert Map.has_key?(queue_attrs, "checked")
      refute Map.has_key?(queue_attrs, "disabled")

      result =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "true",
          "issue" => %{
            "title" => "Owner asks for onboarding",
            "description" => launch_ready_description,
            "project_id" => launch_project.id
          }
        })
        |> render_submit()

      [created] = Issues.list_issues(%{company_id: company.id})
      assert created.title == "Owner asks for onboarding"
      assert created.status == :todo
      assert created.assignee_id == ceo.id
      assert created.assigned_role == "ceo"
      assert created.project_id == launch_project.id
      assert created.goal_id == mission.id
      assert created.lineage["goal_id"] == mission.id
      assert created.lineage["mission_id"] == mission.id
      assert created.created_by_user_id == user.id
      assert Issues.dispatch_pinned?(created)

      expected_path = "/issues/#{created.id}#issue-ceo-flow-checklist"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result

      # The redirect's legacy anchor still exists on the task sheet (R-A67).
      {:ok, _view, sheet} = live(conn, "/issues/#{created.id}")
      assert [_] = Floki.find(main_doc(sheet), "span.anc#issue-ceo-flow-checklist")
    end

    test "does not queue focused dispatch for thin owner briefs" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route Thin Brief Co",
          slug: "owner-route-thin-#{System.unique_integer([:positive])}"
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-thin-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      {:ok, ceo} =
        create_agent(%{
          name: "Thin Intake CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, html} = live(conn, "/issues/new")

      assert html =~ "Needs more detail"
      assert html =~ "Add enough detail to make the brief ready."
      assert html =~ "Create task"
      queue_attrs = element_attrs(html, "input#queue-dispatch-focus")
      assert Map.has_key?(queue_attrs, "disabled")
      refute Map.has_key?(queue_attrs, "checked")

      result =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "false",
          "issue" => %{
            "title" => "Thin",
            "description" => "Do it."
          }
        })
        |> render_submit()

      [created] = Issues.list_issues(%{company_id: company.id})
      assert created.assignee_id == ceo.id
      assert created.assigned_role == "ceo"
      refute Issues.dispatch_pinned?(created)

      expected_path = "/issues/#{created.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end

    test "ignores forged tenant and assignment fields" do
      company_id = current_company_id()

      {:ok, ceo} =
        create_agent(%{
          name: "Scoped Intake CEO",
          role: :ceo,
          status: :idle,
          company_id: company_id
        })

      {:ok, other_company} =
        Companies.create_company(%{
          name: "Foreign Issue Company",
          slug: "foreign-issue-#{System.unique_integer([:positive])}"
        })

      {:ok, foreign_agent} =
        Agents.create_agent(%{
          name: "Foreign Engineer",
          role: :engineer,
          status: :idle,
          company_id: other_company.id
        })

      {:ok, view, _html} = live(conn(), "/issues/new")

      render_submit(view, "save", %{
        "issue" => %{
          "title" => "Tenant-scoped owner request",
          "description" => "Keep this request in the selected company and CEO lane.",
          "company_id" => other_company.id,
          "assignee_id" => foreign_agent.id,
          "assigned_role" => "engineer"
        }
      })

      created =
        Issues.list_issues(%{company_id: company_id})
        |> Enum.find(&(&1.title == "Tenant-scoped owner request"))

      assert created
      assert created.company_id == company_id
      assert created.assignee_id == ceo.id
      assert created.assigned_role == "ceo"

      refute Enum.any?(
               Issues.list_issues(%{company_id: other_company.id}),
               &(&1.title == "Tenant-scoped owner request")
             )
    end

    test "does not queue focused dispatch for almost-ready owner briefs" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route Almost Ready Co",
          slug: "owner-route-almost-ready-#{System.unique_integer([:positive])}"
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-almost-ready-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      {:ok, ceo} =
        create_agent(%{
          name: "Almost Ready CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, _html} = live(conn, "/issues/new")

      almost_ready_description = """
      Goal: improve onboarding conversion.
      Context: activation drops after workspace setup.
      Constraints / risks: must not slow first workspace creation.
      Definition of done: CEO has split the work or produced a decision.
      CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): start with a handoff if execution is needed.
      """

      html =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "false",
          "issue" => %{
            "title" => "Owner asks for almost-ready onboarding",
            "description" => almost_ready_description
          }
        })
        |> render_change()

      assert html =~ "Needs one more pass"
      assert html =~ "5/6"
      assert html =~ "Evidence: Specify what proof should be inspected after the run."
      assert html =~ "Add enough detail to make the brief ready."
      assert html =~ "Create task"

      result =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "false",
          "issue" => %{
            "title" => "Owner asks for almost-ready onboarding",
            "description" => almost_ready_description
          }
        })
        |> render_submit()

      [created] = Issues.list_issues(%{company_id: company.id})
      assert created.assignee_id == ceo.id
      assert created.assigned_role == "ceo"
      refute Issues.dispatch_pinned?(created)

      expected_path = "/issues/#{created.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end

    test "keeps owner-created issues in CEO lane when no CEO agent exists" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route No CEO Co",
          slug: "owner-route-no-ceo-#{System.unique_integer([:positive])}"
        })

      {:ok, project} =
        create_project(%{
          name: "No CEO Project",
          prefix: "NC",
          company_id: company.id
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-no-ceo-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, html} = live(conn, "/issues/new")

      assert html =~ "Add a CEO agent before this task can run."
      assert html =~ "Add CEO agent"
      assert html =~ ~s(href="/agents/new")
      refute html =~ ~s(id="queue-dispatch-focus")
      assert html =~ "Create task"

      result =
        view
        |> form("form", %{
          "issue" => %{
            "title" => "Owner asks without CEO",
            "description" => "CEO should still own this request.",
            "project_id" => project.id
          }
        })
        |> render_submit()

      [created] = Issues.list_issues(%{company_id: company.id})
      assert created.title == "Owner asks without CEO"
      assert created.status == :todo
      assert is_nil(created.assignee_id)
      assert created.assigned_role == "ceo"
      assert created.project_id == project.id
      assert created.created_by_user_id == user.id
      refute Issues.dispatch_pinned?(created)

      expected_path = "/issues/#{created.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end

    test "can create a CEO issue without queueing focused dispatch" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route Manual Launch Co",
          slug: "owner-route-manual-#{System.unique_integer([:positive])}"
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-manual-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      {:ok, ceo} =
        create_agent(%{
          name: "Manual Launch CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, html} = live(conn, "/issues/new")

      assert html =~ "Add enough detail to make the brief ready."
      assert html =~ "Create task"

      result =
        view
        |> form("form", %{
          "queue_dispatch_focus" => "false",
          "issue" => %{
            "title" => "Owner asks for manual launch",
            "description" => "CEO should wait for manual focus."
          }
        })
        |> render_submit()

      [created] = Issues.list_issues(%{company_id: company.id})
      assert created.assignee_id == ceo.id
      assert created.assigned_role == "ceo"
      refute Issues.dispatch_pinned?(created)

      expected_path = "/issues/#{created.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end

    test "can create a swarm issue with temporary workers routed through CTO" do
      {:ok, company} =
        Companies.create_company(%{
          name: "Owner Route Swarm Co",
          slug: "owner-route-swarm-#{System.unique_integer([:positive])}"
        })

      {:ok, user} =
        Users.create_user(%{
          email: "owner-route-swarm-#{System.unique_integer([:positive])}@example.com",
          name: "Owner"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: user.id,
          company_id: company.id,
          role: "owner",
          is_board_member: true
        })

      {:ok, ceo} =
        create_agent(%{
          name: "Swarm Intake CEO",
          role: :ceo,
          status: :idle,
          company_id: company.id
        })

      {:ok, cto} =
        create_agent(%{
          name: "Swarm Intake CTO",
          role: :cto,
          status: :idle,
          company_id: company.id
        })

      {:ok, proxy_a} =
        Proxies.create_proxy_profile(%{
          company_id: company.id,
          name: "swarm-egress-a",
          proxy_type: "socks5",
          host: "127.0.0.1",
          port: 10_801
        })

      {:ok, proxy_b} =
        Proxies.create_proxy_profile(%{
          company_id: company.id,
          name: "swarm-egress-b",
          proxy_type: "http",
          host: "127.0.0.1",
          port: 10_802
        })

      conn =
        conn()
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session("user_id", user.id)
        |> Plug.Conn.put_session("company_id", company.id)

      {:ok, view, html} = live(conn, "/issues/new")

      assert html =~ "Use swarm"
      assert html =~ "3 workers"
      assert has_element?(view, "[data-testid='issue-swarm-controls'].ui-advanced-only")
      refute html =~ ~s(data-testid="issue-swarm-advanced-panel")

      ready_description = """
      Goal: choose the strongest launch segment.
      Context: three candidate markets need comparison.
      Constraints / risks: do not start engineering before CTO synthesis.
      Definition of done: CEO has a CTO-reviewed recommendation.
      CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): use swarm synthesis before final owner update.
      Evidence to inspect after the run: worker packets and CTO synthesis.
      """

      swarm_params = %{
        "enabled" => "true",
        "agent_count" => "2",
        "mix_rows" => %{
          "0" => %{
            "enabled" => "true",
            "harness" => "claude_code",
            "model" => "sonnet",
            "reasoning_effort" => "medium"
          }
        },
        "proxy_mode" => "selected",
        "proxy_profile_ids" => [proxy_a.id, proxy_b.id]
      }

      view
      |> form("form", %{
        "queue_dispatch_focus" => "false",
        "swarm" => %{"enabled" => "true"},
        "issue" => %{
          "title" => "Owner asks for launch segment swarm",
          "description" => ready_description
        }
      })
      |> render_change()

      html =
        view
        |> form("form", %{
          "swarm" => swarm_params,
          "issue" => %{
            "title" => "Owner asks for launch segment swarm",
            "description" => ready_description
          }
        })
        |> render_change()

      assert html =~ "Create swarm"
      assert html =~ ~s(data-testid="issue-swarm-advanced-panel")
      assert html =~ "Swarm setup"
      assert html =~ "swarm-egress-a"
      assert html =~ "swarm-egress-b"
      assert html =~ "2 proxy profiles"
      assert html =~ "Claude code"
      assert html =~ "sonnet"
      assert html =~ "Medium"
      assert html =~ ~s(data-swarm-count)
      assert html =~ "runtime choice"

      result =
        view
        |> form("form", %{
          "swarm" => swarm_params,
          "issue" => %{
            "title" => "Owner asks for launch segment swarm",
            "description" => ready_description
          }
        })
        |> render_submit()

      parent =
        Issues.list_issues(%{company_id: company.id})
        |> Enum.find(&(&1.title == "Owner asks for launch segment swarm"))

      assert parent.status == :blocked
      assert parent.assignee_id == ceo.id
      assert parent.assigned_role == "ceo"
      refute Issues.dispatch_pinned?(parent)
      assert parent.monitor_state["swarm"]["status"] == "launched"
      assert length(parent.monitor_state["swarm"]["temporary_agent_ids"]) == 2
      assert parent.monitor_state["swarm"]["proxy"]["mode"] == "selected"

      assert parent.monitor_state["swarm"]["proxy"]["pool"] == [
               "swarm-egress-a",
               "swarm-egress-b"
             ]

      reasoning_efforts = Enum.map(parent.monitor_state["swarm"]["mix"], & &1["reasoning_effort"])
      assert length(reasoning_efforts) == 2
      assert Enum.all?(reasoning_efforts, &(&1 in ["medium", "high"]))

      children = Issues.list_child_issues(parent.id)
      assert Enum.count(children, &(&1.origin_type == "swarm_worker")) == 2

      assert Enum.any?(
               children,
               &(&1.origin_type == "swarm_cto_review" and &1.assignee_id == cto.id)
             )

      expected_path = "/issues/#{parent.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end
  end

  describe "Show - Issue Detail" do
    test "renders a live-updating document title on first load", %{issue: issue} do
      html =
        conn()
        |> get("/issues/#{issue.id}")
        |> html_response(200)

      assert html =~ ~s(<title data-suffix=" · Cympho">#{issue.title} · Cympho</title>)
    end

    test "renders issue detail", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert text(doc, "h1#ttl-h") == issue.title
      assert text(doc, "#brief .brf-t") == issue.description
      assert text(doc, "#insp #pv-status") == "Later"
      assert text(doc, "#insp #pv-priority") == "High"
      assert [_] = Floki.find(doc, "section#thread")
      assert [_] = Floki.find(doc, "#thread form#task-composer[phx-submit='add_comment']")
    end

    test "rejects a forged cross-company revision diff event", %{issue: issue} do
      {:ok, document} =
        Documents.create_document(%{
          key: "tenant-plan",
          title: "Tenant Plan",
          body: "tenant version one",
          issue_id: issue.id
        })

      {:ok, document} = Documents.update_document(document, %{body: "tenant version two"})
      {:ok, _document} = Documents.update_document(document, %{body: "tenant version three"})

      unique = System.unique_integer([:positive])

      {:ok, other_company} =
        Companies.create_company(%{
          name: "Foreign Revision #{unique}",
          slug: "foreign-revision-#{unique}"
        })

      {:ok, other_issue} =
        Issues.create_issue(%{
          title: "Foreign revision issue",
          company_id: other_company.id
        })

      {:ok, other_document} =
        Documents.create_document(%{
          key: "foreign-plan",
          title: "Foreign Plan",
          body: "FOREIGN REVISION BODY #{unique}",
          issue_id: other_issue.id
        })

      {:ok, other_document} =
        Documents.update_document(other_document, %{body: "foreign version two"})

      [foreign_revision] = Documents.list_revisions(other_document.id)
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_hook(view, "show_document_revisions", %{"document_key" => "tenant-plan"})

      html =
        render_hook(view, "show_revision_diff", %{"revision_id" => foreign_revision.id})

      assert html =~ "Revision not found"
      refute html =~ "FOREIGN REVISION BODY #{unique}"
    end

    test "a run_status broadcast updates the view without crashing it", %{issue: issue} do
      {:ok, agent} = create_agent(%{name: "Status agent", role: :engineer})

      run =
        Repo.insert!(%Run{
          issue_id: issue.id,
          company_id: issue.company_id,
          agent_id: agent.id,
          status: "completed"
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # Regression: broadcast_run_status delivers a
      # %Phoenix.Socket.Broadcast{event: "run_status"} struct. The view used to
      # have only a {:run_status_changed, _} tuple clause and no catch-all, so
      # every run start/fail terminated the LiveView on prod.
      payload = %{
        event_type: :run_completed,
        company_id: issue.company_id,
        resource_id: run.id,
        issue_id: issue.id,
        agent_id: Ecto.UUID.generate(),
        status: "completed",
        adapter: "claude_code",
        timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      CymphoWeb.Endpoint.broadcast("company:#{current_company_id()}:runs", "run_status", payload)

      assert_push_event(view, "toast", %{message: "Run completed successfully"}, 1_000)
      # View is still alive and rendering.
      assert render(view) =~ issue.title
    end

    test "renders swarm issues as an orchestration surface" do
      {:ok, ceo} =
        create_agent(%{
          name: "Detail Swarm CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, _cto} =
        create_agent(%{
          name: "Detail Swarm CTO",
          role: :cto,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, parent} =
        create_issue(%{
          title: "Design a launch swarm",
          description: """
          Goal: compare two launch paths.
          Context: owner needs a CTO-reviewed recommendation.
          Constraints / risks: no engineering before synthesis.
          Definition of done: CEO receives a CTO-ready recommendation.
          CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): wait for CTO synthesis.
          Evidence to inspect after the run: worker packets and CTO gate.
          """,
          status: :todo,
          priority: :medium,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          swarm: %{
            enabled: true,
            agent_count: 2,
            mix: [
              %{adapter: :claude_code, model: "sonnet"}
            ],
            proxy: %{enabled: true, profile: "managed-egress-ui"}
          }
        })

      {:ok, _view, html} = live(conn(), "/issues/#{parent.id}")

      # The Advanced swarm monitor sits in `details#swarm` (F-35).
      assert [_] = Floki.find(main_doc(html), "details#swarm [data-testid='issue-swarm-panel']")
      assert html =~ ~s(data-testid="issue-swarm-panel")
      assert html =~ ~s(data-testid="issue-swarm-log")
      assert html =~ "Swarm"
      assert html =~ "Live swarm log"
      assert html =~ "Open queue"
      assert html =~ ~s(href="/operations?parent_issue_id=#{parent.id}#delegated-work-queue")
      assert html =~ "Launch ready"
      assert html =~ "CTO issue created"
      refute html =~ "Cto issue created"
      assert html =~ "Swarm is queued"
      assert html =~ "Workers queued"
      assert html =~ "Independent first pass"
      assert html =~ "Evidence over consensus"
      assert html =~ "Preserve dissent"
      assert html =~ "Workers"
      assert html =~ "0/2 finished"
      assert html_has_any?(html, worker_role_labels())
      assert html_has_any?(html, worker_lens_labels())
      assert html =~ "claude_code"
      assert html =~ "sonnet"
      assert html =~ "managed-egress-ui"
      assert html =~ "CTO review"
      assert html =~ "Back to CEO"
      assert html =~ "Owner brief"

      children = Issues.list_child_issues(parent.id)

      worker =
        children
        |> Enum.filter(&(&1.origin_type == "swarm_worker"))
        |> Enum.sort_by(&(&1.monitor_state["swarm"]["worker_index"] || 999))
        |> hd()

      cto_issue = Enum.find(children, &(&1.origin_type == "swarm_cto_review"))

      {:ok, _view, worker_html} = live(conn(), "/issues/#{worker.id}")

      assert worker_html =~ ~s(data-testid="issue-swarm-panel")
      assert worker_html =~ "Swarm worker"
      assert worker_html =~ "goes to your CTO for review"

      assert worker_html =~
               ~s(href="/operations?parent_issue_id=#{parent.id}#delegated-work-queue")

      assert html_has_any?(worker_html, worker_lens_labels())
      assert worker_html =~ "claude_code"

      {:ok, _view, cto_html} = live(conn(), "/issues/#{cto_issue.id}")

      assert cto_html =~ ~s(data-testid="issue-swarm-panel")
      assert cto_html =~ "CTO review"
      assert cto_html =~ ~s(href="/operations?parent_issue_id=#{parent.id}#delegated-work-queue")
      assert cto_html =~ "Waiting on workers"
      assert cto_html =~ "Back to CEO"
      assert cto_html =~ "Workers"
    end

    test "refreshes the swarm panel when a worker event arrives" do
      {:ok, ceo} =
        create_agent(%{
          name: "Live Swarm CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, _cto} =
        create_agent(%{
          name: "Live Swarm CTO",
          role: :cto,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, parent} =
        create_issue(%{
          title: "Watch worker completion live",
          description: """
          Goal: prove the swarm panel updates live.
          Context: one worker should close before CTO synthesis.
          Constraints / risks: keep CEO blocked until synthesis.
          Definition of done: the parent panel shows the closed worker.
          CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): wait for CTO.
          Evidence to inspect after the run: live swarm log and worker count.
          """,
          status: :todo,
          priority: :medium,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          swarm: %{
            enabled: true,
            agent_count: 1,
            mix: [%{adapter: :codex, model: "gpt-5.4-mini", reasoning_effort: "medium"}]
          }
        })

      {:ok, view, html} = live(conn(), "/issues/#{parent.id}")

      assert [_] = Floki.find(main_doc(html), "details#swarm [data-testid='issue-swarm-panel']")
      assert html =~ "0/1 finished"

      worker =
        parent.id
        |> Issues.list_child_issues()
        |> Enum.find(&(&1.origin_type == "swarm_worker"))

      assert worker

      worker
      |> Ecto.Changeset.change(status: :done)
      |> Repo.update!()

      :ok =
        SwarmEvents.record(worker, %{
          event_type: "worker_completed",
          status: "success",
          message: "Worker packet closed.",
          metadata: %{worker_index: 1}
        })

      # Poll until the swarm event broadcast has reached the LiveView.
      wait_until(fn -> assert render(view) =~ "1/1 finished" end)

      html = render(view)
      assert html =~ "1/1 finished"
      assert html =~ "Worker completed"
      assert html =~ "Worker packet closed."
    end

    test "shows linked mission context in the inspector" do
      {:ok, project} =
        create_project(%{
          name: "Sidebar Mission Project",
          prefix: "SMP"
        })

      {:ok, mission} =
        create_goal(%{
          title: "Sidebar Mission",
          goal_type: :mission,
          status: "active",
          project_id: project.id
        })

      {:ok, issue} =
        create_issue(%{
          title: "Mission-backed issue",
          description: "Needs mission context on the issue page.",
          status: :todo,
          priority: :high,
          project_id: project.id,
          goal_id: mission.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert text(doc, "#insp #pr-goal a[href='/goals/#{mission.id}']") == "Sidebar Mission"

      assert text(doc, "#insp #pr-project a[href='/projects/#{project.id}']") ==
               "Sidebar Mission Project"
    end

    test "shows no mission rows for unlinked issues" do
      {:ok, issue} =
        create_issue(%{
          title: "Floating detail issue",
          description: "No goal yet.",
          status: :todo,
          priority: :medium
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert [_] = Floki.find(doc, "aside#insp")
      assert Floki.find(doc, "#insp #pr-goal") == []
      assert Floki.find(doc, "#insp #pr-project") == []
    end

    test "blocked issue without a packet falls back to the latest [blocked] note" do
      {:ok, agent} =
        create_agent(%{
          name: "Blocking Marketer",
          role: :marketer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Blocked without structured packet",
          description: "Agent blocked this via comment only.",
          status: :blocked,
          priority: :high
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          issue_id: issue.id,
          author_type: "agent",
          author_id: agent.id,
          body:
            "[blocked] Cause: marketer needs the owner-confirmed launch date before drafting the thread."
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The latest `[blocked]` note is the packet's fallback, in the plate's Why? (R-A57).
      assert [_] = Floki.find(doc, "#plate button.why-b[aria-controls='why-t']")
      assert text(doc, "#why-t") =~ "owner-confirmed launch date"
    end

    test "shows the owner-readable blocker packet in the plate's Why?" do
      {:ok, issue} =
        create_issue(%{
          title: "Blocked with packet",
          description: "Provider setup is missing.",
          status: :blocked,
          priority: :high,
          monitor_state: %{
            "blocker_packet" => %{
              "kind" => "provider_auth",
              "cause" => "Provider credentials are missing.",
              "attempted_fix" => "Checked the runtime profile and company secrets.",
              "needs" => "Owner adds OPENAI_API_KEY or selects a configured provider.",
              "current_state" => "Runtime is paused before spending retries.",
              "next_decision" => "Owner configures credentials, then relaunches the issue.",
              "restart_packet" =>
                "Open Operations, confirm provider health, and relaunch focused runtime."
            }
          }
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # Needs and next decision for everyone; the other packet fields in Advanced (R-A57).
      assert [needs, next] = texts(doc, "#why-t li.pk")
      assert needs =~ "Needs: Owner adds OPENAI_API_KEY"
      assert next =~ "Next: Owner configures credentials"
      assert Floki.find(doc, "#why-t li.pk.ui-advanced-only") == []

      advanced = text(doc, "#why-t li.ui-advanced-only")
      assert advanced =~ "Provider Auth"
      assert advanced =~ "Runtime is paused before spending retries"
      assert advanced =~ "Open Operations, confirm provider health"
    end

    test "shows focused runtime command for dispatchable issues in review mode" do
      {:ok, issue} =
        create_issue(%{
          title: "Run only this CEO issue",
          status: :todo,
          priority: :high
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The Advanced "…" menu copies the focused run command (F-48).
      assert [_] = Floki.find(doc, ".ui-advanced-only#task-menu-w[phx-hook='CopyToClipboard']")
      [copy] = Floki.find(doc, "#task-menu #tm-copy-command[data-copy-text]")
      assert Floki.text(copy) =~ "Copy run command"
      [command] = Floki.attribute(copy, "data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      assert command =~ "CYMPHO_ORCHESTRATOR_ENABLED=1"

      # The task's Step log is filtered to it (R-A66).
      assert [_] = Floki.find(doc, "#tm-steps[href='/tool-call-traces?issue_id=#{issue.id}']")

      # With runs off the Start picker shows why instead of a form (R-A58).
      assert text(doc, "#pop-start .pop-err") == "Agent runs are off on this server."
      assert Floki.find(doc, "#pop-start form#start-f") == []
    end

    test "prioritizes a dispatchable issue from the task menu" do
      {:ok, issue} =
        create_issue(%{
          title: "Operator focus issue",
          status: :todo,
          priority: :high
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      assert Floki.find(main_doc(html), "#insp #pr-next") == []

      html =
        view
        |> element("#task-menu #tm-run-next", "Run next")
        |> render_click()

      assert html =~
               "Issue prioritized for next dispatch. Copy the focused command from the digest or sidebar and start runtime."

      doc = main_doc(html)
      assert text(doc, "#insp #pr-next") =~ "Pinned"
      assert Floki.find(doc, "#task-menu #tm-run-next") == []
      assert [_] = Floki.find(doc, "#task-menu #tm-clear-run-next")

      updated = Issues.get_issue!(issue.id)
      assert Issues.dispatch_pinned?(updated)
    end

    test "queues open delegated sub-issues from the parent review gate" do
      {:ok, product_owner} =
        create_agent(%{
          name: "Delegated Product Owner",
          role: :product_manager,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, cto_owner} =
        create_agent(%{
          name: "Delegated CTO Owner",
          role: :cto,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, parent} =
        create_issue(%{
          title: "Delegated parent issue",
          status: :blocked,
          priority: :high,
          assigned_role: "ceo"
        })

      {:ok, product_child} =
        create_issue(%{
          title: "Define delegated success metrics",
          status: :todo,
          priority: :high,
          parent_id: parent.id,
          assigned_role: "product_manager"
        })

      {:ok, cto_child} =
        create_issue(%{
          title: "Verify delegated runtime path",
          status: :todo,
          priority: :high,
          parent_id: parent.id,
          assignee_id: cto_owner.id,
          assigned_role: "cto"
        })

      {:ok, blocked_child} =
        create_issue(%{
          title: "Wait for blocked dependency",
          status: :todo,
          priority: :critical,
          parent_id: parent.id,
          assigned_role: "cto"
        })

      {:ok, closed_child} =
        create_issue(%{
          title: "Already closed child",
          status: :done,
          priority: :medium,
          parent_id: parent.id,
          assigned_role: "engineer"
        })

      {:ok, dependency} =
        create_issue(%{
          title: "Dependency still active",
          status: :todo,
          priority: :medium
        })

      assert {:ok, _blocked_child} = Issues.add_blocker(blocked_child, dependency)
      assert {:ok, _cto_child} = Issues.prioritize_for_dispatch(cto_child)

      {:ok, view, html} = live(conn(), "/issues/#{parent.id}")
      doc = main_doc(html)

      assert text(
               doc,
               "#subtasks button.ui-advanced-only[phx-value-action='queue_child_dispatch']"
             ) ==
               "Queue runnable"

      assert [_] =
               Floki.find(
                 doc,
                 "#tm-queue[href='/operations?parent_issue_id=#{parent.id}#delegated-work-queue']"
               )

      html =
        view
        |> element("#subtasks button[phx-value-action='queue_child_dispatch']", "Queue runnable")
        |> render_click()

      assert html =~
               "Queued 1 runnable sub-issue for focused dispatch. Start runtime from Operations to continue delegated work."

      doc = main_doc(html)

      # A pinned direct child: "Focus queued", "Copy command" (its own id) and "Clear" (R-A64).
      for child <- [product_child, cto_child] do
        row = subtask_row(doc, child)
        assert Floki.text(Floki.find(row, "span.tg")) =~ "Focus queued"

        assert [command] =
                 row
                 |> Floki.find("button.lnk[data-copy-text]")
                 |> Floki.attribute("data-copy-text")

        assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{child.id}"

        assert [_] =
                 Floki.find(
                   row,
                   "button[phx-click='clear_child_dispatch_focus'][phx-value-issue-id='#{child.id}']"
                 )
      end

      for child <- [blocked_child, closed_child] do
        row = subtask_row(doc, child)
        assert Floki.find(row, "span.tg") == []
        assert Floki.find(row, "button[data-copy-text]") == []
        assert Floki.find(row, "button[phx-click='clear_child_dispatch_focus']") == []
      end

      product_child = Issues.get_issue!(product_child.id)
      cto_child = Issues.get_issue!(cto_child.id)
      blocked_child = Issues.get_issue!(blocked_child.id)

      assert product_child.assignee_id == product_owner.id
      assert product_child.status == :todo
      assert cto_child.assignee_id == cto_owner.id
      assert cto_child.status == :todo
      assert blocked_child.assignee_id == nil
      assert blocked_child.status == :todo
      assert Issues.dispatch_pinned?(product_child)
      assert Issues.dispatch_pinned?(cto_child)
      refute Issues.dispatch_pinned?(blocked_child)
      refute closed_child.id |> Issues.get_issue!() |> Issues.dispatch_pinned?()

      html =
        view
        |> element("#subtasks button[phx-value-issue-id='#{product_child.id}']", "Clear")
        |> render_click()

      assert html =~ "Dispatch focus cleared for child issue."
      doc = main_doc(html)
      assert Floki.find(subtask_row(doc, product_child), "span.tg") == []
      assert Floki.find(subtask_row(doc, product_child), "button[data-copy-text]") == []
      assert Floki.text(Floki.find(subtask_row(doc, cto_child), "span.tg")) =~ "Focus queued"

      refute product_child.id |> Issues.get_issue!() |> Issues.dispatch_pinned?()
      assert cto_child.id |> Issues.get_issue!() |> Issues.dispatch_pinned?()

      html =
        view
        |> element("#subtasks button[phx-value-action='queue_child_dispatch']", "Queue runnable")
        |> render_click()

      assert html =~ "Queued 1 runnable sub-issue for focused dispatch."
      assert product_child.id |> Issues.get_issue!() |> Issues.dispatch_pinned?()

      # Nothing left to queue: the open children are focused or blocked.
      assert view
             |> element("#subtasks button[phx-value-action='queue_child_dispatch']")
             |> render_click() =~ "No runnable sub-issues need dispatch."
    end

    test "shows assigned agent runtime readiness on issue detail" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO",
          role: :ceo,
          status: :idle,
          adapter: :claude_code,
          health_status: :degraded,
          config: %{"command" => "cz"},
          runtime_config: %{
            "profile_id" => "claude-cz",
            "env" => %{"ANTHROPIC_MODEL" => "cheap-ceo-model"}
          },
          max_concurrent_jobs: 2,
          adapter_failure_count: 3
        })

      {:ok, issue} =
        create_issue(%{
          title: "CEO runtime readiness",
          status: :todo,
          priority: :high,
          assignee_id: ceo.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The Advanced Ready row lists what is not ready, each with its fix (R-A59).
      assert [_] = Floki.find(doc, "#insp #pr-ready.ui-advanced-only #pv-ready")
      ready = texts(doc, "#rdy-l li")

      assert "Execution mode: Review mode only. Agents will not auto-dispatch. Open service gates" in ready

      assert [_] = Floki.find(doc, "#rdy-l a[href='/operations#runtime-services']")

      # The plate's Advanced Why? carries the first of them with its Fix link (F-51).
      [fix_line] =
        doc
        |> Floki.find("#why-t li.ui-advanced-only")
        |> Enum.filter(&(Floki.find(&1, "a") != []))

      assert text(fix_line, "a") == "Fix"

      first_blocker =
        fix_line
        |> Floki.text()
        |> String.split()
        |> Enum.join(" ")
        |> String.replace_suffix(" Fix", "")

      assert Enum.any?(ready, &String.starts_with?(&1, first_blocker))
    end

    test "shows a local CEO launch preview before provider dispatch" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO Preview",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Preview CEO handoff",
          status: :todo,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The launch preview's brief is copied from the "…" menu (R-A64).
      [copy] = Floki.find(doc, "#task-menu-w[phx-hook='CopyToClipboard'] #tm-copy-brief")
      assert Floki.text(copy) =~ "Copy CEO brief"
      [brief] = Floki.attribute(copy, "data-copy-text")
      assert brief =~ "CEO launch brief"
      assert brief =~ "Target: CEO Preview · Process"
      assert brief =~ "Review mode is active; copy the focused command"
      assert brief =~ "Focused command: "
      assert brief =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      assert brief =~ "[owner_update]"
      assert brief =~ "[handoff]"
      assert brief =~ "[blocked]"
      assert brief =~ "2-5 scoped sub-issues"
      assert brief =~ "evidence required"
      assert brief =~ "verification required"
      assert brief =~ "definition of done"
      assert brief =~ "No description supplied."
      assert brief =~ "No provider call"

      # The draft buttons became the composer's Templates (F-50 → F-42).
      scope = "task:#{issue.id}"

      for {key, expected} <- [
            {"owner_update", "Owner decision needed:"},
            {"handoff", "Next owner:"},
            {"blocked", "Attempted fix:"}
          ] do
        view
        |> element("#pop-tpl button[phx-click*='\"template\":\"#{key}\"']")
        |> render_click()

        assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
        assert text =~ "[#{key}]"
        assert text =~ expected
      end
    end

    test "shows CEO setup blocker on issue detail when no CEO agent exists" do
      {:ok, issue} =
        create_issue(%{
          title: "Owner request without CEO agent",
          status: :todo,
          priority: :high,
          assigned_role: "ceo"
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert text(doc, "#plate .pt b") == "Nobody owns this task"
      assert text(doc, "#insp #pv-ready") == "No agent"

      assert text(doc, "#rdy-l li") =~
               "Dispatch eligibility: Add or free an eligible CEO before this task can dispatch."

      assert text(doc, "#rdy-l a[href='/agents/new']") == "Add CEO agent"
    end

    test "accepts and closes CEO owner-verification handbacks from the digest" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO Owner Verifier",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Close owner verification",
          description: "Owner should verify the CEO first turn.",
          status: :blocked,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      Repo.insert!(%Run{
        agent_id: ceo.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "openai_chat",
        continuation_summary: "CEO owner update produced."
      })

      {:ok, _owner_update} =
        Comments.create_comment(%{
          body:
            "[owner_update] What happened: CEO produced the first turn. Business status: not shipped. Current state: waiting on owner verification. Next decision: owner accepts and closes. Owner decision needed: verify.",
          author_type: "agent",
          author_id: ceo.id,
          issue_id: issue.id
        })

      {:ok, _blocked} =
        Comments.create_comment(%{
          body:
            "[blocked] Cause: Waiting for owner to verify the smoke test output. Current state: blocked on owner verification. Next decision: owner closes after verification.",
          author_type: "agent",
          author_id: ceo.id,
          issue_id: issue.id
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # The sign-off card holds the page's one primary (§A.4.4).
      assert [_] = Floki.find(main_doc(html), "section#dc-signoff")
      assert [pw] = Floki.find(main_doc(html), ".pw")
      assert Floki.text(pw) =~ "Accept and close"

      html =
        view
        |> element("#dc-signoff .pw", "Accept and close")
        |> render_click()

      assert html =~ "Owner verification accepted and issue closed."
      assert Issues.get_issue!(issue.id).status == :done

      doc = main_doc(html)
      assert text(doc, "#plate .pt b") == "Done"
      assert Floki.find(doc, "#dc-signoff") == []
      assert text(doc, "#thread") =~ "owner accepted the CEO verification update"
    end

    test "requests CEO owner-verification revisions from the digest" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO Revision Verifier",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Revise owner verification",
          description: "Owner should ask the CEO for one focused revision.",
          status: :blocked,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      Repo.insert!(%Run{
        agent_id: ceo.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "openai_chat",
        continuation_summary: "CEO owner update produced."
      })

      {:ok, _owner_update} =
        Comments.create_comment(%{
          body:
            "[owner_update] What happened: CEO produced the first turn. Business status: not shipped. Current state: waiting on owner verification. Next decision: owner accepts or requests revision. Owner decision needed: verify.",
          author_type: "agent",
          author_id: ceo.id,
          issue_id: issue.id
        })

      {:ok, _blocked} =
        Comments.create_comment(%{
          body:
            "[blocked] Cause: Waiting for owner to verify the smoke test output. Current state: blocked on owner verification. Next decision: owner closes after verification.",
          author_type: "agent",
          author_id: ceo.id,
          issue_id: issue.id
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # Request revision asks first (S10 inline confirm); only Yes reaches the server.
      doc = main_doc(html)
      assert text(doc, "#dc-signoff #dc-revise-t") == "Request revision"
      assert Floki.find(doc, "#dc-signoff [data-confirm]") == []
      assert pushed(hd(Floki.find(doc, "#dc-revise-t"))) == nil

      html =
        view
        |> element("#dc-revise-c button.ic-y")
        |> render_click()

      assert html =~ "Owner revision requested"

      reopened = Issues.get_issue!(issue.id)
      assert reopened.status == :todo
      assert reopened.assignee_id == ceo.id
      assert Issues.dispatch_pinned?(reopened)
      refute Issues.owner_verification_closeable?(reopened)

      assert Enum.any?(
               Comments.list_comments(issue.id),
               &String.contains?(&1.body, "owner reopened the CEO verification update")
             )
    end

    test "relaunches a CEO task whose latest run failed from the task menu" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO Needs Attention",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "CEO failed runtime issue",
          # A decision-grade brief: a thin one holds the run command.
          description: """
          Goal: recover the failed CEO runtime.
          Context: the provider key is missing on this server.
          Constraints / risks: must not change other agents' setup.
          Definition of done: CEO run completes with an owner update.
          CEO first output: owner update once the run succeeds.
          Evidence to inspect after the run: the run log and verification notes.
          """,
          status: :blocked,
          priority: :critical,
          assigned_role: "ceo"
        })

      run =
        Repo.insert!(%Run{
          agent_id: ceo.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "failed",
          adapter: "process",
          error_reason: "OPENAI_API_KEY not set"
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The failure reads in its run row; the focused command is one copy away.
      assert text(doc, "#insp #run-#{run.id} .rd") =~ "OPENAI_API_KEY not set"
      [command] = doc |> Floki.find("#tm-copy-command") |> Floki.attribute("data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"

      html =
        view
        |> element("#task-menu #tm-relaunch", "Reopen and run next")
        |> render_click()

      assert html =~
               "Issue queued for focused relaunch. Copy the focused command from this issue page and start runtime."

      doc = main_doc(html)
      assert text(doc, "#insp #pr-next") =~ "Pinned"
      assert Floki.find(doc, "#task-menu #tm-relaunch") == []
      assert [_] = Floki.find(doc, "#task-menu #tm-clear-run-next")

      updated = Issues.get_issue!(issue.id)
      assert updated.status == :todo
      assert Issues.dispatch_pinned?(updated)
    end

    test "points todo issues without runs at runtime launch before evidence actions" do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO",
          role: :ceo,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "CEO needs first runtime pass",
          # A decision-grade brief: a thin one holds Run next.
          description: """
          Goal: owner asks CEO to define the execution plan.
          Context: the project has no plan yet.
          Constraints / risks: must not start delivery before the plan.
          Definition of done: CEO creates a plan or handoff with acceptance criteria.
          CEO first output: handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          status: :todo,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # P14: launch comes first; nothing asks for evidence yet (no card, no primary).
      assert text(doc, "#plate .pt b") == "CEO hasn't started"
      assert text(doc, "#plate .pt .p2") == "agent runs are off"
      simple = texts(doc, "#why-t li.ui-simple-only")
      assert "Agent runs are off here" in simple
      refute Enum.any?(simple, &(&1 =~ "needed to close"))
      assert Floki.find(doc, ".dc") == []
      assert Floki.find(doc, ".pw") == []

      [command] = doc |> Floki.find("#tm-copy-command") |> Floki.attribute("data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"

      html =
        view
        |> element("#task-menu #tm-run-next", "Run next")
        |> render_click()

      assert html =~
               "Issue prioritized for next dispatch. Copy the focused command from the digest or sidebar and start runtime."

      doc = main_doc(html)
      assert "Pinned to run next" in texts(doc, "#why-t li.ui-advanced-only")
      assert text(doc, "#insp #pr-next") =~ "Pinned"
      assert Floki.find(doc, "#task-menu #tm-run-next") == []

      updated = Issues.get_issue!(issue.id)
      assert Issues.dispatch_pinned?(updated)

      html =
        view
        |> element("#task-menu #tm-clear-run-next", "Clear run next")
        |> render_click()

      assert html =~ "Dispatch focus cleared."
      doc = main_doc(html)
      assert [_] = Floki.find(doc, "#task-menu #tm-run-next")
      assert Floki.find(doc, "#insp #pr-next") == []

      updated = Issues.get_issue!(issue.id)
      refute Issues.dispatch_pinned?(updated)
    end

    test "shows CEO launch setup action for missing provider credentials" do
      {:ok, ceo} =
        create_agent(%{
          name: "Remote CEO",
          role: :ceo,
          status: :idle,
          adapter: :agrenting,
          config: %{}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Preview remote CEO credential setup",
          status: :todo,
          priority: :high,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert "Agrenting API key: Add AGRENTING_API_KEY as a secret or runtime env var. Add secret" in texts(
               doc,
               "#rdy-l li"
             )

      [fix] = Floki.find(doc, "#why-t li.ui-advanced-only a")
      assert Floki.text(fix) == "Fix"
      [href] = Floki.attribute(fix, "href")
      assert href =~ "/settings/secrets?key=AGRENTING_API_KEY"
      refute html =~ "test-api-key"
    end

    test "shows assigned agent preflight blockers on issue detail" do
      {:ok, agent} =
        create_agent(%{
          name: "Missing Runtime Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "__missing_cympho_test_command__", "model" => "custom"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Runtime preflight blocker",
          status: :todo,
          priority: :high,
          assignee_id: agent.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)
      config_href = "/agents/#{agent.id}?tab=configuration#agent-process-command"

      assert text(doc, "#insp #pv-ready") == "Blocked"

      assert text(doc, "#rdy-l li") =~
               "Command: __missing_cympho_test_command__ was not found"

      assert text(doc, ~s(#rdy-l a[href="#{config_href}"])) == "Edit command"

      # The first blocker leads the plate's Advanced Why? with its Fix link (F-51).
      assert text(doc, "#why-t li.ui-advanced-only") =~
               "Command: __missing_cympho_test_command__ was not found"

      assert text(doc, ~s(#why-t a[href="#{config_href}"])) == "Fix"
    end

    test "shows paused company runtime as the issue launch blocker", %{
      current_company: company
    } do
      {:ok, _paused} =
        Companies.execute_company_update(company, %{
          status: "paused",
          paused_at: DateTime.utc_now() |> DateTime.truncate(:second),
          paused_reason: "operator hold"
        })

      {:ok, agent} =
        create_agent(%{
          name: "Paused Company Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom", "repo_capable" => true}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Paused company runtime blocker",
          description: "Acceptance criteria:\n- Runtime stays stopped while paused.",
          status: :todo,
          priority: :high,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # P14 (runs are off in tests, so that reason leads the rest); the Why? names the pause.
      assert text(doc, "#plate .pt b") == "Paused Company Engineer hasn't started"
      assert "Work is paused for the company" in texts(doc, "#why-t li.ui-simple-only")
      assert "Company runtime paused" in texts(doc, "#why-t li.ui-advanced-only")

      assert text(doc, "#insp #pv-ready") == "Paused"
      assert text(doc, "#rdy-l li") =~ "Company runtime is paused: operator hold."
      assert text(doc, "#rdy-l a[href='/operations']") == "Resume the team"

      # Nothing can be started while the company is paused (R-A58).
      assert text(doc, "#pop-start .pop-err") == "Work is paused for the company."
      assert Floki.find(doc, "#pop-start form#start-f") == []
    end

    test "shows dispatch eligibility blocker for busy assigned agent on issue detail" do
      {:ok, agent} =
        create_agent(%{
          name: "Busy Runtime Agent",
          role: :engineer,
          status: :running,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"},
          max_concurrent_jobs: 1
        })

      {:ok, issue} =
        create_issue(%{
          title: "Busy agent preflight blocker",
          status: :todo,
          priority: :high,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      # Its one slot is taken by another task in progress.
      {:ok, busy} =
        create_issue(%{
          title: "Busy agent current task",
          status: :in_progress,
          priority: :high,
          assignee_id: agent.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # P14 (runs are off in tests, so that reason leads the rest); Why? names
      # the task that holds the slot, in both modes.
      assert text(doc, "#plate .pt b") == "Busy Runtime Agent hasn't started"
      assert is_binary(busy.identifier)

      assert "Busy Runtime Agent's one task slot is taken by #{busy.identifier}" in texts(
               doc,
               "#why-t li"
             )

      advanced = texts(doc, "#why-t li.ui-advanced-only")
      assert Enum.any?(advanced, &(&1 =~ "Dispatch eligibility: Wait for Busy Runtime Agent"))

      assert text(doc, "#insp #pv-ready") == "No agent"
      assert text(doc, "#rdy-l li") =~ "Busy Runtime Agent to return idle"
    end

    test "shows thin delivery brief warning on issue detail" do
      {:ok, agent} =
        create_agent(%{
          name: "Brief Check Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom", "repo_capable" => true}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Thin delivery brief issue",
          description: "Do it.",
          status: :todo,
          priority: :high,
          assignee_id: agent.id,
          assigned_role: "engineer"
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # The thin brief shows in the Ready row with a link back to the brief.
      assert text(main_doc(html), "#rdy-l li") =~ "Delivery brief: Too thin for delivery"

      assert [_] =
               Floki.find(
                 main_doc(html),
                 "#rdy-l a[href='/issues/#{issue.id}#issue-description']"
               )

      view |> element("#brief .brf-t") |> render_click()

      html =
        view
        |> element("form#bed button.ui-advanced-only", "Use template")
        |> render_click()

      assert html =~ "Template loaded into the description editor."
      assert html =~ ~s(phx-submit="save_description")
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Delivery goal:"
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Acceptance criteria:"
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Evidence required:"

      assert textarea_value(html, "#bed textarea[name='description']") =~
               "Verification required:"

      assert textarea_value(html, "#bed textarea[name='description']") =~ "Definition of done:"
    end

    test "shows simple workspace isolation setup action on issue detail" do
      {:ok, project} =
        create_project(%{
          name: "Workspace Isolation UI",
          prefix: unique_project_prefix()
        })

      {:ok, project_workspace} =
        Workspaces.create_project_workspace(%{
          name: "Shared UI checkout",
          cwd: "/tmp/cympho/shared-ui-checkout-#{System.unique_integer([:positive])}",
          is_primary: true,
          project_id: project.id,
          company_id: project.company_id
        })

      {:ok, agent} =
        create_agent(%{
          name: "Workspace UI Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom", "repo_capable" => true}
        })

      description = """
      Acceptance criteria:
      - Workspace setup warning is visible.

      Evidence required:
      - Issue detail includes the warning.

      Verification required:
      - Focused render test covers the preflight action.

      Definition of done:
      - Operator can open the workspace.
      """

      {:ok, issue} =
        create_issue(%{
          title: "Workspace isolation UI issue",
          description: description,
          status: :todo,
          priority: :high,
          assignee_id: agent.id,
          assigned_role: "engineer",
          project_id: project.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)
      workspace_href = "/workspaces/#{project_workspace.id}"

      # The Ready row and the plate's Advanced Why? carry the isolation fix (F-51, R-A59).
      assert text(doc, "#rdy-l li") =~ "Workspace isolation:"
      assert text(doc, ~s(#rdy-l a[href="#{workspace_href}"])) == "Open workspace"
      assert text(doc, "#why-t li.ui-advanced-only") =~ "Workspace isolation:"
      assert text(doc, ~s(#why-t a[href="#{workspace_href}"])) == "Fix"

      if Cympho.Adapters.LocalSandbox.required?() do
        assert html =~ "This task inherits a workspace from its project."
      else
        assert text(doc, "#rdy-l li") =~ "Shared UI checkout"
      end
    end

    test "shows delivery brief repair for an assigned repo agent without assigned role" do
      {:ok, agent} =
        create_agent(%{
          name: "Assigned Brief Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Build assigned engineer brief",
          description: "Do it.",
          status: :todo,
          priority: :high,
          assignee_id: agent.id
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      assert text(main_doc(html), "#rdy-l li") =~ "Delivery brief: Too thin for delivery"

      view |> element("#brief .brf-t") |> render_click()

      html =
        view
        |> element("form#bed button.ui-advanced-only", "Use template")
        |> render_click()

      assert html =~ "Template loaded into the description editor."
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Acceptance criteria:"
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Evidence required:"
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Definition of done:"
    end

    test "shows auto-route readiness and delivery repair for unassigned repo issue" do
      {:ok, _agent} =
        create_agent(%{
          name: "Auto Route Engineer",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo", "model" => "custom", "repo_capable" => true}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Fix code path from auto route",
          description: "Do it.",
          status: :todo,
          priority: :high
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The Ready row says where the dispatcher would route it (R-A59).
      ready = texts(doc, "#rdy-l li")
      assert "Routes to Auto Route Engineer" in ready
      assert Enum.any?(ready, &(&1 =~ "Delivery brief: Too thin for delivery"))

      view |> element("#brief .brf-t") |> render_click()

      html =
        view
        |> element("form#bed button.ui-advanced-only", "Use template")
        |> render_click()

      assert html =~ "Template loaded into the description editor."
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Acceptance criteria:"
      assert textarea_value(html, "#bed textarea[name='description']") =~ "Evidence required:"

      assert textarea_value(html, "#bed textarea[name='description']") =~
               "Verification required:"

      assert textarea_value(html, "#bed textarea[name='description']") =~ "Definition of done:"
    end

    test "renders comments section", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert [_] = Floki.find(doc, "#thread form#task-composer[data-scope='task:#{issue.id}']")
      assert text(doc, "#task-composer button.snd[type='submit']") == "Post"
      assert [_] = Floki.find(doc, "#task-composer #tpl-b.ui-advanced-only")
      assert [_] = Floki.find(doc, "#pop-tpl[role='menu'][aria-label='Comment templates']")
      labels = doc |> texts("#pop-tpl button.po")
      assert Enum.any?(labels, &String.starts_with?(&1, "Owner update"))
      assert Enum.any?(labels, &String.starts_with?(&1, "Delivery"))
      assert Enum.any?(labels, &String.starts_with?(&1, "Blocked"))
    end

    test "shows existing comments", %{issue: issue} do
      {:ok, _comment} =
        Comments.create_comment(%{
          body: "Test comment body",
          author_type: "user",
          author_id: "test-author",
          issue_id: issue.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      [message] = Floki.find(doc, "#thread li.tm")
      assert text(message, ".mb") == "Test comment body"
      # An author id that is not a known user reads as "Someone".
      assert text(message, ".mh b") == "Someone"
    end

    test "shows runtime run ledger with latest run status and detail", %{issue: issue} do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO Runtime",
          role: :ceo,
          status: :idle,
          adapter: :claude_code
        })

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      completed =
        Repo.insert!(%Run{
          agent_id: ceo.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "completed",
          adapter: "claude_code",
          continuation_summary: "CEO summarized the operating plan.",
          started_at: DateTime.add(now, -180, :second),
          completed_at: DateTime.add(now, -120, :second),
          inserted_at: DateTime.add(now, -180, :second),
          input_tokens: 12_000,
          output_tokens: 1_500
        })

      failed =
        Repo.insert!(%Run{
          agent_id: ceo.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "failed",
          adapter: "claude_code",
          error_reason: "Provider rejected the request.",
          log_excerpt: "HTTP 401",
          started_at: DateTime.add(now, -90, :second),
          completed_at: DateTime.add(now, -80, :second),
          inserted_at: DateTime.add(now, -90, :second)
        })

      running =
        Repo.insert!(%Run{
          agent_id: ceo.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "running",
          adapter: "claude_code",
          workspace_path: "/tmp/cympho-ceo-run",
          started_at: DateTime.add(now, -30, :second),
          inserted_at: DateTime.add(now, -30, :second)
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The Advanced run list: numbered from the total, oldest first, each row expandable.
      assert ["run-#{completed.id}", "run-#{failed.id}", "run-#{running.id}"] ==
               doc
               |> Floki.find("#pr-runs.ui-advanced-only .rl details.run2")
               |> Enum.flat_map(&Floki.attribute(&1, "id"))

      assert text(doc, "#run-#{completed.id} summary") =~ "Run 1"
      assert text(doc, "#run-#{completed.id} summary .rdu") == "1 min"
      assert text(doc, "#run-#{completed.id} .rd") =~ "CEO Runtime · claude_code"
      assert text(doc, "#run-#{completed.id} .rd") =~ "12.0k in · 1.5k out tokens"
      assert text(doc, "#run-#{completed.id} .rd") =~ "CEO summarized the operating plan."
      assert [_] = Floki.find(doc, "#run-#{completed.id} summary use[href='#g-done']")

      # A failed run explains itself through the normalised adapter error (R-A65).
      assert text(doc, "#run-#{failed.id} .rd") =~ "Auth failed · Provider authentication failed"
      assert text(doc, "#run-#{failed.id} details.rd-x pre") == "HTTP 401"
      assert [_] = Floki.find(doc, "#run-#{failed.id} summary use[href='#g-stop']")

      assert text(doc, "#run-#{running.id} summary") =~ "Run 3"
      assert text(doc, "#run-#{running.id} summary .rdu") == "working"

      # A running run is the only "working" on the page (P3).
      assert text(doc, "#plate .pt b") == "CEO Runtime is working"

      # Simple shows the count only.
      assert text(doc, "#pr-runs-s.ui-simple-only") =~ "3 runs"
    end

    test "keeps long runtime ledgers bounded and shows the true total", %{issue: issue} do
      {:ok, ceo} =
        create_agent(%{
          name: "Bounded Runtime CEO",
          role: :ceo,
          status: :idle,
          adapter: :codex
        })

      base_time = ~U[2026-01-01 00:00:00Z]

      runs =
        for index <- 1..55 do
          timestamp = DateTime.add(base_time, index, :second)
          label = index |> Integer.to_string() |> String.pad_leading(2, "0")

          Repo.insert!(%Run{
            agent_id: ceo.id,
            issue_id: issue.id,
            company_id: issue.company_id,
            status: "failed",
            adapter: "codex",
            error_reason: "bounded-run-#{label}",
            started_at: timestamp,
            completed_at: timestamp,
            inserted_at: timestamp,
            updated_at: timestamp
          })
        end

      oldest = List.first(runs)
      newest = List.last(runs)

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The newest five, then the rest of the loaded runs folded, then the true total (R-A65).
      assert length(Floki.find(doc, "#pr-runs > dd > ul.rl > li")) == 5
      assert text(doc, "#pr-runs #run-#{newest.id} summary") =~ "Run 55"
      assert text(doc, "#run-#{newest.id} .rd") =~ "bounded-run-55"
      assert text(doc, "#runs-more.rl-more > summary") == "45 earlier runs"
      assert length(Floki.find(doc, "#runs-more ul.rl > li")) == 45
      assert "Showing 50 of 55" in texts(doc, "#pr-runs p.mono")
      assert Floki.find(doc, "#run-#{oldest.id}") == []
      refute html =~ "bounded-run-01"

      # Simple: the total, and no minutes while the history is cut.
      assert text(doc, "#pr-runs-s") == "Runs 55 runs"
    end

    test "copies the CEO launch packet and queues the CEO run from the task menu", %{
      issue: issue
    } do
      {:ok, ceo} =
        create_agent(%{
          name: "Checklist CEO",
          role: :ceo,
          status: :idle
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          title: "Improve onboarding activation",
          description: """
          Goal: improve onboarding activation.
          Context: setup drops after project creation.
          Constraints / risks: must not slow first project creation.
          Definition of done: CEO creates a plan or handoff with acceptance criteria.
          CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): handoff if execution is needed.
          Evidence to inspect after the run: scoped child issues and verification notes.
          """,
          status: :todo,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The launch packet is copied from the "…" menu (R-A64).
      [packet] = doc |> Floki.find("#tm-copy-packet") |> Floki.attribute("data-copy-text")
      assert packet =~ "CEO launch packet"
      assert packet =~ "Owner brief readiness: Ready for CEO launch (6/6 signals)"
      assert packet =~ "First-turn contract: Return `[owner_update]`, `[handoff]`, or `[blocked]`"
      assert packet =~ "Observe after launch"
      assert packet =~ "Focused command: "
      assert packet =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      refute packet =~ "Brief repair scaffold:"

      [command] = doc |> Floki.find("#tm-copy-command") |> Floki.attribute("data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      assert command =~ "mise exec -- mix phx.server"

      html =
        view
        |> element("#task-menu #tm-run-next", "Run next")
        |> render_click()

      assert html =~
               "Issue prioritized for next dispatch. Copy the focused command from the digest or sidebar and start runtime."

      assert text(main_doc(html), "#insp #pr-next") =~ "Pinned"

      updated = Issues.get_issue!(issue.id)
      assert Issues.dispatch_pinned?(updated)
    end

    test "a thin CEO brief's launch packet text hides the focused command", %{issue: issue} do
      {:ok, ceo} =
        create_agent(%{
          name: "Thin Brief CEO",
          role: :ceo,
          status: :idle
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          title: "Short",
          description: "Do it.",
          status: :todo,
          assigned_role: "ceo",
          assignee_id: ceo.id
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      [packet] =
        html |> main_doc() |> Floki.find("#tm-copy-packet") |> Floki.attribute("data-copy-text")

      assert packet =~ "Owner brief readiness: Needs more detail (0/6 signals)"
      assert packet =~ "Complete the owner brief before launching CEO runtime"
      assert packet =~ "Brief repair scaffold:"
      assert packet =~ "Constraints / risks:"
      assert packet =~ "Focused command: hidden until the owner brief is decision-grade."
      refute packet =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID"

      # The "…" menu holds the run with it: no Run next, no Copy run command.
      refute has_element?(view, "#tm-copy-command")
      refute has_element?(view, "#tm-run-next")

      # The brief editor's "Use template" loads the owner scaffold (F-37).
      view |> element("#brief .brf-t") |> render_click()

      html =
        view
        |> element("form#bed button.ui-advanced-only", "Use template")
        |> render_click()

      assert html =~ ~s(phx-submit="save_description")
      assert html =~ "Template loaded into the description editor."
      description = textarea_value(html, "#bed textarea[name='description']")
      assert description =~ "Goal: &lt;the business outcome the owner wants&gt;"

      assert description =~
               "Constraints / risks: &lt;deadline, budget, known risk, or thing the CEO must not do&gt;"
    end

    test "shows a pending agent wake in the inspector", %{issue: issue} do
      {:ok, ceo} =
        create_agent(%{
          name: "CEO",
          role: :ceo,
          status: :idle
        })

      {:ok, issue} = Issues.update_issue(issue, %{status: :todo, assignee_id: ceo.id})

      Repo.insert!(%AgentWake{
        agent_id: ceo.id,
        issue_id: issue.id,
        reason: "manual_dispatch",
        status: "pending",
        triggered_by_type: "system",
        triggered_by_id: "test"
      })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      assert text(main_doc(html), "#insp #pr-wake.ui-advanced-only dd") =~ "Queued since"
    end

    test "hides stale pending wake badge on completed issues", %{issue: issue} do
      {:ok, ceo} =
        create_agent(%{
          name: "Done CEO",
          role: :ceo,
          status: :idle
        })

      {:ok, issue} = Issues.update_issue(issue, %{status: :done, assignee_id: ceo.id})

      Repo.insert!(%AgentWake{
        agent_id: ceo.id,
        issue_id: issue.id,
        reason: "manual_dispatch",
        status: "pending",
        triggered_by_type: "system",
        triggered_by_id: "test"
      })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      assert [_] = Floki.find(main_doc(html), "#insp")
      assert Floki.find(main_doc(html), "#insp #pr-wake") == []
    end

    test "shows direct sub-issues", %{issue: issue} do
      {:ok, child} =
        create_issue(%{
          title: "Child execution task",
          description: "Engineer-owned acceptance criteria",
          status: :todo,
          priority: :medium,
          parent_id: issue.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # Each child is a task reference (S4); its brief lives on its own sheet (N2).
      assert text(doc, "#subtasks h2 .mono") == "1 open"
      row = subtask_row(doc, child)
      assert text(row, "a.tkt .tk-t") == "Child execution task"
      assert text(row, "a.tkt .tk-st") == "To do"
    end

    test "renders work products in Results", %{issue: issue} do
      {:ok, work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          kind: "code_change",
          title: "Implementation diff",
          description: "Changed the LiveView and added tests."
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # A result without a link opens in place (F-26).
      result = "#deliverables details#deliverable-#{work_product.id}"
      assert text(doc, result <> " summary b") == "Implementation diff"
      assert text(doc, result <> " summary .mono") =~ "Code change"
      assert text(doc, result <> " .res-b") == "Changed the LiveView and added tests."
    end

    test "shows an older failed run's reason in the folded run list", %{issue: issue} do
      {:ok, agent} =
        create_agent(%{
          name: "Runtime Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      base_time = ~U[2026-01-01 00:00:00Z]

      failed =
        Repo.insert!(%Run{
          agent_id: agent.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "failed",
          adapter: "claude_code",
          error_reason: "Adapter command exited with code 1",
          log_excerpt: "missing provider configuration",
          inserted_at: base_time,
          updated_at: base_time
        })

      # Five newer runs push the failed one out of the visible five (R-A65).
      for index <- 1..5 do
        timestamp = DateTime.add(base_time, index, :minute)

        Repo.insert!(%Run{
          agent_id: agent.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "completed",
          adapter: "claude_code",
          inserted_at: timestamp,
          updated_at: timestamp
        })
      end

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert text(doc, "#runs-more > summary") == "1 earlier run"
      row = "#runs-more details.run2#run-#{failed.id}"
      assert text(doc, row <> " summary") =~ "Run 1"
      diagnostics = text(doc, row <> " .rd")
      assert diagnostics =~ "Missing credentials · Credentials missing"
      assert diagnostics =~ "The adapter could not find the provider credentials it needs to run."
      assert diagnostics =~ "Add the API key through agent runtime environment"
      assert text(doc, row <> " details.rd-x > summary") == "Adapter details"
      assert text(doc, row <> " details.rd-x pre") == "missing provider configuration"
    end

    test "a run without timing does not repeat its number", %{issue: issue} do
      {:ok, agent} = create_agent(%{name: "Untimed Agent", role: :engineer, status: :idle})

      run =
        Repo.insert!(%Run{
          agent_id: agent.id,
          issue_id: issue.id,
          company_id: issue.company_id,
          status: "failed",
          adapter: "claude_code",
          error_reason: "Adapter command exited with code 1"
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      assert text(main_doc(html), "#run-#{run.id} summary") =~ "Run 1"
      refute text(main_doc(html), "#run-#{run.id} summary .rdu") == "Run 1"
    end

    test "comment form accepts input", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      assert has_element?(view, "#thread form#task-composer textarea[name='comment[body]']")

      form =
        form(view, "#task-composer", %{
          "comment" => %{"body" => "New comment body"}
        })

      assert form
    end

    test "comment templates prefill tagged owner-readable comments", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # The Templates pop fills the composer through its hook (§S6).
      view
      |> element(~s(#pop-tpl button[phx-click*='"template":"delivery"']), "Delivery")
      |> render_click()

      scope = "task:#{issue.id}"
      assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
      assert text =~ "[delivery]"
      assert text =~ "What happened:"
      assert text =~ "Files changed:"
      assert text =~ "Verification:"
      assert text =~ "Risks:"
    end

    test "resolve review gates loads delivery guidance", %{issue: issue} do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # The blocking gates are listed under To close (Advanced, F-39).
      assert text(main_doc(html), "#insp #pr-close.ui-advanced-only #tc-l") =~
               "Agent completion note"

      html = render_click(view, "resolve_review_gate", %{"action" => "delivery_note"})

      assert html =~ "Delivery comment template loaded"
      scope = "task:#{issue.id}"
      assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
      assert text =~ "[delivery] What happened"
    end

    test "resolve review gates attaches work product evidence", %{issue: issue} do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # Outside review the "Attach result" pill opens the Results form (R-A55).
      html =
        view
        |> element("#deliverables #res-attach", "Attach result")
        |> render_click()

      assert html =~ "Work product form opened"
      assert [_] = Floki.find(main_doc(html), "#deliverables #issue-work-product-form")
      assert [_] = Floki.find(main_doc(html), "#deliverables form#attach-result")

      html =
        view
        |> form("#attach-result", %{
          "work_product" => %{
            "title" => "Manual Evidence Bundle",
            "kind" => "url",
            "url" => "https://example.com/review-notes",
            "description" => "Reviewer-visible notes from the issue page."
          }
        })
        |> render_submit()

      assert html =~ "Work product attached"
      doc = main_doc(html)
      assert Floki.find(doc, "form#attach-result") == []

      assert text(doc, "#deliverables a.res-r[href='https://example.com/review-notes'] b") ==
               "Manual Evidence Bundle"

      [work_product] = WorkProducts.list_work_products(issue.id)
      assert work_product.title == "Manual Evidence Bundle"
      assert work_product.kind == "url"
      assert work_product.url == "https://example.com/review-notes"
      assert work_product.metadata["source"] == "issue_show"
    end

    test "queues an auto-nudge for missing delivery evidence", %{issue: issue} do
      {:ok, engineer} =
        create_agent(%{
          name: "Delivery Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress,
          assigned_role: "engineer"
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # The To close row's Ask pill queues the review nudge (F-38, F-39).
      html =
        view
        |> element(
          "#insp #tc-l li:first-child button[phx-click='queue_review_nudge'][phx-value-key='delivery:#{issue.id}:#{engineer.id}']",
          "Ask Delivery Agent"
        )
        |> render_click()

      assert html =~ "Auto-nudge queued for Delivery Agent"

      updated = Issues.get_issue!(issue.id)
      assert updated.assignee_id == engineer.id
      assert Inbox.get_inbox_state(issue.id, engineer.id)
      assert [_wake | _] = Wakes.list_issue_wakes(issue.id)

      assert Enum.any?(Comments.list_comments(issue.id), fn comment ->
               comment.author_type == "system" and
                 comment.body =~ "Auto-nudge queued for Delivery Agent"
             end)
    end

    test "queues a contract nudge from the completion contract card", %{issue: issue} do
      {:ok, engineer} =
        create_agent(%{
          name: "Delivery Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress,
          assignee_id: engineer.id,
          assigned_role: "engineer"
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          body: "[delivery] Done.",
          author_type: "agent",
          author_id: engineer.id,
          issue_id: issue.id
        })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: engineer.id,
          kind: "document",
          title: "Partial evidence",
          description: "Evidence exists, but the delivery comment needs the contract fields."
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      # A contract gap sits under To close with its Ask pill (F-38).
      html =
        view
        |> element(
          "#insp #tc-l button[phx-click='queue_contract_nudge'][phx-value-contract='delivery_contract']",
          "Ask Delivery Agent"
        )
        |> render_click()

      assert html =~ "Contract nudge queued for Delivery Agent"

      assert [wake] = Wakes.list_review_nudges([issue.id])
      assert wake.metadata["contract_key"] == "delivery_contract"
      assert "contract_delivery_contract" in wake.metadata["blocker_keys"]
    end

    test "queues PR quality nudge from the PR popover", %{issue: issue} do
      {:ok, project} =
        create_project(%{
          name: "PR quality sidebar project",
          prefix: unique_project_prefix(),
          repo_url: "https://github.com/acme/app"
        })

      {:ok, engineer} =
        create_agent(%{
          name: "PR Repair Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress,
          assignee_id: engineer.id,
          assigned_role: "engineer",
          project_id: project.id,
          github_pr_url: "https://github.com/acme/app/pull/42",
          monitor_state: %{
            "pr_quality" => %{
              "status" => "attention",
              "status_label" => "Needs PR fixes",
              "summary" => "2 PR contract gaps need fixes.",
              "gaps" => [
                %{"label" => "Branch name", "detail" => "Expected branch to include CYM-7."}
              ]
            }
          }
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # The PR popover shows quality, gaps and the repair packet (R-A60).
      assert text(doc, "#insp #pv-pr #pr-l") == "PR #42"
      assert text(doc, "#pop-pr .pr-q") =~ "Needs PR fixes"
      assert text(doc, "#pop-pr .pr-q") =~ "2 PR contract gaps need fixes."
      assert "Branch name: Expected branch to include CYM-7." in texts(doc, "#pop-pr ul.pr-g li")
      repair = text(doc, "#pop-pr details#pr-repair")
      assert repair =~ "Repair packet"
      assert repair =~ "Branch"
      assert repair =~ "Title"
      assert repair =~ "gh pr edit https://github.com/acme/app/pull/42"

      html =
        view
        |> element(
          "#pop-pr #pr-ask[phx-value-contract='pr_quality']",
          "Ask PR Repair Agent to fix"
        )
        |> render_click()

      assert html =~ "Contract nudge queued for PR Repair Agent"

      assert [wake] = Wakes.list_review_nudges([issue.id])
      assert wake.metadata["contract_key"] == "pr_quality"
      assert "pr_quality" in wake.metadata["blocker_keys"]
    end

    test "shows satisfied review nudge after evidence clears it", %{issue: issue} do
      {:ok, cto} =
        create_agent(%{
          name: "Review Captain",
          role: :cto,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, agent} =
        create_agent(%{
          name: "Delivery Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_review
        })

      {:ok, _delivery_comment} =
        Comments.create_comment(%{
          body:
            "[delivery] What happened: delivered the work. Files changed: review evidence. Evidence produced: review evidence artifact and completed runtime. Verification: runtime passed. Risks: none known. Current state: ready for review. Next decision: CTO review. Restart packet: CTO should inspect the review evidence artifact and completed runtime.",
          author_type: "agent",
          author_id: agent.id,
          issue_id: issue.id
        })

      Repo.insert!(%Run{
        agent_id: agent.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "process",
        continuation_summary: "Verification passed."
      })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: agent.id,
          kind: "document",
          title: "Review evidence",
          description: "Evidence for review."
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element(
        "#insp #tc-l button[phx-click='queue_review_nudge'][phx-value-key='cto_review:#{issue.id}:#{cto.id}']",
        "Ask Review Captain"
      )
      |> render_click()

      assert [_pending] = Wakes.list_review_nudges([issue.id])

      {:ok, _review_comment} =
        Comments.create_comment(%{
          body:
            "[review] Verdict: accepted. What happened: evidence accepted. Evidence inspected: delivery note, run, and work product. Verification: passed. Gaps: none. Follow-up issues: none. Next decision: close. Restart packet: CEO should inspect the accepted review, run, and work product before closing.",
          author_type: "agent",
          author_id: cto.id,
          issue_id: issue.id
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      assert [] = Wakes.list_review_nudges([issue.id])

      # The cleared nudge is one system line in the task thread (F-41).
      assert Enum.any?(
               texts(main_doc(html), "#thread li.tm.sys"),
               &(&1 =~ "Auto-nudge satisfied")
             )
    end

    test "review gate query opens work product resolver", %{issue: issue} do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress
        })

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}?gate=work_product")
      doc = main_doc(html)

      assert html =~ "Work product form opened"
      assert html =~ ~s(data-clean-url="/issues/#{issue.id}#issue-work-product-form")
      # The legacy anchor sits at the attach form's home (R-A67).
      assert [_] = Floki.find(doc, "#deliverables #issue-work-product-form")
      assert [_] = Floki.find(doc, "#deliverables form#attach-result")
    end

    test "review gate query preloads comment resolver", %{issue: issue} do
      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_progress
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}?gate=delivery_note")

      assert html =~ "Delivery comment template loaded"
      assert html =~ ~s(data-clean-url="/issues/#{issue.id}#issue-comments")
      assert [_] = Floki.find(main_doc(html), "#thread #issue-comments")

      scope = "task:#{issue.id}"
      assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
      assert text =~ "[delivery] What happened"
    end

    test "resolve review gates loads review guidance when only approval is missing", %{
      issue: issue
    } do
      {:ok, _cto} =
        create_agent(%{
          name: "Review Captain",
          role: :cto,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, agent} =
        create_agent(%{
          name: "Review Helper Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        Issues.update_issue(issue, %{
          description: "Owner request is clear.",
          status: :in_review
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          body:
            "[delivery] What happened: delivered reviewable work. Files changed: reviewable evidence. Evidence produced: reviewable evidence artifact and completed runtime. Verification: runtime passed. Risks: none known. Current state: ready for review. Next decision: CTO review. Restart packet: CTO should inspect the reviewable evidence artifact and completed runtime.",
          author_type: "agent",
          author_id: agent.id,
          issue_id: issue.id
        })

      Repo.insert!(%Run{
        agent_id: agent.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "process",
        continuation_summary: "Verification passed."
      })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: agent.id,
          kind: "document",
          title: "Reviewable evidence",
          description: "Non-code evidence."
        })

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # Only the review decision is left (its gate and its contract gap); both Ask
      # pills name the reviewer (F-38, F-39).
      assert ["CTO/CEO review decision Ask Review Captain", "Review decision Ask Review Captain"] ==
               texts(main_doc(html), "#insp #tc-l li")

      assert [_] =
               Floki.find(
                 main_doc(html),
                 "#tc-l button[phx-click='queue_review_nudge'][phx-value-key^='cto_review:']"
               )

      html = render_click(view, "resolve_review_gate", %{"action" => "review_comment"})

      assert html =~ "Review comment template loaded"
      scope = "task:#{issue.id}"
      assert_push_event(view, "composer:fill", %{scope: ^scope, text: text})
      assert text =~ "[review] Verdict"
    end

    test "comment form submits with server-side owner defaults", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")
      current_user_id = :sys.get_state(view.pid).socket.assigns.current_user.id

      view
      |> form("#task-composer", %{
        "comment" => %{
          "body" => "[owner_update] What happened: owner posted a status update."
        }
      })
      |> render_submit()

      [comment] = Comments.list_comments(issue.id)
      assert comment.author_type == "user"
      assert comment.author_id == current_user_id
      assert comment.body =~ "[owner_update]"
    end

    test "comment form ignores client-supplied author fields", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")
      current_user_id = :sys.get_state(view.pid).socket.assigns.current_user.id

      {:ok, agent} =
        create_agent(%{name: "Forged Author", role: :engineer, status: :idle})

      forged_authors = [
        %{"author_type" => "agent", "author_id" => agent.id},
        %{"author_type" => "system", "author_id" => "00000000-0000-0000-0000-000000000000"}
      ]

      for forged <- forged_authors do
        render_hook(view, "add_comment", %{
          "comment" => Map.put(forged, "body", "Forged authorship #{forged["author_type"]}")
        })
      end

      comments = Comments.list_comments(issue.id)
      assert length(comments) == 2
      assert Enum.all?(comments, &(&1.author_type == "user"))
      assert Enum.all?(comments, &(&1.author_id == current_user_id))
    end

    @tag membership_role: "admin"
    test "issue runtime can be paused and resumed from the issue page", %{issue: issue} do
      {:ok, issue} = Issues.update_issue(issue, %{status: :todo})

      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      # Admin menu items; Pause asks first (S10), Resume does not.
      doc = main_doc(html)
      assert text(doc, "#task-menu #tm-pause-t") == "Pause task"
      assert Floki.find(doc, "#task-menu #tm-resume") == []
      assert pushed(hd(Floki.find(doc, "#tm-pause-t"))) == nil

      html =
        view
        |> element("#tm-pause-c button.ic-y")
        |> render_click()

      assert html =~ "Issue paused"
      doc = main_doc(html)
      assert text(doc, "#plate .pt") == "Paused · no new runs"
      assert [_] = Floki.find(doc, "#plate .tav use[href='#i-pause']")
      assert Floki.find(doc, "#task-menu #tm-pause") == []
      assert Issues.issue_runtime_paused?(Issues.get_issue!(issue.id))

      {events, _total} =
        AuditTrail.list_company_events(current_company_id(),
          event_type: "issue_runtime_paused",
          resource_type: "issue",
          resource_id: issue.id
        )

      assert Enum.any?(events, &(&1.resource_id == issue.id))

      html =
        view
        |> element("#task-menu #tm-resume", "Resume task")
        |> render_click()

      assert html =~ "Issue resumed"
      refute text(main_doc(html), "#plate .pt") =~ "Paused"
      refute Issues.issue_runtime_paused?(Issues.get_issue!(issue.id))

      {events, _total} =
        AuditTrail.list_company_events(current_company_id(),
          event_type: "issue_runtime_resumed",
          resource_type: "issue",
          resource_id: issue.id
        )

      assert Enum.any?(events, &(&1.resource_id == issue.id))
    end
  end

  describe "Show - Inline Title Edit" do
    test "shows edit button for title", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      assert [button] =
               Floki.find(
                 main_doc(html),
                 "h1#ttl-h button.ttl-b[phx-click='start_editing'][phx-value-field='title']"
               )

      assert Floki.text(button) =~ issue.title
    end

    test "enters edit mode and saves title", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("button.ttl-b")
      |> render_click()

      doc = main_doc(view)
      assert [_] = Floki.find(doc, "form#ttl-f input#ttl-i[name='title']")
      assert text(doc, "form#ttl-f button[type='submit']") == "Save"
      assert text(doc, "form#ttl-f button[phx-click='cancel_editing']") == "Cancel"

      view
      |> form("form#ttl-f", %{"title" => "Updated Title"})
      |> render_submit()

      assert text(main_doc(view), "h1#ttl-h") == "Updated Title"
      assert_push_event(view, "toast", %{type: "success", message: "Title saved."})
      refute render(view) =~ "Title updated"
    end

    test "rejects empty title", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("button.ttl-b")
      |> render_click()

      view
      |> form("form#ttl-f", %{"title" => "   "})
      |> render_submit()

      assert render(view) =~ "Title cannot be empty"
    end

    test "cancels title editing", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("button.ttl-b")
      |> render_click()

      assert has_element?(view, "form#ttl-f")

      view
      |> element("form#ttl-f button[phx-click='cancel_editing']", "Cancel")
      |> render_click()

      refute has_element?(view, "form#ttl-f")
      refute render(view) =~ ~s(phx-submit="save_title")
    end
  end

  describe "Show - Inline Description Edit" do
    test "opens description editor from edit query param", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}?edit=description")
      doc = main_doc(html)

      assert [_] = Floki.find(doc, "#brief form#bed[phx-submit='save_description']")
      assert textarea_value(html, "#bed textarea#bed-i") == "Test description for the issue"
      assert Floki.find(doc, "#brief .brf-t") == []
    end

    test "opens owner brief repair scaffold from query param", %{issue: issue} do
      {:ok, issue} = Issues.update_issue(issue, %{title: "Improve onboarding quality"})

      {:ok, _view, html} =
        live(conn(), "/issues/#{issue.id}?edit=description&repair=owner_brief")

      assert [_] = Floki.find(main_doc(html), "form#bed[phx-submit='save_description']")

      description = textarea_value(html, "#bed textarea[name='description']")
      assert description =~ "Goal: Improve onboarding quality"
      assert description =~ "Definition of done:"
      assert description =~ "CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`):"
      assert description =~ "Missing signals:"
      refute description =~ "Test description for the issue"
    end

    test "returns to operations checklist after saving owner brief repair", %{issue: issue} do
      return_to = "/operations#runtime-launch-checklist"
      encoded_return_to = URI.encode_www_form(return_to)

      {:ok, view, _html} =
        live(
          conn(),
          "/issues/#{issue.id}?edit=description&repair=owner_brief&return_to=#{encoded_return_to}"
        )

      description = """
      Goal: Improve onboarding quality for trial users.
      Context: Activation drops when setup has no clear next step.
      Risk/constraint: Keep the launch cheap and observable before building more automation.
      Definition of done: CEO hands off a scoped onboarding fix with acceptance criteria.
      CEO first output (`[owner_update]`, `[handoff]`, or `[blocked]`): `[handoff]` to CTO with split tasks.
      Evidence: Use onboarding completion, first issue created, and runtime launch notes.
      """

      assert {:error, {:live_redirect, %{to: ^return_to}}} =
               view
               |> form("form#bed", %{"description" => description})
               |> render_submit()

      assert_push_event(view, "toast", %{type: "success", message: "Description saved."})

      assert {:ok, updated} = Issues.get_issue(issue.id)
      assert updated.description == description
    end

    test "ignores unsafe owner brief repair return paths", %{issue: issue} do
      encoded_return_to = URI.encode_www_form("https://evil.example/issues")

      {:ok, view, _html} =
        live(
          conn(),
          "/issues/#{issue.id}?edit=description&repair=owner_brief&return_to=#{encoded_return_to}"
        )

      html =
        view
        |> form("form#bed", %{
          "description" => "Updated description without unsafe redirect"
        })
        |> render_submit()

      assert is_binary(html)

      assert_push_event(view, "toast", %{
        type: "success",
        message: "Description saved."
      })

      refute html =~ "Description updated"

      assert {:ok, updated} = Issues.get_issue(issue.id)
      assert updated.description == "Updated description without unsafe redirect"
    end

    test "enters edit mode and saves description", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("#brief p.brf-t[phx-click='start_editing'][phx-value-field='description']")
      |> render_click()

      assert has_element?(view, "#brief form#bed[phx-submit='save_description']")

      view
      |> form("form#bed", %{"description" => "New description"})
      |> render_submit()

      assert text(main_doc(view), "#brief .brf-t") == "New description"
      assert_push_event(view, "toast", %{type: "success", message: "Description saved."})
      refute render(view) =~ "Description updated"
    end
  end

  describe "Show - Status popover" do
    test "shows status popover with valid transitions", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      options = Floki.find(main_doc(html), "#insp #pop-status button.po")

      # The current status first (it only closes), then the moves backlog allows.
      assert [current | moves] = options
      assert Floki.attribute(current, "aria-selected") == ["true"]
      assert pushed(current) == nil

      statuses = Enum.map(moves, &pushed/1)
      assert Enum.all?(statuses, &match?({"update_status", %{"status" => _}}, &1))
      statuses = Enum.map(statuses, fn {_event, %{"status" => status}} -> status end)
      # backlog can transition to todo, in_progress, blocked
      assert "todo" in statuses
      assert "in_progress" in statuses
      assert "blocked" in statuses
      refute "done" in statuses
    end

    test "valid status transition succeeds", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("#pop-status button.po", "To do")
      |> render_click()

      assert_push_event(view, "toast", %{type: "success", message: "Moved to To do."})
      refute render(view) =~ "Status updated to todo"
      assert text(main_doc(view), "#insp #pv-status") == "To do"

      updated = Issues.get_issue!(issue.id)
      assert updated.status == :todo
    end

    test "invalid status transition shows error", %{issue: _issue} do
      {:ok, issue} =
        create_issue(%{
          title: "Done Issue",
          description: "Test",
          status: :backlog
        })

      # backlog -> done is not a valid direct transition
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_click(view, "update_status", %{"status" => "done"})

      assert render(view) =~ "Invalid transition"
    end

    test "review gates block moving to review without delivery evidence" do
      {:ok, issue} =
        create_issue(%{
          title: "Needs evidence before review",
          description: "Owner request is clear.",
          status: :todo,
          priority: :medium
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_click(view, "update_status", %{"status" => "in_review"})

      html = render(view)
      assert html =~ "Review gates blocking status change"
      assert html =~ "Runtime verification"
      assert html =~ "Agent completion note"
      assert Issues.get_issue!(issue.id).status == :todo
    end

    test "review gates allow moving to review once delivery evidence exists" do
      {:ok, agent} =
        create_agent(%{
          name: "Evidence Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Evidence ready",
          description: "Owner request is clear.",
          status: :in_progress,
          priority: :medium
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          body:
            "[delivery] What happened: delivered the reviewable work. Files changed: review evidence. Evidence produced: review evidence artifact and completed runtime. Verification: runtime passed. Risks: none known. Current state: ready for review. Next decision: CTO review. Restart packet: CTO should inspect the review evidence artifact and completed runtime.",
          author_type: "agent",
          author_id: agent.id,
          issue_id: issue.id
        })

      Repo.insert!(%Run{
        agent_id: agent.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "process",
        continuation_summary: "Verification passed."
      })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: agent.id,
          kind: "document",
          title: "Review evidence",
          description: "Non-code review evidence."
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_click(view, "update_status", %{"status" => "in_review"})

      assert_push_event(view, "toast", %{type: "success", message: "Moved to In review."})
      refute render(view) =~ "Status updated to in_review"
      assert Issues.get_issue!(issue.id).status == :in_review
    end

    test "valid move to In progress confirms with a toast and persists", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_click(view, "update_status", %{"status" => "in_progress"})

      assert_push_event(view, "toast", %{type: "success", message: "Moved to In progress."})
      refute render(view) =~ "Status updated to in_progress"
      assert Issues.get_issue!(issue.id).status == :in_progress
    end

    test "approval gates block closing without CTO or CEO review decision" do
      {:ok, agent} =
        create_agent(%{
          name: "Delivery Agent",
          role: :engineer,
          status: :idle,
          adapter: :process,
          config: %{"command" => "echo"}
        })

      {:ok, issue} =
        create_issue(%{
          title: "Cannot close yet",
          description: "Owner request is clear.",
          status: :in_progress,
          priority: :medium
        })

      {:ok, _comment} =
        Comments.create_comment(%{
          body:
            "[delivery] What happened: delivered the work. Files changed: closure evidence. Evidence produced: closure evidence artifact and completed runtime. Verification: runtime passed. Risks: none known. Current state: ready for review. Next decision: CTO review. Restart packet: CTO should inspect the closure evidence artifact and completed runtime.",
          author_type: "agent",
          author_id: agent.id,
          issue_id: issue.id
        })

      Repo.insert!(%Run{
        agent_id: agent.id,
        issue_id: issue.id,
        company_id: issue.company_id,
        status: "completed",
        adapter: "process",
        continuation_summary: "Verification passed."
      })

      {:ok, _work_product} =
        WorkProducts.create_work_product(%{
          issue_id: issue.id,
          created_by_agent_id: agent.id,
          kind: "document",
          title: "Closure evidence",
          description: "Non-code closure evidence."
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      render_click(view, "update_status", %{"status" => "done"})

      html = render(view)
      assert html =~ "Approval gates blocking closure"
      assert html =~ "CTO/CEO review decision"
      assert Issues.get_issue!(issue.id).status == :in_progress
    end
  end

  describe "Show - Priority popover" do
    test "shows priority popover", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")

      priorities =
        html
        |> main_doc()
        |> Floki.find("#insp #pop-priority button.po")
        |> Enum.map(&pushed/1)
        |> Enum.flat_map(fn
          {"update_priority", %{"priority" => priority}} -> [priority]
          nil -> []
        end)

      # Every level but the current one (high) pushes update_priority.
      assert Enum.sort(priorities) == ["critical", "low", "medium"]
    end

    test "priority change succeeds", %{issue: issue} do
      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("#pop-priority button.po", "Low")
      |> render_click()

      assert_push_event(view, "toast", %{type: "success", message: "Priority saved."})
      refute render(view) =~ "Priority updated"
      assert text(main_doc(view), "#insp #pv-priority") == "Low"

      updated = Issues.get_issue!(issue.id)
      assert updated.priority == :low
    end
  end

  describe "Show - Owner" do
    test "shows the owner popover when no assignee", %{issue: issue} do
      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      # P10: nobody owns it; "Choose owner" opens the Owner popover (R-A68).
      assert text(doc, "#plate .pt b") == "Nobody owns this task"
      [choose] = Floki.find(doc, "#plate button.why-b.act[aria-controls='pop-owner']")
      assert Floki.text(choose) =~ "Choose owner"
      assert text(doc, "#insp #pv-owner") == "Nobody"
      assert [_] = Floki.find(doc, "#pop-owner form.pop-s[phx-change='search_assignee']")
      assert [_] = Floki.find(doc, "#pop-owner button.po[aria-selected='true']")
    end

    test "assigns an agent to the issue", %{issue: issue} do
      {:ok, agent} =
        create_agent(%{
          name: "Test Agent",
          role: :engineer,
          status: :idle
        })

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      view
      |> element("#pop-owner button.po", "Test Agent")
      |> render_click()

      html = render(view)
      assert_push_event(view, "toast", %{type: "success", message: "Owner saved."})
      refute html =~ "Assignee updated"
      assert text(main_doc(html), "#insp #pv-owner") == "Test Agent"

      updated = Issues.get_issue!(issue.id)
      assert updated.assignee_id == agent.id
    end

    test "unassigns an agent from the issue", %{issue: issue} do
      {:ok, agent} =
        create_agent(%{
          name: "Remove Me",
          role: :engineer,
          status: :running
        })

      {:ok, _} = Issues.update_issue(issue, %{assignee_id: agent.id})

      {:ok, view, _html} = live(conn(), "/issues/#{issue.id}")

      assert text(main_doc(view), "#insp #pv-owner") == "Remove Me"

      view
      |> element("#pop-owner button.po", "Nobody")
      |> render_click()

      html = render(view)
      assert_push_event(view, "toast", %{type: "success", message: "Owner removed."})
      refute html =~ "Assignee removed"
      assert text(main_doc(html), "#insp #pv-owner") == "Nobody"

      updated = Issues.get_issue!(issue.id)
      assert updated.assignee_id == nil
    end

    test "shows agent status badge when assigned", %{issue: issue} do
      {:ok, agent} =
        create_agent(%{
          name: "Busy Agent",
          role: :cto,
          status: :running
        })

      {:ok, _} = Issues.update_issue(issue, %{assignee_id: agent.id})

      {:ok, _view, html} = live(conn(), "/issues/#{issue.id}")
      doc = main_doc(html)

      assert text(doc, "#insp #pv-owner") == "Busy Agent"
      # The owner's availability word in the Owner popover.
      [option] = Floki.find(doc, "#pop-owner button.po[aria-selected='true']")
      assert text(option, "small") == "Working"
    end
  end

  describe "Show - PR row" do
    test "the PR row reads the PR once it is set", %{issue: issue} do
      {:ok, view, html} = live(conn(), "/issues/#{issue.id}")

      assert text(main_doc(html), "#insp #pr-pr.ui-advanced-only #pr-l") == "Set"

      html =
        view
        |> element("#pop-pr form#pr-form")
        |> render_submit(%{"url" => "123"})

      assert text(main_doc(html), "#insp #pv-pr #pr-l") == "PR #123"
      assert Issues.get_issue!(issue.id).github_pr_number == 123
    end
  end

  defp html_has_any?(html, labels) do
    Enum.any?(labels, &String.contains?(html, &1))
  end

  defp worker_role_labels do
    [
      "Product Manager",
      "Designer",
      "Researcher",
      "Marketer",
      "Content Strategist",
      "Sales Development",
      "Customer Support"
    ]
  end

  defp worker_lens_labels do
    [
      "Market and prioritization",
      "User journey and usability",
      "Evidence and uncertainty",
      "Positioning and demand",
      "Narrative and information architecture",
      "Buyer objections and qualification",
      "Support burden and failure modes"
    ]
  end
end
