defmodule Cympho.Monitor.HomeTest do
  # async: false: the remembered sandbox root is VM-wide, the locks are node-wide
  # and one test hides the AdapterSessions name for a moment.
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Cympho.AdapterSessions
  alias Cympho.Adapters.{Bubblewrap, LocalSandbox}
  alias Cympho.Monitor.Home

  @root_key {LocalSandbox, :private_root}
  @protected [:settings, :history, :config, :other_cache, :memory, :named, :tool_result]

  setup do
    # test_helper.exs removes the remembered root after the suite, so the real
    # one is put back and only this throwaway tree is removed.
    previous = LocalSandbox.remembered_root()
    dir = Path.join(System.tmp_dir!(), "cympho-home-test-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    {:ok, root} = Bubblewrap.realpath(dir)
    :persistent_term.put(@root_key, root)

    on_exit(fn ->
      if previous,
        do: :persistent_term.put(@root_key, previous),
        else: :persistent_term.erase(@root_key)

      File.rm_rf!(root)
    end)

    company = uuid()
    agent = uuid()
    issue = uuid()

    %{
      root: root,
      company: company,
      agent: agent,
      issue: issue,
      home: home!(root, company, agent, issue)
    }
  end

  test "scan measures the whole home and keeps cache and sessions apart", ctx do
    assert {:ok, [entry]} = Home.scan(ctx.company)
    home = ctx.home

    assert Enum.sort(Map.keys(entry)) ==
             Enum.sort(
               [:agent_id, :issue_id, :bytes, :cache_bytes, :session_bytes] ++
                 [:session_count, :fingerprint, :last_modified]
             )

    assert entry.agent_id == ctx.agent
    assert entry.issue_id == ctx.issue
    assert entry.bytes == home.files |> Map.values() |> Enum.map(&size/1) |> Enum.sum()
    assert entry.cache_bytes == size(home.files.changelog)
    assert entry.session_bytes == size(home.files.transcript) + size(home.files.subagent)
    assert entry.session_count == 1
    assert entry.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    assert %DateTime{} = entry.last_modified
    assert DateTime.diff(DateTime.utc_now(), entry.last_modified) in 0..300
  end

  test "scan lists only canonical, real homes of the requested company", ctx do
    other_company = uuid()
    other = home!(ctx.root, other_company, uuid(), uuid())
    company_dir = Path.join([ctx.root, "homes", ctx.company])
    File.mkdir_p!(Path.join([company_dir, "not-a-uuid", uuid()]))
    File.mkdir_p!(Path.join([company_dir, String.upcase(uuid()), uuid()]))
    File.ln_s!(Path.dirname(other.dir), Path.join(company_dir, uuid()))
    File.ln_s!(other.dir, Path.join([company_dir, ctx.agent, uuid()]))

    assert {:ok, [entry]} = Home.scan(ctx.company)
    assert {entry.agent_id, entry.issue_id} == {ctx.agent, ctx.issue}

    assert {:ok, [other_entry]} = Home.scan(other_company)
    assert other_entry.issue_id == Path.basename(other.dir)

    assert {:ok, []} = Home.scan(uuid())
    assert {:error, :unavailable} = Home.scan(String.upcase(ctx.company))
    assert {:error, :unavailable} = Home.scan("../" <> ctx.company)

    :persistent_term.erase(@root_key)
    assert {:ok, []} = Home.scan(ctx.company)
  end

  test "deleting sessions removes only the transcripts and their subagent files", ctx do
    other = home!(ctx.root, uuid(), ctx.agent, ctx.issue)
    {:ok, [entry]} = Home.scan(ctx.company)
    files = ctx.home.files
    expected = size(files.transcript) + size(files.subagent)

    assert {:ok, %{bytes: ^expected, count: 1, skipped: 0}} =
             Home.delete(ctx.company, entry, :sessions)

    refute File.exists?(files.transcript)
    refute File.exists?(files.subagent)
    assert File.exists?(files.settings)
    for name <- [:changelog | @protected], do: assert(File.exists?(files[name]), "#{name}")
    assert File.dir?(Path.dirname(files.subagent))
    for {_name, path} <- other.files, do: assert(File.exists?(path))

    assert {:ok, [after_delete]} = Home.scan(ctx.company)
    assert after_delete.session_count == 0
    assert after_delete.session_bytes == 0
    assert after_delete.cache_bytes == entry.cache_bytes
    assert after_delete.bytes == entry.bytes - expected
  end

  test "deleting cache removes only the changelog", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    files = ctx.home.files
    expected = size(files.changelog)

    assert {:ok, %{bytes: ^expected, count: 1, skipped: 0}} =
             Home.delete(ctx.company, entry, :cache)

    refute File.exists?(files.changelog)
    assert File.exists?(files.settings)

    for name <- [:transcript, :subagent | @protected],
        do: assert(File.exists?(files[name]), "#{name}")
  end

  test "links and extra hard links are neither counted as removable nor removed", ctx do
    agent = uuid()
    issue = uuid()
    home = Path.join([ctx.root, "homes", ctx.company, agent, issue])
    project = Path.join([home, ".claude", "projects", "-tmp-work"])
    outside = Path.join(ctx.root, "outside")
    File.mkdir_p!(Path.join(outside, "subagents"))
    File.mkdir_p!(project)

    outside_files =
      for name <- ["changelog.md", "#{uuid()}.jsonl", "subagents/agent-x1.jsonl", "target"] do
        path = Path.join(outside, name)
        File.write!(path, "outside")
        path
      end

    File.ln_s!(outside, Path.join([home, ".claude", "cache"]))
    File.ln_s!(outside, Path.join([home, ".claude", "projects", "-linked"]))
    linked = Path.join(project, uuid() <> ".jsonl")
    File.ln_s!(Path.join(outside, "target"), linked)
    keep = Path.join([home, ".claude", "keep.jsonl"])
    File.write!(keep, "kept by another name")
    hard = Path.join(project, uuid() <> ".jsonl")
    File.ln!(keep, hard)
    session = uuid()
    real = Path.join(project, session <> ".jsonl")
    File.write!(real, "real session")
    File.ln_s!(outside, Path.join(project, session))

    {:ok, entries} = Home.scan(ctx.company)
    entry = Enum.find(entries, &(&1.agent_id == agent))
    assert entry.cache_bytes == 0
    assert entry.session_count == 1
    assert entry.session_bytes == size(real)
    assert entry.bytes == size(keep) + size(real)

    assert {:ok, %{bytes: 0, count: 0, skipped: 0}} = Home.delete(ctx.company, entry, :cache)
    {:ok, entries} = Home.scan(ctx.company)
    entry = Enum.find(entries, &(&1.agent_id == agent))
    expected = size(real)

    assert {:ok, %{bytes: ^expected, count: 1, skipped: 0}} =
             Home.delete(ctx.company, entry, :sessions)

    refute File.exists?(real)
    for path <- outside_files, do: assert(File.read!(path) == "outside")
    assert File.read!(hard) == "kept by another name"
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(linked)
  end

  test "a replaced or grown file refuses the whole cleanup", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    files = ctx.home.files
    body = File.read!(files.transcript)
    File.rm!(files.transcript)
    File.write!(files.transcript, body)

    assert {:error, :changed} = Home.delete(ctx.company, entry, :sessions)
    assert {:error, :changed} = Home.delete(ctx.company, entry, :cache)
    assert File.exists?(files.transcript)
    assert File.exists?(files.subagent)
    assert File.exists?(files.changelog)

    {:ok, [entry]} = Home.scan(ctx.company)
    File.write!(files.subagent, "more", [:append])
    assert {:error, :changed} = Home.delete(ctx.company, entry, :sessions)
    assert File.exists?(files.transcript)
  end

  test "mismatched ids, fingerprints and kinds remove nothing", ctx do
    twin = home!(ctx.root, uuid(), ctx.agent, ctx.issue)
    twin_company = twin.dir |> Path.dirname() |> Path.dirname() |> Path.basename()
    sibling = home!(ctx.root, ctx.company, uuid(), uuid())

    sibling_ids = %{
      agent_id: sibling.dir |> Path.dirname() |> Path.basename(),
      issue_id: Path.basename(sibling.dir)
    }

    {:ok, entries} = Home.scan(ctx.company)
    entry = Enum.find(entries, &(&1.agent_id == ctx.agent))

    assert {:error, :changed} = Home.delete(twin_company, entry, :sessions)
    assert {:error, :not_found} = Home.delete(uuid(), entry, :sessions)
    assert {:error, :changed} = Home.delete(ctx.company, Map.merge(entry, sibling_ids), :sessions)
    assert {:error, :not_found} = Home.delete(ctx.company, %{entry | issue_id: uuid()}, :sessions)

    assert {:error, :changed} =
             Home.delete(
               ctx.company,
               %{entry | fingerprint: String.duplicate("0", 64)},
               :sessions
             )

    assert {:error, :invalid} =
             Home.delete(
               ctx.company,
               %{entry | issue_id: String.upcase(entry.issue_id)},
               :sessions
             )

    assert {:error, :invalid} = Home.delete(ctx.company, %{entry | agent_id: ".."}, :cache)
    assert {:error, :invalid} = Home.delete(ctx.company, %{entry | fingerprint: "abc"}, :cache)
    assert {:error, :invalid} = Home.delete(ctx.company, entry, :settings)
    assert {:error, :invalid} = Home.delete("not-a-uuid", entry, :cache)

    for home <- [ctx.home, twin, sibling],
        {_name, path} <- home.files,
        do: assert(File.exists?(path))
  end

  test "an active issue or an unavailable ledger blocks deletion", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    {:ok, _owner} = Registry.register(Cympho.OrchestratorRegistry, ctx.issue, nil)
    assert {:error, :active} = Home.delete(ctx.company, entry, :sessions)
    :ok = Registry.unregister(Cympho.OrchestratorRegistry, ctx.issue)

    session_id = "monitor-home-#{System.unique_integer([:positive])}"

    AdapterSessions.spawn_registered(session_id, [runtime_issue_id: ctx.issue], fn ->
      receive do
        {:cancel_session, ^session_id, _reason} -> :ok
      end
    end)

    assert {:error, :active} = Home.delete(ctx.company, entry, :sessions)
    assert AdapterSessions.cancel_and_wait(session_id, :test_cleanup, 5_000) == :ok

    ledger = Process.whereis(AdapterSessions)
    Process.unregister(AdapterSessions)

    try do
      assert {:error, :unavailable} = Home.delete(ctx.company, entry, :sessions)
    after
      Process.register(ledger, AdapterSessions)
    end

    for {_name, path} <- ctx.home.files, do: assert(File.exists?(path))
    assert {:ok, %{count: 1}} = Home.delete(ctx.company, entry, :sessions)
  end

  test "a scoped launch holds off cleanup and a second cleanup is refused meanwhile", ctx do
    sibling = home!(ctx.root, ctx.company, uuid(), uuid())
    {:ok, entries} = Home.scan(ctx.company)
    entry = Enum.find(entries, &(&1.agent_id == ctx.agent))
    sibling_entry = Enum.find(entries, &(&1.agent_id != ctx.agent))
    holder = hold_scope(ctx)

    task = Task.async(fn -> Home.delete(ctx.company, entry, :sessions) end)
    refute Task.yield(task, 100)
    assert File.exists?(ctx.home.files.transcript)
    assert {:error, :busy} = Home.delete(ctx.company, sibling_entry, :cache)
    assert File.exists?(sibling.files.changelog)

    send(holder, :release)
    assert {:ok, %{count: 1}} = Task.await(task)
    refute File.exists?(ctx.home.files.transcript)
  end

  test "a killed caller does not free the home before its cleanup finishes", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    holder = hold_scope(ctx)
    test = self()
    caller = spawn(fn -> send(test, {:deleted, Home.delete(ctx.company, entry, :sessions)}) end)
    refute_receive {:deleted, _result}, 100
    Process.exit(caller, :kill)
    assert File.exists?(ctx.home.files.transcript)

    log =
      with_info_log(fn ->
        send(holder, :release)
        # The cleanup lock is released only when the surviving task has finished.
        :global.trans({{Home, :cleanup}, self()}, fn -> :ok end, [node()])
      end)

    refute File.exists?(ctx.home.files.transcript)
    refute File.exists?(ctx.home.files.subagent)
    # The surviving worker records the outcome its dead caller never saw.
    assert log =~ "monitor home cleanup"
    refute log =~ "refused"
  end

  test "a cleanup that reaches the home after its deadline removes nothing", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    holder = hold_scope(ctx)
    task = Task.async(fn -> Home.delete(ctx.company, entry, :sessions, deadline_ms: 100) end)
    refute Task.yield(task, 300)

    log =
      with_info_log(fn ->
        send(holder, :release)
        # A definite refusal of its own, never an unknown outcome.
        assert {:error, :expired} = Task.await(task)
      end)

    for {_name, path} <- ctx.home.files, do: assert(File.exists?(path))
    assert log =~ "refused"
    refute log =~ "unknown"
  end

  test "a cleanup that stops after its files went is an unknown outcome, never a refusal", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)

    lost = fn delete ->
      _removed = delete.()
      exit(:lost)
    end

    log =
      with_info_log(fn ->
        assert {:error, :unknown} = Home.delete(ctx.company, entry, :sessions, guard: lost)
      end)

    refute File.exists?(ctx.home.files.transcript)
    assert log =~ "monitor home cleanup outcome unknown"
    refute log =~ "refused"
  end

  test "a removal that ran is reported even when the guard fails afterwards", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    expected = size(ctx.home.files.transcript) + size(ctx.home.files.subagent)

    failing = fn delete ->
      _removed = delete.()
      {:error, :unavailable}
    end

    assert {:ok, %{count: 1, bytes: ^expected}} =
             Home.delete(ctx.company, entry, :sessions, guard: failing)

    refute File.exists?(ctx.home.files.transcript)
  end

  test "the caller's guard runs under the scope lock and can refuse the removal", ctx do
    {:ok, [entry]} = Home.scan(ctx.company)
    scope = {{LocalSandbox, :scoped_home, ctx.company, ctx.agent, ctx.issue}, self()}

    refuse = fn _delete ->
      taken = Task.async(fn -> :global.trans(scope, fn -> :free end, [node()], 0) end)
      if Task.await(taken) == :aborted, do: {:error, :forbidden}, else: {:error, :unlocked}
    end

    assert {:error, :forbidden} = Home.delete(ctx.company, entry, :sessions, guard: refuse)
    for {_name, path} <- ctx.home.files, do: assert(File.exists?(path))

    assert {:ok, %{count: 1}} =
             Home.delete(ctx.company, entry, :sessions, guard: fn delete -> delete.() end)

    refute File.exists?(ctx.home.files.transcript)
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

  defp hold_scope(ctx) do
    test = self()

    holder =
      spawn(fn ->
        LocalSandbox.with_scoped_lock(ctx.company, ctx.agent, ctx.issue, fn ->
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

  defp home!(root, company, agent, issue) do
    dir = Path.join([root, "homes", company, agent, issue])
    project = Path.join([dir, ".claude", "projects", "-tmp-cympho-workspaces-#{issue}"])
    session = uuid()

    files = %{
      settings: {Path.join(dir, ".claude/settings.json"), "{\"model\":\"x\"}"},
      history: {Path.join(dir, ".claude/history.jsonl"), "{\"display\":\"hi\"}\n"},
      config: {Path.join(dir, ".claude.json"), "{}"},
      changelog: {Path.join(dir, ".claude/cache/changelog.md"), "# Changelog\n"},
      other_cache: {Path.join(dir, ".claude/cache/stats.json"), "{\"n\":1}"},
      memory: {Path.join(project, "memory/MEMORY.md"), "remember this"},
      named: {Path.join(project, "notes.jsonl"), "{}\n"},
      transcript: {Path.join(project, session <> ".jsonl"), "{\"type\":\"user\"}\n"},
      subagent:
        {Path.join([project, session, "subagents", "agent-a1b2c3.jsonl"]),
         "{\"type\":\"assistant\"}\n"},
      tool_result: {Path.join([project, session, "tool-results", "out.txt"]), "tool output"}
    }

    for {_name, {path, body}} <- files do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end

    %{dir: dir, files: Map.new(files, fn {name, {path, _body}} -> {name, path} end)}
  end

  defp size(path), do: File.lstat!(path).size
  defp uuid, do: Ecto.UUID.generate()
end
