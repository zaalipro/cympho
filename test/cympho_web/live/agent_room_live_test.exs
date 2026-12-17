defmodule CymphoWeb.AgentRoomLiveTest do
  # The Room (spec 04 §B.5, B6): the Chat segment of /agents/:id.
  use CymphoWeb.LiveCase, async: false

  import Ecto.Query, only: [from: 2]
  import CymphoWeb.R3PageHelpers

  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.Chat.Message
  alias Cympho.Comments.Comment
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Repo
  alias Cympho.Users

  setup %{conn: conn} do
    user = Users.get_user!(Plug.Conn.get_session(conn, :user_id))
    {:ok, agent} = Agents.create_agent(scoped_attrs(%{name: "CEO", role: :ceo, status: :idle}))
    %{user: user, agent: agent, company: current_company(), path: "/agents/#{agent.id}"}
  end

  defp task!(agent, attrs \\ %{}) do
    {:ok, issue} =
      Issues.create_issue(
        scoped_attrs(
          Map.merge(%{title: "Find the best cars", status: :todo, assignee_id: agent.id}, attrs)
        )
      )

    issue
  end

  # An agent reply as the chat turn stores it (unread).
  defp reply!(agent, user, body, attrs \\ %{}) do
    Repo.insert!(
      struct(
        Message,
        Map.merge(
          %{
            company_id: agent.company_id,
            agent_id: agent.id,
            user_id: user.id,
            role: "agent",
            status: "replied",
            body: body,
            turn_id: Ecto.UUID.generate()
          },
          attrs
        )
      )
    )
  end

  defp send!(agent, user, body) do
    {:ok, message} = Chat.send_message(agent.company_id, agent, user, body)
    message
  end

  defp member!(company, role) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.create_user(%{
        email: "room-#{unique}@example.com",
        name: "Other #{unique}",
        password: "password1234"
      })

    {:ok, _} =
      Cympho.Companies.create_membership(%{user_id: user.id, company_id: company.id, role: role})

    user
  end

  defp open_menu(view, reply, step) do
    view |> element("#mkb-#{reply.id}") |> render_click()
    label = if step == "post", do: "Post on task", else: "New task"
    view |> element("#chat-pop button.po", label) |> render_click()
  end

  test "bare /agents/:id opens Chat with the room frame", %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert_r3_page(doc, page: "agent-chat", h1: "CEO", kind: :deep, parent: "Team", primaries: 0)
    assert Floki.find(doc, ".frame > .tray") == []
    assert text(doc, ".rhd .prv") == "Only you and CEO"
    assert text(doc, ".rhd .rs") =~ "Idle · agent runs are off"
    assert text(doc, ".rseg a[aria-current]") == "Chat"

    assert Floki.attribute(doc, ".rseg a", "href") == [
             path,
             path <> "?tab=dashboard",
             path <> "?tab=configuration",
             path <> "?tab=runs"
           ]

    assert Floki.find(doc, "#conv.is-empty[phx-hook=RoomScroll]") != []
    assert text(doc, "#conv .empty") == "No messages yet"
    assert Floki.find(doc, ~s(#desk[aria-label="CEO's desk"])) != []
    assert Floki.find(doc, ~s(button.dline.nar[aria-controls="desk"])) != []
  end

  test "a running run behind a newer queued one still reads Working with a breathing ring",
       %{conn: conn, agent: agent, path: path} do
    issue = task!(agent)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Cympho.GoalRunsFixtures.agent_run!(agent, issue,
      status: "running",
      completed_at: nil,
      inserted_at: DateTime.add(now, -60, :second)
    )

    Cympho.GoalRunsFixtures.agent_run!(agent, issue,
      status: "queued",
      started_at: nil,
      completed_at: nil,
      inserted_at: now
    )

    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert text(doc, ".rhd .rs") =~ "Working"
    assert Floki.find(doc, ~s(.rhd .tav[data-live])) != []
  end

  test "Overview moved to ?tab=dashboard and Chat is the first segment there",
       %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path <> "?tab=dashboard")
    doc = main_doc(view)

    assert Floki.find(doc, ~s(.frame[data-page="agent"])) != []
    assert text(doc, ".agent-h .seg a[aria-current]") == "Overview"

    assert Floki.attribute(doc, ".agent-h .seg a", "href") == [
             path,
             path <> "?tab=dashboard",
             path <> "?tab=configuration",
             path <> "?tab=runs"
           ]
  end

  test "runs off: the message waits honestly with one Why? and Withdraw",
       %{conn: conn, agent: agent, path: path} do
    {:ok, view, _html} = live(conn, path)

    view |> form("#cmp-chat", %{body: "how much task you did today?"}) |> render_submit()
    assert_push_event(view, "composer:sent", %{scope: scope})
    assert scope == "chat:#{agent.id}"
    view |> form("#cmp-chat", %{body: "and yesterday?"}) |> render_submit()

    doc = main_doc(view)
    assert texts(doc, "#cl .me .bub") == ["how much task you did today?", "and yesterday?"]

    tickets = texts(doc, "#cl .me .dt > span:not(.icw)")
    assert length(tickets) == 2

    for ticket <- tickets do
      assert ticket =~ ~r/^\d\d:\d\d · Waiting · agent runs are off$/
    end

    assert length(Floki.find(doc, ~s(.dt-b[aria-controls="why-c"]))) == 1
    assert length(Floki.find(doc, "#why-c")) == 1
    assert Floki.find(doc, "#cl li.me:last-child #why-c[hidden]") != []

    assert text(doc, "#why-c") ==
             "CEO answers when agent runs are on. They are off on this server."

    assert length(Floki.find(doc, "#cl .me .icw button.dt-b")) == 2
    refute text(doc, "#conv") =~ "slot"
  end

  test "send, then withdraw removes the bubble", %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path)
    view |> form("#cmp-chat", %{body: "never mind"}) |> render_submit()
    [message] = Repo.all(Message)

    assert has_element?(view, "#chat-#{message.id}")

    # Yes removes the message that held focus, so focus moves to the composer.
    [yes] = Floki.attribute(main_doc(view), "#wd-#{message.id}-c .ic-y", "phx-click")

    assert [["push", %{"event" => "chat_withdraw"}], ["focus", %{"to" => "#cmp-chat-i"}] | _] =
             Jason.decode!(yes)

    view |> element("#wd-#{message.id}-c .ic-y") |> render_click()

    refute has_element?(view, "#chat-#{message.id}")
    refute Repo.get(Message, message.id)
  end

  test "a blank message is ignored and keeps no row", %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path)
    view |> form("#cmp-chat", %{body: "   "}) |> render_submit()

    assert Repo.all(Message) == []
    refute has_element?(view, ".flash-msg")
  end

  test "a reply renders mention chips that link tasks",
       %{conn: conn, agent: agent, user: user, path: path} do
    issue = task!(agent, %{status: :in_progress})

    reply!(
      agent,
      user,
      "#{issue.identifier} hasn't started.\nZZ-9 is unknown.\n\nNext paragraph."
    )

    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert Floki.attribute(doc, ".reply-t a.mch", "href") == ["/issues/#{issue.id}"]
    assert Floki.attribute(doc, ".reply-t a.mch", "data-t") == [issue.identifier]

    assert Floki.attribute(doc, ".reply-t a.mch", "aria-label") == [
             "#{issue.identifier}, In progress"
           ]

    assert Floki.find(doc, ".reply-t a.mch svg.g.c-work") != []
    assert text(doc, ".reply-t .mch-p") == issue.identifier
    assert length(Floki.find(doc, ".reply-t p")) == 2
    assert Floki.find(doc, ".reply-t p br") != []
    assert text(doc, ".reply-t") =~ "ZZ-9 is unknown."
    assert Floki.find(doc, ~s(.tkt[data-t="#{issue.identifier}"])) != []
  end

  test "Advanced lines are marked ui-advanced-only",
       %{conn: conn, agent: agent, user: user, path: path} do
    issue = task!(agent)

    reply!(agent, user, "On it.", %{
      duration_ms: 31_000,
      cost_usd: Decimal.new("0.02"),
      read_refs: ["NW-1", "NW-2", "NW-3", "NW-4"]
    })

    failed = send!(agent, user, "are you there?")
    Chat.fail_pending([failed.id], "cannot_chat")

    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert text(doc, ".ag .meta2.mono.ui-advanced-only") ==
             "chat turn · 31 s · $0.02 · read NW-1, NW-2, NW-3 +1"

    assert text(doc, ".desk .rec-x.ui-advanced-only") == "0 task runs today"

    assert text(doc, ~s(.tkt[data-t="#{issue.identifier}"] .tk-x.ui-advanced-only)) ==
             "0 runs · $0"

    assert text(doc, "#chat-#{failed.id} .dt > span") =~ "Couldn't reply · CEO can't chat yet"
    assert text(doc, "#chat-#{failed.id} .dt .mono.ui-advanced-only") == "· cannot_chat"
    assert Floki.find(doc, ".rseg button.sg-x.ui-advanced-only") |> length() == 2
    assert Floki.find(doc, ".rseg details.sg-more.ui-advanced-only") != []
  end

  test "a turn that cost under half a cent reads <$0.01, not $0.00",
       %{conn: conn, agent: agent, user: user, path: path} do
    reply!(agent, user, "On it.", %{duration_ms: 31_000, cost_usd: Decimal.new("0.0042")})

    {:ok, view, _html} = live(conn, path)

    assert text(main_doc(view), ".ag .meta2") == "chat turn · 31 s · <$0.01"
  end

  test "the Desk shows records and tickets, updates on issue_updated",
       %{conn: conn, agent: agent, path: path} do
    issue = task!(agent, %{priority: :critical})
    task!(agent, %{title: "Another", status: :in_progress})

    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert texts(doc, ".desk .dk-h > *") == ["Today", "From records"]
    assert texts(doc, ".desk .rec > span") == ["0 done", "1 in progress", "1 to do"]
    assert text(doc, ".dline") == "From records · 0 done today · 2 open"
    ticket = ~s(.tkt[data-t="#{issue.identifier}"])
    assert Floki.attribute(doc, ticket, "href") == ["/issues/#{issue.id}"]
    assert text(doc, ticket <> " .tk-st") == "To do"
    assert text(doc, ticket <> " .tk-n") == "Critical"
    assert Floki.find(doc, ".dk-more") == []

    {:ok, _} = Issues.update_issue(issue, %{title: "Find the best cars of the 2020s"})

    wait_until(fn ->
      assert text(main_doc(view), ticket <> " .tk-t") == "Find the best cars of the 2020s"
    end)
  end

  test "a ticket's for-you chip sits in its stub and the next line keeps the fact",
       %{conn: conn, agent: agent, path: path} do
    issue = task!(agent, %{status: :in_progress})

    {:ok, _} =
      Cympho.IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :ask_user_questions,
        payload: %{"questions" => [%{"question" => "Which market first?"}]},
        created_by_agent_id: agent.id
      })

    {:ok, view, _html} = live(conn, path)
    ticket = ~s(.desk .tkt[data-t="#{issue.identifier}"])
    doc = main_doc(view)

    assert text(doc, ticket <> " .tk-s .tk-st .fy") == "1 for you"
    assert text(doc, ticket <> " .tk-st") =~ ~r/^1 for you\s*In progress$/
    assert Floki.find(doc, ticket <> " .tk-b .fy") == []
    assert text(doc, ticket <> " .tk-n") == "CEO hasn't started"
  end

  test "Post on task posts the quote and shows a notice",
       %{conn: conn, agent: agent, user: user, path: path} do
    issue = task!(agent)
    reply = reply!(agent, user, "#{issue.identifier} is still to do.")

    {:ok, view, _html} = live(conn, path)
    open_menu(view, reply, "post")
    doc = main_doc(view)

    assert text(doc, "#chat-pop .pp-c[aria-pressed=true]") == issue.identifier
    assert text(doc, "#chat-pop .pp-q") =~ "From your chat with CEO"

    assert text(doc, "#chat-pop .pp-n") ==
             "Shared on #{issue.identifier} · everyone on it sees this"

    assert text(doc, "#chat-post button[type=submit]") == "Post on #{issue.identifier}"

    view |> form("#chat-post") |> render_submit()

    assert [comment] = Repo.all(from c in Comment, where: c.issue_id == ^issue.id)
    assert comment.body == Chat.quote_body("CEO", reply.body)
    assert comment.author_type == "user"

    doc = main_doc(view)
    assert Floki.find(doc, "#chat-pop") == []

    assert texts(doc, ".tst.is-on[role=status] > *") == [
             "Posted on #{issue.identifier} ·",
             "Open"
           ]

    assert Floki.attribute(doc, ".tst a.lnk", "href") == ["/issues/#{issue.id}"]
  end

  test "Post on task starts on the first named task that is still open",
       %{conn: conn, agent: agent, user: user, path: path} do
    done = task!(agent, %{title: "Price the rivals", status: :done})
    open = task!(agent, %{status: :in_progress})
    reply = reply!(agent, user, "#{done.identifier} is done. #{open.identifier} is in progress.")

    {:ok, view, _html} = live(conn, path)
    open_menu(view, reply, "post")
    doc = main_doc(view)

    assert texts(doc, "#chat-pop .pp-c") == [done.identifier, open.identifier]
    assert text(doc, "#chat-pop .pp-c[aria-pressed=true]") == open.identifier
    assert text(doc, "#chat-post button[type=submit]") == "Post on #{open.identifier}"

    view |> element("#chat-pop .pp-c", done.identifier) |> render_click()
    assert text(main_doc(view), "#chat-pop .pp-c[aria-pressed=true]") == done.identifier
  end

  test "Post on task keeps an open task named beyond the six chips and starts on it",
       %{conn: conn, agent: agent, user: user, path: path} do
    done = for n <- 1..6, do: task!(agent, %{title: "Done #{n}", status: :done})
    open = task!(agent, %{title: "Still open", status: :in_progress})
    names = Enum.map_join(done ++ [open], " ", & &1.identifier)
    reply = reply!(agent, user, "Covered #{names}.")

    {:ok, view, _html} = live(conn, path)
    open_menu(view, reply, "post")
    doc = main_doc(view)

    assert texts(doc, "#chat-pop .pp-c") ==
             Enum.map(Enum.take(done, 5) ++ [open], & &1.identifier)

    assert text(doc, "#chat-pop .pp-c[aria-pressed=true]") == open.identifier
    assert text(doc, "#chat-post button[type=submit]") == "Post on #{open.identifier}"

    first = hd(done)
    view |> element("#chat-pop .pp-c", first.identifier) |> render_click()
    assert text(main_doc(view), "#chat-pop .pp-c[aria-pressed=true]") == first.identifier
  end

  test "New task creates a todo for the agent", %{
    conn: conn,
    agent: agent,
    user: user,
    path: path
  } do
    reply = reply!(agent, user, "Write the launch plan. Then ship it.")

    {:ok, view, _html} = live(conn, path)
    open_menu(view, reply, "new")

    assert Floki.attribute(main_doc(view), ~s(#chat-new input[name=title]), "value") ==
             ["Write the launch plan"]

    view |> form("#chat-new", %{title: "  "}) |> render_submit()
    assert text(main_doc(view), "#chat-pop .pop-err") == "Add a title"

    view |> form("#chat-new", %{title: "Write the launch plan"}) |> render_submit()

    issue = Repo.get_by!(Issue, title: "Write the launch plan")
    assert issue.assignee_id == agent.id
    assert issue.status == :todo

    assert texts(main_doc(view), ".tst > *") == [
             "New task #{issue.identifier} for CEO · To do ·",
             "Open"
           ]
  end

  test "New task leaves the title empty when no sentence makes one", %{
    conn: conn,
    agent: agent,
    user: user,
    path: path
  } do
    reply =
      reply!(agent, user, "CYM-7 is in progress; your question there is still waiting for me.")

    {:ok, view, _html} = live(conn, path)
    open_menu(view, reply, "new")

    title = ~s(#chat-new input[name=title])
    assert Floki.attribute(main_doc(view), title, "value") == [""]
    assert Floki.attribute(main_doc(view), title, "placeholder") == ["Title"]
  end

  test "?task=<id> shows ‹ LLM-7 and ignores another company's task",
       %{conn: conn, agent: agent, path: path} do
    issue = task!(agent)
    {:ok, view, _html} = live(conn, path <> "?task=#{issue.id}")
    doc = main_doc(view)

    assert Floki.attribute(doc, ".crumb a.back", "href") == ["/issues/#{issue.id}"]
    assert text(doc, ".crumb a.back .mono") == issue.identifier
    refute Enum.any?(Floki.attribute(doc, ".rseg a", "href"), &(&1 =~ "task="))

    {:ok, other} = Cympho.Companies.create_company(%{name: "Other Co", slug: "other-co-room"})

    {:ok, foreign} =
      Issues.create_issue(%{title: "Not yours", status: :todo, company_id: other.id})

    for task <- [foreign.id, "not-a-uuid", Ecto.UUID.generate()] do
      {:ok, view, _html} = live(conn, path <> "?task=#{task}")
      doc = main_doc(view)
      assert Floki.attribute(doc, ".crumb a.back", "href") == ["/agents"]
      assert text(doc, ".crumb a.back") == "Team"
    end
  end

  test "opening the room marks replies read", %{conn: conn, agent: agent, user: user, path: path} do
    reply!(agent, user, "Done.")
    assert MapSet.member?(Chat.unread_agent_ids(agent.company_id, user.id), agent.id)

    {:ok, _view, _html} = live(conn, path)
    assert Chat.unread_agent_ids(agent.company_id, user.id) == MapSet.new()
  end

  test "a live reply shows up and is marked read", %{
    conn: conn,
    agent: agent,
    user: user,
    path: path
  } do
    {:ok, view, _html} = live(conn, path)
    message = send!(agent, user, "status?")
    [claimed] = Chat.claim([message.id], Ecto.UUID.generate())

    {:ok, reply} = Chat.complete_turn(claimed.turn_id, %{body: "All good.", read_refs: []})

    wait_until(fn ->
      assert has_element?(view, "#chat-#{reply.id} .reply-t", "All good.")
      assert has_element?(view, "#chat-#{message.id} .dt", "Replied")
    end)

    assert Chat.unread_agent_ids(agent.company_id, user.id) == MapSet.new()
  end

  test "Earlier messages loads the older page", %{
    conn: conn,
    agent: agent,
    user: user,
    path: path
  } do
    for n <- 1..51, do: reply!(agent, user, "reply #{n}")

    {:ok, view, _html} = live(conn, path)
    assert length(Floki.find(main_doc(view), "#cl li.ag")) == 50
    view |> element("#conv > button.pl", "Earlier messages") |> render_click()

    doc = main_doc(view)
    assert length(Floki.find(doc, "#cl li.ag")) == 51
    assert Floki.find(doc, "#conv > button.pl") == []
  end

  test "withdrawing a message from an earlier page removes it from the loaded window",
       %{conn: conn, agent: agent, user: user, path: path} do
    first = send!(agent, user, "the oldest question")
    for n <- 1..50, do: reply!(agent, user, "reply #{n}")

    {:ok, view, _html} = live(conn, path)
    refute has_element?(view, "#chat-#{first.id}")
    view |> element("#conv > button.pl", "Earlier messages") |> render_click()
    assert has_element?(view, "#chat-#{first.id} .bub", "the oldest question")

    view |> element("#wd-#{first.id}-c .ic-y") |> render_click()

    refute Repo.get(Message, first.id)
    refute has_element?(view, "#chat-#{first.id}")
    refute has_element?(view, "#wd-#{first.id}")
    doc = main_doc(view)
    assert length(Floki.find(doc, "#cl li.ag")) == 50
    assert Floki.find(doc, "#conv > button.pl") == []
  end

  test "when every loaded message is withdrawn elsewhere, the newest page shows instead",
       %{conn: conn, agent: agent, user: user, path: path} do
    older = reply!(agent, user, "the older reply")

    pending =
      for n <- 1..50 do
        reply!(agent, user, "question #{n}", %{role: "user", status: "waiting", turn_id: nil})
      end

    {:ok, view, _html} = live(conn, path)
    refute has_element?(view, "#chat-#{older.id}")
    assert has_element?(view, "#conv > button.pl", "Earlier messages")

    # Another session withdraws them all; the last withdraw broadcasts.
    [last | rest] = Enum.reverse(pending)
    ids = Enum.map(rest, & &1.id)
    Repo.delete_all(from m in Message, where: m.id in ^ids)
    :ok = Chat.withdraw(agent.company_id, agent.id, user.id, last.id)

    wait_until(fn ->
      assert has_element?(view, "#chat-#{older.id}", "the older reply")
    end)

    refute has_element?(view, "#conv > button.pl")
  end

  @tag membership_role: "viewer"
  test "viewer sees no composer and cannot send", %{
    conn: conn,
    agent: agent,
    user: user,
    path: path
  } do
    send!(agent, user, "a waiting message")
    reply!(agent, user, "a reply")

    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert Floki.find(doc, "#cmp-chat") == []
    assert text(doc, "#conv > .cmp-h") == "Only you and CEO · view only"
    assert Floki.find(doc, ".icw") == []
    assert Floki.find(doc, ".mkb") == []

    html = render_click(view, "chat_send", %{"body" => "let me in"})
    assert html =~ "Your company role does not allow that action."
    assert Repo.aggregate(Message, :count) == 2

    render_click(view, "chat_menu", %{"id" => "x", "step" => "menu"})
    assert Floki.find(main_doc(view), "#chat-pop") == []
  end

  test "another user's chat is not shown or pushed",
       %{conn: conn, agent: agent, company: company, path: path} do
    other = member!(company, "member")
    send!(agent, other, "before you came")

    {:ok, view, _html} = live(conn, path)
    send!(agent, other, "while you watch")
    reply!(agent, other, "only for the other user")

    html = render(view)
    refute html =~ "before you came"
    refute html =~ "while you watch"
    refute html =~ "only for the other user"
    assert has_element?(view, "#conv.is-empty")
  end

  test "m targets: composer textarea and Chat segment carry data-room-shortcut",
       %{conn: conn, path: path} do
    {:ok, view, _html} = live(conn, path)
    doc = main_doc(view)

    assert Floki.attribute(doc, "[data-room-shortcut]", "id") == ["cmp-chat-i"]
    assert Floki.find(doc, "textarea#cmp-chat-i[data-room-shortcut]") != []

    {:ok, view, _html} = live(conn, path <> "?tab=configuration")
    doc = main_doc(view)

    assert Floki.attribute(doc, "[data-room-shortcut]", "href") == [path]
    assert text(doc, ".agent-h .seg a[data-room-shortcut]") == "Chat"
  end

  # F1: the Desk's scroll box keeps the themed thin bar, rounds it with its
  # corners and ends on a soft foot; the narrow open Desk takes none of it.
  test "the Desk's scroll box has a themed bar, round corners and a fading foot" do
    css = File.read!("assets/css/r3-pages/room.css")
    [wide, narrow] = String.split(css, "@media (max-width:1180px){", parts: 2)
    [desk] = Regex.run(~r/\[data-page="agent-chat"\] \.desk\{[^}]*\}/, wide)

    assert desk =~ "scrollbar-width:thin;scrollbar-color:var(--color-scrollbar) transparent"
    assert desk =~ "padding:16px 16px 0;"
    assert desk =~ "clip-path:inset(0 round var(--r-tray))"

    assert wide =~
             ~s|.desk::after{content:"";position:sticky;bottom:0;flex:none;height:16px;margin-top:-12px;background:linear-gradient(transparent,var(--tray));pointer-events:none}|

    assert narrow =~ "overflow-y:visible;clip-path:none}"
    assert narrow =~ ~s|[data-page="agent-chat"] .desk::after{display:none}|
  end
end
