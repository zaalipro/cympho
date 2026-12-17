defmodule Cympho.Chat do
  @moduledoc """
  Private chat between one user and one agent of a company.

  Every read and write is scoped by company, agent and user; the one exception
  is `unread_agent_ids/2` (company and user). Chat never creates a comment,
  wake, interaction, activity, task or Inbox item: only `post_on_task/5` and
  `new_task/4`, which the user presses, reach tasks.

  Changes are broadcast as `{:agent_chat, %{agent_id, message_id, event}}` on
  `company:<company_id>:chat:<user_id>`; a new message also kicks the chat
  dispatcher with `{:chat_kick, company_id, agent_id}` on `"chat:dispatch"`.
  """

  import Ecto.Query

  alias Cympho.Agents.Agent
  alias Cympho.Chat.Message
  alias Cympho.Comments
  alias Cympho.Issues
  alias Cympho.PubSubGuard
  alias Cympho.Repo
  alias Cympho.RuntimeCapacity
  alias Cympho.Users.User

  @pending ~w(waiting queued)
  @batch_limit 20

  @doc "Agent runs are on: the orchestrator is enabled and this is not a web-only release."
  def runs_enabled? do
    Cympho.Orchestrator.Dispatcher.enabled?() and
      Application.get_env(:cympho, :web_only?) != true
  end

  @doc "Subscribes to the user's chat topic; a no-op when either id is nil or blank."
  def subscribe(company_id, user_id)
      when is_binary(company_id) and company_id != "" and is_binary(user_id) and user_id != "" do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:chat:#{user_id}")
  end

  def subscribe(_company_id, _user_id), do: :ok

  @doc """
  Stores the user's message as `waiting` (reason `"runs_off"` while agent runs
  are off), broadcasts `:created` and kicks the chat dispatcher.
  """
  def send_message(company_id, %Agent{} = agent, %User{} = user, body) do
    cond do
      agent.company_id != company_id ->
        {:error, :not_found}

      agent.status == :terminated or agent.governance_status == "terminated" ->
        {:error, :agent_gone}

      true ->
        %Message{
          company_id: company_id,
          agent_id: agent.id,
          user_id: user.id,
          role: "user",
          status: "waiting",
          reason: if(runs_enabled?(), do: nil, else: "runs_off")
        }
        |> Message.user_changeset(%{body: body})
        |> Repo.insert()
        |> case do
          {:ok, message} ->
            broadcast(company_id, user.id, agent.id, message.id, :created)

            Phoenix.PubSub.broadcast(
              Cympho.PubSub,
              "chat:dispatch",
              {:chat_kick, company_id, agent.id}
            )

            {:ok, message}

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  @doc """
  Deletes the user's message while it is still `waiting` or `queued`.
  Returns `{:error, :picked_up}` when the agent already took it.
  """
  def withdraw(company_id, agent_id, user_id, message_id) do
    case Ecto.UUID.cast(message_id) do
      {:ok, id} ->
        own =
          from m in conversation(company_id, agent_id, user_id),
            where: m.id == ^id and m.role == "user"

        case Repo.delete_all(from m in own, where: m.status in ^@pending) do
          {1, _} ->
            broadcast(company_id, user_id, agent_id, id, :deleted)
            :ok

          {0, _} ->
            if Repo.exists?(own), do: {:error, :picked_up}, else: {:error, :not_found}
        end

      :error ->
        {:error, :not_found}
    end
  end

  @doc """
  The conversation's messages oldest first. Options: `limit` (default 50, at
  most 100) and `before` (a `seq`, exclusive) for older pages.
  """
  def list_messages(company_id, agent_id, user_id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 50) |> min(100) |> max(1)

    query =
      case Keyword.get(opts, :before) do
        seq when is_integer(seq) ->
          from m in conversation(company_id, agent_id, user_id), where: m.seq < ^seq

        _ ->
          conversation(company_id, agent_id, user_id)
      end

    rows = Repo.all(from m in query, order_by: [desc: m.seq], limit: ^(limit + 1))

    %{messages: rows |> Enum.take(limit) |> Enum.reverse(), more?: length(rows) > limit}
  end

  @doc "Marks the agent's unread replies read; broadcasts `:read` when any changed."
  def mark_read(company_id, agent_id, user_id) do
    now = now()

    {count, _} =
      from(m in conversation(company_id, agent_id, user_id),
        where: m.role == "agent" and is_nil(m.read_at)
      )
      |> Repo.update_all(set: [read_at: now, updated_at: now])

    if count > 0, do: broadcast(company_id, user_id, agent_id, nil, :read)
    :ok
  end

  @doc "Ids of the agents with a reply this user has not read."
  def unread_agent_ids(company_id, user_id)
      when is_binary(company_id) and company_id != "" and is_binary(user_id) and user_id != "" do
    from(m in Message,
      where:
        m.company_id == ^company_id and m.user_id == ^user_id and m.role == "agent" and
          is_nil(m.read_at),
      distinct: true,
      select: m.agent_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  def unread_agent_ids(_company_id, _user_id), do: MapSet.new()

  @doc """
  The next batch for the agent: the user whose oldest pending message is
  oldest, with that user's pending messages by `seq` (at most 20).
  """
  def next_pending(company_id, agent_id) do
    pending =
      from m in Message,
        where:
          m.company_id == ^company_id and m.agent_id == ^agent_id and m.role == "user" and
            m.status in ^@pending

    case Repo.one(from m in pending, order_by: [asc: m.seq], limit: 1, select: m.user_id) do
      nil ->
        nil

      user_id ->
        case Repo.all(
               from m in pending,
                 where: m.user_id == ^user_id,
                 order_by: [asc: m.seq],
                 limit: @batch_limit
             ) do
          # withdrawn between the two reads
          [] -> next_pending(company_id, agent_id)
          messages -> {user_id, messages}
        end
    end
  end

  @doc "Holds still-pending messages with a status (`waiting`/`queued`) and a reason key."
  def set_hold(ids, status, reason) when status in @pending and is_binary(reason) do
    hold(from(m in Message, where: m.id in ^ids), status, reason)
  end

  @doc """
  Holds every still-pending message as `waiting` with a reason key, so rows
  held under an earlier boot show the current one (the dispatcher's boot while
  agent runs are off).
  """
  def hold_all_pending(reason) when is_binary(reason), do: hold(Message, "waiting", reason)

  defp hold(query, status, reason) do
    from(m in query,
      where:
        m.status in ^@pending and
          (m.status != ^status or is_nil(m.reason) or m.reason != ^reason)
    )
    |> update_rows(status: status, reason: reason, updated_at: now())
    |> broadcast_rows(:updated)

    :ok
  end

  @doc """
  Picks up still-pending messages for a turn (the only way into `reading`).
  Returns the claimed rows by `seq`; withdrawn rows are not among them.
  """
  def claim(ids, turn_id) do
    now = now()

    from(m in Message, where: m.id in ^ids and m.status in ^@pending)
    |> update_rows(
      status: "reading",
      turn_id: turn_id,
      picked_up_at: now,
      reason: nil,
      updated_at: now
    )
    |> broadcast_rows(:updated)
    |> Enum.sort_by(& &1.seq)
  end

  @doc """
  Stores the turn's reply and marks its `reading` messages `replied`, in one
  transaction. When no message of the turn is still `reading` (failed or
  already answered) nothing is written and `{:error, :stale_turn}` returns.

  `attrs` (atom keys): `body`, `input_tokens`, `output_tokens`, `cost_usd`,
  `adapter`, `model`, `duration_ms`, `read_refs`.
  """
  def complete_turn(turn_id, attrs) do
    now = now()

    Repo.transaction(fn ->
      {count, rows} =
        from(m in Message,
          where: m.turn_id == ^turn_id and m.role == "user" and m.status == "reading",
          select: m
        )
        |> Repo.update_all(set: [status: "replied", answered_at: now, updated_at: now])

      if count == 0, do: Repo.rollback(:stale_turn)

      [first | _] = rows

      %Message{
        company_id: first.company_id,
        agent_id: first.agent_id,
        user_id: first.user_id,
        role: "agent",
        status: "replied",
        turn_id: turn_id
      }
      |> Message.reply_changeset(attrs)
      |> Repo.insert()
      |> case do
        {:ok, reply} -> reply
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, reply} ->
        broadcast(reply.company_id, reply.user_id, reply.agent_id, reply.id, :replied)
        {:ok, reply}

      {:error, %Ecto.Changeset{} = changeset} ->
        if reply_exists_error?(changeset) do
          {:ok, Repo.one!(from m in Message, where: m.turn_id == ^turn_id and m.role == "agent")}
        else
          {:error, changeset}
        end

      {:error, :stale_turn} ->
        {:error, :stale_turn}
    end
  end

  @doc "Fails the turn's messages that are still `reading`."
  def fail_turn(turn_id, reason) when is_binary(reason) do
    from(m in Message, where: m.turn_id == ^turn_id and m.status == "reading")
    |> fail_rows(reason)

    :ok
  end

  @doc "Fails messages that are still `waiting` or `queued`."
  def fail_pending(ids, reason) when is_binary(reason) do
    from(m in Message, where: m.id in ^ids and m.status in ^@pending)
    |> fail_rows(reason)

    :ok
  end

  @doc "Fails the agent's `reading` messages; returns how many."
  def fail_reading(company_id, agent_id, reason) when is_binary(reason) do
    from(m in Message,
      where: m.company_id == ^company_id and m.agent_id == ^agent_id and m.status == "reading"
    )
    |> fail_rows(reason)
    |> length()
  end

  @doc "Fails every `reading` message as `interrupted` (boot sweep); returns how many."
  def fail_stale_reading do
    from(m in Message, where: m.status == "reading")
    |> fail_rows("interrupted")
    |> length()
  end

  @doc """
  Fails `reading` messages picked up more than `max_age_s` seconds ago as
  `interrupted`: rows a dead worker left behind (the dispatcher's tick);
  returns how many.
  """
  def fail_stale_reading(max_age_s) when is_integer(max_age_s) and max_age_s > 0 do
    cutoff = DateTime.add(now(), -max_age_s, :second)

    from(m in Message, where: m.status == "reading" and m.picked_up_at < ^cutoff)
    |> fail_rows("interrupted")
    |> length()
  end

  @doc "Distinct `{company_id, agent_id}` pairs with waiting or queued messages."
  def pending_agents do
    from(m in Message,
      where: m.role == "user" and m.status in ^@pending,
      distinct: true,
      select: {m.company_id, m.agent_id}
    )
    |> Repo.all()
  end

  @doc """
  Completed exchanges: the conversation's replies and replied messages, the
  last `limit` by `seq`, oldest first. A batch's claimed (`reading`) rows and
  later sends (still pending) are never among them. There is no `seq` bound:
  an agent's reply is stored after any message sent while it was reading.
  """
  def history(company_id, agent_id, user_id, limit) do
    from(m in conversation(company_id, agent_id, user_id),
      where: m.role == "agent" or m.status == "replied",
      order_by: [desc: m.seq],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.reverse()
  end

  @doc """
  Posts an agent reply of the user's chat on a company task as a user comment
  (`quote_body/2`), through the normal comment path.
  """
  def post_on_task(company_id, agent_id, %User{} = user, message_id, issue_id) do
    with {:ok, message_id} <- Ecto.UUID.cast(message_id),
         {:ok, issue_id} <- Ecto.UUID.cast(issue_id),
         %Message{} = message <-
           Repo.one(
             from m in conversation(company_id, agent_id, user.id),
               where: m.id == ^message_id and m.role == "agent",
               preload: :agent
           ),
         {:ok, issue} <- Issues.get_company_issue(company_id, issue_id),
         {:ok, comment} <-
           Comments.create_comment(%{
             "body" => quote_body(message.agent.name, message.body),
             "author_type" => "user",
             "author_id" => user.id,
             "issue_id" => issue.id
           }) do
      {:ok, comment, issue}
    else
      :error -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Creates a To do task owned by the agent with the quick-create defaults."
  def new_task(company_id, %User{} = user, %Agent{company_id: company_id} = agent, title) do
    Issues.create_issue(%{
      "title" => title |> to_string() |> String.trim(),
      "status" => "todo",
      "priority" => "medium",
      "work_mode" => "standard",
      "company_id" => company_id,
      "assignee_id" => agent.id,
      "assigned_role" => to_string(agent.role),
      "created_by_user_id" => user.id
    })
  end

  def new_task(_company_id, _user, _agent, _title), do: {:error, :not_found}

  @doc "The comment body of `post_on_task/5`: a blockquote under a label line."
  def quote_body(agent_name, text) do
    lines = text |> String.split(~r/\r?\n/) |> Enum.map_join("\n", &("> " <> &1))
    "> From your chat with #{agent_name}\n>\n" <> lines
  end

  @doc """
  A task title from a message: its first usable sentence, without the final
  `.`, at most 120 characters. A sentence under 4 words, starting with a task
  ID ("CYM-7 is in progress") or ending in one ("One done today: CYM-9") is
  skipped; with none usable, `""`, so the owner types a title.
  """
  def new_task_title(text) do
    text
    |> to_string()
    |> String.trim()
    |> String.split(~r/(?<=[.!?])\s+/)
    |> Enum.find("", &usable_title?/1)
    |> String.replace_suffix(".", "")
    |> String.slice(0, 120)
  end

  defp usable_title?(sentence) do
    length(String.split(sentence)) >= 4 and
      not Regex.match?(~r/^[A-Z][A-Z0-9]*-\d+\b/, sentence) and
      not Regex.match?(~r/\b[A-Z][A-Z0-9]*-\d+[.!?:]*$/, sentence)
  end

  @doc """
  The words after the state word of a delivery ticket ("Waiting · <text>",
  "Queued · <text>", "Couldn't reply · <text>"). `""` for reading and replied.
  """
  def reason_text(%{status: "failed", reason: reason}, agent_name),
    do: failure_text(reason, agent_name)

  def reason_text(%{status: status, reason: reason}, agent_name) when status in @pending,
    do: hold_text(reason, agent_name)

  def reason_text(_message, _agent_name), do: ""

  @doc """
  The Why? lines of a held message as `{text, :both | :advanced}`. `capacity`
  is `RuntimeCapacity.agent/2`'s map (or nil to compute it). The
  `agent_paused` line names "Overview", which the room links to `?tab=dashboard`.
  """
  def why_lines("runs_off", agent, _capacity),
    do: [{"#{agent.name} answers when agent runs are on. They are off on this server.", :both}]

  def why_lines("company_paused", agent, _capacity),
    do: [{"The company is paused. #{agent.name} answers when it resumes.", :both}]

  def why_lines("agent_paused", agent, _capacity),
    do: [{"#{agent.name} is paused. It answers after you resume it on Overview.", :both}]

  def why_lines("budget_blocked", agent, _capacity),
    do: [{"A spending limit is reached. #{agent.name} answers when it allows more.", :both}]

  def why_lines("agent_busy", agent, capacity) do
    %{slot_label: slot_label} = capacity || RuntimeCapacity.agent(agent)

    [
      {"#{agent.name} is busy on a task. It answers when that run ends.", :both},
      {"#{agent.name} is at its limit (#{slot_label})", :advanced}
    ]
  end

  def why_lines("slots_full", agent, _capacity),
    do: [
      {"This server is running as many agents as it can. #{agent.name} answers when one finishes.",
       :both}
    ]

  def why_lines(_reason, _agent, _capacity), do: []

  defp hold_text("runs_off", _name), do: "agent runs are off"
  defp hold_text("company_paused", _name), do: "company is paused"
  defp hold_text("agent_paused", name), do: "#{name} is paused"
  defp hold_text("budget_blocked", _name), do: "spending limit reached"
  defp hold_text("agent_busy", name), do: "#{name} busy"
  defp hold_text("slots_full", _name), do: "this server is busy"
  defp hold_text(_reason, name), do: "#{name} reads it next"

  defp failure_text("agent_gone", name), do: "#{name} was removed"
  defp failure_text("adapter_unavailable", _name), do: "its setup needs attention"
  defp failure_text("cannot_chat", name), do: "#{name} can't chat yet"
  defp failure_text("unpriceable", _name), do: "the spending limit can't price it"
  defp failure_text("timeout", _name), do: "it took too long"
  defp failure_text("provider_error", _name), do: "the model didn't answer"
  defp failure_text("empty_reply", _name), do: "the answer was empty"
  defp failure_text("interrupted", _name), do: "the server restarted"
  defp failure_text("not_allowed", _name), do: "you can no longer send here"
  defp failure_text(_reason, _name), do: "something went wrong"

  defp conversation(company_id, agent_id, user_id) do
    from m in Message,
      where: m.company_id == ^company_id and m.agent_id == ^agent_id and m.user_id == ^user_id
  end

  defp fail_rows(query, reason) do
    now = now()

    query
    |> update_rows(status: "failed", reason: reason, answered_at: now, updated_at: now)
    |> broadcast_rows(:updated)
  end

  defp update_rows(query, set) do
    {_count, rows} = query |> select([m], m) |> Repo.update_all(set: set)
    rows
  end

  defp broadcast_rows(rows, event) do
    rows
    |> Enum.map(&{&1.company_id, &1.agent_id, &1.user_id})
    |> Enum.uniq()
    |> Enum.each(fn {company_id, agent_id, user_id} ->
      broadcast(company_id, user_id, agent_id, nil, event)
    end)

    rows
  end

  defp broadcast(company_id, user_id, agent_id, message_id, event)
       when is_binary(user_id) and user_id != "" do
    PubSubGuard.company_broadcast(
      company_id,
      "chat:#{user_id}",
      {:agent_chat, %{agent_id: agent_id, message_id: message_id, event: event}}
    )
  end

  defp broadcast(_company_id, _user_id, _agent_id, _message_id, _event), do: :ok

  defp reply_exists_error?(changeset) do
    case changeset.errors[:turn_id] do
      {_message, opts} -> opts[:constraint] == :unique
      nil -> false
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
