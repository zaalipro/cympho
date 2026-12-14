defmodule CymphoWeb.AgentLive.Show do
  use CymphoWeb, :live_view

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Agents.InstructionFiles
  alias Cympho.Agents.RuntimeEnv
  alias Cympho.Adapters.Error, as: AdapterError
  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Adapters.Registry, as: AdapterRegistry
  alias Cympho.Adapters.RuntimeOptions
  alias Cympho.AgentInstructionStudio
  alias Cympho.AgentInstructionTuner
  alias Cympho.AgentHeartbeat
  alias Cympho.Finances
  alias Cympho.Finances.Pricing
  alias Cympho.HeartbeatEngine
  alias Cympho.Issues
  alias Cympho.IssueThreadInteractions
  alias Cympho.Native.Options
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.OwnerAttention
  alias Cympho.RuntimeCapacity
  alias Cympho.RuntimePreflight
  alias Cympho.RuntimeProfiles
  alias Cympho.Secrets
  alias Cympho.Skills
  alias Cympho.Wakes
  alias CymphoWeb.AgentLive.Parts
  alias CymphoWeb.Events
  alias CymphoWeb.Markdown
  alias CymphoWeb.NextStep
  alias CymphoWeb.TeamRail
  alias CymphoWeb.UserAuth

  import CymphoWeb.Format, only: [format_datetime: 1]
  import CymphoWeb.NativeAgentComponents, only: [native_panel: 1]

  @valid_tabs ~w(dashboard instructions skills configuration runs)
  @entry_file "AGENTS.md"
  # Overview (plan P3): recent runs shown, and the debounce for live redraws.
  @overview_runs 5
  @overview_refresh_ms 300
  @agent_events [:agent_paused, :agent_resumed, :agent_terminated]

  @impl true
  def mount(%{"id" => "new"}, _session, socket) do
    {:ok, push_navigate(socket, to: ~p"/agents")}
  end

  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket) && socket.assigns[:current_company] do
      Agents.subscribe(socket.assigns.current_company.id)
      # Run starts and ends change the Overview's state, runs and spend.
      Events.subscribe_to_runs(socket.assigns.current_company.id)
    end

    socket =
      assign(socket,
        runtime_enabled?: Dispatcher.enabled?(),
        overview_refresh: nil,
        from: nil
      )

    case get_scoped_agent(socket, id) do
      {:ok, agent} ->
        {:ok, assign_agent(socket, agent)}

      {:error, :not_found} ->
        {:ok, push_navigate(socket, to: ~p"/agents")}
    end
  end

  @impl true
  def handle_params(%{"id" => id} = params, _url, socket) do
    tab = parse_tab(params["tab"])
    file = params["file"]
    run_id = params["run_id"]

    socket =
      case get_scoped_agent(socket, id) do
        {:ok, agent} ->
          socket
          |> assign(:page_title, agent.name)
          |> assign(:current_tab, tab)
          |> assign(:from, UserAuth.safe_from(params["from"]))
          |> assign_agent(agent)
          |> maybe_select_file(file)
          |> maybe_select_run(run_id)

        {:error, :not_found} ->
          socket
          |> put_flash(:error, "Agent not found")
          |> push_navigate(to: ~p"/agents")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("set_tab", %{"tab" => tab}, socket) do
    tab = parse_tab(tab)

    {:noreply,
     socket
     |> assign(:current_tab, tab)
     |> push_patch(to: agent_path(socket.assigns.agent.id, socket.assigns.from, tab: tab))}
  end

  # ── Configuration tab — edit form ──────────────────────────────────────

  def handle_event("config_validate", %{"agent" => agent_params} = params, socket) do
    env_rows = env_rows_from_params(params, socket.assigns.env_rows)
    permissions = permissions_from_params(params, socket.assigns.permissions)

    selected_profile_id =
      agent_params
      |> selected_profile_from_params(socket.assigns.agent)
      |> RuntimeProfiles.coerce_for_adapter(agent_params["adapter"])

    env_rows = env_rows_with_profile_defaults(selected_profile_id, env_rows)

    selected_adapter =
      selected_adapter_from_params(agent_params, socket.assigns.agent, selected_profile_id)

    runtime = runtime_form_from_params(agent_params, socket.assigns.agent, selected_profile_id)
    native_options = Options.from_params(agent_params["native"], socket.assigns.native_options)

    native_profile =
      native_profile_for(socket.assigns.agent, selected_profile_id, agent_params["native"])

    native_options = clamp_summarize(native_options, native_profile)

    model = billing_model(selected_adapter, runtime, native_profile)
    billing = billing_params(agent_params, model)

    full_params =
      agent_params
      |> Map.put("adapter", selected_adapter)
      |> Map.put(
        "config",
        socket.assigns.agent
        |> build_adapter_config(selected_adapter, runtime, selected_profile_id)
        |> Options.put_config(selected_adapter, native_options, native_profile)
      )
      |> Map.put(
        "runtime_config",
        build_runtime_config(
          socket.assigns.agent,
          env_rows,
          selected_profile_id,
          billing,
          model
        )
      )
      |> Map.put("permissions", permissions)

    changeset =
      socket.assigns.agent
      |> Agents.change_agent(normalize_agent_params(full_params))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:env_rows, env_rows)
     |> assign(:env_vars, env_map_from_rows(env_rows))
     |> assign(:permissions, permissions)
     |> assign(:selected_adapter, selected_adapter)
     |> assign_runtime_profile(selected_profile_id)
     |> assign_runtime_form(runtime)
     |> assign(:billing, billing_form(socket.assigns.agent, model, billing))
     |> assign(:native_options, native_options)
     |> assign(:native_profile, native_profile)
     |> assign(:adapter_health_check_result, nil)
     |> assign(:instruction_patch_feedback, nil)
     |> assign(:form, to_form(changeset))
     |> assign(:setup_edited?, true)}
  end

  def handle_event("config_save", %{"agent" => agent_params} = params, socket) do
    env_rows = env_rows_from_params(params, socket.assigns.env_rows)
    permissions = permissions_from_params(params, socket.assigns.permissions)

    selected_profile_id =
      agent_params
      |> selected_profile_from_params(socket.assigns.agent)
      |> RuntimeProfiles.coerce_for_adapter(agent_params["adapter"])

    env_rows = env_rows_with_profile_defaults(selected_profile_id, env_rows)

    selected_adapter =
      selected_adapter_from_params(agent_params, socket.assigns.agent, selected_profile_id)

    runtime = runtime_form_from_params(agent_params, socket.assigns.agent, selected_profile_id)
    native_options = Options.from_params(agent_params["native"], socket.assigns.native_options)

    native_profile =
      native_profile_for(socket.assigns.agent, selected_profile_id, agent_params["native"])

    native_options = clamp_summarize(native_options, native_profile)

    model = billing_model(selected_adapter, runtime, native_profile)
    billing = billing_params(agent_params, model)

    full_params =
      agent_params
      |> Map.put("adapter", selected_adapter)
      |> Map.put(
        "config",
        socket.assigns.agent
        |> build_adapter_config(selected_adapter, runtime, selected_profile_id)
        |> Options.put_config(selected_adapter, native_options, native_profile)
      )
      |> Map.put(
        "runtime_config",
        build_runtime_config(
          socket.assigns.agent,
          env_rows,
          selected_profile_id,
          billing,
          model
        )
      )
      |> Map.put("permissions", permissions)

    save_result =
      case billing_error(billing) do
        nil -> Agents.update_agent(socket.assigns.agent, normalize_agent_params(full_params))
        message -> {:error, {:billing, message}}
      end

    case save_result do
      {:ok, agent} ->
        case Agents.update_agent_permissions(agent, permissions) do
          {:ok, agent} ->
            {socket, revision_message} =
              maybe_record_config_revision(socket, socket.assigns.agent, agent)

            {:noreply,
             socket
             |> put_flash(:info, revision_message)
             |> assign_agent(agent)}

          {:error, changeset} ->
            {:noreply,
             socket
             |> put_flash(:error, "Could not save permissions.")
             |> assign(:form, to_form(changeset))}
        end

      {:error, :pending_board_approval, approval_id} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Change requires board approval. Request submitted (##{String.slice(approval_id, 0, 8)})."
         )}

      {:error, {:billing, message}} ->
        {:noreply,
         socket
         |> put_flash(:error, message)
         |> assign(:billing, billing_form(socket.assigns.agent, model, billing))
         |> assign(:native_options, native_options)
         |> assign(:native_profile, native_profile)}

      {:error, changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not save configuration.")
         |> assign(:env_rows, env_rows)
         |> assign(:env_vars, env_map_from_rows(env_rows))
         |> assign(:permissions, permissions)
         |> assign(:selected_adapter, selected_adapter)
         |> assign_runtime_profile(selected_profile_id)
         |> assign_runtime_form(runtime)
         |> assign(:billing, billing_form(socket.assigns.agent, model, billing))
         |> assign(:native_options, native_options)
         |> assign(:native_profile, native_profile)
         |> assign(:adapter_health_check_result, nil)
         |> assign(:instruction_patch_feedback, nil)
         |> assign(:form, to_form(Map.put(changeset, :action, :update)))}
    end
  end

  def handle_event("apply_instruction_patch", %{"patch" => patch_id}, socket) do
    role = current_form_value(socket, :role, socket.assigns.agent.role)

    instructions =
      current_form_value(socket, :instructions, socket.assigns.agent.instructions || "")

    selected_adapter =
      socket.assigns[:selected_adapter] || selected_adapter_from_agent(socket.assigns.agent)

    runtime = runtime_form_from_assigns(socket.assigns)
    studio = instruction_studio(role, instructions, selected_adapter, runtime)

    case Enum.find(studio.patches, &(&1.id == patch_id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Instruction patch not found.")}

      patch ->
        updated_instructions = append_instruction_patch(instructions, patch)
        updated_studio = instruction_studio(role, updated_instructions, selected_adapter, runtime)

        params =
          socket
          |> current_agent_form_params(%{"instructions" => updated_instructions})
          |> normalize_agent_params()

        changeset =
          socket.assigns.agent
          |> Agents.change_agent(params)
          |> Map.put(:action, :validate)

        feedback = %{
          patch_id: patch.id,
          title: patch.title,
          before_score: studio.score,
          after_score: updated_studio.score,
          changed?: updated_instructions != to_string(instructions || "")
        }

        {:noreply,
         socket
         |> assign(:instruction_patch_feedback, feedback)
         |> assign(:form, to_form(changeset))
         |> assign(:setup_edited?, true)}
    end
  end

  def handle_event("apply_recommended_instruction_patches", _params, socket) do
    role = current_form_value(socket, :role, socket.assigns.agent.role)

    instructions =
      current_form_value(socket, :instructions, socket.assigns.agent.instructions || "")

    selected_adapter =
      socket.assigns[:selected_adapter] || selected_adapter_from_agent(socket.assigns.agent)

    plan =
      socket.assigns.agent
      |> Map.put(:role, Agent.normalize_role(role) || socket.assigns.agent.role)
      |> Map.put(:adapter, selected_adapter)
      |> Map.put(:instructions, instructions)
      |> AgentInstructionTuner.plan()

    if plan.changed do
      params =
        socket
        |> current_agent_form_params(%{"instructions" => plan.instructions})
        |> normalize_agent_params()

      changeset =
        socket.assigns.agent
        |> Agents.change_agent(params)
        |> Map.put(:action, :validate)

      feedback = %{
        patch_id: "recommended",
        title: recommended_patch_count_label(plan.patch_count),
        before_score: plan.current_score,
        after_score: plan.projected_score,
        changed?: true
      }

      {:noreply,
       socket
       |> assign(:instruction_patch_feedback, feedback)
       |> assign(:form, to_form(changeset))
       |> assign(:setup_edited?, true)}
    else
      feedback = %{
        patch_id: "recommended",
        title: "Recommended patches",
        before_score: plan.current_score,
        after_score: plan.projected_score,
        changed?: false
      }

      {:noreply, assign(socket, :instruction_patch_feedback, feedback)}
    end
  end

  def handle_event("restore_config_revision", %{"id" => revision_id}, socket) do
    case Agents.restore_config_revision(socket.assigns.agent.id, revision_id,
           created_by_user_id: current_user_id(socket)
         ) do
      {:ok, agent} ->
        {:noreply,
         socket
         |> put_flash(:info, "Instruction revision restored.")
         |> assign_agent(agent)}

      {:error, :pending_board_approval, approval_id} ->
        {:noreply,
         put_flash(
           socket,
           :info,
           "Restore requires board approval. Request submitted (##{String.slice(approval_id, 0, 8)})."
         )}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Instruction revision not found.")}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not restore instruction revision.")}
    end
  end

  def handle_event("add_env_row", _params, socket) do
    rows = socket.assigns.env_rows ++ [%{key: "", value: ""}]

    {:noreply,
     socket
     |> assign(:env_rows, rows)
     |> assign(:env_vars, env_map_from_rows(rows))
     |> assign(:adapter_health_check_result, nil)
     |> assign(:setup_edited?, true)}
  end

  def handle_event("remove_env_row", %{"index" => index}, socket) do
    idx = String.to_integer(index)
    rows = List.delete_at(socket.assigns.env_rows, idx)
    rows = if rows == [], do: [%{key: "", value: ""}], else: rows

    {:noreply,
     socket
     |> assign(:env_rows, rows)
     |> assign(:env_vars, env_map_from_rows(rows))
     |> assign(:adapter_health_check_result, nil)
     |> assign(:setup_edited?, true)}
  end

  def handle_event("toggle_permission", %{"key" => key}, socket) do
    current = !!Map.get(socket.assigns.permissions, key, false)
    permissions = Map.put(socket.assigns.permissions, key, !current)
    {:noreply, assign(socket, permissions: permissions, setup_edited?: true)}
  end

  def handle_event("reset_native_options", _params, socket) do
    {:noreply,
     socket
     |> assign(:native_options, Options.reset_to_preset(socket.assigns.native_options))
     |> assign(:setup_edited?, true)}
  end

  def handle_event("select_runtime_profile", %{"profile_id" => profile_id}, socket) do
    profile_id = RuntimeProfiles.normalize_id(profile_id)

    selected_adapter =
      RuntimeProfiles.adapter_for(
        profile_id,
        socket.assigns[:selected_adapter] || selected_adapter_from_agent(socket.assigns.agent)
      )

    runtime =
      if RuntimeProfiles.custom?(profile_id) do
        runtime_form_from_assigns(socket.assigns)
      else
        runtime_form_fallback(socket.assigns.agent, selected_adapter, profile_id)
      end

    native_profile =
      native_profile_for(socket.assigns.agent, profile_id, nil)

    {:noreply,
     socket
     |> assign(:selected_adapter, selected_adapter)
     |> assign_runtime_profile(profile_id)
     |> assign_env_rows_for_profile(profile_id)
     |> assign_runtime_form(runtime)
     |> refresh_billing(billing_model(selected_adapter, runtime, native_profile))
     |> assign(:native_profile, native_profile)
     |> assign(:native_options, clamp_summarize(socket.assigns.native_options, native_profile))
     |> assign(:adapter_health_check_result, nil)
     |> assign(:setup_edited?, true)}
  end

  def handle_event("apply_runtime_preset", %{"preset" => preset_id}, socket) do
    case RuntimeProfiles.quick_preset(preset_id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Unknown runtime preset.")}

      preset ->
        profile_id = RuntimeProfiles.normalize_id(preset.profile_id)

        selected_adapter =
          RuntimeProfiles.adapter_for(
            profile_id,
            socket.assigns[:selected_adapter] || selected_adapter_from_agent(socket.assigns.agent)
          )
          |> normalize_adapter()

        runtime = runtime_form_fallback(socket.assigns.agent, selected_adapter, profile_id)

        changeset =
          socket.assigns.agent
          |> Agents.change_agent(%{
            "adapter" => selected_adapter,
            "max_concurrent_jobs" => preset.max_concurrent_jobs
          })
          |> Map.put(:action, :validate)

        {:noreply,
         socket
         |> put_flash(:info, "#{preset.name} preset applied. Save to persist it.")
         |> assign(:selected_adapter, selected_adapter)
         |> assign_runtime_profile(profile_id)
         |> assign_env_rows_for_profile(profile_id)
         |> assign_runtime_form(runtime)
         |> refresh_billing(runtime.model)
         |> assign(:adapter_health_check_result, nil)
         |> assign(:form, to_form(changeset))
         |> assign(:setup_edited?, true)}
    end
  end

  def handle_event("test_adapter", _params, socket) do
    selected_adapter =
      socket.assigns[:selected_adapter] || selected_adapter_from_agent(socket.assigns.agent)

    runtime = runtime_form_from_assigns(socket.assigns)
    profile_id = socket.assigns[:selected_runtime_profile_id] || RuntimeProfiles.custom_id()

    config =
      socket.assigns.agent
      |> build_adapter_config(selected_adapter, runtime, profile_id)
      |> preflight_config(
        selected_adapter,
        socket.assigns[:env_vars] || %{},
        socket.assigns[:secret_keys] || []
      )

    {:noreply,
     assign(socket, :adapter_health_check_result, adapter_health_check(selected_adapter, config))}
  end

  # ── Instructions tab — multi-file ─────────────────────────────────────

  def handle_event("select_file", %{"file" => file}, socket) do
    socket = maybe_select_file(socket, file)

    {:noreply,
     push_patch(socket,
       to:
         agent_path(socket.assigns.agent.id, socket.assigns.from,
           tab: "instructions",
           file: file
         )
     )}
  end

  def handle_event("new_file", %{"name" => name}, socket) do
    name = String.trim(name)
    agent = socket.assigns.agent

    cond do
      name == "" ->
        {:noreply, put_flash(socket, :error, "File name cannot be empty.")}

      name == @entry_file ->
        {:noreply, put_flash(socket, :error, "AGENTS.md is the entry file and already exists.")}

      InstructionFiles.exists?(agent, name) ->
        {:noreply, put_flash(socket, :error, "A file named #{name} already exists.")}

      true ->
        case InstructionFiles.create(agent, name, "") do
          {:ok, _file} ->
            {:ok, agent} = get_scoped_agent(socket, agent.id)

            socket =
              socket
              |> assign_agent(agent)
              |> maybe_select_file(name)

            {:noreply,
             push_patch(socket,
               to: agent_path(agent.id, socket.assigns.from, tab: "instructions", file: name)
             )}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Could not create file.")}
        end
    end
  end

  def handle_event("delete_file", %{"file" => file}, socket) when file != @entry_file do
    case InstructionFiles.delete(socket.assigns.agent, file) do
      {:ok, _} ->
        {:ok, agent} = get_scoped_agent(socket, socket.assigns.agent.id)

        {:noreply,
         socket
         |> put_flash(:info, "Deleted #{file}.")
         |> assign_agent(agent)
         |> maybe_select_file(@entry_file)}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not delete file.")}
    end
  end

  def handle_event("delete_file", _, socket), do: {:noreply, socket}

  def handle_event("save_file", %{"content" => content}, socket) do
    file = socket.assigns.selected_file

    case InstructionFiles.upsert_content(socket.assigns.agent, file, content) do
      {:ok, _} ->
        {:ok, agent} = get_scoped_agent(socket, socket.assigns.agent.id)

        {:noreply,
         socket
         |> put_flash(:info, "Saved #{file}.")
         |> assign_agent(agent)
         |> maybe_select_file(file)}

      _ ->
        {:noreply, put_flash(socket, :error, "Save failed.")}
    end
  end

  def handle_event("toggle_instructions_preview", _params, socket) do
    {:noreply, assign(socket, :instructions_preview?, !socket.assigns.instructions_preview?)}
  end

  # ── Skills tab ────────────────────────────────────────────────────────

  def handle_event("toggle_skill", %{"plugin_id" => plugin_id}, socket) do
    agent_id = socket.assigns.agent.id

    if MapSet.member?(socket.assigns.assigned_skill_ids, plugin_id) do
      _ = Skills.remove_skill_from_agent(agent_id, plugin_id)
    else
      _ = Skills.assign_skill_to_agent(agent_id, plugin_id)
    end

    {:noreply, refresh_skills(socket)}
  end

  # ── Runs tab ──────────────────────────────────────────────────────────

  def handle_event("select_run", %{"run_id" => run_id}, socket) do
    socket = maybe_select_run(socket, run_id)

    {:noreply,
     push_patch(socket,
       to: agent_path(socket.assigns.agent.id, socket.assigns.from, tab: "runs", run_id: run_id)
     )}
  end

  # ── Top action bar ────────────────────────────────────────────────────

  def handle_event("pause_agent", _params, socket) do
    case Agents.pause_agent(socket.assigns.agent, "Agent paused",
           paused_by_user_id: current_user_id(socket)
         ) do
      {:ok, agent} ->
        {:noreply,
         socket
         |> put_flash(:info, "Agent paused.")
         |> assign_agent_keeping_edits(agent)}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not pause agent.")}
    end
  end

  def handle_event("resume_agent", _params, socket) do
    case Agents.resume_agent(socket.assigns.agent) do
      {:ok, agent} ->
        {:noreply,
         socket
         |> put_flash(:info, "Agent resumed.")
         |> assign_agent_keeping_edits(agent)
         |> push_event("toast", %{message: "#{agent.name} can take new work.", type: "success"})}

      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not resume agent.")
         |> push_event("toast", %{message: "Could not resume that agent.", type: "error"})}
    end
  end

  # The Overview's question (NextStep's answer form), company-scoped like Home's.
  def handle_event("respond_questions", params, socket) do
    with {:ok, id, answer} <- NextStep.answer_from_params(params),
         {:ok, interaction} <- scoped_question(socket, id),
         {:ok, _resolved} <-
           IssueThreadInteractions.resolve_interaction(interaction, %{
             "status" => :responded,
             "resolved_by_user_id" => current_user_id(socket),
             "response" => answer
           }) do
      {:noreply,
       socket
       |> assign_overview()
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

  def handle_event("run_heartbeat", _params, socket) do
    agent = socket.assigns.agent

    cond do
      is_paused?(agent) ->
        {:noreply, put_flash(socket, :error, "Resume the agent before running heartbeat.")}

      agent.status == :terminated or agent.governance_status == "terminated" ->
        {:noreply, put_flash(socket, :error, "Terminated agents cannot run heartbeat.")}

      true ->
        case trigger_agent_heartbeat(agent.id) do
          :ok ->
            {:noreply,
             socket
             |> put_flash(
               :info,
               "Heartbeat queued. The agent will pick up assigned To Do work if available."
             )
             |> refresh_agent()
             |> assign(:heartbeat_feedback, %{
               type: :info,
               message:
                 "Heartbeat queued. The agent will pick up assigned To Do work if available."
             })}

          {:error, _reason} ->
            {:noreply,
             socket
             |> put_flash(:error, "Could not queue heartbeat for this agent.")
             |> assign(:heartbeat_feedback, %{
               type: :error,
               message: "Could not queue heartbeat for this agent."
             })}
        end
    end
  end

  @impl true
  def handle_info({:agent_updated, updated_agent}, socket) do
    if socket.assigns.agent.id == updated_agent.id do
      {:noreply, assign_agent_keeping_edits(socket, updated_agent)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {event, %Agent{id: id} = updated_agent},
        %{assigns: %{agent: %{id: id}}} = socket
      )
      when event in @agent_events do
    {:noreply, assign_agent_keeping_edits(socket, updated_agent)}
  end

  def handle_info({:agent_deleted, _deleted_id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/agents")}
  end

  # Runs and owner decisions change the Overview only; the Setup form is left alone.
  def handle_info(%Phoenix.Socket.Broadcast{event: "run_status"}, socket),
    do: {:noreply, schedule_overview(socket)}

  def handle_info({:owner_attention_changed, _company_id}, socket),
    do: {:noreply, schedule_overview(socket)}

  def handle_info(:refresh_overview, socket),
    do: {:noreply, socket |> assign(:overview_refresh, nil) |> assign_overview()}

  # Other agents' events and anything else on the subscribed topics.
  def handle_info(_message, socket), do: {:noreply, socket}

  # ── Loading helpers ───────────────────────────────────────────────────

  defp get_scoped_agent(socket, id) do
    case socket.assigns[:current_company] do
      %{id: company_id} -> Agents.get_company_agent(company_id, id)
      _ -> {:error, :not_found}
    end
  end

  defp refresh_agent(socket) do
    case get_scoped_agent(socket, socket.assigns.agent.id) do
      {:ok, agent} -> assign_agent_keeping_edits(socket, agent)
      {:error, :not_found} -> socket
    end
  end

  defp trigger_agent_heartbeat(agent_id) do
    case AgentHeartbeat.start_for_agent(agent_id) do
      {:ok, _pid} -> AgentHeartbeat.trigger_heartbeat(agent_id)
      {:error, :already_started} -> AgentHeartbeat.trigger_heartbeat(agent_id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp assign_agent(socket, agent) do
    socket
    |> assign_agent_record(agent)
    |> assign_setup_form()
    |> assign_overview()
  end

  # A live update (a pause, resume or run, here or on another page) refreshes
  # the agent; the Setup form is rebuilt from it only while it has no unsaved edits.
  defp assign_agent_keeping_edits(%{assigns: %{setup_edited?: true}} = socket, agent),
    do: socket |> assign_agent_record(agent) |> assign_overview()

  defp assign_agent_keeping_edits(socket, agent), do: assign_agent(socket, agent)

  # The Setup form as the saved agent has it; `setup_edited?` turns true on the
  # first unsaved edit.
  defp assign_setup_form(%{assigns: %{agent: agent}} = socket) do
    native_profile = native_profile_for(agent, RuntimeProfiles.from_agent(agent), nil)

    socket
    |> assign(:setup_edited?, false)
    |> assign(:env_vars, RuntimeEnv.from_agent(agent))
    |> assign(:env_rows, env_rows_from(agent))
    |> assign(:selected_adapter, selected_adapter_from_agent(agent))
    |> assign_runtime_profile(RuntimeProfiles.from_agent(agent))
    |> assign_runtime_form(runtime_form_from_agent(agent))
    |> assign(
      :billing,
      billing_form(
        agent,
        billing_model(
          selected_adapter_from_agent(agent),
          runtime_form_from_agent(agent),
          native_profile
        ),
        %{}
      )
    )
    |> assign(:native_options, Options.from_config(agent.config))
    |> assign(:native_profile, native_profile)
    |> assign(:adapter_health_check_result, nil)
    |> assign(:instruction_patch_feedback, nil)
    |> assign(:permissions, normalise_permissions(agent.permissions))
    |> assign(:form, to_form(Agents.change_agent(agent)))
  end

  # The effective Native profile: the profile config plus the typed compatible
  # endpoint and model. Saved values fill in only for the agent's saved profile.
  defp native_profile_for(agent, profile_id, native_params) do
    Options.effective_profile(
      RuntimeProfiles.get!(profile_id).config || %{},
      agent.config,
      native_params,
      profile_id != RuntimeProfiles.from_agent(agent)
    )
  end

  defp clamp_summarize(options, native_profile),
    do: %{options | summarize_at: Options.summarize_limit(options, native_profile)}

  defp billing_model("native", _runtime, native_profile), do: native_profile["model"]
  defp billing_model(_adapter, runtime, _native_profile), do: runtime.model

  defp native_budget_id(agent) do
    case Cympho.Budgets.get_active_agent_budget(agent.company_id, agent.id) do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp assign_agent_record(socket, agent) do
    agent = Cympho.Repo.preload(agent, [:parent, :children])
    wake_history = Wakes.list_agent_wakes(agent.id)
    runs = HeartbeatEngine.list_runs_for_agent(agent.id, limit: 30)
    recent_issues = Issues.list_recent_for_agent(agent.id, 10)
    secrets = Secrets.list_secrets_for_agent(agent.id)
    secret_count = length(secrets)
    secret_keys = Enum.map(secrets, & &1.key)
    config_revisions = Agents.list_config_revisions(agent.id, limit: 8)
    latest_prompt_tuning_revision = latest_prompt_tuning_revision(config_revisions)

    latest_run = List.first(runs)

    failure_reason =
      cond do
        latest_run && latest_run.status == "failed" && latest_run.error_reason ->
          latest_run.error_reason

        agent.status == :error ->
          Cympho.Activities.latest_agent_failure_reason(agent.id)

        true ->
          nil
      end

    socket
    |> assign(:agent, agent)
    |> assign(:wake_history, wake_history)
    |> assign(:recent_runs, runs)
    |> assign(:latest_run, latest_run)
    |> assign(:latest_failure_reason, failure_reason)
    |> assign(:recent_issues, recent_issues)
    |> assign_new(:heartbeat_feedback, fn -> nil end)
    |> assign(:secret_count, secret_count)
    |> assign(:secret_keys, secret_keys)
    |> assign(:spending_limit_items, RuntimePreflight.spending_limit_items(agent))
    |> assign(:config_revisions, config_revisions)
    |> assign(:latest_config_revision, List.first(config_revisions))
    |> assign(:latest_prompt_tuning_revision, latest_prompt_tuning_revision)
    |> assign(:instructions_preview?, false)
    |> assign(:reports_to_options, reports_to_options(socket.assigns[:current_company], agent.id))
    |> refresh_skills()
    |> maybe_default_tab()
  end

  ## ── The r3 Overview (plan P3) ────────────────────────────────

  defp schedule_overview(%{assigns: %{overview_refresh: nil}} = socket) do
    assign(
      socket,
      :overview_refresh,
      Process.send_after(self(), :refresh_overview, @overview_refresh_ms)
    )
  end

  defp schedule_overview(socket), do: socket

  # The Next step for this agent, its now-and-last task, spend, how it runs and
  # its recent runs. Company-scoped reads; key names only, never values.
  defp assign_overview(%{assigns: %{agent: agent}} = socket) do
    company_id = agent.company_id
    user = socket.assigns[:current_user]
    team = Agents.list_agents_by_company(company_id)

    items =
      company_id
      |> OwnerAttention.list_items(user)
      |> OwnerAttention.owner_order()
      |> Enum.filter(&(Parts.for_you_agent_id(&1) == agent.id))

    runs =
      agent.id
      |> HeartbeatEngine.list_runs_for_agent(limit: @overview_runs)
      |> Cympho.Repo.preload(:issue)

    running? = match?([%{status: "running"} | _], runs)
    runs_issue = shared_issue(runs)
    runtime = runtime_form_from_agent(agent)

    assign(socket,
      next: overview_next(agent, items, socket),
      # An agent page is not on UserAuth.safe_from/1's list, so links leave without ?from=.
      step_from: nil,
      agent_names: Map.new(team, &{&1.id, &1.name}),
      spending: TeamRail.spending(company_id),
      pill: overview_pill(agent, running?),
      runtime_label: adapter_label_human(agent.adapter),
      overview_model: runtime.model,
      working_on: working_on(runs, socket.assigns.recent_issues, agent.id, running?),
      last_task: last_task(runs, socket.assigns.recent_issues),
      spend_30d: Finances.spend_for_scope(company_id, "agent", agent.id, "monthly"),
      spend_1d: Finances.spend_for_scope(company_id, "agent", agent.id, "daily"),
      price: price_line(agent, runtime.model),
      key_name: key_name(agent, runtime, socket.assigns.env_vars),
      overview_runs:
        Enum.map(
          runs,
          &Parts.run_row(
            &1,
            run_title(&1),
            agent_path(agent.id, socket.assigns.from, tab: "runs", run_id: &1.id)
          )
        ),
      runs_issue: runs_issue,
      earlier_spend: earlier_spend(company_id, agent.id, runs_issue, runs)
    )
  end

  defp overview_next(agent, items, socket) do
    paused = Enum.find(items, &(&1.kind == :agent_paused))

    cond do
      paused -> {:paused, paused}
      agent.status == :paused -> {:paused, hand_paused_item(agent)}
      agent.status == :error -> {:retry, socket.assigns.latest_failure_reason}
      items != [] -> {:item, hd(items)}
      not socket.assigns.runtime_enabled? -> :server_off
      true -> :all_clear
    end
  end

  # A person's pause is not an owner item (OwnerAttention leaves it out), but
  # its fix is still this page's Next step.
  defp hand_paused_item(agent) do
    %{
      kind: :agent_paused,
      title: "Resume #{agent.name}",
      agent: agent,
      issue: nil,
      runs: [],
      diagnostic: agent.pause_reason,
      summary: "Paused by a person: #{agent.name} takes no work until resumed."
    }
  end

  defp overview_pill(%Agent{status: :paused} = agent, _running?) do
    word = if agent.paused_by_user_id, do: "Paused", else: "Paused automatically"
    %{kind: :stopped, word: word, time: Parts.stamp(agent.paused_at)}
  end

  defp overview_pill(agent, running?) do
    {kind, word} = Parts.status(agent, running?)
    %{kind: kind, word: word, time: nil}
  end

  @doc false
  # How it runs: when the runtime cannot run on its own, its one fix in Setup.
  def readiness_fix(%{status: :spending_limit}, agent, from),
    do: %{
      label: "Set billing in Setup",
      path: agent_path(agent.id, from, tab: "configuration") <> "#agent-billing"
    }

  def readiness_fix(%{status: status}, agent, from)
      when status in [:command_not_found, :missing_config],
      do: %{
        label: "Fix in Setup",
        path: agent_path(agent.id, from, tab: "configuration") <> "#agent-runtime-profile"
      }

  def readiness_fix(_readiness, _agent, _from), do: nil

  def pill_class(:working), do: "k-work"
  def pill_class(:waiting), do: "k-wait"
  def pill_class(:idle), do: "k-idle"
  def pill_class(_stopped), do: nil

  # The task of the running run, else the agent's first open assigned task.
  defp working_on([%{status: "running", issue: %{} = issue} | _], _recent, _agent_id, true),
    do: issue

  defp working_on(_runs, recent_issues, agent_id, _running?) do
    Enum.find(
      recent_issues || [],
      &(&1.assignee_id == agent_id and &1.status in [:in_progress, :in_review, :todo, :blocked])
    )
  end

  defp last_task([%{issue: %{} = issue} | _], _recent), do: issue
  defp last_task(_runs, [issue | _]), do: issue
  defp last_task(_runs, _recent), do: nil

  # "$0.75 in · $4.50 out per 1M tokens", a flat rate, or a runtime that reports
  # its own cost; nil when nothing prices it (readiness then says so).
  defp price_line(agent, model) do
    config = Map.merge(agent.config || %{}, agent.runtime_config || %{})
    rates = model_pricing((agent.runtime_config || %{})["pricing"], model)

    cond do
      config["billing_mode"] == "flat_rate" ->
        {:text, "Flat rate"}

      rates["input_usd_per_mtok"] && rates["output_usd_per_mtok"] ->
        {:rates, usd_rate(rates["input_usd_per_mtok"]), usd_rate(rates["output_usd_per_mtok"])}

      reports_cost?(agent.adapter, config) ->
        {:text, "Reported by #{adapter_label_human(agent.adapter)}"}

      true ->
        nil
    end
  end

  defp usd_rate(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> "$" <> (decimal |> Decimal.round(2) |> Decimal.to_string(:normal))
      :error -> to_string(value)
    end
  end

  defp reports_cost?(adapter, config) when is_atom(adapter) and not is_nil(adapter) do
    case AdapterRegistry.lookup(adapter) do
      {:ok, module} -> Pricing.usage_reporting(module, config) == :cost
      :error -> false
    end
  end

  defp reports_cost?(_adapter, _config), do: false

  # The credential the runtime reads, as a name: the first of the adapter's keys
  # that the agent's secrets or its env provide.
  defp key_name(agent, runtime, env_vars) do
    available = Secrets.key_names_for_agent(agent) ++ Map.keys(env_vars || %{})

    agent.adapter
    |> to_string()
    |> normalize_adapter()
    |> credential_keys(runtime)
    |> Enum.find(&(&1 in available))
  end

  defp credential_keys("codex", _runtime), do: ["OPENAI_API_KEY", "CODEX_API_KEY"]
  defp credential_keys("claude_code", _runtime), do: ["ANTHROPIC_API_KEY"]
  defp credential_keys("openclaw", _runtime), do: ["OPENCLAW_API_KEY"]
  defp credential_keys("agrenting", _runtime), do: ["AGRENTING_API_KEY"]

  defp credential_keys("openai_chat", runtime),
    do:
      openai_chat_credential_keys(%{endpoint: runtime.openai_chat_endpoint, model: runtime.model})

  defp credential_keys(_adapter, _runtime), do: []

  # A failed run is named by its error; any other by its task.
  defp run_title(%{status: status, error_reason: reason})
       when status in ~w(failed timed_out) and is_binary(reason) and reason != "" do
    reason |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 120)
  end

  defp run_title(%{issue: %{identifier: id, title: title}}), do: "#{id} #{title}"
  defp run_title(%{status: "running"}), do: "Working"
  defp run_title(_run), do: "Run without a task"

  defp shared_issue([%{issue: %{id: id} = issue} | rest]) do
    if Enum.all?(rest, &(&1.issue_id == id)), do: issue
  end

  defp shared_issue(_runs), do: nil

  # Spend on the shown runs' task before them: "Earlier runs on NW-10 · $15.72".
  defp earlier_spend(_company_id, _agent_id, nil, _runs), do: nil

  defp earlier_spend(company_id, agent_id, issue, runs) do
    spend =
      HeartbeatEngine.issue_spend_for_agent(
        company_id,
        agent_id,
        issue.id,
        Enum.map(runs, & &1.id)
      )

    if Decimal.gt?(spend, 0), do: spend
  end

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

  defp refresh_skills(socket) do
    company_id = socket.assigns[:current_company] && socket.assigns.current_company.id
    plugins = if company_id, do: Skills.list_plugins(company_id: company_id), else: []
    assignments = Skills.list_skill_assignments_for_agent(socket.assigns.agent.id)
    assigned_ids = MapSet.new(assignments, & &1.plugin_id)
    skill_summary = Skills.agent_skill_summary(socket.assigns.agent.id, company_id)

    socket
    |> assign(:plugins, plugins)
    |> assign(:assigned_skill_ids, assigned_ids)
    |> assign(:agent_skill_summary, skill_summary)
  end

  defp maybe_default_tab(socket) do
    if socket.assigns[:current_tab], do: socket, else: assign(socket, :current_tab, "dashboard")
  end

  defp maybe_select_file(socket, nil), do: maybe_select_file(socket, @entry_file)
  defp maybe_select_file(socket, ""), do: maybe_select_file(socket, @entry_file)

  defp maybe_select_file(socket, file) do
    files = file_list(socket.assigns.agent)
    file = if file in files, do: file, else: @entry_file

    socket
    |> assign(:selected_file, file)
    |> assign(:selected_file_content, file_content(socket.assigns.agent, file))
    |> assign(:files, files)
  end

  defp maybe_select_run(socket, nil) do
    run = List.first(socket.assigns.recent_runs || [])
    assign(socket, :selected_run, run)
  end

  defp maybe_select_run(socket, run_id) do
    run = Enum.find(socket.assigns.recent_runs || [], &(&1.id == run_id))
    assign(socket, :selected_run, run || List.first(socket.assigns.recent_runs || []))
  end

  defp parse_tab(tab) when tab in @valid_tabs, do: tab
  defp parse_tab(_), do: "dashboard"

  # The page's own links (tabs, files, runs) carry the validated origin, so its
  # "Back to …" stays through them, a reload and the browser's Back.
  defp agent_path(agent_id, nil, []), do: ~p"/agents/#{agent_id}"
  defp agent_path(agent_id, nil, query), do: ~p"/agents/#{agent_id}?#{query}"

  defp agent_path(agent_id, {path, _label}, query),
    do: ~p"/agents/#{agent_id}?#{query ++ [from: path]}"

  defp file_list(%Agent{} = agent) do
    InstructionFiles.list_for_agent(agent)
    |> Enum.map(fn {filename, _content} -> filename end)
  end

  defp file_content(%Agent{} = agent, file) do
    InstructionFiles.get_content(agent, file) || ""
  end

  # ── Configuration form helpers ────────────────────────────────────────

  defp normalize_agent_params(params) do
    params
    |> Map.update("adapter", "claude_code", &normalize_adapter/1)
    |> Map.drop([
      "model",
      "provider",
      "runtime_command",
      "process_preset",
      "process_args",
      "runtime_cwd",
      "openai_chat_endpoint",
      "openclaw_endpoint",
      "openclaw_runtime",
      "openclaw_harness_id",
      "runtime_profile_id",
      "billing_mode",
      "pricing",
      "native"
    ])
    |> normalize_parent_id()
  end

  defp normalize_parent_id(params) do
    case Map.get(params, "parent_id") do
      "" -> Map.put(params, "parent_id", nil)
      _ -> params
    end
  end

  defp current_agent_form_params(socket, overrides) do
    agent = socket.assigns.agent

    %{
      "name" => current_form_value(socket, :name, agent.name),
      "title" => current_form_value(socket, :title, agent.title),
      "role" => current_form_value(socket, :role, agent.role),
      "parent_id" => current_form_value(socket, :parent_id, agent.parent_id),
      "adapter" => socket.assigns[:selected_adapter] || selected_adapter_from_agent(agent),
      "max_concurrent_jobs" =>
        current_form_value(socket, :max_concurrent_jobs, agent.max_concurrent_jobs),
      "instructions" => current_form_value(socket, :instructions, agent.instructions || "")
    }
    |> Map.merge(overrides)
  end

  defp current_form_value(socket, field, fallback) do
    case socket.assigns.form[field].value do
      nil -> fallback
      value -> value
    end
  end

  defp append_instruction_patch(current, patch) do
    current = current |> to_string() |> String.trim()
    marker = "## #{patch.title}"
    block = "#{marker}\n#{patch.body}"

    cond do
      String.contains?(current, marker) or String.contains?(current, patch.body) ->
        current

      current == "" ->
        block

      true ->
        current <> "\n\n" <> block
    end
  end

  defp recommended_patch_count_label(1), do: "1 recommended patch"
  defp recommended_patch_count_label(count), do: "#{count} recommended patches"

  defp maybe_record_config_revision(socket, before_agent, after_agent) do
    if tracked_config_changed?(before_agent, after_agent) do
      case Agents.create_config_revision(after_agent, %{
             created_by_user_id: current_user_id(socket)
           }) do
        {:ok, revision} ->
          {socket, "Configuration saved. Instruction revision v#{revision.version} recorded."}

        {:error, _changeset} ->
          {socket, "Configuration saved, but instruction revision history could not be recorded."}
      end
    else
      {socket, "Configuration saved."}
    end
  end

  defp tracked_config_changed?(before_agent, after_agent) do
    Enum.any?([:role, :adapter, :instructions, :config, :runtime_config], fn field ->
      Map.get(before_agent, field) != Map.get(after_agent, field)
    end)
  end

  defp current_user_id(socket) do
    case socket.assigns[:current_user] do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp env_rows_from(%Agent{} = agent) do
    case RuntimeEnv.from_agent(agent) do
      env when map_size(env) == 0 ->
        [%{key: "", value: ""}]

      env ->
        env
        |> Enum.sort_by(fn {k, _} -> k end)
        |> Enum.map(fn {k, v} -> %{key: k, value: v} end)
    end
  end

  defp env_rows_from_params(params, fallback) do
    case params do
      %{"env_keys" => keys, "env_values" => values}
      when is_map(keys) and is_map(values) ->
        indices =
          keys
          |> Map.keys()
          |> Enum.filter(&env_row_index?/1)
          |> Enum.sort_by(&safe_to_int/1)

        case indices do
          [] -> normalize_env_rows(fallback)
          indices -> Enum.map(indices, fn i -> %{key: keys[i] || "", value: values[i] || ""} end)
        end

      _ ->
        fallback
    end
  end

  defp env_row_index?(i) when is_integer(i), do: i >= 0
  defp env_row_index?(s) when is_binary(s), do: String.match?(s, ~r/^\d+$/)
  defp env_row_index?(_), do: false

  defp safe_to_int(s) when is_binary(s), do: String.to_integer(s)
  defp safe_to_int(s) when is_integer(s), do: s

  defp assign_env_rows_for_profile(socket, profile_id) do
    env_rows = env_rows_with_profile_defaults(profile_id, socket.assigns.env_rows)

    socket
    |> assign(:env_rows, env_rows)
    |> assign(:env_vars, env_map_from_rows(env_rows))
  end

  defp env_rows_with_profile_defaults(profile_id, rows) do
    profile_env =
      profile_id
      |> RuntimeProfiles.runtime_config()
      |> Map.get("env", %{})

    rows = normalize_env_rows(rows)

    case profile_env do
      env when is_map(env) and map_size(env) > 0 ->
        present_keys =
          rows
          |> Enum.map(&String.trim(to_string(&1.key || "")))
          |> Enum.reject(&(&1 == ""))
          |> MapSet.new()

        profile_rows =
          env
          |> Enum.reject(fn {key, _value} -> MapSet.member?(present_keys, key) end)
          |> Enum.sort_by(fn {key, _value} -> key end)
          |> Enum.map(fn {key, value} -> %{key: key, value: value} end)

        profile_rows ++ rows

      _ ->
        rows
    end
  end

  defp normalize_env_rows(rows) do
    case List.wrap(rows) do
      [] -> [%{key: "", value: ""}]
      rows -> rows
    end
  end

  defp build_runtime_config(
         %Agent{runtime_config: existing} = agent,
         rows,
         profile_id,
         billing,
         model
       ) do
    profile_runtime_config = RuntimeProfiles.runtime_config(profile_id)
    profile_env = Map.get(profile_runtime_config, "env", %{})

    env =
      rows
      |> Enum.reject(fn %{key: k} -> String.trim(k) == "" end)
      |> Enum.reduce(%{}, fn %{key: k, value: v}, acc -> Map.put(acc, String.trim(k), v) end)

    (existing || %{})
    # model/command now live in the adapter config the form just saved;
    # leaving stale copies here would override that edit at runtime
    # (Runtime.agent_config/1 merges runtime_config last).
    |> Map.drop(["model", "command", "native"])
    # A Native profile's provider and endpoint live in config; stale overrides
    # here would win at dispatch.
    |> Map.drop(if RuntimeProfiles.native?(profile_id), do: ["provider", "endpoint"], else: [])
    |> Map.merge(profile_runtime_config)
    |> Map.put("env", Map.merge(profile_env, env))
    |> Map.put("profile_id", RuntimeProfiles.normalize_id(profile_id))
    |> put_billing_mode(agent, billing["billing_mode"])
    |> put_model_pricing(model, billing["pricing"])
  end

  # ── Billing fieldset ──
  # Billing lives in runtime_config, which saves keep (config is rebuilt from
  # the runtime profile). Rates are USD per million tokens for one model.

  @rate_keys ~w(input_usd_per_mtok output_usd_per_mtok cached_input_usd_per_mtok)

  # Rates count only for the model they were entered against, so a model or
  # profile change in the same edit cannot carry them to another model.
  defp billing_params(params, model) do
    pricing =
      case params["pricing"] do
        %{"model" => ^model} = rates when is_binary(model) and model != "" ->
          Map.new(@rate_keys, &{&1, rates |> Map.get(&1, "") |> to_string() |> String.trim()})

        _ ->
          nil
      end

    %{"billing_mode" => params["billing_mode"], "pricing" => pricing}
  end

  defp billing_error(%{"pricing" => %{} = rates}) do
    entered = Enum.reject(rates, fn {_key, value} -> value == "" end)

    cond do
      entered == [] ->
        nil

      not Enum.all?(entered, fn {_key, value} -> Pricing.valid_rate?(value) end) ->
        "Billing rates must be zero or positive USD amounts per million tokens."

      rates["input_usd_per_mtok"] == "" or rates["output_usd_per_mtok"] == "" ->
        "Billing needs both an input and an output rate."

      true ->
        nil
    end
  end

  defp billing_error(_billing), do: nil

  defp billing_form(%Agent{config: config, runtime_config: runtime_config}, model, billing) do
    effective = Map.merge(config || %{}, runtime_config || %{})
    rates = model_pricing((runtime_config || %{})["pricing"], model)

    %{
      "billing_mode" =>
        billing["billing_mode"] ||
          if(effective["billing_mode"] == "flat_rate", do: "flat_rate", else: "metered"),
      # The form submits the rates with this model, so they cannot be saved
      # under another one.
      "model" => model,
      "pricing" =>
        billing["pricing"] || Map.new(@rate_keys, &{&1, to_string(Map.get(rates, &1) || "")})
    }
  end

  # A profile or preset change can switch the model: then show the agent's
  # rates for the new model, keeping the selected billing mode.
  defp refresh_billing(socket, model) do
    billing = socket.assigns.billing

    billing =
      if billing["model"] == model, do: billing, else: Map.take(billing, ["billing_mode"])

    assign(socket, :billing, billing_form(socket.assigns.agent, model, billing))
  end

  # Written only when it changes the outcome, so saving an untouched agent
  # changes nothing; "metered" overrides a flat_rate kept in config.
  defp put_billing_mode(runtime_config, _agent, "flat_rate"),
    do: Map.put(runtime_config, "billing_mode", "flat_rate")

  defp put_billing_mode(runtime_config, %Agent{} = agent, "metered") do
    if Map.merge(agent.config || %{}, agent.runtime_config || %{})["billing_mode"] == "flat_rate",
      do: Map.put(runtime_config, "billing_mode", "metered"),
      else: runtime_config
  end

  defp put_billing_mode(runtime_config, _agent, _mode), do: runtime_config

  # All rates blank clears the agent's own rates for the model.
  defp put_model_pricing(runtime_config, model, %{} = rates) do
    rates = rates |> Enum.reject(fn {_key, value} -> value == "" end) |> Map.new()
    pricing = model_pricing_map(runtime_config["pricing"])

    pricing =
      if rates == %{}, do: Map.delete(pricing, model), else: Map.put(pricing, model, rates)

    if pricing == %{},
      do: Map.delete(runtime_config, "pricing"),
      else: Map.put(runtime_config, "pricing", pricing)
  end

  defp put_model_pricing(runtime_config, _model, _rates), do: runtime_config

  defp model_pricing(pricing, model) do
    case model_pricing_map(pricing)[model] do
      %{} = rates -> rates
      _ -> %{}
    end
  end

  defp model_pricing_map(%{} = pricing), do: pricing
  defp model_pricing_map(_pricing), do: %{}

  def billing_rate_fields do
    [
      {"input_usd_per_mtok", "Input"},
      {"output_usd_per_mtok", "Output"},
      {"cached_input_usd_per_mtok", "Cached input"}
    ]
  end

  def billing_rate_placeholder(%Agent{config: config}, model, key),
    do: (config || %{})["pricing"] |> model_pricing(model) |> Map.get(key) |> to_string()

  defp env_map_from_rows(rows) do
    rows
    |> List.wrap()
    |> Enum.reject(fn %{key: key} -> String.trim(to_string(key || "")) == "" end)
    |> Enum.reduce(%{}, fn %{key: key, value: value}, acc ->
      Map.put(acc, String.trim(to_string(key)), to_string(value || ""))
    end)
  end

  defp build_adapter_config(agent, adapter, runtime, profile_id) do
    agent
    |> adapter_config_base(profile_id)
    |> do_build_adapter_config(adapter, runtime)
  end

  defp adapter_config_base(%Agent{config: existing}, profile_id) do
    existing = existing || %{}

    if RuntimeProfiles.custom?(profile_id) do
      existing
    else
      # Billing set outside the form survives the profile rebuild. Rates merge
      # per model, so the profile's own rates are kept beside the agent's.
      profile = RuntimeProfiles.config(profile_id)
      base = Map.merge(profile, Map.take(existing, ["billing_mode"]))
      pricing = Map.merge(map_or_empty(profile["pricing"]), map_or_empty(existing["pricing"]))

      if pricing == %{}, do: base, else: Map.put(base, "pricing", pricing)
    end
  end

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_value), do: %{}

  defp do_build_adapter_config(config, "codex", runtime) do
    config
    |> Map.put("provider", "openai-codex")
    |> put_clean("model", runtime.model)
  end

  defp do_build_adapter_config(config, "claude_code", runtime) do
    config
    |> put_clean("command", runtime.command)
  end

  defp do_build_adapter_config(config, "cursor", runtime) do
    config
    |> put_clean("command", runtime.command)
    |> put_clean("model", runtime.model)
  end

  defp do_build_adapter_config(config, "openclaw", runtime) do
    config
    |> put_clean("provider", runtime.provider)
    |> put_clean("model", runtime.model)
    |> put_clean("endpoint", runtime.openclaw_endpoint)
    |> put_clean("agent_runtime", runtime.openclaw_runtime)
    |> put_clean("harness_id", runtime.openclaw_harness_id)
  end

  defp do_build_adapter_config(config, "openai_chat", runtime) do
    config
    |> put_clean("model", runtime.model)
    |> put_clean("endpoint", runtime.openai_chat_endpoint)
  end

  defp do_build_adapter_config(config, "process", runtime) do
    preset_defaults = RuntimeOptions.process_defaults(runtime.process_preset)
    config = if runtime[:clear_cwd?], do: Map.delete(config, "cwd"), else: config

    config
    |> Map.merge(preset_defaults)
    |> put_clean("process_preset", runtime.process_preset)
    |> put_clean("provider", runtime.provider)
    |> put_clean("model", runtime.model)
    |> put_clean("command", runtime.command)
    |> put_clean("args", args_from_text(runtime.process_args))
    |> put_clean("cwd", runtime.cwd)
  end

  defp do_build_adapter_config(config, _adapter, _runtime), do: config

  defp preflight_config(config, adapter, env_vars, secret_keys) do
    config
    |> put_preflight_api_key(adapter, env_vars, secret_keys)
  end

  defp put_preflight_api_key(config, "codex", env_vars, secret_keys) do
    config
    |> put_preflight_key("api_key", env_first(env_vars, ["OPENAI_API_KEY", "CODEX_API_KEY"]))
    |> maybe_mark_secret_key("api_key", secret_keys, ["OPENAI_API_KEY", "CODEX_API_KEY"])
  end

  defp put_preflight_api_key(config, "claude_code", env_vars, secret_keys) do
    config
    |> put_preflight_key("api_key", env_first(env_vars, ["ANTHROPIC_API_KEY"]))
    |> maybe_mark_secret_key("api_key", secret_keys, ["ANTHROPIC_API_KEY"])
  end

  defp put_preflight_api_key(config, "openclaw", env_vars, secret_keys) do
    config
    |> put_preflight_key("api_key", env_first(env_vars, ["OPENCLAW_API_KEY"]))
    |> maybe_mark_secret_key("api_key", secret_keys, ["OPENCLAW_API_KEY"])
  end

  defp put_preflight_api_key(config, "openai_chat", env_vars, secret_keys) do
    keys = openai_chat_credential_keys(config)

    config
    |> put_preflight_key("api_key", env_first(env_vars, keys))
    |> maybe_mark_secret_key("api_key", secret_keys, keys)
  end

  defp put_preflight_api_key(config, "agrenting", env_vars, secret_keys) do
    config
    |> put_preflight_key("api_key", env_first(env_vars, ["AGRENTING_API_KEY"]))
    |> put_preflight_key("base_url", env_first(env_vars, ["AGRENTING_URL"]))
    |> maybe_mark_secret_key("api_key", secret_keys, ["AGRENTING_API_KEY"])
  end

  defp put_preflight_api_key(config, _adapter, _env_vars, _secret_keys), do: config

  defp put_preflight_key(config, _key, value) when value in [nil, ""], do: config
  defp put_preflight_key(config, key, value), do: Map.put(config, key, value)

  defp maybe_mark_secret_key(config, key, secret_keys, required_keys) do
    if Enum.any?(required_keys, &(&1 in normalize_secret_keys(secret_keys))) do
      Map.put_new(config, key, "__encrypted_secret_available__")
    else
      config
    end
  end

  defp env_first(env_vars, keys) do
    Enum.find_value(keys, fn key ->
      value = Map.get(env_vars || %{}, key)
      if value in [nil, ""], do: nil, else: value
    end)
  end

  defp openai_chat_credential_keys(runtime_or_config) do
    endpoint = runtime_or_config |> runtime_value(:endpoint) |> to_string() |> String.downcase()
    model = runtime_or_config |> runtime_value(:model) |> to_string() |> String.downcase()

    cond do
      String.contains?(endpoint, "llmotions") ->
        ["LLMOTIONS_API_KEY", "OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY"]

      String.contains?(endpoint, "dashscope") or String.starts_with?(model, "qwen") ->
        ["DASHSCOPE_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]

      true ->
        ["OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]
    end
  end

  defp runtime_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, to_string(key))
  end

  defp runtime_value(_map, _key), do: nil

  defp openai_chat_secret_setup_path(runtime_or_config) do
    key = runtime_or_config |> openai_chat_credential_keys() |> List.first()

    "/settings/secrets?" <>
      URI.encode_query(%{
        "key" => key,
        "scope" => "company",
        "description" => "#{key} for OpenAI-compatible chat runtime"
      })
  end

  defp put_clean(map, _key, value) when value in [nil, "", []], do: map
  defp put_clean(map, key, value), do: Map.put(map, key, value)

  defp selected_adapter_from_params(params, agent, profile_id) do
    fallback =
      params
      |> Map.get("adapter")
      |> case do
        nil -> selected_adapter_from_agent(agent)
        adapter -> normalize_adapter(adapter)
      end

    profile_id
    |> RuntimeProfiles.adapter_for(fallback)
    |> normalize_adapter()
  end

  defp selected_profile_from_params(params, agent) do
    params
    |> Map.get("runtime_profile_id")
    |> case do
      nil -> RuntimeProfiles.from_agent(agent)
      profile_id -> RuntimeProfiles.normalize_id(profile_id)
    end
  end

  defp selected_adapter_from_agent(%Agent{adapter: nil}), do: "claude_code"

  defp selected_adapter_from_agent(%Agent{adapter: adapter}),
    do: adapter |> to_string() |> normalize_adapter()

  defp assign_runtime_form(socket, runtime) do
    socket
    |> assign(:runtime_model, runtime.model)
    |> assign(:runtime_provider, runtime.provider)
    |> assign(:runtime_command, runtime.command)
    |> assign(:process_preset, runtime.process_preset)
    |> assign(:process_args, runtime.process_args)
    |> assign(:runtime_cwd, runtime.cwd)
    |> assign(:openai_chat_endpoint, runtime.openai_chat_endpoint)
    |> assign(:openclaw_endpoint, runtime.openclaw_endpoint)
    |> assign(:openclaw_runtime, runtime.openclaw_runtime)
    |> assign(:openclaw_harness_id, runtime.openclaw_harness_id)
  end

  defp assign_runtime_profile(socket, profile_id) do
    profile_id = RuntimeProfiles.normalize_id(profile_id)

    socket
    |> assign(:runtime_profiles, RuntimeProfiles.all())
    |> assign(:selected_runtime_profile_id, profile_id)
    |> assign(:runtime_profile, RuntimeProfiles.get!(profile_id))
  end

  defp runtime_form_from_params(params, %Agent{} = agent, profile_id) do
    selected_adapter = selected_adapter_from_params(params, agent, profile_id)
    fallback = runtime_form_fallback(agent, selected_adapter, profile_id)

    if RuntimeProfiles.custom?(profile_id) do
      process_preset = param_string(params, "process_preset", fallback.process_preset)
      preset_defaults = RuntimeOptions.process_defaults(process_preset)

      provider =
        params
        |> param_string("provider", fallback.provider)
        |> default_process_value(selected_adapter, fallback.provider, preset_defaults["provider"])
        |> default_runtime_provider(selected_adapter)

      command =
        params
        |> param_string("runtime_command", fallback.command)
        |> default_process_value(selected_adapter, fallback.command, preset_defaults["command"])

      cwd = param_string(params, "runtime_cwd", fallback.cwd)

      %{
        model: param_string(params, "model", fallback.model),
        provider: provider,
        command: command,
        process_preset: process_preset,
        process_args: param_string(params, "process_args", fallback.process_args),
        cwd: cwd,
        clear_cwd?: is_binary(params["runtime_cwd"]) and cwd == "",
        openai_chat_endpoint:
          param_string(params, "openai_chat_endpoint", fallback.openai_chat_endpoint),
        openclaw_endpoint: param_string(params, "openclaw_endpoint", fallback.openclaw_endpoint),
        openclaw_runtime: param_string(params, "openclaw_runtime", fallback.openclaw_runtime),
        openclaw_harness_id:
          param_string(params, "openclaw_harness_id", fallback.openclaw_harness_id)
      }
      |> maybe_default_runtime_model(selected_adapter, provider, process_preset)
    else
      fallback
    end
  end

  defp runtime_form_fallback(agent, selected_adapter, profile_id) do
    if RuntimeProfiles.custom?(profile_id) do
      runtime_form_from_agent(agent)
    else
      RuntimeProfiles.config(profile_id)
      |> runtime_form_from_config(selected_adapter)
    end
  end

  defp runtime_form_from_assigns(assigns) do
    %{
      model: assigns[:runtime_model] || "",
      provider: assigns[:runtime_provider] || "",
      command: assigns[:runtime_command] || "",
      process_preset: assigns[:process_preset] || RuntimeOptions.process_default_preset(),
      process_args: assigns[:process_args] || "",
      cwd: assigns[:runtime_cwd] || "",
      openai_chat_endpoint: assigns[:openai_chat_endpoint] || "",
      openclaw_endpoint: assigns[:openclaw_endpoint] || "",
      openclaw_runtime: assigns[:openclaw_runtime] || "subagent",
      openclaw_harness_id: assigns[:openclaw_harness_id] || ""
    }
  end

  defp runtime_form_from_agent(%Agent{
         config: config,
         runtime_config: runtime_config,
         adapter: adapter
       }) do
    # Mirror Cympho.Runtime.agent_config/1, where runtime_config overrides
    # config at execution time (onboarding writes model/command there). The
    # form must show the merged view or it displays a model the agent
    # doesn't actually run.
    config = Map.merge(config || %{}, adapter_overrides_from_runtime(runtime_config))
    adapter = adapter |> to_string() |> normalize_adapter()
    runtime_form_from_config(config, adapter)
  end

  defp adapter_overrides_from_runtime(runtime_config) do
    Map.take(runtime_config || %{}, ["model", "command"])
  end

  defp runtime_form_from_config(config, adapter) do
    config = config || %{}
    provider = config["provider"] || default_provider(adapter)
    process_preset = config["process_preset"] || RuntimeOptions.process_default_preset()

    %{
      model: config["model"] || default_model(adapter, provider),
      provider: provider,
      command: config["command"] || default_command(adapter, process_preset),
      process_preset: process_preset,
      process_args: args_to_text(config["args"]),
      cwd: config["cwd"] || "",
      openai_chat_endpoint: if(adapter == "openai_chat", do: config["endpoint"] || "", else: ""),
      openclaw_endpoint: if(adapter == "openclaw", do: config["endpoint"] || "", else: ""),
      openclaw_runtime: config["agent_runtime"] || "subagent",
      openclaw_harness_id: config["harness_id"] || ""
    }
  end

  defp maybe_default_runtime_model(%{model: model} = runtime, "codex", _provider, _preset)
       when is_binary(model) and model != "",
       do: runtime

  defp maybe_default_runtime_model(runtime, adapter, provider, process_preset) do
    valid_models =
      adapter
      |> runtime_model_options(provider, process_preset)
      |> Enum.map(fn {_label, value} -> value end)

    if runtime.model in [nil, ""] or
         (valid_models != [] and runtime.model not in valid_models) do
      %{runtime | model: default_model(adapter, provider, process_preset)}
    else
      runtime
    end
  end

  defp runtime_model_options("codex", _provider, _preset),
    do: Cympho.Adapters.CodexAdapter.model_options()

  defp runtime_model_options("cursor", _provider, _preset),
    do: RuntimeOptions.cursor_model_options()

  defp runtime_model_options("openclaw", provider, _preset),
    do: RuntimeOptions.openclaw_model_options(provider)

  defp runtime_model_options("openai_chat", _provider, _preset), do: []

  defp runtime_model_options("process", provider, _preset),
    do: RuntimeOptions.process_model_options(provider)

  defp runtime_model_options(_adapter, _provider, _preset), do: []

  defp default_provider("openclaw"), do: RuntimeOptions.openclaw_default_provider()
  defp default_provider("process"), do: ""
  defp default_provider("codex"), do: "openai-codex"
  defp default_provider(_), do: ""

  defp default_runtime_provider(provider, "openclaw") when provider in [nil, ""],
    do: RuntimeOptions.openclaw_default_provider()

  defp default_runtime_provider(provider, _adapter), do: provider || ""

  defp default_process_value(value, "process", stale_value, preset_value)
       when value in [nil, "", stale_value],
       do: preset_value || value || ""

  defp default_process_value(value, _adapter, _stale_value, _preset_value), do: value || ""

  defp default_model("codex", _provider), do: Cympho.Adapters.CodexAdapter.default_model()
  defp default_model("cursor", _provider), do: RuntimeOptions.cursor_default_model()
  defp default_model("openai_chat", _provider), do: "qwen3.7-plus"
  defp default_model("openclaw", provider), do: RuntimeOptions.openclaw_default_model(provider)
  defp default_model("process", provider), do: default_model("process", provider, nil)
  defp default_model(_, _provider), do: ""

  defp default_model("process", provider, _preset) do
    provider
    |> RuntimeOptions.process_model_options()
    |> List.first()
    |> case do
      {_label, value} -> value
      nil -> ""
    end
  end

  defp default_model(adapter, provider, _preset), do: default_model(adapter, provider)

  defp default_command("cursor", _preset), do: "agent"

  defp default_command("process", preset),
    do: RuntimeOptions.process_defaults(preset)["command"] || ""

  defp default_command(_, _preset), do: ""

  defp param_string(params, key, fallback) do
    case Map.get(params, key) do
      value when is_binary(value) -> String.trim(value)
      _ -> fallback || ""
    end
  end

  defp args_from_text(nil), do: []
  defp args_from_text(""), do: []

  defp args_from_text(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp args_to_text(args) when is_list(args), do: Enum.join(args, "\n")
  defp args_to_text(_), do: ""

  defp permissions_from_params(%{"permissions" => params}, fallback) when is_map(params) do
    permissions =
      params
      |> Enum.reject(fn {key, _value} -> unused_permission_key?(key) end)
      |> Map.new(fn {k, v} -> {to_string(k), truthy?(v)} end)

    Map.merge(fallback, permissions)
  end

  defp permissions_from_params(_params, fallback), do: fallback

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?("on"), do: true
  defp truthy?("1"), do: true
  defp truthy?(1), do: true
  defp truthy?(values) when is_list(values), do: Enum.any?(values, &truthy?/1)
  defp truthy?(_), do: false

  defp normalise_permissions(nil), do: %{}

  defp normalise_permissions(map) when is_map(map) do
    map
    |> Enum.reject(fn {key, _value} -> unused_permission_key?(key) end)
    |> Map.new(fn {k, v} -> {to_string(k), !!v} end)
  end

  defp unused_permission_key?(key), do: String.starts_with?(to_string(key), "_unused_")

  defp reports_to_options(%{id: company_id}, exclude_id) do
    company_id
    |> Agents.list_agents_by_company()
    |> Enum.reject(&(&1.id == exclude_id))
    |> Enum.map(fn agent ->
      label = if agent.title, do: "#{agent.name} · #{agent.title}", else: agent.name
      {label, agent.id}
    end)
    |> then(&[{"— No manager —", ""} | &1])
  end

  defp reports_to_options(_, _), do: [{"— No manager —", ""}]

  defp normalize_adapter(nil), do: "claude_code"
  defp normalize_adapter(""), do: "claude_code"
  defp normalize_adapter("anthropic"), do: "claude_code"
  defp normalize_adapter("claude"), do: "claude_code"
  defp normalize_adapter(value), do: value

  # ── View helpers ──────────────────────────────────────────────────────

  def role_options do
    Agent.role_options()
    |> Enum.map(fn role -> {role_label(role), to_string(role)} end)
  end

  def adapter_options do
    Agents.adapter_options()
    |> Enum.map(fn adapter -> {adapter_label_human(adapter), to_string(adapter)} end)
  end

  def runtime_profile_options, do: RuntimeProfiles.options()

  def codex_model_options(current_model \\ nil) do
    options = Cympho.Adapters.CodexAdapter.model_options()
    current_model = current_model |> to_string() |> String.trim()

    if current_model != "" and
         Enum.all?(options, fn {_label, value} -> value != current_model end) do
      options ++ [{"#{current_model} (custom)", current_model}]
    else
      options
    end
  end

  def cursor_model_options, do: RuntimeOptions.cursor_model_options()
  def openclaw_provider_options, do: RuntimeOptions.openclaw_provider_options()
  def openclaw_provider_model_options, do: RuntimeOptions.openclaw_provider_model_options()
  def openclaw_model_options(provider), do: RuntimeOptions.openclaw_model_options(provider)
  def process_preset_options, do: RuntimeOptions.process_preset_options()
  def process_provider_options, do: RuntimeOptions.process_provider_options()
  def process_provider_model_options, do: RuntimeOptions.process_provider_model_options()
  def process_model_options(provider), do: RuntimeOptions.process_model_options(provider)
  def runtime_profile_summary(profile), do: RuntimeProfiles.summary_value(profile)
  def quick_runtime_presets, do: RuntimeProfiles.quick_presets()

  def render_markdown(text), do: Markdown.to_html(text)

  def health_status_label(:healthy), do: "Healthy"
  def health_status_label(:degraded), do: "Degraded"
  def health_status_label(:unhealthy), do: "Unhealthy"
  def health_status_label(:unavailable), do: "Unavailable"
  def health_status_label(:unknown), do: "Unknown"
  def health_status_label(_), do: "Unknown"

  def status_label(:idle), do: "idle"
  def status_label(:running), do: "running"
  def status_label(:error), do: "error"
  def status_label(:sleeping), do: "sleeping"
  def status_label(:offline), do: "offline"
  def status_label(:paused), do: "paused"
  def status_label(other), do: other |> to_string()

  def status_dot_class(:running), do: "bg-brand"
  def status_dot_class(:active), do: "bg-success"
  def status_dot_class(:idle), do: "bg-amber-300"
  def status_dot_class(:error), do: "bg-red-400"
  def status_dot_class(status) when status in [:sleeping, :paused], do: "bg-amber-300/60"
  def status_dot_class(_), do: "bg-gray-500"

  def role_label(role), do: Agent.role_label(role)

  def wake_reason_label("issue_commented"), do: "Comment received"
  def wake_reason_label("issue_comment_mentioned"), do: "Mentioned in comment"
  def wake_reason_label("issue_blockers_resolved"), do: "Blockers resolved"
  def wake_reason_label("issue_children_completed"), do: "Children completed"
  def wake_reason_label(_), do: "Unknown"

  def format_relative(nil), do: "—"

  def format_relative(%DateTime{} = dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      diff < 604_800 -> "#{div(diff, 86_400)}d ago"
      true -> Calendar.strftime(dt, "%b %d")
    end
  end

  def format_relative(_), do: "—"

  def issue_status_label(status) when is_atom(status) do
    status |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  def issue_status_label(_), do: "—"

  def issue_status_class(:done), do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"
  def issue_status_class(:in_progress), do: "border-amber-500/25 bg-amber-500/10 text-amber-300"
  def issue_status_class(:in_review), do: "border-violet-500/25 bg-violet-500/10 text-violet-300"
  def issue_status_class(:blocked), do: "border-brand/25 bg-brand/10 text-brand"
  def issue_status_class(:cancelled), do: "border-border bg-surface text-text-quaternary"
  def issue_status_class(_), do: "border-border bg-surface text-text-secondary"

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :tone, :atom, default: :neutral

  def skill_loadout_metric(assigns) do
    ~H"""
    <div class="rounded-md border border-border bg-canvas px-3 py-2">
      <p class={"font-mono text-lg font-590 leading-none #{skill_metric_text(@tone)}"}>
        {@value}
      </p>
      <p class="mt-1 text-[10px] font-590 uppercase tracking-[0.1em] text-text-quaternary">
        {@label}
      </p>
    </div>
    """
  end

  def skill_loadout_badge(:critical), do: "border-red-500/25 bg-red-500/10 text-red-300"
  def skill_loadout_badge(:warning), do: "border-amber-500/25 bg-amber-500/10 text-amber-300"

  def skill_loadout_badge(:healthy),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  def skill_loadout_badge(:empty), do: "border-border bg-surface text-text-tertiary"
  def skill_loadout_badge(_), do: "border-border bg-surface text-text-tertiary"

  def skill_metric_text(:critical), do: "text-red-300"
  def skill_metric_text(:warning), do: "text-amber-300"
  def skill_metric_text(:ok), do: "text-emerald-300"
  def skill_metric_text(_), do: "text-text-primary"

  def skill_next_action_class(:critical), do: "border-red-500/25 bg-red-500/10 text-red-100"
  def skill_next_action_class(:warning), do: "border-amber-500/25 bg-amber-500/10 text-amber-100"

  def skill_next_action_class(:ok),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-100"

  def skill_next_action_class(_), do: "border-border bg-surface text-text-secondary"

  def skill_next_action_path(%{key: :install_first_skill}), do: "/plugins/marketplace"

  def skill_next_action_path(%{key: key})
      when key in [:repair_assigned_skills, :scope_assigned_capabilities], do: "/plugins"

  def skill_next_action_path(_action), do: "#agent-skill-library"

  def agent_skill_prompt_label(plugin, assigned_ids) do
    assigned? = MapSet.member?(assigned_ids, plugin.id)

    cond do
      not assigned? -> "Not assigned"
      plugin_manifest_error?(plugin) -> "Repair before prompt"
      inactive_plugin?(plugin) -> "Assigned inactive"
      true -> "Prompt-ready"
    end
  end

  def agent_skill_prompt_class(plugin, assigned_ids) do
    assigned? = MapSet.member?(assigned_ids, plugin.id)

    cond do
      not assigned? -> "border-border bg-surface text-text-quaternary"
      plugin_manifest_error?(plugin) -> "border-red-500/20 bg-red-500/10 text-red-300"
      inactive_plugin?(plugin) -> "border-amber-500/20 bg-amber-500/10 text-amber-300"
      true -> "border-emerald-500/20 bg-emerald-500/10 text-emerald-300"
    end
  end

  def plugin_capability_count(%{capabilities: capabilities}) when is_list(capabilities),
    do: length(capabilities)

  def plugin_capability_count(_plugin), do: 0

  def plugin_status_label(nil), do: "Unknown"

  def plugin_status_label(status) do
    status
    |> to_string()
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  def plugin_status_class("active"),
    do: "border-emerald-500/20 bg-emerald-500/10 text-emerald-300"

  def plugin_status_class("installed"), do: "border-blue-500/20 bg-blue-500/10 text-blue-300"
  def plugin_status_class("disabled"), do: "border-border bg-subtle text-text-tertiary"
  def plugin_status_class("error"), do: "border-red-500/20 bg-red-500/10 text-red-300"
  def plugin_status_class(_), do: "border-border bg-surface text-text-tertiary"

  defp inactive_plugin?(plugin), do: !plugin.enabled or plugin.status == "disabled"
  defp plugin_manifest_error?(%{status: "error"}), do: true

  defp plugin_manifest_error?(%{manifest_errors: errors}) when is_map(errors),
    do: map_size(errors) > 0

  defp plugin_manifest_error?(_plugin), do: false

  def run_status_class("succeeded"),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  def run_status_class("completed"),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  def run_status_class("failed"), do: "border-brand/25 bg-brand/10 text-brand"
  def run_status_class("cancelled"), do: "border-border bg-surface text-text-quaternary"
  def run_status_class("running"), do: "border-brand/30 bg-brand/10 text-brand"
  def run_status_class("pending"), do: "border-border bg-surface text-text-secondary"
  def run_status_class("queued"), do: "border-border bg-surface text-text-secondary"
  def run_status_class(_), do: "border-border bg-surface text-text-secondary"

  def run_dot_class("succeeded"), do: "bg-emerald-400"
  def run_dot_class("completed"), do: "bg-emerald-400"
  def run_dot_class("failed"), do: "bg-brand"
  def run_dot_class("cancelled"), do: "bg-gray-500"
  def run_dot_class("running"), do: "bg-brand"
  def run_dot_class("pending"), do: "bg-amber-300"
  def run_dot_class("queued"), do: "bg-amber-300"
  def run_dot_class(_), do: "bg-gray-400"

  defp adapter_error_for_run(run), do: AdapterError.from_run(run)

  # ── Simple-mode run history ─────────────────────────────────────
  # Advanced shows a run as a record (id, adapter, tokens, timings).
  # Simple shows it as something that happened: did it work, what was
  # it, when. Everything else stays on the advanced master/detail.

  def simple_run_icon(status) when status in ["succeeded", "completed"],
    do: "hero-check-circle-mini"

  def simple_run_icon("failed"), do: "hero-exclamation-triangle-mini"
  def simple_run_icon("cancelled"), do: "hero-no-symbol-mini"
  def simple_run_icon("running"), do: "hero-play-circle-mini"
  def simple_run_icon(status) when status in ["pending", "queued"], do: "hero-clock-mini"
  def simple_run_icon(_), do: "hero-information-circle-mini"

  def simple_run_tone_class(status) when status in ["succeeded", "completed"],
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  def simple_run_tone_class("failed"), do: "border-brand/30 bg-brand/10 text-brand"
  def simple_run_tone_class("running"), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"

  def simple_run_tone_class(status) when status in ["pending", "queued"],
    do: "border-amber-400/25 bg-amber-400/10 text-amber-300"

  def simple_run_tone_class(_), do: "border-border bg-surface text-text-tertiary"

  def simple_run_headline(run) do
    case run.status do
      s when s in ["succeeded", "completed"] -> "Finished a task"
      "failed" -> "Tried and failed"
      "cancelled" -> "Stopped early"
      "running" -> "Working on something now"
      s when s in ["pending", "queued"] -> "Waiting to start"
      _ -> "Did something"
    end
  end

  # Prefer the agent's own summary of the turn; fall back to a plain reason
  # when the run failed, so a failure row is never just a red icon.
  def simple_run_detail(run, adapter_error) do
    summary = run.continuation_summary

    cond do
      is_binary(summary) and String.trim(summary) != "" ->
        String.slice(String.trim(summary), 0, 160)

      adapter_error ->
        simple_adapter_error_reason(adapter_error.category)

      true ->
        nil
    end
  end

  defp simple_adapter_error_reason(:missing_binary), do: "The tool it needs isn't installed."
  defp simple_adapter_error_reason(:missing_credentials), do: "It has no key to sign in with."
  defp simple_adapter_error_reason(:auth_failed), do: "Its sign-in was rejected."
  defp simple_adapter_error_reason(:quota_exceeded), do: "The AI account is out of credit."
  defp simple_adapter_error_reason(:rate_limited), do: "The AI provider asked us to slow down."
  defp simple_adapter_error_reason(:provider_unavailable), do: "The AI provider was unreachable."
  defp simple_adapter_error_reason(:timeout), do: "It took too long and gave up."
  defp simple_adapter_error_reason(:runtime_blocked), do: "Something is blocking it from running."
  defp simple_adapter_error_reason(:malformed_output), do: "Its answer came back garbled."
  defp simple_adapter_error_reason(:action_contract_failed), do: "It asked for something invalid."
  defp simple_adapter_error_reason(:no_output), do: "It finished without saying anything."
  defp simple_adapter_error_reason(:nonzero_exit), do: "The tool it runs stopped with an error."
  defp simple_adapter_error_reason(_), do: "Something went wrong on the way to the AI provider."

  defp adapter_health_check(adapter, config) do
    adapter = normalize_adapter(adapter)

    case AdapterRegistry.lookup(String.to_existing_atom(adapter)) do
      {:ok, module} ->
        result = module.health_check(config || %{})
        health_check_result(adapter, result)

      :error ->
        health_check_result(adapter, %{
          status: :unhealthy,
          message: "Adapter is not registered",
          checked_at: DateTime.utc_now()
        })
    end
  rescue
    ArgumentError ->
      health_check_result(adapter, %{
        status: :unhealthy,
        message: "Adapter is not registered",
        checked_at: DateTime.utc_now()
      })

    error ->
      health_check_result(adapter, %{
        status: :unhealthy,
        message: Exception.message(error),
        checked_at: DateTime.utc_now()
      })
  end

  defp health_check_result(adapter, result) when is_map(result) do
    status = normalize_health_check_status(result[:status] || result["status"])
    message = result[:message] || result["message"] || "Health check completed."

    error =
      if status == :healthy, do: nil, else: AdapterError.normalize(message, adapter: adapter)

    %{
      status: status,
      label: health_check_status_label(status),
      adapter: adapter_label_human(adapter),
      message: message,
      checked_at: result[:checked_at] || result["checked_at"] || DateTime.utc_now(),
      error: error
    }
  end

  defp normalize_health_check_status(:healthy), do: :healthy
  defp normalize_health_check_status(:degraded), do: :degraded
  defp normalize_health_check_status(:unhealthy), do: :unavailable
  defp normalize_health_check_status(:unavailable), do: :unavailable
  defp normalize_health_check_status("healthy"), do: :healthy
  defp normalize_health_check_status("degraded"), do: :degraded
  defp normalize_health_check_status("unhealthy"), do: :unavailable
  defp normalize_health_check_status("unavailable"), do: :unavailable
  defp normalize_health_check_status(_), do: :unavailable

  defp health_check_status_label(:healthy), do: "Passed"
  defp health_check_status_label(:degraded), do: "Needs attention"
  defp health_check_status_label(:unavailable), do: "Blocked"
  defp health_check_status_label(_), do: "Unknown"

  defp health_check_badge_class(:healthy),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  defp health_check_badge_class(:degraded),
    do: "border-amber-500/25 bg-amber-500/10 text-amber-300"

  defp health_check_badge_class(:unavailable),
    do: "border-brand/25 bg-brand/10 text-brand"

  defp health_check_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  defp adapter_error_category_label(:missing_binary), do: "Missing command"
  defp adapter_error_category_label(:missing_credentials), do: "Missing credentials"
  defp adapter_error_category_label(:auth_failed), do: "Auth failed"
  defp adapter_error_category_label(:timeout), do: "Timeout"
  defp adapter_error_category_label(:runtime_blocked), do: "Runtime blocked"
  defp adapter_error_category_label(:malformed_output), do: "Malformed output"
  defp adapter_error_category_label(:action_contract_failed), do: "Action contract"
  defp adapter_error_category_label(:no_output), do: "No output"
  defp adapter_error_category_label(:nonzero_exit), do: "Non-zero exit"
  defp adapter_error_category_label(_), do: "Unclassified"

  defp adapter_error_badge_class(:missing_binary),
    do: "border-amber-500/30 bg-amber-500/10 text-amber-200"

  defp adapter_error_badge_class(:missing_credentials),
    do: "border-amber-500/30 bg-amber-500/10 text-amber-200"

  defp adapter_error_badge_class(:auth_failed),
    do: "border-brand/30 bg-brand/10 text-brand"

  defp adapter_error_badge_class(:timeout),
    do: "border-yellow-500/30 bg-yellow-500/10 text-yellow-200"

  defp adapter_error_badge_class(:runtime_blocked),
    do: "border-amber-500/30 bg-amber-500/10 text-amber-200"

  defp adapter_error_badge_class(:malformed_output),
    do: "border-violet-500/30 bg-violet-500/10 text-violet-200"

  defp adapter_error_badge_class(:action_contract_failed),
    do: "border-amber-500/30 bg-amber-500/10 text-amber-200"

  defp adapter_error_badge_class(:no_output),
    do: "border-border bg-surface text-text-tertiary"

  defp adapter_error_badge_class(:nonzero_exit),
    do: "border-brand/30 bg-brand/10 text-brand"

  defp adapter_error_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  @sensitive_substrings ~w(TOKEN SECRET PASSWORD API_KEY AUTH)

  def mask_secret_like(key, value) when is_binary(key) and is_binary(value) do
    upper = String.upcase(key)

    if Enum.any?(@sensitive_substrings, &String.contains?(upper, &1)) do
      mask(value)
    else
      value
    end
  end

  def mask_secret_like(_key, value), do: to_string(value)

  defp mask(value) when is_binary(value) do
    case String.length(value) do
      n when n <= 4 -> "••••"
      _ -> String.slice(value, 0, 4) <> "••••" <> String.slice(value, -4, 4)
    end
  end

  def health_pill_class(:healthy), do: "border-success/25 bg-success/10 text-success"
  def health_pill_class(:degraded), do: "border-amber-500/25 bg-amber-500/10 text-amber-300"
  def health_pill_class(:unhealthy), do: "border-brand/25 bg-brand/10 text-brand"
  def health_pill_class(:unavailable), do: "border-border bg-surface text-text-quaternary"
  def health_pill_class(_), do: "border-border bg-surface text-text-secondary"

  defp agent_command_summary(
         agent,
         readiness,
         studio,
         recent_issues,
         wake_history,
         latest_run,
         from
       ) do
    active_count = count_status(recent_issues, [:in_progress])
    review_count = count_status(recent_issues, [:in_review])
    queued_count = count_status(recent_issues, [:todo, :backlog])
    wake_count = length(List.wrap(wake_history))

    action =
      cond do
        readiness.status in [:command_not_found, :missing_config] ->
          %{
            tone: :attention,
            label: "Fix runtime",
            detail: readiness.summary,
            path: agent_path(agent.id, from, tab: "configuration") <> "#agent-runtime-profile"
          }

        readiness.status == :spending_limit ->
          %{
            tone: :attention,
            label: "Set billing",
            detail: readiness.summary,
            path: agent_path(agent.id, from, tab: "configuration") <> "#agent-billing"
          }

        studio.status in [:attention, :weak] or studio.score < 70 ->
          %{
            tone: :attention,
            label: "Tune guide",
            detail: studio.summary,
            path: agent_path(agent.id, from, tab: "configuration") <> "#agent-instruction-studio"
          }

        review_count > 0 ->
          %{
            tone: :review,
            label: "Review work",
            detail:
              "#{review_count} issue#{plural_suffix(review_count)} waiting on acceptance or evidence.",
            path: issue_query_path(%{assignee_id: agent.id, status: "in_review"})
          }

        active_count > 0 ->
          %{
            tone: :active,
            label: "Observe runs",
            detail:
              "#{active_count} active issue#{plural_suffix(active_count)} assigned to this agent.",
            path: agent_path(agent.id, from, tab: "runs")
          }

        queued_count > 0 ->
          %{
            tone: :ready,
            label: "Dispatch queue",
            detail:
              "#{queued_count} queued issue#{plural_suffix(queued_count)} ready for this agent.",
            path: issue_query_path(%{assignee_id: agent.id})
          }

        true ->
          %{
            tone: :steady,
            label: "Ready for work",
            detail: "Nothing assigned right now — give it something to do.",
            path: "/issues/new?assignee_id=#{agent.id}"
          }
      end

    %{
      readiness: readiness,
      studio: studio,
      action: action,
      active_count: active_count,
      review_count: review_count,
      queued_count: queued_count,
      wake_count: wake_count,
      latest_run_status: latest_run && latest_run.status
    }
  end

  defp prompt_guide_next_steps(studio) do
    audits =
      studio
      |> Map.get(:audits, [])
      |> Enum.map(&Map.merge(&1, %{kind: "Audit"}))

    scenarios =
      studio
      |> Map.get(:scenarios, [])
      |> Enum.map(&Map.merge(&1, %{kind: "Scenario"}))

    (audits ++ scenarios)
    |> Enum.filter(&(&1.status in [:attention, :weak]))
    |> Enum.sort_by(&prompt_guide_sort_key/1)
    |> Enum.uniq_by(& &1.key)
    |> Enum.take(3)
  end

  defp prompt_guide_sort_key(%{status: status, key: key, label: label}) do
    {prompt_status_rank(status), prompt_key_rank(key), to_string(label)}
  end

  defp prompt_status_rank(:attention), do: 0
  defp prompt_status_rank(:weak), do: 1
  defp prompt_status_rank(_status), do: 2

  defp prompt_key_rank(:guardrail_conflicts), do: 0
  defp prompt_key_rank(:custom_override_coverage), do: 1
  defp prompt_key_rank(:operating_loop), do: 2
  defp prompt_key_rank(:memory_discipline), do: 3
  defp prompt_key_rank(:mission_alignment), do: 4
  defp prompt_key_rank(_key), do: 5

  defp prompt_patch_summary(studio) do
    pending =
      studio
      |> Map.get(:patches, [])
      |> Enum.reject(&Map.get(&1, :present?))

    labels =
      pending
      |> Enum.take(2)
      |> Enum.map(& &1.title)

    %{
      count: length(pending),
      labels:
        case labels do
          [] -> "none"
          list -> Enum.join(list, ", ")
        end
    }
  end

  defp prompt_tuning_canary(nil, _latest_run), do: nil

  defp prompt_tuning_canary(revision, nil) do
    %{
      status: :awaiting,
      label: "Awaiting validation",
      summary:
        "Prompt tuning v#{revision.version} has not produced a newer run yet. Dispatch one issue before trusting the new guide."
    }
  end

  defp prompt_tuning_canary(revision, latest_run) do
    if run_after_revision?(latest_run, revision) do
      prompt_tuning_canary_for_run(revision, latest_run)
    else
      prompt_tuning_canary(revision, nil)
    end
  end

  defp prompt_tuning_canary_for_run(revision, %{status: status})
       when status in ["completed", "succeeded"] do
    %{
      status: :validated,
      label: "Validated",
      summary: "Latest run after prompt tuning v#{revision.version} completed successfully."
    }
  end

  defp prompt_tuning_canary_for_run(revision, %{status: status})
       when status in ["running", "queued", "pending"] do
    %{
      status: :running,
      label: "Validation running",
      summary: "A run after prompt tuning v#{revision.version} is still #{status}."
    }
  end

  defp prompt_tuning_canary_for_run(revision, %{status: status}) do
    %{
      status: :attention,
      label: "Needs attention",
      summary:
        "Latest run after prompt tuning v#{revision.version} ended as #{status}. Inspect the run before applying this guide broadly."
    }
  end

  defp run_after_revision?(run, revision) do
    run_at = run.completed_at || run.started_at || run.inserted_at
    revision_at = revision.inserted_at

    match?(%DateTime{}, run_at) and match?(%DateTime{}, revision_at) and
      DateTime.compare(run_at, revision_at) in [:gt, :eq]
  end

  defp prompt_canary_class(:validated), do: "border-emerald-500/20 bg-emerald-500/[0.06]"
  defp prompt_canary_class(:running), do: "border-sky-500/25 bg-sky-500/[0.06]"
  defp prompt_canary_class(:attention), do: "border-brand/25 bg-brand/[0.06]"
  defp prompt_canary_class(:awaiting), do: "border-amber-500/25 bg-amber-500/[0.06]"
  defp prompt_canary_class(_), do: "border-border bg-surface"

  defp prompt_canary_badge_class(:validated),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  defp prompt_canary_badge_class(:running),
    do: "border-sky-500/25 bg-sky-500/10 text-sky-300"

  defp prompt_canary_badge_class(:attention), do: "border-brand/25 bg-brand/10 text-brand"

  defp prompt_canary_badge_class(:awaiting),
    do: "border-amber-500/25 bg-amber-500/10 text-amber-300"

  defp prompt_canary_badge_class(_), do: "border-border bg-panel text-text-tertiary"

  defp count_status(issues, statuses) do
    statuses = MapSet.new(statuses)
    Enum.count(List.wrap(issues), &MapSet.member?(statuses, &1.status))
  end

  defp plural_suffix(1), do: ""
  defp plural_suffix(_), do: "s"

  defp issue_query_path(query), do: "/issues?" <> URI.encode_query(query)

  defp agent_command_action_class(:attention),
    do: "border-amber-500/25 bg-amber-500/10 text-amber-200"

  defp agent_command_action_class(:review), do: "border-brand/25 bg-brand/10 text-brand"
  defp agent_command_action_class(:active), do: "border-blue-500/25 bg-blue-500/10 text-blue-300"
  defp agent_command_action_class(:ready), do: "border-sky-500/25 bg-sky-500/10 text-sky-300"

  defp agent_command_action_class(_),
    do: "border-emerald-500/25 bg-emerald-500/10 text-emerald-300"

  defp runtime_capacity(adapter, max_jobs, runs) do
    running_runs =
      runs
      |> List.wrap()
      |> Enum.count(&(&1.status in ["running", "queued", "pending"]))

    RuntimeCapacity.agent(%{adapter: adapter, max_concurrent_jobs: max_jobs}, running_runs)
  end

  defp capacity_badge_class(:safe), do: "border-green-500/25 bg-green-500/10 text-green-400"
  defp capacity_badge_class(:watch), do: "border-yellow-500/25 bg-yellow-500/10 text-yellow-300"
  defp capacity_badge_class(:high), do: "border-brand/25 bg-brand/10 text-brand"
  defp capacity_badge_class(_), do: "border-border bg-surface text-text-tertiary"

  defp capacity_dot_class(:safe), do: "bg-green-400"
  defp capacity_dot_class(:watch), do: "bg-yellow-300"
  defp capacity_dot_class(:high), do: "bg-brand"
  defp capacity_dot_class(_), do: "bg-text-quaternary"

  def adapter_label(nil), do: "No adapter"
  def adapter_label(""), do: "No adapter"
  def adapter_label(adapter), do: adapter_label_human(adapter)

  def adapter_runtime_label(%Agent{adapter: :claude_code} = agent) do
    runtime_config_value(agent, "command") ||
      Application.get_env(:cympho, :claude_code_command) ||
      System.get_env("CYMPHO_CLAUDE_COMMAND") ||
      "claude"
  end

  def adapter_runtime_label(%Agent{adapter: "claude_code"} = agent),
    do: adapter_runtime_label(%Agent{agent | adapter: :claude_code})

  def adapter_runtime_label(_agent), do: nil

  def runtime_command_label(command, agent) when command in [nil, ""],
    do: adapter_runtime_label(agent)

  def runtime_command_label(command, _agent), do: command

  defp adapter_readiness(adapter, runtime) do
    adapter = normalize_adapter(adapter)
    autonomy_enabled? = Cympho.Orchestrator.Dispatcher.enabled?()

    # Spending limit items come from the saved agent (assign_agent/2), the
    # runtime the dispatch gate checks.
    spending_items = runtime.spending_limit_items

    items =
      [selected_adapter_item(adapter)] ++
        readiness_items(adapter, runtime) ++
        spending_items ++
        [execution_mode_item(autonomy_enabled?)]

    blocked_count = Enum.count(items, &(&1.status == :blocked))
    attention_count = Enum.count(items, &(&1.status == :attention))

    # A Native agent has no command; its blocked checks are config checks.
    native_blocked? = adapter == "native" and blocked_count > length(spending_items)

    status =
      cond do
        native_blocked? -> :missing_config
        # Besides spending limits, only a missing command blocks.
        blocked_count > length(spending_items) -> :command_not_found
        spending_items != [] -> :spending_limit
        attention_count > 0 -> :missing_config
        not autonomy_enabled? -> :review_mode
        true -> :ready
      end

    count =
      if native_blocked?,
        do: attention_count + (blocked_count - length(spending_items)),
        else: attention_count

    %{
      label: readiness_label(status, count),
      status: status,
      summary: adapter_readiness_summary(adapter, status, count),
      items: items
    }
  end

  defp readiness_label(:ready, _count), do: "Ready"
  defp readiness_label(:review_mode, _count), do: "Review mode only"
  defp readiness_label(:command_not_found, _count), do: "Command not found"
  defp readiness_label(:spending_limit, _count), do: "Spending limit"
  defp readiness_label(:missing_config, 1), do: "Missing config"
  defp readiness_label(:missing_config, count), do: "#{count} config checks"
  defp readiness_label(_status, _count), do: "Needs attention"

  defp adapter_readiness_summary(adapter, :ready, _count) do
    "#{adapter_label_human(adapter)} is set up and ready to run."
  end

  defp adapter_readiness_summary(adapter, :review_mode, _count) do
    "#{adapter_label_human(adapter)} is set up, but agents are in review mode and won't start on their own."
  end

  defp adapter_readiness_summary(adapter, :command_not_found, _count) do
    "#{adapter_label_human(adapter)} points at a command that isn't installed on this machine."
  end

  defp adapter_readiness_summary(adapter, :spending_limit, _count) do
    "A spending limit stops #{adapter_label_human(adapter)} until its billing is set."
  end

  defp adapter_readiness_summary(adapter, _status, count) do
    "#{adapter_label_human(adapter)} needs #{count} thing#{if count == 1, do: "", else: "s"} fixed before it can run on its own."
  end

  defp selected_adapter_item(adapter) do
    readiness_item(:ok, "Selected adapter", adapter_label_human(adapter))
  end

  defp execution_mode_item(true) do
    readiness_item(:ok, "Execution mode", "Autonomous dispatch is enabled.")
  end

  defp execution_mode_item(false) do
    readiness_item(
      :info,
      "Execution mode",
      "Review mode only. Saving is safe, but agents will not auto-dispatch.",
      target_path: "/operations#runtime-services",
      target_label: "Open service gates"
    )
  end

  defp readiness_items("claude_code", runtime) do
    command = first_present([runtime.command, adapter_runtime_label(runtime.agent), "claude"])

    [
      command_item("Runtime command", command,
        shell?: true,
        sandbox: {"claude_code", command_source(runtime)},
        target_id: "agent-runtime-profile",
        target_label: "Change profile"
      ),
      claude_credentials_item(command, runtime),
      claude_model_item(runtime),
      claude_endpoint_item(runtime)
    ]
  end

  defp readiness_items("codex", runtime) do
    [
      command_item("CLI command", "codex",
        target_id: "agent-runtime-profile",
        target_label: "Change profile"
      ),
      model_item("Codex model", runtime.model,
        target_id: "agent-codex-model",
        target_label: "Choose model"
      ),
      credentials_item(runtime, ["OPENAI_API_KEY", "CODEX_API_KEY"], "OpenAI/Codex key",
        target_id: "agent-env-vars",
        target_label: "Add env var"
      ),
      readiness_item(:ok, "Invocation", "Runs as codex --model #{runtime.model}.")
    ]
  end

  defp readiness_items("cursor", runtime) do
    [
      command_item("Cursor command", runtime.command || "agent",
        target_id: "agent-cursor-command",
        target_label: "Edit command"
      ),
      model_item("Cursor model", runtime.model,
        target_id: "agent-cursor-model",
        target_label: "Choose model"
      ),
      readiness_item(
        :ok,
        "Account",
        "Uses the local Cursor CLI account and installed model access."
      )
    ]
  end

  defp readiness_items("openclaw", runtime) do
    [
      readiness_item(:ok, "Provider", runtime.provider || "default provider"),
      model_item("Provider model", runtime.model,
        target_id: "agent-openclaw-model",
        target_label: "Choose model"
      ),
      if(runtime.endpoint in [nil, ""],
        do:
          readiness_item(
            :attention,
            "Gateway endpoint",
            "Add the OpenClaw gateway URL before autonomous runs.",
            target_id: "agent-openclaw-endpoint",
            target_label: "Set endpoint"
          ),
        else: readiness_item(:ok, "Gateway endpoint", runtime.endpoint)
      )
    ]
  end

  defp readiness_items("openai_chat", runtime) do
    [
      credentials_item(
        runtime,
        openai_chat_credential_keys(runtime),
        "Chat completion key",
        target_path: openai_chat_secret_setup_path(runtime),
        target_label: "Add secret"
      ),
      model_item("Chat model", runtime.model,
        target_id: "agent-openai-chat-model",
        target_label: "Set model"
      ),
      if(runtime.endpoint in [nil, ""],
        do:
          readiness_item(
            :attention,
            "Configured endpoint",
            "Add the OpenAI-compatible chat completions URL before autonomous runs.",
            target_id: "agent-openai-chat-endpoint",
            target_label: "Set endpoint"
          ),
        else: readiness_item(:ok, "Configured endpoint", runtime.endpoint)
      ),
      openai_chat_capability_item()
    ] ++ openai_chat_request_url_items(runtime.endpoint)
  end

  defp readiness_items("process", runtime) do
    [
      command_item("Command", runtime.command,
        sandbox: {"process", :agent},
        target_id: "agent-process-command",
        target_label: "Edit command"
      ),
      model_item("Forwarded model", runtime.model,
        target_id: "agent-process-model",
        target_label: "Choose model"
      ),
      readiness_item(
        :ok,
        "Preset",
        "Preset #{runtime.process_preset || "custom"} controls args and model forwarding."
      )
    ]
  end

  defp readiness_items("agrenting", runtime) do
    config = runtime.agent.config || %{}

    [
      credentials_item(runtime, ["AGRENTING_API_KEY"], "Agrenting API key",
        target_path: "/settings/secrets",
        target_label: "Open secrets"
      ),
      required_config_item(config, "agent_did", "Remote Agent ID"),
      required_config_item(config, "capability", "Default capability"),
      required_config_item(config, "max_price", "Max price per run"),
      readiness_item(:ok, "Delivery mode", config["delivery_mode"] || "output")
    ]
  end

  defp readiness_items("native", runtime) do
    Cympho.RuntimePreflight.native_readiness_items(%{
      agent: runtime.agent,
      native_profile: Map.get(runtime, :native_profile),
      native_options: Map.get(runtime, :native_options)
    })
  end

  defp readiness_items(_adapter, _runtime) do
    [
      readiness_item(
        :attention,
        "Adapter contract",
        "This adapter does not yet expose runtime readiness checks.",
        target_id: "agent-runtime-profile",
        target_label: "Change profile"
      )
    ]
  end

  defp claude_credentials_item(command, runtime) do
    cond do
      credentials_present?(runtime, ["ANTHROPIC_API_KEY"]) ->
        readiness_item(:ok, "Credentials", "Anthropic-compatible credentials are configured.")

      command not in [nil, "", "claude"] ->
        readiness_item(
          :ok,
          "Credentials",
          "#{command} can source provider credentials from a wrapper or $HOME/.cld."
        )

      true ->
        readiness_item(
          :attention,
          "Credentials",
          "Add ANTHROPIC_API_KEY as a secret/env var or choose a wrapper command.",
          target_id: "agent-env-vars",
          target_label: "Add env var"
        )
    end
  end

  defp credentials_item(runtime, keys, label, opts) do
    if credentials_present?(runtime, keys) do
      readiness_item(:ok, label, "Credential source is configured through secrets or env.")
    else
      key_hint = Enum.join(keys, " or ")

      readiness_item(
        :attention,
        label,
        "Add #{key_hint} as a secret or runtime env var.",
        opts
      )
    end
  end

  defp credentials_present?(runtime, keys) do
    secret_keys = normalize_secret_keys(Map.get(runtime, :secret_keys, []))

    Enum.any?(keys, &(&1 in secret_keys)) ||
      Enum.any?(keys, fn key -> Map.get(runtime.env_vars || %{}, key) not in [nil, ""] end)
  end

  defp normalize_secret_keys(keys) when is_list(keys) do
    keys
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_secret_keys(_keys), do: []

  defp openai_chat_request_url_items(endpoint) when endpoint in [nil, ""], do: []

  defp openai_chat_request_url_items(endpoint) do
    [
      readiness_item(
        :ok,
        "Request URL",
        Cympho.Adapters.OpenAIChatAdapter.normalize_chat_url(endpoint)
      )
    ]
  end

  defp openai_chat_capability_item do
    readiness_item(
      :info,
      "Execution capability",
      "Chat adapters can emit Cympho actions, but cannot edit files, run tests, create branches, or open real PRs without a repo-capable runtime."
    )
  end

  defp command_item(label, command, opts) when command in [nil, ""] do
    readiness_item(:attention, label, "Choose the command Cympho should execute.", opts)
  end

  defp command_item(label, command, opts) do
    sandbox = if opts[:sandbox] && LocalSandbox.required?(), do: opts[:sandbox]
    process? = match?({"process", _}, sandbox)

    if command_available?(command, sandbox || opts) do
      detail =
        if process? and not String.starts_with?(command, "/") and String.contains?(command, "/") do
          "#{command} is looked up in the checkout when a run starts."
        else
          "#{command} was found on this machine."
        end

      readiness_item(:ok, label, detail)
    else
      detail =
        if sandbox do
          (process? && LocalSandbox.missing_prerequisite()) ||
            "#{command} was not found in /usr or a listed tool directory."
        else
          "#{command} was not found in PATH or configured shell env."
        end

      readiness_item(:blocked, label, detail, opts)
    end
  end

  defp model_item(label, model, opts) when model in [nil, ""] do
    readiness_item(:attention, label, "Choose a model before autonomous runs.", opts)
  end

  defp model_item(label, model, _opts), do: readiness_item(:ok, label, model)

  defp claude_model_item(runtime) do
    case runtime.model ||
           env_first(runtime.env_vars, ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL"]) do
      model when model in [nil, ""] ->
        readiness_item(
          :ok,
          "Provider model",
          "Default from Claude, ANTHROPIC_MODEL, or wrapper routing."
        )

      model ->
        readiness_item(:ok, "Provider model", model)
    end
  end

  defp claude_endpoint_item(runtime) do
    case runtime.endpoint ||
           env_first(runtime.env_vars, [
             "ANTHROPIC_BASE_URL",
             "ANTHROPIC_API_BASE",
             "OPENAI_BASE_URL"
           ]) do
      endpoint when endpoint in [nil, ""] ->
        readiness_item(:ok, "Gateway endpoint", "Default Anthropic endpoint or wrapper routing.")

      endpoint ->
        readiness_item(:ok, "Gateway endpoint", endpoint)
    end
  end

  defp required_config_item(config, key, label) do
    case Map.get(config, key) do
      value when value not in [nil, ""] -> readiness_item(:ok, label, to_string(value))
      _ -> readiness_item(:attention, label, "Set by the remote-agent hire flow.")
    end
  end

  defp readiness_item(status, label, detail, opts \\ []) do
    target =
      opts
      |> Keyword.take([:target_id, :target_label, :target_path])
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

    Map.merge(%{status: status, label: label, detail: detail}, target)
  end

  defp command_available?(command, {adapter, source}),
    do: RuntimePreflight.sandbox_command_found?(adapter, command, source)

  defp command_available?(command, opts) do
    System.find_executable(command) != nil or
      (Keyword.get(opts, :shell?, false) and shell_command_available?(command))
  end

  defp shell_command_available?(command) do
    command = shell_quote(command)
    script = "source \"$HOME/.cld\" 2>/dev/null || true; command -v #{command} >/dev/null 2>&1"

    case System.cmd("bash", ["-lc", script],
           stderr_to_stdout: true,
           env: Cympho.Adapters.ProcessAdapter.health_check_env()
         ) do
      {_, 0} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp shell_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\"'\"'") <> "'"
  end

  defp command_source(runtime) do
    configured? =
      Enum.any?([runtime.agent.runtime_config, runtime.agent.config], fn config ->
        (config["command"] || config[:command]) not in [nil, ""]
      end)

    if runtime.command not in [nil, ""] or configured?, do: :agent, else: :server
  end

  defp first_present(values) do
    Enum.find(values, fn
      value when value in [nil, ""] -> false
      _ -> true
    end)
  end

  defp readiness_badge_class(:ready) do
    "rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2.5 py-1 text-xs font-510 text-emerald-300"
  end

  defp readiness_badge_class(:missing_config) do
    "rounded-full border border-amber-500/25 bg-amber-500/10 px-2.5 py-1 text-xs font-510 text-amber-300"
  end

  defp readiness_badge_class(:review_mode) do
    "rounded-full border border-sky-500/25 bg-sky-500/10 px-2.5 py-1 text-xs font-510 text-sky-300"
  end

  defp readiness_badge_class(:command_not_found) do
    "rounded-full border border-brand/25 bg-brand/10 px-2.5 py-1 text-xs font-510 text-brand"
  end

  defp readiness_badge_class(:spending_limit), do: readiness_badge_class(:command_not_found)

  defp readiness_dot_class(:ok), do: "h-2 w-2 rounded-full bg-emerald-400"
  defp readiness_dot_class(:info), do: "h-2 w-2 rounded-full bg-sky-400"
  defp readiness_dot_class(:attention), do: "h-2 w-2 rounded-full bg-amber-400"
  defp readiness_dot_class(:blocked), do: "h-2 w-2 rounded-full bg-brand"

  defp instruction_studio(role, instructions, adapter, runtime) do
    AgentInstructionStudio.analyze(role, instructions,
      adapter: adapter,
      command: runtime.command,
      model: runtime.model,
      provider: runtime.provider
    )
  end

  defp studio_badge_class(:good) do
    "rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2.5 py-1 text-xs font-510 text-emerald-300"
  end

  defp studio_badge_class(:weak) do
    "rounded-full border border-amber-500/25 bg-amber-500/10 px-2.5 py-1 text-xs font-510 text-amber-300"
  end

  defp studio_badge_class(:attention) do
    "rounded-full border border-brand/25 bg-brand/10 px-2.5 py-1 text-xs font-510 text-brand"
  end

  defp studio_badge_class(_status) do
    "rounded-full border border-border bg-surface px-2.5 py-1 text-xs font-510 text-text-tertiary"
  end

  defp eval_coverage_badge_class(:ok) do
    "rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2.5 py-1 text-xs font-510 text-emerald-300"
  end

  defp eval_coverage_badge_class(:attention) do
    "rounded-full border border-amber-500/25 bg-amber-500/10 px-2.5 py-1 text-xs font-510 text-amber-300"
  end

  defp eval_coverage_badge_class(_status) do
    "rounded-full border border-border bg-surface px-2.5 py-1 text-xs font-510 text-text-tertiary"
  end

  defp eval_result_class(:ok), do: "border-border bg-canvas/60"
  defp eval_result_class(:attention), do: "border-amber-500/25 bg-amber-500/[0.06]"
  defp eval_result_class(_status), do: "border-border bg-canvas/60"

  defp eval_expectation_class(:pass) do
    "rounded bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-300"
  end

  defp eval_expectation_class(:catch) do
    "rounded bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-300"
  end

  defp eval_expectation_class(_expectation) do
    "rounded bg-canvas px-1.5 py-0.5 text-[10px] text-text-tertiary"
  end

  defp eval_result_status_text(result) do
    if Map.get(result, :passed?), do: "passed", else: "failed"
  end

  defp studio_status_dot_class(:ok), do: "h-2 w-2 rounded-full bg-emerald-400"
  defp studio_status_dot_class(:good), do: "h-2 w-2 rounded-full bg-emerald-400"
  defp studio_status_dot_class(:weak), do: "h-2 w-2 rounded-full bg-amber-400"
  defp studio_status_dot_class(:attention), do: "h-2 w-2 rounded-full bg-brand"
  defp studio_status_dot_class(_status), do: "h-2 w-2 rounded-full bg-text-quaternary"

  defp studio_card_class(:attention), do: "border-brand/25 bg-brand/[0.06]"
  defp studio_card_class(:weak), do: "border-amber-500/25 bg-amber-500/[0.06]"
  defp studio_card_class(_status), do: "border-border bg-surface"

  defp prompt_guide_step_class(:attention), do: "border-brand/25 bg-brand/[0.06]"
  defp prompt_guide_step_class(:weak), do: "border-amber-500/25 bg-amber-500/[0.06]"
  defp prompt_guide_step_class(_status), do: "border-border bg-surface"

  defp instruction_patch_class(:primary), do: "border-brand/30 bg-brand/10"
  defp instruction_patch_class(:danger), do: "border-brand/25 bg-brand/[0.06]"
  defp instruction_patch_class(_tone), do: "border-border bg-surface"

  defp instruction_save_guardrails(studio, latest_revision) do
    []
    |> maybe_score_drop_guardrail(studio, latest_revision)
    |> maybe_contract_drop_guardrail(studio, latest_revision)
    |> maybe_conflict_guardrail(studio)
    |> Enum.reverse()
  end

  defp maybe_score_drop_guardrail(guardrails, studio, %{studio_score: previous_score})
       when is_integer(previous_score) and studio.score < previous_score do
    [
      %{
        status: :attention,
        title: "Studio score drops on save",
        detail:
          "Current edit scores #{studio.score}/100, down from saved revision #{previous_score}/100."
      }
      | guardrails
    ]
  end

  defp maybe_score_drop_guardrail(guardrails, _studio, _latest_revision), do: guardrails

  defp maybe_contract_drop_guardrail(guardrails, studio, latest_revision) do
    current = studio_audit_status(studio, :custom_override_coverage)
    previous = revision_audit_status(latest_revision, "custom_override_coverage")

    if previous == "ok" and current in [:weak, :attention] do
      [
        %{
          status: :weak,
          title: "Final-comment contract weakened",
          detail:
            "This edit removes explicit references to the required delivery/review/owner update fields."
        }
        | guardrails
      ]
    else
      guardrails
    end
  end

  defp maybe_conflict_guardrail(guardrails, studio) do
    if studio_audit_status(studio, :guardrail_conflicts) == :attention do
      [
        %{
          status: :attention,
          title: "Conflicting guardrail found",
          detail:
            "Custom instructions appear to contradict comments, verification, review, or governance."
        }
        | guardrails
      ]
    else
      guardrails
    end
  end

  defp studio_audit_status(studio, key) do
    studio.audits
    |> Enum.find(&(&1.key == key))
    |> case do
      nil -> nil
      audit -> audit.status
    end
  end

  defp revision_audit_status(nil, _key), do: nil

  defp revision_audit_status(revision, key) do
    revision.studio_audits
    |> Map.get("audits", [])
    |> Enum.find(&(Map.get(&1, "key") == key))
    |> case do
      nil -> nil
      audit -> Map.get(audit, "status")
    end
  end

  defp instruction_guardrail_class(:attention), do: "border-brand/25 bg-brand/[0.06]"
  defp instruction_guardrail_class(:weak), do: "border-amber-500/25 bg-amber-500/[0.06]"
  defp instruction_guardrail_class(_status), do: "border-border bg-surface"

  defp revision_score(nil), do: "No score"
  defp revision_score(%{studio_score: nil}), do: "No score"
  defp revision_score(%{studio_score: score}), do: "#{score}/100"

  defp revision_score_delta(_revision, nil), do: "baseline"
  defp revision_score_delta(%{studio_score: nil}, _previous), do: "no score"
  defp revision_score_delta(_revision, %{studio_score: nil}), do: "baseline"

  defp revision_score_delta(%{studio_score: score}, %{studio_score: previous_score}) do
    delta = score - previous_score

    cond do
      delta > 0 -> "+#{delta}"
      delta < 0 -> "#{delta}"
      true -> "no change"
    end
  end

  defp revision_source_label("restore"), do: "Restored"
  defp revision_source_label("prompt_tuning"), do: "Prompt tuning"
  defp revision_source_label("manual"), do: "Saved"
  defp revision_source_label(nil), do: "Saved"
  defp revision_source_label(source), do: String.capitalize(to_string(source))

  defp latest_prompt_tuning_revision(config_revisions) do
    Enum.find(config_revisions, &(&1.source == "prompt_tuning"))
  end

  defp revision_tuning_release(%{studio_audits: audits}) when is_map(audits) do
    case release_value(audits, :tuning_release) do
      release when is_map(release) ->
        patch_titles = tuning_release_patch_titles(release_value(release, :patches))

        %{
          patch_count: release_value(release, :patch_count) || length(patch_titles),
          patch_titles: patch_titles,
          expected_effect:
            release_value(release, :expected_effect) || "Prompt guardrails were updated.",
          rollback:
            release_value(release, :rollback) ||
              "Use revision history to restore the previous prompt if the next run regresses."
        }

      _ ->
        nil
    end
  end

  defp revision_tuning_release(_revision), do: nil

  defp tuning_release_patch_titles(patches) when is_list(patches) do
    patches
    |> Enum.map(fn
      patch when is_map(patch) -> release_value(patch, :title)
      patch when is_binary(patch) -> patch
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp tuning_release_patch_titles(_patches), do: []

  defp release_value(map, key) when is_map(map) do
    Map.get(map, to_string(key)) || Map.get(map, key)
  end

  defp revision_status_badge(nil), do: studio_badge_class(nil)

  defp revision_status_badge(status) when is_binary(status) do
    status
    |> String.to_existing_atom()
    |> studio_badge_class()
  rescue
    ArgumentError -> studio_badge_class(nil)
  end

  defp runtime_config_value(%Agent{runtime_config: runtime_config, config: config}, key) do
    Map.get(runtime_config || %{}, key) ||
      Map.get(runtime_config || %{}, existing_atom_key(key)) ||
      Map.get(config || %{}, key) ||
      Map.get(config || %{}, existing_atom_key(key))
  end

  defp existing_atom_key(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp existing_atom_key(key), do: key

  defp adapter_label_human("claude_code"), do: "Claude Code"
  defp adapter_label_human("codex"), do: "Codex"
  defp adapter_label_human("cursor"), do: "Cursor"
  defp adapter_label_human("http"), do: "HTTP"
  defp adapter_label_human("openai_chat"), do: "OpenAI Chat"
  defp adapter_label_human("openclaw"), do: "OpenClaw"
  defp adapter_label_human("process"), do: "Process"
  defp adapter_label_human("agrenting"), do: "Agrenting"
  defp adapter_label_human("native"), do: "Native agent"
  defp adapter_label_human(:claude_code), do: "Claude Code"
  defp adapter_label_human(:codex), do: "Codex"
  defp adapter_label_human(:cursor), do: "Cursor"
  defp adapter_label_human(:http), do: "HTTP"
  defp adapter_label_human(:openai_chat), do: "OpenAI Chat"
  defp adapter_label_human(:openclaw), do: "OpenClaw"
  defp adapter_label_human(:process), do: "Process"
  defp adapter_label_human(:agrenting), do: "Agrenting"
  defp adapter_label_human(:native), do: "Native agent"
  defp adapter_label_human(other), do: to_string(other)

  def reports_count(%{children: children}) when is_list(children), do: length(children)
  def reports_count(_), do: 0

  def is_paused?(%Agent{status: :paused}), do: true
  def is_paused?(%Agent{governance_status: "paused"}), do: true
  def is_paused?(_), do: false

  attr :label, :string, required: true
  attr :help, :string, default: nil
  attr :name, :string, required: true
  attr :checked, :boolean, default: false

  def permission_row(assigns) do
    ~H"""
    <label
      class="flex cursor-pointer items-center justify-between gap-4 px-5 py-4 hover:bg-surface-hover/40"
      title={@help}
    >
      <div class="min-w-0 flex-1">
        <p class="text-sm font-510 text-text-primary">
          {@label}<span :if={@help} class="sr-only"> — {@help}</span>
        </p>
      </div>
      <div class="relative pt-0.5">
        <input type="hidden" name={@name} value="false" />
        <input type="checkbox" name={@name} value="true" checked={@checked} class="peer sr-only" />
        <span class="block h-5 w-9 rounded-full border border-border bg-surface peer-checked:border-brand peer-checked:bg-brand transition-colors">
        </span>
        <span class="absolute left-0.5 top-1 h-3.5 w-3.5 rounded-full bg-text-quaternary peer-checked:left-[18px] peer-checked:bg-on-primary transition-all">
        </span>
      </div>
    </label>
    """
  end
end
