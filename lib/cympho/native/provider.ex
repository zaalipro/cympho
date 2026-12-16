defmodule Cympho.Native.Provider do
  @moduledoc """
  Provider names, key names, company-only key lookup and the endpoint host rule
  for the Native agent. API keys come only from active company-scope secrets.
  """

  alias Cympho.Secrets

  @providers ["anthropic", "openai", "openai_compatible", "google"]
  @known_hosts ["api.openai.com", "api.anthropic.com", "cli.llmotions.com", "api.llmotions.com"]
  @recorded_host_keys ["OPENAI_BASE_URL", "DASHSCOPE_BASE_URL", "LLMOTIONS_BASE_URL"]

  @host_message "Native agent sends company API keys only to known provider hosts; save this endpoint as OPENAI_BASE_URL in Settings > Secrets first."

  @spec providers() :: [String.t()]
  def providers, do: @providers

  @spec key_names(String.t() | nil, String.t() | nil, String.t() | nil) :: [String.t()]
  def key_names("anthropic", _endpoint, _model), do: ["ANTHROPIC_API_KEY"]
  def key_names("openai", _endpoint, _model), do: ["OPENAI_API_KEY"]

  def key_names("google", _endpoint, _model),
    do: ["GOOGLE_API_KEY", "GEMINI_API_KEY", "GOOGLE_AI_API_KEY"]

  def key_names("openai_compatible", endpoint, model) do
    endpoint = endpoint |> to_string() |> String.downcase()

    cond do
      String.contains?(endpoint, "llmotions") ->
        ["LLMOTIONS_API_KEY", "OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY"]

      String.contains?(endpoint, "dashscope") or
          model |> to_string() |> String.downcase() |> String.starts_with?("qwen") ->
        ["DASHSCOPE_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]

      true ->
        ["OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]
    end
  end

  def key_names(_provider, _endpoint, _model), do: []

  @spec fetch_company_secret(binary(), String.t()) :: {:ok, String.t()} | :error
  def fetch_company_secret(company_id, key) when is_binary(company_id) and is_binary(key) do
    with {:ok, secret} <- Secrets.get_secret_by_key(company_id, key, scope: "company"),
         {:ok, value} when is_binary(value) <- Secrets.get_secret_value(secret.id),
         true <- String.trim(value) != "" do
      {:ok, value}
    else
      _ -> :error
    end
  rescue
    Ecto.MultipleResultsError -> :error
  end

  def fetch_company_secret(_company_id, _key), do: :error

  @spec endpoint_allowed?(binary(), String.t()) :: boolean()
  def endpoint_allowed?(company_id, endpoint) when is_binary(endpoint) do
    case host(endpoint) do
      nil ->
        false

      host ->
        host in @known_hosts or String.ends_with?(host, ".aliyuncs.com") or
          host in recorded_hosts(company_id)
    end
  end

  def endpoint_allowed?(_company_id, _endpoint), do: false

  @spec put_api_key(map(), binary()) ::
          map() | {:error, {:no_adapter_available, [{:native, String.t()}]}}
  def put_api_key(config, company_id) do
    keys = config_keys(config)

    cond do
      host_refused?(config, company_id) ->
        host_error()

      keys == [] ->
        config

      true ->
        with {:ok, value} <- resolve_from(company_id, keys), do: Map.put(config, "api_key", value)
    end
  end

  @spec resolve_key(binary() | nil, map()) ::
          {:ok, String.t()} | {:error, {:no_adapter_available, [{:native, String.t()}]}}
  def resolve_key(company_id, config) do
    cond do
      not is_binary(company_id) or String.trim(company_id) == "" ->
        missing_key_error(config_keys(config))

      host_refused?(config, company_id) ->
        host_error()

      true ->
        resolve_from(company_id, config_keys(config))
    end
  end

  @spec first_company_key(binary() | nil, map()) :: String.t() | nil
  def first_company_key(company_id, config) when is_binary(company_id) and is_map(config) do
    config
    |> config_keys()
    |> Enum.find(&match?({:ok, _}, fetch_company_secret(company_id, &1)))
  end

  def first_company_key(_company_id, _config), do: nil

  @spec company_key_present?(binary() | nil, map()) :: boolean()
  def company_key_present?(company_id, config), do: first_company_key(company_id, config) != nil

  @spec company_key_set(Cympho.Companies.Company.t() | nil) :: MapSet.t(String.t())
  def company_key_set(%{id: company_id}) when is_binary(company_id) do
    company_id
    |> Secrets.list_secrets(scope: "company")
    |> Enum.map(& &1.key)
    |> Enum.uniq()
    |> Enum.filter(&match?({:ok, _}, fetch_company_secret(company_id, &1)))
    |> MapSet.new()
  end

  def company_key_set(_company), do: MapSet.new()

  # A key the agent names is the only one tried: no fallback to the default names.
  defp config_keys(%{"api_key_secret" => name}) when is_binary(name) and name != "", do: [name]

  defp config_keys(config),
    do: key_names(config["provider"], config["endpoint"], config["model"])

  defp host_refused?(%{"provider" => "openai_compatible", "endpoint" => endpoint}, company_id)
       when is_binary(endpoint) do
    String.starts_with?(endpoint, "https://") and not endpoint_allowed?(company_id, endpoint)
  end

  defp host_refused?(_config, _company_id), do: false

  defp resolve_from(company_id, keys) do
    found =
      if is_binary(company_id) and String.trim(company_id) != "" do
        Enum.find_value(keys, fn key ->
          case fetch_company_secret(company_id, key) do
            {:ok, value} -> {:ok, value}
            :error -> nil
          end
        end)
      end

    found || missing_key_error(keys)
  end

  defp missing_key_error(keys) do
    key = List.first(keys) || "a provider key"
    native_error("Native agent needs a model API key: add #{key} in Settings > Secrets.")
  end

  defp host_error, do: native_error(@host_message)

  defp native_error(message), do: {:error, {:no_adapter_available, [{:native, message}]}}

  defp recorded_hosts(company_id) do
    Enum.flat_map(@recorded_host_keys, fn key ->
      with {:ok, value} <- fetch_company_secret(company_id, key),
           host when is_binary(host) <- host(value) do
        [host]
      else
        _ -> []
      end
    end)
  end

  defp host(endpoint) do
    endpoint
    |> String.trim()
    |> URI.parse()
    |> Map.get(:host)
    |> then(&(&1 && String.downcase(&1)))
  end
end
