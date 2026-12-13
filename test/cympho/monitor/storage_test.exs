defmodule Cympho.Monitor.StorageTest do
  use Cympho.DataCase, async: false

  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}
  alias Cympho.Agents.Agent
  alias Cympho.Companies.{Company, CompanyMembership}
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.Issue
  alias Cympho.Monitor.{Home, Size, Storage}
  alias Cympho.{Users, Workspace}

  @root_key {LocalSandbox, :private_root}
  @past System.os_time(:second) - 86_400

  defp tmp_dir! do
    dir = Path.join(System.tmp_dir!(), "monitor-storage-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      File.chmod(dir, 0o700)
      File.rm_rf!(dir)
    end)

    dir
  end

  defp real_tmp_dir! do
    {:ok, dir} = Bubblewrap.realpath(tmp_dir!())
    dir
  end

  defp write!(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    path
  end

  # Walked by priv/monitor_home.py from "/" one real directory at a time, so
  # fixtures use the physical temporary path (macOS reaches it through /var).
  describe "Size" do
    setup do: %{dir: real_tmp_dir!()}

    test "counts regular file bytes in nested directories", %{dir: dir} do
      write!(Path.join(dir, "a"), String.duplicate("a", 10))
      write!(Path.join(dir, "sub/deeper/b"), String.duplicate("b", 5))

      assert Size.app(dir) == 15
    end

    test "never follows symlinks, inside, at the top or anywhere in the root's path", %{dir: dir} do
      outside = real_tmp_dir!()
      big = write!(Path.join(outside, "big"), String.duplicate("x", 1_000))
      write!(Path.join(outside, "real/inner"), "inside")
      write!(Path.join(dir, "own"), "123")
      File.ln_s!(big, Path.join(dir, "file-link"))
      File.ln_s!(outside, Path.join(dir, "dir-link"))
      top = Path.join(real_tmp_dir!(), "top-link")
      File.ln_s!(outside, top)

      assert Size.app(dir) == 3
      assert Size.app(top) == nil
      assert Size.app(Path.join(top, "real")) == nil
      assert Size.checkouts(top, []) == :error
    end

    test "counts a hard-linked file once across one batch of checkouts", %{dir: dir} do
      [one, two] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      first = write!(Path.join(dir, "issue-#{one}/data"), String.duplicate("d", 40))
      File.mkdir_p!(Path.join(dir, "issue-#{two}"))
      File.ln!(first, Path.join(dir, "issue-#{two}/data"))
      File.ln!(first, Path.join(dir, "issue-#{one}/again"))

      assert Size.checkouts(dir, [one, two]) == {:ok, [40, 0]}
    end

    test "a missing checkout is none and a linked one is not followed", %{dir: dir} do
      [missing, linked] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      outside = real_tmp_dir!()
      write!(Path.join(outside, "big"), String.duplicate("x", 1_000))
      File.ln_s!(outside, Path.join(dir, "issue-#{linked}"))

      assert Size.checkouts(dir, [missing, linked]) == {:ok, [0, 0]}
      assert Size.checkouts(Path.join(dir, "missing-root"), [missing]) == :error
    end

    test "an exhausted entry budget is unknown and stays unknown", %{dir: dir} do
      [many, later] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      for n <- 1..5, do: write!(Path.join(dir, "issue-#{many}/f#{n}"), "z")
      write!(Path.join(dir, "issue-#{later}/f"), "z")

      assert Size.checkouts(dir, [many, later], max_entries: 3) == {:ok, [nil, nil]}
      assert Size.checkouts(dir, [many, later]) == {:ok, [5, 1]}
    end

    test "an unreadable directory is unknown without stopping the rest", %{dir: dir} do
      [locked_id, open_id] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      locked = Path.join(dir, "issue-#{locked_id}/locked")
      write!(Path.join(locked, "secret"), "s")
      File.chmod!(locked, 0o000)
      on_exit(fn -> File.chmod(locked, 0o700) end)
      write!(Path.join(dir, "issue-#{open_id}/f"), "12345")

      assert Size.checkouts(dir, [locked_id, open_id]) == {:ok, [nil, 5]}
    end

    test "skipped directories are not counted", %{dir: dir} do
      write!(Path.join(dir, "keep"), "12")
      skipped = Path.join(dir, "nested/skip")
      write!(Path.join(skipped, "inner"), String.duplicate("i", 50))

      assert Size.app(dir, [skipped]) == 2
    end

    test "the fixed /tmp alias of macOS is the one link taken, as the workspace root uses it" do
      dir = "/tmp/monitor-size-#{uniq()}"
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      write!(Path.join(dir, "f"), "abc")

      assert Size.app(dir) == 3
    end
  end

  describe "scan/1 and clean/5" do
    setup do
      company = Repo.insert!(%Company{name: "Storage Co", slug: "storage-#{uniq()}"})
      other = Repo.insert!(%Company{name: "Other Co", slug: "storage-other-#{uniq()}"})
      operator = member!(company)
      plain = member!(company)
      outsider = user!()

      previous_ids = Application.fetch_env(:cympho, :monitor_operator_ids)
      Application.put_env(:cympho, :monitor_operator_ids, [operator.id, outsider.id])

      # The remembered root is canonical in production (LocalSandbox resolves it),
      # and Home refuses a root reached through a link such as macOS /var.
      previous_root = LocalSandbox.remembered_root()
      {:ok, root} = Bubblewrap.realpath(tmp_dir!())
      File.chmod!(root, 0o700)
      :persistent_term.put(@root_key, root)

      on_exit(fn ->
        restore_env(:monitor_operator_ids, previous_ids)

        if previous_root,
          do: :persistent_term.put(@root_key, previous_root),
          else: :persistent_term.erase(@root_key)
      end)

      ada = agent!(company, "Ada")
      bo = agent!(company, "Bo")
      i1 = issue!(company, ada)
      i2 = issue!(company, bo)
      i3 = issue!(company, nil)

      %{
        company: company,
        other: other,
        operator: operator,
        plain: plain,
        outsider: outsider,
        root: root,
        ada: ada,
        bo: bo,
        i1: i1,
        i2: i2,
        i3: i3
      }
    end

    test "groups real workspaces by current assignee, once, without links or other companies",
         ctx do
      outside = write!(Path.join(tmp_dir!(), "outside"), String.duplicate("o", 500))
      w1 = workspace!(ctx.i1.id)
      w2 = workspace!(ctx.i2.id)
      w3 = workspace!(ctx.i3.id)
      shared = write!(Path.join(w1, "shared"), String.duplicate("s", 100))
      write!(Path.join(w1, "src/a.ex"), String.duplicate("a", 20))
      File.ln!(shared, Path.join(w2, "shared"))
      write!(Path.join(w2, "b"), String.duplicate("b", 7))
      File.ln_s!(outside, Path.join(w2, "escape"))
      write!(Path.join(w3, "c"), String.duplicate("c", 3))
      foreign = issue!(ctx.other, nil)
      write!(Path.join(workspace!(foreign.id), "x"), String.duplicate("x", 900))

      assert {:ok, inv} = Storage.scan(ctx.company.id)
      assert inv.company_id == ctx.company.id
      assert %DateTime{} = inv.at
      # The hard-linked file belongs to whichever checkout is measured first.
      assert inv.workspace_bytes == 130
      ada = inv.by_agent[ctx.ada.id].workspace_bytes
      bo = inv.by_agent[ctx.bo.id].workspace_bytes
      assert ada + bo == 127 and ada >= 20 and bo >= 7
      assert is_integer(inv.app_bytes) and inv.app_bytes > 0
    end

    test "lists verified homes; eligible excludes queued work and unknown owners", ctx do
      home!(ctx, ctx.ada.id, ctx.i1.id)
      home!(ctx, ctx.bo.id, ctx.i2.id)
      home!(ctx, Ecto.UUID.generate(), ctx.i3.id)
      run!(ctx, ctx.bo, ctx.i2, "queued")

      assert {:ok, inv} = Storage.scan(ctx.company.id)
      assert inv.harness_status == :ok
      assert keys(inv.homes) == MapSet.new([{ctx.ada.id, ctx.i1.id}, {ctx.bo.id, ctx.i2.id}])
      assert keys(inv.eligible) == MapSet.new([{ctx.ada.id, ctx.i1.id}])
      [ada_home] = Enum.filter(inv.homes, &(&1.agent_id == ctx.ada.id))
      assert inv.by_agent[ctx.ada.id].harness_bytes == ada_home.bytes
      assert inv.harness_bytes > Enum.sum(Enum.map(inv.homes, & &1.bytes))
    end

    test "rejects non-operators, non-members and invalid requests before touching files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)

      assert {:error, :forbidden} =
               Storage.clean(ctx.plain, ctx.company.id, inv, :claude_code, :sessions)

      assert {:error, :forbidden} =
               Storage.clean(ctx.outsider, ctx.company.id, inv, :claude_code, :sessions)

      revoked = %{id: ctx.operator.id, session_version: 1}

      assert {:error, :forbidden} =
               Storage.clean(revoked, ctx.company.id, inv, :claude_code, :sessions)

      assert {:error, :unsupported} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :codex, :sessions)

      assert {:error, :invalid} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :all)

      assert {:error, :invalid} =
               Storage.clean(
                 ctx.operator,
                 ctx.company.id,
                 %{"eligible" => []},
                 :claude_code,
                 :cache
               )

      assert {:error, :mismatch} =
               Storage.clean(
                 ctx.operator,
                 ctx.company.id,
                 %{inv | company_id: ctx.other.id},
                 :claude_code,
                 :cache
               )

      assert {:error, :empty} =
               Storage.clean(
                 ctx.operator,
                 ctx.company.id,
                 %{inv | eligible: []},
                 :claude_code,
                 :cache
               )

      old = %{inv | at: DateTime.add(inv.at, -121)}

      assert {:error, :stale} =
               Storage.clean(ctx.operator, ctx.company.id, old, :claude_code, :cache)

      assert Enum.all?(Map.values(paths), &File.exists?/1)
    end

    test "cache cleanup removes only reviewed cache and records a scoped receipt", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)
      late = home!(ctx, ctx.bo.id, ctx.i3.id)

      assert {:ok, receipt} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :cache)

      assert %{kind: :cache, harness: :claude_code, skipped: 0, count: count, bytes: bytes} =
               receipt

      assert count >= 1 and bytes >= byte_size("changelog")
      refute File.exists?(paths.cache)
      assert File.exists?(paths.session) and File.exists?(paths.settings)
      assert File.exists?(late.cache)

      assert {:ok, %{log: [^receipt | _]}} = Storage.scan(ctx.company.id)
    end

    test "session cleanup keeps protected files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)

      assert {:ok, %{kind: :sessions, count: count, skipped: 0}} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :sessions)

      assert count >= 1
      refute File.exists?(paths.session)
      assert File.exists?(paths.settings)
    end

    test "changed or newly active reviewed homes are skipped, not removed", ctx do
      changed = home!(ctx, ctx.ada.id, ctx.i1.id)
      busy = home!(ctx, ctx.bo.id, ctx.i2.id)
      {:ok, inv} = Storage.scan(ctx.company.id)
      File.write!(changed.cache, "more", [:append])
      run!(ctx, ctx.bo, ctx.i2, "running")

      assert {:ok, %{count: 0, bytes: 0, skipped: 2}} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :cache)

      assert File.exists?(changed.cache) and File.exists?(busy.cache)
    end

    test "a partly removed home counts as skipped and keeps the bytes that went", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      locked = Path.join([ctx.root, "homes", ctx.company.id, ctx.ada.id, ctx.i1.id, ".claude"])
      locked = Path.join(locked, "projects/-locked")
      session = Ecto.UUID.generate()
      stuck = write!(Path.join(locked, session <> ".jsonl"), "kept\n")
      subagent = write!(Path.join([locked, session, "subagents", "agent-a.jsonl"]), "sub\n")
      # The transcript cannot be unlinked; its subagent file can.
      File.chmod!(locked, 0o555)
      on_exit(fn -> File.chmod(locked, 0o700) end)
      {:ok, inv} = Storage.scan(ctx.company.id)

      assert {:ok, %{count: 1, bytes: 7, skipped: 1}} =
               Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :sessions)

      refute File.exists?(paths.session) or File.exists?(subagent)
      assert File.exists?(stuck) and File.exists?(paths.settings)
    end

    test "a session revoked while the cleanup waits keeps the files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)
      user = %{id: ctx.operator.id, session_version: nil}

      assert {:ok, %{count: 0, bytes: 0, skipped: 1}} =
               clean_while_held(ctx, inv, user, fn ->
                 {:ok, _user} = Users.revoke_sessions(ctx.operator)
               end)

      assert File.exists?(paths.session)
    end

    test "a membership lost while the cleanup waits keeps the files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)

      assert {:ok, %{count: 0, skipped: 1}} =
               clean_while_held(ctx, inv, ctx.operator, fn ->
                 Repo.delete_all(
                   from m in CompanyMembership, where: m.user_id == ^ctx.operator.id
                 )
               end)

      assert File.exists?(paths.session)
    end

    test "a run created while the cleanup waits keeps the files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)

      assert {:ok, %{count: 0, skipped: 1}} =
               clean_while_held(ctx, inv, ctx.operator, fn ->
                 run!(ctx, ctx.ada, ctx.i1, "pending")
               end)

      assert File.exists?(paths.session)
    end

    test "a review that expires while the cleanup waits keeps the files", ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)
      inv = %{inv | at: DateTime.add(inv.at, -118)}

      assert {:ok, %{count: 0, skipped: 1}} =
               clean_while_held(ctx, inv, ctx.operator, fn -> Process.sleep(2_500) end)

      assert File.exists?(paths.session)
    end

    test "a confirmed cleanup finishes, logs and records its receipt after its caller stops",
         ctx do
      paths = home!(ctx, ctx.ada.id, ctx.i1.id)
      {:ok, inv} = Storage.scan(ctx.company.id)
      holder = hold_home(ctx)

      caller =
        spawn(fn -> Storage.clean(ctx.operator, ctx.company.id, inv, :claude_code, :sessions) end)

      # The cleanup has reached the home (it holds the node's cleanup lock) before its caller dies.
      await_cleanup_lock()
      Process.exit(caller, :kill)
      assert File.exists?(paths.session)

      log =
        with_info_log(fn ->
          send(holder, :release)

          assert %{kind: :sessions, count: 1, skipped: 0, unknown: 0} =
                   await_receipt(ctx.company.id)
        end)

      refute File.exists?(paths.session)
      assert File.exists?(paths.settings)
      assert log =~ "monitor storage cleanup"
    end

    test "an unreadable sandbox root is unavailable, not empty", ctx do
      home!(ctx, ctx.ada.id, ctx.i1.id)
      File.chmod!(ctx.root, 0o755)

      assert {:ok, %{harness_status: :unavailable, harness_bytes: nil} = inv} =
               Storage.scan(ctx.company.id)

      assert inv.homes == [] and inv.eligible == []
      assert inv.by_agent[ctx.ada.id].harness_bytes == nil
    end

    test "a release root reached through a link is unknown, not measured", ctx do
      target = real_tmp_dir!()
      write!(Path.join(target, "app"), String.duplicate("a", 50))
      link = Path.join(tmp_dir!(), "release")
      File.ln_s!(target, link)
      previous = System.get_env("RELEASE_ROOT")

      on_exit(fn ->
        if previous,
          do: System.put_env("RELEASE_ROOT", previous),
          else: System.delete_env("RELEASE_ROOT")
      end)

      System.put_env("RELEASE_ROOT", link)
      assert {:ok, %{app_bytes: nil}} = Storage.scan(ctx.company.id)
      System.put_env("RELEASE_ROOT", target)
      assert {:ok, %{app_bytes: 50}} = Storage.scan(ctx.company.id)
    end
  end

  describe "receipt/3" do
    test "an unknown outcome is counted apart from definite refusals and kept with what went" do
      outcomes = [
        {:ok, %{count: 2, bytes: 10, skipped: 0}},
        {:ok, %{count: 1, bytes: 7, skipped: 1}},
        {:error, :unknown}
      ]

      assert %{kind: :sessions, harness: :claude_code, count: 3, bytes: 17} =
               receipt = Storage.receipt(:sessions, 4, outcomes)

      # One partial and one never reached are skipped; the unknown one is neither.
      assert {receipt.unknown, receipt.skipped} == {1, 2}
      assert %DateTime{} = receipt.at

      refusals = [{:error, :busy}, {:error, :expired}, {:error, :stale}, {:error, :changed}]

      assert %{count: 0, bytes: 0, unknown: 0, skipped: 4} =
               Storage.receipt(:cache, 4, refusals)
    end
  end

  defp with_info_log(fun) do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      ExUnit.CaptureLog.capture_log([level: :info], fun)
    after
      Logger.configure(level: level)
    end
  end

  defp await_cleanup_lock(tries \\ 100) do
    taken? = :global.trans({{Home, :cleanup}, self()}, fn -> :free end, [node()], 0) == :aborted

    cond do
      taken? ->
        :ok

      tries > 0 ->
        Process.sleep(50)
        await_cleanup_lock(tries - 1)
    end
  end

  defp await_receipt(company_id, tries \\ 100) do
    case Storage.scan(company_id) do
      {:ok, %{log: [receipt | _]}} ->
        receipt

      _none when tries > 0 ->
        Process.sleep(100)
        await_receipt(company_id, tries - 1)
    end
  end

  # Holds Ada's home's scope lock until sent :release.
  defp hold_home(ctx) do
    test = self()

    holder =
      spawn(fn ->
        LocalSandbox.with_scoped_lock(ctx.company.id, ctx.ada.id, ctx.i1.id, fn ->
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :held
    holder
  end

  # Starts a sessions cleanup of Ada's home that waits on the home's scope lock,
  # runs `during` meanwhile, then lets the cleanup reach the files.
  defp clean_while_held(ctx, inv, user, during) do
    holder = hold_home(ctx)
    task = Task.async(fn -> Storage.clean(user, ctx.company.id, inv, :claude_code, :sessions) end)
    refute Task.yield(task, 500)
    during.()
    send(holder, :release)
    Task.await(task, 30_000)
  end

  defp uniq, do: System.unique_integer([:positive])

  defp user! do
    {:ok, user} = Users.create_user(%{email: "op#{uniq()}@example.com", name: "Op"})
    user
  end

  defp member!(company) do
    user = user!()
    Repo.insert!(%CompanyMembership{user_id: user.id, company_id: company.id, role: "owner"})
    user
  end

  defp agent!(company, name),
    do:
      Repo.insert!(%Agent{
        company_id: company.id,
        name: name,
        role: :engineer,
        adapter: :claude_code
      })

  defp issue!(company, assignee),
    do:
      Repo.insert!(%Issue{
        title: "Work",
        company_id: company.id,
        assignee_id: assignee && assignee.id
      })

  defp run!(ctx, agent, issue, status) do
    Repo.insert!(%Run{
      company_id: ctx.company.id,
      agent_id: agent.id,
      issue_id: issue.id,
      status: status,
      adapter: "claude_local"
    })
  end

  defp workspace!(issue_id) do
    path = Path.join(Workspace.workspace_root(), "issue-#{issue_id}")
    File.mkdir_p!(Path.dirname(path))
    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  # A synthetic Claude Code home in the remembered private root, written and
  # then dated a day back so nothing in it looks like live work.
  defp home!(ctx, agent_id, issue_id) do
    home = Path.join([ctx.root, "homes", ctx.company.id, agent_id, issue_id])
    session_id = Ecto.UUID.generate()

    paths = %{
      cache: write!(Path.join(home, ".claude/cache/changelog.md"), "changelog"),
      session: write!(Path.join(home, ".claude/projects/-work/#{session_id}.jsonl"), "{}\n"),
      settings: write!(Path.join(home, ".claude/settings.json"), "{}")
    }

    for path <- Path.wildcard(Path.join(home, "**"), match_dot: true) ++ [home],
        do: File.touch!(path, @past)

    paths
  end

  defp keys(entries), do: MapSet.new(entries, &{&1.agent_id, &1.issue_id})

  defp restore_env(key, {:ok, value}), do: Application.put_env(:cympho, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:cympho, key)
end
