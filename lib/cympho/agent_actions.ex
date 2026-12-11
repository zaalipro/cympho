defmodule Cympho.AgentActions do
  @moduledoc """
  Parses and executes the `cympho-actions` contract emitted by runtime agents.

  Agents are allowed to request business side effects only through this JSON
  block. Execution is company-scoped and audited through the normal contexts.
  """

  import Ecto.Query, warn: false

  alias Cympho.{
    Activities,
    Agents,
    AuditTrail,
    Comments,
    Decisions,
    Documents,
    GoalRuns,
    IssueDigest,
    IssueThreadInteractions,
    Issues,
    PrincipalPermissions,
    PullRequestContract,
    Repo,
    RuntimeProfiles,
    WorkProducts
  }

  alias Cympho.AgentActions.Parser
  alias Cympho.AgentActions.Validation

  alias Cympho.Agents.Agent
  alias Cympho.Comments.Comment
  alias Cympho.Issues.{ExecutionState, Issue, SwarmEvents}
  alias Cympho.Projects.Project
  alias Cympho.WorkProducts.IssueWorkProduct
  alias Cympho.AuditTrail.Instrumenter
  alias Cympho.Companies.Company
  alias Cympho.GoalRuns.GoalRun

  require Logger

  # Hard cap on agent-action chain depth. `create_issue` from an agent action
  # increments the child's `request_depth`; once we exceed the cap, further
  # chained creation is rejected so a buggy CEO→CTO→engineer→engineer→...
  # storm cannot run away.
  @max_request_depth Application.compile_env(:cympho, [:agent_actions, :max_request_depth], 5)
  @max_active_child_issues_per_parent Application.compile_env(
                                        :cympho,
                                        [:agent_actions, :max_active_child_issues_per_parent],
                                        12
                                      )
  @roles Agent.role_strings()
  @task_assignment_permissions ~w(task.assign tasks.assign tasks:assign task.create tasks.create tasks:create)
  @task_assignment_permission_flags @task_assignment_permissions ++
                                      ~w(task_assign tasks_assign can_assign_tasks can_create_tasks canAssignTasks canCreateTasks)
  @delivery_roles Agent.delivery_roles()
  @repo_delivery_roles Agent.pr_delivery_roles()
  @text_only_delivery_adapters [:openai_chat]
  @planning_document_key "work-mode-plan"

  # Actions that read or mutate company-wide run state (or seat caps in part 3),
  # and `create_issue`, whose insert takes this lock anyway, acquire the Company
  # FOR NO KEY UPDATE lock at transaction entry, so earlier issue writes in the
  # same batch never take Issue before Company (contract B.2). The GoalRun lock
  # comes later, at the seed, before any initiative is written.
  @company_locked_action_types ~w(seed_mission_issues complete_goal spawn_agent create_issue)

  # Actions that change governance state require the agent's role to be in this
  # set. Lower-privileged agents that emit them are rejected with
  # `{:error, :unauthorized_action}` rather than executed.
  @governance_roles [:ceo, :cto]

  @type action :: map()

  @doc """
  Returns the compiled safety limits used by the agent-action executor.
  """
  def limits do
    %{
      max_actions: Parser.max_actions(),
      max_request_depth: @max_request_depth,
      max_active_child_issues_per_parent: @max_active_child_issues_per_parent,
      max_initiatives_per_seed: Parser.max_initiatives_per_seed()
    }
  end

  @doc """
  Parses exactly one fenced `cympho-actions` JSON block from an agent response.

  Recovery is best-effort: fence-label typos, generic ```json fences, bare
  `{"actions": ...}` payloads, truncated blocks, trailing commas, and raw
  newlines inside strings are repaired conservatively. Multiple *distinct*
  blocks stay a `:multiple_action_blocks` error (the prompt contract requires
  exactly one); byte-identical or semantically equal duplicates collapse.
  """
  @spec parse(String.t()) :: {:ok, [action()]} | {:error, atom() | tuple()}
  defdelegate parse(text), to: Parser

  @doc """
  Executes validated actions for an issue and agent.

  Options:
    * `:acting_run_id` - the heartbeat run whose turn emitted the actions. A
      batch that closes the issue leaves that run for its orchestrator to
      finalize with the turn's usage instead of cancelling it.
  """
  @spec execute(Issue.t(), Agent.t() | binary(), [action()], keyword()) ::
          {:ok, %{issue: Issue.t(), results: [map()]}} | {:error, term()}
  def execute(issue, agent, actions, opts \\ [])

  def execute(%Issue{} = issue, %Agent{} = agent, actions, opts) when is_list(actions) do
    actions = prepare_paired_comment_actions(actions)

    cond do
      cross_company?(issue, agent) ->
        {:error, :cross_company}

      Cympho.RateLimiting.AgentActionLimiter.check(agent.id) == {:error, :rate_limited} ->
        # The rejection comment is emitted post-check so the LLM sees it on
        # its next turn. Don't open a transaction we'll just roll back.
        maybe_emit_rejection_comment(issue, :rate_limited)
        {:error, :rate_limited}

      true ->
        with :ok <- Validation.ensure_no_contradictory_success(actions),
             :ok <- Validation.ensure_complete_goal_alone(actions),
             :ok <- Validation.ensure_work_mode_actions(issue, actions) do
          do_execute(issue, agent, actions, opts)
        else
          {:error, reason} ->
            maybe_emit_rejection_comment(issue, reason)
            {:error, reason}
        end
    end
  end

  def execute(%Issue{} = issue, agent_id, actions, opts) when is_binary(agent_id) do
    with {:ok, agent} <- Agents.get_agent(agent_id) do
      execute(issue, agent, actions, opts)
    end
  end

  def execute(_issue, _agent, _actions, _opts), do: {:error, :invalid_execution_context}

  @doc """
  True when the failure is an action-contract mistake the agent can fix on the
  next turn if assignment is kept (invalid kinds, thin reasons, quality gates,
  unauthorized role actions, unresolved turns, parse errors, etc.).

  Fail-closed tenant violations and executor crashes are not retriable — those
  need operator review rather than another autonomous attempt.
  """
  @spec retriable_contract_error?(term()) :: boolean()
  def retriable_contract_error?(:cross_company), do: false
  def retriable_contract_error?(:invalid_execution_context), do: false
  def retriable_contract_error?({:action_crashed, _}), do: false
  def retriable_contract_error?(:unresolved_current_issue), do: true
  def retriable_contract_error?(reason) when is_atom(reason), do: true

  def retriable_contract_error?(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    is_atom(elem(reason, 0))
  end

  def retriable_contract_error?(_), do: false

  defp prepare_paired_comment_actions(actions) do
    {actions, _last_comment} =
      Enum.reduce(actions, {[], nil}, fn action, {acc, last_comment} ->
        comment_body = paired_comment_body(action) || last_comment

        action =
          action
          |> maybe_backfill_approval_note(comment_body)
          |> maybe_mark_paired_submit_review(comment_body)

        {[action | acc], comment_body}
      end)

    Enum.reverse(actions)
  end

  defp paired_comment_body(%{"type" => "comment", "body" => body}) when is_binary(body) do
    if String.trim(body) == "", do: nil, else: body
  end

  defp paired_comment_body(_action), do: nil

  defp maybe_backfill_approval_note(%{"type" => "approve_issue"} = action, comment_body)
       when is_binary(comment_body) do
    case Map.get(action, "notes") do
      notes when is_binary(notes) ->
        if String.trim(notes) == "", do: Map.put(action, "notes", comment_body), else: action

      nil ->
        Map.put(action, "notes", comment_body)

      _ ->
        action
    end
  end

  defp maybe_backfill_approval_note(action, _comment_body), do: action

  defp maybe_mark_paired_submit_review(%{"type" => "submit_review"} = action, comment_body)
       when is_binary(comment_body) do
    comment = %{body: comment_body}
    receipt = IssueDigest.audit_last_action_receipt(comment)

    if IssueDigest.meaningful_comment?(comment) and receipt.status == :ok do
      Map.put(action, :paired_comment?, true)
    else
      action
    end
  end

  defp maybe_mark_paired_submit_review(action, _comment_body), do: action

  defp action_type(%{"type" => type}) when is_binary(type), do: type
  defp action_type(%{"type" => type}) when is_atom(type), do: Atom.to_string(type)
  defp action_type(%{type: type}) when is_binary(type), do: type
  defp action_type(%{type: type}) when is_atom(type), do: Atom.to_string(type)
  defp action_type(_), do: nil

  defp do_execute(%Issue{} = issue, %Agent{} = agent, actions, opts) do
    # Terminal run callbacks are deliberately deferred while this batch owns
    # the outer transaction.  A later action may roll the batch back, so
    # irreversible checkout/provider/usage/audit/broadcast effects must not
    # escape before the commit boundary.
    previous_defer_marker = Process.get(:cympho_agent_actions_defer_terminal_effects, :absent)
    previous_terminal_effects = Cympho.HeartbeatEngine.deferred_terminal_effects_snapshot()
    nested_defer? = previous_defer_marker == true
    _ = Cympho.HeartbeatEngine.clear_deferred_terminal_effects()
    Process.put(:cympho_agent_actions_defer_terminal_effects, true)
    # Terminal issue cleanup runs deep inside the batch, so the acting run is
    # scoped to it the same way as the defer marker.
    previous_acting_run_id = Process.get(:cympho_agent_actions_acting_run_id, :absent)

    case Keyword.get(opts, :acting_run_id) do
      nil -> :ok
      run_id -> Process.put(:cympho_agent_actions_acting_run_id, run_id)
    end

    try do
      result =
        Repo.transaction(fn ->
          if issue.company_id &&
               Enum.any?(actions, &(action_type(&1) in @company_locked_action_types)) do
            # This mutex must not block inserts that reference Company.
            _ =
              Repo.one(
                from c in Company,
                  where: c.id == ^issue.company_id,
                  lock: "FOR NO KEY UPDATE"
              )
          end

          # Thread a fresh issue through the action loop. Earlier actions can
          # mutate status (e.g. submit_review → :in_review, approve_issue → :done)
          # and later actions in the same batch must see the new state — using a
          # single `current_issue` snapshot causes silent corruption when actions
          # are chained.
          initial_issue = Issues.get_issue!(issue.id)

          case Validation.ensure_work_mode_actions(initial_issue, actions) do
            :ok -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

          {final_issue, results} =
            actions
            |> Enum.with_index()
            |> Enum.reduce({initial_issue, []}, fn {action, index}, {current_issue, acc} ->
              action = resolve_action_context(action, current_issue, agent)

              with :ok <- authorize_action(action, current_issue, agent),
                   {:ok, action_result} <- execute_action(current_issue, agent, action) do
                log_action(current_issue, agent, action, action_result)

                # Refetch only when the action could have mutated the issue;
                # cheap actions like `comment` or `attach_work_product` don't
                # change status / assignee.
                next_issue =
                  if mutates_issue?(action),
                    do: Issues.get_issue!(issue.id),
                    else: current_issue

                {next_issue, [action_result | acc]}
              else
                {:error, reason} ->
                  Logger.warning("agent action batch rolled back",
                    issue_id: issue.id,
                    agent_id: agent.id,
                    company_id: issue.company_id,
                    component: "agent_actions",
                    action_type: action["type"],
                    action_index: index,
                    batch_size: length(actions),
                    reason: inspect(reason)
                  )

                  Repo.rollback(reason)
              end
            end)

          results = Enum.reverse(results)

          must_park_run_seed? =
            final_issue.status == :in_progress and final_issue.assignee_id == agent.id and
              Enum.any?(results, fn
                %{type: "seed_mission_issues", run_seed: true} = result ->
                  create_issue_result?(result)

                _ ->
                  false
              end)

          final_issue = maybe_auto_block_after_decomposition(final_issue, agent, results)

          parked? =
            final_issue.status == :blocked and is_nil(final_issue.assignee_id) and
              is_nil(final_issue.checkout_run_id) and is_nil(final_issue.checked_out_at) and
              final_issue.monitor_state["decomposition_parked"] == true and
              final_issue.monitor_state["decomposition_owner_id"] == agent.id

          if must_park_run_seed? and not parked? do
            # Roll back batch rows; Issues.create_issue already broadcast {:issue_created, issue}.
            Repo.rollback(:seed_planning_issue_not_parked)
          end

          %{issue: final_issue, results: results}
        end)

      case result do
        {:ok, ok_result} ->
          if nested_defer? do
            current = Cympho.HeartbeatEngine.deferred_terminal_effects_snapshot()

            _ =
              Cympho.HeartbeatEngine.restore_deferred_terminal_effects(%{
                runs: current.runs ++ previous_terminal_effects.runs,
                issues: current.issues ++ previous_terminal_effects.issues,
                runtime_stops: current.runtime_stops ++ previous_terminal_effects.runtime_stops,
                issue_updates: current.issue_updates ++ previous_terminal_effects.issue_updates,
                issue_releases:
                  current.issue_releases ++ previous_terminal_effects.issue_releases,
                activity_events:
                  current.activity_events ++ previous_terminal_effects.activity_events,
                callbacks: current.callbacks ++ previous_terminal_effects.callbacks
              })
          else
            restore_terminal_effect_marker(previous_defer_marker)
            _ = Cympho.HeartbeatEngine.flush_deferred_terminal_effects()

            _ =
              Cympho.HeartbeatEngine.restore_deferred_terminal_effects(previous_terminal_effects)
          end

          {:ok, ok_result}

        {:error, reason} ->
          _ = Cympho.HeartbeatEngine.clear_deferred_terminal_effects()
          _ = Cympho.HeartbeatEngine.restore_deferred_terminal_effects(previous_terminal_effects)
          # The transaction rolled back, which means any system_comment
          # written inside an execute_action clause was discarded too.
          # Re-emit the rejection comment outside the transaction so the
          # LLM sees it on its next turn and self-corrects.
          maybe_emit_rejection_comment(issue, reason)
          {:error, reason}
      end
    rescue
      exception ->
        _ = Cympho.HeartbeatEngine.clear_deferred_terminal_effects()
        _ = Cympho.HeartbeatEngine.restore_deferred_terminal_effects(previous_terminal_effects)
        # An executor crash (bad data, unexpected state) must degrade to a
        # failed batch with a reason — never crash the orchestrator run. The
        # transaction already rolled back when the exception propagated.
        Logger.error("agent action batch crashed",
          issue_id: issue.id,
          agent_id: agent.id,
          company_id: issue.company_id,
          component: "agent_actions",
          reason: Exception.message(exception)
        )

        {:error, {:action_crashed, Exception.message(exception)}}
    after
      restore_terminal_effect_marker(previous_defer_marker)
      restore_acting_run_marker(previous_acting_run_id)
    end
  end

  defp restore_acting_run_marker(:absent),
    do: Process.delete(:cympho_agent_actions_acting_run_id)

  defp restore_acting_run_marker(run_id),
    do: Process.put(:cympho_agent_actions_acting_run_id, run_id)

  defp restore_terminal_effect_marker(:absent),
    do: Process.delete(:cympho_agent_actions_defer_terminal_effects)

  defp restore_terminal_effect_marker(value),
    do: Process.put(:cympho_agent_actions_defer_terminal_effects, value)

  defp maybe_emit_rejection_comment(%Issue{} = issue, :no_supervisor_to_review) do
    system_comment(
      issue,
      "submit_review rejected: you are the CEO and have no supervisor to route this to. " <>
        "Use approve_issue when sub-issues are complete, or create_issue to delegate further."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:children_not_done, child_ids}) do
    labels =
      from(i in Issue,
        where: i.id in ^child_ids,
        select: i.identifier
      )
      |> Repo.all()
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    label_part = if labels == "", do: "", else: " (#{labels})"

    system_comment(
      issue,
      "approve_issue rejected: #{length(child_ids)} sub-issue(s) still open#{label_part}. " <>
        "Wait for them to reach :done, or request_changes / block_issue if they're stuck."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :unauthorized_action) do
    system_comment(
      issue,
      "Action rejected: only CEO/CTO agents may emit approve_issue, request_changes, or block_issue. " <>
        "Use submit_review to escalate, or comment to explain."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :self_approval_blocked) do
    system_comment(
      issue,
      "approve_issue rejected: you submitted this work for review, so a different agent must approve it. " <>
        "Wait for the reviewer, or request_changes / block_issue if it is stuck."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:delegate_target_stopped, target_id, governance_status}
       ) do
    system_comment(
      issue,
      "delegate rejected: agent #{target_id} is #{governance_status} and cannot take work. " <>
        "Pick a different agent from the team status block, use role-based handoff, " <>
        "or spawn_agent if the role has no usable capacity left."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:work_mode_action_forbidden, :planning, action_type}
       ) do
    system_comment(
      issue,
      "#{action_type} rejected: this issue is in Plan first mode. Attach a planning document and use request_confirmation; implementation, delegation, and operational side effects stay locked until the owner accepts."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:work_mode_action_forbidden, :ask, action_type}
       ) do
    system_comment(
      issue,
      "#{action_type} rejected: this issue is in Ask me first mode. Use one ask_user_questions action with 1–5 structured questions and wait for the owner response."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:work_mode_interaction_required, mode}) do
    expected = if mode == :ask, do: "ask_user_questions", else: "request_confirmation"

    system_comment(
      issue,
      "Action batch rejected: #{mode} mode must end with exactly one #{expected} interaction so the issue pauses for the owner."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:work_mode_interaction_count, mode, 1}) do
    system_comment(
      issue,
      "Action batch rejected: #{mode} mode accepts exactly one structured owner interaction per turn."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :planning_document_required) do
    system_comment(
      issue,
      "request_confirmation rejected: Plan first mode needs a reviewable planning document before approval. Attach a document work product with the plan in `description` or `payload.text`, then request confirmation; Cympho will pin the confirmation to that revision."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:invalid_role, roles}) do
    system_comment(
      issue,
      "request_changes rejected: `role` must name the delivery/rework owner receiving the issue. " <>
        "Use one of: #{Enum.join(roles, ", ")}. Do not route changes back to the reviewer role."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:submit_review_role_unresolved, roles}
       ) do
    system_comment(
      issue,
      "submit_review rejected: `role` was omitted and no previous reviewer or supervisor " <>
        "could be inferred. Provide one of: #{Enum.join(roles, ", ")}."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:task_assignment_permission_required, role}
       ) do
    system_comment(
      issue,
      "create_issue rejected: #{Agent.role_label(role)} task assignment requires an explicit `task.assign` or `task.create` grant for this agent. " <>
        "Use submit_review or escalate to CEO/CTO, or ask an admin for a scoped principal permission grant."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:task_assignment_target_forbidden, role}
       ) do
    system_comment(
      issue,
      "create_issue rejected: non-governance agents cannot create #{Agent.role_label(role)} governance work. " <>
        "Escalate to CEO/CTO for governance-level decomposition."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :unauthorized_swarm_worker_complete) do
    system_comment(
      issue,
      "swarm_worker_complete rejected: only the assigned hidden one-time swarm worker can close its own worker packet issue."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :rate_limited) do
    system_comment(
      issue,
      "Action batch rejected: this agent exceeded the per-minute action limit. " <>
        "Slow down and re-emit the actions on a later turn."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :no_code_changes_since_last_review) do
    system_comment(
      issue,
      "[blocked] submit_review rejected: the PR head SHA matches the last review submission. " <>
        "Push at least one new commit that addresses the prior review comments before resubmitting. " <>
        "If the changes were truly no-ops (e.g. the prior reviewer agreed offline), pass " <>
        "`\"force_resubmit\": true` in the action."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:quality_gate_failed, action_type, gaps}
       ) do
    gap_list = gaps |> Enum.map(&Validation.quality_gap_label/1) |> Enum.join(", ")
    instruction = Validation.quality_gate_instruction(action_type, gaps)

    system_comment(
      issue,
      "#{action_type} rejected: missing review evidence (#{gap_list}). #{instruction}"
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:contradictory_success_signal, action_type}
       ) do
    system_comment(
      issue,
      "#{action_type} rejected: the action batch declares blocked or incomplete work while also trying to advance delivery. " <>
        "If work is blocked, emit `block_issue` with a recoverable `[blocked]` note. " <>
        "If work is complete, remove blocked/cannot-proceed language and provide delivery or review evidence."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:review_gates_blocked, %{status: status, blockers: blockers, message: message}}
       ) do
    action_type = if status == :done, do: "approve_issue", else: "submit_review"

    prompts =
      blockers
      |> Enum.map(& &1.prompt)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.join(" ")

    system_comment(issue, "#{action_type} rejected: #{message}. #{prompts}")
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:runtime_capability_blocked, action_type, adapter}
       ) do
    system_comment(
      issue,
      "#{action_type} rejected: #{adapter} is a text/action adapter or non-coding runtime and cannot create or verify repo artifacts. " <>
        "Do not claim file changes, test runs, branches, or PRs from this runtime configuration. " <>
        "Delegate to a repo-capable runtime or block with the missing runtime/evidence."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:spawn_agent_existing_capacity, role, candidates}
       ) do
    system_comment(
      issue,
      "spawn_agent rejected: #{Agent.role_label(role)} capacity already exists. " <>
        "Use delegate, create_issue, or handoff for existing eligible agents first: #{candidates}."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:spawn_agent_repo_runtime_required, role, adapter}
       ) do
    system_comment(
      issue,
      "spawn_agent rejected: #{Agent.role_label(role)} hires must use a repo-capable runtime. " <>
        "#{adapter_label(adapter)} cannot edit files, run tests, create branches, or produce PR evidence. " <>
        "Use Codex, Claude Code, Cursor, OpenClaw, a coding Process preset, or Agrenting push delivery."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:delivery_brief_too_thin, role, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "create_issue rejected: #{Agent.role_label(role)} delivery brief is too thin. #{next_prompt}.",
      "delivery",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:mission_initiative_too_thin, title, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "seed_mission_issues rejected: initiative #{inspect(title)} is too thin for mission seeding. #{next_prompt}.",
      "initiative",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:spec_review_delivery_brief_too_thin, role, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "approve_issue rejected: #{Agent.role_label(role)} release brief is too thin for runtime dispatch. #{next_prompt}.",
      "delivery",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:delegate_delivery_brief_too_thin, role, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "delegate rejected: #{Agent.role_label(role)} directive is too thin for runtime dispatch. #{next_prompt}.",
      "delivery",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:handoff_delivery_brief_too_thin, role, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "handoff rejected: #{Agent.role_label(role)} directive is too thin for runtime dispatch. #{next_prompt}.",
      "delivery",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:intervene_delivery_brief_too_thin, mode, role, next_prompt, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "intervene #{mode} rejected: #{Agent.role_label(role)} recovery directive is too thin for runtime dispatch. #{next_prompt}.",
      "delivery",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:request_changes_feedback_too_thin, role, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "request_changes rejected: #{Agent.role_label(role)} review feedback is too thin for another delivery run.",
      "review",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:force_fix_pr_feedback_too_thin, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "force_fix_pr rejected: PR fix feedback is too thin for another delivery run.",
      "review",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:block_issue_reason_too_thin, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "block_issue rejected: blocker reason is too thin to recover later.",
      "blocker",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:invalid_blocker_kind, kind, allowed}
       ) do
    allowed_list =
      allowed
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.join(", ")

    system_comment(
      issue,
      "block_issue rejected: unknown blocker_kind #{inspect(kind)}. " <>
        "Allowed kinds: #{allowed_list}. " <>
        "Common aliases (owner_clarification, missing_requirements, needs_info, thin_brief, " <>
        "ci_failed, credentials, merge_conflict) map to the canonical set automatically — " <>
        "retry with a valid kind and a full `[blocked]` reason packet."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:governance_reason_missing, action_name}
       ) do
    system_comment(
      issue,
      "#{action_name} rejected: `reason` is required. " <>
        "For block_issue include a full `[blocked]` packet (Cause, Attempted fix, Needs, " <>
        "Current state, Next decision, Restart packet) and a valid blocker_kind " <>
        "(#{Enum.join(Validation.block_reason_kinds(), ", ")})."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:governance_reason_too_short, action_name, min_length}
       ) do
    system_comment(
      issue,
      "#{action_name} rejected: `reason` must be at least #{min_length} characters. " <>
        "Expand the reason with a recoverable packet and retry — assignment is kept so you can self-correct."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:approval_note_too_thin, role, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "approve_issue rejected: #{Agent.role_label(role)} approval note is too thin for owner memory.",
      "approval",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:escalation_reason_too_thin, missing, scaffold}
       ) do
    too_thin_comment(
      issue,
      "escalate rejected: escalation reason is too thin for a supervisor to act.",
      "escalation",
      missing,
      scaffold
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:request_depth_exceeded, current, max}
       ) do
    system_comment(
      issue,
      "create_issue rejected: request depth #{current} would exceed the maximum allowed " <>
        "depth of #{max}. Stop delegating further; either do the work yourself, " <>
        "block_issue with a reason, or escalate via submit_review."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:child_issue_limit_exceeded, current, max}
       ) do
    system_comment(
      issue,
      "create_issue rejected: this issue already has #{current} active sub-issue(s), " <>
        "reaching the limit of #{max}. Stop splitting for now; review, finish, " <>
        "request changes, or block the existing sub-issues before adding more."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:invalid_agent_target_id, action_name, target_id}
       ) do
    system_comment(
      issue,
      "#{action_name} rejected: `to_agent_id` must be a full agent UUID, got #{inspect(target_id)}. " <>
        "Copy the complete value from Team status `id:` rather than a short display id."
    )
  end

  defp maybe_emit_rejection_comment(
         %Issue{} = issue,
         {:agent_target_not_found, action_name, target_id}
       ) do
    system_comment(
      issue,
      "#{action_name} rejected: no agent exists for `to_agent_id` #{inspect(target_id)}. " <>
        "Use a currently listed Team status `id:` value or hand off by role."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:goal_not_found, goal_id}) do
    system_comment(
      issue,
      "seed_mission_issues rejected: goal_id #{inspect(goal_id)} is not a goal of this company. " <>
        "Use the id of an active mission goal."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :seed_planning_task_closed_or_replaced) do
    system_comment(
      issue,
      "seed_mission_issues rejected: this Mission Planning task was closed or replaced. Planning continues on the run's current planning task."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:seed_goal_run_not_running, :paused}) do
    system_comment(
      issue,
      "seed_mission_issues rejected: this goal's hands-off run is paused, so no new work can be seeded under it. Resume this run to seed again."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:seed_goal_run_not_running, _status}) do
    system_comment(
      issue,
      "seed_mission_issues rejected: this goal's hands-off run has ended, so no new work can be seeded under it. Start a new run to seed again."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:complete_goal_not_alone, action_type}) do
    system_comment(
      issue,
      "complete_goal rejected: send it alone, with only `comment` actions beside it (this batch also had `#{action_type}`). Seed new work or complete the goal, not both."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :complete_goal_no_running_run) do
    system_comment(
      issue,
      "complete_goal rejected: this company has no running hands-off run. Report a finished goal with an `[owner_update]` comment instead."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :complete_goal_not_planning_task) do
    system_comment(
      issue,
      "complete_goal rejected: emit it only on the hands-off run's own Mission Planning task."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:complete_goal_wrong_goal, goal_id}) do
    system_comment(
      issue,
      "complete_goal rejected: #{inspect(goal_id)} is not the goal of the running hands-off run. Use the goal id from the Hands-off goal block."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:complete_goal_open_work, labels}) do
    shown = labels |> Enum.take(10) |> Enum.map_join(", ", &to_string/1)

    system_comment(
      issue,
      "complete_goal rejected: #{length(labels)} task(s) under this goal are still in todo, in progress, in review, or about to resume (#{shown}). Wait for them to finish, then complete the goal."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :complete_goal_no_done_work) do
    system_comment(
      issue,
      "complete_goal rejected: no task under this goal was finished since the run started. Seed work toward the success criteria first."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, :complete_goal_evidence_unmatched) do
    system_comment(
      issue,
      "complete_goal rejected: `evidence` must name, by its identifier (for example ACM-12), at least one task under this goal that was finished during this run."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:hands_off_owner_wait, action_type}) do
    system_comment(
      issue,
      "#{action_type} rejected: this task is under a hands-off run, so no owner will answer. " <>
        "Decide from the goal and the evidence you have, or use an allowed exit; if you are not the CEO, pass the decision up to the CEO."
    )
  end

  defp maybe_emit_rejection_comment(%Issue{} = issue, {:hands_off_planning_move, type}) do
    system_comment(
      issue,
      "`#{type}` rejected: this is the hands-off run's Mission Planning task. " <>
        "End the turn with `seed_mission_issues` or `complete_goal`; only `comment` may go with `complete_goal`."
    )
  end

  defp maybe_emit_rejection_comment(_issue, _reason), do: :ok

  # Actions that change the issue's persistent state. After running one of
  # these we must refetch before the next action sees the issue, otherwise
  # later actions read stale status / assignee / execution_state.
  @mutating_action_types ~w(
    create_issue submit_review approve_issue request_changes
    block_issue handoff set_pr_url
    seed_mission_issues delegate escalate intervene
    merge_pr force_fix_pr resolve_conflict cancel_issue
    swarm_worker_complete ask_user_questions request_confirmation
    complete_goal
  )
  defp mutates_issue?(%{"type" => type}) when type in @mutating_action_types, do: true
  defp mutates_issue?(_), do: false

  # Fail-closed: either side missing/blank company_id, or unequal company_ids,
  # is cross-tenant. Matches Issues.checkout_issue/3 and Runtime.preflight/3.
  defp cross_company?(%Issue{company_id: a}, %Agent{company_id: b})
       when is_binary(a) and a != "" and is_binary(b) and b != "",
       do: a != b

  defp cross_company?(_issue, _agent), do: true

  # Governance actions (approve, request_changes, block) require the agent to
  # hold a governance role. Lower-privileged agents that emit them are rejected.
  defp authorize_action(%{"type" => type} = action, %Agent{} = agent)
       when type in ["attach_work_product", "set_pr_url"] do
    if non_repo_runtime_delivery_claim?(action, agent) do
      {:error, {:runtime_capability_blocked, type, adapter_label(agent.adapter)}}
    else
      :ok
    end
  end

  defp authorize_action(%{"type" => type}, %Agent{role: role})
       when type in ["approve_issue", "request_changes", "block_issue"] do
    if role in @governance_roles, do: :ok, else: {:error, :unauthorized_action}
  end

  # Seeding mission-level work is a CEO-only privilege. The CEO is the only
  # role allowed to materialize an entire initiative tree from a mission goal
  # in a single batch — every other role decomposes via `create_issue`.
  defp authorize_action(%{"type" => "seed_mission_issues"}, %Agent{role: :ceo}), do: :ok

  defp authorize_action(%{"type" => "seed_mission_issues"}, _agent),
    do: {:error, :unauthorized_action}

  # Declaring a hands-off run's goal met is a CEO-only privilege (spec 5.2).
  defp authorize_action(%{"type" => "complete_goal"}, %Agent{role: :ceo}), do: :ok

  defp authorize_action(%{"type" => "complete_goal"}, _agent),
    do: {:error, :unauthorized_action}

  # spawn_agent, delegate, and intervene are governance-tier actions: only
  # CEO/CTO can add headcount, push work onto a specific subordinate, or
  # forcibly redirect a stalled issue. Rank checks against the target
  # role/agent happen in the executor.
  defp authorize_action(%{"type" => type}, %Agent{role: role})
       when type in ["spawn_agent", "delegate", "intervene"] do
    if role in @governance_roles, do: :ok, else: {:error, :unauthorized_action}
  end

  # Merge mechanics: release_engineer is the primary owner; CTO/CEO can
  # also drive a merge in a pinch. Engineer cannot merge their own PR —
  # this preserves the four-eyes principle without requiring board approval.
  defp authorize_action(%{"type" => "merge_pr"}, %Agent{role: role})
       when role in [:release_engineer, :cto, :ceo],
       do: :ok

  defp authorize_action(%{"type" => "merge_pr"}, _agent),
    do: {:error, :unauthorized_action}

  # `force_fix_pr` is a governance-tier review action — CTO/CEO route an
  # engineer back with structured feedback. release_engineer can do this too
  # because they catch CI failures and need a way to push it back.
  defp authorize_action(%{"type" => "force_fix_pr"}, %Agent{role: role})
       when role in [:cto, :ceo, :release_engineer],
       do: :ok

  defp authorize_action(%{"type" => "force_fix_pr"}, _agent),
    do: {:error, :unauthorized_action}

  # Anyone can resolve their own merge conflicts. release_engineer takes
  # the lead but engineers can fix conflicts on their own PRs.
  defp authorize_action(%{"type" => "resolve_conflict"}, _agent), do: :ok

  # cancel_issue is a strategic action — only governance roles can decide
  # an issue is no longer needed. Distinct from `intervene cancel` which
  # is supervisor-driven recovery on a stalled issue.
  defp authorize_action(%{"type" => "cancel_issue"}, %Agent{role: role})
       when role in @governance_roles,
       do: :ok

  defp authorize_action(%{"type" => "cancel_issue"}, _agent),
    do: {:error, :unauthorized_action}

  # escalate is the inverse of governance: any non-CEO role can ask for boss
  # intervention. The CEO has no parent, so escalation from the CEO is a
  # no-op and we reject it explicitly.
  defp authorize_action(%{"type" => "escalate"}, %Agent{role: :ceo, parent_id: nil}),
    do: {:error, :no_supervisor_to_escalate}

  defp authorize_action(%{"type" => "escalate"}, _agent), do: :ok

  defp authorize_action(_action, _agent), do: :ok

  defp non_repo_runtime_delivery_claim?(action, %Agent{} = agent) do
    repo_delivery_claim?(action) and
      not Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(agent, load_secret_keys?: true)
  end

  defp text_only_adapter?(adapter) do
    adapter
    |> normalize_adapter()
    |> then(&(&1 in @text_only_delivery_adapters))
  end

  defp normalize_adapter(adapter) when is_atom(adapter), do: adapter

  defp normalize_adapter(adapter) when is_binary(adapter) do
    case String.downcase(adapter) do
      "openai_chat" -> :openai_chat
      _ -> :unknown
    end
  end

  defp normalize_adapter(_adapter), do: :unknown

  defp adapter_label(:openai_chat), do: "OpenAI Chat"
  defp adapter_label("openai_chat"), do: "OpenAI Chat"
  defp adapter_label(:process), do: "Process"
  defp adapter_label("process"), do: "Process"
  defp adapter_label(:agrenting), do: "Agrenting"
  defp adapter_label("agrenting"), do: "Agrenting"
  defp adapter_label(adapter), do: adapter |> to_string() |> String.replace("_", " ")

  defp repo_delivery_claim?(%{"type" => "set_pr_url"}), do: true

  defp repo_delivery_claim?(%{"type" => "attach_work_product"} = action) do
    Parser.work_product_kind(action) == "code_change" or github_pull_request_url?(action["url"])
  end

  defp repo_delivery_claim?(_action), do: false

  defp github_pull_request_url?(url) when is_binary(url) do
    match?({:ok, _}, Cympho.Github.parse_pull_request_url(url))
  end

  defp github_pull_request_url?(_url), do: false

  def unresolved_current_issue?(%Issue{} = issue, %Agent{} = agent) do
    case Repo.get(Issue, issue.id) do
      %Issue{status: :in_progress, assignee_id: agent_id} when agent_id == agent.id -> true
      _ -> false
    end
  end

  def unresolved_current_issue?(%Issue{} = issue, agent_id) when is_binary(agent_id) do
    case Agents.get_agent(agent_id) do
      {:ok, agent} -> unresolved_current_issue?(issue, agent)
      {:error, _} -> false
    end
  end

  def unresolved_current_issue?(_issue, _agent), do: false

  defp authorize_action(%{"type" => "create_issue"} = action, %Issue{} = issue, %Agent{} = agent) do
    target_role = role_to_atom(action["role"])

    cond do
      is_nil(target_role) ->
        {:error, {:invalid_role, @roles}}

      agent.role in @governance_roles ->
        :ok

      target_role in @governance_roles ->
        {:error, {:task_assignment_target_forbidden, target_role}}

      task_assignment_granted?(agent, issue) ->
        :ok

      true ->
        {:error, {:task_assignment_permission_required, target_role}}
    end
  end

  defp authorize_action(action, _issue, %Agent{} = agent), do: authorize_action(action, agent)

  defp task_assignment_granted?(%Agent{} = agent, %Issue{} = issue) do
    agent_permission_flag?(agent.permissions) or
      agent_permission_flag?(agent.capabilities) or
      Enum.any?(@task_assignment_permissions, fn permission ->
        PrincipalPermissions.has_permission_in_scope?(
          agent.id,
          "agent",
          permission,
          task_assignment_scopes(issue)
        )
      end)
  end

  defp task_assignment_scopes(%Issue{} = issue) do
    [
      company: issue.company_id,
      project: issue.project_id,
      goal: issue.goal_id,
      issue: issue.id
    ]
  end

  defp agent_permission_flag?(map) when is_map(map) do
    Enum.any?(@task_assignment_permission_flags, &truthy?(Map.get(map, &1))) or
      permission_list_includes?(Map.get(map, "permissions")) or
      permission_list_includes?(Map.get(map, :permissions)) or
      nested_permission_flag?(map, "task", "assign") or
      nested_permission_flag?(map, "task", "create") or
      nested_permission_flag?(map, "tasks", "assign") or
      nested_permission_flag?(map, "tasks", "create")
  end

  defp agent_permission_flag?(_), do: false

  defp nested_permission_flag?(map, namespace, action) do
    case Map.get(map, namespace) || Map.get(map, String.to_atom(namespace)) do
      nested when is_map(nested) ->
        truthy?(Map.get(nested, action) || Map.get(nested, String.to_atom(action)))

      _ ->
        false
    end
  end

  defp permission_list_includes?(permissions) when is_list(permissions) do
    Enum.any?(permissions, &(to_string(&1) in @task_assignment_permissions))
  end

  defp permission_list_includes?(_), do: false

  defp execute_action(issue, agent, %{"type" => "create_issue"} = action) do
    current_depth = issue.request_depth || 0
    active_children = active_child_issue_count(issue)
    max_depth = company_limit(issue, "max_request_depth", @max_request_depth)

    max_children =
      company_limit(
        issue,
        "max_active_child_issues_per_parent",
        @max_active_child_issues_per_parent
      )

    cond do
      current_depth >= max_depth ->
        {:error, {:request_depth_exceeded, current_depth, max_depth}}

      active_children >= max_children ->
        {:error, {:child_issue_limit_exceeded, active_children, max_children}}

      true ->
        with :ok <- Validation.ensure_delivery_brief_ready(action) do
          do_create_issue(issue, agent, action)
        end
    end
  end

  # CEO has no supervisor — submit_review would set assignee_id to nil and
  # the dispatcher would re-route the issue right back to the CEO. Reject
  # explicitly. The rejection system-comment is emitted post-transaction in
  # execute/3 (since the rollback would otherwise discard it).
  defp execute_action(_issue, %Agent{role: :ceo, parent_id: nil}, %{"type" => "submit_review"}) do
    {:error, :no_supervisor_to_review}
  end

  defp execute_action(issue, agent, %{"type" => "submit_review"} = action) do
    with :ok <- ensure_submit_review_role(action),
         assignee_id = Issues.resolve_reviewer(issue, agent, action["role"]),
         note = action["notes"] || "Submitted for #{human_role(action["role"])} review.",
         :ok <- Validation.ensure_submit_review_quality(issue, agent, action),
         :ok <- ensure_head_sha_changed_since_last_review(issue, action),
         {:ok, _comment} <- maybe_submit_review_comment(issue, agent, action, note),
         {:ok, issue_with_comment} <- Issues.get_issue(issue.id),
         # Count THIS agent's own still-active run as completing — otherwise
         # submitting review mid-run trips "1 run still active" (or, with the
         # run dropped, an older failed attempt becomes the latest terminal
         # evidence). agent_id stays nil: any assigned role may submit, and
         # the 3-arg transition would demand a CTO/CEO reviewer role.
         {:ok, transitioned} <-
           Issues.transition_issue_with_review_gates(issue_with_comment, :in_review, nil,
             acting_agent_id: agent.id
           ),
         {:ok, updated} <-
           update_workflow_issue(transitioned, agent, %{
             assignee_id: assignee_id,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: action["role"],
             last_reviewer_id: assignee_id || transitioned.last_reviewer_id,
             monitor_state:
               transitioned
               |> stamp_last_review_sha(action)
               |> stamp_last_review_submitter(agent)
           }) do
      # Wake the reviewer immediately (or poll_now when unassigned) so the
      # review chain does not wait on the ~30s dispatcher poll.
      # Reason must be an AgentWake-allowlisted string; agent_handoff is the
      # existing next-owner signal used by handoff/spec approval.
      _ =
        wake_next_owner(updated, "agent_handoff", %{
          "from_agent_id" => agent.id,
          "role" => action["role"],
          "via" => "submit_review"
        })

      {:ok, %{type: "submit_review", issue_id: updated.id}}
    end
  end

  defp execute_action(issue, agent, %{"type" => "approve_issue"} = action) do
    cond do
      spec_review_pending?(issue) ->
        execute_spec_review_approval(issue, agent, action)

      true ->
        execute_delivery_approval(issue, agent, action)
    end
  end

  defp execute_action(issue, agent, %{"type" => "request_changes"} = action) do
    with :ok <- ensure_request_changes_role(action),
         :ok <- Validation.ensure_governance_quality(action, "request_changes"),
         :ok <- Validation.ensure_request_changes_feedback_ready(action),
         reason = tagged_review_note(action["reason"] || "Changes requested."),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: action["role"],
             last_reviewer_id: agent.id
           }),
         # Name a concrete rework owner when capacity exists so wake can target
         # them immediately; fall back to role-pool + poll_now when none.
         {:ok, updated} <- assign_handoff_owner_for_dispatch(updated, action["role"]),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, reason) do
      _ =
        record_governance_decision(
          updated,
          agent,
          action,
          "review_rejection",
          "denied",
          %{role_redirect: action["role"]}
        )

      _ = maybe_record_swarm_request_changes(updated, agent, action)

      # Wake the rework owner (or poll_now when still unassigned) so delivery
      # does not wait on the next dispatcher poll cycle.
      _ =
        wake_next_owner(updated, "agent_handoff", %{
          "from_agent_id" => agent.id,
          "role" => action["role"],
          "via" => "request_changes"
        })

      {:ok, %{type: "request_changes", issue_id: updated.id}}
    end
  end

  defp execute_action(issue, agent, %{"type" => "block_issue"} = action) do
    # Resolve synonym kinds (e.g. "missing_requirements" -> "owner_input_needed")
    # before validating, so a naming near-miss blocks cleanly instead of failing.
    action = Validation.canonicalize_blocker_kind(action)

    with :ok <- Validation.ensure_governance_quality(action, "block_issue"),
         reason = tagged_blocked_note(action["reason"] || "Agent blocked this issue."),
         blocker_kind = Map.get(action, "blocker_kind") || "other",
         blocker_packet = Validation.blocker_packet(action, agent),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :blocked,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil,
             monitor_state:
               (issue.monitor_state || %{})
               |> Map.put("block_reason_kind", blocker_kind)
               |> Map.put("blocker_packet", blocker_packet)
           }),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, reason) do
      _ =
        record_governance_decision(
          updated,
          agent,
          action,
          "block",
          "deferred",
          %{blocker_kind: blocker_kind, blocker_packet: blocker_packet}
        )

      _ = maybe_record_swarm_blocked(updated, agent, action)

      {:ok, %{type: "block_issue", issue_id: updated.id}}
    end
  end

  defp execute_action(issue, agent, %{"type" => "comment"} = action) do
    body = action["body"] |> to_string() |> String.trim()

    case recent_duplicate_comment(issue, agent, body) do
      %{id: comment_id} ->
        # A retried run re-emitting the same comment must not double-post.
        {:ok, %{type: "comment", comment_id: comment_id, duplicate: true}}

      nil ->
        with {:ok, comment} <- maybe_agent_comment(issue, agent, action["body"]) do
          {:ok, %{type: "comment", comment_id: comment.id}}
        end
    end
  end

  defp execute_action(issue, agent, %{"type" => "ask_user_questions"} = action) do
    create_owner_interaction(issue, agent, :ask_user_questions, %{
      "message" => action["message"] || "The agent needs your answers before continuing.",
      "questions" => action["questions"]
    })
  end

  defp execute_action(issue, agent, %{"type" => "request_confirmation"} = action) do
    create_owner_interaction(
      issue,
      agent,
      :request_confirmation,
      Map.take(action, ["message", "details", "target_document_id"])
    )
  end

  # Parse-time marker for an unknown action type in an otherwise-valid batch.
  # Surface it as a system comment so the agent self-corrects next turn, but
  # never fail the batch over it.
  defp execute_action(issue, agent, %{"type" => "skip_unsupported"} = action) do
    original_type = action["original_type"]

    Logger.warning("skipped unsupported agent action",
      issue_id: issue.id,
      agent_id: agent.id,
      company_id: issue.company_id,
      component: "agent_actions",
      action_type: original_type
    )

    with {:ok, _comment} <-
           system_comment(
             issue,
             "Skipped unsupported action #{inspect(original_type)}. " <>
               "Supported types: #{Enum.join(Parser.supported_types(), ", ")}. " <>
               "The other actions in this batch were executed."
           ) do
      {:ok, %{type: "skip_unsupported", original_type: original_type, skipped: true}}
    end
  end

  defp execute_action(issue, agent, %{"type" => "swarm_worker_complete"} = action) do
    note = tagged_delivery_note("Swarm worker packet complete. #{action["summary"]}")

    with :ok <- ensure_swarm_worker_completion_context(issue, agent),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, note),
         {:ok, transitioned} <- Issues.transition_issue(issue, :done),
         {:ok, released} <- Issues.force_release_issue(transitioned, :done),
         {:ok, released} <-
           update_workflow_issue(released, agent, %{
             assigned_role: nil,
             last_reviewer_id: nil
           }) do
      _ =
        SwarmEvents.record(released, %{
          event_type: "worker_completed",
          status: "success",
          agent_id: agent.id,
          message: "Worker packet closed for CTO synthesis.",
          metadata: %{
            "summary" => action["summary"],
            "worker_index" => swarm_value(released, "worker_index")
          }
        })

      {:ok, %{type: "swarm_worker_complete", issue_id: released.id}}
    end
  end

  defp execute_action(issue, agent, %{"type" => "attach_work_product"} = action) do
    kind = action["kind"] || "other"

    case recent_duplicate_work_product(issue, agent, action["title"], kind) do
      %{id: work_product_id} ->
        # Retried run re-attaching the same artifact — keep the original.
        with {:ok, work_product} <- WorkProducts.get_work_product(work_product_id),
             {:ok, planning_document} <-
               maybe_sync_planning_document(issue, agent, work_product) do
          result = %{
            type: "attach_work_product",
            work_product_id: work_product_id,
            duplicate: true
          }

          {:ok, maybe_put_planning_document_id(result, planning_document)}
        end

      nil ->
        attrs = %{
          issue_id: issue.id,
          created_by_agent_id: agent.id,
          kind: kind,
          title: action["title"],
          description: action["description"] || "",
          url: action["url"],
          payload: action["payload"] || %{},
          metadata: action["metadata"] || %{}
        }

        case WorkProducts.create_work_product(attrs) do
          {:ok, work_product} ->
            with {:ok, planning_document} <-
                   maybe_sync_planning_document(issue, agent, work_product) do
              result = %{type: "attach_work_product", work_product_id: work_product.id}
              {:ok, maybe_put_planning_document_id(result, planning_document)}
            end

          error ->
            error
        end
    end
  end

  defp execute_action(issue, agent, %{"type" => "set_pr_url"} = action) do
    with :ok <- ensure_pr_repository(issue, action["url"]) do
      note = action["notes"] || "Linked pull request for review: #{action["url"]}"

      pr_quality =
        PullRequestContract.check_url(issue, action["url"], source: "agent_action:set_pr_url")

      attrs = %{
        github_pr_url: action["url"],
        monitor_state: Issues.pr_quality_monitor_state(issue.monitor_state, pr_quality)
      }

      with {:ok, updated} <- update_workflow_issue(issue, agent, attrs),
           {:ok, _comment} <- maybe_agent_comment(issue, agent, note),
           {:ok, _quality_comment} <- maybe_pr_quality_comment(updated, pr_quality) do
        {:ok, %{type: "set_pr_url", issue_id: updated.id, pr_quality: pr_quality.status}}
      end
    end
  end

  # Mission seeding turns one approved mission goal into N initiative-level
  # issues in a single batch. The CEO emits this from the synthetic
  # "Mission Planning" issue (or any issue carrying a `goal_id`) once a
  # mission_idle wake fires. Each created issue is parented to the mission
  # via `goal_id` (NOT `parent_id` — these are siblings under the goal).
  # Children inherit `request_depth = 1` so subsequent decomposition by
  # CTO/PM still respects @max_request_depth.
  defp execute_action(issue, agent, %{"type" => "seed_mission_issues"} = action) do
    do_seed_mission_issues(issue, agent, action)
  end

  # The CEO declares the hands-off run's goal met (spec 5.2).
  defp execute_action(issue, agent, %{"type" => "complete_goal"} = action) do
    do_complete_goal(issue, agent, action)
  end

  # Hire a new agent into the company under the calling agent. The Agents
  # context already implements the rank check (`spawn_authorized?/2`) and a
  # board-approval gate; this action just exposes that to the agent's
  # cympho-actions vocabulary. The newly hired agent gets a heartbeat
  # process that immediately starts polling for work.
  defp execute_action(issue, agent, %{"type" => "spawn_agent"} = action) do
    do_spawn_agent(issue, agent, action)
  end

  # Push a specific issue onto a specific subordinate. Different from
  # `handoff`, which clears assignee and lets the dispatcher route by role —
  # `delegate` names the agent. The caller must outrank the target.
  defp execute_action(issue, agent, %{"type" => "delegate"} = action) do
    do_delegate(issue, agent, action)
  end

  # Ask the boss to intervene on a stuck issue. Sets the issue to :blocked,
  # marks it for the parent role, and wakes the parent agent (or any CEO if
  # this agent has no parent record).
  defp execute_action(issue, agent, %{"type" => "escalate"} = action) do
    do_escalate(issue, agent, action)
  end

  # Supervisor-driven recovery on a stalled issue. CEO/CTO emits this after
  # an `issue_stalled_in_progress` wake. Sub-modes shape the recovery
  # explicitly so the supervisor doesn't have to invent one in free-text.
  defp execute_action(issue, agent, %{"type" => "intervene"} = action) do
    do_intervene(issue, agent, action)
  end

  # PR merge: release_engineer (or CTO/CEO) drives a clean merge of an
  # already-approved PR. Auth happens in authorize_action; this executor
  # handles the GitHub API call + monitor_state bookkeeping.
  defp execute_action(issue, agent, %{"type" => "merge_pr"} = action) do
    do_merge_pr(issue, agent, action)
  end

  # Force-fix: governance role tells the delivery agent the PR has problems.
  # Posts the structured comments on the issue and (optionally) on the
  # GitHub PR review, then transitions back to :in_progress.
  defp execute_action(issue, agent, %{"type" => "force_fix_pr"} = action) do
    do_force_fix_pr(issue, agent, action)
  end

  # Engineer (or release_engineer) acknowledging they're handling a merge
  # conflict. Drops a tagged comment so the audit trail shows who's on it
  # and consumes the merge_conflict_detected wake.
  defp execute_action(issue, agent, %{"type" => "resolve_conflict"} = action) do
    do_resolve_conflict(issue, agent, action)
  end

  # Strategic cancel — CEO/CTO decide this work is no longer needed and
  # transition the issue to the terminal :cancelled state. Distinct from
  # `intervene cancel`, which is supervisor recovery on a stalled issue.
  defp execute_action(issue, agent, %{"type" => "cancel_issue"} = action) do
    do_cancel_issue(issue, agent, action)
  end

  defp execute_action(issue, agent, %{"type" => "handoff"} = action) do
    handoff_reason = action["reason"] || "Handing off to #{action["role"]}."
    context_body = build_handoff_context(issue, agent, action, handoff_reason)

    with :ok <- Validation.ensure_handoff_delivery_brief_ready(issue, action, handoff_reason),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: action["role"]
           }),
         {:ok, updated} <- assign_handoff_owner_for_dispatch(updated, action["role"]),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, handoff_reason),
         {:ok, _context_comment} <- system_comment(issue, context_body) do
      handle_handoff_wakeup(updated, agent, action)
      _ = maybe_record_swarm_handoff(updated, agent, action, handoff_reason)

      {:ok,
       %{
         type: "handoff",
         issue_id: updated.id,
         role: action["role"],
         assignee_id: updated.assignee_id
       }}
    end
  end

  defp create_owner_interaction(issue, agent, kind, payload) do
    issue = Issues.get_issue!(issue.id)

    payload =
      payload
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

    with {:ok, payload} <- ensure_planning_confirmation_document(issue, agent, kind, payload) do
      create_or_reuse_owner_interaction(issue, agent, kind, payload)
    end
  end

  defp create_or_reuse_owner_interaction(issue, agent, kind, payload) do
    existing =
      issue.id
      |> IssueThreadInteractions.pending_interactions()
      |> Enum.find(&reusable_owner_interaction?(&1, issue, agent, kind))

    if existing do
      {:ok,
       %{
         type: to_string(kind),
         interaction_id: existing.id,
         issue_id: issue.id,
         duplicate: true
       }}
    else
      with {:ok, interaction} <-
             IssueThreadInteractions.create_interaction(%{
               issue_id: issue.id,
               kind: kind,
               payload: payload,
               created_by_agent_id: agent.id
             }),
           {:ok, updated} <-
             update_workflow_issue(issue, agent, %{
               status: :blocked,
               assignee_id: agent.id,
               checkout_run_id: nil,
               checked_out_at: nil,
               monitor_state:
                 (issue.monitor_state || %{})
                 |> Map.delete("blocker_packet")
                 |> Map.put("work_mode_wait", work_mode_wait(interaction))
             }) do
        {:ok,
         %{
           type: to_string(kind),
           interaction_id: interaction.id,
           issue_id: updated.id
         }}
      end
    end
  end

  defp reusable_owner_interaction?(interaction, issue, agent, kind) do
    wait = Map.get(issue.monitor_state || %{}, "work_mode_wait", %{})

    interaction.kind == kind and
      interaction.created_by_agent_id == agent.id and
      issue.status == :blocked and
      issue.assignee_id == agent.id and
      Map.get(wait, "interaction_id") == interaction.id and
      Map.get(wait, "kind") == to_string(kind) and
      wait_pin_matches_interaction?(wait, interaction.payload) and
      IssueThreadInteractions.target_revision_current?(interaction)
  end

  defp wait_pin_matches_interaction?(wait, payload) do
    Enum.all?(
      ["target_document_id", "target_revision_number", "target_revision_sha256"],
      fn key ->
        case Map.get(wait, key) do
          nil -> true
          value -> value == Map.get(payload || %{}, key)
        end
      end
    )
  end

  defp work_mode_wait(interaction) do
    %{
      "interaction_id" => interaction.id,
      "kind" => to_string(interaction.kind)
    }
    |> maybe_put_wait_pin("target_document_id", interaction.payload)
    |> maybe_put_wait_pin("target_revision_number", interaction.payload)
    |> maybe_put_wait_pin("target_revision_sha256", interaction.payload)
  end

  defp maybe_put_wait_pin(wait, key, payload) do
    case Map.get(payload || %{}, key) do
      nil -> wait
      value -> Map.put(wait, key, value)
    end
  end

  defp ensure_planning_confirmation_document(
         %Issue{work_mode: mode} = issue,
         agent,
         :request_confirmation,
         payload
       )
       when mode in [:planning, "planning"] do
    with {:ok, document} <- planning_confirmation_document(issue, agent),
         :ok <- validate_requested_planning_document(payload, document) do
      {:ok, Map.put(payload, "target_document_id", document.id)}
    end
  end

  defp ensure_planning_confirmation_document(_issue, _agent, _kind, payload),
    do: {:ok, payload}

  defp planning_confirmation_document(issue, agent) do
    case Documents.get_document_by_key(issue.id, @planning_document_key) do
      {:ok, document} ->
        if is_binary(document.body) and String.trim(document.body) != "" do
          {:ok, document}
        else
          {:error, :planning_document_required}
        end

      {:error, :not_found} ->
        issue.id
        |> WorkProducts.list_work_products()
        |> Enum.find(&(&1.kind == "document" and &1.created_by_agent_id == agent.id))
        |> case do
          nil -> {:error, :planning_document_required}
          work_product -> maybe_sync_planning_document(issue, agent, work_product)
        end
    end
  end

  defp validate_requested_planning_document(payload, document) do
    case Map.get(payload, "target_document_id") do
      nil -> :ok
      "" -> :ok
      requested_id when requested_id == document.id -> :ok
      _requested_id -> {:error, :invalid_planning_document}
    end
  end

  defp maybe_sync_planning_document(
         %Issue{work_mode: mode} = issue,
         agent,
         %{kind: "document"} = work_product
       )
       when mode in [:planning, "planning"] do
    body = planning_document_body(work_product)

    if String.trim(body) == "" do
      {:error, :planning_document_required}
    else
      attrs = %{title: work_product.title, format: "markdown", body: body}

      case Documents.get_document_by_key(issue.id, @planning_document_key) do
        {:ok, document} ->
          if document.title == work_product.title and document.body == body do
            {:ok, document}
          else
            Documents.update_document(document, attrs, agent.id, "agent")
          end

        {:error, :not_found} ->
          Documents.create_document(
            Map.merge(attrs, %{issue_id: issue.id, key: @planning_document_key})
          )
      end
    end
  end

  defp maybe_sync_planning_document(_issue, _agent, _work_product), do: {:ok, nil}

  defp planning_document_body(work_product) do
    description = work_product.description || ""
    payload_text = Map.get(work_product.payload || %{}, "text", "")

    cond do
      String.trim(description) != "" -> description
      is_binary(payload_text) -> payload_text
      true -> ""
    end
  end

  defp maybe_put_planning_document_id(result, nil), do: result

  defp maybe_put_planning_document_id(result, document) do
    Map.put(result, :planning_document_id, document.id)
  end

  defp assign_handoff_owner_for_dispatch(%Issue{} = issue, role) do
    role = role_to_atom(role)
    eligible = eligible_existing_agents(role, issue.company_id)

    case Cympho.Orchestrator.Dispatcher.Router.select_agent(role, eligible) do
      {:ok, agent} ->
        Cympho.Issues.update_issue(issue, %{
          assignee_id: agent.id,
          assigned_role: to_string(role)
        })

      {:error, _reason} ->
        {:ok, issue}
    end
  end

  # Reads a company-scoped runtime limit (from `governance_config["limits"]`)
  # falling back to the compile-time default. Centralises the lookup so
  # every guard in agent_actions uses the same semantics.
  defp company_limit(%Issue{company_id: company_id}, key, default) do
    Cympho.Companies.runtime_limit(company_id, key, default)
  end

  defp company_limit(_, _, default), do: default

  defp execute_delivery_approval(issue, agent, action) do
    case open_children(issue) do
      [] ->
        note =
          action["notes"] ||
            "Approved this issue. Required work is complete and ready for the owner."

        tagged_note = tagged_approval_note(agent, note)

        with :ok <- ensure_not_own_review_submission(issue, agent),
             :ok <- Validation.ensure_approval_quality(issue, agent),
             :ok <- Validation.ensure_approval_note_ready(agent, tagged_note),
             {:ok, _comment} <- maybe_agent_comment(issue, agent, tagged_note),
             {:ok, issue_with_comment} <- Issues.get_issue(issue.id),
             {:ok, transitioned} <-
               Issues.transition_issue_with_review_gates(issue_with_comment, :done, agent.id),
             {:ok, released} <- Issues.force_release_issue(transitioned, :done),
             {:ok, released} <-
               update_workflow_issue(released, agent, %{
                 assigned_role: nil,
                 last_reviewer_id: nil
               }) do
          _ = maybe_record_swarm_approval(released, agent, action)

          {:ok, %{type: "approve_issue", issue_id: released.id}}
        end

      open ->
        # Rejection comment is emitted post-transaction in execute/3.
        {:error, {:children_not_done, Enum.map(open, & &1.id)}}
    end
  end

  defp maybe_record_swarm_approval(%Issue{} = issue, %Agent{} = agent, action) do
    case SwarmEvents.swarm_role(issue) do
      "cto_synthesis" ->
        SwarmEvents.record(issue, %{
          event_type: "cto_synthesis_completed",
          status: "success",
          agent_id: agent.id,
          message: "CTO synthesis closed; CEO parent can resume.",
          metadata: %{"notes" => action["notes"]}
        })

      "parent" ->
        SwarmEvents.record(issue, %{
          event_type: "ceo_delivery_completed",
          status: "success",
          agent_id: agent.id,
          message: "CEO delivery closed the swarm parent.",
          metadata: %{"notes" => action["notes"]}
        })

      _role ->
        :ok
    end
  end

  defp maybe_record_swarm_request_changes(%Issue{} = issue, %Agent{} = agent, action) do
    case SwarmEvents.swarm_role(issue) do
      "cto_synthesis" ->
        SwarmEvents.record(issue, %{
          event_type: "cto_requested_changes",
          status: "warning",
          agent_id: agent.id,
          message: "CTO requested changes before CEO handoff.",
          metadata: %{"role_redirect" => action["role"], "reason" => action["reason"]}
        })

      "parent" ->
        SwarmEvents.record(issue, %{
          event_type: "ceo_requested_changes",
          status: "warning",
          agent_id: agent.id,
          message: "CEO requested changes after swarm synthesis.",
          metadata: %{"role_redirect" => action["role"], "reason" => action["reason"]}
        })

      _role ->
        :ok
    end
  end

  defp maybe_record_swarm_blocked(%Issue{} = issue, %Agent{} = agent, action) do
    case SwarmEvents.swarm_role(issue) do
      nil ->
        :ok

      role ->
        SwarmEvents.record(issue, %{
          event_type: "#{role}_blocked",
          status: "warning",
          agent_id: agent.id,
          message: "Swarm #{human_swarm_role(role)} reported a blocker.",
          metadata: %{
            "blocker_kind" => action["blocker_kind"],
            "reason" => action["reason"]
          }
        })
    end
  end

  defp maybe_record_swarm_handoff(%Issue{} = issue, %Agent{} = agent, action, reason) do
    case SwarmEvents.swarm_role(issue) do
      "parent" ->
        SwarmEvents.record(issue, %{
          event_type: "ceo_handoff_created",
          status: "info",
          agent_id: agent.id,
          message: "CEO handed swarm delivery to #{human_role(action["role"])}.",
          metadata: %{"role" => action["role"], "reason" => reason}
        })

      _role ->
        :ok
    end
  end

  defp human_swarm_role("cto_synthesis"), do: "CTO synthesis"
  defp human_swarm_role("parent"), do: "CEO parent"
  defp human_swarm_role("worker"), do: "worker"
  defp human_swarm_role(role), do: to_string(role)

  defp swarm_value(%Issue{monitor_state: monitor_state}, key) when is_map(monitor_state) do
    case Map.get(monitor_state, "swarm") || Map.get(monitor_state, :swarm) do
      swarm when is_map(swarm) -> Map.get(swarm, key) || Map.get(swarm, swarm_atom_key(key))
      _swarm -> nil
    end
  end

  defp swarm_value(_issue, _key), do: nil

  defp swarm_atom_key("worker_index"), do: :worker_index
  defp swarm_atom_key(_key), do: nil

  # Spec-review approval: the CTO has signed off on a CEO-seeded initiative
  # and is releasing it into the proposed role's pool. The issue moves from
  # backlog → todo with `assigned_role: proposed_role`; it does NOT close.
  # The standard delivery quality gates (work product, runtime verification)
  # don't apply here — there's no work yet to verify.
  defp execute_spec_review_approval(issue, agent, action) do
    proposed_role = get_in(issue.monitor_state, ["proposed_role"]) || "engineer"

    note =
      action["notes"] ||
        "Spec approved. Releasing this initiative to the #{proposed_role} pool."

    cleared_state =
      issue.monitor_state
      |> Map.delete("spec_review_required")
      |> Map.delete("proposed_role")
      |> Map.put("spec_approved_by", agent.id)
      |> Map.put("spec_approved_role_release", proposed_role)

    with :ok <- Validation.ensure_spec_release_delivery_brief_ready(issue, proposed_role, note),
         {:ok, _comment} <-
           maybe_agent_comment(issue, agent, "[spec-approved] #{note}"),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             description: spec_review_description(issue, note),
             assignee_id: nil,
             assigned_role: proposed_role,
             monitor_state: cleared_state
           }) do
      _ =
        Cympho.Orchestrator.Dispatcher.enqueue_wake(
          updated.id,
          "agent_handoff",
          %{
            "from_agent_id" => agent.id,
            "role" => proposed_role,
            "via" => "spec_approval"
          }
        )

      {:ok,
       %{
         type: "approve_issue",
         subtype: "spec_approval",
         issue_id: updated.id,
         released_to_role: proposed_role
       }}
    end
  end

  defp spec_review_description(%Issue{} = issue, note) do
    base =
      issue.description
      |> to_string()
      |> String.trim()

    note =
      note
      |> to_string()
      |> String.trim()

    [base, "## CTO spec approval\n#{note}"]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n\n")
  end

  defp spec_review_pending?(%Issue{monitor_state: state}) when is_map(state) do
    Map.get(state, "spec_review_required") == true
  end

  defp spec_review_pending?(_issue), do: false

  # The autonomous reporting chain (engineer → CTO → CEO) depends on the
  # wakeup queue to nudge the next agent immediately. If the queue is down
  # or returns an error we fall back to dispatcher polling (~30s latency),
  # but we must surface the failure: a silent miss leaves the issue in :todo
  # with `assigned_role` set and no human-visible signal.
  defp handle_handoff_wakeup(issue, agent, action) do
    wake_next_owner(issue, "agent_handoff", %{
      "from_agent_id" => agent.id,
      "role" => action["role"]
    })
  end

  # Enqueue a wake for the issue's current assignee, or poll_now when
  # unassigned (`Dispatcher.enqueue_wake` already branches that way).
  # Failures are logged + system-commented so the chain is not silently
  # stranded on the poll interval.
  defp wake_next_owner(%Issue{} = issue, reason, metadata) when is_map(metadata) do
    case Cympho.Orchestrator.Dispatcher.enqueue_wake(issue.id, reason, metadata) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      other ->
        role = Map.get(metadata, "role") || Map.get(metadata, :role)
        from_agent = Map.get(metadata, "from_agent_id") || Map.get(metadata, :from_agent_id)

        Logger.error(
          "next-owner wakeup enqueue failed",
          issue_id: issue.id,
          role: role,
          from_agent_id: from_agent,
          reason: reason,
          result: inspect(other)
        )

        _ =
          system_comment(
            issue,
            "Auto-wakeup failed for #{reason}" <>
              if(role, do: " to #{role}", else: "") <>
              "; awaiting dispatcher poll."
          )

        :ok
    end
  end

  defp do_create_issue(issue, agent, action) do
    case find_recent_duplicate(issue.company_id, action["title"], issue.goal_id, issue.id) do
      %Issue{} = existing ->
        comment_body =
          "Duplicate creation attempt by #{agent.name || agent.id}. " <>
            "An issue with this title already exists.\n\n" <>
            (action["description"] || "")

        with {:ok, _comment} <-
               Comments.create_comment(%{
                 body: comment_body,
                 author_type: "system",
                 author_id: "00000000-0000-0000-0000-000000000000",
                 issue_id: existing.id
               }) do
          {:ok,
           %{
             type: "create_issue",
             issue_id: existing.id,
             identifier: existing.identifier || existing.id,
             assigned_role: existing.assigned_role,
             assignee_id: existing.assignee_id,
             status: existing.status,
             duplicate: true
           }}
        end

      nil ->
        monitor_state =
          %{}
          |> maybe_put_estimate(action["estimated_minutes"])

        attrs = %{
          title: action["title"],
          description: child_issue_description(issue, action),
          priority: action["priority"] || "medium",
          status: :todo,
          company_id: issue.company_id,
          project_id: issue.project_id,
          goal_id: issue.goal_id,
          parent_id: issue.id,
          assigned_role: action["role"],
          created_by_agent_id: agent.id,
          origin_type: "agent_action",
          origin_id: issue.id,
          request_depth: (issue.request_depth || 0) + 1,
          actor_type: "agent",
          actor_id: agent.id,
          monitor_state: monitor_state
        }

        with {:ok, created} <- Issues.create_issue(attrs),
             {:ok, created} <- assign_child_owner_for_dispatch(created),
             {:ok, blocker_results} <- attach_depends_on(created, issue, action["depends_on"]),
             {:ok, created} <- Issues.get_issue(created.id),
             {:ok, created} <- maybe_park_unresolved_depends_on(created, blocker_results),
             {:ok, _comment} <- maybe_agent_comment(issue, agent, created_issue_note(created)) do
          # Wake the dispatcher so the child issue is picked up by its role
          # immediately instead of waiting up to one poll interval. Cascading
          # decomposition (CEO→CTO→engineers) otherwise accrues a 30s lag per
          # level. Skip unresolved/parked children — they are not runnable.
          if blocker_results.unresolved == 0 and created.status != :blocked do
            _ =
              Cympho.Orchestrator.Dispatcher.enqueue_wake(
                created.id,
                "child_created",
                %{parent_id: issue.id}
              )
          end

          {:ok,
           %{
             type: "create_issue",
             issue_id: created.id,
             identifier: created.identifier || created.id,
             assigned_role: action["role"],
             assignee_id: created.assignee_id,
             status: created.status,
             depends_on_resolved: blocker_results.resolved,
             depends_on_unresolved: blocker_results.unresolved
           }}
        end
    end
  end

  # Any agent that decomposes while still checked out on the parent leaves the
  # parent stranded in :in_progress (action-contract failure). Auto-block so
  # dispatch capacity is released for the delegated children — not just
  # governance roles (CEO/CTO).
  defp maybe_auto_block_after_decomposition(%Issue{} = issue, %Agent{} = agent, results) do
    if decomposition_left_parent_checked_out?(issue, agent, results) do
      next_decision =
        if Enum.any?(results, &(&1[:run_seed] == true and create_issue_result?(&1))) do
          "read the seeded tasks' evidence, then seed further work or complete the goal."
        else
          "inspect the delegated issue evidence and approve, request changes, or split follow-up work."
        end

      note =
        tagged_blocked_note(
          "Waiting for delegated work: #{delegated_issue_labels(results)}. " <>
            "Attempted fix: decomposed the work into issue(s) above. " <>
            "Needs: delegated evidence, verification notes, and remaining risk from the child owner. " <>
            "Current state: parent is paused while delegated work runs. " <>
            "Next decision: #{next_decision} " <>
            "Restart packet: read the delegated issue(s), their latest delivery comments, work products, and verification before deciding."
        )

      with {:ok, updated} <-
             update_workflow_issue(issue, agent, %{
               status: :blocked,
               assignee_id: nil,
               checkout_run_id: nil,
               checked_out_at: nil,
               monitor_state:
                 Map.merge(issue.monitor_state || %{}, %{
                   "decomposition_parked" => true,
                   "decomposition_owner_id" => agent.id
                 })
             }),
           {:ok, _comment} <- maybe_agent_comment(issue, agent, note) do
        updated
      else
        _ -> issue
      end
    else
      issue
    end
  end

  defp decomposition_left_parent_checked_out?(%Issue{} = issue, %Agent{} = agent, results) do
    issue.status == :in_progress and issue.assignee_id == agent.id and
      Enum.any?(results, &create_issue_result?/1)
  end

  defp create_issue_result?(%{type: "create_issue"}), do: true

  # A seed on the running run's own planning task parks it, but only when it
  # created at least one new task: an all-duplicate seed would otherwise park
  # and loop every 15 minutes with no strike (spec 5.3).
  defp create_issue_result?(%{type: "seed_mission_issues", run_seed: true, created: created}),
    do: Enum.any?(created, &(&1[:duplicate] != true))

  defp create_issue_result?(_), do: false

  defp delegated_issue_labels(results) do
    results
    |> Enum.filter(&create_issue_result?/1)
    |> Enum.map(fn result ->
      label = result[:identifier] || result[:issue_id] || "delegated issue"

      if result[:duplicate] == true do
        "#{label} (existing)"
      else
        to_string(label)
      end
    end)
    |> Enum.reject(&blank?/1)
    |> Enum.join(", ")
    |> case do
      "" -> "delegated issue(s)"
      labels -> labels
    end
  end

  defp assign_child_owner_for_dispatch(%Issue{} = issue) do
    case Cympho.Issues.AutoAssignment.assign_owner_for_dispatch(issue) do
      {:ok, assigned} ->
        {:ok, assigned}

      {:error, :no_eligible_agent, _issue} ->
        {:ok, issue}
    end
  end

  defp maybe_put_estimate(monitor, nil), do: monitor

  defp maybe_put_estimate(monitor, val) when is_integer(val) and val > 0,
    do: Map.put(monitor, "estimated_minutes", val)

  defp maybe_put_estimate(monitor, val) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} when n > 0 -> Map.put(monitor, "estimated_minutes", n)
      _ -> monitor
    end
  end

  defp maybe_put_estimate(monitor, _), do: monitor

  defp child_issue_description(%Issue{} = parent, action) do
    base =
      action
      |> Map.get("description", "")
      |> to_string()
      |> String.trim()

    brief =
      [
        "## Execution brief",
        "",
        "Parent issue: #{issue_label(parent)}",
        "Target role: #{human_role(action["role"])}",
        "",
        "**Acceptance criteria**",
        bullet_list(
          action["acceptance_criteria"],
          default_acceptance_criteria(action["role"])
        ),
        "",
        "**Dependencies**",
        bullet_list(action["dependencies"] || action["depends_on"], ["(none)"]),
        "",
        "**Evidence required**",
        bullet_list(action["evidence_required"], default_evidence_required(action["role"])),
        "",
        "**Verification required**",
        bullet_list(
          action["verification_required"],
          default_verification_required(action["role"])
        ),
        "",
        "**Definition of done**",
        bullet_list(action["definition_of_done"], default_definition_of_done(action["role"])),
        "",
        "**Risks / constraints**",
        bullet_list(action["risks"], ["None called out by the delegating agent."])
      ]
      |> Enum.join("\n")

    [base, brief]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n\n")
  end

  defp issue_label(%Issue{} = issue) do
    case issue.identifier do
      nil -> issue.title || issue.id
      identifier -> "#{identifier} · #{issue.title}"
    end
  end

  defp bullet_list(value, defaults) do
    value
    |> normalize_brief_items(defaults)
    |> Enum.map_join("\n", &"- #{&1}")
  end

  defp normalize_brief_items(nil, defaults), do: defaults

  defp normalize_brief_items(value, defaults) when is_binary(value) do
    value
    |> String.split(~r/\r?\n/)
    |> Enum.map(&Validation.clean_brief_item/1)
    |> Enum.reject(&blank?/1)
    |> case do
      [] -> defaults
      items -> items
    end
  end

  defp normalize_brief_items(values, defaults) when is_list(values) do
    values
    |> Enum.map(&to_string/1)
    |> Enum.map(&Validation.clean_brief_item/1)
    |> Enum.reject(&blank?/1)
    |> case do
      [] -> defaults
      items -> items
    end
  end

  defp normalize_brief_items(_value, defaults), do: defaults

  defp default_acceptance_criteria(role)
       when role in ["engineer", "qa_engineer", "release_engineer"] do
    [
      "Deliver the scoped change without expanding the parent issue.",
      "Record concrete evidence that a reviewer can inspect."
    ]
  end

  defp default_acceptance_criteria(_role) do
    [
      "Produce the requested artifact or decision.",
      "Make the output reviewable from this issue."
    ]
  end

  defp default_evidence_required(role) when role in ["engineer", "release_engineer"] do
    [
      "Linked PR or code_change work product when code changes are made.",
      "Files changed and focused test output in the final `[delivery]` comment."
    ]
  end

  defp default_evidence_required("qa_engineer") do
    [
      "Test plan or coverage matrix.",
      "Pass/fail results with reproduction notes for any defect."
    ]
  end

  defp default_evidence_required(_role) do
    [
      "Attached work product or owner-readable summary.",
      "Evidence source and remaining risk in the final tagged comment."
    ]
  end

  defp default_verification_required(role)
       when role in ["engineer", "qa_engineer", "release_engineer"] do
    [
      "Run the smallest meaningful automated or manual verification.",
      "Include exact command, scenario, or blocker if verification cannot run."
    ]
  end

  defp default_verification_required(_role) do
    [
      "Check the artifact against the parent issue outcome.",
      "Name what was verified and what still needs owner or reviewer judgment."
    ]
  end

  defp default_definition_of_done(role) when role in ["engineer", "release_engineer"] do
    [
      "Repo evidence is attached or linked.",
      "Focused verification is recorded and the issue is submitted for review."
    ]
  end

  defp default_definition_of_done(_role) do
    [
      "The reviewable artifact is attached or summarized.",
      "The next decision owner is named in the final tagged comment."
    ]
  end

  # Resolve a list of `depends_on` references and add them as blockers.
  # Each ref can be:
  #   - an issue id (UUID string)
  #   - a sibling issue title (string), looked up among siblings under the
  #     same parent issue or goal
  # Unresolved refs fail closed via `maybe_park_unresolved_depends_on/2`
  # (child parked `:blocked` + system comment) so runnable children are never
  # left with a dangling dependency claim.
  defp attach_depends_on(_created, _parent_issue, nil),
    do: {:ok, %{resolved: 0, unresolved: 0, unresolved_refs: []}}

  defp attach_depends_on(_created, _parent_issue, []),
    do: {:ok, %{resolved: 0, unresolved: 0, unresolved_refs: []}}

  defp attach_depends_on(%Issue{} = created, %Issue{} = parent_issue, refs) when is_list(refs) do
    siblings = sibling_pool(created, parent_issue)

    {resolved, unresolved, unresolved_refs} =
      Enum.reduce(refs, {0, 0, []}, fn ref, {ok, fail, missing} ->
        case resolve_blocker_ref(ref, siblings, created.company_id) do
          {:ok, blocker_issue} ->
            case Issues.add_blocker(created, blocker_issue) do
              {:ok, _} -> {ok + 1, fail, missing}
              {:error, _} -> {ok, fail + 1, [ref | missing]}
            end

          :error ->
            {ok, fail + 1, [ref | missing]}
        end
      end)

    {:ok,
     %{
       resolved: resolved,
       unresolved: unresolved,
       unresolved_refs: Enum.reverse(unresolved_refs)
     }}
  end

  defp attach_depends_on(_created, _parent_issue, _other),
    do: {:ok, %{resolved: 0, unresolved: 0, unresolved_refs: []}}

  # Park children whose depends_on could not be fully resolved so they are
  # not dispatchable as if free of blockers. Fail-closed without rolling back
  # sibling creates in the same batch.
  defp maybe_park_unresolved_depends_on(%Issue{} = created, %{unresolved: n} = results)
       when is_integer(n) and n > 0 do
    refs =
      results
      |> Map.get(:unresolved_refs, [])
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))

    label =
      case refs do
        [] -> "one or more dependencies"
        list -> Enum.join(list, ", ")
      end

    with {:ok, parked} <-
           Issues.update_issue(created, %{
             status: :blocked,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil
           }),
         {:ok, _comment} <-
           system_comment(
             parked,
             "[blocked] Unresolved depends_on: could not resolve #{label}. " <>
               "Issue parked until dependencies are fixed or blockers are attached. " <>
               "Cause: depends_on reference(s) missing or not attachable. " <>
               "Attempted fix: looked up sibling titles/ids under the same parent/goal. " <>
               "Needs: create missing dependency issues first or correct depends_on refs. " <>
               "Current state: child is blocked and not runnable. " <>
               "Next decision: fix dependencies, then unblock or recreate the child. " <>
               "Restart packet: inspect sibling titles, attach real blockers, then reopen."
           ) do
      {:ok, parked}
    end
  end

  defp maybe_park_unresolved_depends_on(%Issue{} = created, _results), do: {:ok, created}

  defp sibling_pool(%Issue{parent_id: nil, goal_id: goal_id}, _parent_issue)
       when is_binary(goal_id) do
    Repo.all(from i in Issue, where: i.goal_id == ^goal_id)
  end

  defp sibling_pool(%Issue{parent_id: parent_id}, _parent_issue) when is_binary(parent_id) do
    Repo.all(from i in Issue, where: i.parent_id == ^parent_id)
  end

  defp sibling_pool(_created, _parent_issue), do: []

  defp resolve_blocker_ref(ref, siblings, company_id) when is_binary(ref) do
    cond do
      uuid_like?(ref) ->
        case Repo.get(Issue, ref) do
          %Issue{company_id: ^company_id} = i -> {:ok, i}
          _ -> :error
        end

      true ->
        case Enum.find(siblings, &(&1.title == ref)) do
          %Issue{} = sibling -> {:ok, sibling}
          _ -> :error
        end
    end
  end

  defp resolve_blocker_ref(_ref, _siblings, _company_id), do: :error

  defp uuid_like?(s) when is_binary(s) do
    Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i, s)
  end

  defp uuid_like?(_), do: false

  # Seed N initiative-level issues from a mission goal in one transaction.
  # The CEO is the only caller (authorize_action/2 enforces this). The goal
  # must belong to the same company as the operating issue, and must be a
  # mission-type goal (top of the goal tree). Each created issue:
  #   - is parented to the same goal as the operating issue
  #   - sits at the operating issue's depth + 1 (so deeper decomposition can
  #     still happen)
  #   - has `assigned_role` set so the dispatcher routes it on the next poll
  #
  # We don't fail the whole batch on a single duplicate-title hit — the
  # duplicate path returns {:ok, ..., duplicate: true} the same way
  # `create_issue` does, and the caller sees a per-initiative outcome list.
  defp do_seed_mission_issues(issue, agent, action) do
    goal_id = action["goal_id"]
    initiatives = action["initiatives"] || []

    cond do
      # Defensive duplicate of `validate_initiatives/1`. `validate_action` only
      # runs from `parse/1`; programmatic callers (tests, MCP) hit
      # execute/3 directly and skip it. Without this they'd get a confusing
      # success result with empty `created` instead of a structured error.
      initiatives == [] ->
        {:error, :missing_initiatives}

      length(initiatives) > Parser.max_initiatives_per_seed() ->
        {:error, {:too_many_initiatives, Parser.max_initiatives_per_seed()}}

      not is_binary(goal_id) or goal_id == "" ->
        {:error, :missing_goal_id}

      true ->
        # Company-scoped and cast-safe: a malformed or foreign goal id is a
        # rejection the CEO can fix, not a raised Ecto.Query.CastError that the
        # batch rescue turns into a non-retriable crash (global change 6).
        case Cympho.Goals.get_company_goal(issue.company_id, goal_id) do
          {:error, :not_found} ->
            {:error, {:goal_not_found, goal_id}}

          {:ok, goal} ->
            cond do
              goal.goal_type != :mission ->
                {:error, {:goal_not_mission, goal.goal_type}}

              true ->
                with {:ok, locked_run} <- lock_seed_goal_run(issue.company_id, goal.id),
                     :ok <- authorize_run_seed(locked_run, issue, agent),
                     :ok <- ensure_mission_initiatives_ready(initiatives) do
                  seed_initiatives(issue, agent, goal, initiatives, locked_run)
                end
            end
        end
    end
  end

  defp seed_initiatives(issue, agent, goal, initiatives, locked_run) do
    base_depth = (issue.request_depth || 0) + 1
    max_depth = company_limit(issue, "max_request_depth", @max_request_depth)

    if base_depth > max_depth do
      {:error, {:request_depth_exceeded, base_depth, max_depth}}
    else
      results =
        Enum.map(initiatives, fn raw ->
          item = Parser.normalize_string_keys(raw)
          seed_one_initiative(issue, agent, goal, item, base_depth)
        end)

      created = for {:ok, info} <- results, do: info
      errors = for {:error, reason} <- results, do: reason

      cond do
        created == [] and errors != [] ->
          {:error, {:seed_mission_failed, errors}}

        true ->
          summary = %{
            type: "seed_mission_issues",
            goal_id: goal.id,
            created: created,
            errors: errors
          }

          # Drop a single owner-readable system note so the operating issue's
          # comment stream shows what was seeded, even if the CEO forgot to
          # pair this with a `comment` action.
          _ =
            system_comment(
              issue,
              "Seeded #{length(created)} mission initiatives under goal #{goal.title}." <>
                if(errors == [], do: "", else: " #{length(errors)} skipped.")
            )

          run_seed_record(summary, issue, goal, locked_run)
      end
    end
  end

  defp ensure_mission_initiatives_ready(initiatives) do
    Enum.reduce_while(initiatives, :ok, fn raw, _acc ->
      raw
      |> Parser.normalize_string_keys()
      |> Validation.ensure_mission_initiative_ready()
      |> case do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Spec 5.3: lock the goal's latest run FOR UPDATE under the outer Company lock
  # (`company -> goal_run`) before writing initiatives. A paused or ended run
  # (whether acknowledged or not) refuses the seed; a goal that never had a run
  # returns `{:ok, nil}` and is unaffected.
  defp lock_seed_goal_run(company_id, goal_id) do
    case Repo.one(
           from r in GoalRun,
             where: r.company_id == ^company_id and r.goal_id == ^goal_id,
             order_by: [desc: r.started_at, desc: r.inserted_at],
             limit: 1,
             lock: "FOR UPDATE"
         ) do
      nil -> {:ok, nil}
      %GoalRun{status: :running} = run -> {:ok, run}
      %GoalRun{status: status} -> {:error, {:seed_goal_run_not_running, status}}
    end
  end

  defp authorize_run_seed(
         %GoalRun{status: :running, goal_id: goal_id, planning_issue_id: current_id},
         %Issue{origin_type: "backlog_planner", goal_id: goal_id, id: id, status: status},
         _agent
       )
       when id != current_id or status in [:done, :cancelled],
       do: {:error, :seed_planning_task_closed_or_replaced}

  defp authorize_run_seed(%GoalRun{planning_issue_id: id} = run, %Issue{id: id}, agent),
    do: authorize_run_ceo(run.company_id, agent)

  defp authorize_run_seed(_run, _issue, _agent), do: :ok

  defp authorize_run_ceo(company_id, %Agent{id: agent_id}) do
    case GoalRuns.ceo(company_id) do
      {:ok, %Agent{id: ^agent_id}} -> :ok
      _ -> {:error, :unauthorized_action}
    end
  end

  # Spec 5.3: on the running run's own planning task, under the run's goal,
  # mark the seed so the planning task parks (create_issue_result?/1) and
  # count the cycle in the same transaction. Propagates any `record_seed/2`
  # error so `do_execute/4` rolls back the created initiatives. Any other seed
  # (including seeding another goal without a run) returns `{:ok, summary}`
  # unmarked and uncounted.
  defp run_seed_record(summary, _issue, _goal, nil), do: {:ok, summary}

  defp run_seed_record(summary, %Issue{} = issue, goal, %GoalRun{status: :running} = run) do
    if run.goal_id == goal.id and run.planning_issue_id == issue.id do
      new_task? = Enum.any?(summary.created, &(&1[:duplicate] != true))

      with {:ok, _updated_run} <- GoalRuns.record_seed(run, new_task?) do
        if not new_task? do
          _ =
            system_comment(
              issue,
              "Nothing new was seeded: every initiative already exists under this goal. Propose new work, or complete the goal."
            )
        end

        {:ok, Map.put(summary, :run_seed, true)}
      end
    else
      {:ok, summary}
    end
  end

  # `complete_goal` (spec 5.2) runs under the batch's Company FOR NO KEY UPDATE
  # lock and a GoalRun FOR UPDATE lock. Refusals roll back the entire batch,
  # including companion comments. Never cancel blocked or backlog work: refuse
  # if closing the planning task would unblock a dependent, even under another goal.
  # Moving work is read once. A resume wake committed after that read but before
  # this transaction commits is not seen (wake writers lock the agent, not the company).
  defp do_complete_goal(%Issue{} = issue, %Agent{} = agent, action) do
    evidence = action["evidence"] |> to_string() |> String.trim()

    with {:ok, run} <- complete_goal_running_run(issue),
         :ok <- complete_goal_planning_task(run, issue),
         :ok <- complete_goal_same_goal(run, action["goal_id"]),
         :ok <- authorize_run_ceo(run.company_id, agent),
         :ok <- complete_goal_work_settled(run),
         :ok <- complete_goal_evidence(run, evidence),
         {:ok, goal} <- Cympho.Goals.get_company_goal(issue.company_id, run.goal_id),
         {:ok, _goal} <- Cympho.Goals.update_goal(goal, %{status: "completed"}),
         {:ok, done} <- Issues.transition_issue(issue, :done),
         {:ok, _released} <- Issues.force_release_issue(done, :done),
         {:ok, ended} <- complete_goal_finish(run, evidence, agent) do
      {:ok, %{type: "complete_goal", goal_id: run.goal_id, goal_run_id: ended.id}}
    end
  end

  defp complete_goal_running_run(%Issue{company_id: company_id}) when is_binary(company_id) do
    case Repo.one(
           from r in GoalRun,
             where: r.company_id == ^company_id and r.status == ^:running,
             lock: "FOR UPDATE"
         ) do
      %GoalRun{} = run -> {:ok, run}
      nil -> {:error, :complete_goal_no_running_run}
    end
  end

  defp complete_goal_running_run(_issue), do: {:error, :complete_goal_no_running_run}

  defp complete_goal_planning_task(%GoalRun{planning_issue_id: planning_id}, %Issue{id: issue_id})
       when is_binary(planning_id) and planning_id == issue_id,
       do: :ok

  defp complete_goal_planning_task(_run, _issue), do: {:error, :complete_goal_not_planning_task}

  defp complete_goal_same_goal(%GoalRun{goal_id: run_goal_id}, goal_id) do
    case Ecto.UUID.cast(goal_id) do
      {:ok, ^run_goal_id} -> :ok
      _ -> {:error, {:complete_goal_wrong_goal, goal_id}}
    end
  end

  defp complete_goal_work_settled(%GoalRun{} = run) do
    blocked_by_planning =
      from i in Issue,
        as: :dependent,
        join: link in "issue_blockers",
        on: link.blocked_issue_id == i.id,
        where: i.company_id == ^run.company_id and i.status == :blocked,
        where: link.blocking_issue_id == type(^run.planning_issue_id, Ecto.UUID),
        where:
          not exists(
            from other in "issue_blockers",
              join: blocker in Issue,
              on: blocker.id == type(other.blocking_issue_id, Ecto.UUID),
              where: other.blocked_issue_id == parent_as(:dependent).id,
              where:
                blocker.id != ^run.planning_issue_id and blocker.status not in [:done, :cancelled],
              select: 1
          ),
        select: {i.id, i.identifier}

    open =
      run.company_id
      |> Cympho.Orchestrator.BacklogPlanner.moving_goal_work_query(run.goal_id)
      |> select([i], {i.id, i.identifier})
      |> union(^blocked_by_planning)
      |> Repo.all()

    case open do
      [] ->
        :ok

      open ->
        {:error,
         {:complete_goal_open_work, Enum.map(open, fn {id, identifier} -> identifier || id end)}}
    end
  end

  # Contract H.21: goal work (planning tasks left out) that is done and was
  # completed at or after the run's start.
  defp complete_goal_evidence(%GoalRun{} = run, evidence) do
    identifiers =
      Repo.all(
        from i in Issue,
          where:
            i.company_id == ^run.company_id and i.goal_id == ^run.goal_id and
              i.status == ^:done and i.completed_at >= ^run.started_at,
          where: is_nil(i.origin_type) or i.origin_type != "backlog_planner",
          select: i.identifier
      )

    cond do
      identifiers == [] -> {:error, :complete_goal_no_done_work}
      Enum.any?(identifiers, &complete_goal_names?(evidence, &1)) -> :ok
      true -> {:error, :complete_goal_evidence_unmatched}
    end
  end

  # Whole-identifier match, so ACM-1 is not found inside ACM-12.
  defp complete_goal_names?(evidence, identifier)
       when is_binary(identifier) and identifier != "" do
    pattern =
      Regex.compile!("(?<![A-Za-z0-9])" <> Regex.escape(identifier) <> "(?![A-Za-z0-9])", "i")

    Regex.match?(pattern, evidence)
  end

  defp complete_goal_names?(_evidence, _identifier), do: false

  # Finish effects run after the batch commits through the shared deferred flush;
  # an earlier effect that raises or exits can lose this callback (D-P1-i).
  defp complete_goal_finish(%GoalRun{} = run, evidence, %Agent{} = agent) do
    case GoalRuns.finish(run, :goal_met,
           summary: evidence,
           actor: {:agent, agent.id},
           expected: [status: :running]
         ) do
      {:ok, ended} ->
        {:ok, ended}

      {:error, reason} when reason in [:already_ended, :stale_state] ->
        {:error, :complete_goal_no_running_run}
    end
  end

  defp pick_cto_agent(company_id) when is_binary(company_id) do
    Agents.list_agents_by_role(:cto, company_id)
    |> Enum.reject(&(&1.status == :terminated or &1.governance_status == "terminated"))
    |> Enum.sort_by(fn agent ->
      {agent.status != :idle, agent.inserted_at || ~U[1970-01-01 00:00:00Z], agent.id}
    end)
    |> List.first()
  end

  defp pick_cto_agent(_), do: nil

  defp seed_one_initiative(issue, agent, goal, item, base_depth) do
    case find_recent_duplicate(issue.company_id, item["title"], goal.id) do
      %Issue{} = existing ->
        {:ok,
         %{
           issue_id: existing.id,
           title: existing.title,
           assigned_role: item["role"],
           duplicate: true
         }}

      nil ->
        proposed_role = item["role"]

        # CEO-seeded initiatives land in :todo assigned to CTO for spec review
        # before the engineer pool sees them. The CTO refines acceptance
        # criteria (request_changes back to CEO, create_issue to split, or
        # approve_issue to release into the proposed role's pool). See
        # `approve_issue` branching for the spec-approval path.
        cto = pick_cto_agent(issue.company_id)

        attrs = %{
          title: item["title"],
          description: item["description"] || "",
          priority: item["priority"] || "high",
          status: :todo,
          company_id: issue.company_id,
          project_id: issue.project_id,
          goal_id: goal.id,
          # Initiatives are siblings under the goal, not children of the
          # planning issue — leaving parent_id nil keeps `maybe_complete_parent`
          # from pulling the planning issue into a premature done state.
          parent_id: nil,
          assigned_role: "cto",
          assignee_id: if(cto, do: cto.id, else: nil),
          monitor_state: %{
            "proposed_role" => proposed_role,
            "spec_review_required" => true,
            "seeded_by_agent_id" => agent.id,
            "seeded_via" => "seed_mission_issues"
          },
          created_by_agent_id: agent.id,
          origin_type: "agent_action",
          origin_id: issue.id,
          request_depth: base_depth,
          actor_type: "agent",
          actor_id: agent.id
        }

        case Issues.create_issue(attrs) do
          {:ok, created} ->
            _ =
              system_comment(
                created,
                "[needs-tech-spec] CEO proposed this initiative for the `#{proposed_role}` pool. " <>
                  "Review the brief, refine acceptance criteria if needed, then `approve_issue` to " <>
                  "release into the role pool, `request_changes` (role: ceo) to kick back, or " <>
                  "`create_issue` to split into smaller tickets."
              )

            wake_meta = %{
              goal_id: goal.id,
              seeded_by_agent: agent.id,
              proposed_role: proposed_role
            }

            case Cympho.Orchestrator.Dispatcher.enqueue_wake(
                   created.id,
                   "spec_review_required",
                   wake_meta
                 ) do
              {:ok, _} ->
                :ok

              {:error, reason} ->
                if created.assignee_id do
                  Logger.warning(
                    "seed_one_initiative enqueue_wake failed",
                    issue_id: created.id,
                    reason: inspect(reason)
                  )
                end
            end

            {:ok,
             %{
               issue_id: created.id,
               identifier: created.identifier || created.id,
               title: created.title,
               assigned_role: "cto",
               proposed_role: proposed_role,
               status: created.status
             }}

          {:error, reason} ->
            {:error, {:create_failed, item["title"], reason}}
        end
    end
  end

  # Spawn a new agent under the calling agent. The new agent gets a heartbeat
  # process and starts polling immediately. We post an audit comment on the
  # operating issue so owners can trace which work prompted a hire.
  defp do_spawn_agent(issue, agent, action) do
    role_atom = role_to_atom(action["role"])

    spawn_attrs =
      %{
        name: action["name"],
        role: role_atom,
        title: action["title"] || default_title_for_role(role_atom),
        company_id: agent.company_id,
        parent_id: agent.id,
        instructions: action["instructions"]
      }
      |> Map.merge(spawn_runtime_attrs_for_role(role_atom, agent.adapter, action["adapter"]))

    with :ok <- ensure_spawn_authorized(agent, role_atom),
         :ok <- ensure_spawn_capacity_gap(agent, role_atom),
         :ok <- ensure_spawn_repo_runtime(role_atom, spawn_attrs),
         {:spawn, result} <- {:spawn, Agents.spawn_agent(spawn_attrs, agent.id)} do
      case result do
        {:ok, new_agent} ->
          assignment = assign_waiting_work_to_spawned_agent(new_agent)

          _ =
            system_comment(
              issue,
              spawn_agent_comment(new_agent, agent, assignment)
            )

          {:ok,
           %{
             type: "spawn_agent",
             agent_id: new_agent.id,
             name: new_agent.name,
             role: to_string(role_atom),
             assigned_issue_ids: assignment.assigned_issue_ids,
             assigned_count: assignment.assigned_count,
             wake_count: assignment.wake_count
           }}

        {:error, :pending_board_approval, approval_id} ->
          {:ok,
           %{
             type: "spawn_agent",
             pending_approval: true,
             approval_id: approval_id
           }}

        {:error, :unauthorized_spawn} ->
          {:error, :unauthorized_spawn}

        # A hands-off run's seat cap (spec 5.4). A value, not an error: an
        # error rolls back the whole batch and counts as a strike, and a seed
        # in the same batch would be lost.
        {:error, {:agent_limit_reached, count, cap}} ->
          _ =
            system_comment(
              issue,
              "Hire refused: #{count} of #{cap} seats are filled. Reuse an agent."
            )

          {:ok, %{type: "spawn_agent", refused: "agent_limit_reached", count: count, cap: cap}}

        {:error, reason} ->
          {:error, {:spawn_agent_failed, reason}}
      end
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_spawn_authorized(%Agent{} = caller, role) when is_atom(role) do
    if Agents.spawn_authorized?(caller, role), do: :ok, else: {:error, :unauthorized_spawn}
  end

  defp ensure_spawn_authorized(_caller, _role), do: {:error, :unauthorized_spawn}

  defp ensure_spawn_capacity_gap(%Agent{} = caller, role) when is_atom(role) do
    eligible =
      role
      |> eligible_existing_agents(caller.company_id)
      |> Enum.reject(&(&1.id == caller.id))
      |> spawn_capacity_agents(role)
      |> Enum.sort_by(fn agent ->
        {Agents.count_active_assignments(agent.id), agent.name || ""}
      end)

    case eligible do
      [] ->
        :ok

      candidates ->
        {:error,
         {:spawn_agent_existing_capacity, role,
          Enum.map_join(Enum.take(candidates, 3), ", ", &agent_capacity_label/1)}}
    end
  end

  defp ensure_spawn_capacity_gap(_caller, _role), do: :ok

  defp eligible_existing_agents(role, company_id) when is_binary(company_id),
    do: Agents.list_eligible_agents(role, company_id)

  # Fail-closed: never fall back to an unscoped agent list (cross-tenant risk).
  defp eligible_existing_agents(_role, _company_id), do: []

  defp spawn_capacity_agents(agents, role) when role in @repo_delivery_roles do
    Enum.filter(
      agents,
      &Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(&1, load_secret_keys?: true)
    )
  end

  defp spawn_capacity_agents(agents, _role), do: agents

  defp agent_capacity_label(%Agent{} = agent) do
    "#{agent.name || "Unnamed"} (#{String.slice(agent.id, 0, 8)}, " <>
      "#{Agents.count_active_assignments(agent.id)}/#{agent.max_concurrent_jobs})"
  end

  defp role_to_atom(role), do: Agent.normalize_role(role)

  defp default_title_for_role(role), do: Agent.role_title(role)

  defp spawn_runtime_attrs_for_role(role, _parent_adapter, requested_adapter)
       when role in @repo_delivery_roles and requested_adapter in [nil, ""] do
    repo_delivery_profile_attrs()
  end

  defp spawn_runtime_attrs_for_role(role, _parent_adapter, requested_adapter)
       when role in @repo_delivery_roles do
    %{adapter: requested_adapter}
  end

  defp spawn_runtime_attrs_for_role(role, parent_adapter, requested_adapter) do
    %{adapter: spawn_adapter_for_role(role, parent_adapter, requested_adapter)}
  end

  defp repo_delivery_profile_attrs do
    profile = RuntimeProfiles.get!("process-codex")

    %{
      adapter: profile.adapter,
      config: profile.config,
      runtime_config: Map.put(profile.runtime_config || %{}, "profile_id", profile.id)
    }
  end

  defp ensure_spawn_repo_runtime(role, attrs) when role in @repo_delivery_roles do
    if Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(attrs) do
      :ok
    else
      {:error, {:spawn_agent_repo_runtime_required, role, Map.get(attrs, :adapter)}}
    end
  end

  defp ensure_spawn_repo_runtime(_role, _attrs), do: :ok

  defp assign_waiting_work_to_spawned_agent(%Agent{company_id: company_id, role: role} = agent)
       when is_binary(company_id) do
    case Cympho.Issues.AutoAssignment.assign_waiting_role_work_with_issues(company_id, role) do
      {:ok, assigned_issues, queued_count} ->
        add_spawn_assignment_receipts(assigned_issues, agent)
        wake_count = enqueue_demand_backed_hire_wakes(assigned_issues, agent)

        %{
          assigned_count: length(assigned_issues),
          assigned_issue_ids: Enum.map(assigned_issues, & &1.id),
          queued_count: queued_count,
          wake_count: wake_count
        }

      _ ->
        empty_spawn_assignment()
    end
  end

  defp assign_waiting_work_to_spawned_agent(_agent), do: empty_spawn_assignment()

  defp empty_spawn_assignment do
    %{assigned_count: 0, assigned_issue_ids: [], queued_count: 0, wake_count: 0}
  end

  defp add_spawn_assignment_receipts(assigned_issues, %Agent{} = agent) do
    Enum.each(assigned_issues, fn issue ->
      _ = system_comment(issue, spawn_assignment_receipt(issue, agent))
    end)
  end

  defp spawn_assignment_receipt(%Issue{} = issue, %Agent{} = agent) do
    role = Agent.normalize_role(issue.assigned_role) || agent.role
    role_label = human_role(role)
    name = agent.name || agent.id

    "[handoff] Demand-backed hire assigned this #{role_label} issue to #{name}. " <>
      "Why: queued #{role_label} work had #{spawn_staffing_gap_reason(role)}. " <>
      "Current state: assigned and queued for manual dispatch. " <>
      "Next decision: #{name} should produce delivery evidence, hand off to the right role, or block with a recoverable reason. " <>
      "Restart packet: read the issue brief, acceptance criteria, latest comments, and this staffing receipt before acting."
  end

  defp spawn_staffing_gap_reason(role) when role in @repo_delivery_roles,
    do: "no eligible repo-capable owner"

  defp spawn_staffing_gap_reason(_role), do: "no eligible owner"

  defp enqueue_demand_backed_hire_wakes(assigned_issues, %Agent{id: agent_id, role: role}) do
    Enum.count(assigned_issues, fn issue ->
      case Cympho.Orchestrator.Dispatcher.enqueue_wake(issue.id, "manual_dispatch", %{
             "source" => "demand_backed_hire",
             "agent_id" => agent_id,
             "role" => to_string(role)
           }) do
        {:ok, _} -> true
        _ -> false
      end
    end)
  end

  defp spawn_agent_comment(%Agent{} = new_agent, %Agent{} = parent, assignment) do
    base =
      "Hired new #{new_agent.role} agent #{new_agent.name} under #{parent.name || parent.id}."

    cond do
      assignment.assigned_count > 0 ->
        base <>
          " Assigned #{assignment.assigned_count} waiting #{plural_noun(assignment.assigned_count, "issue")} and queued #{assignment.wake_count} #{plural_noun(assignment.wake_count, "wake")}."

      assignment.queued_count > 0 ->
        base <>
          " #{assignment.queued_count} waiting #{plural_noun(assignment.queued_count, "issue")} still need eligible capacity."

      true ->
        base <> " No matching waiting issues needed assignment."
    end
  end

  defp plural_noun(1, noun), do: noun
  defp plural_noun(_count, noun), do: noun <> "s"

  defp spawn_adapter_for_role(_role, _parent_adapter, requested_adapter)
       when requested_adapter not in [nil, ""],
       do: requested_adapter

  defp spawn_adapter_for_role(role, parent_adapter, _requested_adapter)
       when role in @repo_delivery_roles do
    if text_only_adapter?(parent_adapter),
      do: default_repo_delivery_adapter(),
      else: parent_adapter
  end

  defp spawn_adapter_for_role(_role, parent_adapter, _requested_adapter), do: parent_adapter

  defp default_repo_delivery_adapter do
    case Cympho.Adapters.Registry.default_adapter() do
      adapter when adapter in [nil, ""] -> :claude_code
      adapter -> if text_only_adapter?(adapter), do: :claude_code, else: adapter
    end
  end

  # Direct-assign an issue to a specific subordinate agent. The caller must
  # outrank the target (role_rank-wise) — without this guard a peer agent
  # could push noise onto another peer. Direct dispatcher wake is more
  # responsive than handoff's poll-driven path because the assignee is named.
  defp do_delegate(issue, agent, action) do
    target_id = action["to_agent_id"]
    reason = action["reason"] || "Delegated by #{agent.name || agent.id}."

    with {:ok, target} <- get_action_target_agent(target_id, "delegate"),
         :ok <- ensure_can_delegate(agent, target),
         :ok <- Validation.ensure_delegate_delivery_brief_ready(issue, target, reason),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             assignee_id: target.id,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: to_string(target.role),
             description: delegated_issue_description(issue, agent, target, reason)
           }),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, tagged_handoff_note(reason)) do
      _ =
        Cympho.Wakes.wake_for_manager_directive(target.id, updated.id, %{
          "from_agent_id" => agent.id,
          "reason" => reason
        })

      {:ok, %{type: "delegate", issue_id: updated.id, to_agent_id: target.id}}
    end
  end

  defp delegated_issue_description(%Issue{} = issue, %Agent{} = agent, %Agent{} = target, reason) do
    base =
      issue.description
      |> to_string()
      |> String.trim()

    brief =
      [
        "## Manager delegation brief",
        "",
        "From: #{agent.name || agent.id} (#{human_role(agent.role)})",
        "To: #{target.name || target.id} (#{human_role(target.role)})",
        "",
        "Directive:",
        reason |> to_string() |> String.trim()
      ]
      |> Enum.join("\n")
      |> String.trim()

    [base, brief]
    |> Enum.reject(&blank?/1)
    |> Enum.join("\n\n")
  end

  defp ensure_can_delegate(%Agent{} = caller, %Agent{} = target) do
    cond do
      caller.company_id && target.company_id && caller.company_id != target.company_id ->
        {:error, :cross_company_delegate}

      Agents.role_rank(caller.role) <= Agents.role_rank(target.role) ->
        {:error, :delegate_rank_violation}

      # Rank and tenancy were the only gates, so a manager could pin an issue
      # onto a paused or terminated agent and get `{:ok, ...}` back. Nothing
      # downstream reopens it: the issue is assigned, so the dispatcher never
      # re-routes by role. Reject here — this is retriable, so the CTO sees the
      # rejection comment and can pick a live owner or hire on the next turn.
      not Agents.governance_active?(target) ->
        {:error, {:delegate_target_stopped, target.id, target.governance_status}}

      true ->
        :ok
    end
  end

  defp tagged_handoff_note(text) when is_binary(text), do: tagged_note("handoff", text)
  defp tagged_handoff_note(text), do: tagged_handoff_note(to_string(text))

  # Ask the boss to step in. Distinct from `block_issue` — block_issue means
  # "I cannot proceed because of an external dependency." escalate means
  # "I cannot proceed and I need a human-or-superior to redirect this." The
  # parent role is woken with the issue marked :blocked so the dispatcher
  # doesn't try to re-pick it up before the parent acts.
  defp do_escalate(issue, agent, action) do
    target_role = action["to_role"] || parent_role_of(agent)
    reason = action["reason"] || "Escalating to #{target_role || "supervisor"}."

    target_agent_id = resolve_escalation_target(agent, target_role)

    with :ok <- Validation.ensure_escalation_reason_ready(reason),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :blocked,
             assignee_id: target_agent_id,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: target_role && to_string(target_role)
           }),
         {:ok, _comment} <- maybe_agent_comment(issue, agent, tagged_blocked_note(reason)) do
      if target_agent_id do
        _ =
          Cympho.Wakes.wake_for_escalation(target_agent_id, updated.id, %{
            "from_agent_id" => agent.id,
            "reason" => reason,
            "to_role" => target_role && to_string(target_role)
          })
      end

      {:ok,
       %{
         type: "escalate",
         issue_id: updated.id,
         to_role: target_role && to_string(target_role),
         to_agent_id: target_agent_id
       }}
    end
  end

  defp parent_role_of(%Agent{parent_id: nil}), do: nil

  defp parent_role_of(%Agent{parent_id: parent_id}) do
    case Agents.get_agent(parent_id) do
      {:ok, %Agent{role: role}} -> role
      _ -> nil
    end
  end

  defp resolve_escalation_target(%Agent{parent_id: parent_id}, _target_role)
       when is_binary(parent_id) do
    case Agents.get_agent(parent_id) do
      {:ok, %Agent{id: id}} -> id
      _ -> nil
    end
  end

  defp resolve_escalation_target(%Agent{company_id: company_id}, _target_role)
       when is_binary(company_id) do
    case Agents.get_company_ceo(company_id) do
      {:ok, %Agent{id: id}} -> id
      _ -> nil
    end
  end

  defp resolve_escalation_target(_agent, _target_role), do: nil

  ## intervene executor + sub-modes

  defp do_intervene(issue, agent, %{"mode" => "reassign"} = action) do
    intervene_reassign(issue, agent, action)
  end

  defp do_intervene(issue, agent, %{"mode" => "force_handoff"} = action) do
    intervene_force_handoff(issue, agent, action)
  end

  defp do_intervene(issue, agent, %{"mode" => "unblock"} = action) do
    intervene_unblock(issue, agent, action)
  end

  defp do_intervene(issue, agent, %{"mode" => "cancel"} = action) do
    intervene_cancel(issue, agent, action)
  end

  # Catch-all so callers that bypass `parse/1` (e.g. tests, programmatic
  # callers) get a structured error instead of FunctionClauseError. Mirrors
  # `validate_intervene_mode/1`'s error shape exactly.
  defp do_intervene(_issue, _agent, _action) do
    {:error, {:invalid_intervene_mode, Parser.intervene_modes()}}
  end

  # `reassign` directly attaches the issue to a named agent (or a fresh one
  # in the requested role) and wakes them with `manager_directive`. Issue
  # status flips to :todo so the dispatcher will run them on the next poll
  # via the existing checkout path.
  #
  # Live Orchestrator + AdapterSessions are stopped first so a dying session
  # cannot finish_failed_session → block after ownership has moved.
  defp intervene_reassign(issue, agent, action) do
    reason = action["reason"] || "Supervisor reassigned this stalled issue."

    with :ok <- Validation.ensure_governance_quality(action, "intervene"),
         {:ok, target} <- resolve_intervene_target(agent, action),
         :ok <- ensure_can_delegate(agent, target),
         :ok <-
           Validation.ensure_intervene_delivery_brief_ready(
             issue,
             target.role,
             reason,
             "reassign"
           ),
         :ok <- stop_live_issue_runtime(issue, "intervene_reassign"),
         # Reload: run cancel / checkout clear may have bumped lock_version.
         {:ok, issue} <- Issues.get_issue(issue.id),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             assignee_id: target.id,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: to_string(target.role),
             last_reviewer_id: nil
           }),
         {:ok, _comment} <-
           system_comment(
             issue,
             "[intervene reassign] #{reason} New owner: #{target.name || target.id}."
           ) do
      _ =
        Cympho.Wakes.wake_for_manager_directive(target.id, updated.id, %{
          "from_agent_id" => agent.id,
          "reason" => reason,
          "via" => "intervene"
        })

      _ =
        record_governance_decision(
          updated,
          agent,
          action,
          "intervene_reassign",
          "implemented",
          %{to_agent_id: target.id, target_role: to_string(target.role)}
        )

      {:ok,
       %{
         type: "intervene",
         mode: "reassign",
         issue_id: updated.id,
         to_agent_id: target.id
       }}
    end
  end

  # `force_handoff` is the role-level analog of reassign. Clears the assignee,
  # sets `assigned_role`, lets the dispatcher pick the least-loaded matching
  # agent. Useful when the supervisor knows "engineer-X" should not get this
  # work but trusts the pool of engineers in general.
  defp intervene_force_handoff(issue, agent, action) do
    target_role = action["to_role"]
    reason = action["reason"] || "Supervisor forced handoff to #{target_role}."

    with :ok <- Validation.ensure_governance_quality(action, "intervene"),
         :ok <-
           Validation.ensure_intervene_delivery_brief_ready(
             issue,
             target_role,
             reason,
             "force_handoff"
           ),
         :ok <- stop_live_issue_runtime(issue, "intervene_force_handoff"),
         {:ok, issue} <- Issues.get_issue(issue.id),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             assignee_id: nil,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: target_role,
             last_reviewer_id: nil
           }),
         {:ok, _comment} <-
           system_comment(issue, "[intervene force_handoff] #{reason}") do
      _ =
        Cympho.Orchestrator.Dispatcher.enqueue_wake(
          updated.id,
          "agent_handoff",
          %{"forced_by_agent_id" => agent.id, "role" => target_role}
        )

      _ =
        record_governance_decision(
          updated,
          agent,
          action,
          "intervene_force_handoff",
          "implemented",
          %{target_role: target_role}
        )

      {:ok,
       %{
         type: "intervene",
         mode: "force_handoff",
         issue_id: updated.id,
         to_role: target_role
       }}
    end
  end

  # `unblock` is the missing inverse of `block_issue`. The supervisor has
  # decided the blocker no longer applies (or never did) — flip back to
  # :todo, clear assignee so the dispatcher can re-route.
  defp intervene_unblock(issue, agent, action) do
    reason = action["reason"] || "Supervisor unblocked this issue."

    with :ok <- Validation.ensure_governance_quality(action, "intervene"),
         :ok <- Validation.ensure_intervene_unblock_delivery_brief_ready(issue, reason),
         :ok <- stop_live_issue_runtime(issue, "intervene_unblock"),
         {:ok, issue} <- Issues.get_issue(issue.id),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :todo,
             checkout_run_id: nil,
             checked_out_at: nil
           }),
         {:ok, _comment} <-
           system_comment(issue, "[intervene unblock] #{reason}") do
      _ =
        Cympho.Orchestrator.Dispatcher.enqueue_wake(
          updated.id,
          "issue_blockers_resolved",
          %{"unblocked_by_agent_id" => agent.id}
        )

      _ =
        record_governance_decision(
          updated,
          agent,
          action,
          "intervene_unblock",
          "implemented",
          %{}
        )

      {:ok, %{type: "intervene", mode: "unblock", issue_id: updated.id}}
    end
  end

  # `cancel` is the supervisor's escape hatch: the work is no longer needed
  # or is unrecoverable as scoped. Transitions to :cancelled which is a
  # terminal state — children stop dispatching, parent rollups recompute.
  defp intervene_cancel(issue, agent, action) do
    reason = action["reason"] || "Supervisor cancelled this issue."

    with :ok <- Validation.ensure_governance_quality(action, "intervene"),
         :ok <- stop_live_issue_runtime(issue, "intervene_cancel"),
         {:ok, issue} <- Issues.get_issue(issue.id),
         {:ok, updated} <-
           Issues.transition_issue_with_review_gates(issue, :cancelled),
         {:ok, released} <- Issues.force_release_issue(updated, :cancelled),
         {:ok, _comment} <-
           system_comment(released, "[intervene cancel] #{reason}"),
         {:ok, _} <-
           update_workflow_issue(released, agent, %{assigned_role: nil}) do
      _ =
        record_governance_decision(
          released,
          agent,
          action,
          "intervene_cancel",
          "implemented",
          %{}
        )

      {:ok, %{type: "intervene", mode: "cancel", issue_id: released.id}}
    end
  end

  # Stop any live orchestrator (and its adapter worker via terminate) then
  # cancel leftover non-terminal runs. Uses a graceful shutdown reason so
  # dispatcher crash-reclaim does not race ownership updates. Best-effort:
  # absence of runtime is not a failure for intervene.
  defp stop_live_issue_runtime(%Issue{id: issue_id}, reason_label)
       when is_binary(issue_id) do
    defer? = Process.get(:cympho_agent_actions_defer_terminal_effects, false)

    case Cympho.Orchestrator.whereis(issue_id) do
      nil ->
        :ok

      _pid when defer? ->
        _ =
          Cympho.HeartbeatEngine.defer_runtime_stop(
            issue_id,
            {:shutdown, {:intervene, reason_label}}
          )

        :ok

      _pid ->
        try do
          # {:shutdown, :intervene} is graceful (no crash reclaim) and still
          # cancels adapter sessions + finalizes active runs in terminate/2.
          Cympho.Orchestrator.stop(issue_id, {:shutdown, :intervene})
        catch
          :exit, stop_reason ->
            Logger.warning(
              "[AgentActions] failed to stop orchestrator during #{reason_label}",
              issue_id: issue_id,
              error: inspect(stop_reason)
            )

            :ok
        end
    end

    _ =
      Cympho.HeartbeatEngine.cancel_active_runs_for_issue(
        issue_id,
        "Supervisor intervene (#{reason_label})"
      )

    :ok
  end

  defp stop_live_issue_runtime(_issue, _reason_label), do: :ok

  # Resolve the target for a reassign. Prefer the explicit to_agent_id;
  # otherwise pick the least-loaded eligible agent of the requested role
  # (using the same router the dispatcher uses for fallback routing).
  defp resolve_intervene_target(_agent, %{"to_agent_id" => target_id})
       when is_binary(target_id) and target_id != "" do
    get_action_target_agent(target_id, "intervene")
  end

  defp resolve_intervene_target(%Agent{company_id: company_id}, %{"to_role" => role_str})
       when is_binary(role_str) and role_str != "" do
    role_atom = role_to_atom(role_str)

    eligible =
      if is_binary(company_id),
        do: Agents.list_eligible_agents(role_atom, company_id),
        else: Agents.list_eligible_agents(role_atom)

    case Cympho.Orchestrator.Dispatcher.Router.select_agent(role_atom, eligible) do
      {:ok, agent} -> {:ok, agent}
      {:error, _} -> {:error, :no_eligible_target}
    end
  end

  defp resolve_intervene_target(_agent, _action), do: {:error, :missing_intervene_target}

  ## merge_pr / force_fix_pr / resolve_conflict executors

  # `do_merge_pr` runs the actual GitHub merge call. We intentionally do NOT
  # transition the issue here — the GitHub `pull_request closed+merged=true`
  # webhook will fire on success and the controller will promote the issue
  # to `:in_review` for CEO sign-off. That keeps a single source of truth
  # for "merged" — the merged commit on GitHub.
  defp do_merge_pr(issue, agent, action) do
    cond do
      blank?(issue.github_pr_url) ->
        {:error, :no_pr_url}

      true ->
        with :ok <- ensure_pr_repository(issue, issue.github_pr_url) do
          merge_authorized_pr(issue, agent, action)
        end
    end
  end

  defp merge_authorized_pr(issue, agent, action) do
    method = action["method"] || "squash"

    merge_opts =
      [method: method]
      |> maybe_put_kw(:commit_title, action["commit_title"])
      |> maybe_put_kw(:commit_message, action["commit_message"])
      |> maybe_put_kw(:sha, action["sha"])

    case Cympho.Github.merge_pr(issue.github_pr_url, merge_opts) do
      {:ok, %{merged: true} = info} ->
        note = "[review] Merged PR (#{method}, sha=#{info[:sha] || "?"})"
        _ = system_comment(issue, note)

        {:ok, %{type: "merge_pr", issue_id: issue.id, sha: info[:sha], method: method}}

      {:ok, info} ->
        {:error, {:merge_did_not_complete, info}}

      {:error, {:merge_conflict, _body}} ->
        # Wake the release engineer (if any) and report the conflict.
        target = pick_release_engineer_for_issue(issue)

        if is_binary(target) do
          _ =
            Cympho.Wakes.wake_for_merge_conflict(target, issue.id, %{
              "pr_url" => issue.github_pr_url,
              "from_agent_id" => agent.id
            })
        end

        _ =
          system_comment(
            issue,
            "[blocked] PR has merge conflicts — release engineer notified."
          )

        {:error, :merge_conflict}

      {:error, reason} ->
        {:error, {:merge_pr_failed, reason}}
    end
  end

  defp ensure_pr_repository(%Issue{project_id: project_id, company_id: company_id}, pr_url) do
    case project_id && Repo.get(Project, project_id) do
      %Project{company_id: ^company_id, repo_url: repo_url}
      when is_binary(repo_url) and repo_url != "" ->
        if Cympho.Github.pr_in_repo?(pr_url, repo_url),
          do: :ok,
          else: {:error, :pr_repository_mismatch}

      _ ->
        {:error, :missing_project_repository}
    end
  end

  # Reject re-submission when the PR's head SHA hasn't moved since the last
  # `submit_review` for this issue. This stops "I'll just resubmit and hope"
  # loops where the engineer never actually changed the code in response to
  # `request_changes`.
  defp ensure_head_sha_changed_since_last_review(_issue, %{"force_resubmit" => true}), do: :ok

  defp ensure_head_sha_changed_since_last_review(%Issue{github_pr_url: nil}, _action), do: :ok
  defp ensure_head_sha_changed_since_last_review(%Issue{github_pr_url: ""}, _action), do: :ok

  defp ensure_head_sha_changed_since_last_review(%Issue{} = issue, _action) do
    last_sha =
      case issue.monitor_state do
        %{"last_review_head_sha" => sha} when is_binary(sha) and sha != "" -> sha
        _ -> nil
      end

    cond do
      is_nil(last_sha) ->
        :ok

      true ->
        case fetch_current_head_sha(issue) do
          nil ->
            # Couldn't reach GitHub — let the submit through; quality gates
            # still catch lazy submissions.
            :ok

          ^last_sha ->
            {:error, :no_code_changes_since_last_review}

          _new_sha ->
            :ok
        end
    end
  end

  defp fetch_current_head_sha(%Issue{github_pr_url: url}) when is_binary(url) and url != "" do
    case Cympho.Github.fetch_pull_request(url) do
      {:ok, %{} = metadata} ->
        Map.get(metadata, :head_sha) || Map.get(metadata, "head_sha")

      _ ->
        nil
    end
  end

  defp fetch_current_head_sha(_), do: nil

  defp stamp_last_review_sha(%Issue{} = issue, _action) do
    head_sha = fetch_current_head_sha(issue)

    monitor =
      issue.monitor_state
      |> normalize_map()
      |> Map.put("last_review_submitted_at", DateTime.utc_now() |> DateTime.to_iso8601())

    if is_binary(head_sha) and head_sha != "" do
      Map.put(monitor, "last_review_head_sha", head_sha)
    else
      monitor
    end
  end

  defp stamp_last_review_submitter(monitor_state, %Agent{id: id, role: role}) do
    monitor_state
    |> Map.put("last_review_submitter_id", id)
    |> Map.put("last_review_submitter_role", Atom.to_string(role))
  end

  # Four-eyes rule that holds even without an execution policy: the agent that
  # submitted the current review cannot be the one that approves it.
  defp ensure_not_own_review_submission(
         %Issue{monitor_state: %{"last_review_submitter_id" => submitter_id}},
         %Agent{id: submitter_id}
       )
       when is_binary(submitter_id),
       do: {:error, :self_approval_blocked}

  defp ensure_not_own_review_submission(_issue, _agent), do: :ok

  # Missing submit-review roles follow the same issue-local reviewer routing
  # used by the executor. Explicit non-blank roles are never overridden.
  defp resolve_action_context(%{"type" => "submit_review"} = action, issue, agent) do
    if blank?(action["role"]) do
      case Issues.resolve_reviewer_role(issue, agent) do
        role when role in @roles -> Map.put(action, "role", role)
        _ -> action
      end
    else
      action
    end
  end

  # A review rejection normally returns work to the role that submitted the
  # current review. Explicit non-blank roles are never overridden. The legacy
  # fallback uses issue-local delivery evidence instead of a global role.
  defp resolve_action_context(
         %{"type" => "request_changes", "role" => role} = action,
         _issue,
         _agent
       )
       when is_binary(role) and role != "",
       do: action

  defp resolve_action_context(%{"type" => "request_changes"} = action, issue, _agent) do
    case review_return_role(issue) do
      role when role in @roles -> Map.put(action, "role", role)
      _ -> action
    end
  end

  defp resolve_action_context(action, _issue, _agent), do: action

  defp ensure_submit_review_role(%{"role" => role}) when role in @roles, do: :ok

  defp ensure_submit_review_role(_action),
    do: {:error, {:submit_review_role_unresolved, @roles}}

  defp ensure_request_changes_role(%{"role" => role}) when role in @roles, do: :ok
  defp ensure_request_changes_role(_action), do: {:error, {:invalid_role, @roles}}

  defp review_return_role(%Issue{} = issue) do
    execution_policy_executor_role(issue) ||
      persisted_review_submitter_role(issue) ||
      audit_review_return_role(issue) ||
      latest_delivery_comment_role(issue) ||
      latest_code_change_role(issue) ||
      delivery_role_for_company(issue.created_by_agent_id, issue.company_id) ||
      delivery_role_for_company(issue.assignee_id, issue.company_id)
  end

  defp execution_policy_executor_role(
         %Issue{
           status: :in_review,
           execution_state: execution_state
         } = issue
       )
       when is_map(execution_state) and map_size(execution_state) > 0 do
    state = ExecutionState.normalize(execution_state)

    if Map.get(state, :current_stage_type) == :reviewer and
         is_binary(Map.get(state, :current_participant)) do
      executor_id =
        case Map.get(state, :history, []) do
          [first | _] -> Map.get(first, :participant) || Map.get(first, "participant")
          _ -> nil
        end || Map.get(state, :return_assignee)

      role_for_company_agent(executor_id, issue.company_id)
    end
  end

  defp execution_policy_executor_role(_issue), do: nil

  defp persisted_review_submitter_role(%Issue{
         company_id: company_id,
         monitor_state: monitor_state
       })
       when is_map(monitor_state) do
    submitter_id = Map.get(monitor_state, "last_review_submitter_id")
    submitter_role = Map.get(monitor_state, "last_review_submitter_role")

    with true <- is_binary(submitter_id),
         true <- submitter_role in @roles,
         {:ok, %Agent{company_id: ^company_id, role: role}} <- Agents.get_agent(submitter_id),
         ^submitter_role <- Atom.to_string(role) do
      submitter_role
    else
      _ -> nil
    end
  end

  defp persisted_review_submitter_role(_issue), do: nil

  defp audit_review_return_role(%Issue{} = issue) do
    events = issue_audit_events(issue)

    Enum.find_value(events, fn event ->
      if audit_action_type(event) == "submit_review" do
        role_for_company_agent(audit_agent_id(event), issue.company_id)
      end
    end) ||
      latest_explicit_routing_role(events, issue.company_id)
  end

  defp issue_audit_events(%Issue{} = issue) do
    issue.id
    |> AuditTrail.list_resource_history("issue", limit: 100)
    |> Enum.sort_by(fn event -> {event.inserted_at, event.id} end, :desc)
  end

  defp latest_explicit_routing_role(events, company_id) do
    Enum.find_value(events, fn event ->
      params = audit_action_params(event)

      case audit_action_type(event) do
        "delegate" ->
          params
          |> action_map_value("to_agent_id")
          |> role_for_company_agent(company_id)

        "handoff" ->
          case action_map_value(params, "role") do
            role when role in @roles -> role
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp audit_action_type(%{
         event_type: "agent_action_executed",
         actor_type: "agent",
         payload: payload
       })
       when is_map(payload) do
    Map.get(payload, "action_type") || Map.get(payload, :action_type)
  end

  defp audit_action_type(_event), do: nil

  defp audit_action_params(%{payload: payload}) when is_map(payload) do
    payload
    |> action_map_value("params")
    |> normalize_map()
  end

  defp audit_action_params(_event), do: %{}

  defp audit_agent_id(%{actor_type: "agent", actor_id: actor_id}), do: actor_id
  defp audit_agent_id(_event), do: nil

  defp action_map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  end

  defp latest_delivery_comment_role(%Issue{} = issue) do
    from(comment in Comment,
      where: comment.issue_id == ^issue.id,
      where: comment.author_type == "agent",
      where: ilike(comment.body, "[delivery]%"),
      order_by: [desc: comment.inserted_at, desc: comment.id],
      limit: 50,
      select: comment.author_id
    )
    |> Repo.all()
    |> Enum.find_value(&delivery_role_for_company(&1, issue.company_id))
  end

  defp latest_code_change_role(%Issue{} = issue) do
    from(work_product in IssueWorkProduct,
      where: work_product.issue_id == ^issue.id,
      where: work_product.kind == "code_change",
      order_by: [desc: work_product.inserted_at, desc: work_product.id],
      limit: 50,
      select: work_product.created_by_agent_id
    )
    |> Repo.all()
    |> Enum.find_value(&delivery_role_for_company(&1, issue.company_id))
  end

  defp role_for_company_agent(agent_id, company_id) when is_binary(agent_id) do
    case Agents.get_agent(agent_id) do
      {:ok, %Agent{company_id: ^company_id, role: role}}
      when role in @delivery_roles or role in @governance_roles ->
        Atom.to_string(role)

      _ ->
        nil
    end
  end

  defp role_for_company_agent(_agent_id, _company_id), do: nil

  defp delivery_role_for_company(agent_id, company_id) when is_binary(agent_id) do
    case Agents.get_agent(agent_id) do
      {:ok, %Agent{company_id: ^company_id, role: role}} when role in @delivery_roles ->
        Atom.to_string(role)

      _ ->
        nil
    end
  end

  defp delivery_role_for_company(_agent_id, _company_id), do: nil

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  defp truthy?(value) when value in [true, 1], do: true

  defp truthy?(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> then(&(&1 in ["1", "true", "yes", "y"]))
  end

  defp truthy?(_), do: false

  defp get_action_target_agent(target_id, action_name) do
    with :ok <- Parser.validate_uuid_string(target_id, "to_agent_id") do
      case Agents.get_agent(target_id) do
        {:ok, agent} -> {:ok, agent}
        {:error, :not_found} -> {:error, {:agent_target_not_found, action_name, target_id}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, {:invalid_uuid, _field}} ->
        {:error, {:invalid_agent_target_id, action_name, target_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, value), do: Keyword.put(opts, key, value)

  defp pick_release_engineer_for_issue(%Issue{company_id: company_id})
       when is_binary(company_id) do
    case Agents.list_eligible_agents(:release_engineer, company_id) do
      [%{id: id} | _] -> id
      _ -> nil
    end
  end

  defp pick_release_engineer_for_issue(_), do: nil

  # `do_force_fix_pr` posts the structured comments on the issue, optionally
  # mirrors them to the GitHub PR review, transitions back to :in_progress
  # against the original delivery agent, and increments
  # monitor_state["pr_iteration_count"]. After 3 iterations we auto-escalate
  # to the CEO via `escalation_from_subordinate`.
  defp do_force_fix_pr(issue, agent, action) do
    reason = action["reason"]
    comments = action["comments"] || []
    delivery_agent_id = pick_force_fix_target(issue)

    inline_body =
      comments
      |> Enum.map_join("\n", fn c ->
        line = c["line"] || c[:line]
        path = c["path"] || c[:path]
        body = c["body"] || c[:body]
        "- `#{path}:#{line || "?"}` — #{body}"
      end)

    issue_body =
      ["[pr-review] CHANGES REQUESTED by #{agent.name || agent.id}", "", reason]
      |> append_if(comments != [], ["", "**Inline comments:**", inline_body])
      |> Enum.join("\n")

    iteration = current_pr_iteration_count(issue) + 1

    monitor =
      issue.monitor_state
      |> normalize_map()
      |> Map.put("pr_iteration_count", iteration)

    with :ok <- Validation.ensure_force_fix_pr_feedback_ready(action),
         {:ok, _comment} <- system_comment(issue, issue_body),
         {:ok, updated} <-
           update_workflow_issue(issue, agent, %{
             status: :in_progress,
             assignee_id: delivery_agent_id,
             checkout_run_id: nil,
             checked_out_at: nil,
             assigned_role: nil,
             monitor_state: monitor
           }) do
      _ =
        if action["mirror_to_github"] && is_binary(updated.github_pr_url) do
          Cympho.Github.create_review(updated.github_pr_url,
            event: "REQUEST_CHANGES",
            body: reason,
            comments: comments
          )
        end

      if is_binary(delivery_agent_id) do
        _ =
          Cympho.Wakes.wake_for_pr_review_changes_requested(
            delivery_agent_id,
            updated.id,
            %{
              "from_agent_id" => agent.id,
              "iteration" => iteration,
              "comment_count" => length(comments)
            }
          )
      end

      maybe_escalate_iteration(updated, agent, iteration)

      {:ok,
       %{
         type: "force_fix_pr",
         issue_id: updated.id,
         iteration: iteration,
         to_agent_id: delivery_agent_id
       }}
    end
  end

  # If iterations cross the policy threshold, kick the issue up to the CEO
  # via the escalation_from_subordinate wake so they can decide between
  # cancelling, reassigning, or accepting the work as-is.
  defp maybe_escalate_iteration(issue, agent, iteration) when iteration >= 3 do
    case Agents.get_company_ceo(issue.company_id) do
      {:ok, %Agent{id: ceo_id}} ->
        Cympho.Wakes.wake_for_escalation(ceo_id, issue.id, %{
          "from_agent_id" => agent.id,
          "reason" => "PR review iteration #{iteration} reached — needs CEO call.",
          "kind" => "pr_iteration_limit",
          "iteration" => iteration
        })

      _ ->
        :ok
    end
  end

  defp maybe_escalate_iteration(_issue, _agent, _iteration), do: :ok

  # The "delivery agent" is whoever opened the PR or last submitted_review'd
  # the issue. We approximate by looking at the most recent submit_review
  # actor (which sets `assignee_id` to the parent at submit time, but the
  # original assignee shows up in monitor_state on `set_pr_url`). For now,
  # use issue.assignee_id when it's a delivery role, else fall back to the
  # `created_by_agent_id`.
  defp pick_force_fix_target(%Issue{assignee_id: assignee_id} = issue)
       when is_binary(assignee_id) do
    case Agents.get_agent(assignee_id) do
      {:ok, %Agent{role: role}} when role in @delivery_roles ->
        assignee_id

      _ ->
        issue.created_by_agent_id || assignee_id
    end
  end

  defp pick_force_fix_target(%Issue{created_by_agent_id: id}) when is_binary(id), do: id
  defp pick_force_fix_target(_issue), do: nil

  defp current_pr_iteration_count(%Issue{monitor_state: ms}) do
    case ms do
      %{"pr_iteration_count" => n} when is_integer(n) -> n
      _ -> 0
    end
  end

  defp normalize_map(nil), do: %{}
  defp normalize_map(%{} = m), do: m
  defp normalize_map(_), do: %{}

  defp append_if(list, true, more), do: list ++ more
  defp append_if(list, _false, _more), do: list

  # `do_resolve_conflict` is a lightweight ack from the engineer/release
  # engineer that they're handling a merge conflict. The actual rebase
  # happens in their workspace; this just lands a tagged comment + bumps
  # the audit trail. Optional `branch` and `summary` fields enrich the
  # comment.
  defp do_resolve_conflict(issue, agent, action) do
    branch = action["branch"]
    summary = action["summary"]

    body =
      ["[handoff] Resolving merge conflict on this PR."]
      |> append_if(is_binary(branch), ["Branch: `#{branch}`"])
      |> append_if(is_binary(summary), ["", summary])
      |> Enum.join("\n")

    with {:ok, _comment} <- maybe_agent_comment(issue, agent, body) do
      {:ok,
       %{
         type: "resolve_conflict",
         issue_id: issue.id,
         agent_id: agent.id
       }}
    end
  end

  defp do_cancel_issue(issue, agent, action) do
    reason = action["reason"]

    with {:ok, transitioned} <- Issues.transition_issue_with_review_gates(issue, :cancelled),
         {:ok, released} <- Issues.force_release_issue(transitioned, :cancelled),
         {:ok, _comment} <-
           maybe_agent_comment(issue, agent, "[owner_update] Cancelled: #{reason}") do
      {:ok,
       %{
         type: "cancel_issue",
         issue_id: released.id,
         status: released.status
       }}
    end
  end

  # Best-effort governance Decision record. Logs and continues on failure —
  # we never want a Decision-write error to roll back the agent's actual
  # transition, since that would silently swallow the supervisor's intent.
  defp record_governance_decision(issue, agent, action, decision_type, outcome, extra_context) do
    company_id = issue.company_id

    if is_binary(company_id) do
      attrs = %{
        decision_type: decision_type,
        decision_key: "#{decision_type}_#{issue.id}_#{System.unique_integer([:positive])}",
        outcome: outcome,
        reasoning: Map.get(action, "reason"),
        actor_type: "agent",
        actor_id: agent.id,
        resource_type: "issue",
        resource_id: issue.id,
        company_id: company_id,
        reversible: true,
        context: Map.merge(extra_context, %{action_type: action["type"]}),
        metadata: %{agent_role: to_string(agent.role)}
      }

      case Decisions.create_decision(attrs, {"agent", agent.id}) do
        {:ok, decision} ->
          {:ok, decision}

        {:error, reason} ->
          Logger.warning(
            "[AgentActions] governance decision write failed: issue=#{issue.id} type=#{decision_type} reason=#{inspect(reason)}"
          )

          {:ok, :skipped}
      end
    else
      {:ok, :skipped}
    end
  end

  defp find_recent_duplicate(company_id, title, goal_id, parent_id \\ :any) do
    since = DateTime.utc_now() |> DateTime.add(-24, :hour)

    query =
      from(i in Issue,
        where:
          i.company_id == ^company_id and
            i.title == ^title and
            i.inserted_at >= ^since,
        limit: 1
      )

    query =
      if goal_id do
        from(i in query, where: i.goal_id == ^goal_id)
      else
        from(i in query, where: is_nil(i.goal_id))
      end

    query =
      case parent_id do
        :any -> query
        nil -> from(i in query, where: is_nil(i.parent_id))
        parent_id -> from(i in query, where: i.parent_id == ^parent_id)
      end

    Repo.one(query)
  end

  defp build_handoff_context(issue, agent, action, reason) do
    lines = [
      "**Handoff Context**",
      "",
      "- **From:** #{agent.name || agent.id} (#{agent.role})",
      "- **To role:** #{action["role"]}",
      "- **Issue:** #{issue.title} (#{issue.identifier || issue.id})",
      ""
    ]

    lines =
      if reason do
        lines ++ ["**Reason:** #{reason}", ""]
      else
        lines
      end

    lines =
      if action["summary"] do
        lines ++ ["**Summary of work done:**", action["summary"], ""]
      else
        lines
      end

    lines =
      if action["remaining"] do
        lines ++ ["**What remains:**", action["remaining"], ""]
      else
        lines
      end

    lines =
      if action["decisions"] do
        lines ++ ["**Key decisions:**", action["decisions"], ""]
      else
        lines
      end

    lines =
      if action["file_paths"] do
        paths = action["file_paths"]

        path_list =
          if is_list(paths) do
            paths
          else
            String.split(paths, ",")
          end

        lines ++
          [
            "**Relevant file paths:**",
            Enum.map_join(path_list, "\n", &"- #{String.trim(&1)}"),
            ""
          ]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  # Returns sub-issues of `parent_id` that are not yet :done or :cancelled.
  # Used by approve_issue to refuse premature parent completion.
  defp open_children(%Issue{id: parent_id, company_id: company_id}) do
    from(i in Issue,
      where:
        i.parent_id == ^parent_id and i.company_id == ^company_id and
          i.status not in [:done, :cancelled],
      select: %{id: i.id, identifier: i.identifier}
    )
    |> Repo.all()
  end

  defp active_child_issue_count(%Issue{id: parent_id, company_id: company_id}) do
    from(i in Issue,
      where:
        i.parent_id == ^parent_id and i.company_id == ^company_id and
          i.status not in [:done, :cancelled],
      select: count(i.id)
    )
    |> Repo.one()
  end

  defp update_workflow_issue(issue, agent, attrs) do
    attrs =
      attrs
      |> Map.put(:actor_type, "agent")
      |> Map.put(:actor_id, agent.id)

    Issues.update_issue(issue, attrs)
  end

  defp maybe_pr_quality_comment(issue, pr_quality) do
    case PullRequestContract.quality_comment(pr_quality) do
      nil -> {:ok, %{id: nil}}
      body -> system_comment(issue, body)
    end
  end

  # Idempotency guard for retried runs: the same agent re-posting the exact
  # same comment body on the same issue within the window is a replay, not a
  # new signal.
  @duplicate_comment_window_minutes 5
  defp recent_duplicate_comment(_issue, _agent, ""), do: nil

  defp recent_duplicate_comment(%Issue{} = issue, %Agent{} = agent, body) do
    since = DateTime.add(DateTime.utc_now(), -@duplicate_comment_window_minutes, :minute)

    from(c in Cympho.Comments.Comment,
      where:
        c.issue_id == ^issue.id and c.author_type == "agent" and c.author_id == ^agent.id and
          c.body == ^body and c.inserted_at >= ^since,
      select: %{id: c.id},
      limit: 1
    )
    |> Repo.one()
  end

  # Same guard for artifacts: identical title + kind from the same agent on
  # the same issue within the window is a replayed attach, not a new artifact.
  defp recent_duplicate_work_product(%Issue{} = issue, %Agent{} = agent, title, kind)
       when is_binary(title) do
    since = DateTime.add(DateTime.utc_now(), -@duplicate_comment_window_minutes, :minute)

    from(wp in Cympho.WorkProducts.IssueWorkProduct,
      where:
        wp.issue_id == ^issue.id and wp.created_by_agent_id == ^agent.id and
          wp.title == ^title and wp.kind == ^kind and wp.inserted_at >= ^since,
      select: %{id: wp.id},
      limit: 1
    )
    |> Repo.one()
  end

  defp recent_duplicate_work_product(_issue, _agent, _title, _kind), do: nil

  defp maybe_agent_comment(_issue, _agent, nil), do: {:ok, %{id: nil}}
  defp maybe_agent_comment(_issue, _agent, ""), do: {:ok, %{id: nil}}

  defp maybe_agent_comment(issue, agent, body) when is_binary(body) do
    if String.trim(body) == "" do
      {:ok, %{id: nil}}
    else
      do_agent_comment(issue, agent, String.trim(body))
    end
  end

  defp maybe_agent_comment(issue, agent, body) do
    do_agent_comment(issue, agent, to_string(body))
  end

  # A preceding comment action is the owner-facing receipt for this batch.
  # Adding a second terse `[delivery]` note here would make that synthetic note
  # the latest receipt and hide the complete evidence the agent just wrote.
  defp maybe_submit_review_comment(_issue, _agent, %{paired_comment?: true}, _note) do
    {:ok, %{id: nil}}
  end

  defp maybe_submit_review_comment(issue, agent, _action, note) do
    maybe_agent_comment(issue, agent, tagged_submit_review_note(note))
  end

  defp ensure_swarm_worker_completion_context(%Issue{} = issue, %Agent{} = agent) do
    issue_swarm = issue.monitor_state |> normalize_map() |> Map.get("swarm") |> normalize_map()
    agent_swarm = agent.runtime_config |> normalize_map() |> Map.get("swarm") |> normalize_map()

    cond do
      issue.origin_type != "swarm_worker" ->
        {:error, :unauthorized_swarm_worker_complete}

      issue.assignee_id != agent.id ->
        {:error, :unauthorized_swarm_worker_complete}

      issue_swarm["agent_id"] != agent.id ->
        {:error, :unauthorized_swarm_worker_complete}

      agent_swarm["parent_issue_id"] != issue.parent_id ->
        {:error, :unauthorized_swarm_worker_complete}

      not truthy?(agent_swarm["temporary"]) or not truthy?(agent_swarm["one_time"]) ->
        {:error, :unauthorized_swarm_worker_complete}

      true ->
        :ok
    end
  end

  defp tagged_submit_review_note(note) when is_binary(note), do: tagged_note("delivery", note)
  defp tagged_submit_review_note(note), do: tagged_submit_review_note(to_string(note))

  defp tagged_delivery_note(note) when is_binary(note), do: tagged_note("delivery", note)
  defp tagged_delivery_note(note), do: tagged_delivery_note(to_string(note))

  defp tagged_approval_note(%Agent{role: :ceo}, note) when is_binary(note) do
    tagged_note("owner_update", note)
  end

  defp tagged_approval_note(_agent, note) when is_binary(note) do
    tagged_note("review", note)
  end

  defp tagged_approval_note(agent, note), do: tagged_approval_note(agent, to_string(note))

  defp tagged_review_note(note) when is_binary(note), do: tagged_note("review", note)

  defp tagged_blocked_note(note) when is_binary(note), do: tagged_note("blocked", note)

  defp tagged_note(prefix, note) do
    if tagged_owner_visible_note?(note), do: note, else: "[#{prefix}] #{note}"
  end

  defp tagged_owner_visible_note?(note) do
    normalized = String.downcase(note)

    Enum.any?(
      ~w(owner_update owner update decision handoff review blocked delivery),
      fn tag ->
        compact_tag = String.replace(tag, " ", "_")

        String.contains?(normalized, "[#{tag}]") or
          String.contains?(normalized, "[#{compact_tag}]") or
          String.starts_with?(normalized, "#{tag}:") or
          String.starts_with?(normalized, "#{compact_tag}:")
      end
    )
  end

  defp do_agent_comment(issue, agent, body) do
    Comments.create_comment(%{
      body: body,
      author_type: "agent",
      author_id: agent.id,
      issue_id: issue.id
    })
  end

  defp system_comment(issue, body) do
    Comments.create_comment(%{
      body: body,
      author_type: "system",
      author_id: "00000000-0000-0000-0000-000000000000",
      issue_id: issue.id
    })
  end

  # Shared shape for all "too thin" rejection comments: lead sentence,
  # optional missing-signal list, and a repair scaffold the agent can fill in.
  defp too_thin_comment(issue, lead, signal_label, missing, scaffold) do
    missing =
      missing
      |> Enum.reject(&blank?/1)
      |> Enum.join(", ")

    missing_part =
      if missing == "" do
        ""
      else
        " Missing #{signal_label} signals: #{missing}."
      end

    system_comment(issue, "#{lead}#{missing_part}\n\nRepair scaffold:\n#{scaffold}")
  end

  defp created_issue_note(%Issue{} = created) do
    role = created.assigned_role || "unassigned"
    identifier = created.identifier || "new sub-issue"

    "Created sub-issue #{identifier} for #{human_role(role)}: #{created.title}"
  end

  defp human_role(nil), do: "the next owner"

  defp human_role(role) do
    role
    |> to_string()
    |> String.replace("_", " ")
  end

  defp log_action(issue, agent, action, result) do
    Activities.log_activity(%{
      issue_id: issue.id,
      company_id: issue.company_id,
      actor_type: "agent",
      actor_id: agent.id,
      action: "agent_action",
      metadata: %{
        action_type: action["type"],
        result: result
      }
    })

    # Record audit event for agent action
    _ =
      Instrumenter.record_agent_action(
        %{
          action_type: action["type"],
          params: Map.drop(action, ["type", :paired_comment?])
        },
        issue,
        agent.id
      )
  end
end
