defmodule CymphoWeb.IssueLive.Sheet do
  @moduledoc """
  The task sheet's view model (Rooms build spec, Part A §5.3 and R-A74).

  `view/1` reads the `IssueLive.Show` assigns, including what
  `Show.TaskState.derive/1` assigned at event time (`gates`, `close_blockers`,
  `active_counts`, `company_active?`, `preflight`, `child_items`, `facts`,
  `stale_confirm_ids`; optional `active_refs`, `%{agent_id => [identifier]}`,
  names the tasks holding an agent's slots), and returns the one map `v` that
  `Sheet.Document`, `Sheet.Decision` and `Sheet.Inspector` render: the decision card, the
  execution plate and its Why? lines, the brief, results, sub-tasks, the
  folded thread, the composer, the inspector rows and the "…" menu.

  Pure: no database access (R-A31). Viewers get every fact and no write
  control: every editor, form and server-opened pop is closed for them
  whatever the assigns say (R-A71).
  """

  import CymphoWeb.Format, only: [money: 1]

  alias Cympho.Adapters.Error, as: AdapterError
  alias Cympho.Agents.Agent
  alias Cympho.{DeliveryBriefReadiness, IssueBriefReadiness, Issues, RuntimeOperations}
  alias Cympho.Issues.{Issue, StateMachine}
  alias CymphoWeb.Components.Rooms
  alias CymphoWeb.IssueLive.Sheet.Facts
  alias CymphoWeb.IssueLive.Show.Helpers

  # The problems OwnerAttention ranks above a question on the same task.
  @outranks_questions [:agent_paused, :failed_run]
  @problem_kinds [:agent_paused, :failed_run, :stuck_issue, :human_action]
  @failed ~w(failed timed_out)
  @active ~w(running pending queued)
  @closed [:done, :cancelled]
  @open_work [:todo, :in_progress, :in_review]
  @runs_shown 5
  @visible_messages 3
  # Fixes the owner can make in both modes; the first one is the review's primary (R-A20).
  @both_mode_fixes [:brief, :result, :pr, :update, :check]
  @work_modes [{"standard", "Start work"}, {"planning", "Plan first"}, {"ask", "Ask me first"}]
  @result_kinds [
    {"Document", "document"},
    {"Link", "url"},
    {"Code change", "code_change"},
    {"File", "artifact"},
    {"Other", "other"}
  ]

  @doc """
  The sheet's view of the task. Top-level keys (R-A74, no others): `id`,
  `writable?`, `admin?`, `kind`, `owner`, `stage`, `eyebrow`, `title`,
  `editing_title?`, `plate`, `card`, `others`, `start`, `brief`, `results`,
  `todos`, `subtasks`, `swarm?`, `thread`, `composer`, `inspector`, `menu`,
  `prow`.
  """
  @spec view(map()) :: map()
  def view(assigns) do
    ctx = context(assigns)
    base = base_kind(ctx)
    {kind, interaction} = decision(ctx, base)
    ctx = Map.merge(ctx, %{base: base, kind: kind, interaction: interaction})
    card = card(kind, ctx)
    ctx = Map.put(ctx, :rows, (card && Map.get(card, :rows)) || [])
    start = start(ctx)

    %{
      id: ctx.id,
      writable?: ctx.writable?,
      admin?: ctx.admin?,
      kind: kind,
      owner: ctx.owner,
      stage: ctx.stage,
      eyebrow: eyebrow(ctx),
      title: ctx.issue.title,
      editing_title?: ctx.writable? and assigns[:editing] == "title",
      plate: Map.put(plate(ctx), :tail, start),
      card: card,
      others: others(ctx),
      start: start,
      brief: brief(ctx),
      results: results(ctx),
      todos: todos(ctx),
      subtasks: subtasks(ctx),
      swarm?: swarm?(ctx.issue),
      thread: thread(ctx, card),
      composer: composer(ctx),
      inspector: inspector(ctx),
      menu: menu(ctx),
      prow: prow(ctx)
    }
  end

  ## ── Context ────────────────────────────────────────────────────

  defp context(assigns) do
    issue = assigns.issue
    agents = Map.new(assigns[:all_agents] || [], &{&1.id, &1})
    runs = assigns[:runs] || []
    owner = owner(issue, agents, assigns)

    %{
      assigns: assigns,
      issue: issue,
      id: issue.identifier || "##{issue.issue_number}",
      writable?: assigns[:company_writable] == true,
      admin?: assigns[:company_admin] == true,
      agents: agents,
      runs: runs,
      total: run_total(assigns, runs),
      item: assigns[:task_item],
      gates: assigns[:gates] || %{},
      pending: Enum.filter(assigns[:interactions] || [], &(&1.status == :pending)),
      owner: owner,
      a: owner.name || "The agent",
      live: Enum.find(runs, &(&1.status == "running")),
      runs_on?: assigns[:orchestrator_enabled?] == true,
      stage: Rooms.stage(issue.status)
    }
  end

  defp run_total(assigns, runs) do
    case assigns[:run_history] do
      %{total: total} when is_integer(total) -> max(total, length(runs))
      _ -> length(runs)
    end
  end

  defp owner(issue, agents, assigns) do
    agent = Map.get(agents, issue.assignee_id) || assignee(issue)

    cond do
      agent ->
        %{
          type: :agent,
          agent: agent,
          name: agent.name,
          initials: Rooms.initials(agent.name),
          previous: nil
        }

      issue.assignee_user_id ->
        name =
          user_name(issue.assignee_user_id, assigns) || loaded_name(issue.assignee_user) ||
            "Someone"

        %{type: :user, agent: nil, name: name, initials: Rooms.initials(name), previous: nil}

      true ->
        previous = Map.get(agents, assigns[:previous_assignee_id])

        %{
          type: :none,
          agent: nil,
          name: nil,
          initials: nil,
          previous: previous && previous.name
        }
    end
  end

  defp assignee(%{assignee_id: id, assignee: %{id: id} = agent}) when is_binary(id), do: agent
  defp assignee(_issue), do: nil

  ## ── Which card (§A.4.1, R-A56) ────────────────────────────────

  defp base_kind(%{issue: %{status: :cancelled}}), do: :cancelled
  defp base_kind(%{issue: %{status: :done}}), do: nil

  defp base_kind(ctx) do
    item_kind = ctx.item && Map.get(ctx.item, :kind)
    blocked? = ctx.issue.status == :blocked

    cond do
      blocked? and item_kind in @outranks_questions -> :retry
      ctx.pending != [] -> :interaction
      item_kind == :review_queue -> :review
      signoff?(ctx.gates) -> :signoff
      blocked? and item_kind in @problem_kinds -> :retry
      true -> nil
    end
  end

  defp signoff?(gates) do
    gates
    |> Map.get(:actions, [])
    |> List.wrap()
    |> Enum.any?(&(Map.get(&1, :event) == "accept_owner_verification"))
  end

  # A still-pending selected request wins over the retry rank, for display
  # only; otherwise the oldest pending request takes rule 4.
  defp decision(%{issue: %{status: status}}, base) when status in @closed, do: {base, nil}

  defp decision(ctx, base) do
    selected = ctx.assigns[:selected_interaction_id]

    case {Enum.find(ctx.pending, &(&1.id == selected)), base} do
      {%{} = interaction, _base} -> {interaction_kind(interaction), interaction}
      {nil, :interaction} -> {interaction_kind(hd(ctx.pending)), hd(ctx.pending)}
      {nil, kind} -> {kind, nil}
    end
  end

  defp interaction_kind(%{kind: :ask_user_questions}), do: :question
  defp interaction_kind(%{kind: :request_confirmation}), do: :confirm
  defp interaction_kind(%{kind: :suggest_tasks}), do: :tasks

  ## ── Decision cards (§A.4.4) ───────────────────────────────────

  defp card(nil, _ctx), do: nil

  defp card(:question, ctx) do
    interaction = ctx.interaction
    asker = asker_name(ctx, interaction)
    steps = steps(interaction)

    source =
      case run_before(ctx, interaction) do
        {run, n} -> [{:text, "from run #{n}" <> minutes_suffix(run)}]
        nil -> nil
      end

    ctx
    |> base_card(:question, :send, "#{asker} asks", hd(steps).q)
    |> Map.merge(%{
      interaction_id: interaction.id,
      asker: asker,
      steps: steps,
      source: source
    })
  end

  defp card(:confirm, ctx) do
    interaction = ctx.interaction
    payload = interaction.payload || %{}
    asker = asker_name(ctx, interaction)
    message = present(payload["message"]) || "Please confirm."
    stale? = MapSet.member?(ctx.assigns[:stale_confirm_ids] || MapSet.new(), interaction.id)
    doc = pinned_doc(ctx, payload)

    ctx
    |> base_card(
      :confirm,
      if(stale?, do: nil, else: :confirm),
      "#{asker} asks you to confirm",
      message
    )
    |> Map.merge(%{
      interaction_id: interaction.id,
      asker: asker,
      message: message,
      details: present(payload["details"]),
      doc: doc,
      stale?: stale?,
      primary_label: if(doc, do: "Approve plan", else: "Confirm")
    })
  end

  defp card(:tasks, ctx) do
    interaction = ctx.interaction
    payload = interaction.payload || %{}

    tasks =
      payload
      |> Map.get("tasks", [])
      |> List.wrap()
      |> Enum.map(&%{title: task_title(&1), marked?: is_map(&1) and &1["accepted"] == true})

    eyebrow = "#{asker_name(ctx, interaction)} proposes #{count(length(tasks), "task")}"

    ctx
    |> base_card(:tasks, :accept_tasks, eyebrow, present(payload["message"]))
    |> Map.merge(%{interaction_id: interaction.id, tasks: tasks})
  end

  defp card(:review, ctx) do
    rows = Enum.map(ctx.assigns[:close_blockers] || [], &review_row(&1, ctx))
    changes = if ctx.writable?, do: review_changes(ctx.assigns[:review_changes])
    n = length(rows)

    primary =
      cond do
        changes != nil or Enum.any?(rows, & &1.open?) -> :submit_form
        row = Enum.find(rows, &(&1.fix in @both_mode_fixes)) -> {:fix, row.key}
        rows == [] -> :accept
        true -> :request_changes
      end

    heading =
      case n do
        0 -> "Ready to close"
        1 -> "1 fix before closing"
        n -> "#{n} fixes before closing"
      end

    ctx
    |> base_card(:review, primary, "Ready for your review", heading)
    |> Map.merge(%{
      at: clock(ctx.item && Map.get(ctx.item, :inserted_at)),
      note: agent_note(ctx),
      rows: rows,
      left: n,
      changes: changes
    })
  end

  defp card(:signoff, ctx) do
    ctx
    |> base_card(:signoff, :accept, "#{ctx.a} sent you an update", "Accept and close #{ctx.id}?")
    |> Map.put(:note, agent_note(ctx))
  end

  defp card(:retry, ctx) do
    %{options: options, choice: choice} = retry_options(ctx)
    none? = options == []
    none_enabled? = not none? and Enum.all?(options, & &1.disabled?)

    ctx
    |> base_card(
      :retry,
      if(none? or none_enabled?, do: :team, else: :assign),
      retry_facts(ctx).lead,
      if(none?, do: "Nobody can take it", else: "Who should retry #{ctx.id}?")
    )
    |> Map.merge(%{
      options: options,
      choice: choice,
      none?: none?,
      none_enabled?: none_enabled?
    })
  end

  defp card(:cancelled, ctx) do
    at = ctx.issue.cancelled_at || ctx.issue.updated_at

    ctx
    |> base_card(:cancelled, :reopen, "Cancelled · #{day(at)}", nil)
    |> Map.put(:last_note, last_note(ctx, at))
  end

  # Viewers see the card's content with no primary (R-A23, R-A72).
  defp base_card(ctx, kind, primary, eyebrow, heading) do
    %{
      kind: kind,
      primary: if(ctx.writable?, do: primary),
      eyebrow: eyebrow,
      heading: heading,
      at: nil
    }
  end

  defp review_changes(%{} = changes),
    do: %{reason: Map.get(changes, :reason), error: Map.get(changes, :error)}

  defp review_changes(_changes), do: nil

  # One step per question; a question without options is free text, and an
  # ask with no usable question is one free-text step (R-A62).
  defp steps(interaction) do
    case questions(interaction) do
      [] ->
        message = present((interaction.payload || %{})["message"])
        [%{q: message || "Your answer", options: [], free?: true}]

      questions ->
        Enum.map(questions, &Map.put(&1, :free?, &1.options == []))
    end
  end

  defp questions(interaction) do
    (interaction.payload || %{})
    |> Map.get("questions", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"question" => q} = question when is_binary(q) ->
        case String.trim(q) do
          "" -> []
          q -> [%{q: q, options: answer_options(question["options"])}]
        end

      _question ->
        []
    end)
  end

  # The options OwnerAttention vets: 2–4 non-blank strings of at most 120.
  defp answer_options(options) when is_list(options) and length(options) in 2..4 do
    if Enum.all?(
         options,
         &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= 120)
       ),
       do: Enum.map(options, &String.trim/1),
       else: []
  end

  defp answer_options(_options), do: []

  defp pinned_doc(ctx, payload) do
    id = payload["target_document_id"]

    case id && Enum.find(ctx.assigns[:documents] || [], &(&1.id == id)) do
      nil ->
        nil

      doc ->
        %{
          title: doc.title,
          html: CymphoWeb.Markdown.to_html(doc.body),
          revision: payload["target_revision_number"]
        }
    end
  end

  defp task_title(%{"title" => title}) when is_binary(title), do: title
  defp task_title(_task), do: "Untitled task"

  ## ── Fix rows (R-A19, R-A60, R-A73) ────────────────────────────

  defp review_row(blocker, ctx) do
    Map.merge(
      %{key: blocker.key, phrase: blocker.label, fix: nil, ask: nil, open?: false, prompt: nil},
      row_for(blocker.key, blocker, ctx)
    )
  end

  defp row_for(:owner_request, _blocker, ctx),
    do: %{phrase: "Brief is empty", fix: :brief, open?: editing_description?(ctx)}

  defp row_for(:work_product, _blocker, ctx) do
    %{
      phrase: "No result attached",
      fix: :result,
      open?: ctx.writable? and ctx.assigns[:show_work_product_form] == true,
      ask: gate_ask(ctx, :work_product, fn _agent -> "Request result on task" end)
    }
  end

  defp row_for(:code_reference, blocker, ctx) do
    if Map.get(blocker, :label) == "PR quality" or pr_href(ctx.issue) != nil do
      %{
        phrase: "Pull request needs fixes",
        fix: :check,
        prompt: truncate(Map.get(blocker, :prompt), 160),
        ask: contract_ask(ctx, "pr_quality", &"Ask #{&1} to fix")
      }
    else
      %{
        phrase: "No pull request linked",
        fix: :pr,
        open?: ctx.writable? and ctx.assigns[:show_pr_form] == true
      }
    end
  end

  defp row_for(key, _blocker, _ctx) when key in [:owner_summary, :ceo_owner_update],
    do: %{phrase: "No update for you yet", fix: :update}

  defp row_for(:child_work, blocker, ctx) do
    phrase =
      case open_children(ctx) do
        0 -> blocker.label
        1 -> "1 sub-task still open"
        n -> "#{n} sub-tasks still open"
      end

    %{phrase: phrase, fix: if(queue_runnable?(ctx), do: :queue)}
  end

  defp row_for(:blocked_by_active_issues, _blocker, _ctx),
    do: %{phrase: "Blocking tasks still open"}

  defp row_for(key, _blocker, ctx), do: %{ask: gate_ask(ctx, key, &"Ask #{&1} on task")}

  defp editing_description?(ctx),
    do: ctx.writable? and ctx.assigns[:editing] == "description"

  defp open_children(ctx) do
    children =
      case ctx.assigns[:child_issues] do
        [_ | _] = children ->
          children

        _ ->
          for %{depth: 0, issue: child} <- ctx.assigns[:child_tree] || [], do: child
      end

    Enum.count(children, &(&1.status not in @closed))
  end

  defp queue_runnable?(ctx) do
    ctx.gates
    |> Map.get(:actions, [])
    |> List.wrap()
    |> Enum.any?(
      &(Map.get(&1, :action) == "queue_child_dispatch" and Map.get(&1, :enabled?, true))
    )
  end

  # The review nudge that asks an agent for a missing gate (queue_review_nudge).
  defp gate_ask(%{writable?: false}, _key, _label), do: nil

  defp gate_ask(ctx, key, label) do
    nudge =
      Enum.find(nudges(ctx), fn n ->
        is_nil(Map.get(n, :contract_key)) and Map.get(n, :enabled?) == true and
          key in List.wrap(Map.get(n, :blocker_keys, Map.get(n, :blocker_key)))
      end)

    nudge &&
      %{
        key: nudge.key,
        label: label.(Map.get(nudge, :agent_name) || "the agent"),
        event: "queue_review_nudge"
      }
  end

  # The contract nudge for one contract key (queue_contract_nudge).
  defp contract_ask(%{writable?: false}, _contract, _label), do: nil

  defp contract_ask(ctx, contract, label) do
    case contract_nudge(ctx, contract) do
      %{enabled?: true} = nudge ->
        %{
          key: contract,
          label: label.(Map.get(nudge, :agent_name) || "the agent"),
          event: "queue_contract_nudge"
        }

      _ ->
        nil
    end
  end

  defp contract_nudge(ctx, contract),
    do: Enum.find(nudges(ctx), &(to_string(Map.get(&1, :contract_key)) == contract))

  defp nudges(ctx), do: ctx.gates |> Map.get(:nudges, []) |> List.wrap()

  ## ── Other requests (R-A56) ────────────────────────────────────

  defp others(%{kind: kind}) when kind in [nil, :cancelled], do: []

  defp others(ctx) do
    shown = ctx.interaction && ctx.interaction.id

    retry =
      if ctx.base == :retry and ctx.kind != :retry,
        do: [%{id: "", word: "Retry", summary: "Who should retry #{ctx.id}?", at: nil}],
        else: []

    retry ++
      (ctx.pending
       |> Enum.reject(&(&1.id == shown))
       |> Enum.map(fn interaction ->
         %{
           id: interaction.id,
           word: request_word(interaction.kind),
           summary: truncate(request_summary(interaction), 80),
           at: clock(interaction.inserted_at)
         }
       end))
  end

  defp request_word(:ask_user_questions), do: "Question"
  defp request_word(:request_confirmation), do: "Plan"
  defp request_word(:suggest_tasks), do: "Proposed tasks"

  # The first question, else the request's message.
  defp request_summary(interaction) do
    case {interaction.kind, questions(interaction)} do
      {:ask_user_questions, [%{q: q} | _]} ->
        q

      {kind, _none} ->
        present((interaction.payload || %{})["message"]) || request_word(kind)
    end
  end

  ## ── Execution plate (§A.4.2, R-A57) ───────────────────────────

  defp plate(ctx) do
    %{issue: issue, owner: owner, a: a} = ctx
    queued = ctx.runs_on? && Enum.find(ctx.runs, &(&1.status in ~w(pending queued)))

    cond do
      issue.status == :cancelled ->
        owner_plate(ctx, "Cancelled", [{:text, day(issue.cancelled_at || issue.updated_at)}])

      issue.status == :done ->
        owner_plate(ctx, "Done", [{:text, day(issue.completed_at || issue.updated_at)}])

      ctx.live ->
        live_plate(ctx)

      Issues.issue_runtime_paused?(issue) ->
        %{owner_plate(ctx, "Paused", [{:text, "no new runs"}]) | tile: :pause}

      ctx.kind in [:question, :confirm, :tasks] ->
        asker_plate(ctx)

      ctx.kind == :review ->
        owner_plate(ctx, "#{a} finished", mono(clock(Map.get(ctx.item, :inserted_at))))

      ctx.kind == :signoff ->
        at = newest_agent_comment(ctx) && newest_agent_comment(ctx).inserted_at
        owner_plate(ctx, "#{a} sent an update", mono(clock(at)))

      ctx.kind == :retry ->
        retry_plate(ctx)

      issue.status == :blocked ->
        blocked_plate(ctx)

      owner.type == :none ->
        rest = if owner.previous, do: [{:text, "was #{owner.previous}"}], else: []

        %{make_plate(nil, "Nobody owns this task", rest) | assign?: ctx.writable?}

      owner.type == :user ->
        owner_plate(ctx, "#{first_name(owner.name)} owns this", [{:text, "it's in their queue"}])

      issue.status == :backlog ->
        owner_plate(ctx, "#{a} hasn't started", [{:text, "it's in Later"}])

      queued ->
        owner_plate(ctx, "#{a} starts soon", [
          {:text, "queued "} | mono(clock(queued.inserted_at))
        ])

      issue.status in @open_work ->
        idle_plate(ctx)

      true ->
        owner_plate(ctx, ctx.stage.word, [])
    end
  end

  defp make_plate(name, lead, rest, why \\ []) do
    %{
      tile: if(name, do: :agent, else: :none),
      name: name,
      initials: name && Rooms.initials(name),
      live?: false,
      lead: lead,
      rest: rest,
      why: why,
      assign?: false
    }
  end

  defp owner_plate(ctx, lead, rest, why \\ []), do: make_plate(ctx.owner.name, lead, rest, why)

  # P3: the only place the ring breathes and anything says "working" (R-A17).
  defp live_plate(ctx) do
    run = ctx.live
    ra = agent_name(ctx.agents, run.agent_id) || "The agent"

    reviewing? =
      ctx.issue.status == :in_review and run.agent_id != ctx.issue.assignee_id and
        ctx.owner.type == :agent

    lead = if reviewing?, do: "#{ra} is reviewing #{ctx.a}'s work", else: "#{ra} is working"

    rest =
      case run.started_at do
        nil ->
          []

        started ->
          [{:text, "#{max(div(DateTime.diff(DateTime.utc_now(), to_dt(started)), 60), 0)} min"}]
      end

    %{make_plate(ra, lead, rest) | live?: true}
  end

  # P5: the asker's tile; the run that ended before the ask, else when it asked.
  defp asker_plate(ctx) do
    interaction = ctx.interaction
    asker = asker_name(ctx, interaction)

    rest =
      case run_before(ctx, interaction) do
        {run, n} -> [{:text, "run #{n} ended "} | mono(clock(run.completed_at))]
        nil -> [{:text, "asked "} | mono(stamp(interaction.inserted_at))]
      end

    make_plate(asker, "#{asker} is waiting for you", rest)
  end

  # P8: who failed or paused, the failure streak and the adapter's words, then
  # what the task waits on and its blocker packet.
  defp retry_plate(ctx) do
    facts = retry_facts(ctx)
    streak = ctx.runs |> Enum.take_while(&(&1.status in @failed)) |> length()

    streak_line =
      case streak do
        0 -> []
        1 -> [line("1 run failed", :both)]
        n -> [line("#{n} runs failed in a row", :both)]
      end

    error_lines =
      case AdapterError.from_run(facts.last_failed) do
        nil ->
          []

        error ->
          [
            line(error.title, :both),
            present(error.message) && line(error.message, :advanced),
            present(error.hint) && line(error.hint, :advanced)
          ]
          |> Enum.filter(& &1)
      end

    why = streak_line ++ error_lines ++ waiting_lines(ctx) ++ packet_lines(ctx)
    make_plate(facts.name, facts.lead, mono(clock(facts.at)), why)
  end

  defp retry_facts(ctx) do
    item = ctx.item || %{}
    last_failed = Enum.find(ctx.runs, &(&1.status in @failed))
    item_agent = agent_name(ctx.agents, Map.get(item, :agent_id))
    run_agent = last_failed && agent_name(ctx.agents, last_failed.agent_id)

    {lead, name} =
      case Map.get(item, :kind) do
        :failed_run ->
          name = run_agent || item_agent || ctx.a
          {"#{name}'s run failed", name}

        :agent_paused ->
          name = item_agent || run_agent || ctx.a
          {"#{name} is paused", name}

        _stuck ->
          {"#{ctx.a} is stuck", ctx.owner.name}
      end

    at =
      if last_failed,
        do: last_failed.completed_at || last_failed.inserted_at,
        else: Map.get(item, :inserted_at)

    %{lead: lead, name: name, at: at, last_failed: last_failed}
  end

  # P9: "Blocked · by LLM-4"; Why? = what it waits on, then the packet.
  defp blocked_plate(ctx) do
    rest =
      case open_blocked_by(ctx.issue) do
        [first | _] -> [{:text, "by "}, {:mono, ref_id(first)}]
        [] -> []
      end

    owner_plate(ctx, "Blocked", rest, waiting_lines(ctx) ++ packet_lines(ctx))
  end

  defp waiting_lines(ctx) do
    for blocker <- open_blocked_by(ctx.issue) do
      %{
        segs: [{:text, "Waiting on "}, {:mono, ref_id(blocker)}, {:text, " · #{blocker.title}"}],
        mode: :both
      }
    end
  end

  defp open_blocked_by(issue) do
    (loaded(Map.get(issue, :blocked_by)) || [])
    |> Enum.filter(&(&1.status not in @closed))
  end

  # R-A57: needs and next for everyone, the packet's kind and other fields in Advanced.
  defp packet_lines(ctx) do
    facts = ctx.assigns[:facts] || %{}

    case Facts.blocker_lines(Map.get(facts, :blocker_packet)) do
      nil ->
        []

      lines ->
        [
          lines.needs && Map.put(line("Needs: #{lines.needs}", :both), :class, "pk"),
          lines.next && Map.put(line("Next: #{lines.next}", :both), :class, "pk"),
          lines.kind not in [nil, "Other"] && line(lines.kind, :advanced)
        ]
        |> Enum.filter(& &1)
        |> Kernel.++(
          for {label, value} <- lines.fields, do: line("#{label}: #{value}", :advanced)
        )
    end
  end

  # P14 and P15: nobody is working on an open task; Why? says what holds it.
  defp idle_plate(ctx) do
    agent = ctx.owner.agent
    at_limit? = at_limit?(agent, ctx.assigns[:active_counts])
    company_paused? = ctx.assigns[:company_active?] == false

    {lead, rest} =
      case Enum.find(ctx.runs, &(&1.status not in @active)) do
        nil ->
          rest =
            cond do
              not ctx.runs_on? -> "agent runs are off"
              company_paused? -> "company work is paused"
              at_limit? -> "busy with other tasks"
              true -> "starts when free"
            end

          {"#{ctx.a} hasn't started", [{:text, rest}]}

        last ->
          ended = last.completed_at || last.updated_at || last.inserted_at
          {"#{ctx.a} is idle", [{:text, "last run ended "} | mono(stamp(ended))]}
      end

    owner_plate(ctx, lead, rest, idle_why(ctx, agent, at_limit?, company_paused?))
  end

  defp idle_why(ctx, agent, at_limit?, company_paused?) do
    # What closing needs, as the To close row counts it: only an In progress
    # or In review task has close blockers.
    needed = length(ctx.assigns[:close_blockers] || [])
    wake = waiting_wake(ctx)

    # The slot line reads the same in both modes.
    simple = [
      wake &&
        %{
          segs: [{:text, "Your message is waiting since "} | mono(stamp(wake.inserted_at))],
          mode: :simple
        },
      at_limit? && slot_line(ctx, agent),
      not ctx.runs_on? && line("Agent runs are off here", :simple),
      company_paused? && line("Work is paused for the company", :simple),
      needed > 0 && line("#{count(needed, "thing")} needed to close", :simple)
    ]

    advanced = [
      not ctx.runs_on? && line("Agent runs off on this server", :advanced),
      company_paused? && line("Company runtime paused", :advanced),
      not company_paused? && preflight_line(ctx, at_limit?),
      Issues.dispatch_pinned?(ctx.issue) && line("Pinned to run next", :advanced)
    ]

    Enum.filter(simple ++ advanced, & &1)
  end

  # "CEO's one task slot is taken by CYM-7": the agent reads Idle (no run)
  # while its in-progress tasks fill its slots. The tasks are named when the
  # assigns list them (`active_refs`, `%{agent_id => [identifier]}`).
  defp slot_line(ctx, agent) do
    slots = agent.max_concurrent_jobs || 1

    held =
      if slots == 1,
        do: "#{ctx.a}'s one task slot is taken",
        else: "#{ctx.a}'s #{slots} task slots are taken"

    refs =
      (ctx.assigns[:active_refs] || %{})
      |> Map.get(agent.id, [])
      |> Enum.map(&{:mono, &1})
      |> Enum.intersperse({:text, ", "})

    segs = if refs == [], do: [{:text, held}], else: [{:text, held <> " by "} | refs]
    %{segs: segs, mode: :both}
  end

  # A comment of the owner's that still waits for its wake (S-3).
  defp waiting_wake(ctx) do
    case ctx.assigns[:pending_wake] do
      %{status: "pending", reason: reason} = wake ->
        if reason in Cympho.Wakes.comment_wake_reasons(), do: wake

      _ ->
        nil
    end
  end

  # The preflight's first blocker (not its info notes) with its Fix link
  # (F-51), unless it only repeats the slot line (its concurrency limit).
  defp preflight_line(ctx, at_limit?) do
    with %{} = preflight <- ctx.assigns[:preflight],
         %{} = action <- Map.get(preflight, :first_action),
         true <- Map.get(action, :status) in [:blocked, :attention],
         false <- at_limit? and concurrency_limit?(action) do
      # Owner words: the preflight's "issue" is a task here.
      text =
        "#{Map.get(action, :label)}: #{Map.get(action, :detail)}"
        |> String.replace(~r/\bissue/, "task")
        |> String.replace(~r/\bIssue/, "Task")

      agent_id = ctx.issue.assignee_id || Map.get(preflight, :agent_id)

      href =
        Map.get(action, :target_path) ||
          (agent_id && Map.get(action, :target_id) &&
             "/agents/#{agent_id}?tab=configuration##{action.target_id}")

      segs = if href, do: [{:text, text <> " "}, {:link, "Fix", href}], else: [{:text, text}]
      %{segs: segs, mode: :advanced}
    else
      _ -> nil
    end
  end

  # RuntimePreflight's "Dispatch eligibility" blocker for an agent whose
  # in-progress tasks fill its slots (runtime_preflight.ex assigned_agent_blocker).
  defp concurrency_limit?(action),
    do: action |> Map.get(:detail) |> to_string() |> String.contains?("concurrency limit")

  defp at_limit?(%Agent{} = agent, %{} = counts),
    do: Map.get(counts, agent.id, 0) >= (agent.max_concurrent_jobs || 1)

  defp at_limit?(_agent, _counts), do: false

  defp line(text, mode), do: %{segs: [{:text, text}], mode: mode}

  ## ── Start picker (R-A58) ──────────────────────────────────────

  defp start(ctx) do
    options =
      for agent <- ctx.assigns[:agents] || [] do
        %{id: agent.id, name: agent.name, sub: agent.role && Agent.role_label(agent.role)}
      end

    owner_id = ctx.owner.agent && ctx.owner.agent.id

    disabled_reason =
      Facts.start_disabled_reason(ctx.runs_on?, ctx.issue, ctx.assigns[:preflight])

    %{
      show?: ctx.writable? and ctx.issue.status not in @closed,
      options: options,
      default: if(Enum.any?(options, &(&1.id == owner_id)), do: owner_id),
      disabled_reason: disabled_reason,
      open?: ctx.writable? and ctx.assigns[:show_agent_panel] == true,
      # The plate's "Start…" pill: only when a start can work, and not beside
      # "{A} finished" on a task in review (where it reads like "start again").
      pill?: disabled_reason == nil and ctx.issue.status != :in_review
    }
  end

  ## ── Document regions ──────────────────────────────────────────

  # "Zaali · Tue 15 Dec 16:16": who wrote the task and when.
  defp eyebrow(ctx) do
    issue = ctx.issue

    creator =
      first_name(user_name(issue.created_by_user_id, ctx.assigns)) ||
        agent_name(ctx.agents, issue.created_by_agent_id)

    created = issue.inserted_at && "#{day(issue.inserted_at)} #{clock(issue.inserted_at)}"

    case Enum.reject([creator, created], &is_nil/1) do
      [] -> []
      parts -> [{:text, Enum.join(parts, " · ")}]
    end
  end

  defp brief(ctx) do
    text = present(ctx.issue.description)

    editor =
      cond do
        not editing_description?(ctx) -> :none
        ctx.kind == :review and Enum.any?(ctx.rows, &(&1.key == :owner_request)) -> :card
        true -> :brief
      end

    %{
      text: text,
      long?: long?(text),
      editor: editor,
      draft: ctx.assigns[:description_draft] || text,
      template: if(editor != :none, do: template(ctx))
    }
  end

  # About six lines of the 700 px document (the `.clamp` height).
  defp long?(nil), do: false

  defp long?(text),
    do: String.length(text) > 480 or length(String.split(text, "\n")) > 6

  # "Use template" (Advanced, F-37): the CEO launch scaffold or the delivery
  # scaffold, while the brief reads thin or draft.
  defp template(ctx) do
    issue = ctx.issue
    roles = [issue.assigned_role, ctx.owner.agent && ctx.owner.agent.role]
    preflight_role = Map.get(ctx.assigns[:preflight] || %{}, :agent_role)

    cond do
      Enum.any?(roles, &(to_string(&1) == "ceo")) ->
        if thin?(IssueBriefReadiness.evaluate(issue)), do: :owner

      Enum.any?([preflight_role | roles], &repo_delivery_role?/1) ->
        if thin?(DeliveryBriefReadiness.evaluate(issue)), do: :delivery

      true ->
        nil
    end
  end

  defp thin?(%{status: status}), do: status in [:thin, :draft]

  defp repo_delivery_role?(nil), do: false

  defp repo_delivery_role?(role),
    do: to_string(role) in Enum.map(Agent.pr_delivery_roles(), &Atom.to_string/1)

  # R-A55: the Results section, its quiet proof pills and which form is open where.
  defp results(ctx) do
    rows = ctx.rows
    card_key? = fn key -> Enum.any?(rows, &(&1.key == key)) end

    form =
      cond do
        not ctx.writable? ->
          :none

        ctx.assigns[:show_work_product_form] == true ->
          if card_key?.(:work_product), do: :card, else: :attach

        ctx.assigns[:show_pr_form] == true ->
          if Enum.any?(rows, &(&1.key == :code_reference and &1.fix == :pr)),
            do: :card,
            else: :pr

        true ->
          :none
      end

    %{
      items: result_items(ctx),
      form: form,
      kinds: @result_kinds,
      actions: result_actions(ctx, card_key?)
    }
  end

  defp result_actions(ctx, card_key?) do
    if ctx.writable? and ctx.issue.status not in @closed do
      ctx.gates
      |> Map.get(:actions, [])
      |> List.wrap()
      |> Enum.filter(fn action ->
        Map.get(action, :type) == :event and
          Map.get(action, :action) in ["work_product", "code_reference"] and
          Map.get(action, :enabled?, true) != false
      end)
      |> Enum.map(& &1.action)
      |> Enum.uniq()
      |> Enum.sort_by(&(&1 != "work_product"))
      |> Enum.flat_map(fn
        "work_product" ->
          if card_key?.(:work_product),
            do: [],
            else: [%{action: "work_product", label: "Attach result", id: "res-attach"}]

        "code_reference" ->
          if card_key?.(:code_reference),
            do: [],
            else: [%{action: "code_reference", label: "Set PR link", id: "res-pr-b"}]
      end)
    else
      []
    end
  end

  defp result_items(ctx) do
    items =
      (ctx.assigns[:work_products] || [])
      |> Enum.sort_by(& &1.inserted_at, DateTime)
      |> Enum.map(fn wp ->
        url = present(wp.url)
        github? = is_binary(url) and String.contains?(url, "github.com")

        %{
          id: wp.id,
          kind: if(wp.kind == "code_change", do: :code, else: :doc),
          title: wp.title,
          href: url,
          sub:
            [kind_word(wp.kind, github?), agent_name(ctx.agents, wp.created_by_agent_id)]
            |> Enum.reject(&is_nil/1)
            |> Enum.join(" · "),
          stamp: stamp(wp.inserted_at),
          body: present(wp.description) || present((wp.payload || %{})["text"])
        }
      end)

    case pr_href(ctx.issue) do
      nil ->
        items

      href ->
        if Enum.any?(items, &(&1.href == href)),
          do: items,
          else:
            items ++
              [
                %{
                  id: "pr",
                  kind: :code,
                  title: pr_label(ctx.issue, href),
                  href: href,
                  sub: "Pull request",
                  stamp: nil,
                  body: nil
                }
              ]
    end
  end

  defp kind_word("code_change", true), do: "Pull request"
  defp kind_word("code_change", false), do: "Code change"
  defp kind_word("document", _github?), do: "Document"
  defp kind_word("url", _github?), do: "Link"
  defp kind_word("artifact", _github?), do: "File"
  defp kind_word(_kind, _github?), do: "Other"

  defp todos(ctx) do
    case Enum.find(ctx.assigns[:documents] || [], &(&1.key == "native-todos")) do
      nil -> nil
      doc -> %{title: doc.title, body: doc.body}
    end
  end

  # Sub-task rows as task references (S4, R-A64, R-A71).
  defp subtasks(ctx) do
    health = Map.new(ctx.assigns[:child_health_cards] || [], &{&1.issue_id, &1})
    for_you = ctx.assigns[:child_items] || %{}

    for %{issue: child, depth: depth} <- ctx.assigns[:child_tree] || [] do
      pinned? = Issues.dispatch_pinned?(child)
      direct? = depth == 0

      %{
        depth: min(depth, 3),
        issue_id: child.id,
        pinned?: pinned?,
        direct?: direct?,
        copy_command:
          if(pinned? and direct?,
            do: RuntimeOperations.focused_runtime_launch_command(child.id)
          ),
        ref: %{
          id: child.id,
          identifier: ref_id(child),
          title: child.title,
          status: child.status,
          href: "/issues/#{child.id}",
          next: if(child.status not in @closed, do: :priority),
          for_you: Map.get(for_you, child.id, 0),
          priority: child.priority,
          extra: health |> Map.get(child.id, %{}) |> Map.get(:next)
        }
      }
    end
  end

  # Swarm parents, workers and CTO synthesis issues (the panel's own test).
  defp swarm?(%{origin_type: origin}) when origin in ["swarm_worker", "swarm_cto_review"],
    do: true

  defp swarm?(%{monitor_state: %{} = state}) do
    case Map.get(state, "swarm", Map.get(state, :swarm)) do
      %{} = swarm ->
        truthy?(Map.get(swarm, "enabled", Map.get(swarm, :enabled))) or
          to_string(Map.get(swarm, "role", Map.get(swarm, :role))) in ["worker", "cto_synthesis"]

      _ ->
        false
    end
  end

  defp swarm?(_issue), do: false

  defp truthy?(value), do: value in [true, "true"]

  ## ── Thread and composer (R-A9 – R-A13, §A.4.3) ────────────────

  # The last three entries stay visible; older ones fold. The newest agent
  # note never folds: it moves up as the first visible message, unless the
  # review card quotes all of it; then a visible copy is a one-line stub (VR 14).
  defp thread(ctx, card) do
    comments = Helpers.comments_for_issue(ctx.issue)

    latest =
      comments
      |> Enum.filter(&agent_comment?/1)
      |> Enum.max_by(&to_dt(&1.inserted_at), DateTime, fn -> nil end)

    latest_id = latest && latest.id

    entries =
      (Enum.map(comments, &comment_msg(&1, ctx)) ++
         for(
           interaction <- ctx.assigns[:interactions] || [],
           interaction.status != :pending,
           do: interaction_msg(interaction, ctx)
         ))
      |> Enum.sort_by(& &1.at, DateTime)

    {earlier, visible} = Enum.split(entries, max(length(entries) - @visible_messages, 0))

    quoted_id = if quotes_whole?(card, latest), do: latest_id
    visible = Enum.map(visible, &if(&1.id == quoted_id, do: quoted_stub(&1), else: &1))

    case latest_id != quoted_id && Enum.find(earlier, &(&1.id == latest_id)) do
      latest when is_map(latest) ->
        %{
          earlier: List.delete(earlier, latest),
          visible: [%{latest | tag: "Latest update"} | visible]
        }

      _none ->
        %{earlier: earlier, visible: visible}
    end
  end

  # The review card's note is the newest agent comment's first line
  # (agent_note/1, Helpers.compact_body/2); it quotes the whole comment only
  # when that line is all the comment says.
  defp quotes_whole?(%{kind: :review, note: %{text: text}}, %{body: body}) when is_binary(body),
    do: text == body |> String.replace(~r/```cympho-actions.*?```/s, "") |> String.trim()

  defp quotes_whole?(_card, _comment), do: false

  # The same entry and anchor (`m-{id}`), as one system line.
  defp quoted_stub(msg) do
    %{
      msg
      | type: :sys,
        face: :none,
        initials: nil,
        tag: nil,
        deletable?: false,
        html: Phoenix.HTML.html_escape("#{msg.by} · Quoted in the review card")
    }
  end

  defp agent_comment?(comment), do: to_string(comment.author_type) == "agent"

  defp comment_msg(comment, ctx) do
    {type, by, face, full} =
      case to_string(comment.author_type) do
        "agent" ->
          name = agent_name(ctx.agents, comment.author_id) || "Agent"
          {:msg, name, :agent, name}

        "system" ->
          {:sys, "Cympho", :none, nil}

        _user ->
          full = user_name(comment.author_id, ctx.assigns)
          {:msg, first_name(full) || "Someone", :person, full || "Someone"}
      end

    %{
      id: comment.id,
      type: type,
      by: by,
      initials: full && Rooms.initials(full),
      face: face,
      at: to_dt(comment.inserted_at),
      stamp: stamp(comment.inserted_at),
      html: render_body(comment.body),
      tag: nil,
      deletable?: ctx.admin?
    }
  end

  # A resolved request as one `.sys` line.
  defp interaction_msg(interaction, ctx) do
    asker = asker_name(ctx, interaction)
    at = interaction.resolved_at || interaction.updated_at || interaction.inserted_at

    text =
      case {interaction.kind, interaction.status} do
        {:ask_user_questions, status} ->
          question =
            case questions(interaction) do
              [%{q: q} | _] -> "#{asker} asked: “#{q}”"
              [] -> "#{asker} asked a question"
            end

          question <> status_suffix(status, "Answered")

        {:request_confirmation, status} ->
          "#{asker} asked you to confirm" <> status_suffix(status, "Declined")

        {:suggest_tasks, status} ->
          "#{asker} proposed tasks" <> status_suffix(status, "Rejected")
      end

    %{
      id: interaction.id,
      type: :sys,
      by: asker,
      initials: nil,
      face: :none,
      at: to_dt(at),
      stamp: stamp(at),
      html: Phoenix.HTML.html_escape(text),
      tag: nil,
      deletable?: false
    }
  end

  defp status_suffix(:responded, _rejected), do: " · Answered"
  defp status_suffix(:accepted, _rejected), do: " · Accepted"
  defp status_suffix(:rejected, rejected), do: " · " <> rejected
  defp status_suffix(_status, _rejected), do: ""

  defp render_body(body) do
    body
    |> to_string()
    |> String.replace(~r/```cympho[-_ ]?actions.*?```/s, "")
    |> String.trim()
    |> CymphoWeb.Markdown.to_html()
  end

  defp composer(ctx) do
    scope = "task:#{ctx.issue.id}"
    user = ctx.assigns[:current_user]

    %{
      scope: scope,
      hint: hint(ctx),
      mentions:
        for agent <- active_agents(ctx) do
          %{
            handle: Rooms.mention_handle(agent.name),
            name: agent.name,
            initials: Rooms.initials(agent.name)
          }
        end,
      textarea_id: "task-composer-i",
      draft_key: Rooms.draft_key(ctx.issue.company_id, user && user.id, scope),
      badge: %{kind: :task, text: ctx.id}
    }
  end

  # Comments wake the agent owner only while In progress or In review (R-A18).
  defp hint(%{writable?: false}), do: nil

  defp hint(ctx) do
    status = ctx.issue.status
    working? = ctx.owner.type == :agent and status in [:in_progress, :in_review]

    tail =
      cond do
        ctx.owner.type == :none -> "nobody is assigned"
        status in @closed -> "saved as a note"
        working? and ctx.runs_on? -> "asks #{ctx.a} to read it"
        working? -> "waiting while runs are off"
        true -> "saved as a note"
      end

    "Shared on #{ctx.id} · #{tail}"
  end

  ## ── Inspector (R-A5, R-A24, R-A25, R-A59, R-A60, R-A65) ───────

  defp inspector(ctx) do
    issue = ctx.issue

    %{
      status: status_row(issue.status),
      owner: %{options: owner_options(ctx), search: ctx.assigns[:assignee_search] || ""},
      chat_href: if(ctx.owner.type == :agent, do: Rooms.room_path(ctx.owner.agent.id, issue.id)),
      priority: priority(issue.priority),
      work_mode: work_mode(issue.work_mode),
      project: link(loaded(issue.project), :name, "/projects/"),
      goal: link(loaded(issue.goal), :title, "/goals/"),
      due: issue.due_on && Calendar.strftime(issue.due_on, "%a %-d %b"),
      cost: cost(ctx),
      runs: runs(ctx),
      pr: pr(ctx),
      to_close: to_close(ctx),
      gaps: gaps(ctx),
      wake: wake(ctx),
      pinned?: Issues.dispatch_pinned?(issue),
      docs: docs(ctx),
      ready: Facts.readiness(ctx.assigns[:preflight], issue.assignee_id)
    }
  end

  # The current status first, then the moves the state machine allows.
  defp status_row(status) do
    stage = Rooms.stage(status)
    moves = Enum.filter(Issue.status_options(), &StateMachine.valid_transition?(status, &1))

    options =
      for value <- [status | moves] do
        stage = Rooms.stage(value)
        %{value: to_string(value), kind: stage.kind, word: stage.word, current?: value == status}
      end

    %{kind: stage.kind, word: stage.word, options: options}
  end

  # The company's agents who can own work, the owner first; "At its limit"
  # when its in-progress tasks fill its slots.
  defp owner_options(ctx) do
    search = ctx.assigns[:assignee_search] |> to_string() |> String.trim() |> String.downcase()
    counts = ctx.assigns[:active_counts]

    ctx
    |> active_agents()
    |> Enum.filter(&(search == "" or String.contains?(String.downcase(&1.name || ""), search)))
    |> Enum.sort_by(&(&1.id != ctx.issue.assignee_id))
    |> Enum.map(fn agent ->
      word =
        if agent.status not in [:paused, :offline, :error] and at_limit?(agent, counts),
          do: "At its limit",
          else: agent_word(agent.status)

      %{
        id: agent.id,
        name: agent.name,
        initials: Rooms.initials(agent.name),
        word: word,
        current?: agent.id == ctx.issue.assignee_id
      }
    end)
  end

  defp active_agents(ctx) do
    ctx.agents
    |> Map.values()
    |> Enum.reject(&(&1.status in [:terminated, :pending_approval]))
    |> Enum.sort_by(&String.downcase(&1.name || ""))
  end

  defp priority(priority) do
    value = priority || :medium

    %{
      value: to_string(value),
      word: value |> to_string() |> String.capitalize(),
      bars: priority_bars(value)
    }
  end

  defp priority_bars(:critical), do: 4
  defp priority_bars(:high), do: 3
  defp priority_bars(:medium), do: 2
  defp priority_bars(_low), do: 1

  defp work_mode(mode) do
    value = to_string(mode || :standard)

    %{
      value: value,
      word: Enum.find_value(@work_modes, "Start work", fn {v, w} -> v == value && w end),
      options: for({v, w} <- @work_modes, do: %{value: v, word: w, current?: v == value})
    }
  end

  defp link(nil, _field, _prefix), do: nil

  defp link(record, field, prefix),
    do: %{label: Map.get(record, field), href: prefix <> to_string(record.id)}

  # R-A24: an unpriced task with nothing priced is "Unknown", never "$0".
  defp cost(ctx) do
    cost = ctx.assigns[:task_cost] || Decimal.new(0)
    unpriced? = ctx.assigns[:task_cost_unpriced?] == true

    if unpriced? and not Decimal.gt?(cost, 0) do
      [{:text, "Unknown: no price for this model"}]
    else
      when_word = if ctx.issue.status in @closed, do: " in total", else: " so far"

      [{:mono, money(cost)}, {:text, when_word}] ++
        if(unpriced?, do: [{:text, ", plus runs we couldn't price"}], else: [])
    end
  end

  # Runs numbered from the total; the newest five oldest first, the rest of
  # the loaded runs under "earlier" (R-A25, R-A65). `progress` is the raw
  # `@run_progress` state; the inspector words it with RunProgress.presentation/1.
  defp runs(ctx) do
    history = ctx.assigns[:run_history] || %{}
    truncated? = Map.get(history, :truncated?) == true

    {newest, older} =
      ctx.runs
      |> Enum.with_index()
      |> Enum.map(fn {run, i} -> run_row(run, ctx.total - i, ctx) end)
      |> Enum.split(@runs_shown)

    %{
      total: ctx.total,
      shown: Map.get(history, :shown) || length(ctx.runs),
      truncated?: truncated?,
      minutes: if(not truncated?, do: total_minutes(ctx.runs)),
      items: Enum.reverse(newest),
      earlier: Enum.reverse(older),
      progress: ctx.assigns[:run_progress]
    }
  end

  defp run_row(run, n, ctx) do
    %{
      id: run.id,
      n: n,
      glyph: run_glyph(run.status),
      label: Helpers.run_status_label(run.status),
      duration: run_duration(run),
      cost: run_cost(run),
      agent: agent_name(ctx.agents, run.agent_id),
      adapter: present(run.adapter),
      tokens: tokens(run),
      diag: if(run.status in @failed, do: diag(run)),
      summary: present(run.continuation_summary),
      source: run.invocation_source |> present() |> then(&(&1 && String.replace(&1, "_", " ")))
    }
  end

  defp run_glyph("running"), do: :working
  defp run_glyph(status) when status in ~w(completed succeeded), do: :done
  defp run_glyph(status) when status in @failed, do: :stopped
  defp run_glyph(_status), do: :idle

  defp run_duration(%{status: "running"}), do: "working"
  defp run_duration(%{status: status}) when status in ~w(pending queued), do: "waiting to start"

  defp run_duration(run) do
    case run_minutes(run) do
      nil -> nil
      minutes -> "#{minutes} min"
    end
  end

  # Blank while it runs or when its price is unknown.
  defp run_cost(%{status: status}) when status in @active, do: nil

  defp run_cost(run) do
    accounting = (run.run_metadata || %{}) |> Map.get("accounting") || %{}

    if Map.get(accounting, "cost_source") == "unknown",
      do: nil,
      else: money(run.cost_usd || Decimal.new(0))
  end

  defp tokens(run) do
    input = run.input_tokens || 0
    output = run.output_tokens || 0

    if input + output > 0,
      do: "#{token_count(input)} in · #{token_count(output)} out tokens"
  end

  defp token_count(n) when n >= 1000,
    do: :erlang.float_to_binary(n / 1000, decimals: 1) <> "k"

  defp token_count(n), do: Integer.to_string(n)

  defp diag(run) do
    case AdapterError.from_run(run) do
      nil ->
        nil

      error ->
        %{
          category: error.category,
          title: error.title,
          message: error.message,
          hint: error.hint,
          detail: error.detail
        }
    end
  end

  defp total_minutes(runs) do
    runs
    |> Enum.reject(&(&1.status in @active))
    |> Enum.map(&run_minutes/1)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      minutes -> Enum.sum(minutes)
    end
  end

  defp run_minutes(%{started_at: %{} = started} = run) do
    ended = run.completed_at || DateTime.utc_now()
    max(div(DateTime.diff(to_dt(ended), to_dt(started)) + 59, 60), 1)
  end

  defp run_minutes(_run), do: nil

  defp minutes_suffix(run) do
    case run_minutes(run) do
      nil -> ""
      minutes -> " · #{minutes} min"
    end
  end

  # R-A60: the PR row's popover facts (quality, repair packet, Ask).
  defp pr(ctx) do
    issue = ctx.issue
    href = pr_href(issue)

    if href || issue.github_pr_number do
      quality = Helpers.pr_quality(issue)

      %{
        href: href,
        label: pr_label(issue, href),
        quality:
          quality &&
            %{
              status_label: quality["status_label"] || "PR quality",
              checked: Helpers.pr_quality_checked_label(quality),
              summary: present(quality["summary"]),
              gaps: Helpers.pr_quality_gaps(quality)
            },
        repair:
          if(quality && quality["status"] == "attention", do: Helpers.pr_repair_packet(issue)),
        nudge?: contract_ask(ctx, "pr_quality", & &1) != nil
      }
    end
  end

  defp pr_href(issue), do: present(Issue.pr_url(issue, loaded(issue.project)))

  defp pr_label(%{github_pr_number: n}, _href) when is_integer(n), do: "PR ##{n}"

  defp pr_label(_issue, href) do
    case href && Regex.run(~r{/pull/(\d+)}, href) do
      [_, n] -> "PR ##{n}"
      _ -> "Pull request"
    end
  end

  defp to_close(%{issue: %{status: status}}) when status in @closed, do: []

  defp to_close(ctx) do
    for blocker <- ctx.assigns[:close_blockers] || [] do
      %{key: blocker.key, label: blocker.label, ask: gate_ask(ctx, blocker.key, &"Ask #{&1}")}
    end
  end

  # Contract gaps the owner can ask an agent about (queue_contract_nudge).
  defp gaps(%{issue: %{status: status}}) when status in @closed, do: []

  defp gaps(ctx) do
    for %{contract_key: contract} = nudge <- nudges(ctx), contract != nil do
      key = to_string(contract)
      %{key: key, label: nudge.blocker_label, ask: contract_ask(ctx, key, &"Ask #{&1}")}
    end
  end

  defp wake(%{issue: %{status: status}}) when status in @closed, do: nil

  defp wake(ctx) do
    case ctx.assigns[:pending_wake] do
      %{status: "running"} -> %{word: "Running", stamp: nil}
      %{status: "pending", inserted_at: at} -> %{word: "Queued since", stamp: stamp(at)}
      _ -> nil
    end
  end

  defp docs(ctx) do
    for doc <- ctx.assigns[:documents] || [], doc.key != "native-todos" do
      %{id: doc.id, title: doc.title, html: CymphoWeb.Markdown.to_html(doc.body)}
    end
  end

  ## ── The "…" menu (§A.5.3, R-A58, R-A64, R-A66, R-A71) ─────────

  # Viewers keep Copy link, Work files and Step log only (S-19).
  defp menu(ctx) do
    %{issue: issue, writable?: w, admin?: admin} = ctx
    status = issue.status
    open? = status not in @closed
    pinned? = Issues.dispatch_pinned?(issue)
    paused? = Issues.issue_runtime_paused?(issue)
    facts = ctx.assigns[:facts] || %{}
    launch = Map.get(facts, :ceo_launch_copy)
    brief = Map.get(facts, :ceo_brief_copy)
    # A CEO task waits for its brief, as the old CEO flow did: a thin brief
    # holds Run next; a thin or draft one also hides the focused command
    # (the launch packet hides it until the brief is decision-grade).
    readiness = is_binary(launch) && IssueBriefReadiness.evaluate(issue).status
    run_held? = readiness == :thin
    command_held? = readiness in [:thin, :draft]

    # The copies come first, together, so the menu can set them apart from the
    # actions. Start… needs agent runs on; while they are off, Run next still
    # pins the task for when they come back, and Copy run command runs it by
    # hand meanwhile.
    [
      {true, item("copy-link", "Copy link", "i-ext", :copy, text: issue_url(issue))},
      {w and not ctx.runs_on? and status in [:todo, :in_review, :blocked] and not command_held?,
       item("copy-command", "Copy run command", "i-term", :copy,
         text: RuntimeOperations.focused_runtime_launch_command(issue.id)
       )},
      {w and is_binary(launch),
       item("copy-packet", "Copy launch packet", "i-doc", :copy, text: launch)},
      {w and is_binary(brief), item("copy-brief", "Copy CEO brief", "i-doc", :copy, text: brief)},
      {w and open?,
       item("attach", "Attach result", "i-plus", :event,
         event: "resolve_review_gate",
         values: %{action: "work_product"}
       )},
      {w and status in [:todo, :in_review] and not pinned? and not run_held?,
       item("run-next", "Run next", "i-bolt", :event, event: "prioritize_dispatch")},
      {w and pinned?,
       item("clear-run-next", "Clear run next", "i-x", :event, event: "clear_dispatch_focus")},
      {w and status == :blocked,
       item("relaunch", "Reopen and run next", "i-refresh", :event, event: "prepare_relaunch")},
      {w and open? and ctx.runs_on?,
       item("start", "Start…", "i-play", :pop, pop: "pop-start", trigger: "start-b")},
      {w and (ctx.assigns[:child_tree] || []) != [],
       item("queue", "Open delegated queue", "i-layers", :nav,
         href: "/operations?parent_issue_id=#{issue.id}#delegated-work-queue"
       )},
      {true, item("files", "Work files", "i-file", :nav, href: "/workspace/#{issue.id}")},
      {true,
       item("steps", "Step log", "i-tool", :nav, href: "/tool-call-traces?issue_id=#{issue.id}")},
      {admin and open? and not paused?,
       item("pause", "Pause task", "i-pause", :confirm,
         event: "pause_issue_runtime",
         question: "Pause this task?"
       )},
      {admin and paused?,
       item("resume", "Resume task", "i-play", :event, event: "resume_issue_runtime")},
      {admin and open?,
       item("release", "Release checkout", "i-stop", :event, event: "release_issue")}
    ]
    |> Enum.flat_map(fn
      {true, item} -> [item]
      {_hidden, _item} -> []
    end)
  end

  defp item(id, label, icon, kind, opts) do
    %{
      id: id,
      label: label,
      icon: icon,
      kind: kind,
      event: opts[:event],
      values: opts[:values] || %{},
      href: opts[:href],
      text: opts[:text],
      question: opts[:question],
      pop: opts[:pop],
      trigger: opts[:trigger]
    }
  end

  defp issue_url(issue), do: CymphoWeb.Endpoint.url() <> "/issues/#{issue.id}"

  # "In progress · CEO · Medium" on the narrow details row (R-A8).
  defp prow(ctx),
    do: "#{ctx.stage.word} · #{ctx.owner.name || "Nobody"} · #{priority(ctx.issue.priority).word}"

  ## ── Shared facts ──────────────────────────────────────────────

  # The newest finished run before a request, with its number.
  defp run_before(ctx, interaction) do
    ctx.runs
    |> Enum.with_index()
    |> Enum.find(fn {run, _i} ->
      run.status not in @active and run.completed_at != nil and
        DateTime.compare(to_dt(run.completed_at), to_dt(interaction.inserted_at)) != :gt
    end)
    |> case do
      {run, i} -> {run, ctx.total - i}
      nil -> nil
    end
  end

  defp newest_agent_comment(ctx) do
    ctx.issue
    |> Helpers.comments_for_issue()
    |> Enum.filter(&agent_comment?/1)
    |> Enum.max_by(&to_dt(&1.inserted_at), DateTime, fn -> nil end)
  end

  # The newest agent note, one line of at most 160 characters.
  defp agent_note(ctx) do
    with %{} = comment <- newest_agent_comment(ctx),
         text when is_binary(text) <- Helpers.compact_body(comment.body, 160) do
      name = agent_name(ctx.agents, comment.author_id) || "Agent"
      %{name: name, initials: Rooms.initials(name), text: text}
    else
      _ -> nil
    end
  end

  # The last note written up to the moment the task was cancelled.
  defp last_note(ctx, until) do
    ctx.issue
    |> Helpers.comments_for_issue()
    |> Enum.filter(
      &(is_nil(until) or
          DateTime.compare(to_dt(&1.inserted_at), DateTime.add(to_dt(until), 60)) != :gt)
    )
    |> Enum.max_by(&to_dt(&1.inserted_at), DateTime, fn -> nil end)
    |> case do
      nil ->
        nil

      comment ->
        by = comment_msg(comment, ctx)
        text = Helpers.compact_body(comment.body, 160)
        text && %{text: text, by: by.by, initials: by.initials}
    end
  end

  # Who may retry: agents with the task's role (else the previous or current
  # owner's), and their managers; paused ones listed but disabled; at most four.
  defp retry_options(ctx) do
    %{issue: issue, agents: agents, assigns: assigns} = ctx
    previous = Map.get(agents, assigns[:previous_assignee_id])
    current = Map.get(agents, issue.assignee_id)
    role = present(issue.assigned_role) || role_of(previous) || role_of(current)
    active = active_agents(ctx)
    matched = if role, do: Enum.filter(active, &(to_string(&1.role) == role)), else: active
    matched_ids = MapSet.new(matched, & &1.id)
    parent_ids = MapSet.new(matched, & &1.parent_id)

    candidates =
      (matched ++ Enum.filter(active, &MapSet.member?(parent_ids, &1.id)))
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(
        &{&1.status == :paused, not MapSet.member?(matched_ids, &1.id),
         String.downcase(&1.name || "")}
      )
      |> Enum.take(4)

    enabled = Enum.reject(candidates, &(&1.status == :paused))

    choice =
      Enum.find(enabled, &(&1.id == assigns[:retry_choice])) ||
        Enum.find(enabled, &(&1.id == issue.assignee_id)) ||
        Enum.find(
          enabled,
          &(MapSet.member?(matched_ids, &1.id) and &1.status in [:idle, :sleeping])
        ) ||
        List.first(enabled)

    %{
      options:
        for agent <- candidates do
          %{
            value: agent.id,
            name: agent.name,
            initials: Rooms.initials(agent.name),
            sub:
              [agent.role && Agent.role_label(agent.role), agent_word(agent.status)]
              |> Enum.reject(&is_nil/1)
              |> Enum.join(" · "),
            disabled?: agent.status == :paused
          }
        end,
      choice: choice && choice.id
    }
  end

  defp role_of(%{role: role}) when not is_nil(role), do: to_string(role)
  defp role_of(_agent), do: nil

  # Spec §1.5 agent words.
  defp agent_word(status) when status in [:running, :active], do: "Working"
  defp agent_word(:error), do: "Stopped"
  defp agent_word(:paused), do: "Paused"
  defp agent_word(:offline), do: "Offline"
  defp agent_word(:sleeping), do: "Sleeping"
  defp agent_word(_idle), do: "Idle"

  defp asker_name(ctx, interaction),
    do: agent_name(ctx.agents, interaction.created_by_agent_id) || "The agent"

  defp agent_name(_agents, nil), do: nil

  defp agent_name(agents, id) do
    case Map.get(agents, id) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp user_name(nil, _assigns), do: nil

  defp user_name(id, assigns) do
    case assigns[:current_user] do
      %{id: ^id, name: name} when is_binary(name) and name != "" -> name
      _ -> present(Map.get(assigns[:comment_authors] || %{}, id))
    end
  end

  defp loaded_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp loaded_name(_user), do: nil

  defp first_name(nil), do: nil

  defp first_name(name) do
    case String.split(name) do
      [first | _] -> first
      [] -> nil
    end
  end

  defp ref_id(issue), do: issue.identifier || "##{issue.issue_number}"

  defp loaded(%Ecto.Association.NotLoaded{}), do: nil
  defp loaded(value), do: value

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil

  defp truncate(nil, _max), do: nil

  defp truncate(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"

  defp mono(nil), do: []
  defp mono(text), do: [{:mono, text}]

  ## ── Time (UTC) ────────────────────────────────────────────────

  defp to_dt(%DateTime{} = at), do: at
  defp to_dt(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp clock(nil), do: nil
  defp clock(at), do: at |> to_dt() |> Calendar.strftime("%H:%M")

  defp day(nil), do: ""
  defp day(at), do: at |> to_dt() |> Calendar.strftime("%a %-d %b")

  # "Tue 17:54" within six days, else "19 Oct 17:54" (TK stamp rule).
  defp stamp(nil), do: nil

  defp stamp(at) do
    at = to_dt(at)

    day =
      if DateTime.diff(DateTime.utc_now(), at, :day) < 6,
        do: Calendar.strftime(at, "%a"),
        else: Calendar.strftime(at, "%-d %b")

    "#{day} #{clock(at)}"
  end
end
