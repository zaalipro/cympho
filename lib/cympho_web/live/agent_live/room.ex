defmodule CymphoWeb.AgentLive.Room do
  @moduledoc """
  The Room: the Chat segment of `/agents/:id`, a private conversation between
  the signed-in user and the agent, beside the agent's Desk (spec 04 §B.5).

  A plain module, not a LiveComponent: `AgentLive.Show` delegates its `chat_*`
  events and the room's messages here, so `CompanyRBAC`'s event hook still
  guards every event (PB7). Every read is scoped by company, agent and user
  (`Cympho.Chat`); the company and the user always come from the socket.

  The chat-only parts live here: the delivery ticket (S2), the records line
  (S3), the mention chip, the Desk and the message menu. The shared
  primitives are `CymphoWeb.Components.Rooms`.
  """
  use Phoenix.Component

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3, put_flash: 3]
  import CymphoWeb.Components.R3, only: [r3_icon: 1, status_glyph: 1, flash_line: 1]

  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.Chat.Records
  alias Cympho.Issues
  alias Cympho.Issues.Issue
  alias Cympho.Repo
  alias Cympho.Users
  alias CymphoWeb.AgentLive.Parts
  alias CymphoWeb.Components.Rooms
  alias Phoenix.LiveView.JS

  @page 50
  @desk_refresh_ms 300
  @notice_ms 4000
  @candidates 6
  @half_cent Decimal.new("0.005")
  @closed [:done, :cancelled]
  @pending ~w(waiting queued)
  @ref_re ~r/\b[A-Z][A-Z0-9]*-\d+\b/

  ## ── State ──────────────────────────────────────────────────────

  @doc "The room's assigns before the Chat tab first loads."
  def init(socket) do
    assign(socket,
      room_task: nil,
      chat_messages: [],
      chat_more?: false,
      chat_refs: %{},
      chat_why: {nil, []},
      chat_menu: nil,
      chat_notice: nil,
      chat_notice_timer: nil,
      chat_desk_refresh: nil,
      desk: nil
    )
  end

  @doc """
  Loads the room on the Chat tab: the `?task=` return link, the conversation,
  the Desk and the mention refs. A connected load marks the replies read.
  Other tabs leave the room as it was.
  """
  def load(socket, "chat", task) do
    %{current_company: %{id: company_id}, agent: agent, current_user: user} = socket.assigns
    if connected?(socket), do: Chat.mark_read(company_id, agent.id, user.id)

    socket
    |> assign(:room_task, task_param(task, company_id))
    |> list_messages()
    |> load_desk()
  end

  def load(socket, _tab, _task), do: socket

  @doc """
  The `?task=` id as `%{id, identifier}` when it is a task of this company;
  nil when it is missing, malformed or another company's.
  """
  def task_param(id, company_id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, issue} <- Issues.get_company_issue(company_id, uuid) do
      %{id: issue.id, identifier: issue.identifier}
    else
      _ -> nil
    end
  end

  def task_param(_id, _company_id), do: nil

  @doc "The crumb's parent: the task the room was opened from, else Team."
  def parent(nil), do: {"/agents", "Team"}
  def parent(%{id: id, identifier: identifier}), do: {"/issues/#{id}", identifier}

  @doc "Reloads the Desk 300 ms after a task, run or owner change, only while Chat is open."
  def schedule_desk(%{assigns: %{current_tab: "chat", chat_desk_refresh: nil}} = socket) do
    assign(
      socket,
      :chat_desk_refresh,
      Process.send_after(self(), :chat_desk_refresh, @desk_refresh_ms)
    )
  end

  def schedule_desk(socket), do: socket

  ## ── Events (AgentLive.Show delegates every `chat_*` event) ───────

  @doc "The room's events; CompanyRBAC has already refused a viewer's writes."
  def handle_event("chat_send", %{"body" => body}, socket) when is_binary(body) do
    with_agent(socket, fn agent, user ->
      case Chat.send_message(company_id(socket), agent, user, body) do
        {:ok, _message} ->
          socket
          |> list_messages()
          |> push_event("composer:sent", %{scope: scope(agent)})

        # A blank body is ignored; the field keeps whatever it holds.
        {:error, %Ecto.Changeset{}} ->
          too_long(socket, body)

        {:error, :agent_gone} ->
          put_flash(socket, :error, "#{agent.name} was removed.")

        {:error, _reason} ->
          put_flash(socket, :error, "Couldn't send that message.")
      end
    end)
  end

  # `:picked_up` and `:not_found` change nothing: the list shows Reading or the row's state.
  def handle_event("chat_withdraw", %{"id" => id}, socket) when is_binary(id) do
    with_agent(socket, fn agent, user ->
      _ = Chat.withdraw(company_id(socket), agent.id, user.id, id)
      list_messages(socket)
    end)
  end

  def handle_event("chat_post_on_task", %{"message_id" => mid, "issue_id" => iid}, socket)
      when is_binary(mid) and is_binary(iid) do
    with_agent(socket, fn agent, user ->
      case Chat.post_on_task(company_id(socket), agent.id, user, mid, iid) do
        {:ok, _comment, issue} ->
          notice(socket, %{text: "Posted on #{issue.identifier}", href: "/issues/#{issue.id}"})

        {:error, _reason} ->
          menu_error(socket, "Couldn't post")
      end
    end)
  end

  def handle_event("chat_new_task", %{"title" => title}, socket) when is_binary(title) do
    if String.trim(title) == "" do
      {:noreply, menu_error(socket, "Add a title", title)}
    else
      with_agent(socket, &create_task(socket, &1, &2, title))
    end
  end

  # A read event: it only opens, steps or closes the menu of one of the loaded replies.
  def handle_event("chat_menu", %{"step" => "close"}, socket),
    do: {:noreply, assign(socket, :chat_menu, nil)}

  def handle_event("chat_menu", %{"id" => id, "step" => step} = params, socket)
      when step in ~w(menu post new) do
    reply =
      socket.assigns.company_writable &&
        Enum.find(socket.assigns.chat_messages, &(&1.id == id and &1.role == "agent"))

    {:noreply, assign(socket, :chat_menu, menu(reply, step, params["issue"], socket.assigns))}
  end

  def handle_event("chat_older", _params, socket) do
    case socket.assigns.chat_messages do
      [first | _] = loaded ->
        %{current_company: %{id: cid}, agent: agent, current_user: user} = socket.assigns

        %{messages: older, more?: more?} =
          Chat.list_messages(cid, agent.id, user.id, limit: @page, before: first.seq)

        {:noreply,
         socket |> assign(chat_messages: older ++ loaded, chat_more?: more?) |> assign_refs()}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## ── Messages (AgentLive.Show routes the room's own here) ─────────

  @doc """
  `{:agent_chat, _}` for this agent re-lists the loaded window while Chat is
  open (a reply is marked read); `:chat_desk_refresh` reloads the Desk;
  `:chat_notice_clear` hides the notice.
  """
  def handle_info({:agent_chat, %{event: :read}}, socket), do: socket

  def handle_info({:agent_chat, %{event: event}}, %{assigns: %{current_tab: "chat"}} = socket) do
    if event == :replied do
      %{current_company: %{id: cid}, agent: agent, current_user: user} = socket.assigns
      Chat.mark_read(cid, agent.id, user.id)
    end

    list_messages(socket)
  end

  def handle_info({:agent_chat, _}, socket), do: socket

  def handle_info(:chat_desk_refresh, socket) do
    socket = assign(socket, :chat_desk_refresh, nil)

    if socket.assigns.current_tab == "chat",
      do: socket |> load_desk() |> assign_refs(),
      else: socket
  end

  def handle_info(:chat_notice_clear, socket),
    do: assign(socket, chat_notice: nil, chat_notice_timer: nil)

  ## ── Loading ────────────────────────────────────────────────────

  # The whole loaded window again: the newest page and, back to the oldest
  # message already loaded ("Earlier messages"), the pages before it, so a
  # withdrawn or changed older message is fresh too.
  defp list_messages(socket) do
    %{current_company: %{id: cid}, agent: agent, current_user: user} = socket.assigns
    oldest = Enum.find_value(socket.assigns.chat_messages, &(&1.agent_id == agent.id && &1.seq))
    {messages, more?} = window(cid, agent.id, user.id, oldest, nil, [])

    socket
    |> assign(chat_messages: messages, chat_more?: more?, chat_why: why(messages, agent))
    |> assign_refs()
  end

  # Pages back from the newest until a page reaches `oldest` (nil: one page);
  # what lies before `oldest` stays behind "Earlier messages".
  defp window(cid, agent_id, user_id, oldest, before, acc) do
    opts = if before, do: [limit: @page, before: before], else: [limit: @page]
    %{messages: page, more?: more?} = Chat.list_messages(cid, agent_id, user_id, opts)

    case page do
      [first | _] when more? and is_integer(oldest) and first.seq > oldest ->
        window(cid, agent_id, user_id, oldest, first.seq, page ++ acc)

      _ ->
        {older, page} = Enum.split_with(page, &(is_integer(oldest) and &1.seq < oldest))

        # Every loaded message is gone: show the newest page rather than nothing.
        case page ++ acc do
          [] -> {older, more?}
          messages -> {messages, more? or older != []}
        end
    end
  end

  defp load_desk(socket) do
    %{current_company: %{id: cid}, agent: agent, current_user: user} = socket.assigns
    assign(socket, :desk, Records.desk(cid, agent, user))
  end

  # The task identifiers the loaded replies name that match exactly one task of this company.
  defp assign_refs(socket) do
    ids =
      for %{role: "agent", body: body} <- socket.assigns.chat_messages,
          [id] <- Regex.scan(@ref_re, body),
          uniq: true,
          do: id

    assign(socket, :chat_refs, refs(company_id(socket), ids))
  end

  defp refs(_company_id, []), do: %{}

  defp refs(company_id, ids) do
    from(i in Issue,
      where: i.company_id == ^company_id and i.identifier in ^ids,
      select: %{id: i.id, identifier: i.identifier, status: i.status}
    )
    |> Repo.all()
    |> Enum.group_by(& &1.identifier)
    |> Enum.flat_map(fn
      {identifier, [ref]} -> [{identifier, ref}]
      _ambiguous -> []
    end)
    |> Map.new()
  end

  # One Why? per surface: the newest waiting or queued message that has lines.
  defp why(messages, agent) do
    messages
    |> Enum.reverse()
    |> Enum.filter(&(&1.role == "user" and &1.status in @pending))
    |> Enum.find_value({nil, []}, fn message ->
      case Chat.why_lines(message.reason, agent, nil) do
        [] -> nil
        lines -> {message.id, Enum.map(lines, &why_line(&1, message.reason, agent))}
      end
    end)
  end

  defp why_line({text, mode}, "agent_paused", agent) do
    # Split on the last "Overview" so an agent named "Overview Bot" keeps its name plain.
    {before, rest} = :string.split(text, "Overview", :trailing) |> List.to_tuple()

    %{
      segs: [
        {:text, before},
        {:link, "Overview", "/agents/#{agent.id}?tab=dashboard"},
        {:text, rest}
      ],
      mode: mode
    }
  end

  defp why_line({text, mode}, _reason, _agent), do: %{segs: [{:text, text}], mode: mode}

  defp menu(reply, _step, _issue, _assigns) when reply in [nil, false], do: nil

  defp menu(reply, "post", issue_id, assigns) do
    case post_candidates(reply, assigns.chat_refs, assigns.desk) do
      [] ->
        %{id: reply.id, step: "menu", issue_id: nil, error: nil, title: nil}

      [first | _] = candidates ->
        # The picked chip, else the first task still open, else the first.
        open = Enum.find(candidates, first, &(&1.status not in @closed))
        picked = Enum.find(candidates, open, &(&1.id == issue_id))
        %{id: reply.id, step: "post", issue_id: picked.id, error: nil, title: nil}
    end
  end

  defp menu(reply, step, _issue, _assigns),
    do: %{id: reply.id, step: step, issue_id: nil, error: nil, title: nil}

  # The reply's mentioned tasks in reading order, then the Desk's tickets; at most
  # six, and the first open one stays (in place of the sixth) when it lies beyond.
  defp post_candidates(reply, refs, desk) do
    mentioned = for [id] <- Regex.scan(@ref_re, reply.body), Map.has_key?(refs, id), do: refs[id]
    tickets = (desk && desk.tickets) || []

    candidates =
      (mentioned ++ tickets)
      |> Enum.map(&Map.take(&1, [:id, :identifier, :status]))
      |> Enum.uniq_by(& &1.id)

    case Enum.find_index(candidates, &(&1.status not in @closed)) do
      index when is_integer(index) and index >= @candidates ->
        Enum.take(candidates, @candidates - 1) ++ [Enum.at(candidates, index)]

      _ ->
        Enum.take(candidates, @candidates)
    end
  end

  defp create_task(socket, agent, user, title) do
    case Chat.new_task(company_id(socket), user, agent, title) do
      {:ok, issue} ->
        notice(socket, %{
          text: "New task #{issue.identifier} for #{agent.name} · To do",
          href: "/issues/#{issue.id}"
        })

      {:error, _reason} ->
        menu_error(socket, "Couldn't create the task", title)
    end
  end

  defp too_long(socket, body) do
    if String.trim(body) == "",
      do: socket,
      else: put_flash(socket, :error, "Keep a message under 4,000 characters.")
  end

  defp menu_error(socket, text, title \\ nil) do
    case socket.assigns.chat_menu do
      nil -> put_flash(socket, :error, text <> ".")
      menu -> assign(socket, :chat_menu, %{menu | error: text, title: title || menu.title})
    end
  end

  defp notice(socket, notice) do
    if timer = socket.assigns.chat_notice_timer, do: Process.cancel_timer(timer)

    assign(socket,
      chat_menu: nil,
      chat_notice: notice,
      chat_notice_timer: Process.send_after(self(), :chat_notice_clear, @notice_ms)
    )
  end

  # Writes re-read the agent (it must still belong to the company) and load the
  # signed-in user's record (the socket holds a slim user map).
  defp with_agent(socket, fun) do
    with {:ok, agent} <- Agents.get_company_agent(company_id(socket), socket.assigns.agent.id),
         {:ok, user} <- Users.get_user(socket.assigns.current_user.id) do
      {:noreply, fun.(agent, user)}
    else
      {:error, :not_found} -> {:noreply, put_flash(socket, :error, "Agent not found")}
    end
  end

  defp company_id(socket), do: socket.assigns.current_company.id
  defp scope(agent), do: "chat:#{agent.id}"

  defp gone?(agent), do: agent.status == :terminated or agent.governance_status == "terminated"

  ## ── Text ───────────────────────────────────────────────────────

  @doc """
  A reply's text as paragraphs (split on blank lines) of parts:
  `{:text, s}`, `:br` (a single newline) and `{:chip, ref}` for a task
  identifier that `refs` maps to exactly one company task.
  """
  def reply_parts(body, refs) do
    body
    |> String.replace("\r\n", "\n")
    |> String.split(~r/\n[ \t]*\n/, trim: true)
    |> Enum.map(fn paragraph ->
      paragraph
      |> String.trim()
      |> String.split("\n")
      |> Enum.map(&line_parts(&1, refs))
      |> Enum.intersperse([:br])
      |> Enum.concat()
    end)
    |> Enum.reject(&(&1 == []))
  end

  defp line_parts(line, refs) do
    @ref_re
    |> Regex.split(line, include_captures: true, trim: true)
    |> Enum.map(fn piece ->
      case Map.fetch(refs, piece) do
        {:ok, ref} -> {:chip, ref}
        :error -> {:text, piece}
      end
    end)
  end

  defp hhmm(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")
  defp hhmm(_at), do: ""

  defp day_label(date) do
    today = Date.utc_today()

    cond do
      date == today -> "Today"
      date == Date.add(today, -1) -> "Yesterday"
      true -> Calendar.strftime(date, "%a %-d %b")
    end
  end

  # Each message with the day hairline before it, when its day differs from
  # the previous one; the first day is the `p.day` above the list.
  defp day_rows(messages) do
    {rows, _day} =
      Enum.map_reduce(messages, nil, fn message, previous ->
        day = DateTime.to_date(message.inserted_at)
        {{message, previous && previous != day && day_label(day)}, day}
      end)

    rows
  end

  defp first_day([message | _]), do: message.inserted_at |> DateTime.to_date() |> day_label()
  defp first_day([]), do: "Today"

  defp meta(message) do
    refs = message.read_refs || []

    read =
      case refs do
        [] ->
          nil

        _ ->
          extra = length(refs) - 3

          "read " <>
            Enum.join(Enum.take(refs, 3), ", ") <> if(extra > 0, do: " +#{extra}", else: "")
      end

    [
      "chat turn",
      duration(message.duration_ms),
      message.cost_usd && usd(message.cost_usd),
      read
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp duration(nil), do: nil
  defp duration(ms) when ms < 60_000, do: "#{div(ms, 1000)} s"
  defp duration(ms), do: "#{div(ms, 60_000)} min"

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  # Advanced: "N runs · $X · N to close", leaving out what is not known and the
  # count the next word already says.
  defp ticket_extra(ticket, next) do
    to_close =
      if is_integer(ticket.to_close) and ticket.to_close > 0 and
           next != "#{ticket.to_close} to close",
         do: "#{ticket.to_close} to close"

    [plural(ticket.runs, "run"), cost(ticket.cost), to_close]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp cost(nil), do: nil

  defp cost(%Decimal{} = amount),
    do: if(Decimal.eq?(amount, 0), do: "$0", else: usd(amount))

  # Parts.usd/1 rounds to cents: a cost under half a cent reads "<$0.01", not "$0.00".
  defp usd(amount) do
    if Decimal.gt?(amount, 0) and Decimal.lt?(amount, @half_cent),
      do: "<$0.01",
      else: Parts.usd(amount)
  end

  defp priority_bars(:critical), do: 4
  defp priority_bars(:high), do: 3
  defp priority_bars(:medium), do: 2
  defp priority_bars(_priority), do: 1

  defp ticket_glyph("reading"), do: :working
  defp ticket_glyph("replied"), do: :done
  defp ticket_glyph("failed"), do: :stopped
  defp ticket_glyph(_pending), do: :idle

  ## ── Components ─────────────────────────────────────────────────

  attr :agent, :map, required: true
  attr :live, :boolean, default: false, doc: "a task run is running: the ring breathes"
  attr :runtime_label, :string, default: nil, doc: "Advanced: how it runs"
  attr :model, :string, default: nil, doc: "Advanced: the model"
  attr :flash, :map, default: %{}
  slot :seg, required: true, doc: "the agent page's segments (`nav.seg.rseg`), Chat first"

  @doc """
  The room header (R-B46): the tile with its presence ring, the name, who can
  read it, the status word (" · agent runs are off" while they are), Advanced's
  runtime and model, the flash line, then the segments.
  """
  def room_head(assigns) do
    {_kind, word} = Parts.status(assigns.agent, assigns.live)

    assigns =
      assign(assigns,
        word: word,
        runs_off?: not Chat.runs_enabled?(),
        runtime:
          [assigns.runtime_label, assigns.model]
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join(" · ")
      )

    ~H"""
    <header class="rhd">
      <Rooms.tav name={@agent.name} size={:xl} ring live={@live} />
      <div class="rhd-t">
        <div class="rn-w">
          <h1 class="rn">{@agent.name}</h1>
          <span class="prv"><.r3_icon name="i-lock" class="ico" />Only you and {@agent.name}</span>
        </div>
        <p class="rs" phx-no-format>{@word}<span :if={@runs_off?}> · agent runs are off</span><span :if={@runtime != ""} class="ui-advanced-only"> · <span class="mono">{@runtime}</span></span></p>
        <.flash_line flash={@flash} />
      </div>
      {render_slot(@seg)}
    </header>
    """
  end

  attr :agent, :map, required: true
  attr :messages, :list, required: true
  attr :more?, :boolean, default: false
  attr :why, :any, default: {nil, []}, doc: "{message id, Why? lines} of the one held message"
  attr :refs, :map, default: %{}
  attr :menu, :map, default: nil
  attr :notice, :map, default: nil
  attr :desk, :map, required: true
  attr :writable, :boolean, default: false
  attr :company_id, :string, required: true
  attr :user_id, :string, required: true

  @doc """
  The room's body: the narrow records line, the conversation (`#conv`) with
  its composer at the foot, the Desk, and the room notice.
  """
  def room(assigns) do
    {why_id, why_lines} = assigns.why
    scope = scope(assigns.agent)

    assigns =
      assign(assigns,
        rows: day_rows(assigns.messages),
        first_day: first_day(assigns.messages),
        why_id: why_id,
        why_lines: why_lines,
        scope: scope,
        draft_key: Rooms.draft_key(assigns.company_id, assigns.user_id, scope),
        compose?: assigns.writable and not gone?(assigns.agent)
      )

    ~H"""
    <.records_line variant={:line} today={@desk.today} />
    <div class="room">
      <section
        id="conv"
        class={["conv", @messages == [] && "is-empty"]}
        aria-label={"Private chat with #{@agent.name}"}
        phx-hook="RoomScroll"
      >
        <button :if={@more?} type="button" class="pl" phx-click="chat_older">
          Earlier messages
        </button>
        <p class="day"><span>{@first_day}</span></p>
        <p class="empty">No messages yet</p>
        <ol class="cl" id="cl">
          <%= for {message, day} <- @rows do %>
            <li :if={day} class="day"><span>{day}</span></li>
            <.mine
              :if={message.role == "user"}
              message={message}
              agent={@agent}
              writable={@writable}
              why={if message.id == @why_id, do: @why_lines, else: []}
            />
            <.reply
              :if={message.role == "agent"}
              message={message}
              agent={@agent}
              writable={@writable}
              refs={@refs}
              menu={@menu}
              desk={@desk}
            />
          <% end %>
        </ol>
        <Rooms.scoped_composer
          :if={@compose?}
          id="cmp-chat"
          scope={@scope}
          draft_key={@draft_key}
          event="chat_send"
          badge={%{kind: :agent, name: @agent.name}}
          placeholder={"Message #{@agent.name}"}
          label={"Message #{@agent.name} (only you and #{@agent.name} see this)"}
          verb="Send"
          hint={"Only you and #{@agent.name}"}
          lock
          shortcut
        />
        <p :if={!@compose?} class="cmp-h">
          <.r3_icon name="i-lock" class="ico" /><span>Only you and {@agent.name} · view only</span>
        </p>
      </section>
      <.desk agent={@agent} desk={@desk} />
    </div>
    <div class={["tst", @notice && "is-on"]} role="status" hidden={!@notice}>
      <span :if={@notice}>{@notice.text} ·</span>
      <.link :if={@notice} class="lnk" navigate={@notice.href}>Open</.link>
    </div>
    """
  end

  attr :message, :map, required: true
  attr :agent, :map, required: true
  attr :writable, :boolean, default: false
  attr :why, :list, default: []

  # Your message: the bubble and its delivery ticket; the one Why? well under it.
  defp mine(assigns) do
    ~H"""
    <li class="me" id={"chat-#{@message.id}"}>
      <p class="bub">{@message.body}</p>
      <.delivery_ticket message={@message} agent={@agent} writable={@writable} why={@why} />
      <Rooms.why_well id="why-c" lines={@why} />
    </li>
    """
  end

  attr :message, :map, required: true
  attr :agent, :map, required: true
  attr :writable, :boolean, default: false
  attr :why, :list, default: [], doc: "the Why? lines when this is the one held message"

  @doc """
  The delivery ticket (S2): the message's state from real events (§B.4.8),
  its one Why? and, while it still waits, Withdraw (writers only).
  """
  def delivery_ticket(assigns) do
    assigns =
      assign(assigns,
        glyph: ticket_glyph(assigns.message.status),
        reason: Chat.reason_text(assigns.message, assigns.agent.name)
      )

    ~H"""
    <div class="dt">
      <.status_glyph kind={@glyph} />
      <span :if={@message.status == "waiting"} phx-no-format><span class="mono">{hhmm(@message.inserted_at)}</span> · Waiting · {@reason}</span>
      <span :if={@message.status == "queued"} phx-no-format><span class="mono">{hhmm(@message.inserted_at)}</span> · Queued · {@reason}</span>
      <span :if={@message.status == "reading"}>Reading</span>
      <span :if={@message.status == "replied"} phx-no-format>Replied <span class="mono">{hhmm(@message.answered_at || @message.updated_at)}</span></span>
      <span :if={@message.status == "failed"} phx-no-format>Couldn't reply · {@reason}<span :if={@message.reason} class="mono ui-advanced-only"> · {@message.reason}</span></span>
      <Rooms.why_button controls="why-c" lines={@why} variant={:ticket} />
      <Rooms.inline_confirm
        :if={@writable and @message.status in ~w(waiting queued)}
        id={"wd-#{@message.id}"}
        label="Withdraw"
        question="Withdraw?"
        confirm={JS.push("chat_withdraw", value: %{id: @message.id}) |> JS.focus(to: "#cmp-chat-i")}
        trigger_class="dt-b"
      />
    </div>
    """
  end

  attr :message, :map, required: true
  attr :agent, :map, required: true
  attr :writable, :boolean, default: false
  attr :refs, :map, default: %{}
  attr :menu, :map, default: nil
  attr :desk, :map, default: nil

  # The agent's reply: its tile, the author line with "…" (writers), the text
  # with mention chips, Advanced's meta line and, when open, its menu.
  defp reply(assigns) do
    assigns =
      assign(assigns,
        open?: assigns.menu != nil and assigns.menu.id == assigns.message.id,
        parts: reply_parts(assigns.message.body, assigns.refs)
      )

    ~H"""
    <li class="ag" id={"chat-#{@message.id}"}>
      <Rooms.tav name={@agent.name} />
      <div class="ag-b">
        <p class="ah">
          <b>{@agent.name}</b>
          <button
            :if={@writable}
            type="button"
            id={"mkb-#{@message.id}"}
            class="ib kebab mkb"
            aria-haspopup="menu"
            aria-expanded={to_string(@open?)}
            aria-controls={@open? && "chat-pop"}
            aria-label="Message actions"
            phx-click="chat_menu"
            phx-value-id={@message.id}
            phx-value-step={if @open?, do: "close", else: "menu"}
          >
            <.r3_icon name="i-more" class="ico" />
          </button>
        </p>
        <div class="reply-t">
          <p :for={paragraph <- @parts} phx-no-format><.part :for={part <- paragraph} part={part} /></p>
        </div>
        <p class="mono meta2 ui-advanced-only">{meta(@message)}</p>
        <.message_menu
          :if={@open?}
          message={@message}
          agent={@agent}
          menu={@menu}
          candidates={post_candidates(@message, @refs, @desk)}
        />
      </div>
    </li>
    """
  end

  attr :part, :any, required: true

  defp part(%{part: {:text, text}} = assigns) do
    assigns = assign(assigns, :text, text)
    ~H"{@text}"
  end

  defp part(%{part: :br} = assigns), do: ~H"<br />"

  defp part(%{part: {:chip, ref}} = assigns) do
    assigns = assign(assigns, :ref, ref)
    ~H"<.mention_chip ref={@ref} />"
  end

  attr :ref, :map, required: true, doc: "%{id, identifier, status} of a company task"

  @doc """
  A mention chip: the task's mono ID and stage glyph, opening the task
  (`a.mch`); phones read the same reference as plain mono text (`span.mch-p`).
  Its focus or hover lights the Desk's ticket (rooms.js).
  """
  def mention_chip(assigns) do
    assigns = assign(assigns, :word, Rooms.stage(assigns.ref.status).word)

    ~H"""
    <.link
      navigate={"/issues/#{@ref.id}"}
      class="mch"
      data-t={@ref.identifier}
      aria-label={"#{@ref.identifier}, #{@word}"}
      phx-no-format
    >{@ref.identifier}<Rooms.stage_glyph status={@ref.status} /></.link><span
      class="mch-p mono"
      phx-no-format
    >{@ref.identifier}<Rooms.stage_glyph status={@ref.status} /></span>
    """
  end

  attr :message, :map, required: true
  attr :agent, :map, required: true
  attr :menu, :map, required: true
  attr :candidates, :list, default: []

  # The message menu (S5, server-opened): its two bridges, each with an explicit
  # preview and verb (Post on <ID>, Create), which is the confirm (D7).
  defp message_menu(assigns) do
    candidates = assigns.candidates

    step =
      if assigns.menu.step == "post" and candidates == [], do: "menu", else: assigns.menu.step

    assigns =
      assign(assigns,
        step: step,
        picked: Enum.find(candidates, List.first(candidates), &(&1.id == assigns.menu.issue_id)),
        close:
          JS.push("chat_menu", value: %{step: "close"})
          |> JS.focus(to: "#mkb-#{assigns.message.id}")
      )

    ~H"""
    <Rooms.pop
      id="chat-pop"
      label="Message actions"
      role={if @step == "menu", do: "menu", else: "dialog"}
      align={:end}
      open
      on_close={@close}
    >
      <%= case @step do %>
        <% "menu" -> %>
          <button
            :if={@candidates != []}
            type="button"
            class="po"
            role="menuitem"
            phx-click="chat_menu"
            phx-value-id={@message.id}
            phx-value-step="post"
          >
            <.r3_icon name="i-chat" class="ico" />Post on task
          </button>
          <button
            type="button"
            class="po"
            role="menuitem"
            phx-click="chat_menu"
            phx-value-id={@message.id}
            phx-value-step="new"
          >
            <.r3_icon name="i-plus" class="ico" />New task
          </button>
        <% "post" -> %>
          <form
            class="pp"
            id="chat-post"
            phx-submit="chat_post_on_task"
            phx-mounted={JS.focus_first()}
          >
            <p class="pp-h">Post on task</p>
            <div class="pp-t" role="group" aria-label="Task">
              <button
                :for={candidate <- @candidates}
                type="button"
                class="pp-c mono"
                aria-pressed={to_string(candidate.id == @picked.id)}
                phx-click="chat_menu"
                phx-value-id={@message.id}
                phx-value-step="post"
                phx-value-issue={candidate.id}
              >
                {candidate.identifier}
              </button>
            </div>
            <blockquote class="pp-q">
              <span class="mono">From your chat with {@agent.name}</span>{@message.body}
            </blockquote>
            <p class="pp-n">Shared on {@picked.identifier} · everyone on it sees this</p>
            <p :if={@menu.error} class="pop-err" role="alert">{@menu.error}</p>
            <input type="hidden" name="message_id" value={@message.id} />
            <input type="hidden" name="issue_id" value={@picked.id} />
            <div class="pp-f">
              <button type="button" class="pl" phx-click={@close}>Cancel</button>
              <button type="submit" class="pl fill">Post on {@picked.identifier}</button>
            </div>
          </form>
        <% "new" -> %>
          <form class="pp" id="chat-new" phx-submit="chat_new_task" phx-mounted={JS.focus_first()}>
            <p class="pp-h">New task</p>
            <input
              type="text"
              name="title"
              aria-label="Task title"
              placeholder="Title"
              maxlength="255"
              autocomplete="off"
              value={@menu.title || Chat.new_task_title(@message.body)}
            />
            <p class="pp-o">
              <Rooms.tav name={@agent.name} size={:sm} />Owner <b>{@agent.name}</b>
            </p>
            <p :if={@menu.error} class="pop-err" role="alert">{@menu.error}</p>
            <input type="hidden" name="message_id" value={@message.id} />
            <div class="pp-f">
              <button type="button" class="pl" phx-click={@close}>Cancel</button>
              <button type="submit" class="pl fill">Create</button>
            </div>
          </form>
      <% end %>
    </Rooms.pop>
    """
  end

  attr :agent, :map, required: true
  attr :desk, :map, required: true

  # The Desk (S3 records line, S4 tickets): the agent's work from records, never messages.
  defp desk(assigns) do
    ~H"""
    <aside class="desk" id="desk" aria-label={"#{@agent.name}'s desk"}>
      <.records_line variant={:desk} today={@desk.today} />
      <ul :if={@desk.tickets != []} class="tix">
        <li :for={ticket <- @desk.tickets}><.desk_ticket ticket={ticket} agent={@agent} /></li>
      </ul>
      <.link :if={@desk.more > 0} class="dk-more" navigate={"/issues?assignee_id=#{@agent.id}"}>
        All {@desk.today.open} tasks ›
      </.link>
    </aside>
    """
  end

  attr :ticket, :map, required: true, doc: "a `Cympho.Chat.Records.desk/3` ticket"
  attr :agent, :map, required: true

  # A Desk ticket: `Rooms.task_ref/1`'s stub and body, with the "N for you"
  # chip in the stub beside the stage, so the next line keeps the ticket's
  # factual next word (R-B20 rules 2-9) as in the approved mockup (VR 12).
  defp desk_ticket(assigns) do
    ticket = assigns.ticket
    next = Records.next_word(%{ticket | for_you: 0}, assigns.agent)

    assigns =
      assign(assigns,
        stage: Rooms.stage(ticket.status),
        next: next,
        extra: ticket_extra(ticket, next)
      )

    ~H"""
    <.link navigate={"/issues/#{@ticket.id}"} class="tkt" data-t={@ticket.identifier}>
      <span class="tk-s">
        <span class="tk-id mono">{@ticket.identifier}</span>
        <span class="tk-st">
          <span :if={@ticket.for_you > 0} class="fy">{@ticket.for_you} for you</span>
          <Rooms.stage_glyph status={@ticket.status} />{@stage.word}
        </span>
      </span>
      <span class="tk-b">
        <span class="tk-t">{@ticket.title}</span>
        <span :if={@next == :priority && @ticket.priority} class="tk-n">
          <span class="pri" aria-hidden="true"><i
              :for={n <- 1..4}
              class={n <= priority_bars(@ticket.priority) && "on"}
            ></i></span>{@ticket.priority |> to_string() |> String.capitalize()}
        </span>
        <span :if={is_binary(@next)} class="tk-n">{@next}</span>
        <span class="tk-x mono ui-advanced-only">{@extra}</span>
      </span>
    </.link>
    """
  end

  attr :variant, :atom, required: true, values: [:desk, :line]
  attr :today, :map, required: true, doc: "`Cympho.Chat.Records.today/2`"

  @doc """
  The records line (S3): Cympho's own counts, apart from the agent's voice.
  `:desk` is the Desk's header and counts (Advanced adds the task runs);
  `:line` is the one-line button that opens the Desk in place at ≤1180 px.
  """
  def records_line(%{variant: :desk} = assigns) do
    ~H"""
    <header class="dk-h">
      <h2 class="ey">Today</h2>
      <span class="src mono">From records</span>
    </header>
    <p class="rec">
      <span><b class="mono">{@today.done}</b> done</span>
      <span><b class="mono">{@today.in_progress}</b> in progress</span>
      <span><b class="mono">{@today.to_do}</b> to do</span>
    </p>
    <p class="rec-x mono ui-advanced-only">{plural(@today.runs, "task run")} today</p>
    """
  end

  def records_line(%{variant: :line} = assigns) do
    ~H"""
    <button
      type="button"
      class="dline nar"
      aria-controls="desk"
      aria-expanded="false"
      phx-click={
        JS.toggle_class("is-open", to: "#desk")
        |> JS.toggle_attribute({"aria-expanded", "true", "false"})
      }
    >
      <span phx-no-format><span class="mono dl-s">From records</span> · <span class="mono">{@today.done}</span> done today · <span class="mono">{@today.open}</span> open</span>
      <.r3_icon name="i-chev-down" class="ico s16 dl-c" />
    </button>
    """
  end
end
