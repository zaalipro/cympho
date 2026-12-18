defmodule CymphoWeb.IssueLive.Show do
  use CymphoWeb, :live_view

  import CymphoWeb.IssueLive.Show.Helpers

  alias Cympho.Activities
  alias Cympho.Agents
  alias Cympho.Comments
  alias Cympho.Costs
  alias Cympho.DeliveryBriefReadiness
  alias Cympho.Documents
  alias Cympho.Finances
  alias Cympho.HeartbeatEngine
  alias Cympho.Issues
  alias Cympho.Issues.AutoAssignment
  alias Cympho.Issues.SwarmEvents
  alias Cympho.IssueBriefReadiness
  alias Cympho.IssueReadStates
  alias Cympho.IssueThreadInteractions
  alias Cympho.Orchestrator
  alias Cympho.ReviewNudges
  alias Cympho.Runtime
  alias Cympho.WorkProducts
  alias Cympho.Issues.HumanReview
  alias CymphoWeb.IssueLive.Sheet
  alias CymphoWeb.IssueLive.Sheet.{Decision, Document, Inspector}
  alias CymphoWeb.IssueLive.Show.RunProgress
  alias CymphoWeb.IssueLive.Show.TaskState
  alias CymphoWeb.Components.Rooms
  alias CymphoWeb.Live.ReviewChanges
  alias CymphoWeb.NextStep
  alias CymphoWeb.Toast

  @timeline_filters ~w(signal comments runs artifacts all)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket) && socket.assigns[:current_company] do
      Issues.subscribe(socket.assigns.current_company.id)
      Comments.subscribe(socket.assigns.current_company.id)
      CymphoWeb.Events.subscribe_to_runs(socket.assigns.current_company.id)
      Documents.subscribe(socket.assigns.current_company.id)
      SwarmEvents.subscribe(socket.assigns.current_company.id)
    end

    # Subscribe to read state updates if user is logged in
    current_user = socket.assigns[:current_user]

    if current_user do
      IssueReadStates.subscribe(current_user.id)
    end

    case get_scoped_issue(socket, id) do
      {:ok, issue} ->
        if connected?(socket), do: Process.send_after(self(), :refresh_run_progress, 5_000)
        # Auto-mark as read for the current user
        if current_user do
          IssueReadStates.ensure_read(current_user.id, issue.id)
        end

        {runs, run_history} = load_issue_run_history(issue.id)
        interactions = IssueThreadInteractions.list_interactions(issue.id)
        work_products = WorkProducts.list_work_products(issue.id)
        child_issues = Issues.list_child_issues(issue.id)
        child_tree = Issues.list_descendants_tree(issue.id, 4)
        child_health_cards = child_issue_health_cards(child_issues)
        swarm_events = SwarmEvents.list_for_issue(issue)
        pending_wake = load_pending_wake_for_issue(issue)
        documents = Documents.list_documents(issue.id)

        {:ok,
         socket
         |> assign(
           page_title: issue.title,
           issue: issue,
           route_issue_id: issue.id,
           work_product_form: blank_work_product_form(),
           show_work_product_form: false,
           show_pr_form: false,
           agents: list_idle_agents(socket),
           all_agents: list_company_agents(socket),
           orchestrator_enabled?: Cympho.Orchestrator.Dispatcher.enabled?(),
           show_agent_panel: false,
           editing: nil,
           description_draft: nil,
           description_return_to: nil,
           assignee_search: "",
           runs: runs,
           run_history: run_history,
           run_progress: RunProgress.load(current_user.id, issue.company_id, issue.id),
           interactions: interactions,
           work_products: work_products,
           child_issues: child_issues,
           child_tree: child_tree,
           child_health_cards: child_health_cards,
           swarm_events: swarm_events,
           pending_wake: pending_wake,
           timeline_filter: "signal",
           scrolled_to_bottom: true,
           expanded_traces: %{},
           documents: documents,
           selected_document: nil,
           show_revisions: false,
           revisions: [],
           selected_revision_diff: nil,
           rollback_blocker: nil,
           gate_clean_url: nil,
           from: nil,
           review_changes: nil,
           retry_choice: nil,
           selected_interaction_id: nil,
           task_item: nil,
           task_cost: Decimal.new(0),
           task_cost_unpriced?: false,
           previous_assignee_id: nil
         )
         |> assign_comment_authors()}

      {:error, :not_found} ->
        {:ok, push_navigate(socket, to: ~p"/issues")}
    end
  end

  @impl true
  def handle_params(%{"id" => id} = params, _url, socket) do
    socket =
      socket
      |> assign(:from, CymphoWeb.UserAuth.safe_from(params["from"]))
      |> apply_action(socket.assigns.live_action, id)
      |> assign_description_return_to(params)
      |> apply_edit_param(params)
      |> apply_gate_param(params)
      |> maybe_clean_gate_url()

    {:noreply, socket}
  end

  defp apply_action(socket, :show, id) do
    case get_scoped_issue(socket, id) do
      {:ok, issue} ->
        socket
        |> assign(:page_title, issue.title)
        |> assign(:issue, issue)
        |> assign(:route_issue_id, issue.id)
        |> reconcile_run_progress()
        |> assign_child_rollup(issue.id)
        |> assign_swarm_events(issue)
        |> assign_task()

      {:error, :not_found} ->
        socket
        |> put_flash(:error, "Issue not found")
        |> push_navigate(to: ~p"/issues")
    end
  end

  defp apply_action(socket, nil, id) do
    apply_action(socket, :show, id)
  end

  defp load_issue_run_history(issue_id) do
    limit = HeartbeatEngine.issue_run_history_limit()
    runs = HeartbeatEngine.list_runs_for_issue(issue_id, limit: limit)
    total = HeartbeatEngine.count_runs_for_issue(issue_id)

    {runs,
     %{
       shown: length(runs),
       total: total,
       limit: limit,
       truncated?: total > length(runs)
     }}
  end

  defp apply_edit_param(socket, %{"edit" => "description", "repair" => "owner_brief"}) do
    draft_owner_brief_repair(socket)
  end

  defp apply_edit_param(socket, %{"repair" => "owner_brief"}) do
    draft_owner_brief_repair(socket)
  end

  defp apply_edit_param(socket, %{"edit" => "description"}) do
    socket
    |> close_other_forms(:editing)
    |> assign(editing: "description", description_draft: nil)
  end

  defp apply_edit_param(socket, _params), do: socket

  defp assign_description_return_to(socket, %{"return_to" => return_to} = params) do
    repair_description? =
      params["edit"] == "description" or params["repair"] == "owner_brief"

    assign(
      socket,
      :description_return_to,
      if(repair_description?, do: safe_return_path(return_to))
    )
  end

  defp assign_description_return_to(socket, _params),
    do: assign(socket, :description_return_to, nil)

  defp safe_return_path(return_to) when is_binary(return_to) do
    return_to
    |> URI.decode()
    |> CymphoWeb.UserAuth.safe_return_path()
  end

  defp safe_return_path(_return_to), do: nil

  defp apply_gate_param(socket, %{"gate" => gate}) when is_binary(gate) do
    case gate do
      "delivery_note" -> apply_gate_action(socket, "delivery_note", "issue-comments")
      "review_comment" -> apply_gate_action(socket, "review_comment", "issue-comments")
      "owner_update" -> apply_gate_action(socket, "owner_update", "issue-comments")
      "verification" -> apply_gate_action(socket, "verification", "issue-agent-panel")
      "work_product" -> apply_gate_action(socket, "work_product", "issue-work-product-form")
      "code_reference" -> apply_gate_action(socket, "code_reference", "issue-github-pr")
      _ -> assign(socket, :gate_clean_url, nil)
    end
  end

  defp apply_gate_param(socket, _params), do: assign(socket, :gate_clean_url, nil)

  defp apply_gate_action(socket, action, anchor) do
    socket
    |> resolve_review_gate(action)
    |> assign(:gate_clean_url, gate_clean_url(socket, anchor))
  end

  defp gate_clean_url(socket, anchor), do: "#{~p"/issues/#{socket.assigns.issue.id}"}##{anchor}"

  defp maybe_clean_gate_url(%{assigns: %{gate_clean_url: clean_url}} = socket)
       when is_binary(clean_url) and clean_url != "" do
    push_event(socket, "issue:replace_url", %{url: clean_url})
  end

  defp maybe_clean_gate_url(socket), do: socket

  defp reopen_for_relaunch(%{status: status} = issue) when status in [:blocked, "blocked"] do
    Issues.update_issue(issue, %{status: :todo})
  end

  defp reopen_for_relaunch(issue), do: {:ok, issue}

  defp notify_dispatcher_if_enabled(%{assigns: %{orchestrator_enabled?: true}}) do
    _ = Cympho.Orchestrator.Dispatcher.poll_now()
    true
  end

  defp notify_dispatcher_if_enabled(_socket), do: false

  defp dispatch_focus_flash(:prioritize, true),
    do: "Issue prioritized and dispatcher notified."

  defp dispatch_focus_flash(:prioritize, false),
    do:
      "Issue prioritized for next dispatch. Copy the focused command from the digest or sidebar and start runtime."

  defp dispatch_focus_flash(:relaunch, true),
    do: "Issue reopened and dispatcher notified for focused relaunch."

  defp dispatch_focus_flash(:relaunch, false),
    do:
      "Issue queued for focused relaunch. Copy the focused command from this issue page and start runtime."

  defp owner_revision_flash(true),
    do: "Owner revision requested and dispatcher notified for focused CEO relaunch."

  defp owner_revision_flash(false),
    do:
      "Owner revision requested and focused CEO relaunch queued. Start runtime from Operations to continue."

  defp issue_pause_flash(%{} = result) do
    sessions = Map.get(result, :orchestrators_stopped, 0)
    runs = Map.get(result, :runs_cancelled, 0)
    released = Map.get(result, :issues_released, 0)

    "Issue paused. Stopped #{count_phrase(sessions, "harness session")}, cancelled #{count_phrase(runs, "run")}, and released #{count_phrase(released, "checkout")}."
  end

  defp issue_pause_flash(_result), do: "Issue paused."

  defp issue_resume_flash({:ok, _wake_result}, true),
    do: "Issue resumed and dispatcher notified."

  defp issue_resume_flash({:ok, _wake_result}, false),
    do: "Issue resumed. Start runtime from Operations or use the focused command to continue."

  defp issue_resume_flash({:error, :issue_runtime_paused}, _notified?),
    do: "Issue resumed, but the wake queue still sees it paused. Refresh and try again."

  defp issue_resume_flash({:error, _reason}, true),
    do: "Issue resumed and dispatcher notified."

  defp issue_resume_flash({:error, _reason}, false),
    do: "Issue resumed. No wake was queued because the issue has no active assignee."

  defp count_phrase(1, label), do: "1 #{label}"
  defp count_phrase(count, label), do: "#{count} #{label}s"

  @impl true
  def handle_event("add_comment", %{"comment" => comment_params}, socket) do
    # Authorship and the target issue are server-derived; the client only
    # supplies the body.
    comment_params =
      comment_params
      |> Map.take(["body"])
      |> Map.merge(default_comment_params(socket))
      |> Map.put("issue_id", socket.assigns.issue.id)

    # The composer hook clears its field and draft on `composer:sent` (§S6); a
    # failure leaves the text where it is.
    case Comments.create_comment(comment_params) do
      {:ok, _comment} ->
        {:noreply, push_event(socket, "composer:sent", %{scope: composer_scope(socket)})}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Failed to post the update.")}
    end
  end

  # R-A56: show another pending request in the decision card ("" goes back to
  # the card the task's state picks).
  @impl true
  def handle_event("select_request", %{"id" => ""}, socket) do
    {:noreply, assign(socket, :selected_interaction_id, nil)}
  end

  def handle_event("select_request", %{"id" => id}, socket) do
    case scoped_interaction(socket, id) do
      {:ok, %{status: :pending} = interaction} ->
        {:noreply, assign(socket, :selected_interaction_id, interaction.id)}

      _ ->
        {:noreply, put_flash(socket, :error, "Request not found")}
    end
  end

  @impl true
  def handle_event("use_comment_template", %{"template" => key}, socket) do
    {:noreply, apply_comment_template(socket, key)}
  end

  @impl true
  def handle_event("resolve_review_gate", %{"action" => action}, socket) do
    {:noreply, resolve_review_gate(socket, action)}
  end

  @impl true
  def handle_event("queue_review_nudge", %{"key" => key}, socket) do
    gate_resolution = review_gate_resolution(socket.assigns)

    case ReviewNudges.execute(socket.assigns.issue, key,
           blockers: gate_resolution.blockers,
           agents: socket.assigns.all_agents,
           child_issues: socket.assigns.child_issues,
           actor: socket.assigns[:current_user]
         ) do
      {:ok, %{already_queued?: true} = nudge} ->
        {:noreply,
         socket
         |> refresh_issue_assigns()
         |> put_flash(:info, "Auto-nudge is already queued for #{nudge.agent_name}.")}

      {:ok, nudge} ->
        {:noreply,
         socket
         |> refresh_issue_assigns()
         |> put_flash(:info, "Auto-nudge queued for #{nudge.agent_name}.")}

      {:error, :no_target_agent} ->
        {:noreply, put_flash(socket, :error, "No matching agent is available for that nudge.")}

      {:error, :nudge_not_found} ->
        {:noreply, put_flash(socket, :error, "That review nudge is no longer active.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to queue nudge: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("queue_contract_nudge", %{"contract" => contract_key}, socket) do
    case ReviewNudges.execute_contract_gap(socket.assigns.issue, contract_key,
           agents: socket.assigns.all_agents,
           runs: socket.assigns.runs,
           work_products: socket.assigns.work_products,
           child_issues: socket.assigns.child_issues,
           actor: socket.assigns[:current_user]
         ) do
      {:ok, %{already_queued?: true} = nudge} ->
        {:noreply,
         socket
         |> refresh_issue_assigns()
         |> put_flash(:info, "Contract nudge is already queued for #{nudge.agent_name}.")}

      {:ok, nudge} ->
        {:noreply,
         socket
         |> refresh_issue_assigns()
         |> put_flash(:info, "Contract nudge queued for #{nudge.agent_name}.")}

      {:error, :no_target_agent} ->
        {:noreply, put_flash(socket, :error, "No matching agent is available for that contract.")}

      {:error, :nudge_not_found} ->
        {:noreply, put_flash(socket, :error, "That prompt contract gap is no longer active.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Failed to queue contract nudge: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("validate_work_product", %{"work_product" => work_product_params}, socket) do
    changeset =
      socket
      |> work_product_attrs(work_product_params)
      |> work_product_changeset()
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :work_product_form, to_work_product_form(changeset))}
  end

  @impl true
  def handle_event("attach_work_product", %{"work_product" => work_product_params}, socket) do
    attrs = work_product_attrs(socket, work_product_params)

    case WorkProducts.create_work_product(attrs) do
      {:ok, _work_product} ->
        {:noreply,
         socket
         |> refresh_records()
         |> assign(:timeline_filter, "artifacts")
         |> assign(:show_work_product_form, false)
         |> assign(:work_product_form, blank_work_product_form())
         |> put_flash(:info, "Work product attached.")}

      {:error, changeset} ->
        {:noreply,
         assign(socket,
           show_work_product_form: true,
           work_product_form: to_work_product_form(changeset)
         )}
    end
  end

  @impl true
  def handle_event("cancel_work_product", _params, socket) do
    {:noreply,
     assign(socket,
       show_work_product_form: false,
       work_product_form: blank_work_product_form()
     )}
  end

  # A link, or a number ("#42" or "42", R-A43) saved as the PR number.
  def handle_event("set_github_pr_url", %{"url" => raw_url}, socket) do
    url = raw_url |> to_string() |> String.trim()

    cond do
      url == "" ->
        {:noreply, put_flash(socket, :error, "Enter a pull request URL.")}

      Regex.match?(~r/^#?[1-9]\d*$/, url) ->
        {:noreply, save_pr_number(socket, url)}

      true ->
        {:noreply, save_pr_url(socket, url)}
    end
  end

  def handle_event("cancel_pr_form", _params, socket) do
    {:noreply, assign(socket, :show_pr_form, false)}
  end

  @impl true
  def handle_event("delete_comment", %{"id" => id}, socket) do
    case scoped_comment(socket, id) do
      {:ok, comment} ->
        _ = Comments.delete_comment(comment)
        {:noreply, socket}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Comment not found")}
    end
  end

  @impl true
  def handle_event("set_timeline_filter", %{"filter" => filter}, socket)
      when filter in @timeline_filters do
    {:noreply, assign(socket, :timeline_filter, filter)}
  end

  def handle_event("set_timeline_filter", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("combobox_status", %{"selected" => status}, socket) when is_binary(status) do
    handle_event("update_status", %{"status" => status}, socket)
  end

  def handle_event("combobox_status", _, socket), do: {:noreply, socket}

  def handle_event("combobox_priority", %{"selected" => priority}, socket)
      when is_binary(priority) do
    handle_event("update_priority", %{"priority" => priority}, socket)
  end

  def handle_event("combobox_priority", _, socket), do: {:noreply, socket}

  def handle_event("combobox_work_mode", %{"selected" => work_mode}, socket)
      when is_binary(work_mode) do
    handle_event("update_work_mode", %{"work_mode" => work_mode}, socket)
  end

  def handle_event("combobox_work_mode", _, socket), do: {:noreply, socket}

  def handle_event("combobox_assignee", %{"selected" => nil}, socket) do
    handle_event("unassign_issue", %{}, socket)
  end

  def handle_event("combobox_assignee", %{"selected" => agent_id}, socket)
      when is_binary(agent_id) do
    handle_event("assign_issue", %{"agent_id" => agent_id}, socket)
  end

  @impl true
  def handle_event("update_status", %{"status" => status}, socket) do
    status_atoms = %{
      "backlog" => :backlog,
      "todo" => :todo,
      "in_progress" => :in_progress,
      "in_review" => :in_review,
      "done" => :done,
      "blocked" => :blocked,
      "cancelled" => :cancelled
    }

    case Map.fetch(status_atoms, status) do
      {:ok, status_atom} ->
        update_status_with_review_gates(socket, status_atom)

      :error ->
        {:noreply, put_flash(socket, :error, "Invalid status")}
    end
  end

  @impl true
  def handle_event("update_priority", %{"priority" => priority}, socket) do
    priority_atom = try_string_to_priority(priority)

    case priority_atom do
      nil ->
        {:noreply, put_flash(socket, :error, "Invalid priority")}

      atom ->
        case Issues.update_issue(socket.assigns.issue, %{priority: atom}) do
          {:ok, issue} ->
            {:noreply,
             socket
             |> assign(issue: issue)
             |> assign_task()
             |> Toast.success("Priority saved.")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Failed to update priority")}
        end
    end
  end

  @impl true
  def handle_event("update_work_mode", %{"work_mode" => work_mode}, socket) do
    case Issues.set_work_mode(socket.assigns.issue, work_mode) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(issue: issue)
         |> assign_task()
         |> Toast.success("Work mode saved.")}

      {:error, :invalid_work_mode} ->
        {:noreply, put_flash(socket, :error, "Choose a valid work mode")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update work mode")}
    end
  end

  @impl true
  def handle_event("start_editing", %{"field" => field}, socket) do
    {:noreply,
     socket
     |> close_other_forms(:editing)
     |> assign(editing: field, description_draft: nil, description_return_to: nil)}
  end

  @impl true
  def handle_event("cancel_editing", _params, socket) do
    {:noreply, assign(socket, editing: nil, description_draft: nil, description_return_to: nil)}
  end

  @impl true
  def handle_event("draft_owner_brief_repair", _params, socket) do
    {:noreply, draft_owner_brief_repair(socket, flash?: true)}
  end

  @impl true
  def handle_event("draft_delivery_brief_repair", _params, socket) do
    case DeliveryBriefReadiness.evaluate(socket.assigns.issue) do
      %{status: status, repair_scaffold: scaffold} when status in [:thin, :draft] ->
        {:noreply,
         socket
         |> close_other_forms(:editing)
         |> assign(editing: "description", description_draft: scaffold)
         |> put_flash(:info, "Template loaded into the description editor.")}

      _readiness ->
        {:noreply, put_flash(socket, :info, "Delivery brief is already ready for dispatch.")}
    end
  end

  @impl true
  def handle_event("save_title", %{"title" => title}, socket) do
    case Issues.update_issue(socket.assigns.issue, %{title: title}) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(issue: issue, editing: nil, description_draft: nil)
         |> assign_task()
         |> Toast.success("Title saved.")}

      {:error, _} ->
        message =
          if String.trim(title) == "" do
            "Title cannot be empty"
          else
            "Failed to update title"
          end

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("save_description", %{"description" => description}, socket) do
    return_to = socket.assigns[:description_return_to]

    case Issues.update_issue(socket.assigns.issue, %{description: description}) do
      {:ok, issue} ->
        socket =
          socket
          |> assign(
            issue: issue,
            editing: nil,
            description_draft: nil,
            description_return_to: nil
          )
          |> assign_task()

        socket = Toast.success(socket, "Description saved.")

        if return_to do
          {:noreply, push_navigate(socket, to: return_to)}
        else
          {:noreply, socket}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to update description")}
    end
  end

  @impl true
  def handle_event("update_github_pr_number", %{"github_pr_number" => raw}, socket) do
    {:noreply, save_pr_number(socket, raw)}
  end

  @impl true
  def handle_event("check_github_pr_quality", _params, socket) do
    {:noreply, audit_issue_pr_quality(socket, socket.assigns.issue)}
  end

  @impl true
  def handle_event("clear_github_pr_number", _params, socket) do
    attrs = %{
      github_pr_number: nil,
      github_pr_url: nil,
      monitor_state: Issues.clear_pr_quality_monitor_state(socket.assigns.issue.monitor_state)
    }

    case Issues.update_issue(socket.assigns.issue, attrs) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(issue: %{issue | project: socket.assigns.issue.project})
         |> assign_task()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to clear PR")}
    end
  end

  @impl true
  def handle_event("search_assignee", %{"q" => q}, socket) do
    {:noreply, assign(socket, assignee_search: q)}
  end

  def handle_event("search_assignee", %{"value" => q}, socket) do
    {:noreply, assign(socket, assignee_search: q)}
  end

  @impl true
  def handle_event("assign_issue", %{"agent_id" => agent_id}, socket) do
    with {:ok, _agent} <- get_scoped_agent(socket, agent_id),
         {:ok, issue} <- Issues.update_issue(socket.assigns.issue, %{assignee_id: agent_id}) do
      {:noreply,
       socket
       |> assign(issue: issue, assignee_search: "")
       |> assign_task()
       |> Toast.success("Owner saved.")}
    else
      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Agent not found")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to assign issue")}
    end
  end

  @impl true
  def handle_event("unassign_issue", _params, socket) do
    case Issues.update_issue(socket.assigns.issue, %{assignee_id: nil}) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(issue: issue)
         |> assign_task()
         |> Toast.success("Owner removed.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to unassign issue")}
    end
  end

  # Closing the server-opened Start picker (R-A58). Idempotent: a second close
  # (a quick double Escape) must not reopen it on the server while the browser
  # keeps it hidden.
  @impl true
  def handle_event("toggle_agent_panel", _, socket) do
    {:noreply, assign(socket, :show_agent_panel, false)}
  end

  @impl true
  def handle_event("prioritize_dispatch", _params, socket) do
    case Issues.prioritize_for_dispatch(socket.assigns.issue,
           actor: socket.assigns[:current_user]
         ) do
      {:ok, issue} ->
        dispatcher_notified? = notify_dispatcher_if_enabled(socket)

        {:noreply,
         socket
         |> assign(:issue, %{issue | project: socket.assigns.issue.project})
         |> assign_task()
         |> put_flash(:info, dispatch_focus_flash(:prioritize, dispatcher_notified?))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to prioritize issue")}
    end
  end

  @impl true
  def handle_event("clear_dispatch_focus", _params, socket) do
    case Issues.clear_dispatch_focus(socket.assigns.issue) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(:issue, %{issue | project: socket.assigns.issue.project})
         |> assign_task()
         |> put_flash(:info, "Dispatch focus cleared.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to clear dispatch focus")}
    end
  end

  @impl true
  def handle_event("clear_child_dispatch_focus", %{"issue-id" => issue_id}, socket) do
    with true <- child_issue_id?(socket, issue_id),
         {:ok, child_issue} <- get_scoped_issue(socket, issue_id),
         {:ok, _child_issue} <- Issues.clear_dispatch_focus(child_issue) do
      {:noreply,
       socket
       |> refresh_children()
       |> put_flash(:info, "Dispatch focus cleared for child issue.")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Failed to clear child dispatch focus")}
    end
  end

  @impl true
  def handle_event("accept_owner_verification", _params, socket) do
    case Issues.accept_owner_verification(socket.assigns.issue,
           actor: socket.assigns[:current_user]
         ) do
      {:ok, issue} ->
        {:noreply,
         socket
         |> assign(:issue, issue)
         |> assign_child_rollup(issue.id)
         |> refresh_records()
         |> put_flash(:info, "Owner verification accepted and issue closed.")}

      {:error, :blocked_by_active_issues} ->
        {:noreply, put_flash(socket, :error, "Issue is blocked by active issues")}

      {:error, :not_owner_verification} ->
        {:noreply, put_flash(socket, :error, "Issue is not waiting on owner verification.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to accept owner verification.")}
    end
  end

  @impl true
  def handle_event("request_owner_revision", _params, socket) do
    case Issues.request_owner_verification_revision(socket.assigns.issue,
           actor: socket.assigns[:current_user]
         ) do
      {:ok, issue} ->
        dispatcher_notified? = notify_dispatcher_if_enabled(socket)

        {:noreply,
         socket
         |> assign(:issue, issue)
         |> assign_child_rollup(issue.id)
         |> refresh_records()
         |> put_flash(:info, owner_revision_flash(dispatcher_notified?))}

      {:error, :blocked_by_active_issues} ->
        {:noreply, put_flash(socket, :error, "Issue is blocked by active issues")}

      {:error, :not_owner_verification} ->
        {:noreply, put_flash(socket, :error, "Issue is not waiting on owner verification.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to request CEO revision.")}
    end
  end

  @impl true
  def handle_event("prepare_relaunch", _params, socket) do
    with {:ok, issue} <- reopen_for_relaunch(socket.assigns.issue),
         {:ok, issue} <-
           Issues.prioritize_for_dispatch(issue, actor: socket.assigns[:current_user]) do
      dispatcher_notified? = notify_dispatcher_if_enabled(socket)

      {:noreply,
       socket
       |> assign(:issue, %{issue | project: socket.assigns.issue.project})
       |> assign_task()
       |> put_flash(:info, dispatch_focus_flash(:relaunch, dispatcher_notified?))}
    else
      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to queue focused relaunch")}
    end
  end

  @impl true
  def handle_event("spawn_agent", %{"agent_id" => agent_id}, socket) do
    issue = socket.assigns.issue

    if socket.assigns.orchestrator_enabled? do
      with {:ok, agent} <- get_scoped_agent(socket, agent_id),
           :ok <- Runtime.pricing_refusal(issue, agent),
           {:ok, checked_out} <- Issues.checkout_issue(issue, agent_id),
           {:ok, _pid} <- Orchestrator.start_and_run(checked_out, agent_id),
           {:ok, _updated_agent} <- Agents.update_agent(agent, %{status: :running}) do
        {:noreply,
         socket
         |> put_flash(:info, "Agent started successfully")
         |> assign(:issue, checked_out)
         |> assign(:show_agent_panel, false)
         |> assign(:agents, list_idle_agents(socket))
         |> assign_task()}
      else
        {:error, {:budget_unpriceable_runtime, info}} ->
          {:noreply, put_flash(socket, :error, Finances.unpriceable_runtime_message(info))}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to spawn agent: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Agent execution is disabled in this runtime")}
    end
  end

  @impl true
  def handle_event("release_issue", _params, socket) do
    case Issues.release_issue(socket.assigns.issue) do
      {:ok, issue} ->
        {:noreply, socket |> assign(issue: issue) |> assign_task()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to release issue: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("pause_issue_runtime", _params, socket) do
    issue = socket.assigns.issue

    with {:ok, paused_issue} <-
           Issues.pause_issue_runtime(issue,
             actor: socket.assigns[:current_user],
             reason: "Paused from issue page"
           ),
         {:ok, runtime_result} <-
           Cympho.Orchestrator.Dispatcher.stop_issue(paused_issue.id, :operator_issue_pause) do
      record_issue_runtime_audit(socket, paused_issue, "issue_runtime_paused", runtime_result)

      {:noreply,
       socket
       |> refresh_issue_runtime_assigns(paused_issue.id)
       |> put_flash(:info, issue_pause_flash(runtime_result))}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to pause issue: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("resume_issue_runtime", _params, socket) do
    case Issues.resume_issue_runtime(socket.assigns.issue, actor: socket.assigns[:current_user]) do
      {:ok, issue} ->
        record_issue_runtime_audit(socket, issue, "issue_runtime_resumed", %{})

        wake_result =
          Cympho.Orchestrator.Dispatcher.enqueue_wake(issue.id, "issue_resumed", %{
            "source" => "issue_page"
          })

        dispatcher_notified? = notify_dispatcher_if_enabled(socket)

        {:noreply,
         socket
         |> refresh_issue_runtime_assigns(issue.id)
         |> put_flash(:info, issue_resume_flash(wake_result, dispatcher_notified?))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to resume issue: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("resolve_interaction", %{"id" => id, "status" => status}, socket) do
    current_user = socket.assigns[:current_user]
    user_id = if current_user, do: to_string(current_user.id), else: nil

    with {:ok, interaction} <- scoped_interaction(socket, id),
         {:ok, _updated} <-
           IssueThreadInteractions.resolve_interaction(interaction, %{
             "status" => String.to_existing_atom(status),
             "resolved_by_user_id" => user_id
           }) do
      {:noreply, socket |> assign(:selected_interaction_id, nil) |> refresh_interaction_thread()}
    else
      {:error, :stale_target_revision} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This plan changed after the confirmation was requested. Review the latest revision before confirming it."
         )}

      {:error, :invalid_transition} ->
        {:noreply, put_flash(socket, :error, "Invalid state transition")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Interaction not found")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to resolve interaction")}
    end
  end

  # The decision card's answers (`answers[i][response | own_response | q]`, one
  # step per question) and the Home/Inbox Next step's single answer arrive here.
  @impl true
  def handle_event("respond_questions", params, socket) do
    current_user = socket.assigns[:current_user]
    user_id = if current_user, do: to_string(current_user.id), else: nil

    with {:ok, id, response} <- NextStep.answer_from_params(params),
         {:ok, interaction} <- scoped_interaction(socket, id),
         {:ok, _updated} <-
           IssueThreadInteractions.resolve_interaction(interaction, %{
             "status" => :responded,
             "resolved_by_user_id" => user_id,
             "response" => response
           }) do
      # Response is posted as a comment; reload the issue so the thread shows it.
      {:noreply,
       socket
       |> assign(:selected_interaction_id, nil)
       |> refresh_interaction_thread()
       |> put_flash(:info, "Answer sent.")}
    else
      {:error, :empty} ->
        {:noreply, put_flash(socket, :error, "Choose an answer or write your own.")}

      {:error, :invalid_transition} ->
        {:noreply, put_flash(socket, :error, "Invalid state transition")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Interaction not found")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to respond")}
    end
  end

  # Review decided on the task itself (the Next step's Accept & close / Request changes).
  @impl true
  def handle_event("approve_review", %{"id" => id}, socket) do
    issue = socket.assigns.issue

    with true <- id == issue.id,
         {:ok, _updated} <- ReviewChanges.decide(socket, issue, :approve) do
      {:noreply,
       socket
       |> refresh_issue_runtime_assigns(issue.id)
       |> put_flash(:info, "#{issue.identifier} is marked Done.")}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, HumanReview.error_message(reason))}
      _ -> {:noreply, put_flash(socket, :error, HumanReview.error_message(:not_found))}
    end
  end

  def handle_event("request_changes", %{"id" => id}, socket) do
    if id == socket.assigns.issue.id do
      {:noreply, socket} = ReviewChanges.open(socket, id)

      if socket.assigns.review_changes,
        do: {:noreply, close_other_forms(socket, :review_changes)},
        else: {:noreply, socket}
    else
      {:noreply, put_flash(socket, :error, HumanReview.error_message(:not_found))}
    end
  end

  def handle_event("cancel_review_changes", _params, socket) do
    {:noreply, assign(socket, :review_changes, nil)}
  end

  def handle_event("submit_review_changes", params, socket) do
    issue = socket.assigns.issue

    ReviewChanges.submit(
      socket,
      params,
      &refresh_issue_runtime_assigns(&1, issue.id),
      "#{issue.identifier} went back to To do with your note."
    )
  end

  # A blocked task's retry: give it to a chosen agent of this company who is not
  # paused, reopen it to To do and prioritise it, as `prepare_relaunch` does.
  def handle_event("pick_retry_agent", %{"agent_id" => agent_id}, socket) do
    {:noreply, assign(socket, :retry_choice, agent_id)}
  end

  def handle_event("pick_retry_agent", _params, socket), do: {:noreply, socket}

  def handle_event("assign_and_retry", %{"agent_id" => agent_id}, socket) do
    issue = socket.assigns.issue

    with {:ok, agent} <- get_scoped_agent(socket, agent_id),
         :ok <- retryable(issue, agent),
         {:ok, issue} <- Issues.update_issue(issue, retry_attrs(issue, agent)),
         {:ok, issue} <-
           Issues.prioritize_for_dispatch(issue, actor: socket.assigns[:current_user]) do
      _ = notify_dispatcher_if_enabled(socket)

      {:noreply,
       socket
       |> assign(:retry_choice, nil)
       |> refresh_issue_runtime_assigns(issue.id)
       |> put_flash(:info, "#{issue.identifier} goes to #{agent.name}.")}
    else
      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Agent not found")}

      {:error, {:paused, name}} ->
        {:noreply, put_flash(socket, :error, "#{name} is paused. Choose someone else.")}

      {:error, :closed} ->
        {:noreply, put_flash(socket, :error, "This task is closed. Reopen it first.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to assign and retry")}
    end
  end

  def handle_event("assign_and_retry", _params, socket) do
    {:noreply, put_flash(socket, :error, "Choose who should retry it.")}
  end

  @impl true
  def handle_event("toggle_trace", %{"id" => id}, socket) do
    expanded_traces = socket.assigns.expanded_traces
    new_state = Map.put(expanded_traces, id, !Map.get(expanded_traces, id, false))
    {:noreply, assign(socket, :expanded_traces, new_state)}
  end

  @impl true
  def handle_event("show_document_revisions", %{"document_key" => key}, socket) do
    case Documents.get_document_by_key(socket.assigns.issue.id, key) do
      {:ok, document} ->
        revisions = Documents.list_revisions(document.id)

        # Check for plan approval binding blocker
        blocker = check_plan_approval_blocker(key, socket.assigns.issue)

        {:noreply,
         assign(socket,
           selected_document: document,
           show_revisions: true,
           revisions: revisions,
           selected_revision_diff: nil,
           rollback_blocker: blocker
         )}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Document not found")}
    end
  end

  @impl true
  def handle_event("hide_revisions", _, socket) do
    {:noreply,
     assign(socket,
       selected_document: nil,
       show_revisions: false,
       revisions: [],
       selected_revision_diff: nil,
       rollback_blocker: nil
     )}
  end

  @impl true
  def handle_event("show_revision_diff", %{"revision_id" => revision_id}, socket) do
    revisions = socket.assigns.revisions

    latest_revision =
      case revisions do
        [first | _] -> first
        [] -> nil
      end

    if latest_revision do
      document = socket.assigns.selected_document

      case Documents.get_document_diff(document.id, revision_id, latest_revision.id) do
        {:ok, diff_result} ->
          {:noreply, assign(socket, :selected_revision_diff, diff_result)}

        {:error, :not_found} ->
          {:noreply, put_flash(socket, :error, "Revision not found")}
      end
    else
      {:noreply, put_flash(socket, :error, "No revisions to compare")}
    end
  end

  @impl true
  def handle_event("hide_revision_diff", _, socket) do
    {:noreply, assign(socket, :selected_revision_diff, nil)}
  end

  @impl true
  def handle_event("restore_revision", %{"revision_id" => revision_id}, socket) do
    if socket.assigns.rollback_blocker do
      {:noreply, put_flash(socket, :error, socket.assigns.rollback_blocker)}
    else
      document = socket.assigns.selected_document

      case Documents.rollback_to_revision(document, revision_id) do
        {:ok, _restored} ->
          # Reload documents and revisions
          documents = Documents.list_documents(socket.assigns.issue.id)
          revisions = Documents.list_revisions(document.id)

          {:noreply,
           socket
           |> put_flash(:info, "Document restored successfully")
           |> assign(
             documents: documents,
             revisions: revisions,
             selected_revision_diff: nil
           )}

        {:error, :pending_approvals} ->
          {:noreply, put_flash(socket, :error, "Cannot restore: issue has pending approvals")}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, "Failed to restore revision")}
      end
    end
  end

  @impl true
  def handle_info(
        %Phoenix.Socket.Broadcast{
          event: "issue_update",
          payload: %{event_type: :issue_deleted, resource_id: issue_id}
        },
        socket
      ) do
    cond do
      socket.assigns.issue.id == issue_id ->
        {:noreply, push_navigate(socket, to: ~p"/issues")}

      child_issue_id?(socket, issue_id) ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info(
        %Phoenix.Socket.Broadcast{event: "issue_update", payload: %{resource_id: issue_id}},
        socket
      ) do
    case get_scoped_issue(socket, issue_id) do
      # The {:issue_updated, issue} sent with this event decides the notice.
      {:ok, issue} -> apply_issue_update(socket, issue, false)
      {:error, _} -> {:noreply, socket}
    end
  end

  def handle_info({:issue_updated, updated_issue}, socket) do
    apply_issue_update(socket, updated_issue, others_update?(socket, updated_issue))
  end

  def handle_info({:issue_deleted, _deleted_id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/issues")}
  end

  def handle_info({:comment_created, updated_issue}, socket) do
    cond do
      socket.assigns.issue.id == updated_issue.id ->
        case get_scoped_issue(socket, updated_issue.id) do
          {:ok, issue} ->
            news? = others_update?(socket, updated_issue)

            socket =
              socket
              |> assign(:issue, issue)
              |> toast_if(news?, %{
                message: "New comment added",
                type: "info",
                key: "comment_#{issue.id}_created"
              })

            {:noreply, refresh_records(socket)}

          {:error, _} ->
            {:noreply, socket}
        end

      updated_issue.parent_id == socket.assigns.issue.id ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info({:comment_updated, updated_issue}, socket) do
    cond do
      socket.assigns.issue.id == updated_issue.id ->
        case get_scoped_issue(socket, updated_issue.id) do
          {:ok, issue} ->
            socket = assign(socket, :issue, issue)
            {:noreply, refresh_records(socket)}

          {:error, _} ->
            {:noreply, socket}
        end

      updated_issue.parent_id == socket.assigns.issue.id ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info({:comment_deleted, updated_issue}, socket) do
    cond do
      socket.assigns.issue.id == updated_issue.id ->
        case get_scoped_issue(socket, updated_issue.id) do
          {:ok, issue} ->
            socket = assign(socket, :issue, issue)
            {:noreply, refresh_records(socket)}

          {:error, _} ->
            {:noreply, socket}
        end

      updated_issue.parent_id == socket.assigns.issue.id ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info({:issue_read_state_updated, _issue_id}, socket) do
    # Refresh the issue to update unread indicators
    case get_scoped_issue(socket, socket.assigns.issue.id) do
      {:ok, issue} ->
        {:noreply, assign(socket, :issue, issue)}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_info({:new_comment_on_read_issue, _issue_id, _comment_id}, socket) do
    case get_scoped_issue(socket, socket.assigns.issue.id) do
      {:ok, issue} ->
        {:noreply, assign(socket, :issue, issue)}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_info({:interaction_created, interaction}, socket) do
    {:noreply, refresh_interactions(socket, interaction.issue_id)}
  end

  def handle_info({:interaction_updated, interaction}, socket) do
    {:noreply, refresh_interactions(socket, interaction.issue_id)}
  end

  def handle_info({:work_product_created, work_product}, socket) do
    {:noreply, refresh_work_products(socket, work_product.issue_id)}
  end

  def handle_info({:work_product_updated, work_product}, socket) do
    {:noreply, refresh_work_products(socket, work_product.issue_id)}
  end

  def handle_info({:work_product_deleted, issue_id}, socket) do
    {:noreply, refresh_work_products(socket, issue_id)}
  end

  # Step traces live on the Step log page now (R-A49, R-A66).
  def handle_info({:tool_call_trace_created, _trace}, socket), do: {:noreply, socket}

  def handle_info({:session_started, session_id}, socket) do
    {:noreply, assign(socket, :agent_session_id, session_id)}
  end

  def handle_info({:turn_completed, _session_id, _result}, socket) do
    {:noreply, socket}
  end

  def handle_info({:turn_ended_with_error, _session_id, _reason}, socket) do
    {:noreply, put_flash(socket, :error, "Agent run failed")}
  end

  def handle_info(
        %Phoenix.Socket.Broadcast{event: "run_progress", payload: payload, topic: topic},
        socket
      ) do
    if topic == "company:#{socket.assigns.current_company.id}:runs" and
         scoped_run_event?(socket, payload) and CymphoWeb.Events.valid_progress_counters?(payload) do
      socket = reconcile_run_progress(socket)
      progress = RunProgress.accept(socket.assigns.run_progress, payload)
      {:noreply, assign(socket, :run_progress, progress)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:refresh_run_progress, socket) do
    Process.send_after(self(), :refresh_run_progress, 5_000)
    {:noreply, reconcile_run_progress(socket)}
  end

  def handle_info(
        %Phoenix.Socket.Broadcast{event: "run_status", payload: payload, topic: topic},
        socket
      )
      when is_map(payload) and not is_struct(payload) do
    issue_id = socket.assigns.issue.id

    cond do
      topic != "company:#{socket.assigns.current_company.id}:runs" ->
        {:noreply, socket}

      scoped_run_event?(socket, payload) and is_binary(payload[:resource_id]) ->
        socket = reconcile_run_progress(socket)
        progress = socket.assigns.run_progress

        if progress && progress.run_id == payload[:resource_id] do
          {message, type} =
            case progress.status do
              "running" -> {"Run started", "info"}
              "completed" -> {"Run completed successfully", "success"}
              "failed" -> {"Run failed", "error"}
              "cancelled" -> {"Run cancelled", "warning"}
              _ -> {"Run status updated", "info"}
            end

          {runs, run_history} = load_issue_run_history(issue_id)

          socket =
            socket
            |> assign(runs: runs, run_history: run_history)
            |> push_event("toast", %{
              message: message,
              type: type,
              key: "run_#{issue_id}_#{progress.status}"
            })

          {:noreply, refresh_records(socket)}
        else
          {:noreply, socket}
        end

      payload[:company_id] == socket.assigns.current_company.id and
          child_issue_id?(socket, payload[:issue_id]) ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: event}, socket)
      when event in ["run_status", "run_progress"], do: {:noreply, socket}

  def handle_info({:swarm_event_created, event}, socket) do
    if event.parent_issue_id == SwarmEvents.parent_issue_id(socket.assigns.issue) do
      {:noreply, refresh_swarm_panel(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:document_updated, updated_document}, socket) do
    if updated_document.issue_id == socket.assigns.issue.id do
      socket = refresh_documents(socket)

      if socket.assigns.selected_document &&
           socket.assigns.selected_document.id == updated_document.id do
        {:noreply,
         assign(socket,
           revisions: Documents.list_revisions(updated_document.id),
           selected_document: updated_document
         )}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:document_created, document}, socket) do
    if document.issue_id == socket.assigns.issue.id do
      {:noreply, refresh_documents(socket)}
    else
      {:noreply, socket}
    end
  end

  # Defensive catch-all: an unrecognized PubSub/Broadcast message must never
  # crash the live issue view. Log it so shape mismatches stay visible.
  def handle_info(_msg, socket) do
    require Logger
    Logger.warning("Unhandled message in IssueLive.Show", component: "issue_progress")
    {:noreply, socket}
  end

  defp scoped_run_event?(socket, payload) when is_map(payload) and not is_struct(payload) do
    company_id = socket.assigns.current_company.id

    is_binary(company_id) and payload[:company_id] == company_id and
      payload[:issue_id] == socket.assigns.issue.id
  end

  defp scoped_run_event?(_socket, _payload), do: false

  defp reconcile_run_progress(socket) do
    previous = socket.assigns[:run_progress]

    progress =
      RunProgress.load(
        socket.assigns.current_user.id,
        socket.assigns.current_company.id,
        socket.assigns.issue.id,
        previous
      )

    socket = assign(socket, :run_progress, progress)

    if progress &&
         (!previous || progress.run_id != previous.run_id || progress.status != previous.status) do
      {runs, run_history} = load_issue_run_history(socket.assigns.issue.id)
      socket |> assign(runs: runs, run_history: run_history) |> refresh_records()
    else
      socket
    end
  end

  defp draft_owner_brief_repair(socket, opts \\ []) do
    flash? = Keyword.get(opts, :flash?, false)

    case IssueBriefReadiness.evaluate(socket.assigns.issue) do
      %{status: status, launch_scaffold: scaffold} when status in [:thin, :draft] ->
        socket =
          socket
          |> close_other_forms(:editing)
          |> assign(editing: "description", description_draft: scaffold)

        if flash? do
          put_flash(socket, :info, "Template loaded into the description editor.")
        else
          socket
        end

      _readiness ->
        socket =
          socket
          |> close_other_forms(:editing)
          |> assign(editing: "description", description_draft: nil)

        if flash? do
          put_flash(socket, :info, "Owner brief is already ready for CEO launch.")
        else
          socket
        end
    end
  end

  defp assign_child_rollup(socket, issue_id) do
    child_issues = Issues.list_child_issues(issue_id)
    child_tree = Issues.list_descendants_tree(issue_id, 4)
    pending_wake = load_pending_wake_for_issue(socket.assigns[:issue])

    assign(socket,
      child_issues: child_issues,
      child_tree: child_tree,
      pending_wake: pending_wake,
      child_health_cards: child_issue_health_cards(child_issues)
    )
  end

  # R-A61: a child's change moves this task's facts too (gates, close blockers,
  # owner items), not only the sub-task rows.
  defp refresh_children(socket) do
    socket
    |> assign_child_rollup(socket.assigns.issue.id)
    |> assign_task()
  end

  defp refresh_interactions(socket, issue_id) do
    if socket.assigns.issue.id == issue_id do
      socket
      |> assign(:interactions, IssueThreadInteractions.list_interactions(issue_id))
      |> assign_task()
    else
      socket
    end
  end

  defp refresh_work_products(socket, issue_id) do
    cond do
      socket.assigns.issue.id == issue_id ->
        socket
        |> assign(:work_products, WorkProducts.list_work_products(issue_id))
        |> assign_task()

      child_issue_id?(socket, issue_id) ->
        refresh_children(socket)

      true ->
        socket
    end
  end

  # R-A63: a changed plan makes its pending confirmation stale.
  defp refresh_documents(socket) do
    assign(socket,
      documents: Documents.list_documents(socket.assigns.issue.id),
      stale_confirm_ids: TaskState.stale_confirm_ids(socket.assigns.interactions)
    )
  end

  defp assign_swarm_events(socket, issue \\ nil) do
    issue = issue || socket.assigns.issue
    assign(socket, :swarm_events, SwarmEvents.list_for_issue(issue))
  end

  defp refresh_swarm_panel(socket) do
    socket
    |> refresh_issue_assigns()
    |> assign_swarm_events()
  end

  defp load_pending_wake_for_issue(nil), do: nil

  defp load_pending_wake_for_issue(%{id: id}) do
    Cympho.Wakes.most_recent_pending_for_issues([id]) |> Map.get(id)
  end

  defp refresh_issue_assigns(socket) do
    case get_scoped_issue(socket, socket.assigns.issue.id) do
      {:ok, issue} ->
        socket
        |> assign(:issue, issue)
        |> assign_child_rollup(issue.id)
        |> assign_task()

      {:error, _} ->
        socket
    end
  end

  defp refresh_issue_runtime_assigns(socket, issue_id) do
    case get_scoped_issue(socket, issue_id) do
      {:ok, issue} ->
        {runs, run_history} = load_issue_run_history(issue.id)

        socket
        |> assign(:issue, issue)
        |> assign(:runs, runs)
        |> assign(:run_history, run_history)
        |> assign_child_rollup(issue.id)
        |> refresh_records()

      {:error, _} ->
        socket
    end
  end

  defp record_issue_runtime_audit(socket, issue, event_type, runtime_result) do
    with %{id: user_id} when is_binary(user_id) <- socket.assigns[:current_user],
         %{company_id: company_id, id: issue_id} when is_binary(company_id) <- issue do
      attrs = %{
        company_id: company_id,
        event_type: event_type,
        actor_type: "user",
        actor_id: user_id,
        resource_type: "issue",
        resource_id: issue_id,
        payload: issue_runtime_audit_payload(event_type, runtime_result)
      }

      case Cympho.AuditTrail.record_event(attrs) do
        {:ok, _event} ->
          :ok

        {:error, reason} ->
          require Logger
          Logger.warning("[IssueLive.Show] issue runtime audit failed: #{inspect(reason)}")
      end
    else
      _ -> :ok
    end
  end

  defp issue_runtime_audit_payload(event_type, %{} = runtime_result) do
    %{
      "action" => event_type,
      "orchestrators_stopped" => Map.get(runtime_result, :orchestrators_stopped, 0),
      "adapter_sessions_cancel_requested" =>
        Map.get(runtime_result, :adapter_sessions_cancel_requested, 0),
      "adapter_sessions_cancel_confirmed" =>
        Map.get(runtime_result, :adapter_sessions_cancel_confirmed, 0),
      "adapter_sessions_still_registered" =>
        Map.get(runtime_result, :adapter_sessions_still_registered, 0),
      "issues_released" => Map.get(runtime_result, :issues_released, 0),
      "runs_cancelled" => Map.get(runtime_result, :runs_cancelled, 0),
      "errors" => inspect(Map.get(runtime_result, :errors, []))
    }
  end

  defp issue_runtime_audit_payload(event_type, _runtime_result), do: %{"action" => event_type}

  defp child_issue_id?(socket, issue_id) when is_binary(issue_id) do
    Enum.any?(socket.assigns.child_issues || [], &(&1.id == issue_id))
  end

  defp child_issue_id?(_socket, _issue_id), do: false

  defp get_scoped_issue(socket, id) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Issues.get_company_issue(company_id, id)
      _ -> {:error, :not_found}
    end
  end

  defp apply_issue_update(socket, updated_issue, notice?) do
    cond do
      socket.assigns.issue.id == updated_issue.id ->
        case get_scoped_issue(socket, updated_issue.id) do
          {:ok, issue} ->
            {runs, run_history} = load_issue_run_history(issue.id)

            socket =
              socket
              |> assign(issue: issue, runs: runs, run_history: run_history)
              |> assign_child_rollup(issue.id)
              |> toast_if(notice?, %{
                message: "Issue updated by another user",
                type: "info",
                key: "issue_#{issue.id}_updated"
              })

            {:noreply, refresh_records(socket)}

          {:error, _} ->
            {:noreply, socket}
        end

      # R-A73: a blocking task changed; reload this one so its dependency row
      # (and the gates behind it) recompute.
      blocking_issue_id?(socket, updated_issue.id) ->
        {:noreply, refresh_issue_runtime_assigns(socket, socket.assigns.issue.id)}

      updated_issue.parent_id == socket.assigns.issue.id ->
        {:noreply, refresh_children(socket)}

      true ->
        {:noreply, socket}
    end
  end

  defp blocking_issue_id?(%{assigns: %{issue: %{blocked_by: blocked_by}}}, issue_id)
       when is_list(blocked_by),
       do: Enum.any?(blocked_by, &(&1.id == issue_id))

  defp blocking_issue_id?(_socket, _issue_id), do: false

  defp toast_if(socket, true, toast), do: push_event(socket, "toast", toast)
  defp toast_if(socket, false, _toast), do: socket

  # An {:issue_updated, issue} broadcast names the signed-in user who made the
  # change (Issues.with_actor/1), a {:comment_created, issue} one the user who
  # wrote the comment: theirs, from any tab, is no news to them.
  defp others_update?(socket, %{actor_user_id: actor}) do
    me = socket.assigns[:current_user] && to_string(socket.assigns.current_user.id)
    is_nil(actor) or actor != me
  end

  defp get_scoped_agent(socket, id) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Agents.get_company_agent(company_id, id)
      _ -> {:error, :not_found}
    end
  end

  defp scoped_comment(socket, id) do
    company_id =
      case socket.assigns[:current_company] do
        %{id: id} -> id
        _ -> nil
      end

    route_issue_id = socket.assigns[:route_issue_id] || socket.assigns.issue.id

    with true <- socket.assigns.issue.id == route_issue_id,
         {:ok, comment} <- Comments.get_company_comment(company_id, id),
         true <- comment.issue_id == route_issue_id do
      {:ok, comment}
    else
      _ -> {:error, :not_found}
    end
  end

  defp scoped_interaction(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, interaction} <- IssueThreadInteractions.get_interaction(id),
         true <- interaction.issue_id == socket.assigns.issue.id do
      {:ok, interaction}
    else
      _ -> {:error, :not_found}
    end
  end

  defp list_idle_agents(socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Agents.list_agents_by_status(:idle, company_id)
      _ -> []
    end
  end

  defp list_company_agents(socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Agents.list_agents_by_company(company_id)
      _ -> []
    end
  end

  defp save_pr_url(socket, url) do
    attrs = %{github_pr_url: url, github_pr_number: nil}

    case Issues.update_issue(socket.assigns.issue, attrs) do
      {:ok, issue} ->
        socket
        |> assign(issue: %{issue | project: socket.assigns.issue.project}, show_pr_form: false)
        |> assign_task()
        |> put_flash(:info, "PR link saved.")

      {:error, %Ecto.Changeset{} = changeset} ->
        message =
          case changeset.errors[:github_pr_url] do
            {message, _opts} -> message
            _ -> "Failed to save PR link."
          end

        put_flash(socket, :error, message)

      {:error, _} ->
        put_flash(socket, :error, "Failed to save PR link.")
    end
  end

  defp save_pr_number(socket, raw) do
    attrs = %{github_pr_number: parse_pr_number(raw), github_pr_url: nil}

    case Issues.update_issue(socket.assigns.issue, attrs) do
      {:ok, issue} ->
        socket
        |> assign(:show_pr_form, false)
        |> audit_issue_pr_quality(issue)

      {:error, _} ->
        put_flash(socket, :error, "Failed to update PR number")
    end
  end

  defp audit_issue_pr_quality(socket, issue) do
    issue = %{issue | project: loaded_project(issue, socket.assigns.issue.project)}

    case Issues.recheck_pr_quality(issue, source: "manual_button") do
      {:ok, updated, pr_quality} ->
        socket
        |> assign(issue: %{updated | project: issue.project})
        |> assign_task()
        |> put_flash(:info, pr_quality_flash(pr_quality))

      {:error, :missing_pr_url} ->
        socket
        |> assign(issue: issue)
        |> assign_task()
        |> put_flash(:info, "Set a GitHub PR before checking quality.")

      {:error, _} ->
        socket
        |> assign(issue: issue)
        |> assign_task()
        |> put_flash(:error, "Failed to save PR quality result.")
    end
  end

  defp work_product_attrs(socket, params) do
    current_user = socket.assigns[:current_user]

    params
    |> Map.take(["kind", "title", "description", "url"])
    |> Map.update("description", "", &String.trim/1)
    |> Map.update("url", "", &String.trim/1)
    |> Map.update("title", "", &String.trim/1)
    |> default_work_product_kind()
    |> Map.put("issue_id", socket.assigns.issue.id)
    |> Map.put("metadata", %{
      "source" => "issue_show",
      "attached_by_user_id" => current_user && current_user.id
    })
  end

  # R-A44: Simple sends no kind; a result with a link is a link, else a document.
  defp default_work_product_kind(%{"kind" => kind} = attrs) when kind not in [nil, ""],
    do: attrs

  defp default_work_product_kind(%{"url" => url} = attrs),
    do: Map.put(attrs, "kind", if(url == "", do: "document", else: "url"))

  defp composer_scope(socket), do: "task:#{socket.assigns.issue.id}"

  # The composer's text comes only from the browser (§S6): a template reaches
  # it as `composer:fill`.
  defp apply_comment_template(socket, key) do
    case Enum.find(comment_templates(), &(&1.key == key)) do
      %{body: body} ->
        push_event(socket, "composer:fill", %{scope: composer_scope(socket), text: body})

      _ ->
        socket
    end
  end

  # R-A70: one open form at a time. Opening the title or brief editor, the
  # attach form, the PR form or the request-changes form closes the others.
  defp close_other_forms(socket, keep) do
    [editing: nil, show_work_product_form: false, show_pr_form: false, review_changes: nil]
    |> Keyword.delete(keep)
    |> then(&assign(socket, &1))
  end

  defp resolve_review_gate(socket, "delivery_note") do
    socket
    |> apply_comment_template("delivery")
    |> put_flash(:info, "Delivery comment template loaded.")
  end

  defp resolve_review_gate(socket, "review_comment") do
    socket
    |> apply_comment_template("review")
    |> put_flash(:info, "Review comment template loaded.")
  end

  defp resolve_review_gate(socket, "owner_update") do
    socket
    |> apply_comment_template("owner_update")
    |> put_flash(:info, "Owner update template loaded.")
  end

  # R-A58: the server opens the Start picker (`#pop-start`); with runs off the
  # picker itself shows the reason. "rooms:open" also opens it in the browser,
  # which lifts a `hidden` left by an earlier browser-side close.
  defp resolve_review_gate(socket, "verification") do
    socket =
      socket
      |> assign(:show_agent_panel, true)
      |> push_event("rooms:open", %{id: "pop-start"})

    if socket.assigns.orchestrator_enabled?,
      do: put_flash(socket, :info, "Pick an agent to start the check."),
      else: socket
  end

  defp resolve_review_gate(socket, "work_product") do
    socket
    |> close_other_forms(:show_work_product_form)
    |> assign(:show_work_product_form, true)
    |> assign(:timeline_filter, "artifacts")
    |> put_flash(:info, "Work product form opened.")
  end

  defp resolve_review_gate(socket, "queue_child_dispatch") do
    queueable_children =
      socket.assigns.child_issues
      |> Enum.map(&Issues.get_issue!(&1.id))
      |> Enum.filter(&child_dispatch_queueable?/1)

    case queueable_children do
      [] ->
        put_flash(socket, :info, "No runnable sub-issues need dispatch.")

      children ->
        results =
          Enum.map(children, fn child ->
            child
            |> assign_owner_for_child_dispatch()
            |> Issues.prioritize_for_dispatch(actor: socket.assigns[:current_user])
          end)

        queued = Enum.count(results, &match?({:ok, _}, &1))
        failed = length(results) - queued

        dispatcher_notified? =
          if queued > 0, do: notify_dispatcher_if_enabled(socket), else: false

        socket =
          socket
          |> refresh_children()
          |> put_child_dispatch_flash(queued, failed, dispatcher_notified?)

        socket
    end
  end

  defp resolve_review_gate(socket, "code_reference") do
    socket
    |> close_other_forms(:show_pr_form)
    |> assign(:show_pr_form, true)
    |> put_flash(:info, "Set the pull request URL below.")
  end

  defp resolve_review_gate(socket, _action), do: socket

  defp assign_owner_for_child_dispatch(child) do
    case AutoAssignment.assign_owner_for_dispatch(child) do
      {:ok, assigned} -> assigned
      {:error, :no_eligible_agent, issue} -> issue
    end
  end

  defp child_dispatch_queueable?(child) do
    child.status not in [:done, :cancelled] and
      not Issues.dispatch_pinned?(child) and
      not Issues.is_blocked?(child)
  end

  defp put_child_dispatch_flash(socket, queued, 0, true) do
    put_flash(
      socket,
      :info,
      "Queued #{queued} runnable sub-issue#{count_suffix(queued)} and notified the dispatcher."
    )
  end

  defp put_child_dispatch_flash(socket, queued, 0, false) do
    put_flash(
      socket,
      :info,
      "Queued #{queued} runnable sub-issue#{count_suffix(queued)} for focused dispatch. Start runtime from Operations to continue delegated work."
    )
  end

  defp put_child_dispatch_flash(socket, queued, failed, _dispatcher_notified?) do
    put_flash(
      socket,
      :error,
      "Queued #{queued} runnable sub-issue#{count_suffix(queued)}; #{failed} failed to queue."
    )
  end

  defp default_comment_params(socket) do
    case socket.assigns[:current_user] do
      %{id: id} ->
        %{"author_type" => "user", "author_id" => id}

      _ ->
        %{"author_type" => "user", "author_id" => "owner"}
    end
  end

  defp update_status_with_review_gates(socket, status_atom) do
    issue = socket.assigns.issue

    cond do
      not Cympho.Issues.StateMachine.valid_transition?(issue.status, status_atom) ->
        {:noreply, put_flash(socket, :error, "Invalid transition")}

      true ->
        case Issues.transition_issue_with_review_gates(issue, status_atom) do
          {:ok, issue} ->
            {:noreply,
             socket
             |> assign(issue: issue)
             |> assign_task()
             |> Toast.success("Moved to #{Rooms.stage(issue.status).word}.")}

          {:error, {:review_gates_blocked, %{message: message}}} ->
            {:noreply, put_flash(socket, :error, message)}

          {:error, :blocked_by_active_issues} ->
            {:noreply, put_flash(socket, :error, "Issue is blocked by active issues")}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Failed to update status")}
        end
    end
  end

  # Reload issue (comments) + interactions after a resolve/respond so the
  # thread and the decision card show the new state immediately.
  defp refresh_interaction_thread(socket) do
    issue =
      case get_scoped_issue(socket, socket.assigns.issue.id) do
        {:ok, reloaded} -> reloaded
        {:error, _} -> socket.assigns.issue
      end

    socket
    |> assign(:issue, issue)
    |> refresh_records()
  end

  # Re-list the task's own records and recompute what the sheet derives from
  # them (R-A51).
  defp refresh_records(socket) do
    socket
    |> assign(
      interactions: IssueThreadInteractions.list_interactions(socket.assigns.issue.id),
      work_products: WorkProducts.list_work_products(socket.assigns.issue.id)
    )
    |> assign_comment_authors()
    |> assign_task()
  end

  # What the sheet needs beyond the issue's own records, at event time so
  # `Sheet.view/1` stays free of database reads: its whole-life cost, who had
  # it before an automatic pause took it back, and `TaskState.derive/1` (the
  # owner item, gates, close blockers, capacity, preflight, facts, stale plans).
  defp assign_task(%{assigns: %{issue: issue}} = socket) do
    case socket.assigns[:current_company] do
      %{id: company_id} when is_binary(company_id) ->
        socket
        |> assign(
          task_cost: Costs.issue_total(company_id, issue.id),
          task_cost_unpriced?: Costs.issue_unpriced?(company_id, issue.id),
          previous_assignee_id: Activities.previous_assignee_id(issue.id)
        )
        |> assign(TaskState.derive(socket.assigns))

      _ ->
        socket
    end
  end

  defp retryable(%{status: status}, _agent) when status in [:done, :cancelled],
    do: {:error, :closed}

  defp retryable(_issue, %{status: :paused, name: name}), do: {:error, {:paused, name}}

  defp retryable(_issue, %{status: status}) when status in [:terminated, :pending_approval],
    do: {:error, :not_found}

  defp retryable(_issue, _agent), do: :ok

  defp retry_attrs(%{status: :blocked}, agent), do: %{assignee_id: agent.id, status: :todo}
  defp retry_attrs(_issue, agent), do: %{assignee_id: agent.id}

  defp assign_comment_authors(socket) do
    comments =
      case socket.assigns[:issue] do
        %{comments: comments} when is_list(comments) -> comments
        _ -> []
      end

    assign(
      socket,
      :comment_authors,
      comment_author_names(comments, socket.assigns[:current_user])
    )
  end

  # Check if there's a plan approval blocker for rollback
  defp check_plan_approval_blocker(document_key, issue) do
    if document_key == "plan" do
      # Check if there's an open approval for this issue
      case Cympho.Approvals.list_approvals_for_issue(issue.id) do
        approvals when is_list(approvals) ->
          open_approval = Enum.find(approvals, fn a -> a.status in [:pending, :requested] end)

          if open_approval do
            "Cannot rollback plan document while approval ##{open_approval.id} is open"
          else
            nil
          end

        _ ->
          nil
      end
    else
      nil
    end
  end
end
