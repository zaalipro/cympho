defmodule Cympho.Native.Run do
  @moduledoc "Everything one Native run needs, built once in the worker (never stored in an AgentServer)."

  require Logger

  alias Cympho.Native.{Defaults, Failures, Options, Provider, Usage}
  alias Cympho.Secrets.Redaction

  @fresh_wake_reasons ["issue_commented", "issue_comment_mentioned"]

  defstruct [
    :session_id,
    :recipient,
    :worker,
    :owner,
    :run_id,
    :company_id,
    :agent_id,
    :issue_id,
    :issue,
    :context,
    :workspace,
    :read_only?,
    :provider,
    :model,
    :endpoint,
    :config,
    :options,
    :defaults,
    :api_key,
    :secrets,
    :secret_keys,
    :env,
    :usage,
    :helpers,
    :sandbox?,
    :admission,
    :fresh_wake?,
    :deadline_at,
    :system_prompt
  ]

  @type t :: %__MODULE__{
          session_id: reference(),
          recipient: pid(),
          worker: pid(),
          owner: reference() | nil,
          run_id: String.t() | nil,
          company_id: String.t(),
          agent_id: String.t(),
          issue_id: String.t(),
          issue: map(),
          context: Cympho.RuntimeContext.t(),
          workspace: String.t(),
          read_only?: boolean(),
          provider: String.t(),
          model: String.t(),
          endpoint: String.t() | nil,
          config: map(),
          options: Options.t(),
          defaults: map(),
          api_key: String.t(),
          secrets: [String.t()],
          secret_keys: [String.t()],
          env: map(),
          usage: :counters.counters_ref(),
          helpers: :ets.tid(),
          sandbox?: boolean(),
          admission: GenServer.server(),
          fresh_wake?: boolean(),
          deadline_at: integer(),
          system_prompt: String.t() | nil
        }

  @spec new(reference(), map(), String.t(), pid(), keyword()) :: {:ok, t()} | {:error, term()}
  def new(session_id, issue, agent_id, recipient, opts) do
    context = opts[:runtime_context]
    issue_id = Map.get(issue, :id) || Map.get(issue, "id")

    if valid_context?(context, issue_id, agent_id) do
      build(session_id, issue, agent_id, recipient, opts, context)
    else
      {:error, Failures.no_runtime()}
    end
  end

  defp valid_context?(nil, _issue_id, _agent_id), do: false

  defp valid_context?(context, issue_id, agent_id) do
    context.issue_id == issue_id and context.agent_id == agent_id and
      is_binary(context.company_id) and String.trim(context.company_id) != ""
  end

  defp build(session_id, issue, agent_id, recipient, opts, context) do
    config = Map.delete(context.adapter_config || %{}, "api_key")

    case Provider.resolve_key(context.company_id, config) do
      {:ok, api_key} ->
        company = Cympho.Repo.get(Cympho.Companies.Company, context.company_id)
        defaults = Defaults.effective(company)
        started_at = opts[:started_at] || System.monotonic_time(:millisecond)

        {:ok,
         %__MODULE__{
           session_id: session_id,
           recipient: recipient,
           worker: self(),
           owner: nil,
           run_id: context.run_id,
           company_id: context.company_id,
           agent_id: agent_id,
           issue_id: context.issue_id,
           issue: issue,
           context: context,
           workspace: context.cwd || Cympho.Workspace.workspace_path(context.issue_id),
           read_only?:
             (Map.get(issue, :work_mode) || Map.get(issue, "work_mode")) in [
               :planning,
               :ask,
               "planning",
               "ask"
             ],
           provider: config["provider"],
           model: config["model"],
           endpoint: config["endpoint"],
           config: config,
           options: Options.from_config(config),
           defaults: defaults,
           api_key: api_key,
           secrets:
             [api_key | Redaction.runtime_secrets(context)]
             |> Enum.uniq()
             |> Enum.sort_by(&byte_size/1, :desc),
           secret_keys: context.secret_keys || [],
           env: context.env || %{},
           usage: Usage.new(),
           helpers: :ets.new(:native_helpers, [:set, :public]),
           sandbox?: Cympho.Adapters.LocalSandbox.required?(),
           admission: admission(opts[:runtime_admission_claim]),
           fresh_wake?: fresh_wake?(opts[:wake_context]),
           deadline_at: started_at + defaults.timeout_sec * 1000,
           system_prompt: nil
         }}

      {:error, {:no_adapter_available, [{:native, msg}]}} ->
        {:error, {:native_failure, :unknown, msg}}
    end
  end

  defp admission({_token, server, _class}), do: server
  defp admission({_token, server}), do: server
  defp admission(_none), do: Cympho.RuntimeAdmission

  @spec server_id(t()) :: String.t()
  def server_id(%__MODULE__{company_id: company_id, agent_id: agent_id, issue_id: issue_id}),
    do: "native:#{company_id}:#{agent_id}:#{issue_id}"

  @spec server_fingerprint(t()) :: String.t()
  def server_fingerprint(%__MODULE__{options: options, defaults: defaults} = run) do
    {run.provider, run.model, run.endpoint, options.tools, options.thinking, options.notebook,
     Options.summarize_limit(options, run.config), options.helpers, options.todos, options.resume,
     defaults.keep_recent_messages, defaults.idle_release_sec}
    |> :erlang.term_to_binary()
    |> sha256()
  end

  @spec replay_fingerprint(t()) :: String.t()
  def replay_fingerprint(%__MODULE__{} = run) do
    [run.provider, run.model, run.endpoint || "", run.options.thinking]
    |> Enum.join("|")
    |> sha256()
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @spec timeout_ms(t()) :: pos_integer()
  def timeout_ms(%__MODULE__{defaults: defaults}), do: defaults.timeout_sec * 1000

  @spec remaining_ms(t()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{deadline_at: deadline_at}),
    do: max(deadline_at - System.monotonic_time(:millisecond), 0)

  @spec fresh_wake?(term()) :: boolean()
  def fresh_wake?({reason, _}) when is_binary(reason), do: reason in @fresh_wake_reasons
  def fresh_wake?(_other), do: false

  @spec with_lock(t(), (-> any())) :: any()
  def with_lock(%__MODULE__{} = run, fun),
    do: :global.trans(lock_id(run), fun, [node()])

  @spec try_lock(t()) :: boolean()
  def try_lock(%__MODULE__{} = run), do: :global.set_lock(lock_id(run), [node()], 0)

  @spec unlock(t()) :: :ok
  def unlock(%__MODULE__{} = run) do
    :global.del_lock(lock_id(run), [node()])
    :ok
  end

  defp lock_id(run), do: {{Cympho.Native, run.session_id}, self()}

  @spec bounded_text(binary(), pos_integer(), String.t(), [String.t()], boolean()) :: String.t()
  def bounded_text(raw, cap_bytes, suffix, secrets, raw_cut?) do
    raw =
      if raw_cut? do
        drop = max(1, max_secret_bytes(secrets))
        binary_part(raw, 0, max(byte_size(raw) - drop, 0))
      else
        raw
      end

    text = raw |> String.replace_invalid() |> Redaction.redact_term(secrets)

    cond do
      not raw_cut? and byte_size(text) <= cap_bytes ->
        text

      byte_size(suffix) > cap_bytes ->
        trim_utf8(binary_part(suffix, 0, cap_bytes))

      true ->
        keep = min(byte_size(text), cap_bytes - byte_size(suffix))
        trim_utf8(binary_part(text, 0, keep)) <> suffix
    end
  end

  defp trim_utf8(text) do
    if String.valid?(text), do: text, else: trim_utf8(binary_part(text, 0, byte_size(text) - 1))
  end

  @spec max_secret_bytes([String.t()]) :: non_neg_integer()
  def max_secret_bytes([]), do: 0
  def max_secret_bytes(secrets), do: secrets |> Enum.map(&byte_size/1) |> Enum.max()

  @spec checkout_ok?(t()) :: boolean()
  def checkout_ok?(%__MODULE__{} = run),
    do: Cympho.Workspace.verify_launch_checkout(run.issue, run.context, run.workspace) == :ok

  @spec agents_md(t()) :: String.t() | nil
  def agents_md(%__MODULE__{} = run) do
    with_lock(run, fn ->
      path = Path.join(run.workspace, "AGENTS.md")

      with true <- checkout_ok?(run),
           {:ok, %File.Stat{type: :regular, size: size}} when size <= 100_000 <-
             File.lstat(path),
           {:ok, text} <- File.read(path) do
        text |> String.replace_invalid() |> Redaction.redact_term(run.secrets)
      else
        _ -> nil
      end
    end)
  end

  @spec result(t(), {:ok | :error, String.t()}) :: {:ok | :error, String.t()}
  def result(%__MODULE__{secrets: secrets}, {status, text}),
    do: {status, Redaction.redact_term(text, secrets)}

  @spec debug(t(), String.t()) :: :ok
  def debug(%__MODULE__{} = run, message) do
    if run.defaults.debug_log do
      Logger.debug(Redaction.redact_term(message, run.secrets),
        component: "native_agent",
        company_id: run.company_id,
        agent_id: run.agent_id,
        issue_id: run.issue_id
      )
    end

    :ok
  end
end
