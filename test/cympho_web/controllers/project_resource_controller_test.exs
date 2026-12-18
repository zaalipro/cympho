defmodule CymphoWeb.ProjectResourceControllerTest do
  use CymphoWeb.ConnCase, async: false

  alias Cympho.{Companies, ProjectResources, Projects}

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp} do
    {_conn, _user, company} = register_and_log_in_user(conn, %{role: "member"})

    {:ok, other_company} =
      Companies.create_company(%{
        name: "Other #{System.unique_integer([:positive])}",
        slug: "other-#{System.unique_integer([:positive])}"
      })

    n = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create_project(%{name: "Web #{n}", prefix: "WC", company_id: company.id})

    {:ok, other_project} =
      Projects.create_project(%{name: "Local #{n}", prefix: "WL", company_id: company.id})

    {:ok, foreign_project} =
      Projects.create_project(%{
        name: "Foreign #{n}",
        prefix: "WF",
        company_id: other_company.id
      })

    %{
      company: company,
      other_company: other_company,
      project: project,
      other_project: other_project,
      foreign_project: foreign_project,
      tmp: tmp
    }
  end

  defp upload(tmp, filename, content_type, bytes) do
    path = Path.join(tmp, "up-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    %Plug.Upload{path: path, filename: filename, content_type: content_type}
  end

  defp download_path(project_id, id),
    do: ~p"/projects/#{project_id}/context/#{id}/download"

  # Fresh signed-in conn whose session company is `company` with `role`.
  defp auth_conn(company, role) do
    {conn, user, _own} = register_and_log_in_user(build_conn(), %{role: "member"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: company.id, role: role})

    conn
    |> delete_req_header("authorization")
    |> Plug.Test.init_test_session(%{user_id: user.id, company_id: company.id})
  end

  test "authenticated download serves file privately with safe headers via send_download",
       %{company: company, project: project, tmp: tmp} do
    assert {:ok, doc} =
             ProjectResources.create(
               company.id,
               project.id,
               %{kind: "document", name: "Brand guide"},
               upload(tmp, "Brand Guide.pdf", "application/pdf", "%PDF-bytes")
             )

    conn = get(auth_conn(company, "member"), download_path(project.id, doc.id))
    assert response(conn, 200) == "%PDF-bytes"
    assert get_resp_header(conn, "content-type") |> List.first() =~ "application/octet-stream"

    disposition = get_resp_header(conn, "content-disposition") |> List.first()
    assert disposition =~ "attachment"
    assert disposition =~ "Brand%20Guide.pdf" or disposition =~ "Brand Guide.pdf"
    assert get_resp_header(conn, "cache-control") |> List.first() =~ "private"
    assert get_resp_header(conn, "cache-control") |> List.first() =~ "no-store"
    assert get_resp_header(conn, "cache-control") |> List.first() =~ "max-age=0"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "viewer role can download", %{company: company, project: project, tmp: tmp} do
    assert {:ok, doc} =
             ProjectResources.create(
               company.id,
               project.id,
               %{kind: "document", name: "Guide"},
               upload(tmp, "guide.txt", "text/plain", "hello")
             )

    conn = get(auth_conn(company, "viewer"), download_path(project.id, doc.id))
    assert response(conn, 200) == "hello"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "wrong company, wrong project, anonymous, invalid id and non-file downloads fail",
       %{
         company: company,
         project: project,
         other_project: other_project,
         foreign_project: foreign_project,
         tmp: tmp
       } do
    member = auth_conn(company, "member")

    assert {:ok, doc} =
             ProjectResources.create(
               company.id,
               project.id,
               %{kind: "document", name: "Guide"},
               upload(tmp, "guide.txt", "text/plain", "hello")
             )

    assert {:ok, note} =
             ProjectResources.create(company.id, project.id, %{
               kind: "note",
               name: "Note",
               body: "body"
             })

    assert response(get(member, download_path(other_project.id, doc.id)), 404)
    assert response(get(member, download_path(foreign_project.id, doc.id)), 404)
    assert response(get(member, download_path(project.id, note.id)), 404)
    assert response(get(member, download_path(project.id, "bogus")), 404)

    conn = build_conn() |> get(download_path(project.id, doc.id))
    assert redirected_to(conn) =~ "/login"
  end

  test "removed JSON API surface returns 404", %{company: company, project: project} do
    member = auth_conn(company, "member")

    assert {:ok, resource} =
             ProjectResources.create(company.id, project.id, %{
               kind: "link",
               name: "Production URL",
               url: "https://example.com/"
             })

    assert response(get(member, "/projects/#{project.id}/context"), 404)
    assert response(get(member, "/projects/#{project.id}/context/#{resource.id}"), 404)

    conn =
      post(member, "/projects/#{project.id}/context", %{
        "resource" => %{"kind" => "link", "name" => "X", "url" => "https://example.com/"}
      })

    assert response(conn, 404)
    assert response(delete(member, "/projects/#{project.id}/context/#{resource.id}"), 404)
    assert {:ok, _} = ProjectResources.get(company.id, project.id, resource.id)
  end
end
