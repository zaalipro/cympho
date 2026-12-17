defmodule CymphoWeb.RoomsFlowTest do
  @moduledoc """
  Rooms end to end (spec 04 §P.3, package INT): the task page's Private chat
  pill into the agent's Room and back, a message that waits while agent runs
  are off, an unread reply on the rail, "Post on task" and "New task" from a
  reply, and the RBAC map of the events the Rooms pages handle.
  """
  use CymphoWeb.LiveCase, async: false

  import CymphoWeb.R3PageHelpers

  alias Cympho.Activities.Activity
  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.Chat.Message
  alias Cympho.Comments
  alias Cympho.Comments.Comment
  alias Cympho.Inbox.InboxState
  alias Cympho.IssueThreadInteractions
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.Repo
  alias Cympho.Users
  alias Cympho.Wakes.AgentWake
  alias CymphoWeb.Components.Rooms
  alias CymphoWeb.Live.CompanyRBAC
  alias CymphoWeb.TeamRailLive

  @refused "Your company role does not allow that action."

  setup %{conn: conn, current_company: company} do
    user = Users.get_user!(Plug.Conn.get_session(conn, :user_id))

    {:ok, agent} =
      Agents.create_agent(%{company_id: company.id, name: "Ravi", role: :engineer, status: :idle})

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Ship the pricing page",
        status: :todo,
        assignee_id: agent.id
      })

    %{user: user, agent: agent, issue: issue, company: company}
  end

  defp follow(view, selector, conn) do
    {:ok, next, _html} = view |> element(selector) |> render_click() |> follow_redirect(conn)
    next
  end

  # The rows the chat must never create on its own (D4).
  defp task_side_rows do
    for schema <- [Comment, AgentWake, IssueThreadInteraction, InboxState, Activity],
        into: %{},
        do: {schema, Repo.aggregate(schema, :count)}
  end

  # An agent reply stored the way a chat turn stores it: claim, then complete.
  defp reply!(agent, user, body) do
    {:ok, question} = Chat.send_message(agent.company_id, agent, user, "How is it going?")
    turn_id = Ecto.UUID.generate()
    [_] = Chat.claim([question.id], turn_id)
    {:ok, reply} = Chat.complete_turn(turn_id, %{body: body, read_refs: []})
    reply
  end

  defp rail!(conn, company) do
    session = %{
      "user_id" => Plug.Conn.get_session(conn, :user_id),
      "company_id" => company.id,
      "session_version" => 0
    }

    {:ok, rail, _html} = live_isolated(conn, TeamRailLive, session: session)
    rail
  end

  # The names of the rail rows that carry the unread-reply dot.
  defp dots(html) when is_binary(html), do: html |> Floki.parse_fragment!() |> dots()

  defp dots(doc) do
    doc
    |> Floki.find(".roster li")
    |> Enum.filter(&(Floki.find(&1, ~s(.m-name .m-dot[aria-label="new reply"])) != []))
    |> Enum.map(&(&1 |> Floki.find(".m-name") |> Floki.text() |> String.trim()))
  end

  defp open_menu(room, reply, label) do
    room |> element("#mkb-#{reply.id}") |> render_click()
    room |> element("#chat-pop button.po", label) |> render_click()
  end

  defp question!(issue, agent, text) do
    {:ok, interaction} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :ask_user_questions,
        created_by_agent_id: agent.id,
        payload: %{"questions" => [%{"question" => text}]}
      })

    interaction
  end

  describe "task page and Room" do
    test "the Private chat pill opens the Room for this task, which links back", %{
      conn: conn,
      agent: agent,
      issue: issue
    } do
      {:ok, task, _html} = live(conn, "/issues/#{issue.id}")
      doc = main_doc(task)

      assert Floki.attribute(doc, "#ow-chat", "href") == [Rooms.room_path(agent.id, issue.id)]
      assert [pill] = Floki.find(doc, "[data-room-shortcut]")
      assert Floki.attribute(pill, "id") == ["ow-chat"]

      room = follow(task, "#ow-chat", conn)
      doc = main_doc(room)

      assert Floki.find(doc, ~s(.frame[data-page="agent-chat"])) != []
      assert Floki.attribute(doc, ".crumb a.back", "href") == ["/issues/#{issue.id}"]
      assert Floki.attribute(doc, ".crumb a.back svg use", "href") == ["#i-chev-left"]
      assert text(doc, ".crumb a.back .mono") == issue.identifier
      assert [target] = Floki.find(doc, "[data-room-shortcut]")
      assert Floki.attribute(target, "id") == ["cmp-chat-i"]
      assert Floki.find(doc, "form#cmp-chat textarea#cmp-chat-i[data-room-shortcut]") != []

      back = follow(room, ".crumb a.back", conn)
      assert [pill] = Floki.find(main_doc(back), "[data-room-shortcut]")
      assert Floki.attribute(pill, "id") == ["ow-chat"]
    end

    test "runs off: a sent message waits with one Why? and Withdraw, and touches no task", %{
      conn: conn,
      agent: agent,
      issue: issue
    } do
      refute Chat.runs_enabled?()
      before = task_side_rows()

      {:ok, room, _html} = live(conn, Rooms.room_path(agent.id, issue.id))
      room |> form("#cmp-chat", %{body: "how much did you finish today?"}) |> render_submit()

      [message] = Repo.all(Message)
      assert message.status == "waiting"
      doc = main_doc(room)

      assert text(doc, "#chat-#{message.id} .dt > span:not(.icw)") =~
               ~r/^\d\d:\d\d · Waiting · agent runs are off$/

      assert length(Floki.find(doc, ~s(.dt-b[aria-controls="why-c"]))) == 1
      assert length(Floki.find(doc, "#why-c")) == 1
      assert text(doc, "#wd-#{message.id}-t") == "Withdraw"
      assert task_side_rows() == before

      room |> element("#wd-#{message.id}-c .ic-y") |> render_click()

      refute has_element?(room, "#chat-#{message.id}")
      assert Repo.all(Message) == []
      assert task_side_rows() == before
    end

    test "a reply lights the rail; opening the Room clears it; Post on task and New task", %{
      conn: conn,
      user: user,
      agent: agent,
      issue: issue,
      company: company
    } do
      reply = reply!(agent, user, "#{issue.identifier} is still to do. Ship the plan first.")

      # The shell's rail, dead-rendered around the task page, and the live one.
      shell = conn |> get("/issues/#{issue.id}") |> html_response(200)
      assert shell |> Floki.parse_document!() |> Floki.find(".team-live") |> dots() == ["Ravi"]
      rail = rail!(conn, company)
      assert rail |> render() |> dots() == ["Ravi"]
      assert_push_event(rail, "team_dot", %{on: true})

      {:ok, task, _html} = live(conn, "/issues/#{issue.id}")
      {:ok, room, _html} = live(conn, Rooms.room_path(agent.id, issue.id))

      assert Chat.unread_agent_ids(company.id, user.id) == MapSet.new()
      wait_until(fn -> assert rail |> render() |> dots() == [] end)
      assert_push_event(rail, "team_dot", %{on: false})

      # Post on task: the quoted reply goes through Comments into the task's thread.
      open_menu(room, reply, "Post on task")
      assert text(main_doc(room), "#chat-pop .pp-c[aria-pressed=true]") == issue.identifier
      room |> form("#chat-post") |> render_submit()

      quoted = Chat.quote_body("Ravi", reply.body)

      assert [%{author_type: "user"}] =
               Enum.filter(Comments.list_comments(issue.id), &(&1.body == quoted))

      wait_until(fn ->
        thread = text(main_doc(task), "#thread")
        assert thread =~ "From your chat with Ravi"
        assert thread =~ "Ship the plan first."
      end)

      {:ok, fresh, _html} = live(conn, "/issues/#{issue.id}")
      assert text(main_doc(fresh), "#thread") =~ "From your chat with Ravi"

      # New task: a To do owned by the agent.
      open_menu(room, reply, "New task")
      room |> form("#chat-new", %{title: "Write the launch plan"}) |> render_submit()

      created = Repo.get_by!(Issue, company_id: company.id, title: "Write the launch plan")
      assert created.assignee_id == agent.id
      assert created.status == :todo
      assert text(main_doc(room), ".tst a.lnk") == "Open"
      assert Floki.attribute(main_doc(room), ".tst a.lnk", "href") == ["/issues/#{created.id}"]
    end
  end

  describe "RBAC map" do
    @s7 [
      {"select_request", CymphoWeb.IssueLive.Show, :read},
      {"chat_send", CymphoWeb.AgentLive.Show, :write},
      {"chat_withdraw", CymphoWeb.AgentLive.Show, :write},
      {"chat_post_on_task", CymphoWeb.AgentLive.Show, :write},
      {"chat_new_task", CymphoWeb.AgentLive.Show, :write},
      {"chat_menu", CymphoWeb.AgentLive.Show, :read},
      {"chat_older", CymphoWeb.AgentLive.Show, :read}
    ]

    # Handlers left out of every RBAC list on purpose, so they fall to the
    # write default. All of them predate Rooms with the same class.
    @write_defaults %{
      CymphoWeb.IssueLive.Show => ~w(
        cancel_review_changes check_github_pr_quality clear_child_dispatch_focus
        clear_dispatch_focus pick_retry_agent submit_review_changes
      ),
      CymphoWeb.AgentLive.Show => ~w(config_validate),
      CymphoWeb.AgentLive.Room => []
    }

    defp source(module), do: module.module_info(:compile)[:source] |> List.to_string()

    defp handled_events(module) do
      ~r/def handle_event\(\s*"([^"]+)"\s*,/
      |> Regex.scan(File.read!(source(module)), capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
    end

    defp words(regex, text) do
      regex
      |> Regex.scan(text, capture: :all_but_first)
      |> Enum.flat_map(fn [words] -> String.split(words) end)
    end

    # The event names CompanyRBAC lists for one view: its global `~w(...)`
    # lists plus that view's own entries in the per-view maps.
    defp rbac_listed(view) do
      code = File.read!(source(CompanyRBAC))
      global = Regex.replace(~r/@view_\w+_events %\{.*?\n  \}/s, code, "")
      scoped = ~r/#{Regex.escape(inspect(view))} =>\s*~w\((.*?)\)/s

      MapSet.new(words(~r/~w\((.*?)\)/s, global) ++ words(scoped, code))
    end

    test "every §S7 event has its class in its view" do
      for {event, view, class} <- @s7 do
        assert CompanyRBAC.event_access(event, %{view: view}) == class,
               "#{event} in #{inspect(view)} should be #{class}"
      end
    end

    test "every handle_event of the Rooms pages is classed" do
      for {module, defaults} <- @write_defaults do
        events = handled_events(module)
        assert events != [], "no handle_event clauses read from #{inspect(module)}"
        # The Room's events reach CompanyRBAC through AgentLive.Show.
        view = if module == CymphoWeb.AgentLive.Room, do: CymphoWeb.AgentLive.Show, else: module
        listed = rbac_listed(view)

        for event <- events do
          cond do
            event in defaults ->
              refute event in listed, "#{event} is listed now; drop it from @write_defaults"
              assert CompanyRBAC.event_access(event, %{view: view}) == :write

            true ->
              assert event in listed,
                     "#{inspect(module)} handles #{inspect(event)}, which no RBAC list names"
          end
        end

        for event <- defaults, do: assert(event in events, "#{event} is no longer handled")
      end
    end

    @tag membership_role: "viewer"
    test "a viewer can open other requests but cannot post or chat", %{
      conn: conn,
      agent: agent,
      company: company
    } do
      {:ok, issue} =
        Issues.create_issue(%{
          company_id: company.id,
          title: "Pick the launch region",
          status: :in_progress,
          assignee_id: agent.id
        })

      _first = question!(issue, agent, "Which plan first?")
      second = question!(issue, agent, "Which region first?")

      {:ok, task, _html} = live(conn, "/issues/#{issue.id}")
      assert text(main_doc(task), "ul.others") =~ "Which region first?"

      html = render_click(task, "select_request", %{"id" => second.id})
      refute html =~ @refused
      assert :sys.get_state(task.pid).socket.assigns.selected_interaction_id == second.id
      assert text(main_doc(task), "#ns-answer") =~ "Which region first?"

      html = render_submit(task, "add_comment", %{"comment" => %{"body" => "Ship it"}})
      assert html =~ @refused
      refute Enum.any?(Comments.list_comments(issue.id), &(&1.body == "Ship it"))

      {:ok, room, _html} = live(conn, Rooms.room_path(agent.id, issue.id))
      assert Floki.find(main_doc(room), "#cmp-chat") == []
      html = render_click(room, "chat_send", %{"body" => "let me in"})
      assert html =~ @refused
      assert Repo.aggregate(Message, :count) == 0
    end
  end
end
