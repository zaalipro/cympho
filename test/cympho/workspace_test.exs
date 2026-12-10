defmodule Cympho.WorkspaceTest do
  use ExUnit.Case, async: false

  import Mock

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Workspace

  describe "workspace_path/1" do
    test "generates path from binary issue id" do
      path = Workspace.workspace_path("abc-123")
      assert path =~ "issue-abc-123"
    end

    test "generates path from issue struct" do
      path = Workspace.workspace_path(%{id: "xyz-456"})
      assert path =~ "issue-xyz-456"
    end
  end

  describe "check_managed_checkout/3" do
    @describetag :tmp_dir

    setup %{tmp_dir: root} do
      on_exit(fn -> File.rm_rf!(root) end)
    end

    test "returns the path without resolving it for an existing directory", %{tmp_dir: tmp} do
      root = Path.join(tmp, "real")
      File.mkdir!(root)
      root = Path.join(root, "..")
      path = Path.join(root, "issue-test")
      File.mkdir!(path)

      assert Workspace.check_managed_checkout("test", :strict, root) == {:ok, path}
    end

    test "rejects a linked root", %{tmp_dir: tmp} do
      File.mkdir!(Path.join(tmp, "issue-test"))
      root = Path.join(tmp, "linked-root")
      File.ln_s!(tmp, root)

      for mode <- [:strict, :provision] do
        assert {:error, :managed_checkout_unavailable} =
                 Workspace.check_managed_checkout("test", mode, root)
      end
    end

    test "rejects a linked leaf, a dangling link, and a regular file", %{tmp_dir: root} do
      File.ln_s!(root, Path.join(root, "issue-linked"))
      File.ln_s!(Path.join(root, "absent"), Path.join(root, "issue-dangling"))
      File.write!(Path.join(root, "issue-file"), "not a directory")

      for id <- ["linked", "dangling", "file"], mode <- [:strict, :provision] do
        assert {:error, :managed_checkout_unavailable} =
                 Workspace.check_managed_checkout(id, mode, root)
      end
    end

    test "only provisioning accepts a missing root or leaf, without creating either", %{
      tmp_dir: tmp
    } do
      for root <- [tmp, Path.join(tmp, "missing-root")] do
        path = Path.join(root, "issue-test")

        assert {:error, :managed_checkout_unavailable} =
                 Workspace.check_managed_checkout("test", :strict, root)

        assert Workspace.check_managed_checkout("test", :provision, root) == {:ok, path}
        refute File.exists?(path)
      end

      refute File.exists?(Path.join(tmp, "missing-root"))
    end

    test "rejects IDs that are not a single path component", %{tmp_dir: root} do
      for id <- [nil, "", ".", "..", "a/b"] do
        assert {:error, :managed_checkout_unavailable} =
                 Workspace.check_managed_checkout(id, :provision, root)
      end
    end
  end

  test "launch checkout checks the current directory entry" do
    issue = %{id: Ecto.UUID.generate()}
    cwd = Workspace.workspace_path(issue.id)

    context = %Cympho.RuntimeContext{
      issue_id: issue.id,
      agent_id: "agent-1",
      adapter: :process,
      adapter_config: %{},
      cwd: cwd
    }

    File.mkdir_p!(cwd)
    on_exit(fn -> File.rm_rf!(cwd) end)

    with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
      assert :ok = Workspace.verify_launch_checkout(issue, context, cwd)

      other_issue = %{id: Ecto.UUID.generate()}

      assert {:error, :local_workspace_unavailable} =
               Workspace.verify_launch_checkout(other_issue, context, cwd)

      File.rmdir!(cwd)

      assert {:error, :local_workspace_unavailable} =
               Workspace.verify_launch_checkout(issue, context, cwd)
    end
  end

  describe "write_prompt_file/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
      workspace_fixture()
    end

    test "writes prompt to workspace path", %{issue: issue, path: path} do
      File.mkdir!(path)

      :ok = Workspace.write_prompt_file(issue, "# Test Prompt\n\nHello world")
      assert File.read!(Path.join(path, "PROMPT.md")) =~ "Hello world"
    end

    for state <- [:existing, :dangling] do
      test "replaces a prompt link with a #{state} target", %{
        issue: issue,
        path: path,
        tmp_dir: tmp
      } do
        File.mkdir!(path)
        sentinel = Path.join(tmp, "sentinel")
        prompt = Path.join(path, "PROMPT.md")
        expected = prompt_link_target(sentinel, unquote(state))
        File.ln_s!(sentinel, prompt)

        assert :ok = Workspace.write_prompt_file(issue, "new brief")
        assert %File.Stat{type: :regular} = File.lstat!(prompt)
        assert File.read!(prompt) == "new brief"
        assert File.ls!(path) == ["PROMPT.md"]

        assert File.read(sentinel) == expected
      end
    end

    for contents <- [[], ["keep.txt"]] do
      test "keeps a #{if contents == [], do: "vacant", else: "populated"} PROMPT.md directory", %{
        issue: issue,
        path: path
      } do
        prompt = Path.join(path, "PROMPT.md")
        File.mkdir_p!(prompt)
        contents = unquote(contents)
        for name <- contents, do: File.write!(Path.join(prompt, name), "keep this work")

        assert {:error, _reason} = Workspace.write_prompt_file(issue, "new brief")
        assert File.ls!(prompt) == contents
        for name <- contents, do: assert(File.read!(Path.join(prompt, name)) == "keep this work")
        assert File.ls!(path) == ["PROMPT.md"]
      end
    end

    test "refuses to write into a linked leaf when containment is required", %{
      issue: issue,
      path: path,
      tmp_dir: tmp
    } do
      File.ln_s!(tmp, path)

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert {:error, :managed_checkout_unavailable} =
                 Workspace.write_prompt_file(issue, "new brief")
      end

      assert File.ls!(tmp) == []
    end

    test "writes through a linked leaf when containment is not required", %{
      issue: issue,
      path: path,
      tmp_dir: tmp
    } do
      target = Path.join(tmp, "private")
      File.mkdir!(target)
      File.ln_s!(target, path)
      on_exit(fn -> File.rm(path) end)

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        assert :ok = Workspace.write_prompt_file(issue, "new brief")
      end

      assert File.read!(Path.join(target, "PROMPT.md")) == "new brief"
      assert File.ls!(target) == ["PROMPT.md"]
    end
  end

  describe "remove_issue_workspaces/1" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
      workspace_fixture()
    end

    test "removes an idle workspace without touching the linked directory", context do
      %{issue: issue, path: path} = context
      sentinel = write_workspace_tree(context)

      assert :ok = Workspace.remove_issue_workspaces(issue)
      assert File.lstat(path) == {:error, :enoent}
      assert removing_paths(path) == []
      assert File.read!(sentinel) == "outside text"
    end

    test "keeps the workspace at its path while an orchestrator owns it", context do
      %{issue: %{id: id} = issue, path: path} = context
      sentinel = write_workspace_tree(context)
      {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, id, nil)

      assert {:error, :workspace_in_use} = Workspace.remove_issue_workspaces(issue)
      assert removing_paths(path) == []
      assert_workspace_tree(path, sentinel)
    end

    test "keeps the workspace at its path while an adapter worker owns it", context do
      %{issue: %{id: id} = issue, path: path} = context
      sentinel = write_workspace_tree(context)
      session = make_ref()

      worker =
        Cympho.AdapterSessions.spawn_registered(session, [runtime_issue_id: id], fn ->
          receive do
            {:cancel_session, ^session, _reason} -> :ok
          end
        end)

      on_exit(fn ->
        monitor = Process.monitor(worker)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
      end)

      assert {:error, :workspace_in_use} = Workspace.remove_issue_workspaces(issue)
      assert removing_paths(path) == []
      assert_workspace_tree(path, sentinel)
    end

    for late <- [:owner, :unavailable] do
      test "keeps the renamed workspace when the second owner check finds #{late}", context do
        %{issue: %{id: id} = issue, path: path} = context
        sentinel = write_workspace_tree(context)
        seen = make_ref()

        with_mock Cympho.AdapterSessions, [:passthrough],
          owners_for_issue: fn
            ^id ->
              report_ownership(id, unquote(late), Process.put(seen, true))

            other ->
              :meck.passthrough([other])
          end do
          assert {:error, :workspace_in_use} = Workspace.remove_issue_workspaces(issue)
        end

        assert File.lstat(path) == {:error, :enoent}
        assert [renamed] = removing_paths(path)
        assert_workspace_tree(renamed, sentinel)
      end
    end

    test "checks ownership again after the rename and removes only the renamed workspace",
         context do
      %{issue: %{id: id} = issue, path: path} = context
      sentinel = write_workspace_tree(context)
      calls = make_ref()
      test_pid = self()

      with_mock Cympho.AdapterSessions, [:passthrough],
        owners_for_issue: fn
          ^id ->
            count = Process.get(calls, 0) + 1
            Process.put(calls, count)

            if count == 2 do
              removing =
                Enum.map(removing_paths(path), fn entry ->
                  {entry, File.exists?(Path.join(entry, "work.txt"))}
                end)

              send(test_pid, {:second_ownership_check, File.exists?(path), removing})
              File.mkdir!(path)
              File.write!(Path.join(path, "new-work.txt"), "new work")
            end

            {:ok, []}

          other ->
            :meck.passthrough([other])
        end do
        assert :ok = Workspace.remove_issue_workspaces(issue)
      end

      assert_receive {:second_ownership_check, leaf_exists, removing}
      assert Process.get(calls) == 2
      refute leaf_exists
      assert [{renamed, true}] = removing
      refute File.exists?(renamed)
      assert removing_paths(path) == []
      assert File.read!(Path.join(path, "new-work.txt")) == "new work"
      assert File.read!(sentinel) == "outside text"
    end

    for failure <- [:raise, :exit] do
      test "keeps the workspace when the orchestrator lookup fails by #{failure}", context do
        %{issue: %{id: id} = issue, path: path} = context
        sentinel = write_workspace_tree(context)
        failure = unquote(failure)

        with_mock Cympho.Orchestrator, [:passthrough],
          whereis: fn
            ^id when failure == :raise -> raise ArgumentError, "registry unavailable"
            ^id -> exit(:not_started)
            other -> :meck.passthrough([other])
          end do
          assert {:error, :workspace_in_use} = Workspace.remove_issue_workspaces(issue)
        end

        assert removing_paths(path) == []
        assert_workspace_tree(path, sentinel)
      end
    end

    test "succeeds when the workspace is missing", %{issue: issue, path: path} do
      assert :ok = Workspace.remove_issue_workspaces(issue)
      assert File.lstat(path) == {:error, :enoent}
      assert removing_paths(path) == []
    end

    test "removes the workspace when the orchestrator process is dead", context do
      %{issue: %{id: id} = issue, path: path} = context
      write_workspace_tree(context)
      dead_pid = spawn(fn -> :ok end)
      monitor = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^monitor, :process, ^dead_pid, _reason}, 1_000

      with_mock Cympho.Orchestrator, [:passthrough],
        whereis: fn
          ^id -> dead_pid
          other -> :meck.passthrough([other])
        end do
        assert :ok = Workspace.remove_issue_workspaces(issue)
      end

      assert File.lstat(path) == {:error, :enoent}
      assert removing_paths(path) == []
    end
  end

  defp prompt_link_target(path, :existing) do
    File.write!(path, "outside text")
    {:ok, "outside text"}
  end

  defp prompt_link_target(_path, :dangling), do: {:error, :enoent}

  defp report_ownership(id, :owner, nil) do
    {:ok, _} = Registry.register(Cympho.OrchestratorRegistry, id, nil)
    {:ok, []}
  end

  defp report_ownership(_id, :unavailable, nil), do: {:ok, []}
  defp report_ownership(_id, :unavailable, true), do: {:error, :not_started}
  defp report_ownership(id, :owner, true), do: :meck.passthrough([id])

  defp workspace_fixture do
    issue = %{id: Ecto.UUID.generate()}
    path = Workspace.workspace_path(issue)

    on_exit(fn ->
      for entry <- [path | removing_paths(path)], do: File.rm_rf!(entry)
    end)

    File.mkdir_p!(Path.dirname(path))
    %{issue: issue, path: path}
  end

  defp removing_paths(path) do
    Path.wildcard(Path.join(Path.dirname(path), ".removing-#{Path.basename(path)}-*"),
      match_dot: true
    )
  end

  defp write_workspace_tree(%{path: path, tmp_dir: tmp}) do
    sentinel = Path.join(tmp, "keep.txt")
    File.write!(sentinel, "outside text")
    File.mkdir!(path)
    File.write!(Path.join(path, "work.txt"), "local work")
    File.ln_s!(tmp, Path.join(path, "linked-directory"))
    sentinel
  end

  defp assert_workspace_tree(path, sentinel) do
    assert File.read!(Path.join(path, "work.txt")) == "local work"
    assert %File.Stat{type: :symlink} = File.lstat!(Path.join(path, "linked-directory"))
    assert File.read!(sentinel) == "outside text"
  end

  describe "remove_workspace/1" do
    test "removes workspace directory" do
      tmp_dir = Path.join(Workspace.workspace_root(), "test_remove_#{:rand.uniform(99999)}")
      File.mkdir_p!(tmp_dir)
      File.write!(Path.join(tmp_dir, "test.txt"), "content")

      assert File.dir?(tmp_dir)
      :ok = Workspace.remove_workspace(tmp_dir)
      refute File.dir?(tmp_dir)
    end

    test "rejects path outside workspace root" do
      result = Workspace.remove_workspace("/etc/passwd")
      assert result == {:error, :path_outside_workspace}
    end

    test "rejects a sibling directory that shares the root as a string prefix" do
      sibling = Path.expand(Workspace.workspace_root()) <> "-evil"
      File.mkdir_p!(sibling)
      on_exit(fn -> File.rm_rf(sibling) end)

      assert Workspace.remove_workspace(sibling) == {:error, :path_outside_workspace}
      assert File.dir?(sibling)
    end
  end

  describe "repository_fingerprint/1" do
    test "normalizes equivalent HTTPS and SSH repository URLs" do
      assert {:ok, https_fingerprint} =
               Workspace.repository_fingerprint("https://github.com/Example/project.git/")

      assert {:ok, scp_fingerprint} =
               Workspace.repository_fingerprint("git@github.com:Example/project.git")

      assert {:ok, ssh_fingerprint} =
               Workspace.repository_fingerprint("ssh://git@github.com/Example/project.git")

      assert https_fingerprint == scp_fingerprint
      assert https_fingerprint == ssh_fingerprint
    end

    test "preserves non-git SSH usernames in repository identity" do
      assert {:ok, alice_fingerprint} =
               Workspace.repository_fingerprint("alice@git.example.com:team/project.git")

      assert {:ok, alice_uri_fingerprint} =
               Workspace.repository_fingerprint("ssh://alice@git.example.com/team/project.git")

      assert {:ok, bob_fingerprint} =
               Workspace.repository_fingerprint("bob@git.example.com:team/project.git")

      assert {:ok, conventional_git_fingerprint} =
               Workspace.repository_fingerprint("git@git.example.com:team/project.git")

      assert {:ok, https_fingerprint} =
               Workspace.repository_fingerprint("https://git.example.com/team/project.git")

      assert alice_fingerprint == alice_uri_fingerprint
      refute alice_fingerprint == bob_fingerprint
      refute alice_fingerprint == https_fingerprint
      assert conventional_git_fingerprint == https_fingerprint
    end

    test "rejects secret-bearing or ambiguous remote URLs" do
      assert {:error, :invalid_repo_url} =
               Workspace.repository_fingerprint("https://token@github.com/example/project.git")

      assert {:error, :invalid_repo_url} =
               Workspace.repository_fingerprint(
                 "https://github.com/example/project.git?token=secret"
               )

      assert {:error, :invalid_repo_url} =
               Workspace.repository_fingerprint("https://github.com/example/project.git#branch")
    end
  end

  describe "safe_host_cwd?/1" do
    test "accepts expanded absolute workspace paths" do
      assert Workspace.safe_host_cwd?("/tmp/cympho/workspaces")
    end

    test "rejects blank, relative, parent, and system paths" do
      refute Workspace.safe_host_cwd?("")
      refute Workspace.safe_host_cwd?("   ")
      refute Workspace.safe_host_cwd?("relative/path")
      refute Workspace.safe_host_cwd?("/tmp/foo/../etc")
      refute Workspace.safe_host_cwd?("/")
      refute Workspace.safe_host_cwd?("/etc")
      refute Workspace.safe_host_cwd?("/usr/bin")
      refute Workspace.safe_host_cwd?("/bin")
      refute Workspace.safe_host_cwd?("/sbin")
      refute Workspace.safe_host_cwd?("/var/tmp")
      refute Workspace.safe_host_cwd?("/System/Library")
      refute Workspace.safe_host_cwd?("/private/etc/passwd")
    end
  end

  describe "workspace update tenancy" do
    test "update changeset does not cast company_id or project_id" do
      company_id = Ecto.UUID.generate()
      project_id = Ecto.UUID.generate()

      pw_changeset =
        Cympho.Workspaces.ProjectWorkspace.update_changeset(
          %Cympho.Workspaces.ProjectWorkspace{company_id: company_id, project_id: project_id},
          %{company_id: Ecto.UUID.generate(), project_id: Ecto.UUID.generate(), name: "Renamed"}
        )

      ew_changeset =
        Cympho.Workspaces.ExecutionWorkspace.update_changeset(
          %Cympho.Workspaces.ExecutionWorkspace{company_id: company_id, project_id: project_id},
          %{company_id: Ecto.UUID.generate(), project_id: Ecto.UUID.generate(), status: "closed"}
        )

      refute Ecto.Changeset.changed?(pw_changeset, :company_id)
      refute Ecto.Changeset.changed?(pw_changeset, :project_id)
      refute Ecto.Changeset.changed?(ew_changeset, :company_id)
      refute Ecto.Changeset.changed?(ew_changeset, :project_id)
    end

    test "create and update reject unsafe cwd" do
      attrs = %{
        name: "Unsafe",
        company_id: Ecto.UUID.generate(),
        project_id: Ecto.UUID.generate(),
        project_workspace_id: Ecto.UUID.generate(),
        cwd: "/etc"
      }

      pw =
        Cympho.Workspaces.ProjectWorkspace.changeset(%Cympho.Workspaces.ProjectWorkspace{}, attrs)

      ew =
        Cympho.Workspaces.ExecutionWorkspace.changeset(
          %Cympho.Workspaces.ExecutionWorkspace{},
          attrs
        )

      refute pw.valid?
      refute ew.valid?
      assert {"is not a safe workspace path", _} = Keyword.get(pw.errors, :cwd)
      assert {"is not a safe workspace path", _} = Keyword.get(ew.errors, :cwd)
    end
  end
end

defmodule Cympho.Workspace.RepoUrlTest do
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.Adapters.{CodexAdapter, LocalSandbox}
  alias Cympho.{PortKiller, Projects, Workspace}

  # Projects now require a company; create a throwaway one per call so the
  # existing fixtures stay self-contained.
  defp create_project_with_company(attrs) do
    {:ok, company} =
      Cympho.Companies.create_company(%{
        name: "Fixture Co",
        slug: "fixture-co-#{System.unique_integer([:positive])}"
      })

    attrs |> Map.put_new(:company_id, company.id) |> Projects.create_project()
  end

  describe "get_repo_url/1" do
    test "returns the project's canonical repo_url" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Canonical Repo Project",
          prefix: "CR",
          repo_url: "https://github.com/example/canonical.git"
        })

      assert {:ok, "https://github.com/example/canonical.git"} =
               Workspace.get_repo_url(project.id)
    end

    test "prefers the canonical repo_url over the legacy settings value" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Canonical Repo Project",
          prefix: "CP",
          repo_url: "https://github.com/example/canonical.git",
          settings: %{"repo_url" => "https://github.com/example/legacy.git"}
        })

      assert {:ok, "https://github.com/example/canonical.git"} =
               Workspace.get_repo_url(project.id)
    end

    test "returns repo_url from project settings" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Test Project",
          prefix: "TP",
          settings: %{"repo_url" => "https://github.com/example/repo.git"}
        })

      assert {:ok, "https://github.com/example/repo.git"} = Workspace.get_repo_url(project.id)
    end

    test "falls back to app env when project settings has no repo_url" do
      {:ok, project} =
        create_project_with_company(%{
          name: "No Repo Project",
          prefix: "NR"
        })

      original = Application.get_env(:cympho, :workspace_default_repo)

      Application.put_env(
        :cympho,
        :workspace_default_repo,
        "https://fallback.example.com/repo.git"
      )

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        else
          Application.delete_env(:cympho, :workspace_default_repo)
        end
      end)

      assert {:ok, "https://fallback.example.com/repo.git"} = Workspace.get_repo_url(project.id)
    end

    test "falls back to app env when project not found" do
      original = Application.get_env(:cympho, :workspace_default_repo)

      Application.put_env(
        :cympho,
        :workspace_default_repo,
        "https://fallback.example.com/repo.git"
      )

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        else
          Application.delete_env(:cympho, :workspace_default_repo)
        end
      end)

      fake_id = Ecto.UUID.generate()
      assert {:ok, "https://fallback.example.com/repo.git"} = Workspace.get_repo_url(fake_id)
    end

    test "returns error when no repo configured anywhere" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Empty Settings Project",
          prefix: "ES"
        })

      original = Application.get_env(:cympho, :workspace_default_repo)
      Application.delete_env(:cympho, :workspace_default_repo)

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        end
      end)

      assert {:error, :no_repo_configured} = Workspace.get_repo_url(project.id)
    end

    test "ignores empty string repo_url in project settings" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Empty Repo Project",
          prefix: "ER",
          settings: %{"repo_url" => ""}
        })

      original = Application.get_env(:cympho, :workspace_default_repo)
      Application.delete_env(:cympho, :workspace_default_repo)

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        end
      end)

      assert {:error, :no_repo_configured} = Workspace.get_repo_url(project.id)
    end

    test "ignores non-string repo_url in project settings" do
      {:ok, project} =
        create_project_with_company(%{
          name: "Bad Repo Project",
          prefix: "BR",
          settings: %{"repo_url" => 12345}
        })

      original = Application.get_env(:cympho, :workspace_default_repo)
      Application.delete_env(:cympho, :workspace_default_repo)

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        end
      end)

      assert {:error, :no_repo_configured} = Workspace.get_repo_url(project.id)
    end

    test "ignores legacy repo_url values that are not repository locations" do
      original = Application.get_env(:cympho, :workspace_default_repo)
      Application.delete_env(:cympho, :workspace_default_repo)

      on_exit(fn ->
        if original do
          Application.put_env(:cympho, :workspace_default_repo, original)
        end
      end)

      for {url, n} <-
            Enum.with_index([
              "ext::sh -c touch% /tmp/pwned",
              "ext::sh",
              "https://user:token@github.com/example/repo.git",
              "https://github.com/example/repo.git?x=1"
            ]) do
        {:ok, project} =
          create_project_with_company(%{
            name: "Unsafe Legacy Repo #{n}",
            prefix: "UL" <> <<?A + n>>,
            settings: %{"repo_url" => url}
          })

        assert {:error, :no_repo_configured} = Workspace.get_repo_url(project.id),
               "expected #{inspect(url)} to be rejected"
      end
    end
  end

  describe "create_for_issue/1" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
      source = local_git_repo!(Path.join(tmp, "source"))
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-88", "Improve PR docs", "BP")
      %{source: source, issue: issue, path: workspace_fixture(issue)}
    end

    test "clones the repo onto a branch named from the issue identifier and title", %{
      issue: issue
    } do
      assert {:ok, path} = Workspace.create_for_issue(issue)
      assert File.dir?(path)

      assert {"CYM-88/improve-pr-docs\n", 0} =
               System.cmd("git", ["branch", "--show-current"], cd: path)
    end

    test "creates independent Git object stores", %{source: source, issue: first, path: one} do
      second = %{first | id: Ecto.UUID.generate(), identifier: "CYM-89"}
      two = workspace_fixture(second)
      expected = git_head!(source)

      assert {:ok, ^one} = Workspace.ensure_for_issue(first)
      assert {:ok, ^two} = Workspace.ensure_for_issue(second)

      for path <- [one, two] do
        assert git_head!(path) == expected
        assert File.read!(Path.join(path, "README.md")) == "# Test\n"
        assert File.lstat(Path.join(path, ".git/objects/info/alternates")) == {:error, :enoent}
      end

      [source_objects, first_objects, second_objects] =
        Enum.map([source, one, two], &object_ids/1)

      for objects <- [source_objects, first_objects, second_objects],
          do: refute(Enum.empty?(objects))

      assert MapSet.disjoint?(source_objects, first_objects)
      assert MapSet.disjoint?(source_objects, second_objects)
      assert MapSet.disjoint?(first_objects, second_objects)
    end

    test "a failed branch checkout does not publish the clone", context do
      %{issue: issue, path: path, source: source} = context
      assert {_, 0} = System.cmd("git", ["branch", "-M", issue.identifier], cd: source)

      assert {:error, {:git_checkout_failed, _, _}} = Workspace.create_for_issue(issue)
      assert File.lstat(path) == {:error, :enoent}
      assert staging_paths(path) == []
    end

    test "publication keeps a finished checkout and its edits", %{issue: issue, path: path} do
      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)

      assert {_, 0} =
               System.cmd(
                 "git",
                 ~w(-c user.name=Test -c user.email=test@example.com commit --allow-empty --no-gpg-sign -qm local),
                 cd: path
               )

      readme = Path.join(path, "README.md")
      marker = Path.join(path, "local-change.txt")
      File.write!(readme, "tracked edit")
      File.write!(marker, "untracked work")
      head = git_head!(path)

      assert {:ok, ^path} = Workspace.create_for_issue(issue)
      assert File.read!(readme) == "tracked edit"
      assert File.read!(marker) == "untracked work"
      assert git_head!(path) == head
      assert staging_paths(path) == []
    end

    test "publication preserves an occupied checkout when Git cannot inspect it", %{
      issue: issue,
      path: path
    } do
      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      marker = Path.join(path, "local-change.txt")
      File.write!(marker, "keep this work")

      with_mock CodexAdapter, [:passthrough], probe_port: fn _, _, _, _ -> :error end do
        assert {:error, :git_inspection_incomplete} = Workspace.create_for_issue(issue)
      end

      assert File.read!(marker) == "keep this work"
      assert staging_paths(path) == []
    end

    test "publication keeps a nonempty directory that is not a checkout", %{
      issue: issue,
      path: path
    } do
      File.mkdir_p!(path)
      marker = Path.join(path, "local-change.txt")
      File.write!(marker, "keep this work")

      assert {:error, {:workspace_not_git_repo, ^path}} = Workspace.create_for_issue(issue)
      assert File.read!(marker) == "keep this work"
      assert staging_paths(path) == []
    end

    test "publication keeps a file at the destination", %{issue: issue, path: path} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "keep this file")

      assert {:error, {:workspace_not_git_repo, ^path}} = Workspace.create_for_issue(issue)
      assert File.read!(path) == "keep this file"
      assert staging_paths(path) == []
    end

    test "publication replaces an empty directory with a checkout", %{issue: issue, path: path} do
      File.mkdir_p!(path)
      original = File.stat!(path)

      assert {:ok, ^path} = Workspace.create_for_issue(issue)
      assert File.stat!(path).inode != original.inode
      assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      assert staging_paths(path) == []
    end
  end

  describe "local clone sources" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
      %{source: local_git_repo!(Path.join(tmp, "source"))}
    end

    for kind <- [:path, :file_url] do
      test "refuses a project #{kind} even when it equals the operator default", %{
        source: source,
        tmp_dir: tmp
      } do
        url = if unquote(kind) == :path, do: source, else: "file://" <> source
        set_default_repo(url)
        issue = repo_issue!(url, "CYM-97", "Check clone source", "CS")
        path = workspace_fixture(issue)
        trace = Path.join(tmp, "git-trace.jsonl")
        set_git_env(%{"GIT_TRACE2_EVENT" => trace})

        with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
          assert {:error, :local_repo_source_not_allowed} = Workspace.ensure_for_issue(issue)
          assert File.lstat(path) == {:error, :enoent}
          assert staging_paths(path) == []
          refute File.exists?(trace)

          {:ok, project} = Projects.get_project(issue.project_id)
          assert {:ok, _} = Projects.update_project(project, %{settings: %{}})

          assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
          assert File.read!(Path.join(path, "README.md")) == "# Test\n"
        end
      end
    end

    test "disables file transport on Linux project clones", %{tmp_dir: tmp} do
      url = "https://example.invalid/source.git"
      issue = repo_issue!(url, "CYM-99", "Check clone configuration", "CC")
      path = workspace_fixture(issue)
      trace = Path.join(tmp, "git-trace.jsonl")

      # Disable all transports so that Git cannot contact the configured remote.
      set_git_env(%{"GIT_TRACE2_EVENT" => trace, "GIT_ALLOW_PROTOCOL" => ""})

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert {:error, {:git_clone_failed, 128, _}} = Workspace.ensure_for_issue(issue)
      end

      assert File.lstat(path) == {:error, :enoent}
      assert staging_paths(path) == []

      assert trace
             |> File.stream!()
             |> Enum.map(&Jason.decode!/1)
             |> Enum.any?(fn
               %{"event" => "start", "argv" => argv} ->
                 Enum.chunk_every(argv, 3, 1, :discard)
                 |> Enum.member?(["-c", "protocol.file.allow=never", "clone"])

               _ ->
                 false
             end)
    end

    test "still clones a project-local source when containment is not required", %{source: source} do
      issue = repo_issue!(source, "CYM-98", "Clone local source", "LS")
      path = workspace_fixture(issue)

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
        assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      end
    end
  end

  describe "host Git policy" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
    end

    test "provisioning disables Git hooks and fsmonitor", %{tmp_dir: tmp} do
      repo = local_git_repo!(Path.join(tmp, "source"))
      set_default_repo(repo)

      issue = repo_issue!(nil, "CYM-95", "Skip hooks", "SH")
      path = workspace_fixture(issue)

      template = Path.join(tmp, "template")
      hook = Path.join(template, "hooks/post-checkout")
      marker = Path.join(tmp, "hook-ran")
      trace = Path.join(tmp, "git-trace.jsonl")
      File.mkdir_p!(Path.dirname(hook))
      File.write!(hook, ~S(#!/bin/sh) <> "\n" <> ~S(: > "$GIT_TEST_MARKER") <> "\n")
      File.chmod!(hook, 0o755)

      set_git_env(%{
        "GIT_TEMPLATE_DIR" => template,
        "GIT_TEST_MARKER" => marker,
        "GIT_TRACE2_EVENT" => trace,
        "GIT_CONFIG_GLOBAL" => "/dev/null",
        "GIT_CONFIG_NOSYSTEM" => "1"
      })

      assert {_, 0} =
               System.cmd("/usr/bin/git", [
                 "clone",
                 "--quiet",
                 "--",
                 repo,
                 Path.join(tmp, "plain")
               ])

      assert File.regular?(marker)
      File.rm!(marker)
      File.rm!(trace)

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)

      assert {"CYM-95/skip-hooks\n", 0} =
               System.cmd("/usr/bin/git", ["branch", "--show-current"], cd: path)

      assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      refute File.exists?(marker)

      events = trace |> File.stream!() |> Enum.map(&Jason.decode!/1)

      for command <- ["clone", "checkout"] do
        assert Enum.any?(events, fn
                 %{
                   "event" => "start",
                   "argv" => [
                     _git,
                     "-c",
                     "core.hooksPath=/dev/null",
                     "-c",
                     "core.fsmonitor=false",
                     ^command | _
                   ]
                 } ->
                   true

                 _ ->
                   false
               end)
      end
    end

    test "inspections ignore global and system config only when containment is required", %{
      tmp_dir: tmp
    } do
      assert {_, 0} = System.cmd("/usr/bin/git", ["init", "--quiet"], cd: tmp)

      global = Path.join(tmp, "global.conf")
      system = Path.join(tmp, "system.conf")

      set_git_env(%{
        "GIT_CONFIG_GLOBAL" => global,
        "GIT_CONFIG_SYSTEM" => system,
        "GIT_CONFIG_NOSYSTEM" => "0"
      })

      for {config, remote} <- [{global, "global"}, {system, "system"}] do
        File.write!(config, """
        [url "https://example.invalid/rewritten/"]
            insteadOf = https://example.invalid/#{remote}/
        """)

        assert {_, 0} =
                 System.cmd(
                   "/usr/bin/git",
                   ["remote", "add", remote, "https://example.invalid/#{remote}/repo"],
                   cd: tmp
                 )
      end

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        for remote <- ["global", "system"] do
          assert Workspace.git_inspect(tmp, ["remote", "get-url", remote]) ==
                   {:ok, "https://example.invalid/#{remote}/repo\n", 0}
        end
      end

      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        for remote <- ["global", "system"] do
          assert Workspace.git_inspect(tmp, ["remote", "get-url", remote]) ==
                   {:ok, "https://example.invalid/rewritten/repo\n", 0}
        end
      end
    end

    test "an inspection finishes with a regular config include", %{tmp_dir: tmp} do
      assert {_, 0} = System.cmd("/usr/bin/git", ["init", "--quiet"], cd: tmp)
      File.write!(Path.join(tmp, ".git/empty.conf"), "")
      File.write!(Path.join(tmp, ".git/config"), "[include]\n\tpath = empty.conf\n", [:append])

      assert {:ok, "\n", 0} =
               Workspace.git_inspect(Path.relative_to(tmp, File.cwd!()), [
                 "rev-parse",
                 "--show-prefix"
               ])
    end

    test "host Git is not taken from PATH", %{tmp_dir: tmp} do
      repo = local_git_repo!(Path.join(tmp, "source"))
      set_default_repo(repo)
      issue = repo_issue!(nil, "CYM-100", "Skip PATH Git", "PG")
      path = workspace_fixture(issue)

      fake_bin = Path.join(tmp, "fake-bin")
      marker = Path.join(tmp, "path-git-ran")
      File.mkdir_p!(fake_bin)
      fake_git = Path.join(fake_bin, "git")
      File.write!(fake_git, "#!/bin/sh\n: > " <> inspect(marker) <> "\nexit 1\n")
      File.chmod!(fake_git, 0o755)

      old_path = System.get_env("PATH") || ""
      set_git_env(%{"PATH" => fake_bin <> ":" <> old_path})

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      refute File.exists?(marker)

      assert {:ok, _prefix, 0} = Workspace.git_inspect(path, ["rev-parse", "--show-prefix"])
      refute File.exists?(marker)

      # Restore PATH so the checkout check below uses the real Git.
      System.put_env("PATH", old_path)
      assert_git_workspace(path)
      refute File.exists?(marker)
    end

    test "an inspection over the output limit returns no partial output", %{tmp_dir: tmp} do
      assert {_, 0} = System.cmd("/usr/bin/git", ["init", "--quiet"], cd: tmp)
      origin = "https://example.invalid/" <> String.duplicate("a", 17 * 1024)
      assert {_, 0} = System.cmd("/usr/bin/git", ["remote", "add", "origin", origin], cd: tmp)

      assert {:error, :git_inspection_incomplete} =
               Workspace.git_inspect(tmp, ["remote", "get-url", "origin"])
    end

    test "inspection deadline is total when output keeps arriving", %{tmp_dir: tmp} do
      test = self()

      with_mocks [
        {CodexAdapter, [:passthrough],
         probe_port: fn launch, deadline, owner, limit ->
           :meck.passthrough([
             %{
               launch
               | executable: ~c"/bin/sh",
                 args: [
                   ~c"-c",
                   ~c"i=0; while [ $i -lt 60 ]; do echo x; sleep 0.1; i=$((i+1)); done"
                 ]
             },
             deadline,
             owner,
             limit
           ])
         end},
        {PortKiller, [:passthrough],
         close_and_await: fn port ->
           if Port.info(port, :name) == {:name, ~c"/bin/sh"} do
             send(test, {:closing_inspection_child, Port.info(port, :os_pid)})
           end

           :meck.passthrough([port])
         end}
      ] do
        task =
          Task.async(fn ->
            Workspace.git_inspect(tmp, ["rev-parse", "--show-prefix"], timeout_ms: 500)
          end)

        assert {:ok, {:error, :git_inspection_incomplete}} = Task.yield(task, 1_900)
        assert_receive {:closing_inspection_child, {:os_pid, pid}}

        # The child is gone only when it has no row in ps.
        await_gone = fn await_gone, attempts ->
          case System.cmd("/bin/ps", ["-o", "state=", "-p", Integer.to_string(pid)]) do
            {"", 1} ->
              :gone

            {<<state, _rest::binary>>, 0} when state in ~c"ZXx" ->
              if attempts <= 0 do
                :still_present
              else
                Process.sleep(20)
                await_gone.(await_gone, attempts - 1)
              end

            {state, 0} ->
              {:alive, state}

            unexpected ->
              {:unexpected, unexpected}
          end
        end

        assert await_gone.(await_gone, 100) == :gone
      end
    end

    test "inspection timeout reaps the child and does not recover a workspace", %{tmp_dir: tmp} do
      repo = local_git_repo!(Path.join(tmp, "source"))
      issue = repo_issue!(repo, "CYM-96", "Keep scaffold", "KS")
      path = workspace_fixture(issue)
      scaffold = Path.join(path, ".codex")
      File.mkdir_p!(scaffold)
      original = File.stat!(scaffold)
      test = self()

      with_mocks [
        {CodexAdapter, [:passthrough],
         probe_port: fn launch, deadline, owner, limit ->
           :meck.passthrough([
             %{launch | executable: ~c"/bin/sleep", args: [~c"6"]},
             deadline,
             owner,
             limit
           ])
         end},
        {PortKiller, [:passthrough],
         close_and_await: fn port ->
           if Port.info(port, :name) == {:name, ~c"/bin/sleep"} do
             send(test, {:closing_inspection_child, Port.info(port, :os_pid)})
           end

           :meck.passthrough([port])
         end}
      ] do
        task =
          Task.async(fn ->
            Workspace.git_inspect(path, ["rev-parse", "--show-prefix"], timeout_ms: 500)
          end)

        assert {:ok, {:error, :git_inspection_incomplete}} = Task.yield(task, 1_900)
        assert_receive {:closing_inspection_child, {:os_pid, pid}}

        # The child is gone only when it has no row in ps.
        await_gone = fn await_gone, attempts ->
          case System.cmd("/bin/ps", ["-o", "state=", "-p", Integer.to_string(pid)]) do
            {"", 1} ->
              :gone

            {<<state, _rest::binary>>, 0} when state in ~c"ZXx" ->
              if attempts <= 0 do
                :still_present
              else
                Process.sleep(20)
                await_gone.(await_gone, attempts - 1)
              end

            {state, 0} ->
              {:alive, state}

            unexpected ->
              {:unexpected, unexpected}
          end
        end

        assert await_gone.(await_gone, 100) == :gone

        assert {:error, :git_inspection_incomplete} = Workspace.ensure_for_issue(issue)
        assert File.ls!(path) == [".codex"]
        assert File.stat!(scaffold).inode == original.inode
      end
    end

    test "a pipe config include is timed out killed and leaves the workspace untouched", %{
      tmp_dir: tmp
    } do
      release_pipe = fn pipe ->
        try do
          System.cmd("/bin/sh", [
            "-c",
            "if [ -p \"$1\" ]; then exec 3<>\"$1\"; rm -f \"$1\"; fi",
            "sh",
            pipe
          ])
        rescue
          _ -> :ok
        end
      end

      repo = Path.join(tmp, "blocked")
      File.mkdir_p!(repo)
      assert {_, 0} = System.cmd("/usr/bin/git", ["init", "--quiet"], cd: repo)
      pipe = Path.join(tmp, "blocked-include.fifo")
      assert {_, 0} = System.cmd("/usr/bin/mkfifo", [pipe])
      on_exit(fn -> release_pipe.(pipe) end)
      File.write!(Path.join(repo, ".git/config"), "[include]\n\tpath = #{pipe}\n", [:append])
      assert %File.Stat{type: :other} = File.lstat!(pipe)
      test = self()

      with_mock PortKiller, [:passthrough],
        close_and_await: fn port ->
          if Port.info(port, :name) == {:name, ~c"/usr/bin/git"} do
            send(
              test,
              {:closing_blocked_inspection_child, Process.get(:"$callers"),
               Port.info(port, :name), Port.info(port, :os_pid)}
            )
          end

          :meck.passthrough([port])
        end do
        task =
          Task.Supervisor.async_nolink(Cympho.TaskSupervisor, fn ->
            Workspace.git_inspect(repo, ["rev-parse", "--show-prefix"], timeout_ms: 500)
          end)

        yielded = Task.yield(task, 6_000)

        if is_nil(yielded) do
          release_pipe.(pipe)
          Task.shutdown(task, :brutal_kill)
        end

        assert {:ok, {:error, :git_inspection_incomplete}} = yielded

        task_pid = task.pid

        assert_receive {:closing_blocked_inspection_child, [^task_pid | _callers],
                        {:name, ~c"/usr/bin/git"}, {:os_pid, pid}},
                       2_000

        await_gone = fn await_gone, attempts ->
          case System.cmd("/bin/ps", ["-o", "state=", "-p", Integer.to_string(pid)]) do
            {"", 1} ->
              :gone

            {<<state, _rest::binary>>, 0} when state in ~c"ZXx" ->
              if attempts <= 0 do
                :still_present
              else
                Process.sleep(20)
                await_gone.(await_gone, attempts - 1)
              end

            {state, 0} ->
              {:alive, state}

            unexpected ->
              {:unexpected, unexpected}
          end
        end

        assert await_gone.(await_gone, 100) == :gone
      end

      source = local_git_repo!(Path.join(tmp, "source"))
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-100", "Block on pipe include", "PI")
      path = workspace_fixture(issue)
      File.mkdir_p!(path)
      assert {_, 0} = System.cmd("/usr/bin/git", ["init", "--quiet"], cd: path)
      leaf_pipe = Path.join(path, "include.fifo")
      assert {_, 0} = System.cmd("/usr/bin/mkfifo", [leaf_pipe])
      on_exit(fn -> release_pipe.(leaf_pipe) end)

      File.write!(
        Path.join(path, ".git/config"),
        "[include]\n\tpath = #{leaf_pipe}\n",
        [:append]
      )

      entries_before = File.ls!(path) |> Enum.sort()

      ensure_task = Task.async(fn -> Workspace.ensure_for_issue(issue) end)
      ensure_yielded = Task.yield(ensure_task, 10_000)

      if is_nil(ensure_yielded) do
        release_pipe.(leaf_pipe)
        Task.shutdown(ensure_task, :brutal_kill)
      end

      assert {:ok, {:error, :git_inspection_incomplete}} = ensure_yielded
      assert File.ls!(path) |> Enum.sort() == entries_before
      assert %File.Stat{type: :other} = File.lstat!(leaf_pipe)
    end
  end

  describe "ensure_for_issue/1" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      on_exit(fn -> File.rm_rf!(tmp) end)
      %{source: local_git_repo!(Path.join(tmp, "source"))}
    end

    test "clones a configured repository when the issue path is absent", %{source: source} do
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-91", "Provision missing workspace", "PM")
      path = workspace_fixture(issue)

      refute File.exists?(path)
      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      assert_git_workspace(path)
    end

    test "replaces the known empty CLI control-directory scaffold with a clone", %{source: source} do
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-92", "Recover CLI scaffold", "RS")
      path = workspace_fixture(issue)

      for dirname <- [".git", ".agents", ".codex"] do
        File.mkdir_p!(Path.join(path, dirname))
      end

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      refute File.exists?(Path.join(path, ".agents"))
      refute File.exists?(Path.join(path, ".codex"))
      assert_git_workspace(path)
    end

    test "recovers a completely empty directory with a clone", %{source: source} do
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-90", "Recover empty directory", "RE")
      path = workspace_fixture(issue)
      File.mkdir_p!(path)

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      assert File.read!(Path.join(path, "README.md")) == "# Test\n"
      assert_git_workspace(path)
    end

    test "preserves an arbitrary non-empty non-Git workspace", %{source: source} do
      issue = repo_issue!(source, "CYM-93", "Preserve local files", "PL")
      path = workspace_fixture(issue)
      important_path = Path.join(path, "important.txt")

      File.mkdir_p!(path)
      File.write!(important_path, "do not overwrite")

      assert {:error, {:workspace_not_git_repo, ^path}} = Workspace.ensure_for_issue(issue)
      assert File.read!(important_path) == "do not overwrite"
      refute File.exists?(Path.join(path, "README.md"))
    end

    test "reuses an existing Git workspace without resetting its files", %{source: source} do
      set_default_repo(source)
      issue = repo_issue!(nil, "CYM-94", "Reuse checkout", "RC")
      path = workspace_fixture(issue)
      marker_path = Path.join(path, "local-change.txt")
      readme = Path.join(path, "README.md")

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      File.write!(marker_path, "keep me")
      File.write!(readme, "staged work")
      assert {_, 0} = System.cmd("git", ["add", "README.md"], cd: path)
      File.write!(readme, "tracked edit")
      head = git_head!(path)
      git_files = Enum.map([".git/HEAD", ".git/index"], &Path.join(path, &1))
      before_reuse = Enum.map(git_files, &File.read/1)
      index_inode = File.stat!(Path.join(path, ".git/index")).inode
      reflog_before = File.read(Path.join(path, ".git/logs/HEAD"))

      assert {:ok, ^path} = Workspace.ensure_for_issue(issue)
      assert File.read!(marker_path) == "keep me"
      assert File.read!(readme) == "tracked edit"
      assert git_head!(path) == head
      assert Enum.map(git_files, &File.read/1) == before_reuse
      assert File.stat!(Path.join(path, ".git/index")).inode == index_inode
      assert File.read(Path.join(path, ".git/logs/HEAD")) == reflog_before
      assert staging_paths(path) == []
    end
  end

  defp workspace_fixture(issue) do
    path = Workspace.workspace_path(issue)

    on_exit(fn ->
      for entry <- [path | staging_paths(path)], do: File.rm_rf!(entry)
    end)

    path
  end

  defp staging_paths(path),
    do:
      Path.wildcard(Path.join(Path.dirname(path), ".staging-#{Path.basename(path)}-*"),
        match_dot: true
      )

  defp set_default_repo(url) do
    original = Application.fetch_env(:cympho, :workspace_default_repo)

    on_exit(fn ->
      case original do
        {:ok, old_url} -> Application.put_env(:cympho, :workspace_default_repo, old_url)
        :error -> Application.delete_env(:cympho, :workspace_default_repo)
      end
    end)

    Application.put_env(:cympho, :workspace_default_repo, url)
  end

  defp git_head!(path) do
    assert {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: path)
    head
  end

  defp object_ids(path) do
    Path.wildcard(Path.join(path, ".git/objects/**/*"))
    |> Enum.flat_map(fn entry ->
      case File.lstat!(entry) do
        %File.Stat{type: :regular, major_device: device, inode: inode} -> [{device, inode}]
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  defp repo_issue!(repo_dir, identifier, title, prefix) do
    {:ok, project} =
      create_project_with_company(%{
        name: "Repo Project #{identifier}",
        prefix: prefix,
        settings: if(repo_dir, do: %{"repo_url" => repo_dir}, else: %{})
      })

    %{
      id: Ecto.UUID.generate(),
      identifier: identifier,
      title: title,
      project_id: project.id
    }
  end

  defp assert_git_workspace(path) do
    assert {"true\n", 0} =
             System.cmd("git", ["-C", path, "rev-parse", "--is-inside-work-tree"])
  end

  defp set_git_env(env) do
    original = Map.new(env, fn {key, _} -> {key, System.get_env(key)} end)

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    System.put_env(env)
  end

  defp local_git_repo!(repo_dir) do
    File.mkdir_p!(repo_dir)

    assert {_output, 0} = System.cmd("git", ["init", "--quiet"], cd: repo_dir)

    assert {_output, 0} =
             System.cmd("git", ["config", "user.email", "test@example.com"], cd: repo_dir)

    assert {_output, 0} = System.cmd("git", ["config", "user.name", "Cympho Test"], cd: repo_dir)

    File.write!(Path.join(repo_dir, "README.md"), "# Test\n")

    assert {_output, 0} = System.cmd("git", ["add", "README.md"], cd: repo_dir)
    assert {_output, 0} = System.cmd("git", ["commit", "--quiet", "-m", "initial"], cd: repo_dir)

    repo_dir
  end
end
