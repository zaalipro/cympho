defmodule CymphoWeb.GoalLive.Run do
  @moduledoc """
  `/goals/:id/run`: one goal's hands-off run (spec 8.2-8.4, stage 1).

  The state comes from the goal's newest run and `?start=1` (contract C.12):
  the launch sheet (no run, the newest run acknowledged, or an ended run with
  `?start=1`), the control room (the newest run is running or paused) and the
  report (the newest run ended and is not acknowledged). Opening an existing
  room consumes `?start=1` and keeps the return origin.

  On `?start=1`, an unacknowledged end prefills the sheet; it cannot be closed
  there. Task 8.5 checks the shown, unacknowledged report and its id: Close
  report and Start next goal are for goal met, End hands-off for a stop. A
  mismatch reloads without writing.
  """
  use CymphoWeb, :live_view

  import CymphoWeb.Format, only: [money: 1, window: 1]
  import Ecto.Query, only: [from: 2]

  alias Cympho.{Goals, GoalRuns, Repo}
  alias Cympho.Agents.Agent
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Issues.Issue
  alias CymphoWeb.AgentLive.Parts
  alias CymphoWeb.UserAuth

  # Seat marks drawn at most; a bigger number is still accepted.
  @max_seat_marks 50
  @forbidden "Only owners, admins, or board members can control runtime."
  @limit_fields [:max_agents, :spend_limit_usd, :stop_on, :max_runs]

  @impl true
  def mount(%{"id" => goal_id}, _session, socket) do
    {:ok,
     assign(socket,
       goal_id: goal_id,
       goal: nil,
       run: nil,
       state: nil,
       view: %{},
       from: nil,
       start?: false,
       form: nil,
       params: nil,
       facts: nil,
       blocker: nil,
       prefill?: false
     )}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _url, socket) do
    socket =
      assign(socket,
        goal_id: id,
        state: if(id == socket.assigns.goal_id, do: socket.assigns.state, else: nil),
        from: UserAuth.safe_from(params["from"]),
        start?: params["start"] == "1"
      )

    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("validate", %{"run" => params}, %{assigns: %{state: :launch}} = socket)
      when is_map(params) do
    changeset = GoalRuns.change_start(socket.assigns.goal, params)
    {:noreply, assign_form(socket, params, %{changeset | action: :validate})}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("start_run", %{"run" => params}, %{assigns: %{state: :launch}} = socket)
      when is_map(params) do
    %{goal: goal, current_user: user, from: from} = socket.assigns
    retry_message = "Please try Start again in a moment."
    # An earlier refused Start must not leave its message on a Start that works.
    socket = clear_flash(socket, :error)

    case GoalRuns.start(goal, user, params) do
      {:ok, _run} ->
        {:noreply, push_patch(socket, to: run_path(goal, from, false))}

      {:error, :not_active_mission} ->
        {:noreply, not_active_mission(socket, goal)}

      {:error, {:run_open, open}} when open.goal_id == goal.id ->
        {:noreply, load(socket)}

      {:error, %Ecto.Changeset{} = changeset} ->
        socket =
          if Keyword.drop(changeset.errors, @limit_fields) == [],
            do: socket,
            else: put_flash(socket, :error, retry_message)

        {:noreply, assign_form(socket, params, changeset)}

      {:error, reason} when reason in [:start_too_soon, :stale_state] ->
        {:noreply, socket |> put_flash(:error, retry_message) |> validate_form(params)}

      {:error, blocker} ->
        {:noreply, socket |> assign(blocker: blocker) |> validate_form(params)}
    end
  end

  def handle_event("start_run", _params, socket), do: {:noreply, socket}

  def handle_event("pause_run", %{"id" => id}, socket),
    do: {:noreply, run_action(socket, id, &GoalRuns.pause/2)}

  def handle_event("resume_run", %{"id" => id}, socket),
    do: {:noreply, run_action(socket, id, &GoalRuns.resume/2)}

  def handle_event("stop_run", %{"id" => id}, socket),
    do: {:noreply, run_action(socket, id, &GoalRuns.stop/2)}

  ## ── State (contract C.12) ─────────────────────────────────────

  defp load(socket) do
    case Goals.get_company_goal(socket.assigns.current_company.id, socket.assigns.goal_id) do
      {:ok, goal} ->
        run =
          GoalRuns.latest_run(goal.id,
            company_id: goal.company_id,
            preload: [:goal, :started_by_user]
          )

        state = page_state(run, socket.assigns.start?)

        socket = assign(socket, goal: goal, run: run, page_title: goal.title)

        if state == :room and socket.assigns.start? and connected?(socket) do
          push_patch(socket, to: run_path(goal, socket.assigns.from, false), replace: true)
        else
          load_state(socket, state)
        end

      {:error, :not_found} ->
        socket
        |> assign(state: nil)
        |> put_flash(:error, "Goal not found")
        |> push_navigate(to: ~p"/goals")
    end
  end

  defp page_state(nil, _start?), do: :launch
  defp page_state(%GoalRun{acknowledged_at: %DateTime{}}, _start?), do: :launch
  defp page_state(%GoalRun{status: status}, _start?) when status in [:running, :paused], do: :room
  defp page_state(%GoalRun{status: :ended}, true), do: :launch
  defp page_state(%GoalRun{status: :ended}, _start?), do: :report

  defp load_state(socket, :launch) do
    %{goal: goal, run: run, current_user: user} = socket.assigns

    case GoalRuns.start_blocker(goal, user) do
      :not_active_mission ->
        not_active_mission(socket, goal)

      {:run_open, open} when open.goal_id == goal.id ->
        load(socket)

      blocker ->
        facts = launch_facts(goal, user, Cympho.Companies.get_company!(goal.company_id))
        prefill = prefill_run(run)

        # A refresh keeps what the owner typed; arriving from another state starts from the defaults.
        params =
          if socket.assigns.state == :launch and is_map(socket.assigns.params),
            do: socket.assigns.params,
            else: default_params(facts, prefill)

        changeset = GoalRuns.change_start(goal, params)

        changeset =
          case {socket.assigns.state, socket.assigns.form} do
            {:launch, %{source: %{action: action}}} ->
              %{changeset | action: action}

            _arrival ->
              if prefill && not changeset.valid?,
                do: %{changeset | action: :validate},
                else: changeset
          end

        socket
        |> assign(state: :launch, blocker: blocker, facts: facts, prefill?: prefill != nil)
        |> assign_form(params, changeset)
    end
  end

  defp load_state(socket, :room) do
    %{goal: goal, run: run} = socket.assigns
    now = DateTime.utc_now()
    company = Cympho.Companies.get_company!(goal.company_id)
    snapshot = Cympho.RuntimeAdmission.snapshot()

    rows =
      agent_rows(
        live_agents(goal.company_id),
        Cympho.HeartbeatEngine.latest_runs_by_agent(goal.company_id),
        run,
        Cympho.Companies.active?(company),
        now
      )

    assign(socket,
      state: :room,
      view: %{
        status: run_status(run),
        days: GoalRun.days(run, now),
        late_min: late_minutes(run, now),
        capsule: capsule(run, company, rows, now, GoalRuns.memory_denied?(snapshot)),
        update: GoalRuns.latest_ceo_update(run),
        rows: rows
      }
    )
  end

  defp load_state(socket, state), do: assign(socket, state: state)

  # Only the launch sheet needs an active mission; the control room and the
  # report still open for a goal completed or cancelled by hand (C.12).
  defp not_active_mission(socket, goal) do
    socket
    |> assign(state: nil)
    |> put_flash(:error, "Only an active mission can run hands-off.")
    |> push_navigate(to: ~p"/goals/#{goal.id}")
  end

  defp crumb(:launch), do: "Start a run"
  defp crumb(_state), do: "Control room"

  # The page's own path; `?start=1` opens the prefilled launch sheet, `?from=` keeps "Back to …".
  defp run_path(goal, from, start?) do
    query =
      Enum.reject(
        [{"start", start? && "1"}, {"from", from && elem(from, 0)}],
        fn {_key, value} -> value in [nil, false] end
      )

    case query do
      [] -> ~p"/goals/#{goal.id}/run"
      pairs -> ~p"/goals/#{goal.id}/run" <> "?" <> URI.encode_query(pairs)
    end
  end

  ## ── Launch sheet (spec 8.2) ───────────────────────────────────

  defp validate_form(socket, params) do
    changeset = GoalRuns.change_start(socket.assigns.goal, params)
    assign_form(socket, params, %{changeset | action: socket.assigns.form.source.action})
  end

  defp assign_form(socket, params, %Ecto.Changeset{} = changeset) do
    form = to_form(changeset, as: "run", id: "goal-run-form-#{socket.assigns.goal.id}")

    assign(socket,
      params: params,
      form: %{form | params: params},
      view: launch_view(socket.assigns, changeset)
    )
  end

  # What does not change while the owner types: read once per load.
  defp launch_facts(goal, user, company) do
    seat_agents = goal.company_id |> live_agents() |> Enum.reject(&(&1.role == :ceo))

    %{
      company_name: company.name,
      seat_agents: seat_agents,
      filled: length(seat_agents),
      headroom: GoalRuns.company_headroom(goal.company_id),
      server: server_help(Cympho.RuntimeAdmission.snapshot()),
      alert: alert_row(user)
    }
  end

  # Agents not terminated in either field; listings exclude config/runtime temporary flags.
  defp live_agents(company_id) do
    company_id
    |> Cympho.Agents.list_agents_by_company()
    |> Enum.reject(&(&1.status == :terminated or &1.governance_status == "terminated"))
  end

  defp prefill_run(%GoalRun{status: :ended, acknowledged_at: nil} = run), do: run
  defp prefill_run(_run), do: nil

  # Contract A.4: exact headroom; an ended run keeps all four saved limits.
  defp default_params(facts, nil) do
    seats = facts.filled + 3

    %{
      "max_agents" => Integer.to_string(seats),
      "spend_limit_usd" => if(facts.headroom, do: decimal_param(facts.headroom.left), else: ""),
      "stop_on" => Date.utc_today() |> Date.add(14) |> Date.to_iso8601(),
      "max_runs" => Integer.to_string(50 * seats)
    }
  end

  defp default_params(_facts, %GoalRun{} = run) do
    %{
      "max_agents" => Integer.to_string(run.max_agents),
      "spend_limit_usd" => decimal_param(run.spend_limit_usd),
      "stop_on" => run.stop_on |> DateTime.to_date() |> Date.to_iso8601(),
      "max_runs" => Integer.to_string(run.max_runs)
    }
  end

  defp decimal_param(%Decimal{} = amount),
    do: Decimal.to_string(amount, :normal)

  # Contract C.5: the user's enabled channels that carry "goal_run_ended". Telegram does not
  # count: its alerts are not delivered in stage 1 (owner, 2026-12-06).
  defp alert_row(user) do
    channels =
      user.id
      |> Cympho.Users.list_notification_prefs()
      |> Enum.filter(fn pref ->
        pref.enabled and is_map(pref.config) and is_map(Map.get(pref.config, "events", %{})) and
          Cympho.Notifications.Dispatcher.event_allowed?(pref, "goal_run_ended") == true
      end)
      |> Enum.map(& &1.channel_type)

    cond do
      "email" in channels and is_binary(user.email) ->
        {:done, "Run alerts go to #{user.email}."}

      "webhook" in channels ->
        {:done, "Run alerts are on."}

      true ->
        {:waiting, "Run alerts are off for you. Turn them on in Settings."}
    end
  end

  defp server_help(%{max_total_runs: total, max_local_runs: local})
       when is_integer(total) and is_integer(local) do
    agents = if total == 1, do: "1 agent", else: "#{total} agents"
    "This server runs #{agents} at once (#{local} on the local CLI)."
  end

  defp server_help(_snapshot), do: nil

  defp launch_view(assigns, changeset) do
    %{facts: facts, blocker: blocker, prefill?: prefill?, goal: goal, from: from} = assigns
    seats = accepted_limit(changeset, :max_agents)
    free = seats && max(seats - facts.filled, 0)
    spend = accepted_limit(changeset, :spend_limit_usd)
    runs = accepted_limit(changeset, :max_runs)
    stop_on = accepted_limit(changeset, :stop_on)
    stop = stop_on && DateTime.to_date(stop_on)

    stops =
      if seats && spend && runs && stop,
        do: stops_row(spend, runs, stop),
        else: "Enter valid limits to see when it stops."

    %{
      blocker: blocker,
      prefill?: prefill?,
      company_name: facts.company_name,
      tomorrow: Date.utc_today() |> Date.add(1) |> Date.to_iso8601(),
      seat_help: seat_help(facts.filled, free),
      seat_marks: seat_marks(facts.seat_agents, free || 0),
      seats_label: seats_label(facts.filled, free),
      server_help: facts.server,
      spend_help: spend_help(facts),
      date_help: date_help(stop),
      # No :working kind in consequence rows: its glyph spins, and only live things move.
      contract: [
        {:done, hires_row(free)},
        {:idle,
         "Agents decide, or pass it up to the CEO. " <>
           "Only Ask me first and Plan first tasks still come to you. " <>
           "Agents paused by a circuit breaker may resume across this company."},
        {:stopped, stops},
        {:waiting,
         "When it stops, work under this goal is asked to stop. " <>
           "Work under other goals is not touched."},
        facts.alert
      ],
      cancel_navigate: if(prefill?, do: nil, else: ~p"/goals/#{goal.id}"),
      cancel_patch: if(prefill?, do: run_path(goal, from, false))
    }
  end

  defp seat_help(filled, nil), do: "The CEO does not take a seat. #{filled} filled today."

  defp seat_help(filled, free),
    do: "The CEO does not take a seat. #{filled} filled today, #{free} free to hire into."

  defp seats_label(1, nil), do: "1 seat filled"
  defp seats_label(filled, nil), do: "#{filled} seats filled"

  defp seats_label(filled, free) when filled + free == 1,
    do: "1 seat: #{filled} filled, #{free} free"

  defp seats_label(filled, free), do: "#{filled + free} seats: #{filled} filled, #{free} free"

  defp seat_marks(agents, free) do
    filled =
      agents
      |> Enum.take(@max_seat_marks)
      |> Enum.map(fn agent ->
        %{
          kind: "fill",
          initials: Parts.initials(agent.name),
          title: "#{agent.name}, #{Agent.role_label(agent.role)}"
        }
      end)

    open = max(min(free, @max_seat_marks - length(filled)), 0)
    filled ++ List.duplicate(%{kind: "free", initials: nil, title: "Free seat"}, open)
  end

  defp spend_help(%{headroom: nil}), do: "Only work under this goal counts."

  defp spend_help(%{headroom: headroom, company_name: name}) do
    left = headroom.left

    amount =
      if Decimal.equal?(left, Decimal.round(left, 2)),
        do: money(left),
        else: "$" <> decimal_param(left)

    "Only work under this goal counts. #{name}'s own limit has #{amount} left " <>
      "for #{window(headroom.days)}."
  end

  defp date_help(nil), do: nil

  defp date_help(%Date{} = date) do
    case Date.diff(date, Date.utc_today()) do
      1 -> "Today plus 1 day."
      days when days > 1 -> "Today plus #{days} days."
      _past -> nil
    end
  end

  defp hires_row(nil),
    do: "The CEO plans the work, hires into the free seats and reviews what comes back."

  defp hires_row(0),
    do: "The CEO plans the work with the team it has and reviews what comes back."

  defp hires_row(1),
    do: "The CEO plans the work, hires into the 1 free seat and reviews what comes back."

  defp hires_row(free),
    do: "The CEO plans the work, hires into the #{free} free seats and reviews what comes back."

  defp stops_row(spend, runs, stop) do
    count = if runs == 1, do: "1 run", else: "#{runs} runs"
    "It stops at the first of: goal met, #{money(spend)} spent, #{count}, #{day_label(stop)}."
  end

  defp accepted_limit(changeset, field) do
    unless Keyword.has_key?(changeset.errors, field) do
      Ecto.Changeset.get_field(changeset, field)
    end
  end

  ## ── Control room (spec 8.3) ───────────────────────────────────

  # Pause, Resume and Stop act on the run the room shows; any other id is stale.
  defp run_action(%{assigns: %{state: :room, run: %GoalRun{id: id} = run}} = socket, id, action) do
    # An earlier refusal must not stay on a click that works.
    socket = clear_flash(socket, :error)

    case action.(run, socket.assigns.current_user) do
      {:error, :forbidden} -> socket |> put_flash(:error, @forbidden) |> load()
      _result -> load(socket)
    end
  end

  defp run_action(socket, _id, _action), do: load(socket)

  defp run_status(%GoalRun{status: :paused}), do: {:stopped, "Paused"}
  defp run_status(_run), do: {:working, "Running"}

  defp late_minutes(run, now) do
    if GoalRuns.checks_late?(run, now),
      do: div(DateTime.diff(now, run.last_ticked_at || run.started_at), 60)
  end

  # The eligible run CEO first, working agents next, then the rest in team order.
  # Parts.status/2 combines stored state and the heartbeat fact. `active?` is the
  # company's: nothing resumes an agent while its company is paused or archived.
  defp agent_rows(agents, latest_runs, run, active?, now) do
    ceo_id =
      case GoalRuns.ceo(run.company_id) do
        {:ok, ceo} -> ceo.id
        {:error, :not_found} -> nil
      end

    agents
    |> Enum.with_index()
    |> Enum.map(fn {agent, index} ->
      row = agent_row(agent, Map.get(latest_runs, agent.id), run, active?, now)
      {Map.put(row, :run_ceo?, agent.id == ceo_id), index}
    end)
    |> Enum.sort_by(fn {row, index} -> {row_group(row), index} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp row_group(%{run_ceo?: true}), do: 0
  defp row_group(%{working?: true}), do: 1
  defp row_group(_row), do: 2

  defp agent_row(agent, latest_run, run, active?, now) do
    running? = match?(%{status: "running"}, latest_run)
    status = Parts.status(agent, running?)
    issue = latest_run && latest_run.issue

    %{
      id: agent.id,
      agent: agent,
      name: agent.name,
      role: Agent.role_label(agent.role),
      ceo?: agent.role == :ceo,
      running?: running?,
      working?: elem(status, 0) == :working,
      planning?:
        running? and not is_nil(run.planning_issue_id) and
          latest_run.issue_id == run.planning_issue_id,
      goal_work?:
        running? and not is_nil(issue) and issue.company_id == run.company_id and
          issue.goal_id == run.goal_id and issue.origin_type != "backlog_planner",
      status: status,
      title: if(issue, do: issue.title, else: agent.name),
      href: issue && ~p"/issues/#{issue.id}",
      state: row_state(agent, latest_run, issue, run, active?, now)
    }
  end

  defp row_state(%{status: :paused} = agent, _latest_run, _issue, run, active?, now) do
    with true <- active?,
         :running <- run.status,
         %DateTime{} = at <- GoalRuns.next_resume_at(run, agent, now),
         :gt <- DateTime.compare(at, now) do
      {:paused, clock(at)}
    else
      _ -> {:paused, nil}
    end
  end

  defp row_state(_agent, nil, _issue, _run, _active?, _now), do: :nothing

  defp row_state(_agent, %{status: status, started_at: nil}, issue, _run, _active?, _now)
       when status in ["pending", "queued"],
       do: {:queued, issue_label(issue)}

  defp row_state(_agent, %{status: "running"} = latest_run, issue, _run, _active?, now),
    do: {:on, issue_label(issue), minutes_since(latest_run.started_at, now)}

  defp row_state(_agent, %{status: status} = latest_run, issue, _run, _active?, _now)
       when status in ["completed", "succeeded"],
       do: {:finished, issue_label(issue), clock(latest_run.completed_at)}

  defp row_state(_agent, latest_run, issue, _run, _active?, _now),
    do: {:last, issue_label(issue), clock(latest_run.completed_at || latest_run.started_at)}

  defp issue_label(%{identifier: identifier}) when is_binary(identifier), do: identifier
  defp issue_label(_issue), do: "a task"

  defp minutes_since(%DateTime{} = started_at, now),
    do: max(div(DateTime.diff(now, started_at) + 59, 60), 1)

  defp minutes_since(_started_at, _now), do: 1

  # Spec 8.3 Now capsule: a paused run, a paused company, who is working, or what new runs wait for.
  defp capsule(run, company, rows, now, memory_denied?) do
    working = Enum.count(rows, & &1.working?)
    provider_wait = GoalRuns.provider_wait_until(run, now)
    # Nothing resumes or plans in a company that is paused or archived.
    active? = Cympho.Companies.active?(company)

    cond do
      run.status == :paused ->
        %{
          state: :waiting,
          text: "Paused at #{clock(run.paused_at)}",
          sub: paused_sub(finishing_runs(run))
        }

      company.status == "paused" ->
        %{state: :waiting, text: "#{company.name} is paused.", sub: nil}

      working > 0 ->
        %{state: :working, text: "#{working} working", sub: working_sub(rows, active?)}

      active? and match?(%DateTime{}, provider_wait) and
          DateTime.compare(provider_wait, now) == :gt ->
        %{
          state: :waiting,
          text: "Waiting for the model provider. Next try #{clock(provider_wait)}.",
          sub: nil
        }

      memory_denied? ->
        %{state: :waiting, text: "New runs are waiting for memory.", sub: nil}

      true ->
        %{state: :idle, text: "Nobody is working right now.", sub: nil}
    end
  end

  defp finishing_runs(run) do
    from(r in Cympho.HeartbeatEngine.Run,
      join: i in Issue,
      on: i.id == r.issue_id,
      where: r.company_id == ^run.company_id and i.company_id == ^run.company_id,
      where: i.goal_id == ^run.goal_id and r.status == "running",
      select: count(r.id)
    )
    |> Repo.one()
  end

  defp paused_sub(0), do: "The stop date does not move."
  defp paused_sub(1), do: "1 run is finishing."
  defp paused_sub(working), do: "#{working} runs are finishing."

  defp working_sub(rows, active?) do
    ceo = Enum.find(rows, & &1.run_ceo?)

    cond do
      is_nil(ceo) ->
        nil

      ceo.working? and ceo.planning? ->
        "The CEO is planning."

      active? and ceo.agent.status != :paused and ceo.agent.governance_status != "paused" and
          Enum.any?(rows, &(&1.working? and &1.goal_work?)) ->
        "The CEO plans again when this work is done."

      true ->
        nil
    end
  end

  defp tone(:working), do: "c-work"
  defp tone(:waiting), do: "c-wait"
  defp tone(:stopped), do: "c-stop"
  defp tone(:done), do: "c-done"
  defp tone(_kind), do: "c-idle"

  ## ── Shared helpers ────────────────────────────────────────────

  defp day_label(%Date{} = date), do: Calendar.strftime(date, "%a %-d %b")
  defp day_label(%DateTime{} = at), do: Calendar.strftime(at, "%a %-d %b")
  defp day_label(_value), do: ""

  defp clock(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")
  defp clock(_value), do: ""

  ## ── Components ────────────────────────────────────────────────

  attr :goal, :map, required: true
  attr :flash, :map, required: true

  defp launch_head(assigns) do
    ~H"""
    <section class="head" aria-labelledby="gr-h">
      <h1 class="h1 big" id="gr-h">{@goal.title}</h1>
      <p :if={@goal.description not in [nil, ""]} class="sub gr-desc">{@goal.description}</p>
      <div class="chips">
        <span class="tag">{CymphoWeb.GoalLive.Show.goal_type_label(@goal.goal_type)}</span>
        <CymphoWeb.IssueLive.Tasks.priority priority={
          CymphoWeb.GoalLive.Show.priority_atom(@goal.priority)
        } />
        <.pill navigate={~p"/goals/#{@goal.id}/edit"}><.r3_icon name="i-pencil" />Edit goal</.pill>
      </div>
      <.flash_line flash={@flash} />
    </section>
    """
  end

  attr :goal, :map, required: true
  attr :run, :map, required: true
  attr :view, :map, required: true
  attr :flash, :map, required: true

  # Spec 8.3 head: status and day line, the late line, Pause or Resume, Stop last;
  # on the right the Now capsule and the CEO's latest word.
  defp room_head(assigns) do
    ~H"""
    <section class="head rh" data-run-state="room" aria-labelledby="gr-h">
      <div class="rh-l">
        <h1 class="h1 big" id="gr-h">{@goal.title}</h1>
        <p class="sub">
          <span class={["stw", tone(elem(@view.status, 0))]}>
            <.status_word kind={elem(@view.status, 0)} word={elem(@view.status, 1)} />
          </span>
          <span aria-hidden="true"> · </span>day <span class="mono">{elem(@view.days, 0)}</span>
          of <span class="mono">{elem(@view.days, 1)}</span>
          <span aria-hidden="true"> · </span>started {day_label(@run.started_at)},
          <span class="mono">{clock(@run.started_at)}</span>
        </p>
        <p :if={@view.late_min} class="late">
          <.status_word
            kind={:stopped}
            word={"Limit checks have not run for #{@view.late_min} min. Nothing new starts past a limit."}
          />
        </p>
        <div class="chips">
          <.pill :if={@run.status == :running} phx-click="pause_run" phx-value-id={@run.id}>
            <.r3_icon name="i-pause" />Pause run
          </.pill>
          <.pill :if={@run.status == :paused} phx-click="resume_run" phx-value-id={@run.id}>
            Resume run
          </.pill>
          <button
            type="button"
            class="pl warn"
            phx-click="stop_run"
            phx-value-id={@run.id}
            data-confirm="Stop this run? Work under this goal is asked to stop."
          >
            <.r3_icon name="i-halt" />Stop run
          </button>
        </div>
        <.flash_line flash={@flash} />
      </div>
      <div class="rh-r">
        <.now_capsule state={@view.capsule.state}>
          {@view.capsule.text}
          <:sub :if={@view.capsule.sub}>{@view.capsule.sub}</:sub>
        </.now_capsule>
        <figure :if={@view.update} class="upd">
          <blockquote>“{@view.update.body}”</blockquote>
          <figcaption>
            {@view.update.author.name}, CEO<span aria-hidden="true"> · </span>
            <span class="mono">{clock(@view.update.at)}</span>
          </figcaption>
        </figure>
      </div>
    </section>
    """
  end

  attr :goal, :map, required: true
  attr :flash, :map, required: true

  defp report_head(assigns) do
    ~H"""
    <section class="head" data-run-state="report" aria-labelledby="gr-h">
      <h1 class="h1 big" id="gr-h">{@goal.title}</h1>
      <.flash_line flash={@flash} />
    </section>
    """
  end

  attr :form, :any, required: true
  attr :view, :map, required: true

  # Spec 8.2: the Limits ledger on paper, the contract on the ink card with Cancel and Start run.
  defp launch_sheet(assigns) do
    ~H"""
    <.form_pair
      id="goal-run-form"
      for={@form}
      aria-label="Start a run"
      novalidate
      heading="The contract"
      verb={if is_nil(@view.blocker), do: "start"}
      phx-change="validate"
      phx-submit="start_run"
    >
      <.band_card id="gr-lim-t" title="Limits" section_id="goal-run-limits">
        <:header_end>
          <span class="meta">
            {if @view.prefill?, do: "A new run counts from zero.", else: "The CEO cannot change them."}
          </span>
        </:header_end>
        <div class="ledger">
          <div class="lg-hd" aria-hidden="true">
            <span>Limit</span><span>Your number</span><span>What it means</span>
          </div>
          <div class="lgr u" data-limit="max_agents">
            <.input
              field={@form[:max_agents]}
              value={@form.params["max_agents"]}
              type="number"
              label="Most agents"
              min="1"
              inputmode="numeric"
              phx-debounce="300"
              help={@view.seat_help}
            />
            <span class="lg-u" aria-hidden="true">seats</span>
            <ul class="seats" aria-label={@view.seats_label}>
              <li :for={mark <- @view.seat_marks} class={["seat", mark.kind]} title={mark.title}>
                {mark.initials}
              </li>
            </ul>
            <p :if={@view.server_help} class="help lg-srv">{@view.server_help}</p>
          </div>
          <div class="lgr pre" data-limit="spend_limit_usd">
            <.input
              field={@form[:spend_limit_usd]}
              value={@form.params["spend_limit_usd"]}
              label="Spending limit for this goal"
              inputmode="decimal"
              phx-debounce="300"
              help={@view.spend_help}
            />
            <span class="lg-pre" aria-hidden="true">$</span>
          </div>
          <div class="lgr" data-limit="stop_on">
            <.input
              field={@form[:stop_on]}
              value={@form.params["stop_on"]}
              type="date"
              label="Stop on"
              min={@view.tomorrow}
              help={@view.date_help}
            />
          </div>
          <div class="lgr u" data-limit="max_runs">
            <.input
              field={@form[:max_runs]}
              value={@form.params["max_runs"]}
              type="number"
              label="Most runs"
              min="1"
              inputmode="numeric"
              phx-debounce="300"
              help="One agent on one task, once. About 50 per seat."
            />
            <span class="lg-u" aria-hidden="true">runs</span>
          </div>
        </div>
        <div class="cf">
          <p class="help">
            Agents work with full access to their task folder and a shell. Cympho enforces these limits; the operating system does not.
          </p>
        </div>
      </.band_card>

      <:effect>
        <.consequences :if={is_nil(@view.blocker)} rows={@view.contract} />
        <.blocker_note
          :if={@view.blocker}
          blocker={@view.blocker}
          company_name={@view.company_name}
        />
      </:effect>
      <:secondary>
        <.ghost_pill navigate={@view.cancel_navigate} patch={@view.cancel_patch}>Cancel</.ghost_pill>
      </:secondary>
      <:primary :if={is_nil(@view.blocker)}>
        <.primary_pill type="submit" phx-disable-with="Starting…">Start run</.primary_pill>
      </:primary>
    </.form_pair>
    """
  end

  attr :blocker, :any, required: true
  attr :company_name, :string, required: true

  # Spec 8.2 "Cannot start": one note and no primary; Cancel stays.
  defp blocker_note(assigns) do
    ~H"""
    <%= case @blocker do %>
      <% :agents_off -> %>
        <.ink_note>Agents are switched off on this server.</.ink_note>
      <% :company_paused -> %>
        <.ink_note>{@company_name} is paused. Resume it first.</.ink_note>
      <% {:run_open, open_run} -> %>
        <.ink_note>Another goal has a run open.</.ink_note>
        <.text_link navigate={~p"/goals/#{open_run.goal_id}/run"}>Open its control room</.text_link>
      <% {:ceo_paused, ceo} -> %>
        <.ink_note>{ceo.name} is paused. Resume the CEO first.</.ink_note>
        <.text_link navigate={~p"/agents/#{ceo.id}"}>Open {ceo.name}</.text_link>
      <% :no_ceo -> %>
        <.ink_note>This company has no active CEO. Hire or approve one first.</.ink_note>
      <% :forbidden -> %>
        <.ink_note>Only owners, admins, or board members can control runtime.</.ink_note>
    <% end %>
    """
  end
end
