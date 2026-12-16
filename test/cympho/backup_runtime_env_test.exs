defmodule Cympho.BackupRuntimeEnvTest do
  # A typed backup runtime (`runtime_config["backup"]`) runs with its own
  # model and key: its env beats the agent's rows, the main agent's stored
  # `config.api_key` never reaches it, and a Claude Code backup's env model is
  # checked against its command.
  use Cympho.DataCase, async: false

  alias Cympho.Adapters.ClaudeCodeAdapter
  alias Cympho.{Agents, Companies, Issues, Runtime, RuntimeProfiles}

  @moduletag :capture_log

  @sentinel "sentinel-main-key"

  test "a Claude Code backup's model beats the agent's ANTHROPIC_MODEL; the primary keeps it" do
    %{agent: agent, issue: issue} =
      fixture(%{
        adapter: :claude_code,
        runtime_config: %{
          "env" => %{
            "ANTHROPIC_MODEL" => "claude-sonnet-main",
            "ANTHROPIC_API_KEY" => "test-anthropic-key"
          },
          "backup" => %{"adapter" => "claude_code", "model" => "claude-haiku-backup"}
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, context} = Runtime.preflight(issue, agent, backup_opts(:claude_code, backup))
    assert context.env["ANTHROPIC_MODEL"] == "claude-haiku-backup"
    assert context.adapter_config["env"]["ANTHROPIC_MODEL"] == "claude-haiku-backup"

    assert {:ok, primary} = Runtime.preflight(issue, agent, [])
    assert primary.env["ANTHROPIC_MODEL"] == "claude-sonnet-main"
  end

  test "an OpenAI Chat backup on an unapproved host never carries the main agent's key" do
    %{agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://main-gateway.example.com/v1",
          "model" => "main-model",
          "api_key" => @sentinel
        },
        runtime_config: %{
          "backup" => %{
            "adapter" => "openai_chat",
            "endpoint" => "https://backup-gateway.example.net/v1",
            "model" => "qwen3.6-flash"
          }
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:error, :missing_api_key} =
             Runtime.resolve_adapter_config(agent, backup_opts(:openai_chat, backup))

    # The same route as a plain override (not the backup) still takes the
    # stored key, as before.
    assert {:ok, _module, %{"api_key" => @sentinel}} =
             Runtime.resolve_adapter_config(agent,
               adapter: :openai_chat,
               adapter_config: backup.config,
               validate_config?: false
             )
  end

  test "an OpenAI Chat backup on an approved host uses its own key, not the main agent's" do
    %{agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://main-gateway.example.com/v1",
          "model" => "main-model",
          "api_key" => @sentinel
        },
        runtime_config: %{
          "env" => %{"OPENAI_API_KEY" => "company-openai-key"},
          "backup" => %{
            "adapter" => "openai_chat",
            "endpoint" => "https://api.openai.com/v1",
            "model" => "gpt-5.4-mini"
          }
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, _module, config} =
             Runtime.resolve_adapter_config(
               agent,
               backup_opts(:openai_chat, backup) ++ [validate_config?: false]
             )

    assert config["api_key"] == "company-openai-key"
    assert config["endpoint"] == "https://api.openai.com/v1"
  end

  test "the main agent's reasoning effort never reaches the backup; the primary keeps it" do
    %{agent: agent} =
      fixture(%{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://api.openai.com/v1",
          "model" => "main-model",
          "reasoning_effort" => "high"
        },
        runtime_config: %{
          "env" => %{"OPENAI_API_KEY" => "company-openai-key"},
          "backup" => %{
            "adapter" => "openai_chat",
            "endpoint" => "https://api.openai.com/v1",
            "model" => "gpt-5.4-mini"
          }
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, _module, config} =
             Runtime.resolve_adapter_config(
               agent,
               backup_opts(:openai_chat, backup) ++ [validate_config?: false]
             )

    assert config["reasoning_effort"] == nil

    assert {:ok, _module, %{"reasoning_effort" => "high"}} =
             Runtime.resolve_adapter_config(agent, validate_config?: false)
  end

  test "a default-command Claude Code backup refuses an OpenAI env model; a wrapper passes" do
    runtime_config = %{
      "env" => %{"ANTHROPIC_API_KEY" => "test-anthropic-key"},
      "backup" => %{"adapter" => "claude_code", "model" => "gpt-5"}
    }

    %{agent: agent} = fixture(%{adapter: :claude_code, runtime_config: runtime_config})
    backup = RuntimeProfiles.backup_profile(agent)

    assert {:error, {:adapter_model_mismatch, message}} =
             Runtime.resolve_adapter_config(agent, backup_opts(:claude_code, backup))

    assert message =~ "gpt-5"

    {:ok, agent} =
      Agents.update_agent(agent, %{
        runtime_config: put_in(runtime_config, ["backup", "command"], "cz")
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, ClaudeCodeAdapter, %{"command" => "cz"}} =
             Runtime.resolve_adapter_config(agent, backup_opts(:claude_code, backup))

    # Primary runs are unchanged: their env model is not checked here.
    {:ok, agent} =
      Agents.update_agent(agent, %{
        runtime_config: %{
          "env" => %{"ANTHROPIC_API_KEY" => "test-anthropic-key", "ANTHROPIC_MODEL" => "gpt-5"}
        }
      })

    assert {:ok, ClaudeCodeAdapter, _config} = Runtime.resolve_adapter_config(agent)
  end

  test "a blank-command Claude Code backup is checked against the server's wrapper" do
    previous = Application.get_env(:cympho, :claude_code_command)
    Application.put_env(:cympho, :claude_code_command, "cz")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:cympho, :claude_code_command, previous),
        else: Application.delete_env(:cympho, :claude_code_command)
    end)

    %{agent: agent} =
      fixture(%{
        adapter: :claude_code,
        runtime_config: %{
          "env" => %{"ANTHROPIC_API_KEY" => "test-anthropic-key"},
          "backup" => %{"adapter" => "claude_code", "model" => "gpt-5"}
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, ClaudeCodeAdapter, _config} =
             Runtime.resolve_adapter_config(agent, backup_opts(:claude_code, backup))
  end

  test "the main agent's Claude Code routing env never reaches the backup" do
    %{agent: agent, issue: issue} =
      fixture(%{
        adapter: :claude_code,
        runtime_config: %{
          "env" => %{
            "ANTHROPIC_MODEL" => "claude-sonnet-main",
            "ANTHROPIC_BASE_URL" => "https://main.example",
            "ANTHROPIC_API_KEY" => "test-anthropic-key",
            "CLAUDE_CODE_EFFORT_LEVEL" => "high"
          },
          "backup" => %{"adapter" => "claude_code", "command" => "cm"}
        }
      })

    backup = RuntimeProfiles.backup_profile(agent)

    assert {:ok, context} = Runtime.preflight(issue, agent, backup_opts(:claude_code, backup))
    refute Map.has_key?(context.env, "ANTHROPIC_BASE_URL")
    refute Map.has_key?(context.env, "ANTHROPIC_MODEL")
    refute Map.has_key?(context.env, "CLAUDE_CODE_EFFORT_LEVEL")

    assert {:ok, primary} = Runtime.preflight(issue, agent, [])
    assert primary.env["ANTHROPIC_BASE_URL"] == "https://main.example"
    assert primary.env["CLAUDE_CODE_EFFORT_LEVEL"] == "high"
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

  defp fixture(agent_attrs) do
    unique = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Backup Env #{unique}", slug: "backup-env-#{unique}"})

    {:ok, agent} =
      Agents.create_agent(
        Map.merge(
          %{
            company_id: company.id,
            name: "Backup Env Agent #{unique}",
            role: :engineer,
            status: :idle
          },
          agent_attrs
        )
      )

    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Backup env issue #{unique}",
        status: :todo,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    {:ok, issue} = Issues.checkout_issue(issue, agent)
    on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(issue.id)) end)
    %{agent: agent, issue: issue}
  end
end
