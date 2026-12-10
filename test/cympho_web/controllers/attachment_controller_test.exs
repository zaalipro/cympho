defmodule CymphoWeb.AttachmentControllerTest do
  use CymphoWeb.ConnCase, async: false

  alias Cympho.{Agents, Attachments, Authentication, Companies, Issues, PrincipalPermissions}

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp} do
    previous_upload_dir = Application.fetch_env(:cympho, :uploads_dir)
    uploads = Path.join(tmp, "uploads")
    Application.put_env(:cympho, :uploads_dir, uploads)

    on_exit(fn ->
      case previous_upload_dir do
        {:ok, value} -> Application.put_env(:cympho, :uploads_dir, value)
        :error -> Application.delete_env(:cympho, :uploads_dir)
      end

      File.rm_rf!(tmp)
    end)

    {:ok, company} =
      Companies.create_company(%{
        name: "Att Co #{System.unique_integer([:positive])}",
        slug: "att-co-#{System.unique_integer([:positive])}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Test Agent",
        role: :engineer,
        status: :idle,
        company_id: company.id
      })

    {:ok, {_key, agent_token}} = Authentication.create_agent_api_key(agent.id, "Test Key")

    conn = put_req_header(conn, "x-api-key", agent_token)

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Test Issue",
        description: "Test description",
        status: :backlog,
        priority: :medium,
        assignee_id: agent.id,
        assigned_role: "engineer",
        company_id: company.id
      })

    %{conn: conn, issue: issue, company: company, agent: agent, uploads: uploads}
  end

  describe "index/2" do
    test "lists attachments for an issue", %{conn: conn, issue: issue} do
      conn = get(conn, ~p"/api/issues/#{issue.id}/attachments")
      assert json_response(conn, 200)["data"] == []
    end
  end

  describe "create/2" do
    test "uploads a file and creates attachment", %{conn: conn, issue: issue, tmp_dir: tmp} do
      tmp_path = Path.join(tmp, "upload_test.txt")
      File.write!(tmp_path, "test content")

      upload = %Plug.Upload{
        path: tmp_path,
        filename: "test.txt",
        content_type: "text/plain"
      }

      conn = post(conn, ~p"/api/issues/#{issue.id}/attachments", file: upload)

      assert %{"data" => data} = json_response(conn, 201)
      assert data["filename"] == "test.txt"
      assert data["content_type"] == "text/plain"
      assert data["file_size"] > 0
      assert data["issue_id"] == issue.id

      if data["id"] do
        {:ok, att} = Attachments.get_attachment(data["id"])
        Attachments.delete_attachment(att)
      end

      File.rm(tmp_path)
    end

    test "returns 400 when no file provided", %{conn: conn, issue: issue} do
      conn = post(conn, ~p"/api/issues/#{issue.id}/attachments")
      assert json_response(conn, 400)
    end

    test "returns 413 for oversized file", %{conn: conn, issue: issue, tmp_dir: tmp} do
      tmp_path = Path.join(tmp, "oversized_test.txt")
      File.write!(tmp_path, String.duplicate("x", 10 * 1024 * 1024 + 1))

      upload = %Plug.Upload{
        path: tmp_path,
        filename: "big.txt",
        content_type: "text/plain"
      }

      conn = post(conn, ~p"/api/issues/#{issue.id}/attachments", file: upload)
      assert conn.status == 413

      File.rm(tmp_path)
    end
  end

  describe "show/2" do
    test "returns attachment metadata", %{conn: conn, issue: issue} do
      attrs = %{
        filename: "test.pdf",
        content_type: "application/pdf",
        file_size: 1024,
        path: "#{issue.id}/test.pdf",
        issue_id: issue.id
      }

      {:ok, attachment} = Attachments.create_attachment(attrs)

      conn = get(conn, ~p"/api/attachments/#{attachment.id}")
      assert %{"data" => data} = json_response(conn, 200)
      assert data["filename"] == "test.pdf"
      assert data["id"] == attachment.id
    end

    test "returns 404 for non-existent attachment", %{conn: conn} do
      conn = get(conn, ~p"/api/attachments/00000000-0000-0000-0000-000000000000")
      assert conn.status == 404
    end
  end

  describe "download/2" do
    test "returns 404 for a linked entry and Delete leaves the entry intact", %{
      conn: conn,
      issue: issue,
      uploads: uploads,
      tmp_dir: tmp
    } do
      content = "outside test text"
      regular_content = "regular stored text"
      sentinel = Path.join(tmp, "sentinel.txt")
      key = Path.join(issue.id, "linked.txt")
      path = Path.join(uploads, key)
      File.write!(sentinel, content)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, regular_content)

      {:ok, attachment} =
        Attachments.create_attachment(%{
          filename: "linked.txt",
          content_type: "text/plain",
          file_size: byte_size(regular_content),
          path: key,
          issue_id: issue.id
        })

      regular_download = get(conn, ~p"/api/attachments/#{attachment.id}/download")
      assert regular_download.status == 200
      assert regular_download.resp_body == regular_content

      File.rm!(path)
      File.ln_s!(sentinel, path)

      download = get(conn, ~p"/api/attachments/#{attachment.id}/download")
      assert json_response(download, 404)["errors"]["detail"] == "Not Found"
      refute download.resp_body =~ content

      assert delete(conn, ~p"/api/attachments/#{attachment.id}").status == 204
      assert {:error, :not_found} = Attachments.get_attachment(attachment.id)
      assert File.read_link!(path) == sentinel
      assert File.read!(sentinel) == content
    end

    test "downloads file content", %{conn: conn, issue: issue, tmp_dir: tmp} do
      tmp_path = Path.join(tmp, "download_test.txt")
      File.write!(tmp_path, "download me")

      upload = %Plug.Upload{filename: "download.txt", path: tmp_path, content_type: "text/plain"}
      {:ok, relative_path} = Attachments.store_file(upload, issue.id)

      attrs = %{
        filename: "download.txt",
        content_type: "text/plain",
        file_size: 11,
        path: relative_path,
        issue_id: issue.id
      }

      {:ok, attachment} = Attachments.create_attachment(attrs)

      conn = get(conn, ~p"/api/attachments/#{attachment.id}/download")
      assert conn.status == 200
      assert conn.resp_body == "download me"

      Attachments.delete_attachment(attachment)
      File.rm(tmp_path)
    end

    test "returns 404 when file missing from disk", %{conn: conn, issue: issue} do
      attrs = %{
        filename: "ghost.txt",
        content_type: "text/plain",
        file_size: 10,
        path: "#{issue.id}/nonexistent.txt",
        issue_id: issue.id
      }

      {:ok, attachment} = Attachments.create_attachment(attrs)

      conn = get(conn, ~p"/api/attachments/#{attachment.id}/download")
      assert conn.status == 404

      Attachments.delete_attachment(attachment)
    end
  end

  describe "delete/2" do
    test "deletes an attachment", %{conn: conn, issue: issue} do
      attrs = %{
        filename: "delete_me.pdf",
        content_type: "application/pdf",
        file_size: 100,
        path: "#{issue.id}/delete_me.pdf",
        issue_id: issue.id
      }

      {:ok, attachment} = Attachments.create_attachment(attrs)

      conn = delete(conn, ~p"/api/attachments/#{attachment.id}")
      assert conn.status == 204

      assert {:error, :not_found} = Attachments.get_attachment(attachment.id)
    end

    test "returns 404 for non-existent attachment", %{conn: conn} do
      conn = delete(conn, ~p"/api/attachments/00000000-0000-0000-0000-000000000000")
      assert conn.status == 404
    end

    test "requires ownership or an explicit scoped permission", %{
      company: company,
      issue: issue,
      agent: owner
    } do
      {:ok, attachment} =
        Attachments.create_attachment(%{
          filename: "protected.pdf",
          content_type: "application/pdf",
          file_size: 100,
          path: "#{issue.id}/protected.pdf",
          issue_id: issue.id,
          created_by_agent_id: owner.id
        })

      {:ok, other} =
        Agents.create_agent(%{
          name: "Other attachment agent",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, {_key, token}} = Authentication.create_agent_api_key(other.id, "Other Key")

      denied_conn =
        build_conn()
        |> put_req_header("x-api-key", token)
        |> delete(~p"/api/attachments/#{attachment.id}")

      assert json_response(denied_conn, 403)
      assert {:ok, _} = Attachments.get_attachment(attachment.id)

      {:ok, _grant} =
        PrincipalPermissions.create_permission_grant(%{
          company_id: company.id,
          principal_id: other.id,
          principal_type: "agent",
          permission: "attachments.delete",
          scope_type: "issue",
          scope_id: issue.id
        })

      allowed_conn =
        build_conn()
        |> put_req_header("x-api-key", token)
        |> delete(~p"/api/attachments/#{attachment.id}")

      assert allowed_conn.status == 204
      assert {:error, :not_found} = Attachments.get_attachment(attachment.id)
    end
  end
end
