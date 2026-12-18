defmodule CymphoWeb.ProjectLiveTest do
  use CymphoWeb.LiveCase, async: true

  import Phoenix.LiveViewTest
  import CymphoWeb.R3PageHelpers

  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.Projects
  alias Cympho.Repo
  alias Cympho.Secrets
  alias Cympho.Workspaces
  alias CymphoWeb.ConnCase

  describe "Project index" do
    test "renders operating health for project workstreams", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, project} =
        Projects.create_project(%{
          name: "Flow Project",
          description: "Owns the delivery flow.",
          prefix: "FLW",
          company_id: company.id
        })

      {:ok, _idle_project} =
        Projects.create_project(%{
          name: "Idle Project",
          prefix: "IDL",
          repo_url: "https://github.com/example/idle",
          company_id: company.id
        })

      {:ok, _goal} =
        Goals.create_goal(%{
          title: "Flow mission",
          company_id: company.id,
          project_id: project.id,
          goal_type: :mission
        })

      for status <- [:todo, :in_review, :blocked, :done] do
        {:ok, _issue} =
          Issues.create_issue(%{
            title: "Flow #{status}",
            company_id: company.id,
            project_id: project.id,
            status: status
          })
      end

      conn = live_session_conn(conn, user, company)
      {:ok, view, html} = live(conn, "/projects")

      # r3 (v7 L2): one list card of rows; the overview tiles and the workstream
      # panel are one Advanced strip.
      assert_r3_page(main_doc(view), page: "projects", h1: "Projects", kind: :root, primaries: 0)
      assert has_element?(view, "#projects-list-t", "Projects")
      assert has_element?(view, ".ui-advanced-only #project-health-t", "Workstream health")
      assert html =~ "3 open tasks across 2 active projects"
      # The "Project queue signals" panel restated Blocked/Review/No Repo from the
      # stat strip next to it; the strip is the single home for those counts now.
      refute html =~ "Project queue signals"
      assert html =~ "No repo"
      assert has_element?(view, "#projects-#{project.id} a.rt2[href='/projects/#{project.id}']")
      assert has_element?(view, "#projects-#{project.id} .lr-st", "1 blocked")
      assert has_element?(view, "#projects-#{project.id} .rm", "3 open")
      # The card's health values stay on the row: active goals and completion.
      assert has_element?(view, "#projects-#{project.id} .rm", "1 active goal")
      assert has_element?(view, "#projects-#{project.id} .lr-tr", "25% done")
      assert html =~ "No repository configured"

      menu = "#projects-#{project.id} .lr-acts .pj-attach-menu"
      assert has_element?(view, "#{menu} summary[aria-label='Attach to Flow Project']")

      assert Enum.map(Floki.find(main_doc(view), "#{menu} a"), &String.trim(Floki.text(&1))) ==
               ["Link", "Text note", "Document", "Media"]

      assert has_element?(
               view,
               "#projects-#{project.id} .lr-acts a[href='/issues?project_id=#{project.id}']"
             )

      refute html =~ "ember-"
    end

    test "a row keeps the exact completed count beside the percentage", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, project} =
        Projects.create_project(%{name: "Counted Project", prefix: "CNT", company_id: company.id})

      # 1 done + 1 cancelled reads "50% done", exactly like 50 done + 50 cancelled;
      # the count tells them apart (Advanced, like the old card's Done tile).
      for status <- [:done, :cancelled] do
        {:ok, _issue} =
          Issues.create_issue(%{
            title: "Counted #{status}",
            company_id: company.id,
            project_id: project.id,
            status: status
          })
      end

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects")

      assert has_element?(view, "#projects-#{project.id} .lr-tr", "50% done")
      assert has_element?(view, "#projects-#{project.id} .lr-tr .ui-advanced-only", "1/2 tasks")
      assert has_element?(view, "#projects-#{project.id} .rm", "0 open")
    end

    test "does not archive a project from another company", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn, %{role: "admin"})

      {:ok, other_company} =
        Cympho.Companies.create_company(%{
          name: "Other Project Company",
          slug: "other-project-company-#{System.unique_integer([:positive])}"
        })

      {:ok, other_project} =
        Projects.create_project(%{
          name: "Foreign Project",
          prefix: "FRGN",
          company_id: other_company.id
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects")

      html = render_click(view, "delete_project", %{"id" => other_project.id})

      assert html =~ "Project not found for this company."
      assert Projects.get_project!(other_project.id).status == :active
    end

    test "archives a current-company project and updates the visible state", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn, %{role: "admin"})

      {:ok, project} =
        Projects.create_project(%{
          name: "Archive Me",
          prefix: "ARCV",
          company_id: company.id
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects")

      html = render_click(view, "delete_project", %{"id" => project.id})

      assert html =~ "Project archived."
      assert html =~ "Archived"
      assert Projects.get_project!(project.id).status == :archived
    end
  end

  describe "New project" do
    test "creates projects inside the current company", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      conn = live_session_conn(conn, user, company)

      {:ok, view, html} = live(conn, "/projects/new")

      # r3 (v7 L3): a form pair; the Advanced setup checklist and the ? hints are gone.
      assert_r3_page(main_doc(view),
        page: "project-form",
        h1: "New project",
        kind: :deep,
        parent: "Projects",
        primaries: 1
      )

      refute html =~ "Project launch plan"
      refute html =~ "Operating boundary"
      refute html =~ "Workspace posture"
      refute html =~ "Setup checklist"
      refute html =~ "Create behavior"
      assert html =~ "Becomes the task ID prefix, like ACME-12."
      assert html =~ "Tasks can be filed under it right away."
      assert has_element?(view, "[data-ui-complex-page]")
      assert has_element?(view, "form#project-form.fpair")
      assert has_element?(view, "[data-testid='project-identifier-fields']")
      assert has_element?(view, "#project-form .ink button.pw[type='submit']", "Create project")

      assert has_element?(view, "input[name='project[name]']")
      assert has_element?(view, "input[name='project[prefix]']")

      refute has_element?(view, ".ui-advanced-only input[name='project[name]']")
      refute has_element?(view, ".ui-advanced-only input[name='project[prefix]']")
      refute has_element?(view, ".ui-advanced-only button[type='submit']")

      assert has_element?(
               view,
               "[data-testid='project-repository-field'].ui-advanced-only input[name='project[repo_url]']"
             )

      assert has_element?(
               view,
               "[data-testid='project-workspace-posture'].ui-advanced-only select[name='project[status]']"
             )

      refute has_element?(view, "[data-testid='project-setup-rail']")

      result =
        view
        |> form("form", %{
          "project" => %{
            "name" => "Customer Portal",
            "description" => "Second project for multi-project intake.",
            "prefix" => "CP",
            "status" => "active",
            "repo_url" => "https://github.com/example/customer-portal",
            "color" => "#d97757"
          }
        })
        |> render_submit()

      [project] = Projects.list_projects_by_company(company.id)
      assert project.name == "Customer Portal"
      assert project.company_id == company.id
      assert project.repo_url == "https://github.com/example/customer-portal"
      assert project.color == "#d97757"

      expected_path = "/projects/#{project.id}"
      assert {:error, {:live_redirect, %{to: ^expected_path}}} = result
    end

    test "ignores a forged company id", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, other_company} =
        Cympho.Companies.create_company(%{
          name: "Foreign New Project Company",
          slug: "foreign-new-project-#{System.unique_integer([:positive])}"
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects/new")

      render_submit(view, "save", %{
        "project" => %{
          "name" => "Scoped Project",
          "prefix" => "SCOP",
          "company_id" => other_company.id
        }
      })

      [project] = Projects.list_projects_by_company(company.id)
      assert project.name == "Scoped Project"
      assert Projects.list_projects_by_company(other_company.id) == []
    end
  end

  describe "Project control page" do
    test "renders show context and edits project settings in one page", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, project} =
        Projects.create_project(%{
          name: "AILogic",
          description: "Original description",
          prefix: "AIL",
          repo_url: "https://github.com/zaalipro/ailogic",
          company_id: company.id
        })

      {:ok, goal} =
        Goals.create_goal(%{
          title: "Ship autonomous project command",
          company_id: company.id,
          project_id: project.id,
          goal_type: :mission
        })

      {:ok, _issue} =
        Issues.create_issue(%{
          title: "Implement project command center",
          company_id: company.id,
          project_id: project.id,
          goal_id: goal.id,
          status: :in_progress
        })

      {:ok, _workspace} =
        Workspaces.create_project_workspace(%{
          name: "AILogic Workspace",
          company_id: company.id,
          project_id: project.id,
          cwd: "/tmp/ailogic"
        })

      {:ok, _secret} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "project",
          scope_id: project.id,
          key: "PROJECT_TOKEN",
          value: "secret-value",
          description: "Project env var"
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, html} = live(conn, "/projects/#{project.id}")

      # r3 (v7 L4): a deep page with the settings form as its one pair.
      assert_r3_page(main_doc(view),
        page: "project",
        h1: "AILogic",
        kind: :deep,
        parent: "Projects",
        primaries: 1
      )

      assert has_element?(view, "[data-testid='project-command']")
      # The command's metrics stay Advanced, as before: open, done %, review, blocked.
      assert has_element?(view, "[data-testid='project-command'] .ui-advanced-only .strip")
      assert has_element?(view, "[data-testid='project-health-strip'] .cell", "Open")
      assert has_element?(view, "[data-testid='project-health-strip'] .cell", "0%")
      assert has_element?(view, "[data-testid='project-readiness'].ui-advanced-only")
      assert has_element?(view, "[data-testid='project-goals']")
      refute html =~ "Project Overview"
      assert html =~ "Project work is moving through execution"
      refute html =~ "Execution readiness"
      refute html =~ "Mission control"
      assert html =~ "AILogic Workspace"
      assert html =~ "PROJECT_TOKEN"
      assert html =~ "Ship autonomous project command"
      assert html =~ "Project settings"
      assert html =~ "Environment variables"
      assert html =~ "Recent tasks"
      assert html =~ "Implement project command center"
      assert html =~ "Save changes"
      assert has_element?(view, "a[href='#project-settings']", "Edit")

      assert has_element?(
               view,
               "a[href='/issues/new?project_id=#{project.id}']",
               "New task in it"
             )

      assert has_element?(view, "[data-testid='project-status-field'].ui-advanced-only")

      assert has_element?(
               view,
               "[data-testid='project-settings-repository-field'].ui-advanced-only"
             )

      assert has_element?(view, "[data-testid='project-color-field'].ui-advanced-only")
      assert has_element?(view, "[data-testid='project-environment-variables'].ui-advanced-only")
      assert has_element?(view, "form#project-settings.fpair")
      refute html =~ "/projects/#{project.id}/edit"

      # Only /edit moves focus (and so the scroll) to the settings form on mount.
      refute has_element?(view, "form#project-settings[phx-mounted]")

      {:ok, edit_view, edit_html} = live(conn, "/projects/#{project.id}/edit")
      assert edit_html =~ "Project settings"
      assert edit_html =~ "Save changes"
      assert has_element?(edit_view, "form#project-settings[phx-mounted*='focus_first']")
      # /edit lands on the form with the head scrolled away: the sticky crumb and the
      # tab title say "Edit", and the head's Edit pill (a jump to this form) goes.
      assert has_element?(view, ".crumb [aria-current='page']", project.name)
      assert has_element?(edit_view, ".crumb [aria-current='page']", "Edit project")
      assert page_title(edit_view) =~ "Edit #{project.name}"
      refute has_element?(edit_view, "a[href='#project-settings']")

      view
      |> form("form[phx-submit='save']", %{
        "project" => %{
          "name" => "AILogic Ops",
          "description" => "Updated from the unified project page.",
          "prefix" => "AIL",
          "status" => "active",
          "repo_url" => "https://github.com/zaalipro/ailogic"
        }
      })
      |> render_submit()

      updated = Repo.reload!(project)
      assert updated.name == "AILogic Ops"
      assert updated.description == "Updated from the unified project page."
    end

    test "ignores a forged company id when saving project settings", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, other_company} =
        Cympho.Companies.create_company(%{
          name: "Foreign Project Save Company",
          slug: "foreign-project-save-#{System.unique_integer([:positive])}"
        })

      {:ok, project} =
        Projects.create_project(%{
          name: "Tenant Safe Project",
          prefix: "SAFE",
          company_id: company.id
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects/#{project.id}")

      render_submit(view, "save", %{
        "project" => %{
          "name" => "Tenant Safe Project Updated",
          "prefix" => "SAFE",
          "company_id" => other_company.id
        }
      })

      updated = Repo.reload!(project)
      assert updated.name == "Tenant Safe Project Updated"
      assert updated.company_id == company.id
      assert Projects.list_projects_by_company(other_company.id) == []
    end

    test "recent tasks carry High and Critical priority, and nothing for the rest", %{
      conn: conn
    } do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, project} =
        Projects.create_project(%{
          name: "Priority Project",
          prefix: "PRI",
          company_id: company.id
        })

      {:ok, urgent} =
        Issues.create_issue(%{
          title: "Urgent fix",
          company_id: company.id,
          project_id: project.id,
          priority: :critical
        })

      {:ok, routine} =
        Issues.create_issue(%{
          title: "Routine tidy",
          company_id: company.id,
          project_id: project.id,
          priority: :low
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects/#{project.id}")

      assert has_element?(view, "#pj-task-#{urgent.id} .lr-tr .prio", "Critical")
      refute has_element?(view, "#pj-task-#{routine.id} .prio")
    end

    test "adds project environment variables from the show page", %{conn: conn} do
      {_conn, user, company} = ConnCase.register_and_log_in_user(conn)

      {:ok, project} =
        Projects.create_project(%{
          name: "Env Project",
          prefix: "ENV",
          company_id: company.id
        })

      conn = live_session_conn(conn, user, company)
      {:ok, view, _html} = live(conn, "/projects/#{project.id}")

      view
      |> form("form[phx-submit='add_env']", %{
        "env" => %{"key" => "github_token", "value" => "secret-value"}
      })
      |> render_submit()

      assert {:ok, secret} =
               Secrets.get_secret_by_key(company.id, "GITHUB_TOKEN",
                 scope: "project",
                 scope_id: project.id
               )

      assert secret.scope == "project"
      assert render(view) =~ "GITHUB_TOKEN"
    end
  end

  test "the chosen colour swatch is pressed, ringed with tokens rather than an inline colour" do
    field = Phoenix.Component.to_form(%{"color" => "#5DB8A6"}, as: :project)[:color]

    doc =
      (&CymphoWeb.Components.ColorSwatchPicker.color_swatch_picker/1)
      |> Phoenix.LiveViewTest.render_component(field: field)
      |> Floki.parse_fragment!()

    assert Floki.attribute(doc, ~s(.swp-b[aria-pressed="true"]), "title") == ["Teal"]
    assert length(Floki.find(doc, ~s(.swp-b[aria-pressed="false"]))) == 7

    css = File.read!("assets/css/r3-pages/planning.css")

    assert css =~
             ~s|.swp-b[aria-pressed="true"]{border-color:var(--card);box-shadow:0 0 0 2px var(--ink)}|
  end

  test "keyboard focus on a colour swatch draws the focus ring" do
    css = File.read!("assets/css/r3-pages/planning.css")

    # The swatch's own hairline box-shadow outranks r3's global :focus-visible ring.
    assert css =~
             ~r/\.swp-b:focus-visible\{box-shadow:0 0 0 2px var\(--focus-gap\),0 0 0 4px var\(--focus-ring\)\}/
  end

  defp live_session_conn(conn, user, company) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end
end
