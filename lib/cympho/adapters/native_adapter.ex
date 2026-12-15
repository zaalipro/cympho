defmodule Cympho.Adapters.NativeAdapter do
  @moduledoc """
  Native agent adapter: runs a sagents agent loop inside Cympho.

  `run/4` spawns a registered worker exactly like `OpenAIChatAdapter`; the
  worker is `Cympho.Native.Loop`.
  """

  @behaviour Cympho.Adapters.Adapter

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Native.{Defaults, Loop, Options, Provider}

  @model_message "Native agent needs a model, and an endpoint for OpenAI-compatible, in How it runs."
  @https_message "Native agent requires an HTTPS endpoint."
  @bubblewrap_message "Native agent needs bubblewrap when Commands are enabled. Install bubblewrap or disable Commands."

  @impl true
  def run(issue, agent_id, recipient_pid, opts) when is_pid(recipient_pid) do
    session_id = make_ref()

    _worker =
      Cympho.AdapterSessions.spawn_registered(session_id, opts, fn ->
        try do
          Loop.run(session_id, issue, agent_id, recipient_pid, opts)
        after
          Cympho.AdapterSessions.unregister(session_id)
        end
      end)

    session_id
  end

  @impl true
  def health_check(_config) do
    %{
      status: :healthy,
      message: "Native agent runs inside Cympho.",
      checked_at: DateTime.utc_now()
    }
  end

  @impl true
  def config_schema, do: Defaults.schema()

  @impl true
  def name, do: "Native agent"

  @impl true
  def available?, do: true

  @impl true
  def available?(config), do: availability(config) == :ok

  @impl true
  def unavailable_reason(config) do
    case availability(config) do
      :ok -> "Native agent is available."
      message -> message
    end
  end

  @impl true
  def type, do: :native

  @impl true
  def execution_class, do: :gateway

  @impl true
  def validate_config(config) do
    provider = config["provider"]
    model = config["model"]
    endpoint = config["endpoint"]

    cond do
      provider not in Provider.providers() ->
        {:error,
         "Native agent supports anthropic, openai, openai_compatible, and google providers; this runtime has #{provider_label(provider)}."}

      not is_binary(model) or blank?(model) or
          (provider == "openai_compatible" and blank?(endpoint)) ->
        {:error, @model_message}

      provider == "openai_compatible" and
          not (is_binary(endpoint) and String.starts_with?(endpoint, "https://")) ->
        {:error, @https_message}

      true ->
        Options.validate(config["native"])
    end
  end

  @impl true
  def usage_reporting(_config), do: :tokens

  defp availability(config) do
    case validate_config(config) do
      {:error, message} ->
        message

      :ok ->
        if "commands" in Options.from_config(config).tools and
             LocalSandbox.missing_prerequisite() != nil,
           do: @bubblewrap_message,
           else: :ok
    end
  end

  defp provider_label(provider) do
    cond do
      is_binary(provider) and not blank?(provider) -> provider
      is_atom(provider) and not is_nil(provider) -> Atom.to_string(provider)
      true -> "none"
    end
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false
end
