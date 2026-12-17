defmodule Cympho.Chat.NativeReply do
  @moduledoc """
  A private-chat reply for a `native` agent: one LangChain call with the
  agent's model and thinking setting, no tools, no workspace and no Broker run.

  It speaks the adapter message protocol: `{:session_started, sid}`, then one
  `{:turn_completed, sid, %{"result" => text, "usage" => usage}}` or
  `{:turn_ended_with_error, sid, reason}` (4-tuple with `%{"usage" => usage}`
  when a cancelled call had already been answered). The call runs inside
  `Cympho.AdapterSessions.run_cancellable/2`, so `cancel_and_wait/3` stops it.
  """

  require Logger

  alias Cympho.{AdapterSessions, Repo}
  alias Cympho.Companies.Company
  alias Cympho.Native.{Defaults, Models, Options, Provider, Run, Usage}
  alias Cympho.Secrets.Redaction
  alias LangChain.Chains.LLMChain
  alias LangChain.{LangChainError, Message, TokenUsage}
  alias LangChain.Message.ContentPart

  @spec run(
          %{company_id: String.t(), agent_id: String.t()},
          map(),
          %{system: String.t(), user: String.t()},
          pid(),
          keyword()
        ) :: reference()
  # The prompt is matched here, in the caller, so a wrong shape fails before
  # the key is resolved and can never show up in a crash report.
  def run(
        %{company_id: cid, agent_id: aid},
        adapter_config,
        %{system: system, user: user} = prompt,
        recipient,
        opts \\ []
      )
      when is_map(adapter_config) and is_binary(system) and is_binary(user) and
             is_pid(recipient) do
    session_id = make_ref()

    _worker =
      AdapterSessions.spawn_registered(session_id, opts, fn ->
        try do
          reply(session_id, cid, aid, adapter_config, prompt, recipient)
        after
          AdapterSessions.unregister(session_id)
        end
      end)

    session_id
  end

  defp reply(sid, cid, aid, adapter_config, prompt, recipient) do
    send(recipient, {:session_started, sid})
    config = Map.delete(adapter_config, "api_key")

    case Provider.resolve_key(cid, config) do
      {:ok, key} ->
        run = %Run{
          company_id: cid,
          agent_id: aid,
          issue_id: "chat",
          provider: config["provider"],
          model: config["model"],
          endpoint: config["endpoint"],
          config: config,
          options: Options.from_config(config),
          defaults: Defaults.effective(Repo.get(Company, cid))
        }

        secrets =
          [
            key
            | Redaction.runtime_secrets(%{
                env: %{},
                secret_keys: [],
                adapter_config: adapter_config
              })
          ]
          |> Enum.uniq()
          |> Enum.sort_by(&byte_size/1, :desc)

        result = AdapterSessions.run_cancellable(sid, fn -> call(run, key, prompt, secrets) end)
        send(recipient, terminal(sid, result))

      {:error, {:no_adapter_available, [{:native, msg}]}} ->
        send(recipient, {:turn_ended_with_error, sid, {:native_key_missing, msg}})
    end
  end

  defp call(%Run{} = run, key, prompt, secrets) do
    %{llm: Models.build(run, key, :main)}
    |> LLMChain.new!()
    |> LLMChain.add_messages([Message.new_system!(prompt.system), Message.new_user!(prompt.user)])
    |> LLMChain.run()
    |> case do
      {:ok, %LLMChain{last_message: %Message{} = msg}} ->
        usage = Usage.new()
        Usage.add(usage, run.provider, TokenUsage.get(msg))
        text = ContentPart.content_to_string(msg.content) || ""

        {:ok, %{"result" => Redaction.redact(text, secrets), "usage" => Usage.to_map(usage)}}

      other ->
        Logger.warning("native chat call failed",
          component: "native_chat",
          company_id: run.company_id,
          agent_id: run.agent_id,
          reason: error_type(other)
        )

        {:error, :native_error}
    end
  end

  defp error_type({:error, _chain, %LangChainError{type: type}}), do: type
  defp error_type(_other), do: nil

  defp terminal(sid, {:ok, result}), do: {:turn_completed, sid, result}

  # A request answered before the cancel was handled was billed: keep its usage.
  defp terminal(sid, {:error, {:cancelled, _} = reason, {:ok, result}}),
    do: {:turn_ended_with_error, sid, reason, Map.take(result, ["usage"])}

  defp terminal(sid, {:error, {:cancelled, _} = reason, _failure}),
    do: {:turn_ended_with_error, sid, reason}

  defp terminal(sid, {:error, {:cancelled, _} = reason}),
    do: {:turn_ended_with_error, sid, reason}

  defp terminal(sid, _error), do: {:turn_ended_with_error, sid, :native_error}
end
