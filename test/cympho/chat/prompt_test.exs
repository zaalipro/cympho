defmodule Cympho.Chat.PromptTest do
  use Cympho.DataCase, async: true

  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.Chat.{Prompt, Records}
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Repo
  alias Cympho.Users

  setup do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Prompt Co #{unique}", slug: "prompt-co-#{unique}"})

    {:ok, user} = Users.create_user(%{email: "prompt-a-#{unique}@example.com", name: "Maya Chen"})
    {:ok, other} = Users.create_user(%{email: "prompt-b-#{unique}@example.com", name: "Bo Lee"})

    for member <- [user, other] do
      {:ok, _} =
        Companies.create_membership(%{user_id: member.id, company_id: company.id, role: "owner"})
    end

    {:ok, agent} = Agents.create_agent(%{name: "Ada", role: :ceo, company_id: company.id})
    {:ok, peer} = Agents.create_agent(%{name: "Bo", role: :engineer, company_id: company.id})

    %{company: company, user: user, other: other, agent: agent, peer: peer}
  end

  test "prompt carries records, history and new messages only", ctx do
    %{company: c, user: user, other: other, agent: agent, peer: peer} = ctx

    mine = issue!(c, "Ship the pricing page", assignee_id: agent.id, status: :in_progress)
    theirs = issue!(c, "Peer secret task", assignee_id: peer.id, status: :in_progress)

    Repo.insert!(%Comment{
      issue_id: mine.id,
      author_type: "user",
      author_id: user.id,
      body: "Comment text the chat must not read"
    })

    {:ok, _} = Chat.send_message(c.id, agent, other, "Another user's private question")

    {:ok, earlier} = Chat.send_message(c.id, agent, user, "Earlier question")
    earlier_turn = Ecto.UUID.generate()
    [_] = Chat.claim([earlier.id], earlier_turn)
    {:ok, _} = Chat.complete_turn(earlier_turn, %{body: "Earlier answer"})

    {:ok, first} = Chat.send_message(c.id, agent, user, "How much did you do today?")
    {:ok, second} = Chat.send_message(c.id, agent, user, "And what is next?")
    claimed = Chat.claim([first.id, second.id], Ecto.UUID.generate())
    history = Chat.history(c.id, agent.id, user.id, 10)

    prompt =
      Prompt.build(agent, c, user, Records.digest(c.id, agent), %{history: history, new: claimed})

    text = Prompt.to_text(prompt)

    assert prompt.system =~ "You are Ada, the CEO at #{c.name}."
    assert prompt.system =~ "Maya Chen is writing to you in a private chat"
    assert text == prompt.system <> "\n\n" <> prompt.user

    assert prompt.user =~ ~s("Today" means the last 24 hours.)
    assert prompt.user =~ "Today: 0 done · 1 in progress · 0 to do · 0 task runs."

    assert prompt.user =~
             ~s(- #{mine.identifier} · In progress · Medium · "Ship the pricing page" · runs 0 · 0 min · $0.00 · questions waiting 0 · results 0 · to close: )

    assert prompt.user =~ "Done in the last 24 hours:\nnone"

    assert prompt.user =~
             "Conversation so far (oldest first):\nMaya Chen: Earlier question\nYou: Earlier answer"

    assert prompt.user =~
             "New message(s) from Maya Chen:\nHow much did you do today?\n\nAnd what is next?"

    refute text =~ theirs.identifier
    refute text =~ "Peer secret task"
    refute text =~ "Comment text the chat must not read"
    refute text =~ "Another user's private question"
    refute text =~ "Bo Lee"
  end

  test "conversation is omitted when there is no history", ctx do
    %{company: c, user: user, agent: agent} = ctx
    {:ok, message} = Chat.send_message(c.id, agent, user, "Hello")
    claimed = Chat.claim([message.id], Ecto.UUID.generate())

    prompt =
      Prompt.build(agent, c, user, Records.digest(c.id, agent), %{history: [], new: claimed})

    refute prompt.user =~ "Conversation so far"
    assert prompt.user =~ "Your open tasks:\nnone"
    assert String.ends_with?(prompt.user, "New message(s) from Maya Chen:\nHello")
  end

  test "prompt forbids actions and markdown", ctx do
    %{company: c, user: user, agent: agent} = ctx
    prompt = Prompt.build(agent, c, user, Records.digest(c.id, agent), %{history: [], new: []})

    assert prompt.system =~ "Answer only from the records below."
    assert prompt.system =~ "If the records do not say, say you don't know."
    assert prompt.system =~ "This chat cannot change any work."
    assert prompt.system =~ "do not write a cympho-actions block"
    assert prompt.system =~ "tell Maya Chen to do it on the task"
    assert prompt.system =~ "no markdown, lists or headings, at most 120 words"
  end

  defp issue!(company, title, opts) do
    {:ok, issue} =
      Issues.create_issue(%{
        title: title,
        description: "Prompt test",
        status: :todo,
        priority: :medium,
        company_id: company.id
      })

    Repo.update_all(from(i in Issue, where: i.id == ^issue.id),
      set: Keyword.take(opts, [:assignee_id, :status])
    )

    Repo.get!(Issue, issue.id)
  end
end
