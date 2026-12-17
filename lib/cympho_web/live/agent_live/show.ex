defmodule CymphoWeb.AgentLive.Show do
  use CymphoWeb, :live_view

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Agents.HarnessSetup
  alias Cympho.Agents.InstructionFiles
  alias Cympho.Agents.RuntimeEnv
  alias Cympho.Adapters.CodexAdapter
  alias Cympho.Adapters.Error, as: AdapterError
  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Adapters.Registry, as: AdapterRegistry
  alias Cympho.AgentInstructionStudio
  alias Cympho.AgentInstructionTuner
  alias Cympho.AgentHeartbeat
  alias Cympho.Chat
  alias Cympho.Finances
  alias Cympho.Finances.Pricing
  alias Cympho.HeartbeatEngine
  alias Cympho.Issues
  alias Cympho.IssueThreadInteractions
  alias Cympho.Native.{Defaults, Options, Provider}
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.OwnerAttention
  alias Cympho.RuntimePreflight
  alias Cympho.RuntimeProfiles
  alias Cympho.Secrets
  alias Cympho.Skills
  alias Cympho.Wakes
  alias CymphoWeb.AgentLive.Parts
  alias CymphoWeb.AgentLive.PendingKey
  alias CymphoWeb.AgentLive.Room
  alias CymphoWeb.Events
  alias CymphoWeb.Markdown
  alias CymphoWeb.NextStep
  alias CymphoWeb.TeamRail
  alias CymphoWeb.UserAuth

  import CymphoWeb.Format, only: [format_datetime: 1]

  import CymphoWeb.HarnessSetupComponents,
    only: [
      harness_switcher: 1,
      harness_cards: 1,
      env_card: 1,
      permissions_card: 1,
      identity_card: 1,
      links_card: 1,
      advanced_more: 1,
      ink_summary: 1,
      ink_memory: 1,
      ink_diff: 1,
      ink_ready: 1
    ]

  # Chat (the Room) is the bare default; Overview is ?tab=dashboard (spec 04 PB6).
  @valid_tabs ~w(chat dashboard instructions skills configuration runs)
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
      # The Room: this user's own chat topic, and task changes for the Desk.
      Chat.subscribe(socket.assigns.current_company.id, current_user_id(socket))
      Issues.subscribe(socket.assigns.current_company.id)
    end

    socket =
      socket
      |> assign(
        runtime_enabled?: Dispatcher.enabled?(),
        overview_refresh: nil,
        from: nil,
        back_tab: "configuration"
      )
      |> Room.init()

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
          # A tab switch keeps unsaved Setup edits; the first load has none.
          |> assign_agent_keeping_edits(agent)
          |> maybe_select_file(file)
          |> maybe_select_run(run_id)
          |> Room.load(tab, params["task"])

        {:error, :not_found} ->
          socket
          |> put_flash(:error, "Agent not found")
          |> push_navigate(to: ~p"/agents")
      end

    {:noreply, socket}
  end

  # The Room's events (spec 04 R-B74): a plain module, so CompanyRBAC's hook on
  # this view still classes them.
  @impl true
  def handle_event("chat_" <> _ = event, params, socket),
    do: Room.handle_event(event, params, socket)

  def handle_event("set_tab", %{"tab" => tab}, socket) do
    tab = parse_tab(tab)
    from_tab = socket.assigns.current_tab

    # Instructions and Skills link back to the main tab they were opened from.
    back_tab =
      if tab in ~w(instructions skills) and from_tab in ~w(chat dashboard configuration runs),
        do: from_tab,
        else: socket.assigns.back_tab

    {:noreply,
     socket
     |> assign(current_tab: tab, back_tab: back_tab)
     |> push_patch(to: agent_path(socket.assigns.agent.id, socket.assigns.from, tab: tab))}
  end

  # ── Configuration tab — edit form ──────────────────────────────────────

  def handle_event("config_validate", %{"agent" => agent_params} = params, socket) do
    {socket, agent_params} = take_new_key(socket, agent_params, params)

    {:noreply,
     socket
     |> apply_setup_params(agent_params, params)
     |> assign(:setup_edited?, true)}
  end

  # Order kept from before the redesign: format faults (billing included) →
  # Agents.update_agent → permissions → config revision.
  def handle_event("config_save", %{"agent" => agent_params} = params, socket) do
    {socket, agent_params} = take_new_key(socket, agent_params, params)
    socket = apply_setup_params(socket, agent_params, params)
    %{agent: agent, draft: draft, permissions: permissions, new_key: new_key} = socket.assigns

    save_result =
      case HarnessSetup.to_attrs(agent, draft) do
        {:ok, attrs} ->
          # A pasted key becomes a company secret in the same transaction (spec 03 R11).
          PendingKey.save(
            new_key,
            current_user_id(socket),
            agent.company_id,
            "API key for #{agent.name}, added from Setup",
            fn -> Agents.update_agent(agent, Map.merge(identity_params(agent_params), attrs)) end
          )

        {:error, errors} ->
          {:error, {:setup, errors}}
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
             |> key_saved()
             |> assign(:form, to_form(changeset))
             |> assign(:setup_edited?, true)}
        end

      {:error, :pending_board_approval, approval_id} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Change requires board approval. Request submitted (##{String.slice(approval_id, 0, 8)})."
         )
         |> key_saved()
         |> assign(:setup_edited?, true)}

      {:error, {:setup, errors}} ->
        {:noreply,
         socket
         |> put_flash(:error, errors |> Map.values() |> Enum.uniq() |> Enum.join(" "))
         |> assign(:save_refusal, save_refusal(draft, errors))
         |> assign(:setup_edited?, true)}

      # R12: under the key field too; the next change recomputes the error.
      {:error, {:new_key, message}} ->
        {:noreply,
         socket
         |> put_flash(:error, message)
         |> update(:new_key, &%{&1 | error: message})
         |> assign(:setup_edited?, true)}

      {:error, changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not save configuration.")
         |> assign(:form, to_form(Map.put(changeset, :action, :update)))
         |> assign(:setup_edited?, true)}
    end
  end

  def handle_event("apply_instruction_patch", %{"patch" => patch_id}, socket) do
    role = current_form_value(socket, :role, socket.assigns.agent.role)

    instructions =
      current_form_value(socket, :instructions, socket.assigns.agent.instructions || "")

    %{draft: draft, agent: agent} = socket.assigns
    selected_adapter = studio_adapter(draft, agent)
    runtime = HarnessSetup.readiness_input(draft)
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
          |> identity_params()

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

    selected_adapter = studio_adapter(socket.assigns.draft, socket.assigns.agent)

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
        |> identity_params()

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
    {:noreply,
     socket
     |> assign(:env_rows, socket.assigns.env_rows ++ [%{key: "", value: ""}])
     |> assign(:adapter_health_check_result, nil)
     |> assign(:setup_edited?, true)}
  end

  def handle_event("remove_env_row", %{"index" => index}, socket) do
    rows = List.delete_at(socket.assigns.env_rows, String.to_integer(index))
    draft = HarnessSetup.put_params(socket.assigns.draft, %{"env" => env_map_from_rows(rows)})

    {:noreply,
     socket
     |> assign(:env_rows, rows)
     |> assign_draft(draft)}
  end

  def handle_event("toggle_permission", %{"key" => key}, socket) do
    current = !!Map.get(socket.assigns.permissions, key, false)
    permissions = Map.put(socket.assigns.permissions, key, !current)
    {:noreply, assign(socket, permissions: permissions, setup_edited?: true)}
  end

  def handle_event("reset_native_options", _params, socket) do
    draft = Map.update!(socket.assigns.draft, "native", &Options.reset_to_preset/1)
    {:noreply, assign_draft(socket, draft)}
  end

  # A harness's first visit takes the company's first connection for it (spec
  # 03 R25); a switch drops a pending new key and the name it put in the old
  # harness, which no secret holds (R17).
  def handle_event("pick_harness", %{"harness" => harness}, socket) do
    %{draft: draft, connections: connections, new_key: new_key} = socket.assigns
    first_visit? = not Map.has_key?(draft["h"] || %{}, harness)
    picked = HarnessSetup.put_harness(draft, harness)

    picked =
      if first_visit? and picked["harness"] == harness,
        do: HarnessSetup.prefill_connection(picked, connections),
        else: picked

    {new_key, picked} =
      if picked["harness"] == draft["harness"],
        do: {new_key, picked},
        else: {nil, forget_new_key_name(picked, draft["harness"], new_key)}

    {:noreply, socket |> assign(:new_key, new_key) |> assign_draft(picked)}
  end

  # "Same as" (R24, R26): copies another agent's connection into the draft; an
  # unknown id is ignored.
  def handle_event("use_connection", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.connections, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      connection ->
        draft = HarnessSetup.put_connection(socket.assigns.draft, connection)
        {:noreply, socket |> assign(:new_key, nil) |> assign_draft(draft)}
    end
  end

  def handle_event("toggle_more_harnesses", _params, socket),
    do: {:noreply, assign(socket, :more_open, !socket.assigns.more_open)}

  def handle_event("discard_setup", _params, socket), do: {:noreply, assign_setup_form(socket)}

  # Header and context rows, and argument tokens, change on the server: their
  # inputs post only the rows and tokens that are left.
  def handle_event("kv_add", %{"field" => field}, socket),
    do: {:noreply, update_harness_field(socket, field, :rows, &(&1 ++ [["", ""]]))}

  def handle_event("kv_remove", %{"field" => field, "index" => index}, socket) do
    {:noreply,
     update_harness_field(socket, field, :rows, &List.delete_at(&1, String.to_integer(index)))}
  end

  def handle_event("tok_add", %{"field" => field, "value" => value}, socket) do
    case String.trim(to_string(value)) do
      "" -> {:noreply, socket}
      token -> {:noreply, update_harness_field(socket, field, :list, &(&1 ++ [token]))}
    end
  end

  def handle_event("tok_remove", %{"field" => field, "index" => index}, socket) do
    {:noreply,
     update_harness_field(socket, field, :list, &List.delete_at(&1, String.to_integer(index)))}
  end

  # Tests the config the save would write, without saving it.
  def handle_event("test_adapter", _params, socket) do
    %{agent: agent, draft: draft} = socket.assigns

    result =
      case HarnessSetup.to_attrs(agent, draft) do
        {:ok, attrs} ->
          env = attrs["runtime_config"]["env"] || %{}

          config =
            preflight_config(attrs["config"], attrs["adapter"], env, socket.assigns.secret_keys)

          adapter_health_check(attrs["adapter"], config)

        {:error, _errors} ->
          health_check_result(studio_adapter(draft, agent), %{
            status: :unhealthy,
            message: "Fix the fields marked in red, then test again."
          })
      end

    {:noreply, assign(socket, :adapter_health_check_result, result)}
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
              |> assign_agent_keeping_edits(agent)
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
         |> assign_agent_keeping_edits(agent)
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
         |> assign_agent_keeping_edits(agent)
         |> keep_entry_file_in_form(file, content)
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

  # Only this agent's deletion leaves the page; another's keeps it and its edits.
  def handle_info({:agent_deleted, id}, %{assigns: %{agent: %{id: id}}} = socket),
    do: {:noreply, push_navigate(socket, to: ~p"/agents")}

  # Runs and owner decisions change the Overview and the Room's Desk; the Setup form is left alone.
  def handle_info(%Phoenix.Socket.Broadcast{event: "run_status"}, socket),
    do: {:noreply, socket |> schedule_overview() |> Room.schedule_desk()}

  def handle_info({:owner_attention_changed, _company_id}, socket),
    do: {:noreply, socket |> schedule_overview() |> Room.schedule_desk()}

  def handle_info(:refresh_overview, socket),
    do: {:noreply, socket |> assign(:overview_refresh, nil) |> assign_overview()}

  # The Room: this user's chat with this agent (other agents' chats fall through),
  # its debounced Desk reload and its notice; task changes reload the Desk.
  def handle_info(
        {:agent_chat, %{agent_id: id}} = message,
        %{assigns: %{agent: %{id: id}}} = socket
      ),
      do: {:noreply, Room.handle_info(message, socket)}

  def handle_info(message, socket) when message in [:chat_desk_refresh, :chat_notice_clear],
    do: {:noreply, Room.handle_info(message, socket)}

  def handle_info({event, _issue}, socket) when event in [:issue_created, :issue_updated],
    do: {:noreply, Room.schedule_desk(socket)}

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

  # AGENTS.md is the Setup form's Custom instructions: with Setup edits kept, the
  # form takes the saved file, so a later Save changes does not revert it.
  defp keep_entry_file_in_form(%{assigns: %{setup_edited?: true}} = socket, @entry_file, content) do
    params =
      socket
      |> current_agent_form_params(%{"instructions" => content})
      |> identity_params()

    changeset =
      socket.assigns.agent
      |> Agents.change_agent(params)
      |> Map.put(:action, :validate)

    assign(socket, :form, to_form(changeset))
  end

  defp keep_entry_file_in_form(socket, _file, _content), do: socket

  # The Setup form as the saved agent has it (the HarnessSetup draft, identity
  # and permissions); `setup_edited?` turns true on the first unsaved edit.
  defp assign_setup_form(%{assigns: %{agent: agent}} = socket) do
    draft = HarnessSetup.from_agent(agent)

    socket
    |> assign(:setup_edited?, false)
    |> assign(:new_key, nil)
    |> assign(
      :connections,
      HarnessSetup.connections(
        Agents.list_agents_by_company(agent.company_id),
        agent.id,
        shared_key_names(agent.company_id)
      )
    )
    |> assign(:saved_draft, draft)
    |> assign(:draft, draft)
    |> assign(:setup_errors, HarnessSetup.errors(draft))
    |> assign(:save_refusal, [])
    |> assign(:spending_limit_items, RuntimePreflight.spending_limit_items(agent))
    |> assign(:env_rows, Enum.map(Enum.sort(draft["env"]), fn {k, v} -> %{key: k, value: v} end))
    |> assign(:more_open, false)
    |> assign(:native_defaults, Defaults.effective(socket.assigns[:current_company]))
    |> assign(:adapter_health_check_result, nil)
    |> assign(:instruction_patch_feedback, nil)
    |> assign(:permissions, normalise_permissions(agent.permissions))
    |> assign(:form, to_form(Agents.change_agent(agent)))
  end

  # The key names "Same as" may copy: another agent's own secrets are not readable here.
  defp shared_key_names(company_id),
    do: for(s <- Secrets.list_secrets(company_id), s.scope in ~w(company instance), do: s.key)

  # One form change: env rows become the draft's `env` map (put_params keeps a
  # stored secret that posts back blank), identity goes to the agent form.
  defp apply_setup_params(socket, agent_params, params) do
    env_rows = env_rows_from_params(params, socket.assigns.env_rows)
    agent_params = Map.put(agent_params, "env", env_map_from_rows(env_rows))
    draft = HarnessSetup.put_params(socket.assigns.draft, agent_params)

    changeset =
      socket.assigns.agent
      |> Agents.change_agent(identity_params(agent_params))
      |> Map.put(:action, :validate)

    socket
    |> assign_draft(draft)
    |> assign(:env_rows, shown_env_rows(env_rows, draft["env"]))
    |> assign(:permissions, permissions_from_params(params, socket.assigns.permissions))
    |> assign(:form, to_form(changeset))
    |> assign(:instruction_patch_feedback, nil)
  end

  # Spec 03 R9-R13: the inline new key leaves the params before the draft sees
  # them; the socket keeps only its sealed copy (PendingKey).
  defp take_new_key(socket, agent_params, params) do
    %{agent: agent, draft: draft, new_key: new_key} = socket.assigns
    harness = agent_params["harness"] || draft["harness"]
    h = Map.merge(get_in(draft, ["h", harness]) || %{}, agent_params["h"] || %{})

    {agent_params, new_key} =
      PendingKey.take(
        agent_params,
        params["_target"],
        new_key,
        agent.company_id,
        HarnessSetup.default_key_names(harness, h)
      )

    {assign(socket, :new_key, new_key), agent_params}
  end

  # The save committed the new key although the agent's change did not land
  # (board approval, permissions): it is a saved secret now, so reload the names.
  defp key_saved(%{assigns: %{new_key: nil}} = socket), do: socket

  defp key_saved(socket),
    do: socket |> assign(:new_key, nil) |> assign_agent_record(socket.assigns.agent)

  # The dropped key's name goes back to Default in the harness that held it.
  defp forget_new_key_name(draft, harness, %{name: name}) do
    if get_in(draft, ["h", harness, "api_key_secret"]) == name,
      do: put_in(draft, ["h", harness, "api_key_secret"], ""),
      else: draft
  end

  defp forget_new_key_name(draft, _harness, nil), do: draft

  defp assign_draft(socket, draft) do
    assign(socket,
      draft: draft,
      setup_errors: HarnessSetup.errors(draft),
      save_refusal: [],
      spending_limit_items: draft_spending_limit_items(socket.assigns.agent, draft),
      setup_edited?: true,
      adapter_health_check_result: nil
    )
  end

  # The spending-limit item for the draft: the agent with the draft applied in
  # memory, not saved. A draft with format faults has no runtime to check yet.
  defp draft_spending_limit_items(agent, draft) do
    case HarnessSetup.to_attrs(agent, draft) do
      {:ok, attrs} ->
        agent
        |> Agents.change_agent(attrs)
        |> Ecto.Changeset.apply_changes()
        |> RuntimePreflight.spending_limit_items()

      {:error, _errors} ->
        []
    end
  end

  # The ink's "Not saved" line: each refused field's label, the id it links to and the reason.
  defp save_refusal(draft, errors) do
    harness = draft["harness"]
    labels = Map.new(HarnessSetup.fields(harness), fn {field, label, _kind} -> {field, label} end)

    for {key, message} <- errors do
      case key do
        "h." <> field ->
          {labels[field] || field, "agent-#{dashed(harness)}-#{dashed(field)}", message}

        "backup" <> _ ->
          {"Backup runtime", "agent-backup", message}

        "rates" ->
          {"Billing", "agent-billing", message}

        _env ->
          {"Environment and keys", "agent-env-vars", message}
      end
    end
  end

  defp dashed(text), do: String.replace(text, "_", "-")

  defp update_harness_field(%{assigns: %{draft: draft}} = socket, field, kind, fun) do
    harness = draft["harness"]

    if Enum.any?(HarnessSetup.fields(harness), &match?({^field, _label, ^kind}, &1)) do
      assign_draft(socket, update_in(draft, ["h", harness, field], &fun.(List.wrap(&1))))
    else
      socket
    end
  end

  # Secret values render and post back empty; the row keeps showing the
  # draft's kept value, so the card can say it is saved.
  defp shown_env_rows(rows, env) do
    Enum.map(rows, fn %{key: key, value: value} = row ->
      if value == "" and HarnessSetup.secret_name?(key),
        do: %{row | value: Map.get(env, String.trim(key), "")},
        else: row
    end)
  end

  defp studio_adapter(draft, agent),
    do: HarnessSetup.readiness_input(draft).adapter || selected_adapter_from_agent(agent)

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
    # Native reads only company keys that hold a value (spec 03 D8).
    |> assign(
      :native_keys,
      socket.assigns[:current_company] |> Provider.company_key_set() |> Enum.sort()
    )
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
    # The saved agent's runtime (the Setup draft may hold unsaved edits).
    saved = HarnessSetup.from_agent(agent)
    runtime = HarnessSetup.readiness_input(saved)

    assign(socket,
      overview_draft: saved,
      overview_readiness:
        setup_readiness(
          saved,
          agent,
          socket.assigns.secret_count,
          socket.assigns.secret_keys,
          RuntimePreflight.spending_limit_items(agent),
          nil
        ),
      next: overview_next(agent, items, socket),
      # An agent page is not on UserAuth.safe_from/1's list, so links leave without ?from=.
      step_from: nil,
      agent_names: Map.new(team, &{&1.id, &1.name}),
      spending: TeamRail.spending(company_id),
      pill: overview_pill(agent, running?),
      # The Room's presence ring breathes only while a task run is running (R-B47).
      room_live?: Enum.any?(runs, &(&1.status == "running")),
      runtime_label: adapter_label_human(agent.adapter),
      overview_model: runtime.model,
      working_on: working_on(runs, socket.assigns.recent_issues, agent.id, running?),
      last_task: last_task(runs, socket.assigns.recent_issues),
      spend_30d: Finances.spend_for_scope(company_id, "agent", agent.id, "monthly"),
      spend_1d: Finances.spend_for_scope(company_id, "agent", agent.id, "daily"),
      price: price_line(agent, runtime.model),
      key_name: key_name(agent, runtime, RuntimeEnv.from_agent(agent)),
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
  # that the agent's secrets or its env provide. A named key (spec 03 R14) is
  # the only one the run sends, and only from Secrets; Native reads only a
  # company secret with a value (Native.Provider).
  defp key_name(agent, %{adapter: "native", api_key_secret: name}, _env_vars)
       when is_binary(name),
       do:
         if(Provider.company_key_present?(agent.company_id, %{"api_key_secret" => name}),
           do: name
         )

  defp key_name(agent, %{api_key_secret: name}, _env_vars) when is_binary(name),
    do: if(name in Secrets.key_names_for_agent(agent), do: name)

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

  defp credential_keys("openai_chat", runtime), do: openai_chat_credential_keys(runtime)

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
    if socket.assigns[:current_tab], do: socket, else: assign(socket, :current_tab, "chat")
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
  defp parse_tab(_), do: "chat"

  # The page's own links (tabs, files, runs) carry the validated origin, so its
  # "Back to …" stays through them, a reload and the browser's Back.
  defp agent_path(agent_id, nil, []), do: ~p"/agents/#{agent_id}"
  defp agent_path(agent_id, nil, query), do: ~p"/agents/#{agent_id}?#{query}"

  defp agent_path(agent_id, {path, _label}, query),
    do: ~p"/agents/#{agent_id}?#{query ++ [from: path]}"

  # Instructions' and Skills' "‹ Back to …": the tab they were opened from.
  defp back_query("chat"), do: []
  defp back_query(tab), do: [tab: tab]

  defp tab_label("chat"), do: "Chat"
  defp tab_label("dashboard"), do: "Overview"
  defp tab_label("configuration"), do: "Setup"
  defp tab_label("runs"), do: "History"

  defp file_list(%Agent{} = agent) do
    InstructionFiles.list_for_agent(agent)
    |> Enum.map(fn {filename, _content} -> filename end)
  end

  defp file_content(%Agent{} = agent, file) do
    InstructionFiles.get_content(agent, file) || ""
  end

  # ── Configuration form helpers ────────────────────────────────────────

  # The agent-form fields of a Setup change; the draft carries the runtime.
  @identity_fields ~w(name title role parent_id instructions)

  defp identity_params(params), do: params |> Map.take(@identity_fields) |> normalize_parent_id()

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

  defp normalize_env_rows(rows) do
    case List.wrap(rows) do
      [] -> [%{key: "", value: ""}]
      rows -> rows
    end
  end

  defp model_pricing(pricing, model) do
    case model_pricing_map(pricing)[model] do
      %{} = rates -> rates
      _ -> %{}
    end
  end

  defp model_pricing_map(%{} = pricing), do: pricing
  defp model_pricing_map(_pricing), do: %{}

  defp env_map_from_rows(rows) do
    rows
    |> List.wrap()
    |> Enum.reject(fn %{key: key} -> String.trim(to_string(key || "")) == "" end)
    |> Enum.reduce(%{}, fn %{key: key, value: value}, acc ->
      Map.put(acc, String.trim(to_string(key)), to_string(value || ""))
    end)
  end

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

  defp selected_adapter_from_agent(%Agent{adapter: nil}), do: "claude_code"

  defp selected_adapter_from_agent(%Agent{adapter: adapter}),
    do: adapter |> to_string() |> normalize_adapter()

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

  # ── Setup tab: readiness, the ink and its change list ──────────────────

  # Readiness of a draft (Setup's ink, and the Overview with the saved draft).
  # `pending_key` (new_key_name/2) counts as present: Save creates it (spec 03 R10).
  # `pending_fault` (the pending key's error) holds the named key item: the
  # name may exist, yet Save refuses it.
  defp setup_readiness(
         draft,
         agent,
         secret_count,
         secret_keys,
         spending_limit_items,
         pending_key,
         pending_fault \\ nil
       ) do
    runtime =
      draft
      |> HarnessSetup.readiness_input()
      |> Map.merge(%{
        agent: agent,
        env_vars: draft["env"] || %{},
        secret_count: secret_count,
        secret_keys: secret_keys,
        spending_limit_items: spending_limit_items,
        pending_key: pending_key,
        pending_fault: pending_fault
      })

    adapter_readiness(runtime.adapter || selected_adapter_from_agent(agent), runtime)
  end

  defp ink_status(%{status: status, label: label}) when status in [:ready, :review_mode],
    do: {:ok, label}

  defp ink_status(%{status: :missing_config, label: label}), do: {:warn, label}
  defp ink_status(%{label: label}), do: {:err, label}

  defp setup_heading(%{"harness" => nil}, agent), do: adapter_label(agent.adapter)

  defp setup_heading(%{"harness" => harness}, _agent),
    do: Enum.find_value(HarnessSetup.catalog(), &(&1.id == harness && &1.title))

  defp setup_notes(%{"harness" => same}, %{"harness" => same}, _agent), do: []

  defp setup_notes(_saved, draft, agent),
    do: ["Its next run starts on #{setup_heading(draft, agent)}."]

  # The pending key's name once Save can create it: a key is typed and the name
  # is free and well formed (spec 03 R10, R12). A refused name is never promised.
  defp new_key_name(%{error: nil} = new_key, errors),
    do: if(errors["h.api_key_secret"], do: nil, else: PendingKey.ready_name(new_key))

  defp new_key_name(_new_key, _errors), do: nil

  defp new_key_notes(nil), do: []
  defp new_key_notes(name), do: ["Saves a new company secret #{name}."]

  defp active_runs(runs),
    do: Enum.count(List.wrap(runs), &(&1.status in ["running", "queued", "pending"]))

  # One line per unsaved change: the draft's, then identity and permissions.
  defp setup_changes(saved, draft, agent, form, permissions, reports_to, new_key) do
    new_key_change(HarnessSetup.changes(saved, draft), saved, new_key) ++
      identity_changes(agent, form, reports_to) ++ permission_changes(agent, permissions)
  end

  # A pending new key is unsaved even when its name equals the saved one.
  # A refused one (taken name) says it will not be saved.
  defp new_key_change(changes, _saved, nil), do: changes

  defp new_key_change(changes, saved, %{name: name, error: error}) do
    from = get_in(saved, ["h", saved["harness"], "api_key_secret"])
    to = "new key " <> name <> if(error, do: " (fix the name or key)", else: "")

    if Enum.any?(changes, &(&1.label == "API key")),
      do: Enum.map(changes, &if(&1.label == "API key", do: %{&1 | to: to}, else: &1)),
      else:
        changes ++ [%{label: "API key", from: if(from in [nil, ""], do: "—", else: from), to: to}]
  end

  defp identity_changes(agent, form, reports_to) do
    manager = fn id ->
      id = to_string(id || "")

      Enum.find_value(reports_to, "No manager", fn {label, value} ->
        (id != "" and value == id) && label
      end)
    end

    instructions = to_string(agent.instructions || "")

    [
      {"Name", agent.name, form[:name].value},
      {"Title", agent.title, form[:title].value},
      {"Role", role_label(agent.role),
       role_label(Agent.normalize_role(form[:role].value) || agent.role)},
      {"Reports to", manager.(agent.parent_id), manager.(form[:parent_id].value)},
      {"Custom instructions", instructions, to_string(form[:instructions].value || instructions)}
    ]
    |> Enum.reject(fn {_label, from, to} -> to_string(from || "") == to_string(to || "") end)
    |> Enum.map(fn
      {"Custom instructions" = label, _from, _to} -> %{label: label, from: "saved", to: "edited"}
      {label, from, to} -> %{label: label, from: dash(from), to: dash(to)}
    end)
  end

  defp permission_changes(agent, permissions) do
    saved = normalise_permissions(agent.permissions)

    for {key, label} <- [
          {"can_create_agents", "Create new agents"},
          {"can_assign_tasks", "Assign tasks"},
          {"can_approve", "Approve work"}
        ],
        !!saved[key] != !!permissions[key],
        do: %{label: label, from: on_off(saved[key]), to: on_off(permissions[key])}
  end

  defp dash(value) when value in [nil, ""], do: "—"
  defp dash(value), do: to_string(value)

  defp on_off(true), do: "on"
  defp on_off(_value), do: "off"

  defp adapter_readiness(adapter, runtime) do
    adapter = normalize_adapter(adapter)
    autonomy_enabled? = Cympho.Orchestrator.Dispatcher.enabled?()

    # Spending limit items come from the draft applied to the agent in memory
    # (assign_draft/2): the runtime the dispatch gate will check once saved.
    spending_items = runtime.spending_limit_items

    items =
      [selected_adapter_item(adapter, Map.get(runtime, :process_preset))] ++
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

  defp selected_adapter_item(adapter, process_preset) do
    label = HarnessSetup.harness_title(adapter, process_preset) || adapter_label_human(adapter)
    readiness_item(:ok, "Selected adapter", label)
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
    # A draft with a harness is the whole runtime: a blank command runs the
    # server default, not the saved agent's command.
    agent = if runtime.adapter, do: %Agent{adapter: :claude_code}, else: runtime.agent
    command = first_present([runtime.command, adapter_runtime_label(agent), "claude"])

    [
      command_item("Runtime command", command,
        shell?: true,
        sandbox: {"claude_code", command_source(runtime)},
        target_id: "agent-runtime-profile",
        target_label: "Open How it runs"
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
        target_label: "Open How it runs"
      ),
      codex_model_item(runtime.model),
      credentials_item(runtime, ["OPENAI_API_KEY", "CODEX_API_KEY"], "OpenAI/Codex key",
        target_id: "agent-env-vars",
        target_label: "Add env var"
      ),
      readiness_item(
        :ok,
        "Invocation",
        "Runs as codex --model #{runtime.model || CodexAdapter.default_model()}."
      )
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

  defp readiness_items("process", %{process_preset: "antigravity"} = runtime) do
    [
      command_item("Command", runtime.command,
        sandbox: {"process", :agent},
        target_id: "agent-antigravity-command",
        target_label: "Edit command"
      ),
      readiness_item(:ok, "Model", "agy picks its own model.")
    ]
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
      native_options: Map.get(runtime, :native_options),
      pending_key: Map.get(runtime, :pending_key),
      pending_fault: Map.get(runtime, :pending_fault)
    })
  end

  defp readiness_items(_adapter, _runtime) do
    [
      readiness_item(
        :attention,
        "Adapter contract",
        "This adapter does not yet expose runtime readiness checks.",
        target_id: "agent-runtime-profile",
        target_label: "Open How it runs"
      )
    ]
  end

  # A blank Codex model is allowed: the adapter then runs its default (spec 02, Q2).
  defp codex_model_item(model) when model in [nil, ""] do
    readiness_item(
      :attention,
      "Codex model",
      "Type a model; blank runs the adapter default #{CodexAdapter.default_model()}.",
      target_id: "agent-codex-model",
      target_label: "Choose model"
    )
  end

  defp codex_model_item(model), do: readiness_item(:ok, "Codex model", model)

  # A named key (spec 03 R15, A5) comes from Secrets only: no wrapper exemption,
  # and an env row of that name does not count.
  defp claude_credentials_item(_command, %{api_key_secret: name} = runtime)
       when is_binary(name) and name != "",
       do: RuntimePreflight.named_key_item(runtime, name, "Credentials")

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

  defp credentials_item(%{api_key_secret: name} = runtime, _keys, label, _opts)
       when is_binary(name) and name != "",
       do: RuntimePreflight.named_key_item(runtime, name, label)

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
      is_nil(runtime.adapter) and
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
end
