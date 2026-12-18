defmodule CymphoWeb.ProjectContextLiveTest do
  use CymphoWeb.LiveCase, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn, only: [get_resp_header: 2]

  alias Cympho.{Companies, ProjectResources, Projects}
  alias CymphoWeb.ConnCase

  # A real 1x1 transparent PNG.
  defp png_bytes,
    do:
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII="
      )

  defp pdf_bytes, do: "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<<>>\n%%EOF\n"

  defp mp4_bytes,
    do:
      <<0, 0, 0, 24, "ftyp", "isom", 0, 0, 0, 0, "isom", "iso2", 0, 0, 0, 8, "free", 0, 0, 0, 0>>

  # A short silent AAC recording in an M4A container, gzip-compressed.
  defp m4a_bytes do
    """
    H4sIAAAAAAACA5VSvUoDQRCevSRqYZHCoEXAExQEsUuCjaCk0MbKn0JszuwdOXObO3YnQa1SWPgY6e1t
    bH0VwdoncHaSI3snBFx2mflmZme/mVkAaEb4lF20Tn0AD6yMTdqh0yb8otJ0DACJGvclFFblm4XgvVii
    GFXGJ7B0eXThDXUwIP0OB/xmZUl2tol/vyvOlIwDUnwly3Vtc+j1J4PDvkx07jHpaOhGXhKW58FQJiHH
    /Kh4GJGsG1VIuitn9qbUYeTQWx/pxJ/r7wbvE5IPBo10Ym5V1gr+lCSgvqAKndBIwyOZTCZ75KyS3Dxp
    sPNjYk+NLLXG680XrJAmPGaJaByWhE3PwRuEn0tNpZhe6uB9NQ4fbRtRs8xZlodxPJJoq2irEPNqdtzW
    0jh0kGWJe2ktTgzy30tTbquK+m5rruifcFvR2j04mtmr1l/15kVgJLHEponazpG/jQ3D+Z0pvyEDFFv+
    qj2EuyrSlvABkhTFMZTSelPBKYmmznvU/QUd00DqXwMAAA==
    """
    |> Base.decode64!(ignore: :whitespace)
    |> :zlib.gunzip()
  end

  defp markdown_bytes,
    do: File.read!(Path.expand("../../fixtures/agent_outputs/engineer_good.md", __DIR__))

  defp upload_entry(name, type, content) do
    %{
      name: name,
      content: content,
      size: byte_size(content),
      type: type,
      last_modified: 1_700_000_000_000
    }
  end

  # Fresh signed-in conn whose session company is `company` with `role`.
  defp session_conn_for(company, role) do
    {_conn, user, _own} = ConnCase.register_and_log_in_user(build_conn(), %{role: "member"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: role})

    build_conn()
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end

  defp live_session_conn(conn, user, company) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end

  setup %{conn: conn} do
    {_conn, admin, company} = ConnCase.register_and_log_in_user(conn, %{role: "admin"})

    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(%{
        name: "Context Project #{n}",
        prefix: "CTX",
        company_id: company.id
      })

    admin_conn = live_session_conn(conn, admin, company)
    %{admin: admin, company: company, project: project, admin_conn: admin_conn}
  end

  defp show_path(project, query \\ ""), do: "/projects/#{project.id}#{query}"

  describe "Attach navigation" do
    test "index rows offer all four kinds as real links that open the matching form",
         %{admin_conn: conn, project: project} do
      {:ok, view, _html} = live(conn, "/projects")

      assert has_element?(view, "details#project-attach-menu-#{project.id}")

      for kind <- ~w(link note document media) do
        assert has_element?(
                 view,
                 "details#project-attach-menu-#{project.id} a[href='/projects/#{project.id}?attach=#{kind}#project-context-form']"
               ),
               "missing #{kind} attach link"
      end

      assert {:error, {:live_redirect, %{to: redirect_to}}} =
               element(view, "details#project-attach-menu-#{project.id} a[href*='attach=link']")
               |> render_click()

      assert redirect_to == "/projects/#{project.id}?attach=link#project-context-form"

      {:ok, show_view, _html} =
        follow_redirect({:error, {:live_redirect, %{to: redirect_to}}}, conn, redirect_to)

      assert has_element?(show_view, "form#project-context-form")
      assert has_element?(show_view, "#project-context-form[phx-mounted*='focus']")
      assert render(show_view) =~ "Link"
      assert has_element?(show_view, "input[name='resource[name]']")
      assert has_element?(show_view, "input[name='resource[url]']")
      assert has_element?(show_view, "textarea[name='resource[description]']")
    end

    test "each show menu choice patches to just that form", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project))

      assert has_element?(view, "details#project-context-attach-menu")

      for {kind, label} <- [
            {"link", "Link"},
            {"note", "Text note"},
            {"document", "Document"},
            {"media", "Media"}
          ] do
        link =
          "details#project-context-attach-menu a[href='/projects/#{project.id}?attach=#{kind}#project-context-form']"

        # The show menu patches in place (never a live_redirect/navigate).
        assert has_element?(view, "#{link}[data-phx-link='patch']")

        html =
          element(view, link)
          |> render_click()

        assert is_binary(html) and html =~ "project-context-form"
        assert has_element?(view, "form#project-context-form")
        assert render(view) =~ label
        assert has_element?(view, "#project-context-form[phx-mounted*='focus']")
        # Only the selected form is open: patching away closes/replaces it.
        render_patch(view, show_path(project))
        refute has_element?(view, "form#project-context-form")
      end
    end

    test "unsupported attach values are ignored and /edit focus is respected", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=bogus"))
      refute has_element?(view, "form#project-context-form")
      assert has_element?(view, "[data-testid='project-context']")

      {:ok, edit_view, _html} = live(conn, "/projects/#{project.id}/edit?attach=link")
      assert has_element?(edit_view, "form#project-settings[phx-mounted*='focus_first']")
      refute has_element?(edit_view, "#project-context-form[phx-mounted*='focus']")
    end

    test "menu disclosures start closed with an open-state guard", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _html} = live(conn, "/projects")
      html = render(view)

      doc = Floki.parse_fragment!(html)
      _ = html
      menu = Floki.find(doc, "details#project-attach-menu-#{project.id}")
      assert length(menu) == 1
      assert Floki.attribute(menu, "open") == []
      assert Floki.attribute(menu, "phx-mounted") |> hd() =~ "ignore_attrs"
    end
  end

  describe "link and note saving" do
    test "saves a link with description and shows the server key", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=link"))

      # The automatic ID preview appears once a name exists.
      view
      |> form("#project-context-form", %{
        "resource" => %{"name" => "Production URL", "url" => "https://example.com/app"}
      })
      |> render_change()

      assert render(view) =~ "production-url"

      view
      |> form("#project-context-form", %{
        "resource" => %{
          "name" => "Production URL",
          "description" => "Our live site",
          "url" => "https://example.com/app?x=1"
        }
      })
      |> render_submit()

      assert_push_event(view, "toast", %{type: "success", message: "Attached."})

      assert [resource] = ProjectResources.list(company.id, project.id)
      assert resource.kind == :link
      assert resource.key == "production-url"
      assert resource.description == "Our live site"

      html = render(view)
      assert html =~ "Production URL"
      assert html =~ "production-url"
      assert html =~ "Our live site"
      assert has_element?(view, "a[href='https://example.com/app?x=1'][target='_blank']", "Open")
      refute has_element?(view, "form#project-context-form")
    end

    test "invalid link URL reports beside the form and keeps the draft", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=link"))

      view
      |> form("#project-context-form", %{
        "resource" => %{"name" => "Bad Site", "url" => "not a url"}
      })
      |> render_submit()

      assert ProjectResources.list(company.id, project.id) == []
      html = render(view)
      assert html =~ "is not a valid URL"
      assert has_element?(view, "input[name='resource[name]'][value='Bad Site']")
    end

    test "saves a plain-text note readable in a closed disclosure", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=note"))

      view
      |> form("#project-context-form", %{
        "resource" => %{
          "name" => "Launch checklist",
          "description" => "Before launch",
          "body" => "Ship it\nThen announce"
        }
      })
      |> render_submit()

      assert_push_event(view, "toast", %{type: "success", message: "Attached."})

      assert [resource] = ProjectResources.list(company.id, project.id)
      assert resource.kind == :note
      assert resource.key == "launch-checklist"

      assert has_element?(view, "details#project-context-note-#{resource.id}")
      doc = Floki.parse_fragment!(render(view))
      note_details = Floki.find(doc, "details#project-context-note-#{resource.id}")
      assert Floki.attribute(note_details, "open") == []
      assert Floki.text(Floki.find(note_details, ".pj-ctx-body")) == "Ship it\nThen announce"
      assert Floki.text(Floki.find(doc, ".pj-ctx-desc")) == "Before launch"
    end
  end

  describe "file uploads" do
    test "rejected entries can be removed or cleared by switching kinds", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _} = live(conn, show_path(project, "?attach=document"))

      for action <- [:remove, :switch] do
        upload =
          file_input(view, "#project-context-form", :context_file, [
            upload_entry("pixel.png", "image/png", png_bytes())
          ])

        assert {:error, _} = render_upload(upload, "pixel.png")
        assert has_element?(view, "#project-context-form .pj-file-error", "not accepted")

        assert has_element?(view, "#project-context-form button[type=submit][disabled]")
        assert has_element?(view, "button[phx-click=cancel_context_upload]:not([disabled])")
        assert has_element?(view, "button[phx-click=close_context_form]:not([disabled])")

        case action do
          :remove ->
            view |> element("button[phx-click='cancel_context_upload']") |> render_click()

          :switch ->
            render_patch(view, show_path(project, "?attach=media"))
        end

        refute has_element?(view, "#project-context-form .pj-upload-row")
        refute has_element?(view, "#project-context-form .pj-file-error")
        assert has_element?(view, "#project-context-form button[type=submit]:not([disabled])")
      end
    end

    test "media accepts M4A and a valid upload clears a missing-file error", %{
      admin_conn: conn,
      project: project,
      company: company
    } do
      {:ok, view, _} = live(conn, show_path(project, "?attach=media"))
      view |> form("#project-context-form") |> render_submit()
      assert has_element?(view, "#project-context-form .pj-file-error", "Choose a file")

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Voice.m4a", "audio/mp4", m4a_bytes())
        ])

      assert render_upload(upload, "Voice.m4a") =~ "100%"
      refute has_element?(view, "#project-context-form .pj-file-error")
      view |> form("#project-context-form") |> render_submit()
      assert [%{name: "Voice", id: id}] = ProjectResources.list(company.id, project.id)
      assert {:ok, saved} = ProjectResources.get_for_download(company.id, project.id, id)
      assert saved.data == m4a_bytes()
    end

    test "live validation checks name length and permits a filename-derived title", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Guide.md", "text/markdown", markdown_bytes())
        ])

      assert render_upload(upload, "Guide.md") =~ "100%"

      view
      |> form("#project-context-form", resource: %{name: String.duplicate("x", 256)})
      |> render_change()

      assert has_element?(
               view,
               "#project-context-form input[name='resource[name]'][aria-invalid='true']"
             )

      assert has_element?(view, "#project-context-form", "255")

      view
      |> form("#project-context-form", resource: %{name: "", description: "Guide"})
      |> render_change()

      refute has_element?(
               view,
               "#project-context-form input[name='resource[name]'][aria-invalid='true']"
             )
    end

    test "archiving via settings clears the open composer and upload", %{
      admin_conn: conn,
      project: project
    } do
      {:ok, view, _} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Guide.md", "text/markdown", markdown_bytes())
        ])

      assert render_upload(upload, "Guide.md") =~ "100%"
      view |> form("#project-settings", project: %{status: "archived"}) |> render_submit()
      assert Projects.get_project!(project.id).status == :archived
      refute has_element?(view, "#project-context-form")
      refute has_element?(view, "#project-context-attach-menu")
      view |> form("#project-settings", project: %{status: "active"}) |> render_submit()
      render_patch(view, show_path(project, "?attach=document"))
      assert has_element?(view, "#project-context-form input[type=file]")
      refute has_element?(view, "#project-context-form .pj-upload-row")
    end

    test "correcting a description saves the original upload without reselecting it", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Guide.md", "text/markdown", markdown_bytes())
        ])

      assert render_upload(upload, "Guide.md") =~ "100%"

      submit = fn description ->
        view
        |> form("#project-context-form", resource: %{description: description})
        |> render_submit()
      end

      assert submit.(String.duplicate("x", 2001)) =~ "2000"
      assert ProjectResources.list(company.id, project.id) == []
      assert has_element?(view, "#project-context-form .pj-upload-row", "Guide.md")
      assert has_element?(view, "#project-context-form button[type=submit]:not([disabled])")
      submit.("Shorter description")
      assert [resource] = ProjectResources.list(company.id, project.id)
      assert resource.description == "Shorter description"
      assert {:ok, saved} = ProjectResources.get_for_download(company.id, project.id, resource.id)
      assert saved.data == markdown_bytes()
    end

    test "uploads a PDF document with progress, then serves the private download", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=document"))
      assert has_element?(view, "input[type='file']")

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Brand Guide.pdf", "application/pdf", pdf_bytes())
        ])

      html = render_upload(upload, "Brand Guide.pdf", 50)
      assert html =~ "Brand Guide.pdf"
      assert html =~ "50%"
      assert has_element?(view, "#project-context-form button[type=submit][disabled]")
      assert has_element?(view, "button[phx-click=cancel_context_upload]:not([disabled])")
      assert has_element?(view, "button[phx-click=close_context_form]:not([disabled])")

      html = render_upload(upload, "Brand Guide.pdf", 50)
      assert html =~ "100%"
      assert has_element?(view, "#project-context-form button[type=submit]:not([disabled])")

      view
      |> form("#project-context-form", %{
        "resource" => %{"name" => "Brand guide", "description" => "Identity rules"}
      })
      |> render_submit()

      assert_push_event(view, "toast", %{type: "success", message: "Attached."})

      assert [resource] = ProjectResources.list(company.id, project.id)
      assert resource.kind == :document
      assert resource.filename == "Brand Guide.pdf"
      assert resource.key == "brand-guide"
      assert render(view) =~ "Brand Guide.pdf"

      download_path = "/projects/#{project.id}/context/#{resource.id}/download"
      assert has_element?(view, "a[href='#{download_path}']")

      dl_conn = session_conn_for(company, "viewer")
      downloaded = get(dl_conn, download_path)
      assert response(downloaded, 200) == pdf_bytes()
      assert get_resp_header(downloaded, "x-content-type-options") == ["nosniff"]
    end

    test "uploads real markdown, image and video files and derives titles from filenames", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project))

      cases = [
        {"document", "engineer_good.md", "text/markdown", markdown_bytes(), :document,
         "engineer_good"},
        {"media", "pixel.png", "image/png", png_bytes(), :media, "pixel"},
        {"media", "clip.mp4", "video/mp4", mp4_bytes(), :media, "clip"}
      ]

      for {kind, filename, type, bytes, expected_kind, expected_name} <- cases do
        render_patch(view, show_path(project, "?attach=#{kind}"))

        upload =
          file_input(view, "#project-context-form", :context_file, [
            upload_entry(filename, type, bytes)
          ])

        assert render_upload(upload, filename) =~ "100%"

        view
        |> form("#project-context-form", %{"resource" => %{"description" => "From test"}})
        |> render_submit()

        resources = ProjectResources.list(company.id, project.id)
        resource = Enum.find(resources, &(&1.filename == filename))

        assert resource,
               "expected #{filename} saved, got #{inspect(Enum.map(resources, & &1.filename))}"

        assert resource.kind == expected_kind
        assert resource.name == expected_name
        assert resource.file_size == byte_size(bytes)

        {:ok, stored} =
          ProjectResources.get_for_download(company.id, project.id, resource.id)

        assert stored.data == bytes
      end
    end

    test "cancelling a selected upload and closing the form leaves nothing behind", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Brand Guide.pdf", "application/pdf", pdf_bytes())
        ])

      picker = "#project-context-form .pj-drop-label:not([hidden]) input[type=file]"
      assert has_element?(view, picker)
      render_upload(upload, "Brand Guide.pdf", 40)
      refute has_element?(view, picker)
      assert has_element?(view, "#project-context-form .pj-drop-label[hidden] input[type=file]")
      assert has_element?(view, "#project-context-form .pj-upload-row", "Brand Guide.pdf")

      element(view, "#project-context-form button[phx-click='cancel_context_upload']")
      |> render_click()

      refute render(view) =~ "Brand Guide.pdf"
      assert has_element?(view, picker)
      assert ProjectResources.list(company.id, project.id) == []

      # Drafts reset when the form is closed and reopened.
      render_patch(view, show_path(project, "?attach=link"))

      view
      |> form("#project-context-form", %{"resource" => %{"name" => "Draft name"}})
      |> render_change()

      element(view, "#project-context-form button[phx-click='close_context_form']")
      |> render_click()

      refute has_element?(view, "form#project-context-form")

      render_patch(view, show_path(project, "?attach=link"))
      refute has_element?(view, "input[name='resource[name]'][value='Draft name']")
    end

    test "changing kind resets the draft", %{admin_conn: conn, project: project} do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=link"))

      view
      |> form("#project-context-form", %{"resource" => %{"name" => "Link draft"}})
      |> render_change()

      render_patch(view, show_path(project, "?attach=note"))

      assert has_element?(view, "form#project-context-form")
      assert render(view) =~ "Text note"
      refute has_element?(view, "input[name='resource[name]'][value='Link draft']")
    end

    test "draft resets when patching to a different project, unrelated updates keep it", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, other} =
        Projects.create_project(%{
          name: "Other Context #{System.unique_integer([:positive])}",
          prefix: "OTH",
          company_id: company.id
        })

      {:ok, view, _html} = live(conn, show_path(project, "?attach=link"))

      view
      |> form("#project-context-form", %{"resource" => %{"name" => "Keep me"}})
      |> render_change()

      # Unrelated project update must preserve the draft.
      {:ok, renamed} = Projects.update_project(project, %{name: "Context Project Renamed"})
      send(view.pid, {:project_updated, renamed})
      assert render(view) =~ "Context Project Renamed"
      assert has_element?(view, "input[name='resource[name]'][value='Keep me']")

      # Patching to another project drops the draft entirely.
      render_patch(view, show_path(other, "?attach=link"))
      refute has_element?(view, "input[name='resource[name]'][value='Keep me']")
    end

    test "upload does not cross project or kind; draft does not survive either", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, other} =
        Projects.create_project(%{
          name: "Upload Other #{System.unique_integer([:positive])}",
          prefix: "UPO",
          company_id: company.id
        })

      {:ok, view, _html} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("Guide.pdf", "application/pdf", pdf_bytes())
        ])

      render_upload(upload, "Guide.pdf")

      # Kind change resets the upload (document accept config is replaced).
      render_patch(view, show_path(project, "?attach=media"))
      refute render(view) =~ "Guide.pdf"
      assert ProjectResources.list(company.id, project.id) == []
      assert ProjectResources.list(company.id, other.id) == []

      # A fresh upload on the new kind, then patching projects, drops it too.
      upload2 =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("clip.mp4", "video/mp4", mp4_bytes())
        ])

      assert render_upload(upload2, "clip.mp4") =~ "100%"

      [accept] =
        render(view)
        |> Floki.parse_fragment!()
        |> Floki.attribute("#project-context-form input[type=file]", "accept")

      assert ".mp4" in String.split(accept, ",")
      assert ".m4a" in String.split(accept, ",")

      render_patch(view, show_path(other, "?attach=media"))
      refute render(view) =~ "clip.mp4"
      assert ProjectResources.list(company.id, project.id) == []
      assert ProjectResources.list(company.id, other.id) == []
    end

    test "rejects unsupported files with feedback beside the form", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, view, _html} = live(conn, show_path(project, "?attach=document"))

      upload =
        file_input(view, "#project-context-form", :context_file, [
          upload_entry("pixel.png", "image/png", png_bytes())
        ])

      # A media file in the document form: either rejected at upload time
      # (accept) or on save by the context — never persisted.
      result = render_upload(upload, "pixel.png")

      if match?({:error, _}, result) do
        assert render(view) =~ "not accepted"
      else
        view
        |> form("#project-context-form", %{"resource" => %{"name" => "Wrong area"}})
        |> render_submit()

        assert render(view) =~ "not accepted"
      end

      assert ProjectResources.list(company.id, project.id) == []
    end

    test "saved references survive a remount", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, _resource} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          description: "Live",
          url: "https://example.com/"
        })

      {:ok, view, _html} = live(conn, show_path(project))
      assert render(view) =~ "Production URL"

      # Remount with a brand-new LiveView (fresh mount, same session).
      {:ok, remounted, _html} = live(conn, show_path(project))
      html = render(remounted)
      assert html =~ "Production URL"
      assert html =~ "production-url"
    end
  end

  describe "roles, archive and tenancy" do
    test "member can attach and read but cannot remove, even forged", %{
      admin_conn: _admin_conn,
      company: company,
      project: project
    } do
      {:ok, link} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          url: "https://example.com/"
        })

      member_conn = session_conn_for(company, "member")
      {:ok, view, _html} = live(member_conn, show_path(project))

      assert has_element?(view, "details#project-context-attach-menu")
      assert render(view) =~ "Production URL"
      refute has_element?(view, "button[phx-click='delete_context_resource']")

      # Members can attach.
      render_patch(view, show_path(project, "?attach=note"))

      view
      |> form("#project-context-form", %{
        "resource" => %{"name" => "Member note", "body" => "hello"}
      })
      |> render_submit()

      assert ProjectResources.get(company.id, project.id, link.id) |> elem(0) == :ok

      assert Enum.map(ProjectResources.list(company.id, project.id), & &1.name)
             |> Enum.member?("Member note")

      # Forged removal by a member is refused server-side with ONE denial:
      # the manager toast (no duplicate generic hook flash).
      html = render_click(view, "delete_context_resource", %{"id" => link.id})
      refute html =~ "does not allow that action"
      refute html =~ "Only a manager can remove attached references."

      assert_push_event(view, "toast", %{
        type: "error",
        message: "Only a manager can remove attached references."
      })

      refute_push_event(view, "toast", %{type: "error"}, 0)
      assert {:ok, _} = ProjectResources.get(company.id, project.id, link.id)
    end

    test "viewer reads and downloads but cannot attach or remove, even forged", %{
      company: company,
      project: project
    } do
      {:ok, link} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          url: "https://example.com/"
        })

      viewer_conn = session_conn_for(company, "viewer")
      {:ok, view, _html} = live(viewer_conn, show_path(project))

      assert render(view) =~ "Production URL"
      refute has_element?(view, "details#project-context-attach-menu")
      refute has_element?(view, "button[phx-click='delete_context_resource']")

      {:ok, view2, _html} = live(viewer_conn, show_path(project, "?attach=link"))
      refute has_element?(view2, "form#project-context-form")

      html =
        render_submit(view2, "save_context_resource", %{
          "resource" => %{
            "name" => "Forged",
            "url" => "https://example.com/forged"
          }
        })

      # ONE denial beside the (closed) shelf; nothing persisted.
      assert html =~ "does not allow that action"
      assert length(ProjectResources.list(company.id, project.id)) == 1
      assert [only] = ProjectResources.list(company.id, project.id)
      assert only.id == link.id

      # Viewer forged removal gets the single manager denial (the RBAC hook
      # itself allows the write events through to the handler, which checks
      # manager? fresh) and nothing is deleted.
      html = render_click(view2, "delete_context_resource", %{"id" => link.id})
      refute html =~ "Only a manager can remove attached references."
      refute html =~ "does not allow that action"

      assert_push_event(view2, "toast", %{
        type: "error",
        message: "Only a manager can remove attached references."
      })

      refute_push_event(view2, "toast", %{type: "error"}, 0)
      assert {:ok, _} = ProjectResources.get(company.id, project.id, link.id)

      # Index hides the attach menu for viewers too.
      {:ok, index_view, _html} = live(viewer_conn, "/projects")
      refute has_element?(index_view, "details#project-attach-menu-#{project.id}")
    end

    test "manager removes with confirmation affordance and toast", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, link} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          url: "https://example.com/"
        })

      {:ok, view, _html} = live(conn, show_path(project))

      assert has_element?(
               view,
               "#project-context-#{link.id} button[phx-click='delete_context_resource'][data-confirm]"
             )

      render_click(view, "delete_context_resource", %{"id" => Ecto.UUID.generate()})
      assert_push_event(view, "toast", %{type: "error", message: "That reference was not found."})
      refute_push_event(view, "toast", %{type: "error"}, 0)
      refute has_element?(view, "#project-context [role=alert]")

      element(view, "#project-context-#{link.id} button[phx-click='delete_context_resource']")
      |> render_click()

      assert_push_event(view, "toast", %{type: "success", message: "Removed."})
      refute has_element?(view, "#project-context [role=alert]")
      assert ProjectResources.list(company.id, project.id) == []
      refute render(view) =~ "Production URL"
    end

    test "archived projects refuse attach but managers may still remove", %{
      company: company,
      project: project
    } do
      {:ok, link} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          url: "https://example.com/"
        })

      {:ok, _} = Projects.archive_project(project)

      admin_conn = session_conn_for(company, "admin")
      {:ok, view, _html} = live(admin_conn, show_path(project, "?attach=link"))
      refute has_element?(view, "details#project-context-attach-menu")
      refute has_element?(view, "form#project-context-form")
      assert render(view) =~ "Production URL"

      # Forged create on the archived project fails closed.
      render_submit(view, "save_context_resource", %{
        "resource" => %{"name" => "Late", "url" => "https://example.com/late"}
      })

      assert has_element?(view, "#project-context [role=alert]", "This project is archived")
      assert length(ProjectResources.list(company.id, project.id)) == 1

      # Manager removal still works on archived projects.
      assert has_element?(
               view,
               "#project-context-#{link.id} button[phx-click='delete_context_resource']"
             )

      element(view, "#project-context-#{link.id} button[phx-click='delete_context_resource']")
      |> render_click()

      assert ProjectResources.list(company.id, project.id) == []
    end

    test "cross-company mounts and forged ids fail closed", %{
      admin_conn: conn,
      company: company,
      project: project
    } do
      {:ok, _link} =
        ProjectResources.create(company.id, project.id, %{
          kind: "link",
          name: "Production URL",
          url: "https://example.com/"
        })

      {:ok, other_company} =
        Companies.create_company(%{
          name: "Other #{System.unique_integer([:positive])}",
          slug: "other-ctx-#{System.unique_integer([:positive])}"
        })

      {:ok, other_project} =
        Projects.create_project(%{
          name: "Foreign",
          prefix: "FRN",
          company_id: other_company.id
        })

      {:ok, foreign_link} =
        ProjectResources.create(other_company.id, other_project.id, %{
          kind: "link",
          name: "Foreign URL",
          url: "https://foreign.example.com/"
        })

      # A user of another company cannot mount this project's page at all.
      foreign_conn = session_conn_for(other_company, "admin")

      assert {:error, {:live_redirect, %{to: "/projects"}}} =
               live(foreign_conn, show_path(project))

      # Forged cross-company removal id does nothing.
      {:ok, view, _html} = live(conn, show_path(project))
      html = render_click(view, "delete_context_resource", %{"id" => foreign_link.id})
      refute html =~ "That reference was not found."
      assert_push_event(view, "toast", %{type: "error", message: "That reference was not found."})
      refute_push_event(view, "toast", %{type: "error"}, 0)
      assert {:ok, _} = ProjectResources.get(other_company.id, other_project.id, foreign_link.id)

      # Forged hidden fields via a direct event cannot redirect the write:
      # only the mounted project's kind/name/description/url survive.
      render_patch(view, show_path(project, "?attach=link"))

      html =
        render_submit(view, "save_context_resource", %{
          "resource" => %{
            "name" => "Scoped Link",
            "url" => "https://example.com/scoped",
            "project_id" => other_project.id,
            "company_id" => other_company.id,
            "kind" => "media",
            "key" => "hacked-key"
          }
        })

      assert html =~ "Scoped Link"
      assert ProjectResources.list(other_company.id, other_project.id) |> length() == 1

      assert [_first, scoped] = ProjectResources.list(company.id, project.id)
      assert scoped.kind == :link
      assert scoped.key == "scoped-link"
      assert ProjectResources.list(other_company.id, other_project.id) |> length() == 1

      # Downloads stay private across companies.
      assert {:ok, doc} =
               ProjectResources.create(
                 company.id,
                 project.id,
                 %{kind: "document", name: "Guide"},
                 %Plug.Upload{
                   path: write_tmp("guide.txt", "hello"),
                   filename: "guide.txt",
                   content_type: "text/plain"
                 }
               )

      path = "/projects/#{project.id}/context/#{doc.id}/download"
      assert response(get(session_conn_for(other_company, "admin"), path), 404)
      assert response(get(build_conn(), path), 302)
    end
  end

  defp write_tmp(name, content) do
    path = Path.join(System.tmp_dir!(), "ctx-#{System.unique_integer([:positive])}-#{name}")
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)
    path
  end
end
