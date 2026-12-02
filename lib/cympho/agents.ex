defmodule Cympho.Agents do
  @moduledoc """
  The Agents context manages agent entities and their lifecycle.
  """

  import Ecto.Query, warn: false
  alias Cympho.Repo
  alias Cympho.Agents.Agent
  alias Cympho.Agents.AgentConfigRevision
  alias Cympho.AgentInstructionStudio
  alias Cympho.Authentication
  alias Cympho.BoardApprovals
  alias Cympho.Issues.Issue
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.HeartbeatEngine
  alias Cympho.GoalRuns

  # Hard upper bound for unscoped agent listings. Real installs have far
  # fewer agents than this; the cap exists to prevent an unbounded `Repo.all`
  # from OOMing the node if data ever grows past expectations.
  @list_agents_safety_cap 5_000

  # Governance states in which an agent must neither be handed new work nor
  # continue running work it already holds. See `governance_active?/1`.
  @blocked_governance_statuses ["paused", "terminated", "pending_approval"]

  def temporary?(%Agent{} = agent) do
    truthy_config?(agent.config, "temporary") or
      truthy_config?(agent.config, "one_time") or
      truthy_config?(agent.runtime_config, "temporary") or
      truthy_config?(agent.runtime_config, "one_time") or
      truthy_config?(get_in(agent.runtime_config || %{}, ["swarm"]), "temporary")
  end

  @doc """
  Returns the list of all agents, capped at #{@list_agents_safety_cap} rows.

  Prefer `list_agents_by_company/1` whenever a company context is available.
  """
  def list_agents do
    Agent
    |> exclude_temporary()
    |> limit(@list_agents_safety_cap)
    |> Repo.all()
  end

  @doc """
  Returns agents belonging to a company.
  """
  def list_agents_by_company(company_id) do
    Agent
    |> where(company_id: ^company_id)
    |> exclude_temporary()
    |> order_by([a],
      asc: fragment("CASE ? WHEN 'ceo' THEN 0 WHEN 'cto' THEN 1 ELSE 2 END", a.role),
      asc: a.inserted_at
    )
    |> Repo.all()
  end

  @doc """
  Lists a company's paused agents in id order. Recovery includes temporary
  workers, so this query does not use `exclude_temporary/1`.
  """
  def list_paused_agents(company_id) do
    Agent
    |> where(company_id: ^company_id, status: :paused)
    |> order_by([a], asc: a.id)
    |> Repo.all()
  end

  @doc """
  Returns the first active CEO agent for a company.
  """
  def get_company_ceo(company_id) do
    case Repo.one(
           from a in Agent,
             where:
               a.company_id == ^company_id and a.role == :ceo and
                 a.governance_status != "terminated",
             order_by: [asc: a.inserted_at, asc: a.id],
             limit: 1
         ) do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  @doc """
  Returns the first active CTO agent for a company.
  """
  def get_company_cto(company_id) do
    case Repo.one(
           from a in Agent,
             where:
               a.company_id == ^company_id and a.role == :cto and
                 a.governance_status != "terminated",
             order_by: [asc: a.inserted_at, asc: a.id],
             limit: 1
         ) do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  @doc """
  Sidebar projection: id, name, role, status.
  CEO/CTO pinned at top, then alphabetical. Excludes terminated agents.
  """
  def list_for_sidebar(company_id) do
    Agent
    |> where(
      [a],
      a.company_id == ^company_id and a.governance_status != "terminated"
    )
    |> exclude_temporary()
    |> order_by([a],
      asc: fragment("CASE ? WHEN 'ceo' THEN 0 WHEN 'cto' THEN 1 ELSE 2 END", a.role),
      asc: a.name
    )
    |> select([a], %{id: a.id, name: a.name, role: a.role, status: a.status})
    |> Repo.all()
  end

  @doc """
  Returns agents with the specified role.
  """
  def list_agents_by_role(role) when is_atom(role) do
    Agent
    |> where(role: ^role)
    |> exclude_temporary()
    |> Repo.all()
  end

  @doc """
  Returns agents with the specified role, scoped to a company.
  """
  def list_agents_by_role(role, company_id) when is_atom(role) and is_binary(company_id) do
    Agent
    |> where(role: ^role, company_id: ^company_id)
    |> exclude_temporary()
    |> Repo.all()
  end

  @doc """
  Returns agents with the specified status.
  """
  def list_agents_by_status(status) when is_atom(status) do
    Agent
    |> where(status: ^status)
    |> exclude_temporary()
    |> Repo.all()
  end

  def list_agents_by_status(status, company_id) when is_atom(status) do
    Agent
    |> where(status: ^status, company_id: ^company_id)
    |> exclude_temporary()
    |> Repo.all()
  end

  @doc """
  Returns agents with the specified adapter type, scoped to a company.
  """
  def list_agents_by_adapter(adapter, company_id)
      when is_atom(adapter) and is_binary(company_id) do
    Agent
    |> where(adapter: ^adapter, company_id: ^company_id)
    |> exclude_temporary()
    |> Repo.all()
  end

  @doc """
  Returns the list of valid adapter types.
  """
  def adapter_options, do: Agent.adapter_options()

  @doc """
  Gets a single agent by id.
  """
  def get_agent!(id), do: Repo.get!(Agent, id)

  @doc """
  Gets a single agent by id, returns {:ok, agent} or {:error, :not_found}.
  """
  def get_company_agent(company_id, id) do
    with {:ok, company_id} <- Ecto.UUID.cast(company_id),
         {:ok, id} <- Ecto.UUID.cast(id) do
      case Repo.one(from a in Agent, where: a.id == ^id and a.company_id == ^company_id) do
        nil -> {:error, :not_found}
        agent -> if temporary?(agent), do: {:error, :not_found}, else: {:ok, agent}
      end
    else
      :error -> {:error, :not_found}
    end
  end

  def get_agent(id) do
    case Repo.get(Agent, id) do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  @doc """
  Creates an agent.
  If governance requires approval for agent_hire, creates a BoardApproval instead
  and returns `{:error, :pending_board_approval, approval_id}`.
  """
  def create_agent(attrs \\ %{}) do
    with :ok <- maybe_require_hire_approval(attrs) do
      do_create_agent(attrs)
    end
  end

  def do_create_agent(attrs) do
    %Agent{}
    |> Agent.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, agent} ->
        Cympho.PubSubGuard.company_broadcast(
          agent.company_id,
          "agents",
          {:agent_created, agent}
        )

        {:ok, agent}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Updates an agent.
  If the role is changing and governance requires approval, creates a BoardApproval
  and returns `{:error, :pending_board_approval, approval_id}`.
  """
  def update_agent(%Agent{} = agent, attrs) do
    with :ok <- maybe_require_role_change_approval(agent, attrs) do
      do_update_agent(agent, attrs)
    end
  end

  @doc """
  Atomically replaces the config map for a set of agents.

  This is intended for trusted bulk configuration flows where every update
  must commit together. Agent update broadcasts are emitted only after the
  transaction succeeds.
  """
  @spec update_adapter_configs([{Agent.t(), map()}]) ::
          {:ok, [Agent.t()]} | {:error, binary(), term()}
  def update_adapter_configs(updates) when is_list(updates) do
    multi =
      Enum.reduce(updates, Ecto.Multi.new(), fn {%Agent{} = agent, config}, multi ->
        changeset = Agent.update_changeset(agent, %{config: config})
        Ecto.Multi.update(multi, {:agent_config, agent.id}, changeset, stale_error_field: :id)
      end)

    case Repo.transaction(multi) do
      {:ok, changes} ->
        updated_agents =
          Enum.map(updates, fn {agent, _config} ->
            Map.fetch!(changes, {:agent_config, agent.id})
          end)

        Enum.each(updated_agents, fn updated ->
          Cympho.PubSubGuard.company_broadcast(
            updated.company_id,
            "agents",
            {:agent_updated, updated}
          )
        end)

        {:ok, updated_agents}

      {:error, {:agent_config, agent_id}, reason, _changes} ->
        {:error, agent_id, reason}
    end
  end

  @doc """
  Updates an agent's admin-managed permission map.
  """
  def update_agent_permissions(%Agent{} = agent, permissions) when is_map(permissions) do
    permissions =
      permissions
      |> Enum.reject(fn {key, _value} -> unused_permission_key?(key) end)
      |> Map.new(fn {key, value} ->
        {to_string(key), permission_truthy?(value)}
      end)

    agent
    |> Ecto.Changeset.change(%{permissions: permissions})
    |> Repo.update()
    |> case do
      {:ok, updated} ->
        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_updated, updated}
        )

        {:ok, updated}

      error ->
        error
    end
  end

  def update_agent_permissions(%Agent{} = _agent, _permissions),
    do: {:error, :invalid_permissions}

  defp unused_permission_key?(key), do: String.starts_with?(to_string(key), "_unused_")

  defp permission_truthy?(value) when value in [true, "true", "on", "1", 1], do: true

  defp permission_truthy?(values) when is_list(values),
    do: Enum.any?(values, &permission_truthy?/1)

  defp permission_truthy?(_), do: false

  def do_update_agent(agent, attrs) do
    agent
    |> Agent.update_changeset(attrs)
    |> Repo.update()
    |> case do
      {:ok, updated} ->
        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_updated, updated}
        )

        {:ok, updated}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Updates an agent by ID, returns {:ok, agent} or {:error, reason}.
  """
  def update_agent_by_id(agent_id, attrs) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} -> update_agent(agent, attrs)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Deletes an agent.
  """
  def delete_agent(%Agent{} = agent) do
    case Repo.delete(agent) do
      {:ok, _} ->
        # Terminate the per-agent heartbeat GenServer so it doesn't run with
        # stale state pointing at a now-missing DB row.
        _ = Cympho.AgentHeartbeat.stop_for_agent(agent.id)

        Cympho.PubSubGuard.company_broadcast(
          agent.company_id,
          "agents",
          {:agent_deleted, agent.id}
        )

        {:ok, agent}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Returns a changeset for creating or updating an agent.
  """
  def change_agent(%Agent{} = agent, attrs \\ %{}) do
    Agent.changeset(agent, attrs)
  end

  @doc """
  Subscribes to agent updates.
  """
  def subscribe(company_id) when is_binary(company_id) and company_id != "" do
    Phoenix.PubSub.subscribe(Cympho.PubSub, "company:#{company_id}:agents")
  end

  def subscribe(_company_id), do: :ok

  @doc """
  Gets an idle agent by role, or nil if none available.
  """
  def get_idle_agent_by_role(role) do
    Agent
    |> where(role: ^role, status: :idle)
    |> where_active_governance()
    |> first()
    |> Repo.one()
  end

  @doc """
  Gets an idle agent by role within a company, or nil if none available.
  """
  def get_idle_agent_by_role(role, company_id) when is_binary(company_id) do
    Agent
    |> where(role: ^role, status: :idle, company_id: ^company_id)
    |> where_active_governance()
    |> first()
    |> Repo.one()
  end

  @doc """
  Returns agents eligible for dispatch: matching role, idle (or recovered from
  transient `:error`), and not at max_concurrent_jobs capacity.

  Transient `:error` agents are self-healed to `:idle` here so they remain
  eligible under the dispatcher path (AgentHeartbeat skips recovery when
  `delegate_to_dispatcher` is true).
  """
  @spec list_eligible_agents(:ceo | :cto | :engineer) :: [Agent.t()]
  def list_eligible_agents(role) when is_atom(role) do
    Agent
    |> where([a], a.role == ^role and a.status in [:idle, :error])
    |> where_active_governance()
    |> exclude_temporary()
    |> Repo.all()
    |> Enum.flat_map(&eligible_after_error_recovery/1)
  end

  def list_eligible_agents(role, company_id) when is_atom(role) do
    list_eligible_agents(role, company_id, [])
  end

  def list_eligible_agents(role, company_id, opts) when is_atom(role) do
    Agent
    |> where([a], a.role == ^role and a.company_id == ^company_id and a.status in [:idle, :error])
    |> where_active_governance()
    |> exclude_temporary()
    |> Repo.all()
    |> Enum.flat_map(&eligible_after_error_recovery(&1, opts))
  end

  defp eligible_after_error_recovery(%Agent{status: :error} = agent, opts)
       when is_list(opts) do
    if Keyword.get(opts, :recover_errors?, true) do
      eligible_after_error_recovery(agent)
    else
      eligible_after_error_recovery(%{agent | status: :idle})
    end
  end

  defp eligible_after_error_recovery(%Agent{} = agent, _opts),
    do: eligible_after_error_recovery(agent)

  defp eligible_after_error_recovery(%Agent{} = agent) do
    case recover_error_status(agent) do
      {:ok, %{status: :idle} = recovered} ->
        # Recovery re-reads the row: a governance block that landed after the
        # candidate query makes the agent ineligible.
        if governance_active?(recovered) and not is_agent_at_capacity?(recovered),
          do: [recovered],
          else: []

      _ ->
        []
    end
  end

  defp where_active_governance(query) do
    where(query, [a], a.governance_status not in ^@blocked_governance_statuses)
  end

  @doc """
  True when governance permits this agent to be given or to run work.

  `status` and `governance_status` are independent fields, and the governance
  writers do not keep them in sync: `AgentGovernance.do_terminate_agent/3` and
  `Decisions.Executor.pause_engineer/2` both set only `governance_status`, so a
  terminated or decision-paused agent keeps `status: :idle`. Any dispatch-path
  check written against `status` alone therefore hands work to an agent
  governance has already stopped. This is the struct-level twin of the
  `where_active_governance/1` clause `list_eligible_agents/2` applies.
  """
  @spec governance_active?(Agent.t()) :: boolean()
  def governance_active?(%Agent{governance_status: status}),
    do: status not in @blocked_governance_statuses

  @doc """
  Counts the number of :in_progress issues assigned to an agent.
  """
  @spec count_active_assignments(String.t()) :: non_neg_integer()
  def count_active_assignments(agent_id) when is_binary(agent_id) do
    Repo.one(
      from(i in Issue,
        where: i.assignee_id == ^agent_id and i.status == :in_progress,
        select: count(i.id)
      )
    ) || 0
  end

  @doc """
  Returns `%{agent_id => count}` of `:in_progress` assignments for every agent
  in the company that has at least one, computed in a single grouped query so
  prompt building doesn't issue one count per agent (N+1).
  """
  @spec count_active_assignments_by_company(String.t()) :: %{String.t() => non_neg_integer()}
  def count_active_assignments_by_company(company_id) when is_binary(company_id) do
    from(i in Issue,
      where:
        i.company_id == ^company_id and i.status == :in_progress and
          not is_nil(i.assignee_id),
      group_by: i.assignee_id,
      select: {i.assignee_id, count(i.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Counts the number of running jobs for an agent.
  """
  @spec count_running_jobs(String.t()) :: non_neg_integer()
  def count_running_jobs(agent_id) when is_binary(agent_id) do
    Repo.one(
      from(i in Issue,
        where: i.assignee_id == ^agent_id and i.status == :in_progress,
        select: count(i.id)
      )
    ) || 0
  end

  @doc """
  Returns true if the agent is at or above their max_concurrent_jobs limit.
  """
  @spec is_agent_at_capacity?(String.t() | Agent.t()) :: boolean()
  def is_agent_at_capacity?(%Agent{} = agent) do
    running = count_running_jobs(agent.id)
    running >= agent.max_concurrent_jobs
  end

  def is_agent_at_capacity?(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} ->
        running = count_running_jobs(agent_id)
        running >= agent.max_concurrent_jobs

      {:error, _} ->
        true
    end
  end

  @doc """
  Gets an agent by its url_key field, returns {:ok, agent} or {:error, :not_found}.
  """
  def get_agent_by_url_key(url_key) when is_binary(url_key) do
    Repo.one(from a in Agent, where: a.url_key == ^url_key)
    |> case do
      nil -> {:error, :not_found}
      agent -> {:ok, agent}
    end
  end

  @doc """
  Role hierarchy rank: higher rank = more authority.
  Delivery roles sit below CTO/CEO and cannot perform governance actions.
  """
  @spec role_rank(atom()) :: non_neg_integer()
  def role_rank(:product_manager), do: 2
  def role_rank(:engineer), do: 3
  def role_rank(:release_engineer), do: 3
  def role_rank(:qa_engineer), do: 3
  def role_rank(:cto), do: 4
  def role_rank(:ceo), do: 5

  def role_rank(role) when role in [:designer, :researcher, :marketer, :content_strategist],
    do: 1

  def role_rank(role) when role in [:sales_development, :customer_support], do: 1
  def role_rank(_), do: 0

  @doc """
  Returns true if parent_agent can spawn an agent with child_role.
  Parent must have role_rank >= child_rank (allows peer spawning for redundancy).
  """
  @spec spawn_authorized?(Agent.t(), atom()) :: boolean()
  def spawn_authorized?(%Agent{} = parent_agent, child_role) do
    role_rank(parent_agent.role) >= role_rank(child_role)
  end

  @doc """
  Returns the list of roles that the given agent is authorized to spawn.
  """
  @spec spawnable_roles(Agent.t()) :: [atom()]
  def spawnable_roles(%Agent{} = parent_agent) do
    parent_rank = role_rank(parent_agent.role)

    Agent.role_options()
    |> Enum.filter(fn role -> role_rank(role) <= parent_rank end)
  end

  @doc """
  Spawns a new agent: creates the agent record and starts its heartbeat process.
  If governance requires approval for agent_hire, creates a BoardApproval instead
  and returns `{:error, :pending_board_approval, approval_id}`.
  While the company has an open run (running or paused), no vote is opened; the
  hire goes to the run's seat cap instead.
  Returns {:ok, agent} or {:error, reason}.
  """
  @spec spawn_agent(map(), String.t()) ::
          {:ok, Agent.t()}
          | {:error, Ecto.Changeset.t() | atom()}
          | {:error, {:agent_limit_reached, non_neg_integer(), pos_integer()}}
          | {:error, :pending_board_approval, String.t()}
  def spawn_agent(attrs \\ %{}, parent_agent_id) when is_binary(parent_agent_id) do
    with {:ok, parent_agent} <- get_agent(parent_agent_id),
         {:ok, child_attrs} <- validate_spawn(parent_agent, attrs),
         :ok <- maybe_require_spawn_hire_approval(parent_agent, child_attrs) do
      child_attrs_with_creator = Map.put(child_attrs, :created_by_agent_id, parent_agent_id)
      execute_spawn(child_attrs_with_creator)
    end
  end

  defp validate_spawn(%Agent{} = parent_agent, attrs) do
    case attrs do
      %{role: child_role} when is_atom(child_role) ->
        if spawn_authorized?(parent_agent, child_role) do
          {:ok, attrs}
        else
          {:error, :unauthorized_spawn}
        end

      _ ->
        {:error, :missing_role}
    end
  end

  defp execute_spawn(attrs) do
    case Ecto.UUID.cast(get_company_id(attrs)) do
      {:ok, company_id} -> seat_spawn_for_company(attrs, company_id)
      :error -> seat_insert_with_heartbeat(attrs)
    end
  end

  # Locks the company row FOR NO KEY UPDATE on every company-scoped automated
  # spawn (including no-cap spawns) so two hires cannot claim the last seat and
  # a concurrent GoalRuns.start/3 cannot commit a stale seat floor (spec 5.4).
  # Plain FOR UPDATE blocks inserts referencing the company and can deadlock
  # with a transaction holding an issue lock before making such an insert.
  # Refusals return as plain values: inside a CEO action batch this transaction
  # is not a savepoint, so Repo.rollback would abort the whole batch.
  defp seat_spawn_for_company(attrs, company_id) do
    result =
      Repo.transaction(fn ->
        company =
          Repo.one(
            from c in Cympho.Companies.Company,
              where: c.id == ^company_id,
              lock: "FOR NO KEY UPDATE"
          )

        if company do
          attrs = seat_apply_open_run_job_limit(attrs, company_id)

          case GoalRuns.seat_cap(company_id) do
            cap when is_integer(cap) ->
              if seat_ceo_hire?(attrs) do
                {:error, :ceo_hire_refused}
              else
                filled = GoalRuns.seats_filled(company_id)

                if filled >= cap,
                  do: {:error, {:agent_limit_reached, filled, cap}},
                  else: seat_insert_with_heartbeat(attrs)
              end

            nil ->
              seat_insert_with_heartbeat(attrs)
          end
        else
          seat_insert_with_heartbeat(attrs)
        end
      end)

    case result do
      {:ok, value} -> value
      {:error, reason} -> {:error, reason}
    end
  end

  # During an open run each automated hire works one task at a time (spec 5.4);
  # the schema default is 3. This covers agent-requested approved JSON hires
  # and direct spawns while preserving attr key types; owner hires bypass it.
  defp seat_apply_open_run_job_limit(attrs, company_id) do
    if GoalRuns.active_run(company_id) != nil do
      key =
        if is_map_key(attrs, :company_id) or is_map_key(attrs, :role),
          do: :max_concurrent_jobs,
          else: "max_concurrent_jobs"

      Map.put(attrs, key, 1)
    else
      attrs
    end
  end

  defp seat_ceo_hire?(attrs), do: Agent.normalize_role(attrs[:role] || attrs["role"]) == :ceo

  defp seat_insert_with_heartbeat(attrs) do
    case do_create_agent(attrs) do
      {:ok, agent} ->
        case Cympho.AgentHeartbeat.start_for_agent(agent.id) do
          {:ok, _pid} ->
            {:ok, agent}

          {:error, reason} ->
            Repo.delete(agent)
            {:error, reason}
        end

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Executes a pending agent hire after board approval.
  Called by BoardApprovalActionExecutor.

  Idempotent: if an agent already exists with the given board_approval_id,
  returns {:error, :already_executed} instead of creating a duplicate.
  """
  def execute_approved_hire(board_approval_id, proposal_data) do
    # Idempotency check: ensure we don't create duplicate agents
    case Repo.get_by(Agent, board_approval_id: board_approval_id) do
      nil ->
        attrs =
          proposal_data["attrs"] || proposal_data["agent_attrs"] ||
            proposal_data["agent_params"] || %{}

        parent_agent_id = proposal_data["parent_agent_id"]

        # Proposal data comes from JSON so keys are strings; keep them strings
        # to avoid Ecto.CastError on a mixed-key map.
        child_attrs =
          if parent_agent_id do
            attrs
            |> Map.put("created_by_agent_id", parent_agent_id)
            |> Map.put("board_approval_id", board_approval_id)
          else
            Map.put(attrs, "board_approval_id", board_approval_id)
          end

        if seat_owner_hire?(board_approval_id, parent_agent_id) do
          seat_insert_with_heartbeat(child_attrs)
        else
          execute_spawn(child_attrs)
        end

      %Agent{} = _existing_agent ->
        # Agent already created for this approval
        {:error, :already_executed}
    end
  end

  # A missing parent alone does not prove owner origin: require the approval row
  # and its nil requester too. A missing approval stays on the automated path.
  defp seat_owner_hire?(board_approval_id, parent_agent_id) do
    is_nil(parent_agent_id) and
      Repo.exists?(
        from a in Cympho.BoardApprovals.BoardApproval,
          where: a.id == ^board_approval_id and is_nil(a.requested_by_agent_id)
      )
  end

  @doc """
  Applies a role change directly, bypassing governance checks.
  Called by BoardApprovalActionExecutor when an approval is granted.

  Idempotent: if the agent is already at the target role, returns
  {:error, :already_executed} instead of performing a no-op update.
  """
  def apply_role_change(agent_id, new_role) when is_binary(agent_id) do
    with {:ok, agent} <- get_agent(agent_id) do
      if agent.role == new_role do
        {:error, :already_executed}
      else
        do_update_agent(agent, %{role: new_role})
      end
    end
  end

  # Governance check helpers

  defp maybe_require_hire_approval(attrs) do
    company_id = get_company_id(attrs)

    if company_id && BoardApprovals.governance_required?(company_id, "agent_hire") do
      create_hire_approval(company_id, nil, attrs)
    else
      :ok
    end
  end

  defp maybe_require_spawn_hire_approval(%Agent{company_id: nil}, _attrs), do: :ok

  defp maybe_require_spawn_hire_approval(%Agent{} = parent_agent, attrs) do
    cond do
      # No hire vote opens during a hands-off run: the owner set the seats
      # for this run (spec 5.4).
      seat_run_open?(parent_agent.company_id) ->
        :ok

      BoardApprovals.governance_required?(parent_agent.company_id, "agent_hire") ->
        create_hire_approval(parent_agent.company_id, parent_agent.id, attrs)

      true ->
        :ok
    end
  end

  defp seat_run_open?(company_id), do: GoalRuns.active_run(company_id) != nil

  defp create_hire_approval(company_id, requester_agent_id, attrs) do
    role = attrs[:role] || attrs["role"]
    name = attrs[:name] || attrs["name"] || "Unnamed Agent"

    approval_attrs = %{
      title: "Agent Hire: #{name} (#{role})",
      description: "Request to hire new agent '#{name}' with role '#{role}'.",
      category: "agent_hire",
      company_id: company_id,
      proposal_data: %{
        "attrs" => stringify_map_keys(attrs),
        "parent_agent_id" => requester_agent_id
      },
      review_deadline: default_review_deadline()
    }

    {approval_attrs, actor} =
      if requester_agent_id do
        {Map.put(approval_attrs, :requested_by_agent_id, requester_agent_id),
         %Agent{id: requester_agent_id}}
      else
        {approval_attrs, {"system", company_id}}
      end

    case BoardApprovals.create_board_approval(approval_attrs, actor) do
      {:ok, approval} -> {:error, :pending_board_approval, approval.id}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp maybe_require_role_change_approval(%Agent{} = agent, attrs) do
    new_role = extract_role(attrs)

    if new_role && new_role != agent.role && agent.company_id &&
         BoardApprovals.governance_required?(agent.company_id, "agent_promotion") do
      create_role_change_approval(agent, new_role)
    else
      :ok
    end
  end

  defp create_role_change_approval(%Agent{} = agent, new_role) do
    approval_attrs = %{
      title: "Agent Role Change: #{agent.name} (#{agent.role} → #{new_role})",
      description:
        "Request to change agent '#{agent.name}' role from '#{agent.role}' to '#{new_role}'.",
      category: "agent_promotion",
      company_id: agent.company_id,
      requested_by_agent_id: agent.id,
      proposal_data: %{
        "agent_id" => agent.id,
        "current_role" => to_string(agent.role),
        "new_role" => to_string(new_role)
      },
      review_deadline: default_review_deadline()
    }

    case BoardApprovals.create_board_approval(approval_attrs, agent) do
      {:ok, approval} -> {:error, :pending_board_approval, approval.id}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp extract_role(attrs) when is_map(attrs) do
    case attrs[:role] || attrs["role"] do
      nil -> nil
      role when is_atom(role) -> role
      role when is_binary(role) -> Enum.find(Agent.role_options(), &(Atom.to_string(&1) == role))
    end
  end

  defp get_company_id(attrs) when is_map(attrs) do
    attrs[:company_id] || attrs["company_id"]
  end

  defp default_review_deadline do
    DateTime.add(DateTime.utc_now(), 7 * 24 * 3600, :second)
  end

  defp stringify_map_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  @doc """
  Returns the inbox for an agent: issues assigned to them, sorted by priority (high first)
  then by insertion date (oldest first). Returns compact maps with id, title, status, priority.
  """
  def list_agent_inbox(agent_id) when is_binary(agent_id) do
    from(i in Issue,
      where:
        i.assignee_id == ^agent_id and i.status in [:todo, :in_progress, :in_review, :blocked],
      select: %{
        id: i.id,
        title: i.title,
        status: i.status,
        priority: i.priority,
        assignee_id: i.assignee_id
      },
      order_by: [
        fragment(
          "CASE ? WHEN 'high' THEN 0 WHEN 'medium' THEN 1 WHEN 'low' THEN 2 ELSE 3 END",
          i.priority
        ),
        asc: i.inserted_at
      ]
    )
    |> Repo.all()
  end

  @doc """
  Stamps `last_heartbeat_at` to now without changing status.

  Used by heartbeat ticks, orchestrator session end, and dispatcher bind so the
  agent roster reflects real runs — not only PATCH `/api/agents/:id/status`.
  """
  @spec touch_heartbeat(Agent.t() | String.t()) :: {:ok, Agent.t()} | {:error, term()}
  def touch_heartbeat(%Agent{} = agent) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    agent
    |> Ecto.Changeset.change(%{last_heartbeat_at: now})
    |> Repo.update()
    |> case do
      {:ok, updated} ->
        broadcast_agent_updated(updated)
        {:ok, updated}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def touch_heartbeat(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} -> touch_heartbeat(agent)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Recovers a transient `:error` agent to `:idle` and stamps `last_heartbeat_at`.

  Operators/circuit breakers park agents as `:paused` or `:terminated` — those
  are deliberately not auto-recovered. Used by AgentHeartbeat and Dispatcher
  so `:error` does not stick forever under the dispatcher-delegation path.
  """
  @spec recover_error_status(Agent.t()) :: {:ok, Agent.t()} | {:error, term()}
  def recover_error_status(%Agent{status: :error} = agent) do
    update_agent_status(agent, %{status: :idle})
  end

  def recover_error_status(%Agent{} = agent), do: {:ok, agent}

  @doc """
  Updates an agent's own status and last_heartbeat_at.
  Uses the restricted status_changeset that only allows status and last_heartbeat_at.
  """
  def update_agent_status(%Agent{} = agent, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # Normalize to string keys so atom-keyed callers (`%{status: :idle}`) do
    # not mix with the stamped last_heartbeat_at and trip Ecto.CastError.
    normalized =
      attrs
      |> Map.new(fn
        {key, value} when is_atom(key) -> {Atom.to_string(key), value}
        {key, value} when is_binary(key) -> {key, value}
      end)
      |> Map.put("last_heartbeat_at", now)

    with_nonterminated_agent(
      agent,
      fn locked -> locked |> Agent.status_changeset(normalized) |> Repo.update() end,
      governance?: false
    )
    |> case do
      {:ok, updated} ->
        # Fail-closed tenant PubSub (never company::agents).
        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_updated, updated}
        )

        {:ok, updated}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc false
  def with_nonterminated_agent(%Agent{id: id}, write, opts \\ []) when is_function(write, 1) do
    # FOR NO KEY UPDATE is the row lock these non-key UPDATEs take already: it
    # conflicts with termination/company/checkout FOR UPDATE, but not with FK
    # inserts' FOR KEY SHARE (PostgreSQL §13.3.2). Paths that write keep the
    # lock mode and order they have today; no-op and refusal paths now take
    # this lock too, until the surrounding transaction ends (the helper's own,
    # or the caller's when nested).
    # `governance?: false` is for the runtime status writer only: a row terminated
    # through governance alone keeps a live runtime status, and that status must
    # still be able to settle (a run ends, an error heals). Writers of the
    # governance field never pass it.
    governance? = Keyword.get(opts, :governance?, true)

    case Repo.transaction(fn ->
           case Repo.one(from(a in Agent, where: a.id == ^id, lock: "FOR NO KEY UPDATE")) do
             nil -> {:error, :not_found}
             %Agent{status: :terminated} -> {:error, :terminated}
             %Agent{governance_status: "terminated"} when governance? -> {:error, :terminated}
             %Agent{} = locked -> write.(locked)
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  # Fail-closed: never form company::agents topics from a nil/blank company_id.
  defp broadcast_agent_updated(%Agent{company_id: company_id} = agent) do
    Cympho.PubSubGuard.company_broadcast(company_id, "agents", {:agent_updated, agent})
  end

  @doc """
  Returns a map with counts of agents by status.
  """
  @spec count_by_status() :: %{
          idle: non_neg_integer(),
          running: non_neg_integer(),
          error: non_neg_integer(),
          sleeping: non_neg_integer(),
          offline: non_neg_integer()
        }
  def count_by_status do
    Agent
    |> exclude_temporary()
    |> group_by([a], a.status)
    |> select([a], {a.status, count(a.id)})
    |> Repo.all()
    |> Enum.into(default_status_counts())
  end

  def count_by_status(company_id) do
    Agent
    |> where(company_id: ^company_id)
    |> exclude_temporary()
    |> group_by([a], a.status)
    |> select([a], {a.status, count(a.id)})
    |> Repo.all()
    |> Enum.into(default_status_counts())
  end

  defp default_status_counts do
    %{
      idle: 0,
      running: 0,
      error: 0,
      sleeping: 0,
      offline: 0,
      active: 0,
      paused: 0,
      pending_approval: 0,
      terminated: 0
    }
  end

  @doc """
  Returns session progress for a running agent.
  Prefers the current orchestrator/run owner, with legacy heartbeat fallback.
  """
  @spec get_session_progress(String.t()) ::
          {:ok, map()} | {:error, :not_running | :not_found}
  def get_session_progress(agent_id) when is_binary(agent_id) do
    case active_session_owner(agent_id) do
      {:ok, _pid, session, run} ->
        {:ok,
         session_progress(
           agent_id,
           run.issue_id,
           session.turn_count,
           run.started_at || run.inserted_at
         )}

      :none ->
        legacy_session_progress(agent_id)
    end
  end

  defp legacy_session_progress(agent_id) do
    case Cympho.AgentHeartbeat.status(agent_id) do
      {:ok, :running} ->
        heartbeat_state = get_heartbeat_state(agent_id)
        issue_id = heartbeat_state[:current_issue_id]

        case Cympho.Orchestrator.get_session_state(issue_id) do
          %{agent_id: ^agent_id} = session ->
            {:ok,
             session_progress(
               agent_id,
               issue_id,
               session.turn_count,
               heartbeat_state[:started_at]
             )}

          nil ->
            {:ok, session_progress(agent_id, issue_id, 0, heartbeat_state[:started_at])}

          _successor ->
            {:error, :not_running}
        end

      {:ok, _} ->
        {:error, :not_running}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp session_progress(agent_id, issue_id, turn_count, started_at) do
    issue_info =
      case issue_id && Repo.get(Issue, issue_id) do
        nil -> nil
        issue -> %{id: issue.id, title: issue.title, identifier: issue.identifier}
      end

    %{
      agent_id: agent_id,
      issue: issue_info,
      turn_count: turn_count || 0,
      started_at: started_at,
      elapsed_seconds: calculate_elapsed(started_at)
    }
  end

  defp active_session_owner(agent_id) do
    case Ecto.UUID.cast(agent_id) do
      {:ok, id} -> active_session_owner_uuid(id)
      :error -> :none
    end
  end

  defp active_session_owner_uuid(agent_id) do
    live_run_candidates(agent_id: agent_id)
    |> Enum.find_value(:none, &active_run_owner/1)
  end

  @doc "Returns progress for live company runs with one batched active-run lookup."
  def list_session_progress_by_company(company_id) when is_binary(company_id) do
    live_run_candidates(company_id: company_id)
    |> Enum.reduce(%{}, fn run, progress ->
      if Map.has_key?(progress, run.agent_id) do
        progress
      else
        case active_run_owner(run) do
          {:ok, _pid, session, _run} ->
            Map.put(
              progress,
              run.agent_id,
              session_progress(
                run.agent_id,
                run.issue_id,
                session.turn_count,
                run.started_at || run.inserted_at
              )
            )

          _ ->
            progress
        end
      end
    end)
  end

  def list_session_progress_by_company(_company_id), do: %{}

  defp live_run_candidates(scope) do
    run_ids =
      try do
        Registry.select(Cympho.OrchestratorRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
        |> Enum.reduce([], fn issue_id, ids ->
          case Cympho.Orchestrator.get_session_state(issue_id) do
            %{run_id: run_id} when is_binary(run_id) -> [run_id | ids]
            _ -> ids
          end
        end)
      rescue
        error in ArgumentError ->
          if String.starts_with?(Exception.message(error), "unknown registry: ") do
            []
          else
            reraise error, __STACKTRACE__
          end
      catch
        :exit, _ -> []
      end

    if run_ids == [] do
      []
    else
      query =
        from r in Run,
          where: r.id in ^run_ids and r.status in ["pending", "queued", "running"],
          order_by: [desc: r.inserted_at],
          select: struct(r, [:id, :agent_id, :company_id, :issue_id, :started_at, :inserted_at])

      query =
        case scope do
          [agent_id: agent_id] -> where(query, [r], r.agent_id == ^agent_id)
          [company_id: company_id] -> where(query, [r], r.company_id == ^company_id)
        end

      Repo.all(query)
    end
  end

  defp active_run_owner(%Run{} = run) do
    try do
      case Cympho.Orchestrator.whereis(run.issue_id) do
        pid when is_pid(pid) ->
          case GenServer.call(pid, :get_session_state, 5_000) do
            %{agent_id: agent_id, run_id: run_id} = session
            when agent_id == run.agent_id and run_id == run.id ->
              {:ok, pid, session, run}

            _ ->
              false
          end

        _ ->
          false
      end
    catch
      :exit, _ -> false
    end
  end

  defp get_heartbeat_state(agent_id) do
    case Cympho.AgentHeartbeat.whereis(agent_id) do
      {:ok, pid} ->
        try do
          GenServer.call(pid, :get_state, 5000)
        catch
          :exit, _ -> %{status: :unknown}
        end

      :error ->
        %{status: :unknown}
    end
  end

  defp calculate_elapsed(nil), do: 0

  defp calculate_elapsed(started_at) do
    DateTime.diff(DateTime.utc_now(), started_at, :second)
  end

  @doc """
  Kills the running session for an agent.
  Stops only the matching orchestrator run; legacy heartbeats return to idle
  once no adapter worker remains.
  """
  @spec kill_session(String.t()) ::
          :ok | {:error, :not_running | :not_found | :cleanup_pending}
  def kill_session(agent_id) when is_binary(agent_id) do
    case active_session_owner(agent_id) do
      {:ok, pid, _session, run} ->
        Cympho.Orchestrator.stop_owned(pid, agent_id, run.id, :operator_stop)

      :none ->
        legacy_kill_session(agent_id)
    end
  end

  defp legacy_kill_session(agent_id) do
    case Cympho.AgentHeartbeat.status(agent_id) do
      {:ok, :running} ->
        heartbeat_state = get_heartbeat_state(agent_id)
        issue_id = heartbeat_state[:current_issue_id]

        try do
          case Cympho.Orchestrator.whereis(issue_id) do
            pid when is_pid(pid) ->
              case GenServer.call(pid, :get_session_state, 5_000) do
                %{agent_id: ^agent_id, run_id: run_id} ->
                  case Cympho.Orchestrator.stop_owned(pid, agent_id, run_id, :operator_stop) do
                    :ok -> maybe_idle_legacy_session(agent_id, issue_id)
                    error -> error
                  end

                _ ->
                  {:error, :not_running}
              end

            nil ->
              maybe_idle_legacy_session(agent_id, issue_id)
          end
        catch
          :exit, _ -> {:error, :not_running}
        end

      {:ok, _} ->
        {:error, :not_running}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_idle_legacy_session(agent_id, issue_id) do
    no_worker? =
      is_nil(issue_id) or Cympho.AdapterSessions.owners_for_issue(issue_id) == {:ok, []}

    if is_nil(Cympho.Orchestrator.whereis(issue_id)) and no_worker? and
         HeartbeatEngine.get_active_run_for_agent(agent_id) == {:error, :not_found} do
      _ = Cympho.AgentHeartbeat.set_idle(agent_id)

      case get_agent(agent_id) do
        {:ok, agent} -> _ = update_agent(agent, %{status: :idle})
        {:error, _} -> :ok
      end

      :ok
    else
      {:error, :cleanup_pending}
    end
  end

  @doc """
  Returns all agents with their parent and children preloaded.
  """
  def list_agents_with_hierarchy do
    Agent
    |> exclude_temporary()
    |> preload([:parent, :children])
    |> Repo.all()
  end

  @doc """
  Returns the org chart as a tree structure starting from root agents (no parent).
  """
  def get_org_chart do
    roots =
      Agent
      |> where([a], is_nil(a.parent_id))
      |> exclude_temporary()
      |> preload([:children])
      |> Repo.all()

    build_org_tree(roots)
  end

  def get_org_chart(company_id) do
    roots =
      Agent
      |> where([a], a.company_id == ^company_id and is_nil(a.parent_id))
      |> exclude_temporary()
      |> preload([:children])
      |> Repo.all()

    build_org_tree(roots)
  end

  defp build_org_tree(agents) when is_list(agents) do
    Enum.map(agents, &build_org_tree/1)
  end

  defp build_org_tree(%Agent{} = agent) do
    agent_with_children =
      Agent
      |> where([a], a.id == ^agent.id)
      |> preload([:children, children: [:children]])
      |> Repo.one()

    children = Enum.reject(agent_with_children.children || [], &temporary?/1)

    %{
      id: agent_with_children.id,
      name: agent_with_children.name,
      title: agent_with_children.title,
      role: agent_with_children.role,
      status: agent_with_children.status,
      adapter: agent_with_children.adapter,
      children: build_org_tree(children)
    }
  end

  @doc """
  Returns all children of an agent (direct reports).
  """
  def list_children(agent_id) when is_binary(agent_id) do
    Agent
    |> where([a], a.parent_id == ^agent_id)
    |> Repo.all()
  end

  @doc """
  Returns the parent of an agent.
  """
  def get_parent(agent_id) when is_binary(agent_id) do
    case Repo.get(Agent, agent_id) do
      nil -> {:error, :not_found}
      %{parent: nil} -> {:ok, nil}
      %{parent: parent} -> {:ok, parent}
    end
  end

  @doc """
  Returns all ancestors of an agent (parent chain to root).
  """
  def get_ancestors(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:error, _} -> []
      {:ok, agent} -> build_ancestors(agent)
    end
  end

  defp build_ancestors(nil), do: []

  defp build_ancestors(%Agent{parent: nil}), do: []

  defp build_ancestors(%Agent{parent: parent} = _agent) do
    [parent | build_ancestors(parent)]
  end

  @doc """
  Returns all descendants of an agent (all children, grandchildren, etc.).
  """
  def get_descendants(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:error, _} -> []
      {:ok, agent} -> build_descendants(agent)
    end
  end

  defp build_descendants(%Agent{} = agent) do
    children =
      Agent
      |> where([a], a.parent_id == ^agent.id)
      |> Repo.all()

    children ++ Enum.flat_map(children, &build_descendants/1)
  end

  @doc """
  Pauses an agent by setting runtime and governance status to paused.

  `paused_by_user_id:` records the person who paused it. Omitting it or passing
  nil keeps the locked row's marker. With no marker the pause is automatic
  (a breaker or a hard stop) and becomes an owner item. The new pause still
  sets `paused_at`, `pause_reason` and `governance_reasoning`.

  One exception: an automatic pause (no `paused_by_user_id:`) that is not itself
  a budget hard stop leaves alone an agent that a budget hard stop has already
  paused. The stop's reason and time stay, and nothing is rehomed, broadcast or
  notified a second time. Only a person lifts a budget hard stop, so a breaker
  must not relabel it.

  `rehome?: false` leaves the agent's assigned work and its wakes where they
  are. It does not stop running issue controllers, log rehome activity, wake
  a manager or nudge dispatch. The pause broadcast, owner-attention update and
  opt-in `work_stopped` notification are unchanged.
  The default, `true`, rehomes the queue through `RehomePaused`.
  """
  def pause_agent(%Agent{} = agent) do
    pause_agent(agent, "Agent paused")
  end

  def pause_agent(agent_id) when is_binary(agent_id) do
    pause_agent(agent_id, "Agent paused")
  end

  def pause_agent(agent, reason, opts \\ [])

  def pause_agent(%Agent{} = agent, reason, opts) when is_binary(reason) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    with_nonterminated_agent(agent, fn locked ->
      if budget_hard_stop_stands?(locked, reason, opts) do
        {:kept, locked}
      else
        paused_by_user_id =
          case Keyword.get(opts, :paused_by_user_id) do
            nil -> locked.paused_by_user_id
            id -> id
          end

        locked
        |> Ecto.Changeset.change(%{
          status: :paused,
          governance_status: "paused",
          governance_reasoning: reason,
          paused_at: now,
          pause_reason: reason,
          paused_by_user_id: paused_by_user_id
        })
        |> Repo.update()
      end
    end)
    |> case do
      {:kept, kept} ->
        {:ok, kept}

      {:ok, updated} ->
        if Keyword.get(opts, :rehome?, true) do
          _ = Cympho.Issues.RehomePaused.rehome_for_paused_agent(updated, reason: reason)
        end

        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_paused, updated}
        )

        Cympho.OwnerAttention.notify_changed(updated.company_id)

        # B6 "Work stopped: an agent was paused".
        Cympho.Notifications.Dispatcher.notify_company_opt_in(
          updated.company_id,
          "work_stopped",
          fn ->
            {"#{updated.name} was paused", "#{updated.name} was paused: #{reason}",
             %{agent_id: updated.id}}
          end
        )

        {:ok, updated}

      error ->
        error
    end
  end

  def pause_agent(agent_id, reason, opts) when is_binary(agent_id) and is_binary(reason) do
    case get_agent(agent_id) do
      {:ok, agent} -> pause_agent(agent, reason, opts)
      error -> error
    end
  end

  # A budget hard stop in `Finances` pauses with this reason prefix. Only a
  # person lifts it: a later automatic pause must not replace the reason with a
  # breaker's, which `GoalRuns.breaker_pause_kind/1` would read as liftable.
  # Another budget hard stop is not kept out: `Finances` repeats its stop and
  # relies on the rehome that comes with it. Either pause field counts: a racing
  # status write can set `status` back while the stop still holds.
  defp budget_hard_stop_stands?(%Agent{} = locked, reason, opts) do
    budget_hard_stop?(locked.pause_reason) and not budget_hard_stop?(reason) and
      (locked.status == :paused or locked.governance_status == "paused") and
      is_nil(Keyword.get(opts, :paused_by_user_id))
  end

  defp budget_hard_stop?("Budget hard stop" <> _rest), do: true
  defp budget_hard_stop?(_reason), do: false

  @doc """
  Resumes a paused agent by setting status to :idle.
  """
  def resume_agent(%Agent{} = agent) do
    with_nonterminated_agent(agent, fn locked ->
      locked
      |> Ecto.Changeset.change(%{
        status: :idle,
        governance_status: "active",
        governance_reasoning: nil,
        paused_at: nil,
        pause_reason: nil,
        paused_by_user_id: nil,
        # A resume by hand ends a company pause for this agent: without the
        # marker of `Companies.pause_company/2` the row is not read as
        # company-paused after the company itself resumes.
        runtime_config: Map.delete(locked.runtime_config || %{}, "company_runtime_pause")
      })
      |> Repo.update()
    end)
    |> case do
      {:ok, updated} ->
        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_updated, updated}
        )

        Cympho.OwnerAttention.notify_changed(updated.company_id)
        {:ok, updated}

      error ->
        error
    end
  end

  def resume_agent(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} -> resume_agent(agent)
      error -> error
    end
  end

  @doc """
  Terminates an agent: locks and sets both `status` and `governance_status` to
  terminated, stamps `terminated_at`, revokes API keys, rehomes its queue
  (cancelling pending wakes), and stops its heartbeat process after commit.
  """
  def terminate_agent(%Agent{} = agent) do
    result =
      case agent.status do
        :running ->
          case kill_session(agent.id) do
            :ok -> mark_terminated(agent)
            error -> error
          end

        _ ->
          mark_terminated(agent)
      end

    # Terminating left the agent's whole queue pinned to them. Pause has always
    # rehomed; termination is the more permanent stop and needs it more.
    # Rehome (which cancels pending wakes) runs before stopping the heartbeat
    # so a Watchdog tick cannot spot surviving wakes while the heartbeat is
    # already down.
    with {:ok, terminated} <- result do
      {:ok, _revoked_count} = Authentication.revoke_agent_api_keys(terminated.id)

      _ =
        Cympho.Issues.RehomePaused.rehome_for_paused_agent(terminated,
          reason: "Agent terminated"
        )

      _ = Cympho.AgentHeartbeat.stop_for_agent(terminated.id)

      {:ok, terminated}
    end
  end

  def terminate_agent(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} -> terminate_agent(agent)
      error -> error
    end
  end

  # The update changeset does not cast governance_status (agent.ex:170-202),
  # so both termination fields are written with change/2 inside a row-locked
  # transaction to serialize against Watchdog restart eligibility checks and
  # company runtime pause/resume; broadcast runs only after commit.
  defp mark_terminated(%Agent{} = agent) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    case Repo.transaction(fn ->
           case Repo.one(from(a in Agent, where: a.id == ^agent.id, lock: "FOR UPDATE")) do
             nil ->
               Repo.rollback(:not_found)

             %Agent{} = locked ->
               locked
               |> Ecto.Changeset.change(%{
                 status: :terminated,
                 governance_status: "terminated",
                 terminated_at: now
               })
               |> Repo.update()
               |> case do
                 {:ok, updated} -> updated
                 {:error, changeset} -> Repo.rollback(changeset)
               end
           end
         end) do
      {:ok, updated} ->
        Cympho.PubSubGuard.company_broadcast(
          updated.company_id,
          "agents",
          {:agent_updated, updated}
        )

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns all config revisions for an agent, ordered by version (newest first).
  """
  def list_config_revisions(agent_id, opts \\ []) when is_binary(agent_id) do
    query =
      AgentConfigRevision
      |> where(agent_id: ^agent_id)
      |> order_by(desc: :version)

    query =
      case Keyword.get(opts, :limit) do
        limit when is_integer(limit) and limit > 0 -> limit(query, ^limit)
        _ -> query
      end

    Repo.all(query)
  end

  @doc """
  Gets the latest config revision for an agent.
  """
  def get_latest_config_revision(agent_id) when is_binary(agent_id) do
    AgentConfigRevision
    |> where(agent_id: ^agent_id)
    |> order_by(desc: :version)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Creates a new config revision for an agent.
  Automatically increments the version number.
  """
  def create_config_revision(%Agent{} = agent, attrs) when is_map(attrs) do
    studio = Map.get(attrs, :studio) || AgentInstructionStudio.analyze(agent)
    studio_audits_extra = Map.get(attrs, :studio_audits_extra, %{})

    attrs =
      attrs
      |> Map.drop([:studio, :studio_audits_extra])
      |> Map.put_new(:role, atom_to_string(agent.role))
      |> Map.put_new(:adapter, atom_to_string(agent.adapter))
      |> Map.put_new(:instructions, agent.instructions)
      |> Map.put_new(:config, agent.config || %{})
      |> Map.put_new(:runtime_config, agent.runtime_config || %{})
      |> Map.put_new(:studio_score, studio.score)
      |> Map.put_new(:studio_status, atom_to_string(studio.status))
      |> Map.put_new(:studio_audits, studio_revision_payload(studio, studio_audits_extra))
      |> Map.put_new(:source, "manual")

    create_config_revision(agent.id, attrs)
  end

  def create_config_revision(agent_id, attrs) when is_binary(agent_id) do
    latest_version =
      get_latest_version_number(agent_id)

    new_attrs =
      attrs
      |> Map.put(:agent_id, agent_id)
      |> Map.put(:version, latest_version + 1)

    %AgentConfigRevision{}
    |> AgentConfigRevision.changeset(new_attrs)
    |> Repo.insert()
  end

  def create_config_revision(%Agent{} = agent), do: create_config_revision(agent, %{})

  def create_config_revision(agent_id) when is_binary(agent_id),
    do: create_config_revision(agent_id, %{})

  @doc """
  Gets the current version number for an agent's config revisions.
  Returns 0 if no revisions exist.
  """
  def get_latest_version_number(agent_id) when is_binary(agent_id) do
    case get_latest_config_revision(agent_id) do
      nil -> 0
      revision -> revision.version
    end
  end

  @doc """
  Restores an agent to a specific config revision.
  Creates a new revision with the restored content.
  """
  def restore_config_revision(agent_id, revision_id, opts \\ []) do
    case Repo.get(AgentConfigRevision, revision_id) do
      nil ->
        {:error, :not_found}

      %{agent_id: ^agent_id} = revision ->
        case get_agent(agent_id) do
          {:ok, agent} ->
            attrs = restore_config_attrs(revision)

            with {:ok, updated_agent} <- update_agent(agent, attrs),
                 {:ok, _new_revision} <-
                   create_config_revision(
                     updated_agent,
                     restore_revision_attrs(revision, opts)
                   ) do
              {:ok, updated_agent}
            end

          {:error, reason} ->
            {:error, reason}
        end

      _revision ->
        {:error, :not_found}
    end
  end

  @doc """
  Compares two config revisions and returns the differences.
  """
  def compare_config_revisions(revision1_id, revision2_id) do
    revision1 = Repo.get(AgentConfigRevision, revision1_id)
    revision2 = Repo.get(AgentConfigRevision, revision2_id)

    cond do
      is_nil(revision1) or is_nil(revision2) ->
        {:error, :not_found}

      true ->
        %{
          instructions_diff: compare_text(revision1.instructions, revision2.instructions),
          config_diff: compare_maps(revision1.config, revision2.config),
          runtime_config_diff: compare_maps(revision1.runtime_config, revision2.runtime_config),
          score_diff: compare_scores(revision1.studio_score, revision2.studio_score)
        }
    end
  end

  defp compare_text(nil, nil), do: :unchanged
  defp compare_text(text1, text2) when text1 == text2, do: :unchanged
  defp compare_text(nil, _text2), do: :added
  defp compare_text(_text1, nil), do: :removed
  defp compare_text(_text1, _text2), do: :changed

  defp compare_maps(map1, map2) when map1 == map2, do: :unchanged
  defp compare_maps(_map1, _map2), do: :changed

  defp compare_scores(score1, score2) when score1 == score2, do: :unchanged
  defp compare_scores(nil, _score2), do: :added
  defp compare_scores(_score1, nil), do: :removed
  defp compare_scores(score1, score2) when score1 < score2, do: :improved
  defp compare_scores(_score1, _score2), do: :regressed

  defp restore_config_attrs(revision) do
    %{
      instructions: revision.instructions,
      config: revision.config || %{},
      runtime_config: revision.runtime_config || %{}
    }
    |> maybe_put(:role, revision.role)
    |> maybe_put(:adapter, revision.adapter)
  end

  defp restore_revision_attrs(revision, opts) do
    %{
      source: "restore",
      restored_from_revision_id: revision.id
    }
    |> maybe_put(:created_by_user_id, Keyword.get(opts, :created_by_user_id))
    |> maybe_put(:created_by_agent_id, Keyword.get(opts, :created_by_agent_id))
  end

  defp studio_revision_payload(studio, extra) do
    %{
      "audits" =>
        Enum.map(studio.audits, fn audit ->
          %{
            "key" => atom_to_string(audit.key),
            "label" => audit.label,
            "status" => atom_to_string(audit.status),
            "detail" => audit.detail,
            "fix" => audit.fix
          }
        end),
      "scenarios" =>
        Enum.map(studio.scenarios, fn scenario ->
          %{
            "key" => atom_to_string(scenario.key),
            "label" => scenario.label,
            "status" => atom_to_string(scenario.status),
            "detail" => scenario.detail,
            "fix" => scenario.fix
          }
        end)
    }
    |> Map.merge(string_key_map(extra))
  end

  defp string_key_map(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp string_key_map(_), do: %{}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp atom_to_string(nil), do: nil
  defp atom_to_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_to_string(value), do: to_string(value)

  @doc """
  Returns statistics for a specific agent including:
  - Direct reports count
  - Total issues assigned
  - Issues completed this week
  - Blocked issues count
  - Budget status (if applicable)
  """
  def get_agent_stats(agent_id) when is_binary(agent_id) do
    case get_agent(agent_id) do
      {:ok, agent} ->
        %{
          direct_reports: count_direct_reports(agent_id),
          total_issues: count_assigned_issues(agent_id),
          completed_this_week: count_completed_this_week(agent_id),
          blocked_count: count_blocked_issues(agent_id),
          budget_status: get_agent_budget_status(agent)
        }

      {:error, _} ->
        nil
    end
  end

  @doc """
  Returns company-wide agent statistics grouped by role and status.
  """
  def get_company_agent_stats(company_id) when is_binary(company_id) do
    agents = list_agents_by_company(company_id)

    %{
      total: length(agents),
      by_role: Enum.group_by(agents, & &1.role) |> Map.new(fn {k, v} -> {k, length(v)} end),
      by_status: Enum.group_by(agents, & &1.status) |> Map.new(fn {k, v} -> {k, length(v)} end),
      idle_ratio: calculate_idle_ratio(agents)
    }
  end

  defp count_direct_reports(agent_id) do
    Agent
    |> where([a], a.parent_id == ^agent_id)
    |> Repo.aggregate(:count)
  end

  defp count_assigned_issues(agent_id) do
    Cympho.Issues.Issue
    |> where([i], i.assignee_id == ^agent_id)
    |> Repo.aggregate(:count)
  end

  defp count_completed_this_week(agent_id) do
    week_start_date = Date.beginning_of_week(DateTime.utc_now() |> DateTime.to_date())
    week_start = DateTime.new!(week_start_date, ~T[00:00:00])

    Cympho.Issues.Issue
    |> where([i], i.assignee_id == ^agent_id)
    |> where([i], i.status == :done)
    |> where([i], not is_nil(i.completed_at))
    |> where([i], i.completed_at >= ^week_start)
    |> Repo.aggregate(:count)
  end

  defp count_blocked_issues(agent_id) do
    Cympho.Issues.Issue
    |> where([i], i.assignee_id == ^agent_id)
    |> where([i], i.status == :blocked)
    |> Repo.aggregate(:count)
  end

  defp get_agent_budget_status(%Agent{budget_monthly_cents: limit})
       when is_nil(limit) or limit == 0,
       do: nil

  defp get_agent_budget_status(%Agent{budget_monthly_cents: limit, spent_monthly_cents: spent}) do
    limit_decimal = Decimal.new(limit)
    spent_decimal = Decimal.new(spent)

    %{
      limit: limit_decimal,
      spent: spent_decimal,
      remaining: Decimal.sub(limit_decimal, spent_decimal),
      percentage:
        if Decimal.gt?(limit_decimal, 0) do
          Decimal.mult(Decimal.div(spent_decimal, limit_decimal), 100)
        else
          Decimal.new(0)
        end
    }
  end

  defp get_agent_budget_status(_), do: nil

  defp exclude_temporary(query) do
    where(
      query,
      [a],
      fragment(
        """
        COALESCE((?->>'temporary')::boolean, false) = false
        AND COALESCE((?->>'one_time')::boolean, false) = false
        AND COALESCE(?->>'temporary' IN ('true', '1'), false) = false
        AND COALESCE(?->>'one_time' IN ('true', '1'), false) = false
        AND COALESCE((?->'swarm'->>'temporary')::boolean, false) = false
        AND COALESCE((?->'swarm'->>'one_time')::boolean, false) = false
        """,
        a.config,
        a.config,
        a.runtime_config,
        a.runtime_config,
        a.runtime_config,
        a.runtime_config
      )
    )
  end

  defp truthy_config?(map, key) when is_map(map) do
    Map.get(map, key) in [true, "true", "1", 1]
  end

  defp truthy_config?(_map, _key), do: false

  defp calculate_idle_ratio(agents) when is_list(agents) do
    total = length(agents)
    idle = Enum.count(agents, &(&1.status == :idle))

    if total > 0 do
      Float.round(idle / total * 100, 1)
    else
      0.0
    end
  end
end
