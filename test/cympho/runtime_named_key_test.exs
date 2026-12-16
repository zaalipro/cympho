defmodule Cympho.RuntimeNamedKeyTest do
  # An agent that names its key (`config["api_key_secret"]`) runs with that
  # company secret only: Claude Code gets it as ANTHROPIC_API_KEY, Codex as
  # OPENAI_API_KEY (then `config["api_key"]`), OpenAI Chat as its Bearer key.
  # A missing one refuses the run; backup runs look up their own keys.
  use Cympho.DataCase, async: false

  alias Cympho.Adapters.ClaudeCodeAdapter
  alias Cympho.{Agents, Companies, Issues, Runtime, RuntimeProfiles, Secrets}

  @moduletag :capture_log

  @named "sk-named-test-value"
  @default "sk-default-test-value"

  test "Claude Code gets the named key as ANTHROPIC_API_KEY, over the default name" do
    %{company: company, agent: agent, issue: issue} =
      fixture(%{adapter: :claude_code, config: %{"api_key_secret" => "TEAM_ANTHROPIC_KEY"}})

    company_secret(company, "ANTHROPIC_API_KEY", @default)
    company_secret(company, "TEAM_ANTHROPIC_KEY", @named)

    assert {:ok, context} = Runtime.preflight(issue, agent, [])
    assert context.env["ANTHROPIC_API_KEY"] == @named
    assert context.adapter_config["env"]["ANTHROPIC_API_KEY"] == @named
    assert "TEAM_ANTHROPIC_KEY" in context.secret_keys
  end

  test "Codex gets the named key as its config api_key" do
    # Stub codex and bubblewrap so the adapter resolves on any host.
    Cympho.CodexPreflightFixture.setup!()

    %{company: company, agent: agent} =
      fixture(%{
        adapter: :codex,
        config: %{"model" => "gpt-5.4", "api_key_secret" => "TEAM_OPENAI_KEY"}
      })

    company_secret(company, "OPENAI_API_KEY", @default)
    company_secret(company, "TEAM_OPENAI_KEY", @named)

    assert {:ok, _module, config} = Runtime.resolve_adapter_config(agent, validate_config?: false)
    assert config["api_key"] == @named
  end

  test "OpenAI Chat sends the named key on an approved host" do
    %{company: company, agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://api.openai.com/v1",
          "model" => "gpt-5.4-mini",
          "api_key_secret" => "TEAM_CHAT_KEY"
        }
      })

    company_secret(company, "OPENAI_API_KEY", @default)
    company_secret(company, "TEAM_CHAT_KEY", @named)

    assert {:ok, _module, config} = Runtime.resolve_adapter_config(agent, validate_config?: false)
    assert config["api_key"] == @named
  end

  test "OpenAI Chat never sends the named key to an unapproved host" do
    %{company: company, agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://private-gateway.example.net/v1",
          "model" => "m",
          "api_key_secret" => "TEAM_CHAT_KEY"
        }
      })

    company_secret(company, "TEAM_CHAT_KEY", @named)

    assert {:error, :missing_api_key} =
             Runtime.resolve_adapter_config(agent, validate_config?: false)
  end

  test "a stored config api_key never beats the named key" do
    Cympho.CodexPreflightFixture.setup!()

    for {adapter, config} <- [
          {:claude_code, %{}},
          {:codex, %{"model" => "gpt-5.4"}},
          {:openai_chat, %{"endpoint" => "https://api.openai.com/v1", "model" => "m"}}
        ] do
      config = Map.merge(config, %{"api_key" => "sk-stored", "api_key_secret" => "TEAM_KEY"})
      %{company: company, agent: agent} = fixture(%{adapter: adapter, config: config})
      company_secret(company, "TEAM_KEY", @named)

      assert {:ok, _module, %{"api_key" => @named}} =
               Runtime.resolve_adapter_config(agent, validate_config?: false)
    end

    # Off the approved hosts OpenAI Chat sends neither key.
    %{company: company, agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://private-gateway.example.net/v1",
          "model" => "m",
          "api_key" => "sk-stored",
          "api_key_secret" => "TEAM_KEY"
        }
      })

    company_secret(company, "TEAM_KEY", @named)

    assert {:error, :missing_api_key} =
             Runtime.resolve_adapter_config(agent, validate_config?: false)
  end

  test "a missing or blank named key refuses the run, with no fallback" do
    for {adapter, config} <- [
          {:claude_code, %{}},
          {:codex, %{"model" => "gpt-5.4"}},
          {:openai_chat, %{"endpoint" => "https://api.openai.com/v1", "model" => "m"}}
        ] do
      # An env row of the name does not count: the named value comes from Secrets only.
      %{company: company, agent: agent} =
        fixture(%{
          adapter: adapter,
          config: Map.put(config, "api_key_secret", "MISSING_KEY"),
          runtime_config: %{"env" => %{"MISSING_KEY" => "sk-env-row"}}
        })

      company_secret(company, "ANTHROPIC_API_KEY", @default)
      company_secret(company, "OPENAI_API_KEY", @default)

      refusal =
        {:error,
         {:no_adapter_available, [{adapter, "MISSING_KEY is not in Settings > Secrets."}]}}

      assert Runtime.resolve_adapter_config(agent, validate_config?: false) == refusal

      company_secret(company, "MISSING_KEY", "   ")
      assert Runtime.resolve_adapter_config(agent, validate_config?: false) == refusal
    end
  end

  test "a backup run ignores the main runtime's named key" do
    %{company: company, agent: agent, issue: issue} =
      fixture(%{
        adapter: :claude_code,
        config: %{"api_key_secret" => "MISSING_KEY"},
        runtime_config: %{"backup" => %{"adapter" => "claude_code", "command" => "cm"}}
      })

    company_secret(company, "ANTHROPIC_API_KEY", @default)
    backup = RuntimeProfiles.backup_profile(agent)

    assert Runtime.preflight(issue, agent, []) ==
             {:error,
              {:no_adapter_available,
               [{:claude_code, "MISSING_KEY is not in Settings > Secrets."}]}}

    assert {:ok, context} = Runtime.preflight(issue, agent, backup_opts(:claude_code, backup))
    assert context.env["ANTHROPIC_API_KEY"] == @default
    refute Map.has_key?(context.adapter_config, "api_key_secret")

    assert {:ok, ClaudeCodeAdapter, _config} =
             Runtime.resolve_adapter_config(agent, backup_opts(:claude_code, backup))
  end

  test "a Native agent's named key is looked up by Native, not refused by the env step" do
    %{company: company, agent: agent} =
      fixture(%{
        adapter: :native,
        config: %{
          "provider" => "anthropic",
          "model" => "claude-sonnet-5-5",
          "api_key_secret" => "TEAM_NATIVE_KEY"
        }
      })

    company_secret(company, "ANTHROPIC_API_KEY", @default)

    assert {:error,
            {:no_adapter_available,
             [
               {:native,
                "Native agent needs a model API key: add TEAM_NATIVE_KEY in Settings > Secrets."}
             ]}} = Runtime.resolve_adapter_config(agent, validate_config?: false)

    company_secret(company, "TEAM_NATIVE_KEY", @named)

    assert {:ok, _module, %{"api_key" => @named}} =
             Runtime.resolve_adapter_config(agent, validate_config?: false)
  end

  # The options `Orchestrator.prepare_runtime/2` passes for a backup run.
  defp backup_opts(adapter, backup) do
    [
      adapter: adapter,
      adapter_config: backup.config,
      runtime_profile_id: backup.id,
      runtime_env: backup.runtime_config["env"]
    ]
  end

  defp company_secret(company, key, value) do
    {:ok, _secret} =
      Secrets.create_secret(%{company_id: company.id, scope: "company", key: key, value: value})
  end

  defp fixture(agent_attrs) do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Named Key #{unique}", slug: "named-key-#{unique}"})

    {:ok, agent} =
      Agents.create_agent(
        Map.merge(
          %{
            company_id: company.id,
            name: "Named Key Agent #{unique}",
            role: :engineer,
            status: :idle
          },
          agent_attrs
        )
      )

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Named key issue #{unique}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    {:ok, issue} = Issues.checkout_issue(issue, agent)
    on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(issue.id)) end)
    %{company: company, agent: agent, issue: issue}
  end
end
