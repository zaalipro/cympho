defmodule Cympho.Runtime do
  @moduledoc """
  Runtime preflight for autonomous agent dispatch.

  The dispatcher and orchestrator both use this module to verify that a company,
  agent, adapter, workspace, secrets, and budget are in a runnable state before
  handing work to an external agent process.
  """

  import Ecto.Query, warn: false

  alias Cympho.{
    Adapters,
    Agents,
    Companies,
    Finances,
    Projects,
    Repo,
    RuntimeAdmission,
    RuntimeContext,
    RuntimeProfiles,
    Secrets,
    Workspace,
    Workspaces
  }

  alias Cympho.Adapters.{Adapter, LocalSandbox}
  alias Cympho.Agents.Agent
  alias Cympho.Companies.Company
  alias Cympho.Issues.Issue
  alias Cympho.Workspaces.ProjectWorkspace

  require Logger

  @allowed_idle_statuses [:idle]
  @allowed_owned_statuses [:idle, :running]
  @repo_delivery_roles Agent.pr_delivery_roles()

  @type preflight_error ::
          :not_found
          | :company_paused
          | {:agent_unavailable, atom()}
          | :company_mismatch
          | :no_adapter_available
          | {:no_adapter_available, [{atom(), String.t()}]}
          | :unknown_adapter
          | {:config_invalid, term()}
          | {:adapter_model_mismatch, String.t()}
          | {:budget_blocked, map()}
          | {:budget_unpriceable_runtime, map()}
          | {:workspace_unavailable, String.t()}
          | {:workspace_error, term()}
          | {:environment_provider_error, term()}
          | {:repo_delivery_runtime_unavailable, atom()}
          | {:stage_gate_blocked, atom()}
          | :missing_api_key

  @spec preflight(Issue.t(), Agent.t() | binary(), keyword()) ::
          {:ok, RuntimeContext.t()} | {:error, preflight_error()}
  def preflight(issue, agent_or_id, opts \\ [])

  def preflight(%Issue{} = issue, %Agent{} = agent, opts) do
    with {:ok,
          %{
            env: env,
            secret_keys: secret_keys,
            adapter: adapter,
            adapter_config: adapter_config,
            managed_checkout?: managed_checkout?,
            budget: budget
          }} <- verify_eligibility(issue, agent, opts),
         # Also checked before checkout (dispatchable?/3, pricing_refusal/3).
         # Here it covers fallback profiles and changes since that check, and
         # returns the pricing snapshot the run settles against.
         {:ok, pricing} <-
           Finances.check_runtime_priceable(
             issue,
             agent,
             adapter,
             adapter_config,
             fallback_pricing_opts(agent, opts)
           ),
         {:ok, workspace} <- resolve_workspace(issue, opts, managed_checkout?),
         {:ok, workspace} <- ensure_provider_environment(workspace) do
      runtime_env = Map.merge(env, runtime_identity_env(issue, agent, workspace, opts))

      {:ok,
       %RuntimeContext{
         run_id: Keyword.get(opts, :run_id),
         company_id: issue.company_id || agent.company_id,
         project_id: issue.project_id || agent.project_id,
         goal_id: issue.goal_id,
         issue_id: issue.id,
         agent_id: agent.id,
         adapter: adapter,
         adapter_config:
           put_runtime_config(adapter_config, workspace.cwd, runtime_env, managed_checkout?),
         project_workspace: workspace.project_workspace,
         execution_workspace: workspace.execution_workspace,
         cwd: workspace.cwd,
         env: runtime_env,
         secret_keys: secret_keys,
         skills: Keyword.get(opts, :skills, []),
         budget: budget,
         metadata: runtime_metadata(issue, workspace, opts, pricing)
       }}
    end
  end

  def preflight(%Issue{} = issue, agent_id, opts) when is_binary(agent_id) do
    with {:ok, agent} <- Agents.get_agent(agent_id) do
      preflight(issue, agent, opts)
    end
  end

  @doc """
  Lightweight eligibility check used by the dispatcher before checkout.

  This deliberately stops short of `resolve_workspace/3` and
  `ensure_provider_environment/1`. Those are the expensive parts — a blocking
  `git clone` and a remote environment acquisition — and they run inside the
  single global Dispatcher GenServer, where one large repository or one hung
  provider stalls dispatch for every tenant. The orchestrator runs the full
  `preflight/3` in its own process when it starts the session, so doing that
  work here bought nothing and blocked everyone.
  """
  def dispatchable?(%Issue{} = issue, %Agent{} = agent, opts \\ []) do
    # A pricing refusal here keeps the issue queued under dispatcher backoff:
    # no checkout, no run, no comment.
    with {:ok, %{adapter: adapter, adapter_config: adapter_config}} <-
           verify_eligibility(issue, agent, opts),
         {:ok, _pricing} <-
           Finances.check_runtime_priceable(issue, agent, adapter, adapter_config) do
      case RuntimeAdmission.available(adapter) do
        :ok -> :ok
        {:error, reason} -> {:error, {:runtime_admission_deferred, reason}}
      end
    end
  end

  @doc """
  The pricing refusal `dispatchable?/3` applies, for starts that bypass the
  dispatcher (manual spawn, legacy direct heartbeat), so they also gate before
  checkout. Other eligibility failures are left to `preflight/3`.
  """
  @spec pricing_refusal(Issue.t(), Agent.t(), keyword()) ::
          :ok | {:error, {:budget_unpriceable_runtime, map()}}
  def pricing_refusal(%Issue{} = issue, %Agent{} = agent, opts \\ []) do
    with {:ok, %{adapter: adapter, adapter_config: adapter_config}} <-
           verify_eligibility(issue, agent, opts),
         {:error, {:budget_unpriceable_runtime, _info}} = refusal <-
           Finances.check_runtime_priceable(issue, agent, adapter, adapter_config) do
      refusal
    else
      _ -> :ok
    end
  end

  # A fallback profile is not the agent's own runtime: the agent's flat_rate
  # does not cover it, and the profile's own pricing backs the agent's rates.
  defp fallback_pricing_opts(%Agent{} = agent, opts) do
    case Keyword.get(opts, :runtime_profile_id) do
      profile_id when is_binary(profile_id) and profile_id != "" ->
        if profile_id == RuntimeProfiles.from_agent(agent),
          do: [],
          else: [fallback?: true, fallback_pricing: RuntimeProfiles.config(profile_id)["pricing"]]

      _ ->
        []
    end
  end

  @doc false
  def local_workspace_refusal do
    {:error,
     {:workspace_unavailable,
      "local agents on this server run only in the issue's own checkout; remove the agent's working directory setting and any workspace selected on the issue or inherited from its project, or assign a remote agent"}}
  end

  @doc false
  def managed_checkout_required?(adapter) do
    adapter = adapter || :claude_code

    # Resolution can fall back to a local adapter when the requested name is not registered.
    LocalSandbox.required?() and
      (adapter in [:native, "native"] or
         Adapters.Registry.lookup(adapter) == :error or
         Adapter.execution_class(adapter) == :local_process)
  end

  # The checks that decide whether an issue *may* run, with no side effects on
  # the filesystem or a remote provider.
  defp verify_eligibility(%Issue{} = issue, %Agent{} = agent, opts) do
    with :ok <- verify_company(issue, agent),
         :ok <- verify_agent(agent, issue, opts),
         :ok <- verify_repo_delivery_runtime(issue, agent, opts),
         :ok <- verify_stage_gate(issue, agent),
         {:ok, env, secret_keys} <- resolve_env(agent, opts),
         managed_checkout? = managed_checkout_required?(effective_adapter(agent, opts)),
         :ok <- verify_workspace_config(agent, opts, managed_checkout?),
         {:ok, adapter, adapter_config} <- resolve_adapter(agent, env, opts),
         {:ok, budget} <- verify_budget(issue, agent) do
      {:ok,
       %{
         env: env,
         secret_keys: secret_keys,
         adapter: adapter,
         adapter_config: adapter_config,
         managed_checkout?: managed_checkout?,
         budget: budget
       }}
    end
  end

  @doc """
  Resolves the adapter module and config an agent would use at runtime.

  This is intentionally lighter than `preflight/3`: it does not reserve
  capacity, resolve workspaces, or check budgets. It exists for read-only
  diagnostics like adapter health checks that must evaluate the same
  secret-backed config a real run would receive.

  Options:
    * `:validate_config?` - validates adapter config before returning. Defaults
      to `true`; diagnostics can set it to `false` so the adapter's own
      `health_check/1` can return a nuanced status.
  """
  @spec resolve_adapter_config(Agent.t(), keyword()) ::
          {:ok, module(), map()} | {:error, term()}
  def resolve_adapter_config(%Agent{} = agent, opts \\ []) do
    with {:ok, env, _secret_keys} <- resolve_env(agent, opts),
         {:ok, adapter, adapter_config} <- resolve_adapter(agent, env, opts) do
      {:ok, adapter, adapter_config}
    end
  end

  # Fail-closed: both issue and agent must share a non-blank company_id.
  # A nil/empty on either side must not pass preflight.
  defp verify_company(%Issue{company_id: company_id}, %Agent{company_id: company_id})
       when is_binary(company_id) and company_id != "" do
    verify_company_active(company_id)
  end

  defp verify_company(_issue, _agent), do: {:error, :company_mismatch}

  defp verify_company_active(company_id) do
    case Repo.get(Company, company_id) do
      nil ->
        {:error, :not_found}

      %Company{} = company ->
        if Companies.active?(company), do: :ok, else: {:error, :company_paused}
    end
  end

  defp verify_stage_gate(%Issue{execution_policy_id: nil}, _agent), do: :ok

  defp verify_stage_gate(%Issue{execution_state: state}, _agent)
       when state == %{} or is_nil(state),
       do: :ok

  defp verify_stage_gate(%Issue{} = issue, %Agent{} = agent) do
    alias Cympho.Issues.ExecutionState
    alias Cympho.ExecutionPolicies

    state = ExecutionState.normalize(issue.execution_state)

    if ExecutionState.active?(state) do
      case ExecutionPolicies.get_execution_policy(issue.execution_policy_id) do
        {:ok, policy} ->
          cond do
            ExecutionState.require_human?(state, policy) ->
              {:error, {:stage_gate_blocked, :require_human}}

            not ExecutionState.stage_complete?(state) and
                Map.get(state, :current_participant) != agent.id ->
              {:error, {:stage_gate_blocked, :stage_incomplete}}

            true ->
              :ok
          end

        {:error, _} ->
          :ok
      end
    else
      :ok
    end
  end

  defp verify_agent(%Agent{status: status} = agent, %Issue{} = issue, opts) do
    cond do
      # Checked ahead of `skip_agent_status?` on purpose: that flag exists to
      # relax the *operational* status for an owned run, not to let a paused or
      # terminated agent through. Governance writers leave `status` untouched,
      # so this is the only field that reflects a governance stop.
      not Agents.governance_active?(agent) ->
        {:error, {:agent_governance_blocked, agent.governance_status}}

      Keyword.get(opts, :skip_agent_status?, false) ->
        :ok

      status in @allowed_idle_statuses ->
        :ok

      status in @allowed_owned_statuses and issue.assignee_id == agent.id ->
        :ok

      true ->
        {:error, {:agent_unavailable, status}}
    end
  end

  defp verify_repo_delivery_runtime(%Issue{} = issue, %Agent{} = agent, opts) do
    role = Cympho.Orchestrator.Dispatcher.Router.infer_role(issue)

    if role in @repo_delivery_roles and
         not Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(
           repo_delivery_agent(agent, opts),
           load_secret_keys?: true
         ) do
      {:error, {:repo_delivery_runtime_unavailable, role}}
    else
      :ok
    end
  end

  # A Native attempt is judged by the adapter and tools it will really run with (20.2).
  defp repo_delivery_agent(agent, opts) do
    adapter = effective_adapter(agent, opts)

    if :native in [agent.adapter, adapter],
      do: %{
        agent
        | adapter: adapter,
          config: merged_adapter_config(agent, opts),
          runtime_config: %{}
      },
      else: agent
  end

  defp resolve_env(%Agent{} = agent, opts) do
    profile_env = normalize_env(Keyword.get(opts, :runtime_env, %{}))
    config_env = agent |> Cympho.Agents.RuntimeEnv.from_agent() |> drop_main_routing(opts)
    secrets_env = safe_resolve_secrets_env(agent.id)

    # A fallback/backup env beats the agent's own rows (its ANTHROPIC_MODEL
    # must win). The Secrets-store keys travel with the env so diagnostics can
    # redact every stored value, whatever its name or length.
    env = config_env |> Map.merge(profile_env) |> Map.merge(secrets_env)
    name = merged_adapter_config(agent, opts)["api_key_secret"]

    with {:ok, env} <- apply_named_key(env, secrets_env, effective_adapter(agent, opts), name) do
      {:ok, env, Map.keys(secrets_env)}
    end
  end

  @named_key_adapters ~w(claude_code codex openai_chat)

  # A key the agent names (config "api_key_secret") comes from Secrets only,
  # never env rows, and a missing one refuses the run with no fallback. Claude
  # Code and Codex read it under their usual env name; OpenAI Chat reads it in
  # `with_secret_backed_api_key/3`; Native looks it up itself (Native.Provider).
  defp apply_named_key(env, secrets_env, adapter, name) when is_binary(name) and name != "" do
    adapter = to_string(adapter)
    value = secrets_env[name]

    cond do
      adapter not in @named_key_adapters ->
        {:ok, env}

      not is_binary(value) or String.trim(value) == "" ->
        {:error,
         {:no_adapter_available,
          [{String.to_existing_atom(adapter), "#{name} is not in Settings > Secrets."}]}}

      adapter == "claude_code" ->
        {:ok, Map.put(env, "ANTHROPIC_API_KEY", value)}

      adapter == "codex" ->
        {:ok, Map.put(env, "OPENAI_API_KEY", value)}

      true ->
        {:ok, env}
    end
  end

  defp apply_named_key(env, _secrets_env, _adapter, _name), do: {:ok, env}

  # The main agent's Claude Code routing never reaches the backup: what the
  # backup leaves blank means the provider default, not the main's gateway.
  defp drop_main_routing(env, opts) do
    if Keyword.get(opts, :runtime_profile_id) == "backup",
      do: Map.drop(env, ["ANTHROPIC_MODEL", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_EFFORT_LEVEL"]),
      else: env
  end

  defp normalize_env(env) when is_map(env) do
    Map.new(env, fn {key, value} -> {to_string(key), to_string(value)} end)
  end

  defp normalize_env(_), do: %{}

  defp safe_resolve_secrets_env(agent_id) do
    Secrets.resolve_env_for_agent(agent_id)
  rescue
    error ->
      # Log the failure so silent secret-resolution errors are visible. We
      # only log the exception message — never the raised value itself, in
      # case it carries secret material in its struct fields.
      Logger.error(
        "[Runtime] secret resolution failed for agent #{agent_id}: #{Exception.message(error)}"
      )

      %{}
  end

  defp verify_workspace_config(_agent, _opts, false), do: :ok

  defp verify_workspace_config(agent, opts, true) do
    if configured_working_directory?(merged_adapter_config(agent, opts)) do
      local_workspace_refusal()
    else
      :ok
    end
  end

  @doc false
  def configured_working_directory?(config) do
    Enum.any?(["cwd", :cwd, "workspace_path", :workspace_path], fn key ->
      case config[key] do
        nil -> false
        value when is_binary(value) -> String.trim(value) != ""
        _value -> true
      end
    end)
  end

  defp effective_adapter(agent, opts) do
    case Keyword.get(opts, :adapter, agent.adapter) || :claude_code do
      "native" -> :native
      adapter -> adapter
    end
  end

  # A named key belongs to the agent's own runtime: backup and fallback
  # profile runs look up their own keys.
  defp merged_adapter_config(agent, opts) do
    config =
      agent
      |> agent_config()
      |> Map.merge(Keyword.get(opts, :adapter_config, %{}) || %{})

    case Keyword.get(opts, :runtime_profile_id) do
      id when is_binary(id) and id != "" -> Map.delete(config, "api_key_secret")
      _ -> config
    end
  end

  defp resolve_adapter(%Agent{} = agent, env, opts) do
    adapter = effective_adapter(agent, opts)
    backup? = Keyword.get(opts, :runtime_profile_id) == "backup"
    config = merged_adapter_config(agent, opts)
    config = drop_main_api_key(config, backup? or named_key?(config, adapter))

    case api_key_config(config, adapter, env, agent) do
      {:error, :missing_api_key} = error ->
        error

      {:error, {:no_adapter_available, _}} = error ->
        error

      config when is_map(config) ->
        if Keyword.get(opts, :validate_config?, true) do
          case Adapters.resolve(%{adapter: adapter, config: config}) do
            {:ok, module, resolved_config} ->
              case Adapters.ModelCompatibility.validate(
                     module,
                     compatibility_config(resolved_config, adapter, env, backup?)
                   ) do
                :ok -> {:ok, module, resolved_config}
                {:error, message} -> {:error, {:adapter_model_mismatch, message}}
              end

            {:error, reason} ->
              {:error, reason}
          end
        else
          case Adapters.Registry.resolve_agent(%{adapter: adapter, config: config},
                 validate_config?: false
               ) do
            {:ok, module, resolved_config} -> {:ok, module, resolved_config}
            {:error, :no_adapter} -> {:error, :no_adapter_available}
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  # The main runtime's stored key never reaches the backup, nor a run whose
  # agent names its key: delete it (a nil would still block `put_config_new/3`)
  # so the run resolves its own (the named one).
  defp drop_main_api_key(config, true = _drop?), do: Map.drop(config, ["api_key", :api_key])
  defp drop_main_api_key(config, false = _drop?), do: config

  defp named_key?(config, adapter) do
    to_string(adapter) in @named_key_adapters and
      match?(name when is_binary(name) and name != "", config["api_key_secret"])
  end

  # Claude Code's model lives in env only, so a backup run checks that one,
  # against the command the adapter will actually run (blank = server default).
  defp compatibility_config(config, adapter, env, true = _backup?)
       when adapter in [:claude_code, "claude_code"] do
    command =
      config["command"] || Application.get_env(:cympho, :claude_code_command) ||
        System.get_env("CYMPHO_CLAUDE_COMMAND")

    Map.merge(config, %{"model" => env["ANTHROPIC_MODEL"], "command" => command})
  end

  defp compatibility_config(config, _adapter, _env, _backup?), do: config

  defp agent_config(%Agent{} = agent) do
    Map.merge(agent.config || %{}, agent.runtime_config || %{})
  end

  # Native agents read model keys only from company-scope secrets.
  defp api_key_config(config, adapter, _env, %Agent{company_id: company_id})
       when adapter in [:native, "native"],
       do: Cympho.Native.Provider.put_api_key(config, company_id)

  defp api_key_config(config, adapter, env, _agent),
    do: with_secret_backed_api_key(config, adapter, env)

  defp with_secret_backed_api_key(config, :codex, env) do
    api_key =
      env["OPENAI_API_KEY"] ||
        if(llmotions_codex?(config), do: env["LLMOTIONS_API_KEY"])

    put_config_new(config, "api_key", api_key)
  end

  defp with_secret_backed_api_key(config, :claude_code, env) do
    put_config_new(config, "api_key", env["ANTHROPIC_API_KEY"])
  end

  defp with_secret_backed_api_key(config, :openclaw, env) do
    put_config_new(config, "api_key", env["OPENCLAW_API_KEY"])
  end

  defp with_secret_backed_api_key(config, :openai_chat, env) do
    endpoint = openai_chat_endpoint(config, env)
    model = openai_chat_model(config, env)
    existing_key = config_value(config, "api_key")
    host = endpoint_host(endpoint)

    cond do
      openai_company_key_host_allowed?(host, env) ->
        api_key =
          case config_value(config, "api_key_secret") do
            name when is_binary(name) and name != "" -> env[name]
            _ -> openai_chat_api_key(endpoint, model, env)
          end

        config
        |> put_config_new("api_key", api_key)
        |> put_config_new("endpoint", endpoint)
        |> put_config_new("model", model)

      present_api_key?(existing_key) ->
        config
        |> put_config_new("endpoint", endpoint)
        |> put_config_new("model", model)

      true ->
        {:error, :missing_api_key}
    end
  end

  defp with_secret_backed_api_key(config, :agrenting, env) do
    config
    |> put_config_new("api_key", env["AGRENTING_API_KEY"])
    |> put_config_new("base_url", env["AGRENTING_URL"])
    |> put_config_new(
      "repo_access_token",
      env["AGRENTING_REPO_ACCESS_TOKEN"] || env["GITHUB_TOKEN"]
    )
  end

  defp with_secret_backed_api_key(config, _adapter, _env), do: config

  defp openai_chat_api_key(endpoint, model, env) do
    cond do
      llmotions_chat?(endpoint, model) ->
        first_env(env, [
          "LLMOTIONS_API_KEY",
          "OPENAI_API_KEY",
          "DASHSCOPE_API_KEY",
          "ANTHROPIC_API_KEY"
        ])

      dashscope_chat?(endpoint, model) ->
        first_env(env, [
          "DASHSCOPE_API_KEY",
          "OPENAI_API_KEY",
          "ANTHROPIC_API_KEY",
          "LLMOTIONS_API_KEY"
        ])

      true ->
        first_env(env, [
          "OPENAI_API_KEY",
          "DASHSCOPE_API_KEY",
          "ANTHROPIC_API_KEY",
          "LLMOTIONS_API_KEY"
        ])
    end
  end

  defp openai_chat_endpoint(config, env) do
    config_value(config, "endpoint") ||
      config_value(config, "base_url") ||
      env["LLMOTIONS_BASE_URL"] ||
      env["OPENAI_BASE_URL"] ||
      env["DASHSCOPE_BASE_URL"] ||
      env["ANTHROPIC_BASE_URL"]
  end

  defp openai_chat_model(config, env) do
    config_value(config, "model") ||
      env["LLMOTIONS_MODEL"] ||
      env["OPENAI_MODEL"] ||
      env["DASHSCOPE_MODEL"] ||
      env["MODEL"]
  end

  defp first_env(env, keys) do
    Enum.find_value(keys, fn key ->
      value = env[key]
      if value in [nil, ""], do: nil, else: value
    end)
  end

  @openai_company_key_hosts ["api.openai.com", "api.anthropic.com"]
  @recorded_provider_hosts ["cli.llmotions.com", "api.llmotions.com"]

  defp openai_company_key_host_allowed?(host, env) when is_binary(host) do
    host in @openai_company_key_hosts or
      String.ends_with?(host, ".aliyuncs.com") or
      host in @recorded_provider_hosts or
      host in recorded_secret_provider_hosts(env)
  end

  defp openai_company_key_host_allowed?(_host, _env), do: false

  defp recorded_secret_provider_hosts(env) when is_map(env) do
    ~w(OPENAI_BASE_URL DASHSCOPE_BASE_URL ANTHROPIC_BASE_URL LLMOTIONS_BASE_URL)
    |> Enum.map(&endpoint_host(env[&1]))
    |> Enum.reject(&is_nil/1)
  end

  defp recorded_secret_provider_hosts(_env), do: []

  defp endpoint_host(endpoint) when is_binary(endpoint) do
    case URI.parse(String.trim(endpoint)) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  defp endpoint_host(_endpoint), do: nil

  defp present_api_key?(key) when is_binary(key), do: String.trim(key) != ""
  defp present_api_key?(_key), do: false

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, String.to_atom(key))
  end

  defp llmotions_chat?(endpoint, model) do
    text = "#{endpoint} #{model}" |> String.downcase()
    String.contains?(text, "llmotions")
  end

  defp llmotions_codex?(config) do
    endpoint = config_value(config, "base_url") || config_value(config, "endpoint")
    is_binary(endpoint) and String.contains?(String.downcase(endpoint), "llmotions")
  end

  defp dashscope_chat?(endpoint, model) do
    text = "#{endpoint} #{model}" |> String.downcase()
    String.contains?(text, "dashscope") or String.contains?(text, "qwen")
  end

  defp put_config_new(config, _key, nil), do: config
  defp put_config_new(config, _key, ""), do: config

  defp put_config_new(config, key, value) do
    if Map.has_key?(config, key) or Map.has_key?(config, String.to_atom(key)) do
      config
    else
      Map.put(config, key, value)
    end
  end

  defp verify_budget(%Issue{company_id: nil}, _agent), do: {:ok, %{status: "unscoped"}}

  defp verify_budget(%Issue{} = issue, %Agent{} = agent) do
    Finances.check_runtime_budget(issue, agent)
  end

  defp resolve_workspace(%Issue{} = issue, opts, true) do
    allowed? =
      cond do
        Keyword.has_key?(opts, :cwd) ->
          is_binary(issue.id) and Keyword.fetch!(opts, :cwd) == Workspace.workspace_path(issue.id)

        issue.execution_workspace_id || issue.project_workspace_id ->
          false

        true ->
          case Workspaces.primary_project_workspace(issue.project_id) do
            nil -> true
            %ProjectWorkspace{visibility: "archived"} -> true
            %ProjectWorkspace{} -> false
          end
      end

    if allowed? do
      with {:ok, _path} <- Workspace.check_managed_checkout(issue.id, :provision),
           {:ok, workspace} <- fallback_workspace(issue),
           {:ok, path} <- Workspace.check_managed_checkout(issue.id, :strict) do
        {:ok, %{workspace | cwd: path}}
      else
        {:error, :managed_checkout_unavailable} ->
          {:error, {:workspace_error, :managed_checkout_unavailable}}

        {:error, _reason} = error ->
          error
      end
    else
      local_workspace_refusal()
    end
  end

  defp resolve_workspace(%Issue{} = issue, opts, false) do
    cond do
      Keyword.get(opts, :cwd) ->
        ensure_configured_cwd(Keyword.fetch!(opts, :cwd), nil, nil, "override")

      issue.execution_workspace_id ->
        with {:ok, execution_workspace} <-
               Workspaces.get_execution_workspace(issue.execution_workspace_id) do
          project_workspace =
            maybe_get_project_workspace(execution_workspace.project_workspace_id)

          ensure_configured_cwd(
            execution_workspace.cwd,
            project_workspace,
            execution_workspace,
            "execution_workspace"
          )
        end

      issue.project_workspace_id ->
        with {:ok, project_workspace} <-
               Workspaces.get_project_workspace(issue.project_workspace_id) do
          ensure_configured_cwd(
            project_workspace.cwd,
            project_workspace,
            nil,
            "project_workspace"
          )
        end

      issue.project_id ->
        case Workspaces.primary_project_workspace(issue.project_id) do
          %ProjectWorkspace{} = project_workspace ->
            ensure_configured_cwd(
              project_workspace.cwd,
              project_workspace,
              nil,
              "project_workspace"
            )

          nil ->
            fallback_workspace(issue)
        end

      true ->
        fallback_workspace(issue)
    end
  end

  defp maybe_get_project_workspace(nil), do: nil

  defp maybe_get_project_workspace(id) do
    case Workspaces.get_project_workspace(id) do
      {:ok, project_workspace} -> project_workspace
      {:error, _} -> nil
    end
  end

  defp ensure_configured_cwd(nil, _project_workspace, _execution_workspace, _source),
    do: {:error, {:workspace_unavailable, "missing cwd"}}

  defp ensure_configured_cwd(cwd, project_workspace, execution_workspace, source) do
    if Workspace.safe_host_cwd?(cwd) and File.dir?(Path.expand(cwd)) do
      {:ok,
       %{
         cwd: Path.expand(cwd),
         project_workspace: project_workspace,
         execution_workspace: execution_workspace,
         source: source
       }}
    else
      {:error, {:workspace_unavailable, cwd}}
    end
  end

  # When the execution workspace names a remote provider, acquire (or reuse)
  # via EnvironmentLifecycle / Fake driver and persist provider_ref.
  # Blank provider_type stays local; unknown providers fail closed.
  defp ensure_provider_environment(%{execution_workspace: nil} = workspace), do: {:ok, workspace}

  defp ensure_provider_environment(%{execution_workspace: ew} = workspace) do
    case Workspaces.ensure_provider_environment(ew) do
      {:ok, updated} ->
        {:ok, %{workspace | execution_workspace: updated}}

      {:error, reason} ->
        {:error, {:environment_provider_error, reason}}
    end
  end

  defp fallback_workspace(%Issue{} = issue) do
    case Workspace.ensure_for_issue(issue) do
      {:ok, cwd} ->
        {:ok,
         %{
           cwd: cwd,
           project_workspace: nil,
           execution_workspace: nil,
           source: "issue_workspace"
         }}

      {:error, reason} ->
        {:error, {:workspace_error, reason}}
    end
  end

  defp runtime_identity_env(%Issue{} = issue, %Agent{} = agent, workspace, opts) do
    provider_ref =
      case workspace do
        %{execution_workspace: %{provider_ref: ref}} when is_binary(ref) and ref != "" -> ref
        _ -> nil
      end

    [
      {"CYMPHO_RUN_ID", Keyword.get(opts, :run_id)},
      {"CYMPHO_COMPANY_ID", issue.company_id || agent.company_id},
      {"CYMPHO_PROJECT_ID", issue.project_id || agent.project_id},
      {"CYMPHO_GOAL_ID", issue.goal_id},
      {"CYMPHO_ISSUE_ID", issue.id},
      {"CYMPHO_AGENT_ID", agent.id},
      {"CYMPHO_WORKSPACE", workspace.cwd},
      {"CYMPHO_PROVIDER_REF", provider_ref},
      {"AGENT_HOME", workspace.cwd}
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
    |> Map.new(fn {key, value} -> {key, to_string(value)} end)
  end

  # `pricing` is the snapshot admission checked; the run settles against it.
  defp runtime_metadata(%Issue{} = issue, workspace, opts, pricing) do
    metadata = %{
      "runtime_profile_id" => Keyword.get(opts, :runtime_profile_id),
      "pricing" => pricing,
      "workspace_source" => workspace.source,
      "preflight_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    metadata =
      case workspace do
        %{execution_workspace: %{provider_type: type, provider_ref: ref}}
        when is_binary(type) and type != "" ->
          metadata
          |> Map.put("provider_type", type)
          |> Map.put("provider_ref", ref)

        _ ->
          metadata
      end

    case configured_project_repository_fingerprint(issue) do
      {:ok, fingerprint} -> Map.put(metadata, "project_repository_fingerprint", fingerprint)
      :error -> metadata
    end
  end

  defp configured_project_repository_fingerprint(%Issue{project_id: project_id})
       when is_binary(project_id) do
    with {:ok, project} <- Projects.get_project(project_id),
         repo_url when is_binary(repo_url) and repo_url != "" <- project_repository_url(project),
         {:ok, fingerprint} <- Workspace.repository_fingerprint(repo_url) do
      {:ok, fingerprint}
    else
      _reason -> :error
    end
  end

  defp configured_project_repository_fingerprint(_issue), do: :error

  defp project_repository_url(%{repo_url: repo_url})
       when is_binary(repo_url) and repo_url != "",
       do: repo_url

  defp project_repository_url(%{settings: %{"repo_url" => repo_url}})
       when is_binary(repo_url) and repo_url != "",
       do: repo_url

  defp project_repository_url(_project), do: nil

  defp put_runtime_config(config, cwd, env, managed_checkout?) do
    config =
      if managed_checkout? do
        config
        |> Map.drop([:cwd, :workspace_path])
        |> Map.put("cwd", cwd)
        |> Map.put("workspace_path", cwd)
      else
        config
        |> Map.put_new("cwd", cwd)
        |> Map.put_new("workspace_path", cwd)
      end

    Map.update(config, "env", env, fn existing -> Map.merge(existing || %{}, env) end)
  end
end
