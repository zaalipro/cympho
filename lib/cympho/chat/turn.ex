defmodule Cympho.Chat.Turn do
  @moduledoc """
  One private-chat turn for an agent: the gates, the pickup, the read-only
  prompt, one call to a chat-capable runtime, the reply and its cost.

  A turn writes no `heartbeat_runs` row and never touches a task: the reply is
  a chat message, and a `cympho-actions` block in it is removed, never run.
  Only OpenAI-chat, Native (`Cympho.Chat.NativeReply`) and the test Mock
  runtime may answer; every other runtime fails closed with `cannot_chat`.

  `drain/3` runs turns until nothing is pending or a gate holds the batch;
  `Cympho.Chat.Dispatcher` runs it as the agent's one worker.
  """

  require Logger
  import Ecto.Query

  alias Cympho.{
    AdapterSessions,
    Agents,
    Chat,
    Companies,
    CompanyRBAC,
    Finances,
    HeartbeatEngine,
    Orchestrator,
    Repo,
    Runtime,
    RuntimeAdmission,
    Secrets
  }

  alias Cympho.Adapters.{
    Adapter,
    MockAdapter,
    ModelCompatibility,
    NativeAdapter,
    OpenAIChatAdapter
  }

  alias Cympho.Chat.{NativeReply, Prompt, Records}
  alias Cympho.Companies.Company
  alias Cympho.Finances.{Pricing, TokenUsage}
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Secrets.Redaction
  alias Cympho.Users.User

  @chat_adapters [OpenAIChatAdapter, NativeAdapter, MockAdapter]
  @active_runs ~w(pending queued running)
  @timeout_ms 180_000
  @cancel_wait_ms 10_000
  @history_limit 10
  @max_reply 8_000
  @actions_block ~r/```[ \t]*cympho-actions\b.*?(?:```|\z)/is

  @type outcome :: :idle | :held | {:replied, Chat.Message.t()} | {:failed, String.t()}

  @doc """
  Runs turns for the agent until none is pending (`:idle`) or a gate holds
  the batch (`:held`). It stops after a timed-out turn, so the agent's next
  drain starts with a fresh worker.
  """
  @spec drain(String.t(), String.t(), keyword()) :: :idle | :held | {:failed, String.t()}
  def drain(company_id, agent_id, opts \\ []) do
    case run_next(company_id, agent_id, opts) do
      {:failed, "timeout"} = stop -> stop
      {:failed, _reason} -> drain(company_id, agent_id, opts)
      {:replied, _reply} -> drain(company_id, agent_id, opts)
      done -> done
    end
  end

  @doc """
  Answers the agent's next batch (one user's pending messages).

  Options: `runs_enabled?` (default `Chat.runs_enabled?/0`), `admission_server`
  (default `Cympho.RuntimeAdmission`), `timeout_ms` (default 180 000) and
  `chat_adapters` (the runtime modules that may answer).
  """
  @spec run_next(String.t(), String.t(), keyword()) :: outcome()
  def run_next(company_id, agent_id, opts \\ []) do
    case Chat.next_pending(company_id, agent_id) do
      nil ->
        :idle

      {user_id, messages} ->
        take(company_id, agent_id, user_id, Enum.map(messages, & &1.id), opts)
    end
  end

  @doc """
  Records a turn's spend once: nothing is written when a ledger row for the
  turn already exists. A crossed hard stop and a failed write are logged; the
  turn goes on either way.
  """
  @spec settle(String.t(), map()) :: :ok
  def settle(turn_id, %{company_id: company_id, agent_id: _agent_id} = attrs) do
    settled? =
      Repo.exists?(
        from u in TokenUsage,
          where:
            u.company_id == ^company_id and
              fragment("?->>'chat_turn_id' = ?", u.metadata, ^turn_id)
      )

    unless settled?, do: record_usage(turn_id, attrs)
    :ok
  end

  # The provider has answered: a raising ledger write is logged and the reply
  # is still stored (as HeartbeatEngine.record_usage_event/1 does for runs).
  defp record_usage(turn_id, %{company_id: company_id, agent_id: agent_id} = attrs) do
    case Finances.record_token_usage(attrs) do
      {:ok, _usage} ->
        :ok

      {:error, :budget_blocked} ->
        Logger.warning("chat turn crossed a hard-stop budget",
          company_id: company_id,
          agent_id: agent_id
        )

      _error ->
        Logger.error("chat usage not recorded",
          company_id: company_id,
          agent_id: agent_id,
          chat_turn_id: turn_id
        )
    end
  rescue
    error ->
      Logger.error("chat usage write raised",
        company_id: company_id,
        agent_id: agent_id,
        chat_turn_id: turn_id,
        component: "chat_turn",
        error: inspect(error)
      )
  end

  @doc """
  The reply text of an adapter result: `"result"`/`:result` or
  `"output"`/`:output` text, else the text parts of a `"content"` list joined
  by a blank line. Anything else is `:error` (never an `inspect/1` dump).
  """
  @spec reply_text(term()) :: {:ok, String.t()} | :error
  def reply_text(%{"result" => text}) when is_binary(text) and text != "", do: {:ok, text}
  def reply_text(%{result: text}) when is_binary(text) and text != "", do: {:ok, text}
  def reply_text(%{"output" => text}) when is_binary(text) and text != "", do: {:ok, text}
  def reply_text(%{output: text}) when is_binary(text) and text != "", do: {:ok, text}

  def reply_text(%{"content" => parts}) when is_list(parts) do
    case for(%{"type" => "text", "text" => text} when is_binary(text) <- parts, do: text) do
      [] -> :error
      texts -> {:ok, Enum.join(texts, "\n\n")}
    end
  end

  def reply_text(_result), do: :error

  defp take(company_id, agent_id, user_id, ids, opts) do
    case Agents.get_company_agent(company_id, agent_id) do
      {:ok, agent} ->
        company = Repo.get(Company, company_id)
        user = Repo.get(User, user_id)

        case gates(company_id, agent, company, user, opts) do
          {:hold, status, reason} ->
            Chat.set_hold(ids, status, reason)
            :held

          {:fail, reason} ->
            Chat.fail_pending(ids, reason)
            run_next(company_id, agent_id, opts)

          {:go, runtime} ->
            pickup(%{company: company, agent: agent, user: user, runtime: runtime}, ids, opts)
        end

      {:error, _not_found} ->
        Chat.fail_pending(ids, "agent_gone")
        run_next(company_id, agent_id, opts)
    end
  end

  # G1–G5: the first failing gate wins.
  defp gates(company_id, agent, company, user, opts) do
    cond do
      not Keyword.get_lazy(opts, :runs_enabled?, &Chat.runs_enabled?/0) ->
        {:hold, "waiting", "runs_off"}

      not match?(%Company{status: "active"}, company) ->
        {:hold, "waiting", "company_paused"}

      agent.status == :terminated or agent.governance_status == "terminated" ->
        {:fail, "agent_gone"}

      not may_write?(user, company_id) ->
        {:fail, "not_allowed"}

      not Agents.governance_active?(agent) or agent.status in [:paused, :pending_approval] ->
        {:hold, "waiting", "agent_paused"}

      budget_blocked?(company_id, agent) ->
        {:hold, "waiting", "budget_blocked"}

      true ->
        runtime_gates(company_id, agent, opts)
    end
  end

  # G6–G10: resolve the runtime (fail closed), then take a server slot last.
  defp runtime_gates(company_id, agent, opts) do
    chat_adapters = Keyword.get(opts, :chat_adapters, @chat_adapters)
    server = Keyword.get(opts, :admission_server, RuntimeAdmission)

    with {:adapter, {:ok, module, config}} <-
           {:adapter, Runtime.resolve_adapter_config(agent)},
         {:chat, true} <- {:chat, module in chat_adapters},
         {:priced, {:ok, pricing}} <-
           {:priced,
            Finances.check_runtime_priceable(%{company_id: company_id}, agent, module, config)},
         {:busy, false} <- {:busy, busy?(company_id, agent)},
         {:slot, {:ok, token}} <- {:slot, RuntimeAdmission.checkout(module, server)} do
      {:go,
       %{
         module: module,
         adapter: ModelCompatibility.adapter_key(module),
         config: config,
         pricing: pricing,
         token: token,
         server: server
       }}
    else
      {:adapter, _error} -> {:fail, unresolved_reason(agent, chat_adapters)}
      {:chat, false} -> {:fail, "cannot_chat"}
      {:priced, _error} -> {:fail, "unpriceable"}
      {:busy, true} -> {:hold, "queued", "agent_busy"}
      {:slot, _error} -> {:hold, "queued", "slots_full"}
    end
  end

  # A runtime that cannot resolve is a setup problem only when the agent's own
  # runtime (Runtime's default when unset: Claude Code) could chat at all.
  defp unresolved_reason(agent, chat_adapters) do
    selected = ModelCompatibility.adapter_key(agent.adapter || :claude_code)

    if selected in Enum.map(chat_adapters, &ModelCompatibility.adapter_key/1),
      do: "adapter_unavailable",
      else: "cannot_chat"
  end

  defp may_write?(%User{id: user_id}, company_id),
    do: CompanyRBAC.allowed?(Companies.get_role(user_id, company_id), :write)

  defp may_write?(_user, _company_id), do: false

  defp budget_blocked?(company_id, agent) do
    match?(
      {:error, {:budget_blocked, _}},
      Finances.check_runtime_budget(%{company_id: company_id}, agent)
    ) or match?({:error, :budget_exhausted}, HeartbeatEngine.check_budget(agent, nil))
  end

  # A check at pickup, not a reservation: a task run may start while a chat reads.
  defp busy?(company_id, agent) do
    active =
      Repo.aggregate(
        from(r in Run,
          where:
            r.company_id == ^company_id and r.agent_id == ^agent.id and
              r.status in ^@active_runs
        ),
        :count
      )

    active >= max(agent.max_concurrent_jobs || 1, 1)
  end

  defp pickup(ctx, ids, opts) do
    %{company: company, agent: agent, user: user, runtime: runtime} = ctx
    turn_id = Ecto.UUID.generate()

    case Chat.claim(ids, turn_id) do
      [] ->
        RuntimeAdmission.release(runtime.token, runtime.server)
        run_next(company.id, agent.id, opts)

      claimed ->
        digest = Records.digest(company.id, agent)
        history = Chat.history(company.id, agent.id, user.id, @history_limit)
        prompt = Prompt.build(agent, company, user, digest, %{history: history, new: claimed})
        ctx = Map.merge(ctx, %{turn_id: turn_id, digest: digest})
        started = System.monotonic_time(:millisecond)
        timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

        result =
          case invoke(ctx, prompt, timeout_ms) do
            {:ok, sid} -> await(sid, started + timeout_ms)
            :crashed -> :crashed
          end

        duration_ms = System.monotonic_time(:millisecond) - started
        outcome = finish(result, Map.put(ctx, :duration_ms, duration_ms))
        RuntimeAdmission.release(runtime.token, runtime.server)
        outcome
    end
  end

  defp invoke(%{agent: agent, runtime: runtime}, prompt, timeout_ms) do
    claim = {runtime.token, runtime.server, Adapter.execution_class(runtime.module)}
    owner = {agent.company_id, agent.id, runtime.module}

    sid =
      if runtime.module == NativeAdapter do
        NativeReply.run(
          %{company_id: agent.company_id, agent_id: agent.id},
          runtime.config,
          prompt,
          self(),
          runtime_admission_claim: claim,
          runtime_owner: owner
        )
      else
        {config, text} = runtime_prompt(runtime, prompt)

        runtime.module.run(
          %{
            id: "chat",
            company_id: agent.company_id,
            title: "Private chat",
            description: nil,
            work_mode: :ask
          },
          agent.id,
          self(),
          config: config,
          budgeted_prompt: text,
          resume: false,
          max_run_ms: timeout_ms,
          runtime_admission_claim: claim,
          runtime_owner: owner
        )
      end

    {:ok, sid}
  rescue
    _error -> :crashed
  catch
    :exit, _reason -> :crashed
  end

  # OpenAI chat sends config "system_prompt" as its system message (else its
  # own task-runtime prompt), so the chat words go there and the records go in
  # as the user message. Other runtimes get the prompt as one text.
  defp runtime_prompt(%{module: OpenAIChatAdapter, config: config}, prompt),
    do: {Map.put(config, "system_prompt", prompt.system), prompt.user}

  defp runtime_prompt(%{config: config}, prompt), do: {config, Prompt.to_text(prompt)}

  defp await(sid, deadline) do
    receive do
      {:session_started, ^sid} -> await(sid, deadline)
      {:turn_progress, ^sid, _progress} -> await(sid, deadline)
      {:tool_call_completed, ^sid, _call} -> await(sid, deadline)
      {:turn_completed, ^sid, result} -> {:ok, result}
      {:turn_ended_with_error, ^sid, reason} -> {:error, reason, %{}}
      {:turn_ended_with_error, ^sid, reason, usage} -> {:error, reason, usage}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> timed_out(sid)
    end
  end

  # A reply that arrived while the call was cancelled is billed: keep its
  # usage, never its text.
  defp timed_out(sid) do
    _ = AdapterSessions.cancel_and_wait(sid, :chat_timeout, @cancel_wait_ms)

    receive do
      {:turn_completed, ^sid, result} -> {:error, :timeout, result}
      {:turn_ended_with_error, ^sid, _reason, usage} -> {:error, :timeout, usage}
    after
      0 -> {:error, :timeout, %{}}
    end
  end

  # Settle the spend, then the terminal transition (which broadcasts).
  defp finish(:crashed, ctx), do: fail(ctx, "provider_error", :provider_error)

  defp finish({:ok, result}, ctx) do
    {usage, cost, accounting} = charge(ctx, result)

    with {:ok, text} <- reply_text(result),
         text when text != "" <- clean(text, ctx) do
      Chat.complete_turn(ctx.turn_id, %{
        body: text,
        input_tokens: usage.input_tokens,
        output_tokens: usage.output_tokens,
        cost_usd: if(accounting["cost_source"] == "unknown", do: nil, else: cost),
        adapter: ctx.runtime.adapter,
        model: ctx.runtime.config["model"],
        duration_ms: ctx.duration_ms,
        read_refs: ctx.digest.read_refs
      })
      |> case do
        {:ok, reply} -> {:replied, reply}
        {:error, :stale_turn} -> {:failed, "stale_turn"}
        {:error, _changeset} -> fail(ctx, "empty_reply", :empty_reply)
      end
    else
      _empty -> fail(ctx, "empty_reply", :empty_reply)
    end
  end

  defp finish({:error, reason, usage}, ctx) do
    _ = charge(ctx, usage)
    fail(ctx, failure_key(reason), reason)
  end

  defp fail(ctx, key, reason) do
    Logger.warning("chat turn failed",
      company_id: ctx.agent.company_id,
      agent_id: ctx.agent.id,
      reason: reason_kind(reason)
    )

    Chat.fail_turn(ctx.turn_id, key)
    {:failed, key}
  end

  defp charge(ctx, source) do
    %{agent: agent, runtime: %{config: config}} = ctx
    usage = Orchestrator.extract_run_attrs(source)
    {cost, accounting} = Pricing.cost(usage, ctx.runtime.pricing)

    if usage.input_tokens > 0 or usage.output_tokens > 0 or Decimal.positive?(cost) do
      settle(ctx.turn_id, %{
        company_id: agent.company_id,
        agent_id: agent.id,
        provider: config["provider"] || ctx.runtime.adapter,
        model: config["model"] || "unknown",
        input_tokens: usage.input_tokens,
        output_tokens: usage.output_tokens,
        cost_usd: cost,
        metadata: %{
          "invocation_source" => "chat",
          "chat_turn_id" => ctx.turn_id,
          "accounting" => accounting
        }
      })
    end

    {usage, cost, accounting}
  end

  # Every company Secrets-store value counts, whatever its name: a reply may
  # echo one the user pasted.
  defp clean(text, ctx) do
    env =
      ctx.agent.company_id
      |> Secrets.list_active_secret_values()
      |> Enum.with_index(fn value, index -> {"secret_#{index}", value} end)
      |> Map.new()

    secrets =
      Redaction.runtime_secrets(%{
        env: env,
        secret_keys: Map.keys(env),
        adapter_config: ctx.runtime.config
      })

    @actions_block
    |> Regex.replace(text, "")
    |> Redaction.redact(secrets)
    |> String.trim()
    |> String.slice(0, @max_reply)
    |> String.trim()
  end

  defp failure_key(:timeout), do: "timeout"
  defp failure_key({:native_key_missing, _message}), do: "adapter_unavailable"
  defp failure_key(_reason), do: "provider_error"

  defp reason_kind(reason) when is_atom(reason), do: reason
  defp reason_kind(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp reason_kind(_reason), do: :other
end
