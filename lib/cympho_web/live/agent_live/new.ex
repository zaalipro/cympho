defmodule CymphoWeb.AgentLive.New do
  use CymphoWeb, :live_view
  require Logger

  alias Cympho.AgentHeartbeat
  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Agents.HarnessSetup
  alias Cympho.Agents.RolePlaybook
  alias Cympho.Agents.RuntimeEnv
  alias Cympho.Adapters.RuntimeOptions
  alias Cympho.Comments
  alias Cympho.Issues.AutoAssignment
  alias Cympho.Native.Options
  alias Cympho.Native.Provider

  import CymphoWeb.HarnessSetupComponents,
    only: [
      harness_switcher: 1,
      harness_cards: 1,
      role_chips: 1,
      reports_to_chips: 1,
      ink_summary: 1,
      ink_memory: 1,
      advanced_more: 1
    ]

  import CymphoWeb.SetupControls, only: [row: 1, text_field: 1]

  alias Cympho.OrgHealth
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Secrets
  alias CymphoWeb.AgentLive.PendingKey
  alias CymphoWeb.UserAuth

  @default_role "engineer"
  @repo_delivery_roles Agent.pr_delivery_roles()

  # The form's own fields; every other `agent[...]` param belongs to the draft.
  @identity_keys ~w(name role parent_id instructions)

  @impl true
  def mount(params, _session, socket) do
    company = socket.assigns[:current_company]
    role = prefill_role(params)
    connections = connections(company)
    {draft, prefill} = initial_draft(params, company, connections)

    {:ok,
     socket
     |> assign(:page_title, "Hire")
     |> assign(:pending_approval_id, nil)
     |> assign(:form_rev, 0)
     |> assign(:more_open, false)
     |> assign(:new_key, nil)
     |> assign(:connections, connections)
     |> assign(:hire_context, hire_context(params, company, role))
     |> assign(:return_to, return_to(params))
     |> assign(:prefill, prefill)
     |> assign(:reports_to_options, reports_to_options(company, nil))
     |> assign(:native_defaults, Cympho.Native.Defaults.effective(company))
     |> assign(:env_text, RuntimeEnv.to_text(draft["env"]))
     |> assign(:draft, draft)
     |> assign_identity(initial_attrs(params, company, role), nil)
     |> refresh()}
  end

  @impl true
  def handle_event("validate", %{"agent" => agent_params} = params, socket) do
    {agent_params, socket} = take_new_key(socket, agent_params, params["_target"])
    {:noreply, socket |> apply_params(agent_params) |> refresh()}
  end

  def handle_event("pick_harness", %{"harness" => harness}, socket) do
    draft = socket.assigns.draft
    picked = HarnessSetup.put_harness(draft, harness)
    switched? = picked["harness"] != draft["harness"]

    # A harness's first visit takes the company's OpenAI Chat secrets, as at
    # mount, then its first connection (spec 03 R25).
    picked =
      if not Map.has_key?(draft["h"] || %{}, picked["harness"]),
        do:
          picked
          |> overlay_company_openai_chat(socket.assigns[:current_company])
          |> HarnessSetup.prefill_connection(socket.assigns.connections),
        else: picked

    # A switch drops the pending key (spec 03 R17) and the name it wrote, so a
    # return to that harness shows Default, not a secret that was never saved.
    {picked, new_key} =
      if switched? and socket.assigns.new_key,
        do: {put_in(picked, ["h", draft["harness"], "api_key_secret"], ""), nil},
        else: {picked, socket.assigns.new_key}

    {:noreply,
     socket
     |> assign(:draft, picked)
     |> assign_new_key(new_key)
     |> bump_form_rev(switched?)
     |> refresh()}
  end

  # "Same as" (spec 03 R24, R26): copies another agent's setup; an unknown id does nothing.
  def handle_event("use_connection", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.connections, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      connection ->
        {:noreply,
         socket
         |> assign(:draft, HarnessSetup.put_connection(socket.assigns.draft, connection))
         |> assign_new_key(nil)
         |> bump_form_rev(true)
         |> refresh()}
    end
  end

  def handle_event("toggle_more_harnesses", _params, socket) do
    {:noreply, update(socket, :more_open, &(!&1))}
  end

  def handle_event("reset_native_options", _params, socket) do
    draft =
      Map.update(socket.assigns.draft, "native", Options.defaults(), &Options.reset_to_preset/1)

    {:noreply, socket |> assign(:draft, draft) |> bump_form_rev(true) |> refresh()}
  end

  def handle_event("kv_add", %{"field" => field}, socket) do
    {:noreply, update_harness_field(socket, field, :rows, &(&1 ++ [["", ""]]))}
  end

  def handle_event("kv_remove", %{"field" => field, "index" => index}, socket) do
    {:noreply, update_harness_field(socket, field, :rows, &delete_at(&1, index))}
  end

  def handle_event("tok_add", %{"field" => field, "value" => value}, socket) do
    case String.trim(to_string(value)) do
      "" -> {:noreply, socket}
      token -> {:noreply, update_harness_field(socket, field, :list, &(&1 ++ [token]))}
    end
  end

  def handle_event("tok_remove", %{"field" => field, "index" => index}, socket) do
    {:noreply, update_harness_field(socket, field, :list, &delete_at(&1, index))}
  end

  def handle_event("save", %{"agent" => agent_params} = params, socket) do
    {rev, agent_params} = Map.pop(agent_params, "form_rev")

    if stale_form?(rev, socket) do
      {:noreply,
       put_flash(
         socket,
         :error,
         "The form changed while you clicked Hire. Check it and click Hire again."
       )}
    else
      {agent_params, socket} = take_new_key(socket, agent_params, params["_target"])
      socket |> apply_params(agent_params) |> refresh() |> save_agent()
    end
  end

  defp save_agent(socket) do
    readiness = socket.assigns.hire_readiness

    if readiness.status in [:needs_key, :needs_config] do
      {:noreply,
       put_flash(
         socket,
         :error,
         if(readiness.status == :needs_key,
           do:
             "Add #{readiness.primary_key} before hiring — this agent cannot run without a provider key.",
           else: readiness.summary
         )
       )}
    else
      case HarnessSetup.to_attrs(%Agent{}, socket.assigns.draft) do
        {:ok, attrs} ->
          create_agent(socket, attrs)

        {:error, _errors} ->
          {:noreply, put_flash(socket, :error, "Fix the marked fields, then click Hire again.")}
      end
    end
  end

  defp create_agent(socket, attrs) do
    params =
      socket.assigns.agent_params
      |> Map.merge(attrs)
      |> normalize_parent_id()
      |> maybe_put_company_id(socket.assigns[:current_company])

    # A pasted key becomes a company secret in the same transaction (spec 03 R11).
    saved =
      PendingKey.save(
        socket.assigns.new_key,
        get_in(socket.assigns, [:current_user, :id]),
        company_id(socket),
        "API key for #{params["name"]}, added from Hire",
        fn -> Agents.create_agent(params) end
      )

    case saved do
      {:ok, agent} ->
        socket = maybe_assign_waiting_role_work(socket, agent)
        {:noreply, push_navigate(socket, to: socket.assigns.return_to || ~p"/agents")}

      {:error, :pending_board_approval, approval_id} ->
        # The key was saved with the request; the names reload with it.
        socket =
          socket
          |> put_flash(
            :info,
            "Agent hire requires board approval. " <>
              "A request has been submitted and is pending review."
          )
          |> assign(:pending_approval_id, approval_id)
          |> assign_new_key(nil)
          |> refresh()

        {:noreply, socket}

      # R12: under the key field too, and the gate waits on it; the next change recomputes it.
      {:error, {:new_key, message}} ->
        {:noreply,
         socket
         |> put_flash(:error, message)
         |> assign(:new_key, %{socket.assigns.new_key | error: message})
         |> refresh()}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(Map.put(changeset, :action, :insert)))}
    end
  end

  # Takes the inline "+ New key" out of one form change (spec 03 R9-R13):
  # only its sealed copy is kept, in `:new_key`.
  defp take_new_key(socket, agent_params, target) do
    draft = socket.assigns.draft
    harness = draft["harness"]
    default_names = HarnessSetup.default_key_names(harness, get_in(draft, ["h", harness]) || %{})

    {agent_params, new_key} =
      PendingKey.take(
        agent_params,
        target,
        socket.assigns.new_key,
        company_id(socket),
        default_names
      )

    {agent_params, assign_new_key(socket, new_key)}
  end

  # The key row's Name and Key fields are drawn by the server, so a Hire sent
  # before a pending name appears, changes or goes is refused (stale_form?/2).
  defp assign_new_key(socket, new_key) do
    socket
    |> assign(:new_key, new_key)
    |> bump_form_rev(key_name(socket.assigns.new_key) != key_name(new_key))
  end

  defp key_name(%{name: name}), do: name
  defp key_name(nil), do: nil

  defp company_id(socket) do
    case socket.assigns[:current_company] do
      %{id: id} -> id
      _ -> nil
    end
  end

  # "Same as" (spec 03 R22): the company's other agents' setups. A key name is
  # copied only from company and instance secrets, which the new agent can read.
  defp connections(%{id: company_id}) do
    shared = for s <- Secrets.list_secrets(company_id), s.scope in ~w(company instance), do: s.key
    company_id |> Agents.list_agents_by_company() |> HarnessSetup.connections(nil, shared)
  end

  defp connections(_company), do: []

  # One form change: the Who and Instructions fields go to the changeset,
  # env_text to the env box, and everything else to the "How it runs" draft.
  defp apply_params(socket, agent_params) do
    identity =
      socket.assigns.agent_params
      |> Map.merge(Map.take(agent_params, @identity_keys))
      |> maybe_refresh_instructions_for_role()

    draft_params = Map.drop(agent_params, ["form_rev", "env_text" | @identity_keys])

    env_text =
      if is_binary(agent_params["env_text"]),
        do: agent_params["env_text"],
        else: socket.assigns.env_text

    socket
    |> assign(:draft, HarnessSetup.put_params(socket.assigns.draft, draft_params))
    |> assign(:env_text, env_text)
    |> assign_identity(identity, :validate)
  end

  defp assign_identity(socket, attrs, action) do
    changeset =
      %Agent{}
      |> Agents.change_agent(
        attrs
        |> normalize_parent_id()
        |> maybe_put_company_id(socket.assigns[:current_company])
      )
      |> Map.put(:action, action)

    socket
    |> assign(:agent_params, attrs)
    |> assign(:form, to_form(changeset))
  end

  # The draft's env is the env box; then everything derived from the draft.
  defp refresh(socket) do
    company = socket.assigns[:current_company]
    new_key = socket.assigns.new_key
    draft = Map.put(socket.assigns.draft, "env", RuntimeEnv.parse_text(socket.assigns.env_text))
    secrets = secret_keys(company, draft)
    path = current_hire_form_path(socket.assigns.form, socket.assigns.prefill, draft)

    errors = HarnessSetup.errors(draft)
    # A pasted key counts once Hire can save it (spec 03 R10).
    ready_keys =
      secrets
      |> available_keys(draft)
      |> MapSet.union(MapSet.new(List.wrap(saveable_key(new_key, errors))))

    readiness =
      company
      |> hire_readiness(draft, errors, ready_keys, path)
      |> ask_for_new_key(new_key, new_key_fault(new_key, errors))

    socket
    |> assign(:draft, draft)
    |> assign(:errors, errors)
    # The key row offers secret names only (D8); the cards add the env rows themselves.
    |> assign(:secret_keys, secrets |> MapSet.to_list() |> Enum.sort())
    |> assign(:hire_form_path, path)
    |> assign(:hire_readiness, readiness)
  end

  # What stops Hire from saving the pending key (spec 03 R12): a bad or taken
  # name, else no key typed. nil when there is no pending key, or it can be saved.
  defp new_key_fault(nil, _errors), do: nil

  defp new_key_fault(new_key, errors),
    do:
      errors["h.api_key_secret"] || new_key.error ||
        if(PendingKey.ready_name(new_key) == nil, do: "Paste the key, or pick a saved one.")

  # The pending name, once Hire can save it: a taken or badly formed name, or
  # one with no key typed, never reads as present.
  defp saveable_key(new_key, errors),
    do: if(new_key_fault(new_key, errors) == nil, do: PendingKey.ready_name(new_key))

  # A pending key the gate is waiting on is fixed on this page, so the gate
  # says what is wrong with it and links nowhere (spec 03 R12).
  defp ask_for_new_key(%{status: :needs_key, primary_key: name} = readiness, %{name: name}, fault)
       when is_binary(fault),
       do: %{readiness | status: :needs_config, summary: fault, setup_path: nil}

  # A taken name reads as present (the secret exists), yet Hire refuses it.
  defp ask_for_new_key(%{status: :ready} = readiness, %{}, fault) when is_binary(fault),
    do: %{
      readiness
      | status: :needs_config,
        label: "Needs a key",
        summary: fault,
        can_hire: false
    }

  defp ask_for_new_key(readiness, _new_key, _fault), do: readiness

  # A server-side change redraws fields the browser has not drawn yet, so a
  # Hire sent with the older form_rev is refused (stale_form?/2).
  defp bump_form_rev(socket, true), do: update(socket, :form_rev, &(&1 + 1))
  defp bump_form_rev(socket, false), do: socket

  # Token and row edits of the selected harness (args, templates, headers, context).
  defp update_harness_field(socket, field, kind, fun) do
    draft = socket.assigns.draft
    harness = draft["harness"]

    if Enum.any?(HarnessSetup.fields(harness), &match?({^field, _label, ^kind}, &1)) do
      draft =
        update_in(draft, [Access.key("h", %{}), Access.key(harness, %{})], fn h ->
          Map.put(h, field, fun.(List.wrap(h[field])))
        end)

      socket |> assign(:draft, draft) |> bump_form_rev(true) |> refresh()
    else
      socket
    end
  end

  defp delete_at(list, index) do
    case Integer.parse(to_string(index)) do
      {i, ""} -> List.delete_at(list, i)
      _ -> list
    end
  end

  # A form sent before the browser drew the server's last harness, reset or
  # token change carries an older form_rev. Params without one are current.
  defp stale_form?(rev, socket),
    do: is_binary(rev) and rev != Integer.to_string(socket.assigns.form_rev)

  defp maybe_put_company_id(params, %{id: company_id}) do
    Map.put(params, "company_id", company_id)
  end

  defp maybe_put_company_id(params, _), do: params

  defp initial_attrs(params, company, role) do
    %{"role" => to_string(role), "instructions" => RolePlaybook.default_overrides_template(role)}
    |> maybe_put_prefill_name(params, role)
    |> maybe_put_prefill_parent(params, company)
  end

  # A deep link `?runtime_profile_id=` prefills that profile's values (the id is
  # never stored). Otherwise the company default, with its OpenAI Chat secrets,
  # then its first connection (spec 03 R25).
  defp initial_draft(params, company, connections) do
    id = params["runtime_profile_id"]

    case HarnessSetup.prefill_from_profile(id) do
      nil ->
        draft =
          company
          |> default_adapter()
          |> HarnessSetup.blank()
          |> overlay_company_openai_chat(company)
          |> HarnessSetup.prefill_connection(connections)

        {draft, nil}

      draft ->
        {draft, {id, draft["harness"]}}
    end
  end

  defp prefill_role(%{"role" => role}) do
    Agent.normalize_role(role) || Agent.normalize_role(@default_role)
  end

  defp prefill_role(_params), do: Agent.normalize_role(@default_role)

  defp maybe_put_prefill_name(attrs, params, role) do
    case clean_prefill_string(Map.get(params, "name")) do
      nil ->
        if Map.has_key?(params, "role"),
          do: Map.put(attrs, "name", Agent.role_label(role)),
          else: attrs

      name ->
        Map.put(attrs, "name", name)
    end
  end

  defp maybe_put_prefill_parent(attrs, params, company) do
    parent_id = clean_prefill_string(Map.get(params, "parent_id"))

    if valid_parent_id?(company, parent_id),
      do: Map.put(attrs, "parent_id", parent_id),
      else: attrs
  end

  defp valid_parent_id?(_company, nil), do: false

  defp valid_parent_id?(%{id: company_id}, parent_id) do
    company_id
    |> Agents.list_agents_by_company()
    |> Enum.any?(&(&1.id == parent_id))
  end

  defp valid_parent_id?(_company, _parent_id), do: false

  defp clean_prefill_string(value) when is_binary(value) do
    value = value |> String.trim() |> String.slice(0, 120)
    if value == "", do: nil, else: value
  end

  defp clean_prefill_string(_value), do: nil

  defp hire_context(%{"role" => _role}, %{id: company_id}, role) when is_atom(role) do
    company_id
    |> OrgHealth.snapshot()
    |> Map.get(:role_demand_gaps, [])
    |> Enum.find(&(&1.role == role))
    |> case do
      nil ->
        nil

      gap ->
        %{
          label: gap.label,
          role: role,
          open_issues: gap.open_issues,
          examples: gap.examples,
          suggested_parent: gap.suggested_parent
        }
    end
  end

  defp hire_context(_params, _company, _role), do: nil

  defp return_to(%{"return_to" => return_to}), do: UserAuth.safe_return_path(return_to)
  defp return_to(_params), do: nil

  defp maybe_assign_waiting_role_work(socket, %Agent{company_id: company_id, role: role} = agent) do
    case socket.assigns[:hire_context] do
      %{role: ^role} when is_binary(company_id) ->
        case AutoAssignment.assign_waiting_role_work_with_issues(company_id, role) do
          {:ok, assigned_issues, queued} ->
            ensure_agent_heartbeat(agent)
            add_staffing_hire_receipts(assigned_issues, agent)
            wake_count = enqueue_staffing_hire_wakes(assigned_issues, agent)

            put_flash(
              socket,
              :info,
              demand_hire_flash(agent, length(assigned_issues), queued, wake_count)
            )

          _ ->
            socket
        end

      _ ->
        socket
    end
  end

  defp add_staffing_hire_receipts(assigned_issues, %Agent{} = agent) do
    Enum.each(assigned_issues, fn issue ->
      _ = system_comment(issue, staffing_hire_receipt(issue, agent))
    end)
  end

  defp staffing_hire_receipt(issue, %Agent{} = agent) do
    role = Agent.normalize_role(issue.assigned_role) || agent.role
    role_label = Agent.role_label(role)
    name = agent.name || agent.id

    "[handoff] Demand-backed hire assigned this #{role_label} issue to #{name}. " <>
      "Why: queued #{String.downcase(role_label)} work had #{staffing_gap_reason(role)}. " <>
      "Current state: assigned and queued for manual dispatch. " <>
      "Next decision: #{name} should produce delivery evidence, hand off to the right role, or block with a recoverable reason. " <>
      "Restart packet: read the issue brief, acceptance criteria, latest comments, and this staffing receipt before acting."
  end

  defp staffing_gap_reason(role) when role in @repo_delivery_roles,
    do: "no eligible repo-capable owner"

  defp staffing_gap_reason(_role), do: "no eligible owner"

  defp system_comment(issue, body) do
    Comments.create_comment(%{
      body: body,
      author_type: "system",
      author_id: "00000000-0000-0000-0000-000000000000",
      issue_id: issue.id
    })
  end

  defp ensure_agent_heartbeat(%Agent{id: agent_id, name: name}) do
    case AgentHeartbeat.start_for_agent(agent_id) do
      {:ok, _pid} ->
        :ok

      {:error, :already_started} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[AgentLive.New] demand-backed hire #{name || agent_id} created but heartbeat did not start: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp enqueue_staffing_hire_wakes(assigned_issues, %Agent{id: agent_id, role: role}) do
    assigned_issues
    |> Enum.count(fn issue ->
      case Dispatcher.enqueue_wake(issue.id, "manual_dispatch", %{
             "source" => "demand_backed_hire",
             "agent_id" => agent_id,
             "role" => to_string(role)
           }) do
        {:ok, _} -> true
        _ -> false
      end
    end)
  end

  defp demand_hire_flash(%Agent{name: name}, assigned, _queued, wake_count) when assigned > 0 do
    "#{name} created, assigned to #{assigned} waiting #{plural_noun(assigned, "issue")}, and queued #{wake_count} #{plural_noun(wake_count, "wake")}."
  end

  defp demand_hire_flash(%Agent{name: name}, _assigned, queued, _wake_count) when queued > 0 do
    "#{name} created. #{queued} waiting #{plural_noun(queued, "issue")} still need eligible capacity."
  end

  defp demand_hire_flash(%Agent{name: name}, _assigned, _queued, _wake_count) do
    "#{name} created. No matching waiting issues needed assignment."
  end

  defp normalize_parent_id(params) do
    case Map.get(params, "parent_id") do
      "" -> Map.put(params, "parent_id", nil)
      _ -> params
    end
  end

  # When the user changes role, refresh the instructions field if it's still
  # one of the role-template defaults (i.e. they haven't customised it yet).
  # Custom text is left alone so we never overwrite the user's writing.
  defp maybe_refresh_instructions_for_role(%{"role" => role} = params) do
    role_atom = parse_role(role)
    current = Map.get(params, "instructions", "") || ""

    if role_atom != nil and looks_like_default_template?(current) do
      Map.put(params, "instructions", RolePlaybook.default_overrides_template(role_atom))
    else
      params
    end
  end

  defp maybe_refresh_instructions_for_role(params), do: params

  defp parse_role(role) when is_binary(role) do
    Agent.normalize_role(role)
  end

  defp parse_role(_), do: nil

  defp looks_like_default_template?(""), do: true

  defp looks_like_default_template?(text) when is_binary(text) do
    Enum.any?(Agent.role_options(), fn role ->
      RolePlaybook.default_overrides_template(role) == text
    end)
  end

  defp looks_like_default_template?(_), do: false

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

  defp default_adapter(company) do
    if company_openai_chat_ready?(company), do: "openai_chat", else: "claude_code"
  end

  defp company_openai_chat_ready?(%{id: company_id}) do
    present?(company_secret(company_id, "OPENAI_CHAT_ENDPOINT")) and
      present?(company_secret(company_id, "LLMOTIONS_API_KEY"))
  end

  defp company_openai_chat_ready?(_), do: false

  # A blank OpenAI Chat endpoint and model take the company's secrets.
  defp overlay_company_openai_chat(%{"harness" => "openai_chat"} = draft, %{id: company_id}) do
    h = get_in(draft, ["h", "openai_chat"]) || %{}

    fill =
      for {field, key} <- [{"endpoint", "OPENAI_CHAT_ENDPOINT"}, {"model", "OPENAI_CHAT_MODEL"}],
          not present?(h[field]),
          value = company_secret(company_id, key),
          present?(value),
          into: %{},
          do: {field, value}

    if fill == %{}, do: draft, else: HarnessSetup.put_params(draft, %{"h" => fill})
  end

  defp overlay_company_openai_chat(draft, _company), do: draft

  defp company_secret(company_id, key) do
    case Secrets.get_secret_by_key(company_id, key, scope: "company") do
      {:ok, secret} ->
        case Secrets.get_secret_value(secret.id) do
          {:ok, value} -> value
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp role_label(role), do: Agent.role_label(role)

  defp role_value(form), do: form[:role].value || @default_role

  # The Name row's state: the changeset's first error once the form has changed.
  defp name_state(form) do
    case form[:name].errors do
      [error | _] -> %{status: :err, message: CymphoWeb.CoreComponents.translate_error(error)}
      [] -> %{}
    end
  end

  # The ink summary's status pill.
  defp ink_status(%{status: status, label: label}) when status in [:needs_key, :needs_config],
    do: {:warn, label}

  defp ink_status(_readiness), do: {:ok, "Ready"}

  # The primary's title and screen-reader help, and the ink card's sentence when hiring is open.
  defp hire_help(%{status: :needs_key, primary_key: key}),
    do: "Add #{key} before hiring. This agent cannot run without a provider key."

  defp hire_help(%{status: :needs_config, summary: summary}), do: summary

  defp hire_help(_readiness),
    do:
      "New agents start with this role, company defaults, and reporting line. If work is waiting for this role, it is assigned after hire."

  @doc """
  One line of "what this role actually does" so the hire choice is made
  on behavior, not job-title vibes.
  """
  def role_blurb(role) when is_binary(role) do
    role |> Agent.normalize_role() |> role_blurb()
  end

  def role_blurb(:ceo),
    do: "Triages incoming work, sets priorities, and delegates to the right role."

  def role_blurb(:cto),
    do: "Owns technical direction, reviews engineering output, and unblocks delivery."

  def role_blurb(:engineer),
    do: "Picks up coding tasks, ships changes as PRs, and reports verified results."

  def role_blurb(:release_engineer),
    do: "Prepares releases, merges verified work, and keeps deploys healthy."

  def role_blurb(:qa_engineer),
    do: "Tests delivered work against acceptance criteria and files regressions."

  def role_blurb(:product_manager),
    do: "Turns goals into scoped tasks with clear acceptance criteria."

  def role_blurb(:designer),
    do: "Produces design specs and reviews UI work for consistency."

  def role_blurb(:researcher),
    do: "Investigates questions and returns sourced, decision-ready findings."

  def role_blurb(:marketer),
    do: "Plans and executes growth campaigns with measurable outcomes."

  def role_blurb(:content_strategist),
    do: "Writes and structures content that matches the brand voice."

  def role_blurb(:sales_development),
    do: "Qualifies leads and drafts outreach for the sales pipeline."

  def role_blurb(:customer_support),
    do: "Answers customer issues and escalates product problems with context."

  def role_blurb(_), do: "Works assigned tasks and reports progress owners can read."

  @doc "Default reporting line for a role, used as hire-form guidance."
  def role_reports_to_hint(role) when is_binary(role) do
    role |> Agent.normalize_role() |> role_reports_to_hint()
  end

  def role_reports_to_hint(:ceo), do: "Reports to the board"
  def role_reports_to_hint(:cto), do: "Usually reports to the CEO"

  def role_reports_to_hint(role)
      when role in [:engineer, :release_engineer, :qa_engineer],
      do: "Usually reports to the CTO"

  def role_reports_to_hint(_), do: "Usually reports to the CEO"

  defp secret_setup_path(key, description, return_to) do
    query =
      %{
        "key" => key,
        "scope" => "company",
        "description" => description
      }
      |> maybe_put_return_to(return_to)
      |> URI.encode_query()

    "/settings/secrets?#{query}"
  end

  defp maybe_put_return_to(query, return_to) when is_binary(return_to) and return_to != "" do
    case UserAuth.safe_return_path(return_to) do
      nil -> query
      path -> Map.put(query, "return_to", path)
    end
  end

  defp maybe_put_return_to(query, _return_to), do: query

  defp hire_readiness(company, draft, errors, available_keys, hire_form_path) do
    input = HarnessSetup.readiness_input(draft)

    case hire_config_error(company, draft["harness"], input, errors) do
      nil ->
        case required_provider_keys(input) do
          [] ->
            # Simple-mode card only — keep free of runtime/adapter jargon.
            ready_hire_readiness(
              "Friendly defaults are ready",
              "This agent starts with the role playbook, company defaults, and safe handoff behavior. No key is required for this setup."
            )

          keys ->
            present_key = Enum.find(keys, &MapSet.member?(available_keys, &1))

            if is_binary(present_key) do
              ready_hire_readiness(
                "Friendly defaults are ready",
                "This agent starts with the role playbook, company defaults, and #{present_key}. Switch to Advanced only when you need to change how it runs."
              )
            else
              primary = List.first(keys)

              setup_path =
                secret_setup_path(primary, "#{primary} runtime credential", hire_form_path)

              %{
                status: :needs_key,
                label: "Needs a key",
                summary:
                  "Add #{primary} before hiring. Without it this agent cannot run, even though the role defaults look complete.",
                primary_key: primary,
                required_keys: keys,
                setup_path: setup_path,
                can_hire: false
              }
            end
        end

      message ->
        %{
          status: :needs_config,
          label: "Needs setup",
          summary: message,
          primary_key: nil,
          required_keys: [],
          setup_path: nil,
          can_hire: false
        }
    end
  end

  # Agrenting agents are hired from the marketplace, which sets their remote agent.
  defp hire_config_error(_company, "agrenting", _input, _errors),
    do: "Hire Agrenting agents from the marketplace."

  defp hire_config_error(company, "native", input, errors),
    do: native_config_error(company, input.native_profile || %{}) || native_field_error(errors)

  defp hire_config_error(_company, _harness, _input, _errors), do: nil

  # Native's own field faults (a blank or out-of-range context window) also hold Hire.
  defp native_field_error(errors) do
    Enum.find_value(HarnessSetup.fields("native"), fn {field, label, _kind} ->
      if message = errors["h." <> field], do: "#{label}: #{message}"
    end)
  end

  defp native_config_error(company, effective) do
    case Cympho.Adapters.NativeAdapter.validate_config(effective) do
      # A blank model or endpoint names the field to type; other refusals read as the adapter says.
      {:error, message} ->
        cond do
          effective["provider"] not in Provider.providers() ->
            message

          not present?(effective["model"]) ->
            "Type a model for the Native agent."

          effective["provider"] == "openai_compatible" and not present?(effective["endpoint"]) ->
            "Type the endpoint for the Native agent."

          true ->
            message
        end

      _ ->
        if effective["provider"] == "openai_compatible" and is_map(company) and
             is_binary(Map.get(company, :id)) and
             not Provider.endpoint_allowed?(company.id, effective["endpoint"]) do
          "Native agent sends company API keys only to known provider hosts; save this endpoint as OPENAI_BASE_URL in Settings > Secrets first."
        end
    end
  end

  # The deep link's profile id stays in the return path while its harness is selected.
  defp current_hire_form_path(form, prefill, draft) do
    profile_id =
      case prefill do
        {id, harness} -> if harness == draft["harness"], do: id
        nil -> nil
      end

    hire_form_path(%{
      "role" => form_field_value(form, :role),
      "name" => form_field_value(form, :name),
      "parent_id" => form_field_value(form, :parent_id),
      "runtime_profile_id" => profile_id
    })
  end

  defp form_field_value(%Phoenix.HTML.Form{} = form, field) do
    case form[field] do
      %{value: value} when value not in [nil, ""] -> to_string(value)
      _ -> nil
    end
  end

  defp form_field_value(_form, _field), do: nil

  defp ready_hire_readiness(label, summary) do
    %{
      status: :ready,
      label: label,
      summary: summary,
      primary_key: nil,
      required_keys: [],
      setup_path: nil,
      can_hire: true
    }
  end

  # The secret names a run may read: Native reads its model key only from
  # company Secrets.
  defp secret_keys(company, %{"harness" => "native"}), do: Provider.company_key_set(company)

  defp secret_keys(%{id: company_id}, _draft) when is_binary(company_id),
    do: company_id |> Secrets.list_secrets() |> MapSet.new(& &1.key)

  defp secret_keys(_company, _draft), do: MapSet.new()

  # The others also see env lines, except for a named key: it comes from
  # Secrets only (spec 03 R14, R15).
  defp available_keys(secrets, %{"harness" => "native"}), do: secrets

  defp available_keys(secrets, draft) do
    if HarnessSetup.readiness_input(draft).api_key_secret,
      do: secrets,
      else: MapSet.union(secrets, MapSet.new(Map.keys(draft["env"])))
  end

  # A named key is the only one the run reads (spec 03 R14, R15).
  defp required_provider_keys(%{api_key_secret: name}) when is_binary(name), do: [name]

  defp required_provider_keys(%{adapter: "openai_chat"} = input),
    do: Provider.key_names("openai_compatible", input.endpoint, input.model)

  defp required_provider_keys(%{adapter: "codex"}), do: ["OPENAI_API_KEY", "CODEX_API_KEY"]

  defp required_provider_keys(%{adapter: "claude_code"} = input),
    do: RuntimeOptions.process_preset_required_keys("claude_code", input.command || "claude")

  defp required_provider_keys(%{adapter: "process"} = input),
    do: RuntimeOptions.process_preset_required_keys(input.process_preset, input.command)

  defp required_provider_keys(%{adapter: "native"} = input) do
    effective = input.native_profile || %{}
    Provider.key_names(effective["provider"], effective["endpoint"], effective["model"])
  end

  defp required_provider_keys(_input), do: []

  defp hire_form_path(params) when is_map(params) do
    query =
      params
      |> Map.take(["role", "name", "parent_id", "runtime_profile_id"])
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()

    case URI.encode_query(query) do
      "" -> "/agents/new"
      encoded -> "/agents/new?#{encoded}"
    end
  end

  defp issue_example_label(%{identifier: identifier, title: title})
       when is_binary(identifier) and identifier != "" do
    "#{identifier} · #{title}"
  end

  defp issue_example_label(%{title: title}), do: title || "Untitled task"

  defp plural_noun(1, singular), do: singular
  defp plural_noun(_count, singular), do: singular <> "s"
end
