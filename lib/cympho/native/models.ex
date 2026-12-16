defmodule Cympho.Native.Models do
  @moduledoc """
  Builds the LangChain chat model for a Native run, with thinking, caching,
  retries and search tools.
  """

  alias LangChain.ChatModels.{
    ChatAnthropic,
    ChatGoogleAI,
    ChatOpenAICompatible,
    ChatOpenAIResponses
  }

  alias LangChain.NativeTool
  alias Cympho.Native.{Broker, Run}

  @retry_statuses [408, 429, 500, 502, 503, 504, 529]
  @retry_transport [:timeout, :econnrefused, :closed]

  @spec build(Run.t(), String.t() | nil, :main | :helper | :summary) :: struct()
  def build(%Run{} = run, api_key, role \\ :main) do
    req = retry_opts(run.defaults.provider_retries, {Run.server_id(run), role})

    case run.provider do
      "anthropic" ->
        ChatAnthropic.new!(
          Map.merge(
            %{
              model: run.model,
              api_key: api_key,
              max_tokens: 32_000,
              receive_timeout: 600_000,
              stream: false,
              retry_count: 0,
              cache_control: %{"type" => "ephemeral"},
              req_opts: req
            },
            anthropic_thinking(run.model, run.options.thinking)
          )
        )

      "openai" ->
        ChatOpenAIResponses.new!(
          Map.merge(
            %{
              model: run.model,
              api_key: api_key,
              max_output_tokens: 32_000,
              receive_timeout: 600_000,
              stream: false,
              retry_count: 0,
              include: ["reasoning.encrypted_content"],
              prompt_cache_key: Run.server_id(run),
              req_config: Map.new(req)
            },
            openai_reasoning(run.options.thinking)
          )
        )

      "openai_compatible" ->
        ChatOpenAICompatible.new!(%{
          endpoint: run.endpoint,
          model: run.model,
          api_key: api_key,
          receive_timeout: 600_000,
          stream: false,
          retry_count: 0,
          req_config: Map.new(req),
          reasoning_effort: level(run.options.thinking)
        })

      "google" ->
        ChatGoogleAI.new!(%{
          model: run.model,
          api_key: api_key,
          receive_timeout: 600_000,
          stream: false,
          req_config: Map.new(req),
          thinking_config: google_thinking(run.options.thinking)
        })
    end
  end

  @spec anthropic_thinking(String.t(), String.t()) :: %{
          optional(:thinking) => map(),
          optional(:output_config) => map()
        }
  def anthropic_thinking(_model, thinking) when thinking in ["low", "medium", "high"],
    do: %{thinking: %{"type" => "adaptive"}, output_config: %{"effort" => thinking}}

  def anthropic_thinking("claude-opus-5-5", "off"),
    do: %{thinking: %{"type" => "adaptive"}, output_config: %{"effort" => "low"}}

  def anthropic_thinking("claude-sonnet-5-5", "off"),
    do: %{thinking: %{"type" => "between_tools"}, output_config: %{"effort" => "low"}}

  def anthropic_thinking(_model, "off"), do: %{thinking: %{"type" => "disabled"}}
  def anthropic_thinking(_model, "auto"), do: %{}

  @spec openai_reasoning(String.t()) :: %{optional(:reasoning) => map()}
  def openai_reasoning("off"), do: %{}
  def openai_reasoning("auto"), do: %{}
  def openai_reasoning("low"), do: %{reasoning: %{effort: :low}}
  def openai_reasoning("medium"), do: %{reasoning: %{effort: :medium}}
  def openai_reasoning("high"), do: %{reasoning: %{effort: :high}}

  defp level(thinking) when thinking in ["low", "medium", "high"], do: thinking
  defp level(_thinking), do: nil

  defp google_thinking(thinking) do
    if level = level(thinking), do: %{"thinkingLevel" => level}
  end

  @spec off_note(String.t(), String.t()) :: String.t() | nil
  def off_note("anthropic", model) when model in ["claude-opus-5-5", "claude-sonnet-5-5"],
    do: "This model cannot turn thinking off; Off uses its lowest setting."

  def off_note(_provider, _model), do: nil

  @spec retry_opts(non_neg_integer(), {String.t(), :main | :helper | :summary}) :: keyword()
  def retry_opts(n, key) do
    [
      retry: fn req, resp -> retry?(key, req, resp) end,
      retry_delay: &retry_delay/1,
      max_retries: n,
      retry_log_level: false,
      redirect: false
    ] ++ Application.get_env(:cympho, :native_req_options, [])
  end

  defp retry?({server_id, _role} = key, _req, %Req.Response{status: s}) do
    Broker.record_provider_response(key, {:status, s})
    s in @retry_statuses and deadline_open?(server_id)
  end

  defp retry?({server_id, _role} = key, _req, %Req.TransportError{reason: r}) do
    Broker.record_provider_response(key, {:transport, r})
    r in @retry_transport and deadline_open?(server_id)
  end

  defp retry?(_key, _req, _other), do: false

  defp deadline_open?(server_id) do
    case Broker.active(server_id) do
      {:ok, run} -> Run.remaining_ms(run) > 0
      _ -> false
    end
  end

  @doc false
  @spec retry_delay(non_neg_integer()) :: pos_integer()
  def retry_delay(n), do: min(1000 * Integer.pow(2, n), 60_000)

  @spec search_tools(String.t()) :: [NativeTool.t()]
  def search_tools("openai"),
    do: [NativeTool.new!(%{name: "web_search_preview", configuration: %{}})]

  def search_tools("google"), do: [NativeTool.new!(%{name: "google_search", configuration: %{}})]
  def search_tools(_provider), do: []
end
