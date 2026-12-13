defmodule CymphoWeb.MonitorAccessTest do
  @moduledoc """
  End-to-end access and cleanup flow for Monitor (/monitor). Only signed-in
  users listed in the operator setting may open it, and only for a company they
  still belong to; no company role grants access. Cleanup runs against a
  throwaway private sandbox root, never a real home.
  """

  use CymphoWeb.LiveCase, async: false

  alias Cympho.Adapters.Bubblewrap
  alias Cympho.{Agents, Companies, Issues, Monitor, Repo}
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Monitor.{Sampler, Storage}

  @root_key {Cympho.Adapters.LocalSandbox, :private_root}

  setup do
    previous = Application.fetch_env(:cympho, :monitor_operator_ids)
    Application.delete_env(:cympho, :monitor_operator_ids)

    on_exit(fn ->
      case previous do
        {:ok, ids} -> Application.put_env(:cympho, :monitor_operator_ids, ids)
        :error -> Application.delete_env(:cympho, :monitor_operator_ids)
      end
    end)

    :ok
  end

  defp user_id(conn), do: Plug.Conn.get_session(conn, :user_id)
  defp enroll(ids), do: Application.put_env(:cympho, :monitor_operator_ids, ids)

  defp operator(role \\ "member") do
    conn = authenticated_conn(%{role: role})
    enroll([user_id(conn)])
    {conn, current_company()}
  end

  defp company!(name) do
    unique = System.unique_integer([:positive])
    {:ok, company} = Companies.create_company(%{name: name, slug: "monitor-#{unique}"})
    company
  end

  defp agent!(company, name) do
    {:ok, agent} =
      Agents.create_agent(%{
        name: name,
        role: :engineer,
        adapter: :claude_code,
        company_id: company.id
      })

    agent
  end

  # An issue the agent owns, with one past run so the home has a real owner.
  defp issue!(company, agent, status \\ "completed") do
    {:ok, issue} =
      Issues.create_issue(%{
        title: "Monitor probe",
        company_id: company.id,
        assignee_id: agent.id
      })

    Repo.insert!(%Run{
      company_id: company.id,
      agent_id: agent.id,
      issue_id: issue.id,
      status: status,
      adapter: "claude_code"
    })

    issue
  end

  defp assert_left_monitor(result) do
    assert {:error, {kind, %{to: to}}} = result
    assert kind in [:redirect, :live_redirect]
    refute to =~ "/monitor"
  end

  describe "who can open Monitor" do
    test "an unauthenticated browser is sent to sign in, on GET and on live mount" do
      enroll([Ecto.UUID.generate()])

      assert redirected_to(get(build_conn(), "/monitor")) =~ "/login"
      assert {:error, {:redirect, %{to: to}}} = live(build_conn(), "/monitor")
      assert to =~ "/login"
    end

    test "a company owner who is not enrolled is turned away and sees no link" do
      conn = authenticated_conn(%{role: "owner", is_board_member: true})

      for ids <- [nil, [], [Ecto.UUID.generate()]] do
        if ids, do: enroll(ids), else: Application.delete_env(:cympho, :monitor_operator_ids)

        refute redirected_to(get(conn, "/monitor")) =~ "/monitor"
        assert_left_monitor(live(conn, "/monitor"))

        refute conn |> get("/agents") |> html_response(200) =~ "/monitor"
        {:ok, _view, html} = live(conn, "/agents")
        refute html =~ "/monitor"
      end
    end

    test "an enrolled operator with a plain member role sees the link and the page" do
      {conn, _company} = operator("member")

      assert conn |> get("/agents") |> html_response(200) =~ ~s(href="/monitor")

      {:ok, view, _html} = live(conn, "/monitor")
      assert has_element?(view, "#monitor-mode")
      assert has_element?(view, "#monitor-tab-storage")
    end
  end

  describe "revocation while connected" do
    test "removing the operator from the setting ends the page on the next event" do
      {conn, _company} = operator()
      {:ok, view, _html} = live(conn, "/monitor")

      enroll([])

      assert_left_monitor(render_click(view, "tab", %{"value" => "storage"}))
    end

    test "losing the company membership ends the page on the next event" do
      {conn, company} = operator()
      {:ok, view, _html} = live(conn, "/monitor")

      {:ok, _} = Companies.delete_membership(Companies.get_membership(user_id(conn), company.id))

      assert_left_monitor(render_click(view, "interval", %{"value" => "hour"}))
    end

    test "a page rendered for an operator cannot connect after revocation" do
      {conn, _company} = operator()
      conn = get(conn, "/monitor")
      assert html_response(conn, 200)

      enroll([])

      assert_left_monitor(live(conn))
    end
  end

  describe "tenant isolation" do
    test "the page shows only the selected company's agents" do
      {conn, company} = operator()
      own = agent!(company, "Monitor Own Agent")

      other = company!("Monitor Other Tenant")
      agent!(other, "Monitor Foreign Agent")

      {:ok, _} =
        Companies.create_membership(%{
          user_id: user_id(conn),
          company_id: other.id,
          role: "owner"
        })

      {:ok, view, _html} = live(conn, "/monitor")
      html = agents_on_disk!(view)

      assert html =~ own.name
      refute html =~ "Monitor Foreign Agent"
    end

    test "a company the operator does not belong to cannot be selected through the session" do
      {conn, company} = operator()
      own = agent!(company, "Monitor Own Agent")

      other = company!("Monitor Forged Tenant")
      agent!(other, "Monitor Forged Agent")

      conn = Plug.Conn.put_session(conn, :company_id, other.id)
      {:ok, view, _html} = live(conn, "/monitor")
      html = agents_on_disk!(view)

      assert html =~ own.name
      refute html =~ "Monitor Forged Agent"
      refute html =~ other.name
    end
  end

  describe "reviewed cleanup on synthetic private homes" do
    setup do
      {conn, company} = operator()
      root = private_root!()

      idle_agent = agent!(company, "Monitor Idle Agent")
      idle_issue = issue!(company, idle_agent)
      busy_agent = agent!(company, "Monitor Busy Agent")
      busy_issue = issue!(company, busy_agent, "running")

      other = company!("Monitor Home Tenant")
      other_agent = agent!(other, "Monitor Home Foreign")
      other_issue = issue!(other, other_agent)

      %{
        conn: conn,
        company: company,
        idle_issue: idle_issue,
        busy_issue: busy_issue,
        idle: home!(root, company, idle_agent, idle_issue),
        busy: home!(root, company, busy_agent, busy_issue),
        foreign: home!(root, other, other_agent, other_issue)
      }
    end

    test "only the inactive owned home is eligible", ctx do
      assert {:ok, inventory} = Storage.scan(ctx.company.id)

      assert Enum.map(inventory.eligible, & &1.issue_id) == [ctx.idle_issue.id]

      assert inventory.homes |> Enum.map(& &1.issue_id) |> Enum.sort() ==
               Enum.sort([ctx.idle_issue.id, ctx.busy_issue.id])
    end

    test "saved sessions need a live review and acknowledgement, then touch only the eligible home",
         ctx do
      fresh_samples!(ctx.company)
      view = storage_view!(ctx.conn)

      # Nothing reviewed yet: a forged confirmation does nothing.
      forge_confirm(view, "forged")
      assert File.exists?(ctx.idle.session)

      # A cancelled review cannot be replayed.
      review_sessions!(view)
      cancelled = review_token(view)
      render_click(view, "close", %{})
      forge_confirm(view, cancelled)
      assert File.exists?(ctx.idle.session)

      # The acknowledgement starts unchecked and is enforced on the server.
      review_sessions!(view)
      assert has_element?(view, "#monitor-confirm[disabled]")
      forge_confirm(view, review_token(view))
      assert File.exists?(ctx.idle.session)

      view |> element("#monitor-ack") |> render_click()
      used = review_token(view)
      view |> element("#monitor-confirm") |> render_click()
      render_async(view, 5_000)

      refute File.exists?(ctx.idle.session)
      refute File.exists?(ctx.idle.subagent)
      assert_kept(ctx.idle, [:cache, :settings, :history])
      assert_kept(ctx.busy, [:session, :subagent, :cache, :settings, :history])
      assert_kept(ctx.foreign, [:session, :subagent, :cache, :settings, :history])

      # The used review is single-use and never picks up new candidates.
      later = Path.join(Path.dirname(ctx.idle.session), Ecto.UUID.generate() <> ".jsonl")
      File.write!(later, ~s({"type":"synthetic"}\n))
      backdate!(later)
      forge_confirm(view, used)
      assert File.exists?(later)
    end

    test "cache review removes only disposable cache in the eligible home", ctx do
      fresh_samples!(ctx.company)
      view = storage_view!(ctx.conn)

      view |> element("#monitor-review-cache") |> render_click()
      # Cache is not saved work; acknowledge only if the dialog asks for it.
      if has_element?(view, "#monitor-ack"), do: view |> element("#monitor-ack") |> render_click()
      view |> element("#monitor-confirm") |> render_click()
      render_async(view, 5_000)

      refute File.exists?(ctx.idle.cache)
      assert_kept(ctx.idle, [:session, :subagent, :settings, :history])
      assert_kept(ctx.busy, [:cache, :session])
      assert_kept(ctx.foreign, [:cache, :session])
    end

    test "a session changed after review is skipped", ctx do
      fresh_samples!(ctx.company)
      view = storage_view!(ctx.conn)

      review_sessions!(view)
      File.write!(ctx.idle.session, ~s({"type":"changed"}\n), [:append])
      view |> element("#monitor-ack") |> render_click()
      view |> element("#monitor-confirm") |> render_click()
      render_async(view, 5_000)

      assert File.exists?(ctx.idle.session)
      assert_kept(ctx.idle, [:settings, :history])
    end

    test "stale readings block cleanup", ctx do
      # No sampler runs in this test, so Monitor has no fresh sample.
      view = storage_view!(ctx.conn)

      review_sessions!(view)
      render_click(view, "ack", %{})
      forge_confirm(view, review_token(view))

      assert_kept(ctx.idle, [:session, :subagent, :cache, :settings, :history])
    end
  end

  # Agent RAM rows wait for agent execution, which is off in tests; the company's
  # agents always show under Storage & sessions, By agent, once the first scan lands.
  defp agents_on_disk!(view) do
    render_async(view, 5_000)
    view |> element("#monitor-tab-storage") |> render_click()
    html = view |> element(~s(button[phx-click="group"][value="agent"])) |> render_click()
    assert has_element?(view, "table.mon-file-agents")
    html
  end

  defp storage_view!(conn) do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)
    render_click(view, "tab", %{"value" => "storage"})
    view
  end

  defp review_sessions!(view) do
    render_click(view, "manage", %{"adapter" => "claude_code"})
    render_click(view, "review_sessions", %{})
  end

  # Sends `confirm` as a client could, bypassing the button, and waits for any
  # cleanup it might have started so a wrong deletion cannot hide behind timing.
  defp forge_confirm(view, review) do
    render_click(view, "confirm", %{"review" => review})
    render_async(view, 5_000)
  end

  defp review_token(view) do
    if has_element?(view, "#monitor-confirm") do
      view
      |> element("#monitor-confirm")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("phx-value-review")
      |> List.first()
    end
  end

  defp fresh_samples!(company) do
    start_supervised!(Sampler)
    wait_until(fn -> refute Monitor.read(company.id, :minute).stale? end, 15_000, 200)
  end

  defp assert_kept(home, keys) do
    for key <- keys, do: assert(File.exists?(home[key]), "#{key} was removed")
  end

  # A throwaway private root in place of LocalSandbox's remembered one; the
  # previous value is restored so test_helper never removes ours or loses its own.
  defp private_root! do
    previous = :persistent_term.get(@root_key, nil)
    {:ok, tmp} = Bubblewrap.realpath(System.tmp_dir!())
    root = Path.join(tmp, "cympho-monitor-access-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    :persistent_term.put(@root_key, root)

    on_exit(fn ->
      if previous,
        do: :persistent_term.put(@root_key, previous),
        else: :persistent_term.erase(@root_key)

      File.rm_rf!(root)
    end)

    root
  end

  # A scoped Claude Code home with one saved session, its subagent transcript,
  # disposable cache and protected files, all older than any recent activity.
  defp home!(root, company, agent, issue) do
    home = Path.join([root, "homes", company.id, agent.id, issue.id])
    session = Ecto.UUID.generate()
    project = Path.join([home, ".claude", "projects", "-workspace"])

    files = %{
      session: Path.join(project, session <> ".jsonl"),
      subagent: Path.join([project, session, "subagents", "agent-1.jsonl"]),
      cache: Path.join([home, ".claude", "cache", "changelog.md"]),
      settings: Path.join([home, ".claude", "settings.json"]),
      history: Path.join([home, ".claude", "history.jsonl"])
    }

    for {_key, path} <- files do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, ~s({"type":"synthetic"}\n))
    end

    Enum.each([home | Path.wildcard(Path.join(home, "**"), match_dot: true)], &backdate!/1)
    files
  end

  defp backdate!(path), do: File.touch!(path, System.os_time(:second) - 2 * 86_400)
end
