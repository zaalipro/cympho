defmodule Cympho.Native.Server do
  @moduledoc """
  Builds the sagents agent and starts, reuses and releases its per-issue
  AgentSupervisor generation under a run's owner token, reaping any tree it
  started after a revocation.
  """

  alias Cympho.Native.{Broker, Middleware, Models, Options, Run, Sessions}
  alias Cympho.Secrets.Redaction
  alias Sagents.{Agent, AgentServer, AgentSupervisor, State}

  @spec build_agent(Run.t(), String.t() | nil) :: {:ok, Agent.t()} | {:error, term()}
  def build_agent(%Run{} = run, api_key) do
    id = Run.server_id(run)

    models = %{
      helper: Models.build(run, api_key, :helper),
      summary: Models.build(run, api_key, :summary)
    }

    case Agent.new(
           %{
             agent_id: id,
             model: Models.build(run, api_key, :main),
             name: "Native agent",
             middleware: middleware(run, models),
             tool_context: %{native_server_id: id},
             scope: Sessions.scope(run),
             async_tool_timeout: :infinity,
             max_runs: 10,
             max_retry_count: 6,
             max_refusal_count: 6
           },
           replace_default_middleware: true
         ) do
      {:ok, agent} -> {:ok, %{agent | tools: Enum.map(agent.tools, &wrap_helper_tool(&1, id))}}
      error -> error
    end
  end

  @doc false
  @spec wrap_helper_tool(LangChain.Function.t() | LangChain.NativeTool.t(), String.t()) ::
          LangChain.Function.t() | LangChain.NativeTool.t()
  def wrap_helper_tool(%LangChain.Function{name: "task", function: f} = tool, server_id) do
    %{
      tool
      | function: fn args, context ->
          Redaction.redact_term(f.(args, context), helper_secrets(server_id))
        end
    }
  end

  def wrap_helper_tool(tool, _server_id), do: tool

  defp helper_secrets(id) do
    case Broker.run(id) do
      %Run{secrets: s} -> s
      nil -> []
    end
  end

  @spec middleware(Run.t(), %{helper: struct(), summary: struct()}) :: list()
  def middleware(%Run{} = run, models) do
    id = Run.server_id(run)

    [
      {Middleware,
       server_id: id,
       system_prompt: run.system_prompt,
       provider: run.provider,
       tools: run.options.tools,
       notebook: run.options.notebook},
      if(run.options.todos, do: Sagents.Middleware.TodoList),
      if(run.options.helpers > 0,
        do:
          {Sagents.Middleware.SubAgent,
           agent_id: id,
           model: models.helper,
           subagents: [],
           block_middleware: [Sagents.Middleware.TodoList]}
      ),
      {Sagents.Middleware.Summarization,
       model: models.summary,
       max_tokens_before_summary: Options.summarize_limit(run.options, run.config),
       messages_to_keep: run.defaults.keep_recent_messages,
       callbacks: [Middleware.usage_callbacks(id)]},
      Sagents.Middleware.PatchToolCalls
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec child_spec(Run.t(), Agent.t()) :: Supervisor.child_spec()
  def child_spec(%Run{} = run, idle_agent) do
    id = Run.server_id(run)

    persistence =
      if run.options.resume, do: [agent_persistence: Cympho.Native.Sessions], else: []

    start_opts =
      [
        name: AgentSupervisor.get_name(id),
        agent_id: id,
        agent: idle_agent,
        initial_state: State.new!(%{agent_id: id}),
        inactivity_timeout: run.defaults.idle_release_sec * 1000,
        conversation_id: run.issue_id
      ] ++ persistence

    %{
      id: id,
      start: {Sagents.AgentSupervisor, :start_link_sync, [start_opts]},
      restart: :temporary,
      type: :supervisor
    }
  end

  @spec start_run(Run.t(), pid(), reference()) ::
          {:ok, %{id: String.t(), sup: pid(), server: pid()}} | {:error, term()}
  def start_run(%Run{} = run, worker, owner) do
    id = Run.server_id(run)
    owned? = fn -> match?({:ok, %Run{owner: ^owner}}, Broker.active(id)) end

    # The start task registers itself with the Broker so a worker-death cleanup
    # waits for it before releasing the conversation.
    with :ok <- Broker.add_runner(id, owner, self()),
         {:ok, idle} <- build_agent(run, nil),
         {:ok, keyed} <- build_agent(run, run.api_key) do
      case warm(run, id, owner, owned?, keyed) do
        {:ok, gen} -> subscribe(id, gen.sup, worker)
        {:error, :revoked} -> {:error, :revoked}
        :cold -> cold_start(run, id, owner, owned?, idle, keyed, worker)
      end
    end
  end

  defp warm(run, id, owner, owned?, keyed) do
    with true <- run.options.resume and not run.fresh_wake?,
         %{stale?: false} = gen <- Broker.generation(id),
         true <- gen.server_fingerprint == Run.server_fingerprint(run),
         :ok <-
           Broker.put_generation(id, owner, Map.take(gen, [:sup, :server, :server_fingerprint])),
         :ok <- install(id, keyed, owned?) do
      {:ok, gen}
    else
      {:error, :revoked} -> {:error, :revoked}
      _ -> if owned?.(), do: :cold, else: {:error, :revoked}
    end
  end

  defp cold_start(run, id, owner, owned?, idle, keyed, worker) do
    if owned?.() do
      Broker.force_stop(id)

      if run.options.resume and run.fresh_wake?,
        do: Sessions.delete(run.company_id, run.agent_id, run.issue_id)

      cold_child(run, id, owner, owned?, idle, keyed, worker)
    else
      {:error, :revoked}
    end
  end

  defp cold_child(run, id, owner, owned?, idle, keyed, worker) do
    if owned?.() do
      case DynamicSupervisor.start_child(Cympho.Native.AgentSupervisors, child_spec(run, idle)) do
        {:ok, sup} -> started(run, id, owner, owned?, keyed, worker, sup)
        other -> fail(id, other)
      end
    else
      {:error, :revoked}
    end
  end

  defp started(run, id, owner, owned?, keyed, worker, sup) do
    server =
      case AgentServer.fetch_pid(id) do
        {:ok, pid} -> pid
        _ -> server_child(sup)
      end

    generation = %{sup: sup, server: server, server_fingerprint: Run.server_fingerprint(run)}

    case Broker.put_generation(id, owner, generation) do
      :ok ->
        if owned?.() do
          case install(id, keyed, owned?) do
            :ok -> subscribe(id, sup, worker)
            other -> fail(id, other)
          end
        else
          fail(id, {:error, :revoked})
        end

      {:error, :revoked} ->
        ref = Process.monitor(sup)
        Process.exit(sup, :kill)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        end

        {:error, :revoked}
    end
  end

  defp server_child(sup) do
    Enum.find_value(Supervisor.which_children(sup), fn
      {AgentServer, pid, _, _} when is_pid(pid) -> pid
      _ -> nil
    end)
  end

  defp install(id, agent, owned? \\ fn -> true end) do
    with {:ok, exported} <- AgentServer.export_state_if_idle(id),
         true <- owned?.() || {:error, :revoked},
         %{} = data <- exported["state"] || {:error, :no_state},
         {:ok, state} <- State.from_serialized(id, data),
         true <- owned?.() || {:error, :revoked} do
      AgentServer.update_agent_and_state(id, agent, state)
    end
  end

  defp subscribe(id, sup, worker) do
    case AgentServer.subscribe(id, [], worker) do
      {:ok, server_pid, _ref} -> {:ok, %{id: id, sup: sup, server: server_pid}}
      other -> fail(id, other)
    end
  end

  defp fail(id, result) do
    Broker.force_stop(id)

    case result do
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  @spec release_run(Run.t()) :: :ok
  def release_run(%Run{} = run) do
    id = Run.server_id(run)

    with %{stale?: false} <- Broker.generation(id),
         {:ok, idle} <- build_agent(run, nil),
         :ok <- install(id, idle) do
      :ok
    else
      _ -> Broker.force_stop(id)
    end
  end
end
