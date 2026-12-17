defmodule CymphoWeb.TeamRailLiveTest do
  use CymphoWeb.LiveCase, async: true

  alias Cympho.Agents
  alias Cympho.Approvals
  alias Cympho.Finances.BudgetPolicy
  alias Cympho.Finances.TokenUsage
  alias Cympho.Repo
  alias CymphoWeb.TeamRailLive

  defp session(conn, company_id) do
    %{
      "user_id" => Plug.Conn.get_session(conn, :user_id),
      "company_id" => company_id,
      "session_version" => 0
    }
  end

  defp agent!(company, name, status) do
    {:ok, agent} =
      Agents.create_agent(%{name: name, role: :engineer, status: status, company_id: company.id})

    agent
  end

  defp ask_for_approval!(agent) do
    {:ok, approval} =
      Approvals.create_approval(%{type: "launch_gate", requested_by_agent_id: agent.id})

    approval
  end

  defp rows(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(".roster li")
    |> Enum.map(fn li ->
      %{
        name: li |> Floki.find(".m-name") |> Floki.text(),
        word: li |> Floki.find(".m-word") |> Floki.text(),
        chip: li |> Floki.find(".fy") |> Floki.text(),
        pin: "pin" in (li |> Floki.attribute("class") |> List.first("") |> String.split())
      }
    end)
  end

  defp spend!(company, limit, spent) do
    %BudgetPolicy{}
    |> BudgetPolicy.changeset(%{
      company_id: company.id,
      scope: "company",
      period: "monthly",
      budget_limit_usd: Decimal.new(limit),
      warning_threshold_pct: Decimal.new("80.0")
    })
    |> Repo.insert!()

    Repo.insert!(%TokenUsage{
      company_id: company.id,
      provider: "test",
      model: "test",
      input_tokens: 100,
      output_tokens: 50,
      total_tokens: 150,
      cost_usd: Decimal.new(spent)
    })
  end

  defp dots(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(".roster li")
    |> Enum.filter(&(Floki.find(&1, ~s(.m-name .m-dot[aria-label="new reply"])) != []))
    |> Enum.map(&(&1 |> Floki.find(".m-name") |> Floki.text()))
  end

  defp chat_reply!(company, agent, user) do
    {:ok, question} = Cympho.Chat.send_message(company.id, agent, user, "How is it going?")
    turn_id = Ecto.UUID.generate()
    [_] = Cympho.Chat.claim([question.id], turn_id)
    {:ok, _reply} = Cympho.Chat.complete_turn(turn_id, %{body: "On track."})
  end

  setup %{conn: conn, current_company: company} do
    mira = agent!(company, "Mira", :paused)
    priya = agent!(company, "Priya", :idle)
    ravi = agent!(company, "Ravi", :idle)
    theo = agent!(company, "Theo", :running)
    _ada = agent!(company, "Ada", :idle)

    ask_for_approval!(mira)
    ask_for_approval!(priya)
    ask_for_approval!(ravi)
    ravi_second = ask_for_approval!(ravi)
    ask_for_approval!(theo)

    %{conn: conn, company: company, ravi_second: ravi_second}
  end

  test "orders the team: stopped first, then agents with items for you, then the rest", %{
    conn: conn,
    company: company
  } do
    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    # r3: Mira was paused with nobody recorded as the pauser, so the merged
    # backend lists her as her own "Resume Mira" item (B2) beside her approval.
    assert rows(html) == [
             %{name: "Mira", word: "Paused", chip: "2 for you", pin: true},
             %{name: "Priya", word: "Idle", chip: "1 for you", pin: false},
             %{name: "Ravi", word: "Idle", chip: "2 for you", pin: false},
             %{name: "Theo", word: "Working", chip: "1 for you", pin: false},
             %{name: "Ada", word: "Idle", chip: "", pin: false}
           ]

    doc = Floki.parse_fragment!(html)
    assert [section] = Floki.find(doc, ~s(section.team[aria-label="Your team"]))
    assert [toggle] = Floki.find(section, "button.team-h")
    assert Floki.attribute(toggle, "aria-expanded") == ["true"]
    assert Floki.attribute(toggle, "aria-controls") == ["team-roster"]
    assert [_] = Floki.find(section, "ul#team-roster.roster")
    assert [see_all] = Floki.find(section, "a.see-all")
    assert Floki.attribute(see_all, "href") == ["/agents"]
  end

  # VR 11: "Engineer 1 · Idle · 1 for you" cut "Idle" to "I…" in the 248 px rail. The rail
  # row shows the compact count chip; "for you" stays in the markup for screen readers.
  test "the rail row shows the compact for-you count", %{conn: conn, company: company} do
    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    chips = html |> Floki.parse_fragment!() |> Floki.find(".mate .fy .fy-t")
    assert chips != []
    assert Enum.all?(chips, &(Floki.text(&1) == " for you"))

    css = File.read!(Path.expand("../../../assets/css/r3.css", __DIR__))

    assert css =~
             ".cy-r3 .rail .mate .fy-t{position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0)"

    assert css =~ ".cy-r3 .rail .mate .fy{min-width:20px;padding:0 6px;text-align:center}"
  end

  # The heartbeat skips a sleeping agent (agent_heartbeat.ex), so "Idle" would say it takes work.
  test "a sleeping agent reads Sleeping, not Idle", %{conn: conn, company: company} do
    agent!(company, "Nia", :sleeping)

    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    assert %{word: "Sleeping", pin: false} = html |> rows() |> Enum.find(&(&1.name == "Nia"))
  end

  test "Working comes from a running agent run, whatever the stored status", %{
    conn: conn,
    company: company
  } do
    agent_id = fn name -> Repo.get_by!(Agents.Agent, company_id: company.id, name: name).id end
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "On the rail", company_id: company.id})
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    run! = fn name, status ->
      Repo.insert!(%Cympho.HeartbeatEngine.Run{
        company_id: company.id,
        agent_id: agent_id.(name),
        issue_id: issue.id,
        status: status,
        adapter: "claude_code",
        started_at: if(status != "queued", do: now),
        completed_at: if(status == "completed", do: now)
      })
    end

    run!.("Mira", "running")
    run!.("Ada", "completed")
    run!.("Ravi", "queued")

    {:ok, view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
    assert %{word: "Idle"} = html |> rows() |> Enum.find(&(&1.name == "Priya"))

    run = run!.("Priya", "running")
    CymphoWeb.Events.broadcast_run_progress(issue, run.id, %{bytes: 1, chunks: 1})

    wait_until(fn ->
      words = view |> render() |> rows() |> Map.new(&{&1.name, &1.word})
      assert words["Priya"] == "Working"
      assert words["Mira"] == "Paused"
      assert words["Ada"] == "Idle"
      assert words["Theo"] == "Working"
      assert words["Ravi"] == "Idle"
    end)
  end

  # The control room has its own Agents list, so the rail starts closed here (N2).
  test "the team list starts closed on a goal's control room" do
    js = File.read!(Path.join(File.cwd!(), "assets/js/app.js"))

    line =
      ~S"if (/^\/goals\/[^/]+\/run\/?$/.test(window.location.pathname))" <>
        " return this.setOpen(false);"

    assert js =~ line
    {control_room, _} = :binary.match(js, line)
    {stored, _} = :binary.match(js, "const stored = this.stored();")
    assert control_room < stored
    assert js =~ "if (window.location.pathname === '/agents') return this.setOpen(false)"
  end

  test "the for-you chips add up to the Inbox count", %{conn: conn, company: company} do
    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    chips =
      html
      |> rows()
      |> Enum.map(fn %{chip: chip} -> chip |> String.split(" ") |> hd() end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.to_integer/1)
      |> Enum.sum()

    user = %{id: Plug.Conn.get_session(conn, :user_id)}
    assert chips == Cympho.OwnerAttention.unresolved_count(company.id, user)
  end

  test "never lists another company's agents", %{conn: conn, company: company} do
    {:ok, other} =
      Cympho.Companies.create_company(%{
        name: "Other Co",
        slug: "other-co-#{System.unique_integer([:positive])}"
      })

    agent!(other, "Outsider", :error)

    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
    refute html =~ "Outsider"
  end

  test "renders nothing for a session company the user does not belong to", %{conn: conn} do
    {:ok, other} =
      Cympho.Companies.create_company(%{
        name: "Not Mine",
        slug: "not-mine-#{System.unique_integer([:positive])}"
      })

    agent!(other, "Stranger", :error)

    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, other.id))

    refute html =~ "Stranger"
  end

  test "renders nothing without a signed-in user" do
    conn = Phoenix.ConnTest.build_conn() |> Plug.Test.init_test_session(%{})

    {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: %{})

    assert Floki.find(Floki.parse_fragment!(html), "section.team") == []
  end

  test "an owner-attention change refreshes the chips", %{
    conn: conn,
    company: company,
    ravi_second: approval
  } do
    {:ok, view, _html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    {:ok, _} =
      Approvals.resolve_approval(approval.id, :approved, %{
        resolution_reason: "Approved in test"
      })

    send(view.pid, {:owner_attention_changed, company.id})

    wait_until(fn ->
      ravi = view |> render() |> rows() |> Enum.find(&(&1.name == "Ravi"))
      assert ravi.chip == "1 for you"
    end)
  end

  test "a blocked task's chip follows its agent live, and the chips add up to the badge", %{
    conn: conn,
    company: company
  } do
    user = %{id: Plug.Conn.get_session(conn, :user_id)}
    agent_id = fn name -> Repo.get_by!(Agents.Agent, company_id: company.id, name: name).id end

    {:ok, task} =
      Cympho.Issues.create_issue(%{title: "Waiting on a decision", company_id: company.id})

    {:ok, task} = Cympho.Issues.transition_issue(task, :blocked)
    {:ok, view, _html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

    chips = fn ->
      view |> render() |> rows() |> Map.new(&{&1.name, &1.chip})
    end

    chip_sum = fn ->
      chips.()
      |> Map.values()
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&(&1 |> String.split(" ") |> hd() |> String.to_integer()))
      |> Enum.sum()
    end

    # Unassigned, it counts for no agent.
    assert chips.()["Ada"] == ""

    {:ok, task} = Cympho.Issues.update_issue(task, %{assignee_id: agent_id.("Ada")})
    wait_until(fn -> assert chips.()["Ada"] == "1 for you" end)
    assert chip_sum.() == Cympho.OwnerAttention.unresolved_count(company.id, user)

    {:ok, _task} = Cympho.Issues.update_issue(task, %{assignee_id: agent_id.("Priya")})

    wait_until(fn ->
      assert chips.()["Ada"] == ""
      assert chips.()["Priya"] == "2 for you"
    end)

    assert chip_sum.() == Cympho.OwnerAttention.unresolved_count(company.id, user)
  end

  describe "the unread-reply dot" do
    test "a reply lights the agent's row live and the phone Team tab; opening it clears both",
         %{conn: conn, company: company} do
      user = Cympho.Repo.get!(Cympho.Users.User, Plug.Conn.get_session(conn, :user_id))
      priya = Repo.get_by!(Agents.Agent, company_id: company.id, name: "Priya")

      {:ok, view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
      assert dots(html) == []
      assert_push_event(view, "team_dot", %{on: false})

      chat_reply!(company, priya, user)

      wait_until(fn -> assert view |> render() |> dots() == ["Priya"] end)
      assert_push_event(view, "team_dot", %{on: true})

      :ok = Cympho.Chat.mark_read(company.id, priya.id, user.id)

      wait_until(fn -> assert view |> render() |> dots() == [] end)
      assert_push_event(view, "team_dot", %{on: false})
    end

    test "another user's chat never shows a dot", %{conn: conn, company: company} do
      unique = System.unique_integer([:positive])

      {:ok, other} =
        Cympho.Users.create_user(%{email: "other-#{unique}@example.com", name: "Other"})

      {:ok, _} =
        Cympho.Companies.create_membership(%{
          user_id: other.id,
          company_id: company.id,
          role: "member"
        })

      priya = Repo.get_by!(Agents.Agent, company_id: company.id, name: "Priya")
      chat_reply!(company, priya, other)

      {:ok, view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
      assert dots(html) == []
      assert_push_event(view, "team_dot", %{on: false})
    end
  end

  describe "the spending slot" do
    test "stays out of the rail below the warning threshold", %{conn: conn, company: company} do
      spend!(company, "300", "186.50")

      {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))

      refute html =~ ~s(class="spend")
    end

    test "appears at 80% or more of the limit", %{conn: conn, company: company} do
      spend!(company, "300", "246")

      {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
      doc = Floki.parse_fragment!(html)

      assert [slot] = Floki.find(doc, "a.spend")
      assert Floki.attribute(slot, "href") == ["/costs"]
      assert slot |> Floki.find(".spend-e") |> Floki.text() =~ "30 days"
      assert slot |> Floki.find(".spend-v") |> Floki.text() |> String.trim() == "$246 of $300"

      assert slot |> Floki.find(".spend-l") |> Floki.text() |> String.trim() ==
               "Agents stop at $300"

      assert Floki.find(slot, ".tk") != []
    end

    test "says Paused at the limit", %{conn: conn, company: company} do
      spend!(company, "300", "300")

      {:ok, _view, html} = live_isolated(conn, TeamRailLive, session: session(conn, company.id))
      doc = Floki.parse_fragment!(html)

      assert [slot] = Floki.find(doc, "a.spend")
      assert slot |> Floki.find(".spend-l.stop") |> Floki.text() =~ "limit reached"
      assert slot |> Floki.find(".spend-go") |> Floki.text() =~ "Open Spending"
    end
  end
end
