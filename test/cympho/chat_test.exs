defmodule Cympho.ChatTest do
  # async: false — one test flips the global agent-runs switch.
  use Cympho.DataCase, async: false

  import Ecto.Query

  alias Cympho.Activities.Activity
  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.Chat.Message
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Issues.IssueThreadInteraction
  alias Cympho.OwnerAttention
  alias Cympho.Repo
  alias Cympho.RuntimeCapacity
  alias Cympho.Users
  alias Cympho.Wakes.AgentWake

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Chat Co #{unique}", slug: "chat-co-#{unique}"})

    {:ok, other_company} =
      Companies.create_company(%{name: "Other Chat Co #{unique}", slug: "other-chat-#{unique}"})

    {:ok, user} = Users.create_user(%{email: "chat-a-#{unique}@example.com", name: "Maya Chen"})

    {:ok, other_user} =
      Users.create_user(%{email: "chat-b-#{unique}@example.com", name: "Bo Lee"})

    for {member, role} <- [{user, "owner"}, {other_user, "member"}] do
      {:ok, _} =
        Companies.create_membership(%{user_id: member.id, company_id: company.id, role: role})
    end

    {:ok, agent} = Agents.create_agent(%{name: "CEO", role: :engineer, company_id: company.id})

    {:ok, other_agent} =
      Agents.create_agent(%{name: "Engineer 1", role: :engineer, company_id: company.id})

    {:ok, foreign_agent} =
      Agents.create_agent(%{name: "Foreign", role: :engineer, company_id: other_company.id})

    %{
      company: company,
      other_company: other_company,
      user: user,
      other_user: other_user,
      agent: agent,
      other_agent: other_agent,
      foreign_agent: foreign_agent
    }
  end

  defp send!(ctx, body, opts \\ []) do
    user = Keyword.get(opts, :user, ctx.user)
    agent = Keyword.get(opts, :agent, ctx.agent)
    {:ok, message} = Chat.send_message(ctx.company.id, agent, user, body)
    message
  end

  defp reload(%Message{id: id}), do: Repo.get(Message, id)

  defp reply!(ctx, body, opts \\ []) do
    question = send!(ctx, Keyword.get(opts, :question, "How is it going?"), opts)
    turn_id = Ecto.UUID.generate()
    [_] = Chat.claim([question.id], turn_id)
    {:ok, reply} = Chat.complete_turn(turn_id, %{body: body})
    {question, reply}
  end

  defp agent_rows(turn_id) do
    Repo.all(from m in Message, where: m.turn_id == ^turn_id and m.role == "agent")
  end

  describe "send_message/4" do
    test "send_message stores a waiting message, runs_off while runs are off", ctx do
      refute Chat.runs_enabled?()

      message = send!(ctx, "  How many tasks did you finish today?  ")

      assert %Message{
               role: "user",
               status: "waiting",
               reason: "runs_off",
               body: "How many tasks did you finish today?"
             } = message

      assert message.company_id == ctx.company.id
      assert message.agent_id == ctx.agent.id
      assert message.user_id == ctx.user.id
      assert is_integer(message.seq)

      original = Application.get_env(:cympho, :orchestrator)
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)

      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      on = send!(ctx, "Runs are on now")
      Application.put_env(:cympho, :orchestrator, original)

      assert %Message{status: "waiting", reason: nil} = on
    end

    test "a web-only release counts as runs off", ctx do
      original = Application.get_env(:cympho, :orchestrator)
      original_web_only = Application.get_env(:cympho, :web_only?)

      on_exit(fn ->
        Application.put_env(:cympho, :orchestrator, original)
        Application.put_env(:cympho, :web_only?, original_web_only)
      end)

      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      Application.put_env(:cympho, :web_only?, true)
      refute Chat.runs_enabled?()
      assert %Message{reason: "runs_off"} = send!(ctx, "Hello")
    end

    test "send_message refuses another company's agent and a terminated agent", ctx do
      assert {:error, :not_found} =
               Chat.send_message(ctx.company.id, ctx.foreign_agent, ctx.user, "hi")

      gone = Repo.update!(Ecto.Changeset.change(ctx.agent, status: :terminated))
      assert {:error, :agent_gone} = Chat.send_message(ctx.company.id, gone, ctx.user, "hi")

      retired =
        Repo.update!(Ecto.Changeset.change(ctx.other_agent, governance_status: "terminated"))

      assert {:error, :agent_gone} = Chat.send_message(ctx.company.id, retired, ctx.user, "hi")

      assert Repo.aggregate(Message, :count) == 0
    end

    test "send_message trims, refuses blank and >4000 chars", ctx do
      assert %Message{body: "hi"} = send!(ctx, "  hi \n")

      for body <- ["", "   \n  ", nil, String.duplicate("a", 4001)] do
        assert {:error, %Ecto.Changeset{} = changeset} =
                 Chat.send_message(ctx.company.id, ctx.agent, ctx.user, body)

        assert errors_on(changeset)[:body]
      end

      assert %Message{} = send!(ctx, String.duplicate("a", 4000))
      assert Repo.aggregate(Message, :count) == 2
    end
  end

  test "a conversation is private to company, agent and user", ctx do
    mine = send!(ctx, "Only for you")

    assert %{messages: [%Message{id: id}], more?: false} =
             Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id)

    assert id == mine.id

    assert %{messages: []} = Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.other_user.id)
    assert %{messages: []} = Chat.list_messages(ctx.company.id, ctx.other_agent.id, ctx.user.id)

    assert %{messages: []} =
             Chat.list_messages(ctx.other_company.id, ctx.agent.id, ctx.user.id)

    {_question, _reply} = reply!(ctx, "Two done")
    assert Chat.unread_agent_ids(ctx.company.id, ctx.other_user.id) == MapSet.new()
    assert Chat.unread_agent_ids(ctx.other_company.id, ctx.user.id) == MapSet.new()
  end

  test "broadcasts only on company:<cid>:chat:<uid>", ctx do
    assert :ok = Chat.subscribe(nil, ctx.user.id)
    assert :ok = Chat.subscribe(ctx.company.id, "")

    :ok = Chat.subscribe(ctx.company.id, ctx.other_user.id)
    send!(ctx, "for my eyes")
    refute_receive {:agent_chat, _}, 50

    :ok = Chat.subscribe(ctx.company.id, ctx.user.id)
    :ok = Phoenix.PubSub.subscribe(Cympho.PubSub, "chat:dispatch")
    message = send!(ctx, "hello")
    agent_id = ctx.agent.id
    company_id = ctx.company.id
    message_id = message.id

    assert_receive {:agent_chat, %{agent_id: ^agent_id, message_id: ^message_id, event: :created}}
    assert_receive {:chat_kick, ^company_id, ^agent_id}
    refute_receive {:agent_chat, _}, 50
  end

  describe "withdraw/4" do
    test "withdraw deletes only waiting/queued rows of the same user", ctx do
      waiting = send!(ctx, "first")
      :ok = Chat.subscribe(ctx.company.id, ctx.user.id)

      assert {:error, :not_found} =
               Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.other_user.id, waiting.id)

      assert {:error, :not_found} =
               Chat.withdraw(ctx.company.id, ctx.other_agent.id, ctx.user.id, waiting.id)

      assert {:error, :not_found} =
               Chat.withdraw(ctx.other_company.id, ctx.agent.id, ctx.user.id, waiting.id)

      assert {:error, :not_found} =
               Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, "not-a-uuid")

      assert reload(waiting)

      assert :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, waiting.id)
      refute reload(waiting)
      waiting_id = waiting.id
      assert_receive {:agent_chat, %{message_id: ^waiting_id, event: :deleted}}

      assert {:error, :not_found} =
               Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, waiting.id)

      queued = send!(ctx, "second")
      :ok = Chat.set_hold([queued.id], "queued", "agent_busy")
      assert :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, queued.id)

      {_question, reply} = reply!(ctx, "an answer")

      assert {:error, :not_found} =
               Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, reply.id)
    end

    test "claim and withdraw cannot both win", ctx do
      claimed = send!(ctx, "claimed first")
      assert [%Message{status: "reading"}] = Chat.claim([claimed.id], Ecto.UUID.generate())

      assert {:error, :picked_up} =
               Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, claimed.id)

      assert %Message{status: "reading"} = reload(claimed)

      withdrawn = send!(ctx, "withdrawn first")
      assert :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, withdrawn.id)
      assert [] = Chat.claim([withdrawn.id], Ecto.UUID.generate())
    end
  end

  describe "turns" do
    test "complete_turn is idempotent per turn_id and marks the batch replied", ctx do
      first = send!(ctx, "one")
      second = send!(ctx, "two")
      turn_id = Ecto.UUID.generate()
      :ok = Chat.subscribe(ctx.company.id, ctx.user.id)

      claimed = Chat.claim([second.id, first.id], turn_id)
      agent_id = ctx.agent.id
      assert_receive {:agent_chat, %{agent_id: ^agent_id, message_id: nil, event: :updated}}
      assert Enum.map(claimed, & &1.id) == [first.id, second.id]

      assert Enum.all?(claimed, &(&1.status == "reading" and &1.turn_id == turn_id))
      assert Enum.all?(claimed, &(&1.picked_up_at && is_nil(&1.reason)))

      attrs = %{
        body: "Both done.",
        input_tokens: 120,
        output_tokens: 30,
        cost_usd: Decimal.new("0.0042"),
        adapter: "openai_chat",
        model: "gpt-test",
        duration_ms: 900,
        read_refs: ["CC-1", "CC-2"]
      }

      assert {:ok, reply} = Chat.complete_turn(turn_id, attrs)

      assert %Message{
               role: "agent",
               status: "replied",
               body: "Both done.",
               input_tokens: 120,
               output_tokens: 30,
               adapter: "openai_chat",
               model: "gpt-test",
               duration_ms: 900,
               read_refs: ["CC-1", "CC-2"],
               read_at: nil
             } = reply

      assert reply.turn_id == turn_id
      assert Decimal.equal?(reply.cost_usd, Decimal.new("0.0042"))

      assert {reply.company_id, reply.agent_id, reply.user_id} ==
               {ctx.company.id, ctx.agent.id, ctx.user.id}

      assert reply.seq > second.seq

      for message <- [first, second] do
        assert %Message{status: "replied", answered_at: %DateTime{}} = reload(message)
      end

      reply_id = reply.id
      assert_receive {:agent_chat, %{message_id: ^reply_id, event: :replied}}

      assert {:error, :stale_turn} = Chat.complete_turn(turn_id, %{body: "Again"})
      assert [_one] = agent_rows(turn_id)
    end

    test "a late complete_turn after the turn failed writes nothing", ctx do
      message = send!(ctx, "slow one")
      turn_id = Ecto.UUID.generate()
      [_] = Chat.claim([message.id], turn_id)
      :ok = Chat.fail_turn(turn_id, "timeout")

      assert {:error, :stale_turn} = Chat.complete_turn(turn_id, %{body: "Too late"})
      assert [] = agent_rows(turn_id)
      assert %Message{status: "failed", reason: "timeout"} = reload(message)
    end

    test "an existing reply for the turn is returned and nothing changes", ctx do
      message = send!(ctx, "raced")
      turn_id = Ecto.UUID.generate()
      [_] = Chat.claim([message.id], turn_id)

      existing =
        %Message{
          company_id: ctx.company.id,
          agent_id: ctx.agent.id,
          user_id: ctx.user.id,
          role: "agent",
          status: "replied",
          turn_id: turn_id
        }
        |> Message.reply_changeset(%{body: "first writer"})
        |> Repo.insert!()

      assert {:ok, %Message{id: id}} = Chat.complete_turn(turn_id, %{body: "second writer"})
      assert id == existing.id
      assert [_one] = agent_rows(turn_id)
      assert %Message{status: "reading"} = reload(message)
    end

    test "fail_turn / fail_pending / fail_stale_reading set failed with a reason", ctx do
      :ok = Chat.subscribe(ctx.company.id, ctx.user.id)

      pending = send!(ctx, "pending")
      :ok = Chat.fail_pending([pending.id], "cannot_chat")
      assert %Message{status: "failed", reason: "cannot_chat"} = failed = reload(pending)
      assert failed.answered_at
      assert_receive {:agent_chat, %{message_id: nil, event: :updated}}

      reading = send!(ctx, "reading")
      turn_id = Ecto.UUID.generate()
      [_] = Chat.claim([reading.id], turn_id)
      :ok = Chat.fail_pending([reading.id], "agent_gone")
      assert %Message{status: "reading"} = reload(reading)

      :ok = Chat.fail_turn(turn_id, "provider_error")
      assert %Message{status: "failed", reason: "provider_error"} = reload(reading)
      :ok = Chat.fail_turn(turn_id, "timeout")
      assert %Message{reason: "provider_error"} = reload(reading)

      {question, _reply} = reply!(ctx, "fine")
      :ok = Chat.fail_turn(reload(question).turn_id, "timeout")
      assert %Message{status: "replied", reason: nil} = reload(question)

      mine = send!(ctx, "mine")
      theirs = send!(ctx, "theirs", agent: ctx.other_agent)
      [_] = Chat.claim([mine.id], Ecto.UUID.generate())
      [_] = Chat.claim([theirs.id], Ecto.UUID.generate())

      assert Chat.fail_reading(ctx.company.id, ctx.agent.id, "interrupted") == 1
      assert %Message{status: "failed", reason: "interrupted"} = reload(mine)
      assert %Message{status: "reading"} = reload(theirs)

      assert Chat.fail_stale_reading() == 1
      assert %Message{status: "failed", reason: "interrupted"} = reload(theirs)
      assert Chat.fail_stale_reading() == 0
    end

    test "fail_stale_reading/1 fails only rows reading longer than the bound", ctx do
      old = send!(ctx, "old")
      fresh = send!(ctx, "fresh")
      [_] = Chat.claim([old.id], Ecto.UUID.generate())
      [_] = Chat.claim([fresh.id], Ecto.UUID.generate())
      long_ago = DateTime.utc_now() |> DateTime.add(-301, :second) |> DateTime.truncate(:second)
      Repo.update_all(from(m in Message, where: m.id == ^old.id), set: [picked_up_at: long_ago])

      assert Chat.fail_stale_reading(300) == 1
      assert %Message{status: "failed", reason: "interrupted"} = reload(old)
      assert %Message{status: "reading"} = reload(fresh)
      assert Chat.fail_stale_reading(300) == 0
    end

    test "hold_all_pending holds every pending row as waiting, never reading ones", ctx do
      busy = send!(ctx, "busy")
      :ok = Chat.set_hold([busy.id], "queued", "slots_full")
      theirs = send!(ctx, "theirs", user: ctx.other_user, agent: ctx.other_agent)
      Repo.update_all(from(m in Message, where: m.id == ^theirs.id), set: [reason: nil])
      reading = send!(ctx, "reading")
      [_] = Chat.claim([reading.id], Ecto.UUID.generate())
      :ok = Chat.subscribe(ctx.company.id, ctx.other_user.id)

      :ok = Chat.hold_all_pending("runs_off")
      assert %Message{status: "waiting", reason: "runs_off"} = reload(busy)
      assert %Message{status: "waiting", reason: "runs_off"} = reload(theirs)
      assert %Message{status: "reading", reason: nil} = reload(reading)
      assert_receive {:agent_chat, %{agent_id: agent_id, event: :updated}}
      assert agent_id == ctx.other_agent.id

      :ok = Chat.hold_all_pending("runs_off")
      refute_receive {:agent_chat, _}, 50
    end

    test "set_hold holds pending rows and broadcasts only on a change", ctx do
      message = send!(ctx, "hold me")
      :ok = Chat.subscribe(ctx.company.id, ctx.user.id)

      :ok = Chat.set_hold([message.id], "queued", "agent_busy")
      assert %Message{status: "queued", reason: "agent_busy"} = reload(message)
      assert_receive {:agent_chat, %{event: :updated}}

      :ok = Chat.set_hold([message.id], "queued", "agent_busy")
      refute_receive {:agent_chat, _}, 50

      :ok = Chat.set_hold([message.id], "waiting", "company_paused")
      assert %Message{status: "waiting", reason: "company_paused"} = reload(message)

      [_] = Chat.claim([message.id], Ecto.UUID.generate())
      :ok = Chat.set_hold([message.id], "waiting", "runs_off")
      assert %Message{status: "reading", reason: nil} = reload(message)
    end

    test "next_pending takes the oldest user first and at most 20 rows", ctx do
      assert Chat.next_pending(ctx.company.id, ctx.agent.id) == nil

      theirs = send!(ctx, "first in line", user: ctx.other_user)
      mine = for i <- 1..21, do: send!(ctx, "mine #{i}")

      assert {user_id, [only]} = Chat.next_pending(ctx.company.id, ctx.agent.id)
      assert user_id == ctx.other_user.id and only.id == theirs.id
      assert Chat.pending_agents() == [{ctx.company.id, ctx.agent.id}]

      :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.other_user.id, theirs.id)
      assert {user_id, batch} = Chat.next_pending(ctx.company.id, ctx.agent.id)
      assert user_id == ctx.user.id
      assert Enum.map(batch, & &1.id) == mine |> Enum.take(20) |> Enum.map(& &1.id)
    end

    test "history holds completed exchanges, never claimed, pending or failed rows", ctx do
      {question, reply} = reply!(ctx, "Earlier answer", question: "Earlier question")
      failed = send!(ctx, "never answered")
      :ok = Chat.fail_pending([failed.id], "timeout")

      pending = for i <- 1..22, do: send!(ctx, "pending #{i}")
      withdrawn = Enum.at(pending, 3)
      :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, withdrawn.id)
      remaining = List.delete_at(pending, 3)
      twenty_first = List.last(remaining)

      {_user_id, batch} = Chat.next_pending(ctx.company.id, ctx.agent.id)
      ids = Enum.map(batch, & &1.id)
      assert length(ids) == 20
      refute withdrawn.id in ids
      refute twenty_first.id in ids

      claimed = Chat.claim(ids, Ecto.UUID.generate())
      after_claim = send!(ctx, "sent after the claim")

      history = Chat.history(ctx.company.id, ctx.agent.id, ctx.user.id, 10)
      assert Enum.map(history, & &1.id) == [question.id, reply.id]

      seen = MapSet.new(Enum.map(history ++ claimed, & &1.id))

      for id <- [twenty_first.id, after_claim.id, withdrawn.id, failed.id] do
        refute MapSet.member?(seen, id)
      end

      assert [%Message{id: last_id}] =
               Chat.history(ctx.company.id, ctx.agent.id, ctx.user.id, 1)

      assert last_id == reply.id
    end
  end

  describe "list_messages/4" do
    test "list_messages pages with a cursor, oldest first", ctx do
      messages = for i <- 1..5, do: send!(ctx, "message #{i}")
      ids = Enum.map(messages, & &1.id)

      page = Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id, limit: 2)
      assert page.more?
      assert Enum.map(page.messages, & &1.id) == Enum.slice(ids, 3, 2)

      before = hd(page.messages).seq

      page =
        Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id, limit: 2, before: before)

      assert page.more?
      assert Enum.map(page.messages, & &1.id) == Enum.slice(ids, 1, 2)

      before = hd(page.messages).seq

      page =
        Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id, limit: 2, before: before)

      refute page.more?
      assert Enum.map(page.messages, & &1.id) == Enum.take(ids, 1)

      assert %{messages: all, more?: false} =
               Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id)

      assert Enum.map(all, & &1.id) == ids
    end

    test "a reply inserted in the same second as its question lists after it", ctx do
      {question, reply} = reply!(ctx, "Same second")
      stamp = ~U[2026-12-16 10:21:00Z]

      Repo.update_all(from(m in Message, where: m.id in ^[question.id, reply.id]),
        set: [inserted_at: stamp]
      )

      assert %{messages: [first, second]} =
               Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id)

      assert {first.id, second.id} == {question.id, reply.id}

      Repo.update_all(from(m in Message, where: m.id == ^question.id),
        set: [inserted_at: ~U[2026-12-16 10:21:01Z]]
      )

      assert %{messages: [first, second]} =
               Chat.list_messages(ctx.company.id, ctx.agent.id, ctx.user.id)

      assert {first.id, second.id} == {question.id, reply.id}
    end
  end

  test "mark_read clears unread_agent_ids", ctx do
    assert Chat.unread_agent_ids(nil, ctx.user.id) == MapSet.new()
    assert Chat.unread_agent_ids(ctx.company.id, nil) == MapSet.new()

    {_question, _reply} = reply!(ctx, "Unread answer")
    assert Chat.unread_agent_ids(ctx.company.id, ctx.user.id) == MapSet.new([ctx.agent.id])

    :ok = Chat.subscribe(ctx.company.id, ctx.user.id)
    assert :ok = Chat.mark_read(ctx.company.id, ctx.other_agent.id, ctx.user.id)
    refute_receive {:agent_chat, _}, 50
    assert Chat.unread_agent_ids(ctx.company.id, ctx.user.id) == MapSet.new([ctx.agent.id])

    assert :ok = Chat.mark_read(ctx.company.id, ctx.agent.id, ctx.user.id)
    assert_receive {:agent_chat, %{event: :read, message_id: nil}}
    assert Chat.unread_agent_ids(ctx.company.id, ctx.user.id) == MapSet.new()

    assert :ok = Chat.mark_read(ctx.company.id, ctx.agent.id, ctx.user.id)
    refute_receive {:agent_chat, _}, 50
  end

  describe "bridges" do
    setup ctx do
      {:ok, issue} =
        Issues.create_issue(%{
          title: "Fix the login page",
          status: :todo,
          company_id: ctx.company.id,
          assignee_id: ctx.agent.id
        })

      {:ok, foreign_issue} =
        Issues.create_issue(%{
          title: "Elsewhere",
          status: :todo,
          company_id: ctx.other_company.id
        })

      %{issue: issue, foreign_issue: foreign_issue}
    end

    test "post_on_task posts the quoted body through Comments", ctx do
      {question, reply} = reply!(ctx, "Two tasks done.\nCC-1 is next.")
      post = &Chat.post_on_task(ctx.company.id, &1, &2, &3, &4)

      assert {:ok, %Comment{} = comment, %Issue{id: issue_id}} =
               post.(ctx.agent.id, ctx.user, reply.id, ctx.issue.id)

      assert issue_id == ctx.issue.id

      assert comment.body ==
               "> From your chat with CEO\n>\n> Two tasks done.\n> CC-1 is next."

      assert comment.body == Chat.quote_body("CEO", reply.body)
      assert {comment.author_type, comment.author_id} == {"user", ctx.user.id}
      assert comment.issue_id == ctx.issue.id

      assert {:error, :not_found} = post.(ctx.agent.id, ctx.user, question.id, ctx.issue.id)
      assert {:error, :not_found} = post.(ctx.agent.id, ctx.other_user, reply.id, ctx.issue.id)
      assert {:error, :not_found} = post.(ctx.other_agent.id, ctx.user, reply.id, ctx.issue.id)

      assert {:error, :not_found} =
               post.(ctx.agent.id, ctx.user, reply.id, ctx.foreign_issue.id)

      assert {:error, :not_found} = post.(ctx.agent.id, ctx.user, reply.id, "LLM-7")
      assert {:error, :not_found} = post.(ctx.agent.id, ctx.user, reply.id, nil)

      assert {:error, :not_found} =
               post.(ctx.agent.id, ctx.user, reply.id, Ecto.UUID.generate())

      assert {:error, :not_found} = post.(ctx.agent.id, ctx.user, "bad id", ctx.issue.id)

      assert Repo.aggregate(from(c in Comment, where: c.issue_id == ^ctx.issue.id), :count) == 1
    end

    test "new_task creates a todo owned by the agent with quick-create defaults", ctx do
      assert {:ok, %Issue{} = issue} =
               Chat.new_task(ctx.company.id, ctx.user, ctx.agent, "  Ship the login fix  ")

      assert %Issue{
               title: "Ship the login fix",
               status: :todo,
               priority: :medium,
               work_mode: :standard,
               assigned_role: "engineer"
             } = issue

      assert issue.company_id == ctx.company.id
      assert issue.assignee_id == ctx.agent.id
      assert issue.created_by_user_id == ctx.user.id
      assert issue.description in [nil, ""]

      assert {:error, %Ecto.Changeset{}} =
               Chat.new_task(ctx.company.id, ctx.user, ctx.agent, "   ")

      assert {:error, %Ecto.Changeset{}} =
               Chat.new_task(ctx.company.id, ctx.user, ctx.agent, String.duplicate("t", 256))

      assert {:error, :not_found} =
               Chat.new_task(ctx.company.id, ctx.user, ctx.foreign_agent, "Not here")
    end

    test "chat never touches the Inbox or tasks", ctx do
      counts = fn ->
        for schema <- [Comment, AgentWake, IssueThreadInteraction, Activity, Issue],
            do: Repo.aggregate(schema, :count)
      end

      before_counts = counts.()
      attention = OwnerAttention.unresolved_count(ctx.company.id, ctx.user)
      updated_at = Repo.get!(Issue, ctx.issue.id).updated_at

      {_question, _reply} = reply!(ctx, "CC-1 is in progress.")
      :ok = Chat.mark_read(ctx.company.id, ctx.agent.id, ctx.user.id)
      withdrawn = send!(ctx, "never mind")
      :ok = Chat.withdraw(ctx.company.id, ctx.agent.id, ctx.user.id, withdrawn.id)

      assert counts.() == before_counts
      assert OwnerAttention.unresolved_count(ctx.company.id, ctx.user) == attention
      assert Repo.get!(Issue, ctx.issue.id).updated_at == updated_at
    end
  end

  describe "texts" do
    test "new_task_title takes the first sentence without its period, at most 120 chars" do
      assert Chat.new_task_title("Ship the login fix. Then tell me.") == "Ship the login fix"
      assert Chat.new_task_title("  Is CC-1 done yet? Check it.  ") == "Is CC-1 done yet?"
      assert Chat.new_task_title("No punctuation in this one") == "No punctuation in this one"
      long = "Fix " <> String.duplicate("a", 200) <> " on the page"
      assert Chat.new_task_title(long) == String.slice(long, 0, 120)
    end

    test "new_task_title skips a short sentence or one starting or ending in a task ID" do
      assert Chat.new_task_title("One done today: CYM-9. Next I will fix the login page.") ==
               "Next I will fix the login page"

      assert Chat.new_task_title("Sure thing! Ship the pricing page today.") ==
               "Ship the pricing page today"

      assert Chat.new_task_title(
               "CYM-7 is in progress; your question there is still waiting for me. Next I will draft the pricing page."
             ) == "Next I will draft the pricing page"

      assert Chat.new_task_title(
               "CYM-7 is in progress; your question there is still waiting for me."
             ) ==
               ""

      assert Chat.new_task_title("One done today: CYM-9") == ""
      assert Chat.new_task_title("Sure thing!") == ""
      assert Chat.new_task_title("") == ""
    end

    test "reason_text follows the delivery state and reason", ctx do
      text = &Chat.reason_text(%Message{status: &1, reason: &2}, "CEO")

      assert text.("waiting", "runs_off") == "agent runs are off"
      assert text.("waiting", nil) == "CEO reads it next"
      assert text.("waiting", "company_paused") == "company is paused"
      assert text.("waiting", "agent_paused") == "CEO is paused"
      assert text.("waiting", "budget_blocked") == "spending limit reached"
      assert text.("queued", "agent_busy") == "CEO busy"
      assert text.("queued", "slots_full") == "this server is busy"
      assert text.("reading", nil) == ""
      assert text.("replied", nil) == ""

      assert text.("failed", "agent_gone") == "CEO was removed"
      assert text.("failed", "adapter_unavailable") == "its setup needs attention"
      assert text.("failed", "cannot_chat") == "CEO can't chat yet"
      assert text.("failed", "unpriceable") == "the spending limit can't price it"
      assert text.("failed", "timeout") == "it took too long"
      assert text.("failed", "provider_error") == "the model didn't answer"
      assert text.("failed", "empty_reply") == "the answer was empty"
      assert text.("failed", "interrupted") == "the server restarted"
      assert text.("failed", "not_allowed") == "you can no longer send here"

      assert Chat.reason_text(send!(ctx, "x"), "CEO") == "agent runs are off"
    end

    test "why_lines explain holds; the slot limit is Advanced only", ctx do
      agent = ctx.agent

      assert Chat.why_lines("runs_off", agent, nil) == [
               {"CEO answers when agent runs are on. They are off on this server.", :both}
             ]

      assert Chat.why_lines("company_paused", agent, nil) == [
               {"The company is paused. CEO answers when it resumes.", :both}
             ]

      assert Chat.why_lines("agent_paused", agent, nil) == [
               {"CEO is paused. It answers after you resume it on Overview.", :both}
             ]

      assert Chat.why_lines("budget_blocked", agent, nil) == [
               {"A spending limit is reached. CEO answers when it allows more.", :both}
             ]

      assert Chat.why_lines("slots_full", agent, nil) == [
               {"This server is running as many agents as it can. CEO answers when one finishes.",
                :both}
             ]

      assert Chat.why_lines("agent_busy", agent, %{slot_label: "1 gateway slot"}) == [
               {"CEO is busy on a task. It answers when that run ends.", :both},
               {"CEO is at its limit (1 gateway slot)", :advanced}
             ]

      label = RuntimeCapacity.agent(agent).slot_label

      assert {"CEO is at its limit (#{label})", :advanced} in Chat.why_lines(
               "agent_busy",
               agent,
               nil
             )

      assert Chat.why_lines(nil, agent, nil) == []
      assert Chat.why_lines("timeout", agent, nil) == []
    end
  end
end
