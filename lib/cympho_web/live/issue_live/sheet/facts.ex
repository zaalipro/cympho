defmodule CymphoWeb.IssueLive.Sheet.Facts do
  @moduledoc """
  Operator facts for the task sheet, moved from the old sidebar and
  execution brief (R-A57, R-A58, R-A59, R-A64).

    * `blocker_packet/1` — the structured `monitor_state["blocker_packet"]`,
      else a packet synthesized from the newest `[blocked]`/rejection comment.
    * `blocker_lines/1` — needs, next decision, kind label and the other fields
      of a packet, for the plate's Why? lines (pure).
    * `readiness/2` — the inspector's Ready row from a runtime preflight (pure);
      `task_readiness/3` fits it to the task and its owner.
    * `start_disabled_reason/3` — why the Start picker cannot start (pure).
    * `ceo_launch_copy/3` — the "Copy launch packet" text.
    * `ceo_brief_copy/3` — the "Copy CEO brief" text.
  """

  import CymphoWeb.IssueLive.Show.Helpers,
    only: [comments_for_issue: 1, compact_body: 2, count_suffix: 1, status_label: 1]

  alias Cympho.{IssueBriefReadiness, IssueDigest}

  @doc "The issue's blocker packet: structured packet first, else the comment fallback."
  @spec blocker_packet(map()) :: map() | nil
  def blocker_packet(issue), do: issue_blocker_packet(issue)

  @doc """
  The packet as owner-readable parts: `needs`, `next` (next decision, else the
  restart packet), `kind` (label) and `fields` (`[{label, value}]`: Cause,
  Attempted fix, Current state and Restart packet unless it is `next`).
  """
  @spec blocker_lines(map() | nil) ::
          %{
            needs: String.t() | nil,
            next: String.t() | nil,
            kind: String.t(),
            fields: [{String.t(), String.t()}]
          }
          | nil
  def blocker_lines(packet) when is_map(packet) do
    next_decision = blocker_packet_value(packet, "next_decision")
    next = next_decision || blocker_packet_value(packet, "restart_packet")

    shown =
      if next_decision,
        do: ["Needs", "Next decision"],
        else: ["Needs", "Next decision", "Restart packet"]

    %{
      needs: blocker_packet_value(packet, "needs"),
      next: next,
      kind: blocker_packet_kind_label(packet),
      fields: Enum.reject(blocker_packet_fields(packet), fn {label, _} -> label in shown end)
    }
  end

  def blocker_lines(_packet), do: nil

  @typedoc "The inspector's Ready row."
  @type ready :: %{
          label: String.t(),
          routes_to: String.t() | nil,
          items: [%{text: String.t(), href: String.t() | nil, href_label: String.t() | nil}]
        }

  @doc """
  The Ready row: the preflight label, "Routes to {agent}" for an unassigned task
  with a previewed agent, and one item per preflight item that is not `:ok`, in
  task words. The second argument is the task (or its owner's id); the previewed
  agent is used when it has no owner. An owner at its concurrency limit reads
  "At its limit", not the preflight's "No agent". Given the task, the row also
  goes through `task_readiness/3` with the task's loaded owner.
  """
  @spec readiness(map() | nil, map() | String.t() | nil) :: ready() | nil
  def readiness(nil, _task), do: nil

  def readiness(preflight, %{} = task) do
    preflight
    |> readiness(Map.get(task, :assignee_id))
    |> task_readiness(task, assignee(task))
  end

  def readiness(preflight, owner_id) when is_map(preflight) do
    agent_id = owner_id || Map.get(preflight, :agent_id)

    items =
      preflight
      |> Map.get(:items, [])
      |> Enum.reject(&(item_value(&1, :status) == :ok))
      |> Enum.map(fn item ->
        href = readiness_href(item, agent_id)

        %{
          text: task_words("#{item_value(item, :label)}: #{item_value(item, :detail)}"),
          href: href,
          href_label: href && task_words(item_value(item, :target_label) || "Fix")
        }
      end)

    %{label: ready_label(preflight, owner_id), routes_to: routes_to(preflight), items: items}
  end

  @doc """
  The Ready row for the task and its owner agent (nil if unknown); nil on a
  done or cancelled task. At its limit, the slot item reads like the plate's
  slot line ("CEO's one task slot is taken"). The owner's own In progress task
  already holds one of those slots, so there the item and "At its limit" go:
  nil when nothing else is left, else "Blocked" (the preflight's status).
  """
  @spec task_readiness(ready() | nil, map(), map() | nil) :: ready() | nil
  def task_readiness(nil, _task, _agent), do: nil

  def task_readiness(_ready, %{status: status}, _agent) when status in [:done, :cancelled],
    do: nil

  def task_readiness(%{label: "At its limit"} = ready, task, agent) do
    rest = Enum.reject(ready.items, &limit_item?/1)

    cond do
      Map.get(task, :status) != :in_progress ->
        %{ready | items: Enum.map(ready.items, &slot_item(&1, agent))}

      rest == [] ->
        nil

      true ->
        %{ready | label: "Blocked", items: rest}
    end
  end

  def task_readiness(ready, _task, _agent), do: ready

  # The plate's slot line (sheet.ex slot_line/2), without the holders' names.
  defp slot_item(item, %{name: name} = agent) when is_binary(name) do
    if limit_item?(item) do
      text =
        case Map.get(agent, :max_concurrent_jobs) || 1 do
          1 -> "#{name}'s one task slot is taken"
          slots -> "#{name}'s #{slots} task slots are taken"
        end

      %{item | text: text}
    else
      item
    end
  end

  defp slot_item(item, _agent), do: item

  # RuntimePreflight's "Dispatch eligibility" item for an owner whose
  # in-progress tasks fill its slots (runtime_preflight.ex assigned_agent_blocker).
  defp limit_item?(%{text: text}), do: text =~ "concurrency limit"

  # Owner words: the preflight's "issue" is a task here.
  defp task_words(text),
    do: text |> String.replace(~r/\bissue/, "task") |> String.replace(~r/\bIssue/, "Task")

  # The task's loaded owner agent, when it is the current one.
  defp assignee(%{assignee_id: id, assignee: %{id: id} = agent}) when is_binary(id), do: agent
  defp assignee(_task), do: nil

  # RuntimePreflight's :no_agent_available reads "No agent" even when the task
  # has an owner; an owner at its concurrency limit gets the capacity word.
  defp ready_label(%{label: "No agent", summary: summary}, owner_id)
       when is_binary(owner_id) and is_binary(summary) do
    if summary =~ "concurrency limit", do: "At its limit", else: "No agent"
  end

  defp ready_label(preflight, _owner_id), do: Map.get(preflight, :label)

  defp readiness_href(item, agent_id) do
    target_id = item_value(item, :target_id)

    cond do
      path = item_value(item, :target_path) ->
        path

      is_binary(agent_id) and is_binary(target_id) ->
        "/agents/#{agent_id}?tab=configuration##{target_id}"

      true ->
        nil
    end
  end

  defp routes_to(%{routed?: true, agent_name: name}) when is_binary(name) and name != "",
    do: "Routes to #{name}"

  defp routes_to(_preflight), do: nil

  @doc "Why an agent cannot be started on this task, or nil."
  @spec start_disabled_reason(boolean(), Cympho.Issues.Issue.t(), map() | nil) :: String.t() | nil
  def start_disabled_reason(orchestrator_enabled?, issue, preflight) do
    cond do
      Cympho.Issues.issue_runtime_paused?(issue) ->
        "This task is paused. Resume it first."

      company_runtime_paused_preflight?(preflight) ->
        "Work is paused for the company."

      not orchestrator_enabled? ->
        "Agent runs are off on this server."

      true ->
        nil
    end
  end

  @doc "The CEO launch packet copy text, or nil when the task is not in the CEO flow."
  @spec ceo_launch_copy(Cympho.Issues.Issue.t(), list(), list()) :: String.t() | nil
  def ceo_launch_copy(issue, runs, child_issues) do
    case ceo_launch_packet(issue, runs, child_issues) do
      %{copy_text: text} -> text
      nil -> nil
    end
  end

  @doc "The CEO launch brief, or nil unless a CEO is routed to a dispatchable task."
  @spec ceo_brief_copy(Cympho.Issues.Issue.t(), boolean(), map() | nil) :: String.t() | nil
  def ceo_brief_copy(_issue, _orchestrator_enabled?, nil), do: nil

  def ceo_brief_copy(issue, orchestrator_enabled?, preflight) do
    case ceo_launch_preview(issue, orchestrator_enabled?, preflight) do
      %{brief: brief} -> brief
      nil -> nil
    end
  end

  # Moved verbatim from execution_brief.ex (A9 deletes the original).

  defp ceo_launch_packet(issue, runs, child_issues) do
    comments = comments_for_issue(issue)

    if ceo_flow_relevant?(issue, comments, runs, child_issues) do
      readiness = IssueBriefReadiness.evaluate(issue)
      focused_command = Cympho.RuntimeOperations.focused_runtime_launch_command(issue.id)
      steps = ceo_launch_packet_steps(issue, runs, child_issues, comments)
      status = ceo_launch_packet_status(readiness, runs, comments, child_issues)
      readiness_score = "#{readiness.passed_count}/#{readiness.total} signals"
      next_action = ceo_launch_packet_next_action(status, readiness, runs, comments, child_issues)
      repair_scaffold = ceo_launch_packet_repair_scaffold(readiness)

      observe_points =
        ceo_launch_packet_observe_points(status, readiness, runs, comments, child_issues)

      %{
        status: status,
        status_label: ceo_launch_packet_status_label(status),
        next_action: next_action,
        readiness_label: readiness.label,
        readiness_score: readiness_score,
        readiness_next: readiness.next_prompt,
        focused_command: focused_command,
        repair_scaffold: repair_scaffold,
        observe_points: observe_points,
        copy_text:
          ceo_launch_packet_copy_text(
            issue,
            readiness,
            readiness_score,
            next_action,
            focused_command,
            repair_scaffold,
            observe_points,
            steps
          )
      }
    end
  end

  defp ceo_launch_packet_repair_scaffold(%{status: status, launch_scaffold: scaffold})
       when status in [:thin, :draft] and is_binary(scaffold),
       do: scaffold

  defp ceo_launch_packet_repair_scaffold(_readiness), do: nil

  defp ceo_launch_packet_status(readiness, runs, comments, child_issues) do
    cond do
      Enum.any?(runs, &(&1.status in ["failed", "timed_out"])) ->
        :attention

      ceo_outcome_comment?(comments) or child_issues != [] ->
        :active

      readiness.status == :ready ->
        :ready

      true ->
        :attention
    end
  end

  defp ceo_launch_packet_status_label(:ready), do: "Ready to launch"
  defp ceo_launch_packet_status_label(:active), do: "Flow underway"
  defp ceo_launch_packet_status_label(:attention), do: "Needs operator check"

  defp ceo_launch_packet_next_action(:ready, _readiness, _runs, _comments, _child_issues) do
    "Queue focus if needed, run the focused command, then require the CEO to leave `[owner_update]`, `[handoff]`, or `[blocked]`."
  end

  defp ceo_launch_packet_next_action(:active, _readiness, _runs, comments, child_issues) do
    cond do
      ceo_outcome_comment?(comments) ->
        "Inspect the CEO outcome and decide whether the owner should accept, request revision, or continue delegated work."

      child_issues != [] ->
        "Track delegated child issues until review evidence is ready, then ask the CEO for the owner update."

      true ->
        "CEO flow is underway; inspect the active checklist step."
    end
  end

  defp ceo_launch_packet_next_action(
         :attention,
         %{status: status} = readiness,
         runs,
         _comments,
         _child_issues
       ) do
    cond do
      Enum.any?(runs, &(&1.status in ["failed", "timed_out"])) ->
        "Fix the failed runtime/provider setup, then relaunch with the focused command."

      status in [:thin, :draft] ->
        "Complete the owner brief before launching CEO runtime: #{readiness.next_prompt}"

      true ->
        "Resolve the highlighted checklist issue before launching CEO runtime."
    end
  end

  defp ceo_launch_packet_observe_points(:ready, _readiness, _runs, _comments, _child_issues) do
    [
      %{
        label: "Runtime result",
        detail: "Watch for a completed or failed CEO run before judging the flow."
      },
      %{
        label: "CEO signal",
        detail: "First useful output must be `[owner_update]`, `[handoff]`, or `[blocked]`."
      },
      %{
        label: "Delegated work",
        detail:
          "If the CEO hands off execution, expect scoped child issues with acceptance criteria."
      },
      %{
        label: "Owner decision",
        detail: "Accept, request revision, or continue delegated work from the CEO signal."
      }
    ]
  end

  defp ceo_launch_packet_observe_points(:active, _readiness, _runs, comments, child_issues) do
    [
      %{
        label: "CEO signal",
        detail:
          if(ceo_outcome_comment?(comments),
            do:
              "Tagged CEO output exists; inspect whether it is `[owner_update]`, `[handoff]`, or `[blocked]`.",
            else: "CEO work is underway; wait for a tagged owner-readable signal."
          )
      },
      %{
        label: "Child issues",
        detail:
          if(child_issues == [],
            do: "No delegated child issue yet.",
            else:
              "#{length(child_issues)} delegated child issue#{count_suffix(length(child_issues))} need execution or review."
          )
      },
      %{
        label: "Owner decision",
        detail: "Use the CEO signal and child evidence to accept, request revision, or continue."
      }
    ]
  end

  defp ceo_launch_packet_observe_points(
         :attention,
         %{status: status} = readiness,
         runs,
         _comments,
         _child_issues
       ) do
    cond do
      Enum.any?(runs, &(&1.status in ["failed", "timed_out"])) ->
        [
          %{
            label: "Runtime failure",
            detail: "Fix provider or runtime setup before judging CEO output quality."
          },
          %{label: "Relaunch", detail: "After setup is fixed, run the focused command again."}
        ]

      status in [:thin, :draft] ->
        [
          %{label: "Brief repair", detail: readiness.next_prompt},
          %{
            label: "Launch gate",
            detail: "Focused command stays hidden until the owner brief is decision-grade."
          }
        ]

      true ->
        [
          %{label: "Operator check", detail: "Resolve the highlighted checklist step first."},
          %{label: "Then observe", detail: "Relaunch and require a tagged CEO signal."}
        ]
    end
  end

  defp ceo_launch_packet_steps(issue, runs, child_issues, comments) do
    [
      ceo_flow_defined_step(issue),
      ceo_flow_brief_readiness_step(issue, comments, child_issues, runs),
      ceo_flow_assigned_step(issue),
      ceo_flow_launch_step(issue, runs),
      ceo_flow_outcome_step(comments, child_issues, runs),
      ceo_flow_signoff_step(issue, comments)
    ]
  end

  defp ceo_launch_packet_copy_text(
         issue,
         readiness,
         readiness_score,
         next_action,
         focused_command,
         repair_scaffold,
         observe_points,
         steps
       ) do
    [
      "CEO launch packet",
      "Issue: #{issue.identifier || short_issue_id(issue.id)} - #{issue.title}",
      "Status: #{status_label(issue.status)}",
      "Owner brief readiness: #{readiness.label} (#{readiness_score})",
      "Next brief prompt: #{readiness.next_prompt}",
      "Next action: #{next_action}",
      "First-turn contract: Return `[owner_update]`, `[handoff]`, or `[blocked]`; when execution is needed, create 2-5 scoped child issues with acceptance criteria and block the parent as waiting on delegated sub-work.",
      observe_points_text(observe_points),
      repair_scaffold_text(repair_scaffold),
      focused_command_text(focused_command, repair_scaffold),
      "Checklist:",
      Enum.map(steps, fn step ->
        "- #{step.label}: #{step.value} (#{step.state_label}) - #{step.detail}"
      end)
      |> Enum.join("\n")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp repair_scaffold_text(scaffold) when is_binary(scaffold) do
    """
    Brief repair scaffold:
    #{scaffold}
    """
    |> String.trim()
  end

  defp repair_scaffold_text(_scaffold), do: nil

  defp observe_points_text([]), do: nil

  defp observe_points_text(observe_points) do
    [
      "Observe after launch:",
      observe_points
      |> Enum.map(fn point -> "- #{point.label}: #{point.detail}" end)
      |> Enum.join("\n")
    ]
    |> Enum.join("\n")
  end

  defp focused_command_text(focused_command, nil), do: "Focused command: #{focused_command}"

  defp focused_command_text(_focused_command, _repair_scaffold) do
    "Focused command: hidden until the owner brief is decision-grade."
  end

  defp short_issue_id(id), do: id |> to_string() |> String.slice(0, 8)

  defp ceo_flow_relevant?(issue, comments, _runs, _child_issues) do
    ceo_issue?(issue) or ceo_outcome_comment?(comments)
  end

  defp ceo_issue?(%{assigned_role: role}) when role in [:ceo, "ceo"], do: true
  defp ceo_issue?(%{assignee: %{role: role}}) when role in [:ceo, "ceo"], do: true
  defp ceo_issue?(_issue), do: false

  defp ceo_flow_defined_step(issue) do
    title? = issue.title |> to_string() |> String.trim() != ""
    description? = issue.description |> to_string() |> String.trim() != ""
    complete? = title? and description?

    ceo_flow_step(
      :defined,
      "Issue defined",
      if(complete?, do: :complete, else: :attention),
      if(complete?, do: "Ready brief", else: "Needs brief"),
      if(complete?,
        do: "Title and description exist.",
        else: "Add a title and owner-readable description before dispatch."
      )
    )
  end

  defp ceo_flow_assigned_step(issue) do
    cond do
      ceo_issue?(issue) and match?(%{assignee: %{name: name}} when is_binary(name), issue) ->
        ceo_flow_step(
          :assigned,
          "CEO assigned",
          :complete,
          issue.assignee.name,
          "This issue is explicitly routed to the CEO lane."
        )

      ceo_issue?(issue) ->
        ceo_flow_step(
          :assigned,
          "CEO assigned",
          :active,
          "CEO lane",
          "Assigned role is CEO; dispatcher can route to an available CEO."
        )

      true ->
        ceo_flow_step(
          :assigned,
          "CEO assigned",
          :missing,
          "Not routed",
          "Assign the issue to the CEO or set assigned role to CEO."
        )
    end
  end

  defp ceo_flow_brief_readiness_step(issue, comments, child_issues, runs) do
    readiness = IssueBriefReadiness.evaluate(issue)

    if ceo_flow_has_outcome_evidence?(comments, child_issues, runs) do
      ceo_flow_step(
        :brief_readiness,
        "Brief readiness",
        :complete,
        "Outcome exists",
        "CEO flow has produced outcome evidence; use the current signal for review."
      )
    else
      state =
        case readiness.status do
          :ready -> :complete
          :draft -> :active
          :thin -> :attention
        end

      ceo_flow_step(
        :brief_readiness,
        "Brief readiness",
        state,
        "#{readiness.passed_count}/#{readiness.total} signals",
        readiness.next_prompt
      )
    end
  end

  defp ceo_flow_launch_step(issue, runs) do
    cond do
      Enum.any?(runs, &(&1.status in ["pending", "queued", "running"])) ->
        ceo_flow_step(
          :launch,
          "Runtime launch",
          :active,
          "Running",
          "A CEO/agent runtime is pending, queued, or running."
        )

      Enum.any?(runs, &(&1.status in ["completed", "succeeded"])) ->
        ceo_flow_step(
          :launch,
          "Runtime launch",
          :complete,
          "Completed",
          "A runtime run completed for this issue."
        )

      Enum.any?(runs, &(&1.status in ["failed", "timed_out"])) ->
        ceo_flow_step(
          :launch,
          "Runtime launch",
          :attention,
          "Failed",
          "The latest runtime evidence includes a failure; fix setup or relaunch."
        )

      Cympho.Issues.dispatch_pinned?(issue) ->
        ceo_flow_step(
          :launch,
          "Runtime launch",
          :active,
          "Focus queued",
          "Operator focus is pinned; start the focused runtime command."
        )

      true ->
        ceo_flow_step(
          :launch,
          "Runtime launch",
          :missing,
          "Launch needed",
          "No CEO runtime has started yet."
        )
    end
  end

  defp ceo_flow_outcome_step(comments, child_issues, runs) do
    cond do
      ceo_outcome_comment?(comments) ->
        ceo_flow_step(
          :outcome,
          "CEO outcome",
          :complete,
          "Owner signal",
          "A tagged `[owner_update]`, `[handoff]`, or `[blocked]` exists on this issue."
        )

      child_issues != [] ->
        ceo_flow_step(
          :outcome,
          "CEO outcome",
          :active,
          "Delegated",
          "CEO-lane work has produced child issues; inspect delegated execution."
        )

      Enum.any?(runs, &(&1.status in ["failed", "timed_out"])) ->
        ceo_flow_step(
          :outcome,
          "CEO outcome",
          :attention,
          "No signal",
          "Runtime failed before a useful CEO outcome was recorded."
        )

      true ->
        ceo_flow_step(
          :outcome,
          "CEO outcome",
          :missing,
          "Awaiting signal",
          "First useful CEO result should be `[owner_update]`, `[handoff]`, or `[blocked]`."
        )
    end
  end

  defp ceo_flow_signoff_step(issue, comments) do
    cond do
      issue.status in [:done, :cancelled] ->
        ceo_flow_step(
          :signoff,
          "Owner signoff",
          :complete,
          "Closed",
          "The parent issue is closed; use comments and artifacts as the audit trail."
        )

      owner_update_comment?(comments) and issue.status in [:blocked, "blocked"] ->
        ceo_flow_step(
          :signoff,
          "Owner signoff",
          :active,
          "Owner review",
          "CEO update exists and the issue is blocked for owner acceptance or revision."
        )

      owner_update_comment?(comments) ->
        ceo_flow_step(
          :signoff,
          "Owner signoff",
          :active,
          "Review needed",
          "CEO update exists; owner should accept it or request revision."
        )

      true ->
        ceo_flow_step(
          :signoff,
          "Owner signoff",
          :missing,
          "Not ready",
          "Owner signoff starts after a CEO owner update is posted."
        )
    end
  end

  defp ceo_flow_step(key, label, state, value, detail) do
    %{
      key: key,
      label: label,
      state: state,
      state_label: ceo_flow_step_label(state),
      value: value,
      detail: detail
    }
  end

  defp ceo_outcome_comment?(comments) do
    Enum.any?(comments, fn comment ->
      IssueDigest.comment_category(comment) in [:owner_update, :handoff]
    end)
  end

  defp ceo_flow_has_outcome_evidence?(comments, child_issues, runs) do
    ceo_outcome_comment?(comments) or child_issues != [] or
      Enum.any?(runs, &(&1.status in ["completed", "succeeded"]))
  end

  defp owner_update_comment?(comments) do
    Enum.any?(comments, &(IssueDigest.comment_category(&1) == :owner_update))
  end

  defp ceo_flow_step_label(:complete), do: "Done"
  defp ceo_flow_step_label(:active), do: "Active"
  defp ceo_flow_step_label(:attention), do: "Check"
  defp ceo_flow_step_label(:missing), do: "Missing"

  # Moved verbatim from sidebar.ex (A9 deletes the original).

  defp ceo_launch_preview(issue, orchestrator_enabled?, preflight) do
    if dispatchable_issue?(issue) do
      if ceo_role?(Map.get(preflight, :agent_role)) do
        target = ceo_launch_target(preflight)
        launch_mode = ceo_launch_mode(issue, orchestrator_enabled?)
        first_turn = ceo_first_turn_contract()

        %{
          target: target,
          preflight_label: preflight.label,
          preflight_summary: preflight.summary,
          first_action: preflight.first_action,
          launch_mode: launch_mode,
          first_turn: first_turn,
          brief: ceo_launch_brief(issue, preflight, target, launch_mode, first_turn)
        }
      end
    end
  end

  defp ceo_launch_target(%{agent_name: name, adapter: adapter})
       when is_binary(name) and name != "" do
    "#{name} · #{adapter_label(adapter)}"
  end

  defp ceo_launch_target(%{adapter: adapter}), do: "CEO · #{adapter_label(adapter)}"
  defp ceo_launch_target(_preflight), do: "CEO · Runtime"

  defp ceo_launch_mode(issue, false) do
    if dispatch_pinned?(issue) do
      "Focused command is queued; start it from the digest or sidebar when you are ready."
    else
      "Review mode is active; copy the focused command to run only this issue."
    end
  end

  defp ceo_launch_mode(issue, true) do
    if dispatch_pinned?(issue) do
      "Autonomous dispatch is enabled and this issue has operator focus."
    else
      "Autonomous dispatch is enabled; use dispatch focus to put this issue first."
    end
  end

  defp ceo_role?(role), do: role in [:ceo, "ceo"]

  defp ceo_first_turn_contract do
    "Return `[owner_update]`, `[handoff]`, or `[blocked]`; when decomposition is needed, create 2-5 scoped sub-issues with acceptance criteria, evidence required, verification required, definition of done, and dependencies."
  end

  defp ceo_launch_brief(issue, preflight, target, launch_mode, first_turn) do
    [
      "CEO launch brief",
      "Issue: #{issue_identifier(issue)} · #{Map.get(issue, :title)}",
      "Status: #{Map.get(issue, :status)} · Priority: #{Map.get(issue, :priority)}",
      "Target: #{target}",
      "Preflight: #{preflight.label} · #{preflight.summary}",
      first_action_line(preflight),
      "Launch: #{launch_mode}",
      "Focused command: #{focused_runtime_command(issue)}",
      "First turn: #{first_turn}",
      "Description: #{compact_body(Map.get(issue, :description), 240) || "No description supplied."}",
      "No provider call. This brief only reads routing, preflight, and issue state."
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp first_action_line(%{first_action: %{label: label, detail: detail}}) do
    "First action: #{label} · #{detail}"
  end

  defp first_action_line(_preflight), do: nil

  defp issue_identifier(%{identifier: identifier})
       when is_binary(identifier) and identifier != "",
       do: identifier

  defp issue_identifier(%{id: id}) when is_binary(id), do: id
  defp issue_identifier(_issue), do: "Unidentified issue"

  defp focused_runtime_command(%{id: id, status: status})
       when is_binary(id) and
              status in [:todo, :in_review, :blocked, "todo", "in_review", "blocked"] do
    Cympho.RuntimeOperations.focused_runtime_launch_command(id)
  end

  defp focused_runtime_command(_issue), do: nil

  defp company_runtime_paused_preflight?(%{label: "Paused"}), do: true

  defp company_runtime_paused_preflight?(%{items: items}) when is_list(items) do
    Enum.any?(items, &(item_value(&1, :label) == "Runtime paused"))
  end

  defp company_runtime_paused_preflight?(_preflight), do: false

  defp dispatchable_issue?(issue) do
    dispatchable_status?(issue) and not Cympho.Issues.issue_runtime_paused?(issue)
  end

  defp dispatchable_status?(%{status: status})
       when status in [:todo, :in_review, "todo", "in_review"],
       do: true

  defp dispatchable_status?(_issue), do: false

  defp dispatch_pinned?(issue), do: Cympho.Issues.dispatch_pinned?(issue)

  defp item_value(item, key) when is_map(item) do
    Map.get(item, key) || Map.get(item, Atom.to_string(key))
  end

  defp issue_blocker_packet(%{monitor_state: monitor_state} = issue)
       when is_map(monitor_state) do
    packet =
      Map.get(monitor_state, "blocker_packet") ||
        Map.get(monitor_state, :blocker_packet)

    if valid_blocker_packet?(packet) do
      packet
    else
      fallback_blocker_packet(issue)
    end
  end

  defp issue_blocker_packet(issue), do: fallback_blocker_packet(issue)

  # A blocked issue without a structured packet would render just "Blocked"
  # with no explanation in simple mode (the timeline is advanced-only).
  # Synthesize a minimal packet from the newest [blocked]/rejection comment
  # so the sidebar card can always say WHY.
  defp fallback_blocker_packet(%{status: :blocked, comments: comments})
       when is_list(comments) do
    comments
    |> Enum.filter(&blocked_explanation_comment?/1)
    # Prefer [blocked]-tagged notes: agents write those to be owner-readable,
    # while system rejections carry raw error terms. Newest within each tier.
    |> Enum.sort_by(
      &{if(String.contains?(String.downcase(&1.body || ""), "[blocked]"), do: 0, else: 1),
       DateTime.to_unix(&1.inserted_at) * -1}
    )
    |> List.first()
    |> case do
      nil -> nil
      comment -> %{"kind" => "other", "needs" => blocked_excerpt(comment.body)}
    end
  end

  defp fallback_blocker_packet(_issue), do: nil

  defp blocked_explanation_comment?(comment) do
    body = String.downcase(comment.body || "")

    String.contains?(body, "[blocked]") or String.contains?(body, "rejected") or
      (comment.author_type == "system" and String.contains?(body, "block"))
  end

  defp blocked_excerpt(body) do
    body
    # Cut before any raw Elixir term dump (e.g. "{:review_gates_blocked, ...")
    # — the human-written part always precedes it.
    |> String.split("{:", parts: 2)
    |> List.first()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.trim_trailing(":")
    |> String.slice(0, 240)
  end

  defp valid_blocker_packet?(packet) when is_map(packet) do
    Enum.any?(["needs", "next_decision", "restart_packet", "cause"], fn key ->
      not is_nil(blocker_packet_value(packet, key))
    end)
  end

  defp valid_blocker_packet?(_packet), do: false

  defp blocker_packet_fields(packet) when is_map(packet) do
    [
      {"Cause", "cause"},
      {"Attempted fix", "attempted_fix"},
      {"Needs", "needs"},
      {"Current state", "current_state"},
      {"Next decision", "next_decision"},
      {"Restart packet", "restart_packet"}
    ]
    |> Enum.map(fn {label, key} -> {label, blocker_packet_value(packet, key)} end)
    |> Enum.reject(fn {_label, value} -> is_nil(value) end)
  end

  defp blocker_packet_fields(_packet), do: []

  defp blocker_packet_kind_label(packet) do
    packet
    |> blocker_packet_value("kind")
    |> case do
      nil ->
        "Other"

      kind ->
        kind
        |> String.replace("_", " ")
        |> String.split()
        |> Enum.map_join(" ", &String.capitalize/1)
    end
  end

  defp blocker_packet_value(packet, key) when is_map(packet) do
    value = Map.get(packet, key) || Map.get(packet, blocker_packet_atom_key(key))

    case value do
      value when is_binary(value) ->
        value
        |> String.trim()
        |> case do
          "" -> nil
          value -> value
        end

      value when is_integer(value) ->
        Integer.to_string(value)

      value when is_float(value) ->
        Float.to_string(value)

      _value ->
        nil
    end
  end

  defp blocker_packet_value(_packet, _key), do: nil

  defp blocker_packet_atom_key("kind"), do: :kind
  defp blocker_packet_atom_key("cause"), do: :cause
  defp blocker_packet_atom_key("attempted_fix"), do: :attempted_fix
  defp blocker_packet_atom_key("needs"), do: :needs
  defp blocker_packet_atom_key("current_state"), do: :current_state
  defp blocker_packet_atom_key("next_decision"), do: :next_decision
  defp blocker_packet_atom_key("restart_packet"), do: :restart_packet
  defp blocker_packet_atom_key(_key), do: nil

  defp adapter_label(nil), do: "No adapter"
  defp adapter_label(:openai_chat), do: "OpenAI Chat"
  defp adapter_label("openai_chat"), do: "OpenAI Chat"

  defp adapter_label(adapter) do
    adapter
    |> to_string()
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end
end
