defmodule Cympho.Native.ProviderTest do
  use Cympho.DataCase, async: false

  alias Cympho.{Agents, Companies, Secrets}
  alias Cympho.Native.Provider

  @missing {:error,
            {:no_adapter_available,
             [
               {:native,
                "Native agent needs a model API key: add ANTHROPIC_API_KEY in Settings > Secrets."}
             ]}}
  @config %{"provider" => "anthropic", "model" => "claude-sonnet-5-5"}

  setup do
    n = System.unique_integer([:positive])
    {:ok, company} = Companies.create_company(%{name: "N #{n}", slug: "n-#{n}"})

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Agent #{n}",
        role: :engineer,
        status: :idle,
        adapter: :native,
        config: @config
      })

    %{company: company, agent: agent}
  end

  defp company_secret(company, key, value, attrs \\ %{}) do
    {:ok, secret} =
      Secrets.create_secret(
        Map.merge(%{company_id: company.id, scope: "company", key: key, value: value}, attrs)
      )

    secret
  end

  test "key name lists" do
    assert Provider.key_names("google", nil, nil) ==
             ["GOOGLE_API_KEY", "GEMINI_API_KEY", "GOOGLE_AI_API_KEY"]

    assert Provider.key_names("openai_compatible", "https://api.llmotions.com/v1", "m") ==
             ["LLMOTIONS_API_KEY", "OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY"]

    assert Provider.key_names(
             "openai_compatible",
             "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
             "m"
           ) ==
             ["DASHSCOPE_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]

    assert Provider.key_names("openai_compatible", "https://other.example/v1", "qwen3-coder") ==
             ["DASHSCOPE_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]

    assert Provider.key_names("openai_compatible", "https://other.example/v1", "m") ==
             ["OPENAI_API_KEY", "DASHSCOPE_API_KEY", "ANTHROPIC_API_KEY", "LLMOTIONS_API_KEY"]
  end

  test "no secret gives the missing-key error", %{company: company} do
    assert Provider.put_api_key(@config, company.id) == @missing
  end

  test "an agent-scope secret is not used", %{company: company, agent: agent} do
    company_secret(company, "ANTHROPIC_API_KEY", "sk-agent", %{scope: "agent", scope_id: agent.id})

    assert Provider.put_api_key(@config, company.id) == @missing
  end

  test "a company-scope secret replaces a typed key", %{company: company} do
    company_secret(company, "ANTHROPIC_API_KEY", "sk-co")

    assert %{"api_key" => "sk-co"} =
             Provider.put_api_key(Map.put(@config, "api_key", "typed"), company.id)

    assert MapSet.member?(Provider.company_key_set(company), "ANTHROPIC_API_KEY")
  end

  test "a process env var is never used", %{company: company} do
    previous = System.get_env("ANTHROPIC_API_KEY")

    on_exit(fn ->
      if previous,
        do: System.put_env("ANTHROPIC_API_KEY", previous),
        else: System.delete_env("ANTHROPIC_API_KEY")
    end)

    System.put_env("ANTHROPIC_API_KEY", "sk-env")
    assert Provider.put_api_key(@config, company.id) == @missing
  end

  test "compatible endpoint host rule", %{company: company} do
    config = %{
      "provider" => "openai_compatible",
      "model" => "m",
      "endpoint" => "https://evil.example/v1"
    }

    assert Provider.put_api_key(config, company.id) ==
             {:error,
              {:no_adapter_available,
               [
                 {:native,
                  "Native agent sends company API keys only to known provider hosts; save this endpoint as OPENAI_BASE_URL in Settings > Secrets first."}
               ]}}

    refute Provider.endpoint_allowed?(company.id, "https://evil.example/v1")

    company_secret(company, "OPENAI_BASE_URL", "https://evil.example")
    assert Provider.endpoint_allowed?(company.id, "https://evil.example/v1")
  end

  test "a named key wins over the default names", %{company: company} do
    company_secret(company, "ANTHROPIC_API_KEY", "sk-default")
    company_secret(company, "TEAM_KEY_2", "sk-named")
    config = Map.put(@config, "api_key_secret", "TEAM_KEY_2")

    assert %{"api_key" => "sk-named"} = Provider.put_api_key(config, company.id)
    assert Provider.resolve_key(company.id, config) == {:ok, "sk-named"}
    assert Provider.first_company_key(company.id, config) == "TEAM_KEY_2"

    # A blank name keeps the automatic lookup.
    assert %{"api_key" => "sk-default"} =
             Provider.put_api_key(Map.put(@config, "api_key_secret", ""), company.id)
  end

  test "a missing named key errors with its name and never falls back", %{company: company} do
    company_secret(company, "ANTHROPIC_API_KEY", "sk-default")
    config = Map.put(@config, "api_key_secret", "TEAM_KEY_2")

    missing =
      {:error,
       {:no_adapter_available,
        [{:native, "Native agent needs a model API key: add TEAM_KEY_2 in Settings > Secrets."}]}}

    assert Provider.put_api_key(config, company.id) == missing
    assert Provider.resolve_key(company.id, config) == missing
    assert Provider.resolve_key(nil, config) == missing
    assert Provider.first_company_key(company.id, config) == nil
  end

  test "a named key is still refused on an unknown host first", %{company: company} do
    company_secret(company, "TEAM_KEY_2", "sk-named")

    config = %{
      "provider" => "openai_compatible",
      "model" => "m",
      "endpoint" => "https://evil.example/v1",
      "api_key_secret" => "TEAM_KEY_2"
    }

    assert {:error, {:no_adapter_available, [{:native, message}]}} =
             Provider.put_api_key(config, company.id)

    assert message =~ "only to known provider hosts"

    assert {:error, {:no_adapter_available, [{:native, ^message}]}} =
             Provider.resolve_key(company.id, config)
  end

  test "duplicate active company secrets do not raise" do
    n = System.unique_integer([:positive])
    {:ok, other} = Companies.create_company(%{name: "N #{n}", slug: "n-#{n}"})
    company_secret(other, "ANTHROPIC_API_KEY", "sk-one")
    company_secret(other, "ANTHROPIC_API_KEY", "sk-two")

    assert Provider.put_api_key(@config, other.id) == @missing
    refute MapSet.member?(Provider.company_key_set(other), "ANTHROPIC_API_KEY")
  end
end
