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

  alias Cympho.{Goals, GoalRuns}
  alias Cympho.GoalRuns.GoalRun
  alias CymphoWeb.UserAuth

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
       start?: false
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
    %{goal: goal, current_user: user} = socket.assigns

    case GoalRuns.start_blocker(goal, user) do
      :not_active_mission -> not_active_mission(socket, goal)
      _blocker -> assign(socket, state: :launch)
    end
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
  attr :flash, :map, required: true

  defp room_head(assigns) do
    ~H"""
    <section class="head" data-run-state="room" aria-labelledby="gr-h">
      <h1 class="h1 big" id="gr-h">{@goal.title}</h1>
      <.flash_line flash={@flash} />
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
end
