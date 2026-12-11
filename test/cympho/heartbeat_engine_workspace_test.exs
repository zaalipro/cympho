defmodule Cympho.HeartbeatEngineWorkspaceTest do
  use Cympho.DataCase, async: false

  alias Cympho.{HeartbeatEngine, Workspace}

  @tag :tmp_dir
  test "provisions a configured issue repository before the run starts", %{tmp_dir: source} do
    original = Application.fetch_env(:cympho, :workspace_default_repo)

    on_exit(fn ->
      case original do
        {:ok, url} -> Application.put_env(:cympho, :workspace_default_repo, url)
        :error -> Application.delete_env(:cympho, :workspace_default_repo)
      end

      File.rm_rf!(source)
    end)

    init_repo!(source)
    Application.put_env(:cympho, :workspace_default_repo, source)

    agent =
      Repo.insert!(%Cympho.Agents.Agent{name: "test-agent", role: :engineer, status: :idle})

    issue_id = insert_repo_issue()
    path = Workspace.workspace_path(issue_id)

    on_exit(fn ->
      stages =
        Path.wildcard(Path.join(Path.dirname(path), ".staging-#{Path.basename(path)}-*"),
          match_dot: true
        )

      for entry <- [path | stages], do: File.rm_rf!(entry)
    end)

    for dirname <- [".git", ".agents", ".codex"] do
      File.mkdir_p!(Path.join(path, dirname))
    end

    {:ok, run} =
      HeartbeatEngine.create_run(%{
        agent_id: agent.id,
        issue_id: issue_id,
        adapter: "claude_local"
      })

    assert {:ok, started} = HeartbeatEngine.start_run(run)
    assert started.workspace_path == path
    assert File.read!(Path.join(path, "README.md")) == "# Heartbeat repo\n"

    assert {"true\n", 0} =
             System.cmd("git", ["-C", path, "rev-parse", "--is-inside-work-tree"])
  end

  defp init_repo!(source) do
    assert {_, 0} = System.cmd("git", ["init", "--quiet"], cd: source)
    assert {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: source)
    assert {_, 0} = System.cmd("git", ["config", "user.name", "Cympho Test"], cd: source)
    File.write!(Path.join(source, "README.md"), "# Heartbeat repo\n")
    assert {_, 0} = System.cmd("git", ["add", "README.md"], cd: source)
    assert {_, 0} = System.cmd("git", ["commit", "--quiet", "-m", "initial"], cd: source)
  end

  defp insert_repo_issue do
    unique = System.unique_integer([:positive])

    company =
      Repo.insert!(%Cympho.Companies.Company{
        name: "HB Repo Co #{unique}",
        slug: "hb-repo-co-#{unique}"
      })

    {:ok, project} =
      Cympho.Projects.create_project(%{
        company_id: company.id,
        name: "HB Repo Project #{unique}",
        prefix: "HBR"
      })

    issue =
      Repo.insert!(%Cympho.Issues.Issue{
        title: "heartbeat repo issue #{unique}",
        identifier: "HBR-#{unique}",
        company_id: company.id,
        project_id: project.id
      })

    issue.id
  end
end
