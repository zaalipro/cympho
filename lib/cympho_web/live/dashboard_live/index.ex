defmodule CymphoWeb.DashboardLive.Index do
  use CymphoWeb, :live_view
  alias Cympho.Agents
  alias Cympho.Chat
  alias Cympho.CompanyRBAC
  alias Cympho.Costs
  alias Cympho.Dashboard
  alias Cympho.Companies
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Issues
  alias Cympho.IssueThreadInteractions
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.OwnerAttention
  alias Cympho.RuntimeAdmission
  alias Cympho.RuntimeOperations
  alias CymphoWeb.Events
  alias CymphoWeb.NextStep
  alias CymphoWeb.TeamRail

  import CymphoWeb.Format, only: [money: 1, window: 1]

  @activity_buffer 30
  # Needs you shows the four decisions after the Next step; finished tasks list at most five.
  @needs_rows 4
  @finished_rows 5
  @home_refresh_ms 300
  # Operations anchors the tray itself owns exactly once (Issues footer and
  # Readiness disclosure). Queue/execution projections must not repeat them.
  @tray_owned_diagnostic_paths [
    "/operations#runtime-failures",
    "/operations#owner-signoff-queue"
  ]
  @agent_events [
    :agent_created,
    :agent_updated,
    :agent_deleted,
    :agent_paused,
    :agent_resumed,
    :agent_terminated
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) && socket.assigns[:current_company] do
      # Use Process.send_after (re-scheduled in handle_info) instead of
      # :timer.send_interval — the latter survives socket disconnect and
      # leaks messages into a dead mailbox forever.
      Process.send_after(self(), :refresh, :timer.seconds(30))
      Events.subscribe_to_runs(socket.assigns.current_company.id)

      Phoenix.PubSub.subscribe(
        Cympho.PubSub,
        "company:#{socket.assigns.current_company.id}:company"
      )

      # Live activity ticker — every Activities.log_activity broadcast lands
      # here as {:activity_created, %Activity{}}. We prepend into the same
      # @recent_activities list the template already iterates, capped at
      # @activity_buffer entries to bound the LiveView's diff.
      Phoenix.PubSub.subscribe(
        Cympho.PubSub,
        "company:#{socket.assigns.current_company.id}:activities"
      )

      # Home's team block and paused agents follow the team live; owner-attention
      # changes arrive through UserAuth's subscription.
      Agents.subscribe(socket.assigns.current_company.id)

      # The Hands-off band follows its run: start, pause, resume, end.
      GoalRuns.subscribe(socket.assigns.current_company.id)

      # The phone team block's unread-reply dot follows the user's private chat.
      Chat.subscribe(
        socket.assigns.current_company.id,
        socket.assigns[:current_user] && socket.assigns.current_user.id
      )
    end

    socket =
      socket
      |> assign(:page_title, "Home")
      |> assign(:flash_activity_id, nil)
      |> assign(:home_refresh, nil)
      |> assign_metrics()
      |> assign_home()

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, :timer.seconds(30))
    {:noreply, socket |> assign_metrics() |> assign_home()}
  end

  def handle_info({:company_updated, company}, socket) do
    {:noreply, socket |> assign(:current_company, company) |> assign_metrics() |> assign_home()}
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "run_status"}, socket) do
    # Keep the glanceable metrics fresh when runs change. No per-run toast.
    {:noreply, socket |> assign_metrics() |> schedule_home()}
  end

  def handle_info({:owner_attention_changed, _company_id}, socket),
    do: {:noreply, schedule_home(socket)}

  def handle_info({event, _agent}, socket) when event in @agent_events,
    do: {:noreply, schedule_home(socket)}

  def handle_info({:goal_run_changed, _run_id}, socket),
    do: {:noreply, schedule_home(socket)}

  # A reply lights a team row's dot; reading it clears the dot.
  def handle_info({:agent_chat, _change}, socket),
    do: {:noreply, schedule_home(socket)}

  def handle_info({:company_paused, _company}, socket),
    do: {:noreply, schedule_home(socket)}

  def handle_info({:company_resumed, _company}, socket),
    do: {:noreply, schedule_home(socket)}

  # Company Pause also announces its runtime stop; :company_paused already redraws Home.
  def handle_info({:company_runtime_stopped, _company, _runtime_stop}, socket),
    do: {:noreply, socket}

  def handle_info(:refresh_home, socket),
    do: {:noreply, socket |> assign(:home_refresh, nil) |> assign_home()}

  def handle_info({:activity_created, activity}, socket) do
    entry = activity_to_dashboard_map(activity)

    activities =
      [entry | socket.assigns[:recent_activities] || []]
      |> Enum.uniq_by(& &1.id)
      |> Enum.take(@activity_buffer)

    Process.send_after(self(), {:clear_flash_activity, entry.id}, 800)

    {:noreply,
     socket
     |> assign(:recent_activities, activities)
     # Keep the tray's projected rows in step with the live prepend: the
     # template renders @ops_activity_rows, not @recent_activities directly.
     |> assign(:ops_activity_rows, ops_activity_rows(activities))
     |> assign(:flash_activity_id, entry.id)}
  end

  def handle_info({:clear_flash_activity, id}, socket) do
    if socket.assigns[:flash_activity_id] == id do
      {:noreply, assign(socket, :flash_activity_id, nil)}
    else
      {:noreply, socket}
    end
  end

  # Defensive catch-all: an unrecognized message must never crash the dashboard.
  def handle_info(msg, socket) do
    require Logger
    Logger.warning("Unhandled message in DashboardLive.Index", message: inspect(msg))
    {:noreply, socket}
  end

  # Mirrors Cympho.Dashboard.activity_to_map/1 — kept inline so the LiveView
  # can convert PubSub-broadcast structs to the same shape the template
  # already renders from `Dashboard.summary`. Update both when the shape
  # changes.
  defp activity_to_dashboard_map(activity) do
    %{
      id: activity.id,
      actor_type: activity.actor_type,
      actor_id: activity.actor_id,
      action: activity.action,
      issue_id: activity.issue_id,
      metadata: activity.metadata,
      inserted_at: activity.inserted_at
    }
  end

  @impl true
  def handle_event("low_power_company", _params, socket) do
    with company when not is_nil(company) <- current_company(socket),
         :ok <- authorize_runtime_control(socket, company),
         {:ok, updated} <- Companies.enter_low_power_mode(company, "Low power from dashboard") do
      {:noreply,
       socket
       |> assign(:current_company, updated)
       |> assign_metrics()
       |> push_event("toast", %{message: "Low power enabled", type: "info"})}
    else
      {:error, :forbidden} -> deny_runtime_control(socket)
      _ -> {:noreply, socket}
    end
  end

  def handle_event("pause_company", _params, socket) do
    with company when not is_nil(company) <- current_company(socket),
         :ok <- authorize_runtime_control(socket, company),
         {:ok, updated} <- Companies.pause_company(company, "Paused from dashboard") do
      {:noreply,
       socket
       |> assign(:current_company, updated)
       |> assign_metrics()
       |> push_event("toast", %{message: "Autonomy paused", type: "warning"})}
    else
      {:error, :forbidden} -> deny_runtime_control(socket)
      _ -> {:noreply, socket}
    end
  end

  def handle_event("resume_company", _params, socket) do
    with company when not is_nil(company) <- current_company(socket),
         :ok <- authorize_runtime_control(socket, company),
         {:ok, updated} <- Companies.resume_company(company) do
      _ = Dispatcher.poll_now()

      {:noreply,
       socket
       |> assign(:current_company, updated)
       |> assign_metrics()
       |> push_event("toast", %{message: "Autonomy resumed", type: "success"})}
    else
      {:error, :forbidden} -> deny_runtime_control(socket)
      _ -> {:noreply, socket}
    end
  end

  def handle_event("resume_agent", %{"id" => id}, socket) do
    with %{id: company_id} <- socket.assigns[:current_company],
         {:ok, agent} <- Agents.get_company_agent(company_id, id),
         {:ok, agent} <- Agents.resume_agent(agent) do
      {:noreply,
       socket
       |> assign_home()
       |> push_event("toast", %{message: "#{agent.name} can take new work.", type: "success"})}
    else
      _ ->
        {:noreply,
         push_event(socket, "toast", %{message: "Could not resume that agent.", type: "error"})}
    end
  end

  def handle_event("pause_run", %{"id" => id}, socket) do
    run_control(
      socket,
      id,
      &GoalRuns.pause/2,
      "Run paused. Work in flight finishes; nothing new starts under this goal."
    )
  end

  def handle_event("resume_run", %{"id" => id}, socket),
    do: run_control(socket, id, &GoalRuns.resume/2, "Run resumed.")

  def handle_event("stop_run", %{"id" => id}, socket) do
    run_control(socket, id, &GoalRuns.stop/2, "Run stopped.")
  end

  def handle_event("respond_questions", params, socket) do
    with {:ok, id, answer} <- NextStep.answer_from_params(params),
         {:ok, interaction} <- scoped_question(socket, id),
         {:ok, _resolved} <-
           IssueThreadInteractions.resolve_interaction(interaction, %{
             "status" => :responded,
             "resolved_by_user_id" =>
               socket.assigns[:current_user] && socket.assigns.current_user.id,
             "response" => answer
           }) do
      {:noreply,
       socket
       |> assign_home()
       |> push_event("toast", %{message: "Answer sent.", type: "success"})}
    else
      {:error, :empty} ->
        {:noreply,
         push_event(socket, "toast", %{
           message: "Choose an answer or write your own.",
           type: "error"
         })}

      _ ->
        {:noreply,
         push_event(socket, "toast", %{message: "Could not send this answer.", type: "error"})}
    end
  end

  def handle_event("accept_owner_verification", %{"issue-id" => issue_id}, socket) do
    with {:ok, issue} <- scoped_issue(socket, issue_id),
         {:ok, _issue} <-
           Issues.accept_owner_verification(issue, actor: socket.assigns[:current_user]) do
      {:noreply,
       socket
       |> assign_metrics()
       |> assign_home()
       |> push_event("toast", %{message: "CEO owner update accepted", type: "success"})}
    else
      {:error, :blocked_by_active_issues} ->
        {:noreply,
         push_event(socket, "toast", %{
           message: "Issue is blocked by active work",
           type: "error"
         })}

      {:error, :not_owner_verification} ->
        {:noreply,
         push_event(socket, "toast", %{
           message: "Issue is not waiting on owner verification",
           type: "error"
         })}

      {:error, :not_found} ->
        {:noreply,
         push_event(socket, "toast", %{message: "Issue not found for this company", type: "error"})}

      _ ->
        {:noreply,
         push_event(socket, "toast", %{message: "Could not accept CEO update", type: "error"})}
    end
  end

  def handle_event("request_owner_revision", %{"issue-id" => issue_id}, socket) do
    with {:ok, issue} <- scoped_issue(socket, issue_id),
         {:ok, _issue} <-
           Issues.request_owner_verification_revision(issue, actor: socket.assigns[:current_user]) do
      {:noreply,
       socket
       |> assign_metrics()
       |> assign_home()
       |> push_event("toast", %{message: "CEO revision queued", type: "success"})}
    else
      {:error, :blocked_by_active_issues} ->
        {:noreply,
         push_event(socket, "toast", %{
           message: "Issue is blocked by active work",
           type: "error"
         })}

      {:error, :not_owner_verification} ->
        {:noreply,
         push_event(socket, "toast", %{
           message: "Issue is not waiting on owner verification",
           type: "error"
         })}

      {:error, :not_found} ->
        {:noreply,
         push_event(socket, "toast", %{message: "Issue not found for this company", type: "error"})}

      _ ->
        {:noreply,
         push_event(socket, "toast", %{message: "Could not request CEO revision", type: "error"})}
    end
  end

  defp assign_metrics(socket) do
    company_id = socket.assigns[:current_company] && socket.assigns.current_company.id
    # Compute the runtime snapshot once per refresh and share it with the
    # summary (which feeds it into autonomy readiness) — previously the LiveView
    # and Dashboard.summary each recomputed RuntimeOperations.snapshot.
    operations = RuntimeOperations.snapshot(company_id)

    summary =
      if company_id,
        do: Dashboard.summary(company_id, operations),
        else: Dashboard.empty_summary()

    company = current_company(socket)

    queued_todo = status_count(summary.issue_status_counts, :todo)
    queued_in_review = status_count(summary.issue_status_counts, :in_review)
    queued = queued_todo + queued_in_review

    running = status_count(summary.issue_status_counts, :in_progress)
    blocked = status_count(summary.issue_status_counts, :blocked)
    queue_actions = summary |> next_actions(company, operations) |> sort_by_urgency()
    # Diagnostics are reachable once on Home: the Issues footer owns
    # /operations#runtime-failures and the Readiness disclosure owns
    # /operations#owner-signoff-queue, so the setup/later queue drops any
    # action whose destination is one of those two anchors (the failure is
    # already an Issues row; the signoff decision is the Next step and the
    # Readiness row). Everything else keeps its real path.
    queue_actions =
      Enum.reject(queue_actions, &(&1 && &1.path in @tray_owned_diagnostic_paths))

    socket
    |> assign(:company, company)
    |> assign(:runtime_controls_allowed, runtime_control_allowed?(socket, company))
    |> assign(:autonomy_status, autonomy_status(company))
    |> assign(:runtime_enabled?, Dispatcher.enabled?())
    |> assign(:operating_mode, operating_mode(company))
    |> assign(:needs_you_actions, Enum.take(queue_actions, 3))
    |> assign(:later_actions, Enum.drop(queue_actions, 3))
    |> assign(:agent_rollup, agent_rollup(summary.agent_status_counts))
    |> assign(:ceo_command_lane, ceo_command_lane(operations.ceo_flow))
    |> assign(:owner_signoff_decision, owner_signoff_decision(operations.owner_signoffs))
    |> assign(:execution_health, execution_health(summary, operations))
    |> assign(:queued_work, queued)
    |> assign(:queued_todo, queued_todo)
    |> assign(:queued_in_review, queued_in_review)
    |> assign(:running_work, running)
    |> assign(:blocked_work, blocked)
    |> assign(:start_notice, start_notice(company, operations.services))
    |> assign(:active_agents, summary.active_agents)
    |> assign(:total_agents, summary.total_agents)
    |> assign(:active_agent_list, summary.active_agent_list)
    |> assign(:agent_status_counts, summary.agent_status_counts)
    |> assign(:issue_status_counts, summary.issue_status_counts)
    |> assign(:throughput, summary.throughput)
    |> assign(:bottlenecks, summary.bottlenecks)
    |> assign(:routine_health, summary.routine_health)
    |> assign(:recent_activities, summary.recent_activities)
    |> assign(:ops_failures, operations.recent_failures || [])
    |> assign(:ops_guide_gaps, guide_gaps(operations))
    # Projected once per render so the tray's emptiness checks and row loops
    # can never disagree with each other.
    |> assign(
      :ops_exception_rows,
      ops_exception_rows(%{
        start_notice: start_notice(company, operations.services),
        ops_failures: operations.recent_failures || [],
        ops_guide_gaps: guide_gaps(operations)
      })
    )
    |> assign(:ops_activity_rows, ops_activity_rows(summary.recent_activities))
    |> assign(:ops_readiness_checks, ops_readiness_checks(summary.autonomy_readiness))
    |> assign(:recent_inbox, summary.recent_inbox)
    |> assign(:cost_summary, summary.cost_summary)
    |> assign(:runtime_capacity, summary.runtime_capacity)
    |> assign(:goal_alignment, summary.goal_alignment)
    |> assign(:autonomy_readiness, summary.autonomy_readiness)
    |> assign(:patrol_summary, summary.patrol_summary)
  end

  # The r3 Home (plan P1): the Next step and Needs you in the owner's order, the
  # last 24 hours, the limit line and the phone team block. Company-scoped reads.

  # --- Operations tray (Task 5) -------------------------------------
  # Presentation only: every row below is projected from assigns the mount
  # already computed (the runtime snapshot and the dashboard summary). No new
  # queries — a guide gap is a prompt-radar watchlist entry or a prompt
  # contract failure, named by its real owner and linked to its Operations
  # anchor; a readiness check is a signal that is not healthy yet.
  defp guide_gaps(operations) do
    radar = Map.get(operations, :prompt_radar) || %{watchlist: []}
    contract = Map.get(operations, :contract_failures) || %{entries: []}

    from_radar =
      (radar.watchlist || [])
      |> Enum.take(8)
      |> Enum.map(fn entry ->
        gaps = entry |> Map.get(:top_gaps, []) |> Enum.map(& &1.label) |> Enum.reject(&is_nil/1)

        %{
          kind: :guide,
          title: "Guide gaps — #{Map.get(entry, :name)}",
          detail:
            case gaps do
              [] -> Map.get(entry, :summary) || Map.get(entry, :status_label) || ""
              _ -> Enum.join(gaps, " · ")
            end,
          path: "/operations#prompt-drift-radar",
          action: "Inspect"
        }
      end)

    from_contract =
      (contract.entries || [])
      |> Enum.take(8)
      |> Enum.map(fn entry ->
        %{
          kind: :contract,
          title:
            "Contract gap — #{Map.get(entry, :issue_identifier)} #{Map.get(entry, :issue_title)}",
          detail: Map.get(entry, :recommendation) || Map.get(entry, :summary) || "",
          path: "/operations#prompt-contract-health",
          action: "Inspect"
        }
      end)

    from_radar ++ from_contract
  end

  defp ops_exception_rows(assigns) do
    start =
      if assigns[:start_notice] do
        [
          %{
            kind: "start",
            title: "Automatic starts need attention",
            detail: start_notice_detail(assigns.start_notice),
            path: "/operations",
            action: "Open Operations"
          }
        ]
      else
        []
      end

    failures =
      Enum.map(assigns[:ops_failures] || [], fn failure ->
        id = Map.get(failure, :issue) && Map.get(failure.issue, :identifier)

        title =
          cond do
            is_binary(id) and id != "" -> "Run failed — #{id}"
            true -> "Run failed — #{Map.get(failure, :title) || "run"}"
          end

        %{
          kind: "failure",
          title: title,
          detail: Map.get(failure, :hint) || Map.get(failure, :title) || "",
          path: Map.get(failure, :target_path),
          action: "Open"
        }
      end)

    gaps =
      Enum.map(assigns[:ops_guide_gaps] || [], fn gap ->
        %{
          # guide_gaps/1 tags rows :guide (radar) vs :contract; the tray
          # carries both kinds so each projection is assertable on its own.
          kind: to_string(Map.get(gap, :kind, :guide)),
          title: Map.get(gap, :title),
          detail: Map.get(gap, :detail),
          path: Map.get(gap, :path),
          action: Map.get(gap, :action, "Inspect")
        }
      end)

    start ++ failures ++ gaps
  end

  defp ops_readiness_checks(readiness) do
    readiness_cards(readiness)
    |> Enum.reject(&(&1.level == :healthy))
    |> Enum.map(fn signal ->
      %{
        label: signal.label,
        health_label: signal.health_label,
        detail: readiness_card_detail(signal),
        path: signal.path,
        action: Map.get(signal, :action_label, "Open")
      }
    end)
  end

  defp ops_activity_rows(activities) do
    activities
    |> Enum.take(3)
    |> Enum.map(fn activity ->
      %{
        id: activity.id,
        label: activity_label(activity.action),
        issue_id: activity.issue_id,
        at: activity.inserted_at
      }
    end)
  end

  defp assign_home(socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} ->
        user = socket.assigns[:current_user]
        now = DateTime.utc_now()

        items =
          company_id
          |> OwnerAttention.list_items(user, order: :owner)
          |> with_signoff(socket.assigns[:owner_signoff_decision])
          |> OwnerAttention.owner_order()

        day_start = DateTime.add(now, -86_400, :second)
        finished = Issues.list_completed_since(company_id, day_start)
        team = TeamRail.rows(company_id, user, detail: true)

        assign(socket,
          now: now,
          day_start: day_start,
          next_item: List.first(items),
          needs: items |> Enum.drop(1) |> Enum.take(@needs_rows),
          needs_more: max(length(items) - 1 - @needs_rows, 0),
          agent_names: Map.new(team, &{&1.id, &1.name}),
          team: team,
          finished_count: length(finished),
          finished: finished |> Enum.take(@finished_rows) |> Enum.reverse(),
          spent_today: Costs.summary(company_id, 1).total_cost,
          spending: TeamRail.spending(company_id),
          hands_off: hands_off(socket, company_id, team, now)
        )

      _ ->
        now = DateTime.utc_now()

        assign(socket,
          now: now,
          day_start: DateTime.add(now, -86_400, :second),
          next_item: nil,
          needs: [],
          needs_more: 0,
          agent_names: %{},
          team: [],
          finished_count: 0,
          finished: [],
          spent_today: Decimal.new(0),
          spending: nil,
          hands_off: nil
        )
    end
  end

  # "07:40 Tue": the ends of Home's 24-hour window.
  defp clock_day(at), do: Calendar.strftime(at, "%H:%M %a")

  # What the automatic-start trouble means and what to do next, without
  # implying the work already running has stopped.
  defp start_notice_detail(:disabled),
    do:
      "The dispatcher is disabled, so queued tasks will not start on their own. Running work keeps going. Open Operations to turn automatic starts back on."

  defp start_notice_detail(:not_running),
    do:
      "A service needed to start tasks is not running, so queued tasks may wait. Running work keeps going. Open Operations to restart it."

  defp start_notice_detail(:degraded),
    do:
      "A service needed to start tasks needs attention, so queued tasks may wait. Running work keeps going. Open Operations to fix it."

  defp start_notice_detail(_), do: ""

  # The Hands-off band (spec 8.5): the company's open run and the numbers it
  # draws. nil with no open run, so Home is as before. The goal is read
  # company-scoped; a run without a goal of this company draws no band.
  # Working counts the rows the team rail says Working (TeamRail.rows/3); a
  # terminated row is not counted even if its retained heartbeat still says
  # running.
  defp hands_off(socket, company_id, team, now) do
    with %GoalRun{} = run <- GoalRuns.active_run(company_id),
         {:ok, goal} <- Goals.get_company_goal(company_id, run.goal_id) do
      run = %{run | goal: goal}
      usage = GoalRuns.usage(run)
      {day, days} = GoalRun.days(run, now)

      percent =
        if Decimal.gte?(usage.spent, run.spend_limit_usd) do
          Decimal.new(100)
        else
          usage.spent |> Decimal.div(run.spend_limit_usd) |> Decimal.mult(100)
        end

      %{
        run: run,
        day: day,
        days: days,
        seats: usage.seats,
        working: Enum.count(team, &(&1.kind == :working)),
        spent: usage.spent,
        percent: percent,
        state: hands_off_state(run, socket.assigns.company, now),
        late: hands_off_late(run, now),
        activation?: GoalRuns.activation_enabled?()
      }
    else
      _ -> nil
    end
  end

  # The band's state line (spec 8.5), at most one: the run's pause, a paused
  # company, a future provider estimate, or a recent memory denial.
  defp hands_off_state(%{status: :paused, paused_at: paused_at}, _company, _now),
    do: {:stopped, "Paused at #{Calendar.strftime(paused_at, "%H:%M")}"}

  defp hands_off_state(_run, %{status: "paused"} = company, _now),
    do: {:stopped, "#{company.name} is paused."}

  defp hands_off_state(run, _company, now) do
    next_try = GoalRuns.provider_wait_until(run, now)

    cond do
      not is_nil(next_try) and DateTime.compare(next_try, now) == :gt ->
        {:waiting,
         "Waiting for the model provider. Next try #{Calendar.strftime(next_try, "%H:%M")}."}

      GoalRuns.memory_denied?(RuntimeAdmission.snapshot()) ->
        {:waiting, "New runs are waiting for memory."}

      true ->
        nil
    end
  end

  # Spec 8.3 "Checks late": no tick start recorded for over 15 minutes.
  defp hands_off_late(run, now) do
    if GoalRuns.checks_late?(run, now) do
      minutes = DateTime.diff(now, run.last_ticked_at || run.started_at, :minute)
      "Limit checks have not run for #{minutes} min. Nothing new starts past a limit."
    end
  end

  # Owner-attention messages and team changes can come in bursts.
  defp schedule_home(%{assigns: %{home_refresh: nil}} = socket) do
    assign(socket, :home_refresh, Process.send_after(self(), :refresh_home, @home_refresh_ms))
  end

  defp schedule_home(socket), do: socket

  # A CEO's owner sign-off is a decision on work: its task (blocked, so already
  # one Needs-you row) is drawn as a review the owner accepts or sends back. A
  # question or a paused agent on that task keeps its own row: that comes first.
  defp with_signoff(items, %{issue_id: issue_id} = decision) when is_binary(issue_id) do
    key = "issue:#{issue_id}"

    Enum.map(items, fn
      %{dedup_key: ^key, kind: kind} = item when kind not in [:interaction, :agent_paused] ->
        %{
          item
          | kind: :review_queue,
            inserted_at: decision.inserted_at || item.inserted_at
        }
        |> Map.put(:signoff, decision)

      item ->
        item
    end)
  end

  defp with_signoff(items, _decision), do: items

  defp scoped_question(socket, id) do
    with %{id: company_id} <- socket.assigns[:current_company],
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, interaction} <- IssueThreadInteractions.get_interaction(id),
         :ask_user_questions <- interaction.kind,
         {:ok, _issue} <- Issues.get_company_issue(company_id, interaction.issue_id) do
      {:ok, interaction}
    else
      _ -> {:error, :not_found}
    end
  end

  # The Hands-off band's controls act only on the company's open run with this
  # id; GoalRuns checks the user may control runtime (CompanyRBAC.manager?/2).
  defp run_control(socket, id, fun, message) do
    with %{id: company_id} <- socket.assigns[:current_company],
         %{id: _} = user <- socket.assigns[:current_user],
         %{id: ^id} = run <- GoalRuns.active_run(company_id),
         {:ok, _run} <- fun.(run, user) do
      {:noreply,
       socket
       |> assign_home()
       |> push_event("toast", %{message: message, type: "success"})}
    else
      {:error, :forbidden} ->
        deny_runtime_control(socket)

      {:error, :goal_runs_off} ->
        {:noreply,
         socket
         |> assign_home()
         |> push_event("toast", %{
           message: "Hands-off runs are turned off on this server.",
           type: "error"
         })}

      _ ->
        {:noreply,
         socket
         |> assign_home()
         |> push_event("toast", %{message: "Could not change the run.", type: "error"})}
    end
  end

  defp current_company(socket) do
    case socket.assigns[:current_company] do
      %{id: id} = company ->
        try do
          Companies.get_company!(id)
        rescue
          _ -> company
        end

      _ ->
        nil
    end
  end

  defp authorize_runtime_control(socket, company) do
    if runtime_control_allowed?(socket, company), do: :ok, else: {:error, :forbidden}
  end

  defp runtime_control_allowed?(
         %{assigns: %{current_user: %{id: user_id}}},
         %{id: company_id}
       )
       when is_binary(user_id) and is_binary(company_id) do
    CompanyRBAC.manager?(user_id, company_id)
  end

  defp runtime_control_allowed?(_socket, _company), do: false

  defp deny_runtime_control(socket) do
    {:noreply,
     socket
     |> assign(:runtime_controls_allowed, false)
     |> push_event("toast", %{
       message: "Only owners, admins, or board members can control runtime.",
       type: "error"
     })}
  end

  defp scoped_issue(socket, issue_id) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Issues.get_company_issue(company_id, issue_id)
      _ -> {:error, :not_found}
    end
  end

  defp status_count(counts, status) do
    counts
    |> Enum.find_value(0, fn
      %{status: ^status, count: count} -> count
      _ -> nil
    end)
  end

  # Automatic-start trouble from the operations snapshot alone: the
  # dispatcher itself disabled or not running, then any service the
  # dispatcher requires. Optional automation gaps never warn here, and a
  # paused company never borrows the dispatcher's trouble as its own — its
  # pause is the separate company state Home already leads with.
  defp start_notice(%{status: "paused"}, _services), do: nil
  defp start_notice(nil, _services), do: nil

  defp start_notice(_company, services) do
    dispatcher = Enum.find(services, &(&1.key == :dispatcher))

    cond do
      is_nil(dispatcher) ->
        nil

      dispatcher.status == :disabled ->
        :disabled

      dispatcher.status == :not_running ->
        :not_running

      Enum.any?(
        services,
        &(&1.required_for_dispatch? and &1.key != :dispatcher and
              &1.status in [:disabled, :not_running])
      ) ->
        :degraded

      true ->
        nil
    end
  end

  defp autonomy_status(%{status: "paused"}), do: :paused
  defp autonomy_status(%{status: "active"}), do: :active
  defp autonomy_status(_), do: :unconfigured

  defp operating_mode(company) do
    cond do
      not Dispatcher.enabled?() ->
        :review

      autonomy_status(company) == :active and Companies.low_power?(company) ->
        :low_power

      autonomy_status(company) == :active ->
        :autonomous

      autonomy_status(company) == :paused ->
        :paused

      true ->
        :setup
    end
  end

  defp next_actions(summary, company, operations) do
    company_status = autonomy_status(company)
    runtime_enabled? = Dispatcher.enabled?()

    queued =
      status_count(summary.issue_status_counts, :todo) +
        status_count(summary.issue_status_counts, :in_review)

    running = status_count(summary.issue_status_counts, :in_progress)
    blocked = status_count(summary.issue_status_counts, :blocked)
    agents = summary.total_agents
    alignment = summary.goal_alignment
    patrol = summary.patrol_summary || %{}

    [
      owner_signoff_action(operations.owner_signoffs),
      board_approval_action(company),
      ceo_outcome_attention_action(operations.ceo_outcomes),
      stale_review_nudge_action(operations.review_nudges),
      goal_alignment_action(alignment),
      cost_control_action(summary.cost_summary),
      paperclip_readiness_action(summary.autonomy_readiness),
      stuck_work_action(patrol),
      if(length(operations.recent_failures) > 0,
        do: %{
          label: "Some runs failed",
          detail:
            "#{length(operations.recent_failures)} recent #{pluralize(length(operations.recent_failures), "run")} failed — worth a look.",
          action: "Open failures",
          path: "/operations#runtime-failures",
          tone: :danger,
          icon: "hero-exclamation-triangle-mini"
        }
      ),
      if(!runtime_enabled?,
        do: %{
          label: "Review mode is on",
          detail: "Nothing runs or spends money — it is safe to inspect and edit the company.",
          action: "Go live when ready",
          path: "/operations#runtime-launch-checklist",
          tone: :attention,
          icon: "hero-pause-circle-mini"
        }
      ),
      if(company_status == :unconfigured,
        do: %{
          label: "Finish company setup",
          detail: "Set a goal and build your team — setup takes a couple of minutes.",
          action: "Open setup",
          path: "/onboarding",
          tone: :attention,
          icon: "hero-sparkles-mini"
        }
      ),
      if(agents == 0,
        do: %{
          label: "Hire your first agents",
          detail: "Start with a CEO, a CTO, and an engineer — they take it from there.",
          action: "Create agents",
          path: "/agents/new",
          tone: :attention,
          icon: "hero-user-plus-mini"
        }
      ),
      if(blocked > 0,
        do: %{
          label: "#{blocked} blocked #{pluralize(blocked, "issue")}",
          detail: "Blocked work needs an owner decision before agents can continue.",
          action: "Review blockers",
          path: "/kanban",
          tone: :danger,
          icon: "hero-hand-raised-mini"
        }
      ),
      if(runtime_enabled? and queued > 0 and running == 0,
        do: %{
          label: "Queued work is waiting",
          detail: "#{queued} #{pluralize(queued, "issue")} can be picked up by available agents.",
          action: "Open board",
          path: "/kanban",
          tone: :brand,
          icon: "hero-clock-mini"
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] ->
        [
          %{
            label: "All steady",
            detail: "Nothing urgent. Agents are working — check the board if you're curious.",
            action: "Open board",
            path: "/kanban",
            tone: :ok,
            icon: "hero-check-circle-mini"
          }
        ]

      actions ->
        actions
    end
  end

  # Patrol stuck_count covers in_progress / in_review / blocked past thresholds.
  # Without this, Needs you can show all-clear while the patrol panel reports stalls.
  defp stuck_work_action(%{stuck_count: stuck_count} = patrol)
       when is_integer(stuck_count) and stuck_count > 0 do
    issues = List.wrap(Map.get(patrol, :issues))
    first = List.first(issues)
    titles = issues |> Enum.map(&Map.get(&1, :title)) |> Enum.reject(&(&1 in [nil, ""]))
    named = titles |> Enum.take(2) |> Enum.join(", ")
    more = max(stuck_count - min(length(titles), 2), 0)

    detail =
      cond do
        named != "" and more > 0 ->
          "#{named} and #{more} more #{pluralize(more, "task")} stalled past patrol thresholds."

        named != "" ->
          "#{named} #{if length(titles) == 1, do: "has", else: "have"} stalled past patrol thresholds."

        true ->
          "#{stuck_count} #{pluralize(stuck_count, "task")} stalled past patrol thresholds."
      end

    path =
      case first do
        %{id: id} when is_binary(id) -> "/issues/#{id}"
        _ -> "/inbox?status=action"
      end

    %{
      label: "#{stuck_count} stuck #{pluralize(stuck_count, "task")}",
      detail: detail,
      action: if(stuck_count == 1, do: "Open stuck task", else: "Review stuck work"),
      path: path,
      tone: :danger,
      icon: "hero-exclamation-circle-mini"
    }
  end

  defp stuck_work_action(_patrol), do: nil

  # Pending board approvals surface here (Home's Advanced queue; the Next step and
  # Needs you list each vote) so the owner never loses sight of them once the
  # Approvals nav item is tucked into advanced mode.
  defp board_approval_action(company) do
    company_id = company && Map.get(company, :id)

    with true <- is_binary(company_id),
         count when count > 0 <- Cympho.BoardApprovals.count_pending_for_company(company_id) do
      %{
        label: "#{count} #{pluralize(count, "approval")} waiting",
        detail: "Agent actions need your sign-off before they can run.",
        action: "Review approvals",
        path: "/inbox?status=action",
        tone: :attention,
        icon: "hero-hand-thumb-up-mini"
      }
    else
      _ -> nil
    end
  end

  defp ceo_command_lane(%{next_action: next_action} = flow) do
    next_action = next_action || %{}
    stage = Map.get(flow, :stage)
    summary = Map.get(flow, :summary, "Open Operations to inspect the CEO flow.")

    %{
      stage: stage,
      label: Map.get(flow, :label, "CEO flow"),
      summary: compact_lane_summary(summary),
      summary_detail: summary,
      action_label: Map.get(next_action, :label, "Open Operations"),
      action_path: dashboard_operations_path(Map.get(next_action, :path)),
      action_tone: Map.get(next_action, :tone, :ok),
      candidate: dashboard_ceo_command_candidate(stage, flow),
      steps: flow |> Map.get(:steps, []) |> Enum.take(4)
    }
  end

  defp ceo_command_lane(_flow), do: nil

  # Operations tells the whole CEO-flow story; Home gets one line. The stage
  # badge beside the sentence already says "Setup blocked", so the lead-in is
  # dropped and only the cause survives. The full sentence stays on the
  # paragraph's title attribute.
  defp compact_lane_summary("The next CEO launch is blocked: " <> cause), do: cause
  defp compact_lane_summary(summary), do: summary

  defp dashboard_ceo_command_candidate(stage, flow)
       when stage in [:brief_repair, :launch_ready, :blocked] do
    Map.get(flow, :primary_candidate)
  end

  defp dashboard_ceo_command_candidate(:attention, flow) do
    candidate = Map.get(flow, :primary_candidate)

    if Map.get(flow, :attention_count, 0) == 0 and
         get_in(candidate || %{}, [:preflight_status]) == :attention do
      candidate
    else
      nil
    end
  end

  defp dashboard_ceo_command_candidate(_stage, _flow), do: nil

  # Tray-owned anchors stay reachable once on Home: the Readiness disclosure
  # already links the signoff queue, so the CEO lane's signoff action keeps
  # its label but lands on Operations itself (same rule as the
  # execution-health row and the filtered setup/later queue).
  # RuntimeOperations emits bare anchors ("#owner-signoff-queue"); normalize
  # to the full Operations path first, then apply the tray-owned rule.
  defp dashboard_operations_path(nil), do: "/operations"

  defp dashboard_operations_path("#" <> _ = path) do
    full_path = "/operations#{path}"
    if full_path in @tray_owned_diagnostic_paths, do: "/operations", else: full_path
  end

  defp dashboard_operations_path(path) when is_binary(path) do
    if path in @tray_owned_diagnostic_paths, do: "/operations", else: path
  end

  defp dashboard_operations_path(_path), do: "/operations"

  defp owner_signoff_decision(%{entries: [entry | _]}), do: entry
  defp owner_signoff_decision(_owner_signoffs), do: nil

  # Stable-sort the queue so the eye lands on true urgency first: danger,
  # then attention, then ready/steady. Original order is preserved within
  # each tone.
  defp sort_by_urgency(actions) do
    Enum.sort_by(actions, &tone_rank(Map.get(&1, :tone, :ok)))
  end

  defp tone_rank(:danger), do: 0
  defp tone_rank(:attention), do: 1
  defp tone_rank(:success), do: 2
  defp tone_rank(:brand), do: 3
  defp tone_rank(_tone), do: 4

  # Roll agent statuses up into one glanceable health line.
  defp agent_rollup(counts) do
    running = status_count(counts, :running)
    idle = status_count(counts, :idle)
    error = status_count(counts, :error)

    {level, headline} =
      cond do
        error > 0 -> {:error, "#{error} #{pluralize(error, "agent")} hit an error"}
        running > 0 -> {:running, "#{running} #{pluralize(running, "agent")} working now"}
        idle > 0 -> {:idle, "All agents idle and ready"}
        true -> {:none, "No agents on the roster yet"}
      end

    %{running: running, idle: idle, error: error, level: level, headline: headline}
  end

  def rollup_dot_class(:error), do: "bg-brand"
  def rollup_dot_class(:running), do: "bg-teal-300"
  def rollup_dot_class(:idle), do: "bg-green-400"
  def rollup_dot_class(_), do: "bg-gray-500"

  def rollup_pulse_color(:error), do: "rgba(217, 119, 87, 0.55)"
  def rollup_pulse_color(:running), do: "rgba(93, 184, 166, 0.6)"
  def rollup_pulse_color(_), do: "rgba(148, 163, 184, 0.35)"

  def mode_description(:review),
    do: "Look around and make changes — nothing runs or spends money yet."

  def mode_description(:autonomous),
    do: "Agents are live and picking up work on their own."

  def mode_description(:low_power),
    do: "Agents are live, but only urgent work runs automatically."

  def mode_description(:paused), do: "Agents are paused. Your work is safe and still here."
  def mode_description(_), do: "Finish setup to give your agents a goal and a team."

  defp advanced_action_path(action) when is_map(action) do
    Map.get(action, :path, "/operations")
  end

  defp advanced_action_path(_), do: "/operations"

  attr :ho, :map, required: true, doc: "hands_off/4"
  attr :controls, :boolean, default: false, doc: "the user may control runtime"

  # Hands-off (spec 8.5): the open run on Home. No strip and no primary; Pause
  # and Stop live here so a phone, whose rail is hidden, can reach them.
  defp hands_off_band(assigns) do
    ~H"""
    <.band_card id="hof-t" title="Hands-off" section_id="hands-off">
      <:header_end>
        <.text_link navigate={"/goals/#{@ho.run.goal_id}/run?from=/"}>
          Open the control room
        </.text_link>
      </:header_end>
      <div class="hof-g">
        <.link class="hof-t" navigate={"/goals/#{@ho.run.goal_id}?from=/"}>
          {@ho.run.goal.title}
        </.link>
        <p class="hof-m mono">
          <span>
            Day {@ho.day} of {@ho.days} · {@ho.seats} of {@ho.run.max_agents} {pluralize(
              @ho.run.max_agents,
              "seat"
            )} ·
          </span>
          <span :if={@ho.working > 0} class="wk">
            <.status_glyph kind={:working} color={false} />{@ho.working} working
          </span>
          <span :if={@ho.working == 0}>0 working</span>
        </p>
        <p :if={@ho.state} class="hof-st">
          <.status_glyph kind={elem(@ho.state, 0)} />{elem(@ho.state, 1)}
        </p>
        <p :if={@ho.late} class="hof-st"><.status_glyph kind={:stopped} />{@ho.late}</p>
      </div>
      <div class="lim">
        <p class="lim-line">
          <b class="mono">{money(@ho.spent)}</b>
          of <span class="mono">{money(@ho.run.spend_limit_usd)}</span>
          spent on this goal
        </p>
        <.tick_meter percent={@ho.percent} />
      </div>
      <div class="hof-f">
        <p class="lim-line">
          Stops at <span class="mono">{money(@ho.run.spend_limit_usd)}</span>,
          after <span class="mono">{@ho.run.max_runs}</span>
          {pluralize(@ho.run.max_runs, "run")} or on {Calendar.strftime(@ho.run.stop_on, "%a %-d %b")}.
        </p>
        <div :if={@controls} class="hof-acts">
          <.pill :if={@ho.run.status == :running} phx-click="pause_run" phx-value-id={@ho.run.id}>
            <.r3_icon name="i-pause" />Pause run
          </.pill>
          <.pill
            :if={@ho.run.status == :paused and @ho.activation?}
            phx-click="resume_run"
            phx-value-id={@ho.run.id}
          >
            Resume run
          </.pill>
          <button
            type="button"
            class="pl warn"
            phx-click="stop_run"
            phx-value-id={@ho.run.id}
            data-confirm="Stop this run? Work under this goal is asked to stop."
          >
            <.r3_icon name="i-halt" />Stop run
          </button>
        </div>
      </div>
    </.band_card>
    """
  end

  defp ceo_outcome_attention_action(%{counts: %{attention: attention}})
       when is_integer(attention) and attention > 0 do
    %{
      label: "CEO outcomes need attention",
      detail:
        "#{attention} CEO #{pluralize(attention, "outcome")} #{if attention == 1, do: "needs", else: "need"} owner follow-up after failed or silent turns.",
      action: "Open CEO monitor",
      path: "/operations#ceo-outcome-monitor",
      tone: :danger,
      icon: "hero-exclamation-triangle-mini"
    }
  end

  defp ceo_outcome_attention_action(_ceo_outcomes), do: nil

  defp owner_signoff_action(%{count: count}) when is_integer(count) and count > 0 do
    %{
      label:
        if(count == 1,
          do: "CEO owner update needs decision",
          else: "CEO owner updates need decisions"
        ),
      detail:
        "#{count} CEO owner #{pluralize(count, "update")} #{if count == 1, do: "is", else: "are"} ready for acceptance or revision.",
      action: "Review signoff",
      path: "/operations#owner-signoff-queue",
      tone: :success,
      icon: "hero-hand-thumb-up-mini"
    }
  end

  defp owner_signoff_action(_owner_signoffs), do: nil

  defp goal_alignment_action(%{floating: floating}) when is_integer(floating) and floating > 0 do
    %{
      label: "Some work has no goal",
      detail:
        "#{floating} open #{pluralize(floating, "issue")} #{if floating == 1, do: "has", else: "have"} no project or goal.",
      action: "Open goals",
      path: "/goals",
      tone: :attention,
      icon: "hero-flag-mini"
    }
  end

  defp goal_alignment_action(%{total_open: total, mission_aligned: 0})
       when is_integer(total) and total > 0 do
    %{
      label: "Open work has no goal links",
      detail: "#{total} open #{pluralize(total, "issue")} should be tied to an active goal.",
      action: "Open goals",
      path: "/goals",
      tone: :attention,
      icon: "hero-flag-mini"
    }
  end

  defp goal_alignment_action(%{active_missions: 0, total_open: total})
       when is_integer(total) and total > 0 do
    %{
      label: "No mission set",
      detail: "Set a mission so new work has something to aim at.",
      action: "Open goals",
      path: "/goals",
      tone: :attention,
      icon: "hero-flag-mini"
    }
  end

  defp goal_alignment_action(_alignment), do: nil

  defp cost_control_action(%{budget_status: :over_budget} = cost) do
    %{
      label: "Budget is over limit",
      detail: cost_budget_detail(cost, "Spend has crossed the active budget limit."),
      action: "Open budgets",
      path: "/budgets",
      tone: :danger,
      icon: "hero-banknotes-mini"
    }
  end

  defp cost_control_action(%{has_unpriced_usage?: true} = cost) do
    tokens = Map.get(cost, :period_unpriced_tokens) || Map.get(cost, :total_unpriced_tokens) || 0
    requests = Map.get(cost, :period_unpriced_request_count) || 0

    %{
      label: "Pricing missing for token usage",
      detail:
        "#{format_tokens(tokens)} unpriced tokens across #{pluralize(requests, "request")}. Add pricing before scaling autonomous runs.",
      action: "Open costs",
      path: "/costs",
      tone: :attention,
      icon: "hero-banknotes-mini"
    }
  end

  defp cost_control_action(%{budget_status: :watch} = cost) do
    %{
      label: "Budget spend needs review",
      detail: cost_budget_detail(cost, "Spend is near the configured warning threshold."),
      action: "Review budget",
      path: "/budgets",
      tone: :attention,
      icon: "hero-banknotes-mini"
    }
  end

  defp cost_control_action(%{budget_status: :unbudgeted} = cost) do
    if positive_decimal?(Map.get(cost, :period_cost) || Map.get(cost, :total_cost)) do
      %{
        label: "Provider spend has no budget",
        detail:
          "#{cost_period_label(cost)} is #{format_cost(Map.get(cost, :period_cost))}. Add a company or agent budget before autonomy scales.",
        action: "Create budget",
        path: "/budgets/new",
        tone: :attention,
        icon: "hero-banknotes-mini"
      }
    end
  end

  defp cost_control_action(_cost), do: nil

  defp paperclip_readiness_action(%{paperclip: %{level: :healthy}}), do: nil

  defp paperclip_readiness_action(%{paperclip: paperclip}) when is_map(paperclip) do
    primitive =
      paperclip
      |> Map.get(:primitives, [])
      |> Enum.find(&(Map.get(&1, :level) != :healthy))

    if primitive do
      %{
        label: paperclip_action_label(Map.get(paperclip, :level)),
        detail: "#{primitive.label}: #{primitive.summary}",
        action: "Fix #{primitive.label}",
        path: primitive.path,
        tone: paperclip_action_tone(Map.get(paperclip, :level)),
        icon: "hero-exclamation-triangle-mini"
      }
    end
  end

  defp paperclip_readiness_action(_readiness), do: nil

  defp paperclip_action_label(:critical), do: "Autonomous operating readiness is blocked"
  defp paperclip_action_label(:setup), do: "Autonomous operating readiness needs setup"
  defp paperclip_action_label(_), do: "Autonomous operating readiness needs review"

  defp paperclip_action_tone(:critical), do: :danger
  defp paperclip_action_tone(_), do: :attention

  defp cost_budget_detail(cost, fallback) do
    spend = Map.get(cost, :budget_spend) || Map.get(cost, :period_cost)
    limit = Map.get(cost, :budget_limit)
    used_percent = Map.get(cost, :budget_used_percent)

    cond do
      limit && is_integer(used_percent) ->
        "#{cost_period_label(cost)} is #{format_cost(spend)} of #{format_cost(limit)} (#{used_percent}% used)."

      limit ->
        "#{cost_period_label(cost)} is #{format_cost(spend)} of #{format_cost(limit)}."

      true ->
        fallback
    end
  end

  defp positive_decimal?(%Decimal{} = value), do: Decimal.gt?(value, Decimal.new("0"))
  defp positive_decimal?(value) when is_integer(value), do: value > 0
  defp positive_decimal?(value) when is_float(value), do: value > 0
  defp positive_decimal?(_), do: false

  defp execution_health(summary, operations) do
    review_nudges = operations.review_nudges
    owner_signoffs = Map.get(operations, :owner_signoffs, %{count: 0})
    pre_runtime_nudges = pre_runtime_review_nudge_count(review_nudges)
    cto_review = status_count(summary.issue_status_counts, :in_review)
    owner_updates = Map.get(owner_signoffs, :count, 0) + owner_update_count(review_nudges)
    runtime_failures = length(operations.recent_failures)
    overloaded_agents = Enum.count(operations.pressure_agents, &(&1.pressure.level == :high))

    [
      %{
        label: if(pre_runtime_nudges > 0, do: "Launch nudges", else: "Review nudges"),
        value: review_nudges.counts.active,
        hint:
          if(pre_runtime_nudges > 0,
            do: "Runtime launch requests",
            else: "Agent evidence requests"
          ),
        path:
          if(pre_runtime_nudges > 0,
            do: "/operations#runtime-launch-checklist",
            else: "/operations#review-nudges"
          ),
        tone: if(review_nudges.counts.active > 0, do: :attention, else: :ok)
      },
      %{
        label:
          if(pre_runtime_nudges > 0 and review_nudges.counts.stale > 0,
            do: "Launch waits",
            else: "Stale nudges"
          ),
        value: review_nudges.counts.stale,
        hint:
          if(pre_runtime_nudges > 0 and review_nudges.counts.stale > 0,
            do: "Runtime not started",
            else: "Waiting over 30 minutes"
          ),
        path:
          if(pre_runtime_nudges > 0 and review_nudges.counts.stale > 0,
            do: "/operations#runtime-launch-checklist",
            else: "/operations#review-nudges"
          ),
        tone: if(review_nudges.counts.stale > 0, do: :danger, else: :ok)
      },
      %{
        label: "CTO review",
        value: cto_review,
        hint: "Issues in review",
        path: "/kanban",
        tone: if(cto_review > 0, do: :brand, else: :muted)
      },
      %{
        label: "Owner updates",
        value: owner_updates,
        hint:
          if(Map.get(owner_signoffs, :count, 0) > 0,
            do: "Awaiting acceptance",
            else: "CEO/customer updates queued"
          ),
        path:
          if(Map.get(owner_signoffs, :count, 0) > 0,
            # The Readiness disclosure owns this anchor (reachable once); the
            # execution row keeps the count and points at Operations.
            do: "/operations",
            else: "/operations#review-nudges"
          ),
        tone: if(owner_updates > 0, do: :attention, else: :ok)
      },
      %{
        label: "Runtime failures",
        value: runtime_failures,
        hint: "Recent failed runs",
        # The Issues footer owns /operations#runtime-failures (reachable
        # once); this row keeps the count and points at Operations.
        path: "/operations",
        tone: if(runtime_failures > 0, do: :danger, else: :ok)
      },
      %{
        label: "CLI pressure",
        value: overloaded_agents,
        hint: "Agents over safe local load",
        path: "/operations#runtime-capacity",
        tone: if(overloaded_agents > 0, do: :danger, else: :ok)
      }
    ]
  end

  defp stale_review_nudge_action(%{counts: %{stale: stale_count}} = review_nudges)
       when stale_count > 0 do
    pre_runtime_stale_count =
      review_nudges
      |> Map.get(:active, [])
      |> Enum.count(fn nudge ->
        Map.get(nudge, :stale?, false) and pre_runtime_review_nudge?(nudge)
      end)

    if pre_runtime_stale_count > 0 do
      %{
        label: "Runtime launch is waiting",
        detail:
          "#{pre_runtime_stale_count} pre-runtime #{pluralize(pre_runtime_stale_count, "issue")} need focused dispatch before evidence can land.",
        action: "Open launch checklist",
        path: "/operations#runtime-launch-checklist",
        tone: :attention,
        icon: "hero-play-circle-mini"
      }
    else
      %{
        label: "Review nudges are stale",
        detail:
          "#{stale_count} evidence #{pluralize(stale_count, "request")} need owner follow-up.",
        action: "Open Operations",
        path: "/operations#review-nudges",
        tone: :attention,
        icon: "hero-clock-mini"
      }
    end
  end

  defp stale_review_nudge_action(_review_nudges), do: nil

  defp pre_runtime_review_nudge_count(%{active: active}) do
    Enum.count(active, &pre_runtime_review_nudge?/1)
  end

  defp pre_runtime_review_nudge_count(_review_nudges), do: 0

  defp pre_runtime_review_nudge?(%{
         next_action: %{path: "/operations#runtime-launch-checklist"}
       }),
       do: true

  defp pre_runtime_review_nudge?(%{
         run_count: 0,
         issue: %{status: status},
         blocker_keys: blocker_keys
       })
       when status in [:todo, "todo"] do
    Enum.any?(List.wrap(blocker_keys), fn key ->
      to_string(key) in ["runtime_verification", "agent_note", "work_product"]
    end)
  end

  defp pre_runtime_review_nudge?(_nudge), do: false

  defp owner_update_count(%{active: active}) do
    Enum.count(active, fn nudge ->
      keys = Enum.map(nudge.blocker_keys || [], &to_string/1)
      labels = Enum.map(nudge.blocker_labels || [], &(to_string(&1) |> String.downcase()))

      Enum.any?(keys, &(&1 in ["ceo_owner_update", "owner_summary"])) or
        Enum.any?(labels, &(String.contains?(&1, "owner") or String.contains?(&1, "ceo")))
    end)
  end

  def status_label(:backlog), do: "Backlog"
  def status_label(:todo), do: "To Do"
  def status_label(:in_progress), do: "In Progress"
  def status_label(:in_review), do: "In Review"
  def status_label(:done), do: "Done"
  def status_label(:blocked), do: "Blocked"
  def status_label(:cancelled), do: "Cancelled"
  def status_label(:idle), do: "Idle"
  def status_label(:running), do: "Running"
  def status_label(:error), do: "Error"
  def status_label(:active), do: "Active"
  def status_label(:paused), do: "Paused"
  def status_label(:review), do: "Review mode"
  def status_label(:low_power), do: "Low power"
  def status_label(:autonomous), do: "Autonomous"
  def status_label(:setup), do: "Setup needed"
  def status_label(:unconfigured), do: "Unconfigured"
  def status_label(other), do: String.capitalize(to_string(other))

  def autonomy_badge_class(:active), do: "border-green-500/25 bg-green-500/10 text-green-400"
  def autonomy_badge_class(:paused), do: "border-yellow-500/25 bg-yellow-500/10 text-yellow-400"
  def autonomy_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  def mode_badge_class(:autonomous), do: "border-green-500/25 bg-green-500/10 text-green-400"
  def mode_badge_class(:low_power), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"
  def mode_badge_class(:review), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"
  def mode_badge_class(:paused), do: "border-yellow-500/25 bg-yellow-500/10 text-yellow-400"
  def mode_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  def capacity_bar_class(:safe), do: "bg-green-400"
  def capacity_bar_class(:watch), do: "bg-yellow-300"
  def capacity_bar_class(:high), do: "bg-brand"
  def capacity_bar_class(_), do: "bg-text-quaternary"

  def capacity_text_class(:safe), do: "text-green-400"
  def capacity_text_class(:watch), do: "text-yellow-300"
  def capacity_text_class(:high), do: "text-brand"
  def capacity_text_class(_), do: "text-text-quaternary"

  def alignment_text_class(:aligned), do: "text-teal-300"
  def alignment_text_class(:floating_work), do: "text-brand"
  def alignment_text_class(:missing_goal_links), do: "text-amber-300"
  def alignment_text_class(:no_mission), do: "text-amber-300"
  def alignment_text_class(_), do: "text-text-primary"

  def cost_text_class(:on_track), do: "text-teal-300"
  def cost_text_class(:watch), do: "text-amber-300"
  def cost_text_class(:over_budget), do: "text-brand"
  def cost_text_class(:scoped_controls), do: "text-sky-300"
  def cost_text_class(:unbudgeted), do: "text-text-quaternary"
  def cost_text_class(_), do: "text-text-quaternary"

  # The score, the badge, and the cards below already carry the readiness
  # sentence's content, so Home shows the counts instead and hands the sentence
  # to the section's title attribute.
  def readiness_count_summary(%{counts: counts}) do
    [{:critical, "critical"}, {:warning, "need review"}, {:setup, "need setup"}]
    |> Enum.filter(fn {level, _label} -> Map.get(counts, level, 0) > 0 end)
    |> Enum.map_join(" · ", fn {level, label} -> "#{Map.get(counts, level)} #{label}" end)
    |> case do
      "" -> "All areas ready"
      counts_text -> counts_text
    end
  end

  # Healthy cards say everything in their metric and health label; the rest keep
  # the diagnosis and leave the remediation to the linked page (and the card's
  # title attribute), so no env-var sentence lands on Home.
  def readiness_card_detail(%{level: :healthy}), do: ""

  def readiness_card_detail(%{summary: summary}) when is_binary(summary) do
    summary |> String.split(~r/(?<=\.)\s+/, parts: 2) |> hd()
  end

  def readiness_card_detail(_signal), do: ""

  # The readiness section renders one card per concern. Operating primitives
  # keyed like a signal (org, runtime, agent guides) copy that signal's summary
  # verbatim, so only the primitives with a key of their own are appended.
  def readiness_cards(%{signals: signals} = readiness) do
    signal_keys = MapSet.new(signals, & &1.key)

    extras =
      case Map.get(readiness, :paperclip) do
        %{primitives: primitives} ->
          Enum.reject(primitives, &MapSet.member?(signal_keys, &1.key))

        _ ->
          []
      end

    signals ++ extras
  end

  def readiness_badge_class(:healthy), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def readiness_badge_class(:warning), do: "border-amber-500/25 bg-amber-500/10 text-amber-300"
  def readiness_badge_class(:critical), do: "border-brand/30 bg-brand/10 text-brand"
  def readiness_badge_class(:setup), do: "border-border bg-surface text-text-tertiary"
  def readiness_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  def readiness_score_text(:healthy), do: "text-teal-300"
  def readiness_score_text(:warning), do: "text-amber-300"
  def readiness_score_text(:critical), do: "text-brand"
  def readiness_score_text(:setup), do: "text-text-tertiary"
  def readiness_score_text(_), do: "text-text-primary"

  def readiness_signal_class(:healthy), do: "border-teal-500/25 bg-teal-500/[0.06]"
  def readiness_signal_class(:warning), do: "border-amber-500/25 bg-amber-500/[0.06]"
  def readiness_signal_class(:critical), do: "border-brand/35 bg-brand/[0.07]"
  def readiness_signal_class(:setup), do: "border-border bg-surface/40"
  def readiness_signal_class(_), do: "border-border bg-surface/40"

  def readiness_signal_text(:healthy), do: "text-teal-300"
  def readiness_signal_text(:warning), do: "text-amber-300"
  def readiness_signal_text(:critical), do: "text-brand"
  def readiness_signal_text(:setup), do: "text-text-tertiary"
  def readiness_signal_text(_), do: "text-text-primary"

  def next_action_card_class(:danger), do: "border-brand/35 bg-brand/[0.07]"
  def next_action_card_class(:attention), do: "border-amber-400/25 bg-amber-400/[0.06]"
  def next_action_card_class(:brand), do: "border-teal-500/25 bg-teal-500/[0.06]"
  def next_action_card_class(:success), do: "border-teal-500/25 bg-teal-500/[0.06]"
  def next_action_card_class(:ok), do: "border-border bg-surface/40"
  def next_action_card_class(_tone), do: "border-border bg-surface/40"

  def next_action_pill_class(:danger), do: "border-brand/35 bg-brand/10 text-brand"

  def next_action_pill_class(:attention),
    do: "border-amber-400/25 bg-amber-400/10 text-amber-300"

  def next_action_pill_class(:brand), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def next_action_pill_class(:success), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def next_action_pill_class(:ok), do: "border-border bg-canvas text-text-tertiary"
  def next_action_pill_class(_tone), do: "border-border bg-canvas text-text-tertiary"

  def ceo_command_stage_class(:setup), do: "border-amber-400/25 bg-amber-400/10 text-amber-300"

  def ceo_command_stage_class(:needs_issue),
    do: "border-amber-400/25 bg-amber-400/10 text-amber-300"

  def ceo_command_stage_class(:attention), do: "border-brand/35 bg-brand/10 text-brand"
  def ceo_command_stage_class(:blocked), do: "border-brand/35 bg-brand/10 text-brand"
  def ceo_command_stage_class(:running), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"

  def ceo_command_stage_class(:launch_ready),
    do: "border-teal-500/25 bg-teal-500/10 text-teal-300"

  def ceo_command_stage_class(:ready), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def ceo_command_stage_class(:review_mode), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"
  def ceo_command_stage_class(:draft), do: "border-amber-400/25 bg-amber-400/10 text-amber-300"
  def ceo_command_stage_class(:thin), do: "border-brand/35 bg-brand/10 text-brand"

  def ceo_command_stage_class(:delegated_work),
    do: "border-amber-400/25 bg-amber-400/10 text-amber-300"

  def ceo_command_stage_class(:owner_signoff),
    do: "border-teal-500/25 bg-teal-500/10 text-teal-300"

  def ceo_command_stage_class(:observed), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def ceo_command_stage_class(_stage), do: "border-border bg-surface text-text-tertiary"

  def ceo_command_step_class(:complete), do: "border-teal-500/25 bg-teal-500/[0.06]"
  def ceo_command_step_class(:active), do: "border-sky-500/25 bg-sky-500/[0.06]"
  def ceo_command_step_class(:attention), do: "border-amber-400/25 bg-amber-400/[0.06]"
  def ceo_command_step_class(:blocked), do: "border-brand/35 bg-brand/[0.07]"
  def ceo_command_step_class(:missing), do: "border-border bg-surface/40"
  def ceo_command_step_class(_state), do: "border-border bg-surface/40"

  def ceo_command_step_dot(:complete), do: "bg-teal-300"
  def ceo_command_step_dot(:active), do: "bg-sky-300"
  def ceo_command_step_dot(:attention), do: "bg-amber-300"
  def ceo_command_step_dot(:blocked), do: "bg-brand"
  def ceo_command_step_dot(_state), do: "bg-text-quaternary"

  def autonomy_text_class(:active), do: "text-green-300"
  def autonomy_text_class(:paused), do: "text-yellow-300"
  def autonomy_text_class(_), do: "text-text-tertiary"

  # Status tones use Claude's warm accent trinity (DESIGN.md): coral for
  # attention/alert, accent-amber for warnings, accent-teal for active work.
  # No alarm-red and no green section washes (error red is reserved for
  # validation only); all-clear states stay calm/neutral.
  def health_signal_class(:danger), do: "border-brand/40 bg-brand/[0.07]"
  def health_signal_class(:attention), do: "border-amber-400/25 bg-amber-400/[0.06]"
  def health_signal_class(:brand), do: "border-teal-500/25 bg-teal-500/[0.06]"
  def health_signal_class(:ok), do: "border-border bg-surface/40"
  def health_signal_class(_), do: "border-border bg-surface/40"

  # Utilization is active runs over configured slots. running_runs counts
  # pending, running and queued runs (see Cympho.Dashboard.runtime_capacity/1),
  # so the label says so instead of implying only runs in flight. The meter
  # value is clamped to 0..100 while this raw ratio stays unclamped; with no
  # slots there is no meter at all (nil), never a divide-by-zero percent.
  def capacity_used(%{running_runs: runs, total_slots: slots})
      when is_integer(slots) and slots > 0 do
    runs = max(runs || 0, 0)
    min(100, max(0, round(runs / slots * 100)))
  end

  def capacity_used(_), do: nil

  def capacity_raw(%{running_runs: runs, total_slots: slots}) do
    runs = max(runs || 0, 0)

    "#{runs} #{pluralize(runs, "run")}, pending, running or queued, of #{slots} #{pluralize(slots, "slot")}"
  end

  def capacity_raw(_), do: "0 runs, pending, running or queued, of 0 slots"

  def capacity_pressure(%{level: level}), do: level_label(level)
  def capacity_pressure(_), do: "Safe"

  defp level_label(:safe), do: "Safe — light for this host"
  defp level_label(:watch), do: "Watch — keep an eye on this host"
  defp level_label(:high), do: "High pressure — near this host's capacity"
  defp level_label(_), do: "Safe — light for this host"

  @work_mark_limit 60

  # One mark per task while the total fits; past that, one proportional
  # segment per nonempty status (at most three nodes) with exact counts kept
  # in the group's accessible name. Proportions use flex-grow here so the
  # segments stay proportional without inline styles.
  def work_segments(running, queued, blocked) do
    counts = [running: running, queued: queued, blocked: blocked]
    total = running + queued + blocked

    if total <= @work_mark_limit do
      Enum.flat_map(counts, fn {kind, count} ->
        Enum.map(1..count//1, fn _ -> %{kind: kind, mark: true, weight: 1} end)
      end)
    else
      Enum.flat_map(counts, fn {kind, count} ->
        if count > 0, do: [%{kind: kind, mark: false, weight: count}], else: []
      end)
    end
  end

  def total_issues(counts) do
    Enum.reduce(counts, 0, fn %{count: c}, acc -> acc + c end)
  end

  def format_date(date) when is_binary(date), do: date
  def format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d")
  def format_date(_), do: "-"

  def throughput_total(list) do
    Enum.reduce(list, 0, fn %{count: c}, acc -> acc + c end)
  end

  # Lookup the closed count for a given date in the throughput.closed list.
  def closed_for(date, closed_list) when is_list(closed_list) do
    Enum.find_value(closed_list, 0, fn
      %{date: ^date, count: count} -> count
      _ -> nil
    end)
  end

  def closed_for(_, _), do: 0

  def pluralize(1, word), do: word
  def pluralize(_, word), do: word <> "s"

  def bar_percent(count, total) when total > 0, do: min(round(count / total * 100), 100)
  def bar_percent(_, _), do: 0

  def chart_height(count, all) do
    max_count = all |> Enum.map(& &1.count) |> Enum.max(fn -> 1 end)
    if max_count > 0, do: max(round(count / max_count * 100), 4), else: 4
  end

  def status_dot_color(:backlog), do: "bg-gray-400"
  def status_dot_color(:todo), do: "bg-blue-400"
  def status_dot_color(:in_progress), do: "bg-yellow-400"
  def status_dot_color(:in_review), do: "bg-purple-400"
  def status_dot_color(:done), do: "bg-green-400"
  def status_dot_color(:blocked), do: "bg-brand"
  def status_dot_color(:cancelled), do: "bg-gray-500"
  def status_dot_color(_), do: "bg-gray-400"

  def status_bar_color(:backlog), do: "bg-gray-400"
  def status_bar_color(:todo), do: "bg-blue-400"
  def status_bar_color(:in_progress), do: "bg-yellow-400"
  def status_bar_color(:in_review), do: "bg-purple-400"
  def status_bar_color(:done), do: "bg-green-400"
  def status_bar_color(:blocked), do: "bg-brand"
  def status_bar_color(:cancelled), do: "bg-gray-500"
  def status_bar_color(_), do: "bg-gray-400"

  def agent_status_dot(:idle), do: "bg-green-400"
  def agent_status_dot(:running), do: "bg-blue-400"
  def agent_status_dot(:error), do: "bg-brand"
  def agent_status_dot(:paused), do: "bg-gray-500"
  def agent_status_dot(:terminated), do: "bg-gray-700"
  def agent_status_dot(_), do: "bg-gray-400"

  def agent_status_bar(:idle), do: "bg-green-400"
  def agent_status_bar(:running), do: "bg-blue-400"
  def agent_status_bar(:error), do: "bg-brand"
  def agent_status_bar(:paused), do: "bg-gray-500"
  def agent_status_bar(:terminated), do: "bg-gray-700"
  def agent_status_bar(_), do: "bg-gray-400"

  def agent_initials(agent) do
    (agent.name || "?")
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map(&String.first/1)
    |> Enum.join()
    |> String.upcase()
  end

  # The roster prints a name over a role, which repeats itself whenever the
  # agent is named after the role ("Engineer 1 / Software Engineer", "Design
  # Lead / Design Lead"). Drop the second line when the name already carries the
  # role's head noun; the full role stays on the row's title attribute.
  def agent_role_subtitle(agent) do
    role = agent_role_label(agent)

    name_words =
      agent.name |> to_string() |> String.downcase() |> String.split(~r/\W+/, trim: true)

    case role |> String.downcase() |> String.split(~r/\W+/, trim: true) |> List.last() do
      nil -> role
      head_noun -> if head_noun in name_words, do: nil, else: role
    end
  end

  def agent_role_label(agent), do: agent.title || status_label(agent.role)

  def format_cost(cost) when not is_nil(cost) do
    "$" <> :erlang.float_to_binary(Decimal.to_float(cost), decimals: 2)
  end

  def format_cost(_), do: "$0.00"

  def cost_period_label(%{period_days: 1}), do: "24h cost"
  def cost_period_label(%{period_days: 7}), do: "7d cost"
  def cost_period_label(%{period_days: days}) when is_integer(days), do: "#{days}d cost"
  def cost_period_label(_), do: "30d cost"

  def cost_status_label(%{budget_status_label: label}) when is_binary(label), do: label
  def cost_status_label(%{budget_status: status}), do: status_label(status)
  def cost_status_label(_), do: "No budget"

  def format_tokens(tokens) when is_integer(tokens) and tokens > 0 do
    cond do
      tokens >= 1_000_000 -> "#{Float.round(tokens / 1_000_000, 1)}M"
      tokens >= 1_000 -> "#{Float.round(tokens / 1_000, 1)}K"
      true -> to_string(tokens)
    end
  end

  def format_tokens(_), do: "0"

  def activity_icon("created"), do: "bg-green-400"
  def activity_icon("status_changed"), do: "bg-blue-400"
  def activity_icon("assigned"), do: "bg-purple-400"
  def activity_icon("comment_added"), do: "bg-yellow-400"
  def activity_icon("blocker_added"), do: "bg-brand"
  def activity_icon("blocker_removed"), do: "bg-orange-400"
  def activity_icon("heartbeat"), do: "bg-gray-400"
  def activity_icon("agent_action"), do: "bg-brand"
  def activity_icon(_), do: "bg-gray-400"

  def inbox_dot("unread"), do: "bg-blue-400"
  def inbox_dot("read"), do: "bg-gray-500"
  def inbox_dot("dismissed"), do: "bg-yellow-500"
  def inbox_dot("archived"), do: "bg-text-quaternary"
  def inbox_dot(_), do: "bg-gray-400"

  def inbox_item_link(%{issue: %{id: id}}) when is_binary(id), do: ~p"/issues/#{id}"
  def inbox_item_link(_), do: ~p"/inbox"

  def inbox_item_title(%{issue: %{identifier: ident, title: title}})
      when is_binary(ident) and is_binary(title),
      do: "#{ident} — #{title}"

  def inbox_item_title(%{issue: %{title: title}}) when is_binary(title), do: title
  def inbox_item_title(_), do: "Issue removed"

  def inbox_item_meta(item) do
    agent_name = (item.agent && item.agent.name) || "—"
    timestamp = Calendar.strftime(item.inserted_at, "%b %d, %H:%M")
    status = String.capitalize(item.status || "")
    "#{agent_name} · #{status} · #{timestamp}"
  end

  def activity_label("created"), do: "Created"
  def activity_label("status_changed"), do: "Status Changed"
  def activity_label("assigned"), do: "Assigned"
  def activity_label("comment_added"), do: "Comment Added"
  def activity_label("blocker_added"), do: "Blocker Added"
  def activity_label("blocker_removed"), do: "Blocker Removed"
  def activity_label("heartbeat"), do: "Heartbeat"
  def activity_label("agent_action"), do: "Agent Action"
  def activity_label(other), do: String.capitalize(to_string(other))

  # Hex stroke color for an issue status in the SVG donut. Mirrors the
  # tailwind classes from status_bar_color/1 but as a literal — SVG stroke
  # can't take tailwind utility classes.
  def status_stroke(:backlog), do: "#8C857A"
  def status_stroke(:todo), do: "#5db8a6"
  def status_stroke(:in_progress), do: "#e8a55a"
  def status_stroke(:in_review), do: "#9A7CA8"
  def status_stroke(:done), do: "#5db872"
  def status_stroke(:blocked), do: "#D97757"
  def status_stroke(:cancelled), do: "#6b7280"
  def status_stroke(_), do: "#8C857A"

  def agent_stroke(:idle), do: "#5db872"
  def agent_stroke(:running), do: "#5db8a6"
  def agent_stroke(:error), do: "#D97757"
  def agent_stroke(:paused), do: "#6b7280"
  def agent_stroke(:terminated), do: "#423F3B"
  def agent_stroke(_), do: "#8C857A"

  def health_tone_text(:danger), do: "text-brand"
  def health_tone_text(:attention), do: "text-amber-400"
  def health_tone_text(:brand), do: "text-teal-300"
  def health_tone_text(:ok), do: "text-text-tertiary"
  def health_tone_text(_), do: "text-text-quaternary"

  def health_tone_glow(:danger), do: "from-brand/[0.12] to-transparent"
  def health_tone_glow(:attention), do: "from-amber-400/[0.10] to-transparent"
  def health_tone_glow(:brand), do: "from-teal-500/[0.10] to-transparent"
  def health_tone_glow(:ok), do: "from-transparent to-transparent"
  def health_tone_glow(_), do: "from-transparent to-transparent"

  def health_tone_icon(:danger), do: "exclamation-triangle"
  def health_tone_icon(:attention), do: "bell-alert"
  def health_tone_icon(:brand), do: "sparkles"
  def health_tone_icon(:ok), do: "check-circle"
  def health_tone_icon(_), do: "minus-circle"

  def patrol_badge_class(:attention), do: "border-brand/35 bg-brand/10 text-brand"
  def patrol_badge_class(:queued), do: "border-amber-400/25 bg-amber-400/10 text-amber-300"
  def patrol_badge_class(:clear), do: "border-teal-500/25 bg-teal-500/10 text-teal-300"
  def patrol_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  def patrol_metric_text(:attention), do: "text-brand"
  def patrol_metric_text(:queued), do: "text-amber-300"
  def patrol_metric_text(:clear), do: "text-teal-300"
  def patrol_metric_text(_), do: "text-text-tertiary"

  def patrol_issue_class(:blocked), do: "border-brand/35 bg-brand/[0.07]"
  def patrol_issue_class(:in_review), do: "border-purple-400/25 bg-purple-400/[0.06]"
  def patrol_issue_class(:in_progress), do: "border-amber-400/25 bg-amber-400/[0.06]"
  def patrol_issue_class(_), do: "border-border bg-surface/40"

  def patrol_route_label(%{supervisor_role: role, supervisor_name: name})
      when is_binary(role) and is_binary(name),
      do: "Wake #{role}: #{name}"

  def patrol_route_label(%{supervisor_role: role}) when is_binary(role), do: "Wake #{role}"
  def patrol_route_label(_), do: "No supervisor route"

  def patrol_age(%{stale_minutes: minutes}) when is_integer(minutes) do
    cond do
      minutes >= 60 * 24 -> "#{div(minutes, 60 * 24)}d"
      minutes >= 60 -> "#{div(minutes, 60)}h"
      minutes > 0 -> "#{minutes}m"
      true -> "now"
    end
  end

  def patrol_age(_), do: "-"

  def routine_health_dot_class(%{status: "healthy"}),
    do: "bg-green-300 shadow-[0_0_8px_rgba(134,239,172,0.6)]"

  def routine_health_dot_class(%{status: "degraded"}),
    do: "bg-amber-300 shadow-[0_0_8px_rgba(252,211,77,0.6)]"

  def routine_health_dot_class(_), do: "bg-gray-400"

  def routine_health_bg_class(%{status: "healthy"}), do: "bg-green-500/[0.06]"
  def routine_health_bg_class(%{status: "degraded"}), do: "bg-amber-500/[0.06]"
  def routine_health_bg_class(_), do: "bg-white/[0.03]"

  # Convert a 0..100 percentage into the (length, gap) values for a
  # stroke-dasharray on a 56-pixel SVG donut. Circumference for r=20
  # is 2 * pi * 20 = ~125.66.
  def gauge_arc(percent) do
    pct = max(min(percent, 100), 0)
    circumference = 125.66
    filled = circumference * pct / 100
    "#{filled} #{circumference}"
  end

  # Compute donut slices for a list of %{status:, count:}. Each slice gets a
  # stroke-dasharray ("portion total") and stroke-dashoffset (rotation in
  # percentage units, where 25 = 12 o'clock since circumference is
  # normalized via pathLength="100").
  def donut_arcs(entries, color_fun) do
    total = Enum.reduce(entries, 0, fn %{count: c}, acc -> acc + c end)

    if total == 0 do
      []
    else
      {arcs, _} =
        Enum.map_reduce(entries, 0, fn %{status: status, count: count}, acc ->
          pct = count / total * 100

          arc = %{
            status: status,
            count: count,
            color: color_fun.(status),
            dash_array: "#{pct} 100",
            dash_offset: -acc
          }

          {arc, acc + pct}
        end)

      Enum.reject(arcs, &(&1.count == 0))
    end
  end

  # Convert a list of counts into an SVG polyline `points` string sized
  # to a 60x20 viewbox. Last point is on the right edge.
  def sparkline_points(values) when is_list(values) and length(values) > 1 do
    max_v = Enum.max(values, fn -> 1 end)
    max_v = if max_v <= 0, do: 1, else: max_v
    step = 60 / (length(values) - 1)

    values
    |> Enum.with_index()
    |> Enum.map(fn {v, i} ->
      x = Float.round(i * step, 2)
      y = Float.round(20 - v / max_v * 18 - 1, 2)
      "#{x},#{y}"
    end)
    |> Enum.join(" ")
  end

  def sparkline_points(_), do: "0,10 60,10"

  # Hours-since-updated as a short label. "Stuck for 3h", "Stuck for 2d".
  def stuck_for(%DateTime{} = updated_at) do
    diff_sec = DateTime.diff(DateTime.utc_now(), updated_at, :second)
    hours = div(diff_sec, 3600)

    cond do
      hours >= 48 -> "#{div(hours, 24)}d"
      hours >= 1 -> "#{hours}h"
      true -> "#{max(div(diff_sec, 60), 1)}m"
    end
  end

  def stuck_for(_), do: "—"

  # Throughput → list of counts for a sparkline. Returns 7 values.
  def throughput_counts(list) when is_list(list),
    do: Enum.map(list, & &1.count)

  def throughput_counts(_), do: [0, 0, 0, 0, 0, 0, 0]
end
