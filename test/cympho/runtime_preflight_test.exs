defmodule Cympho.RuntimePreflightTest do
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.Adapters.LocalSandbox
  alias Cympho.Agents
  alias Cympho.Companies
  alias Cympho.Issues
  alias Cympho.Projects
  alias Cympho.RuntimePreflight
  alias Cympho.Secrets
  alias Cympho.Workspaces

  test "previewing an error-state assigned agent does not recover its status" do
    {:ok, company} =
      Companies.create_company(%{
        name: "Preview Co",
        slug: "preview-co-#{System.unique_integer([:positive])}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Preview Engineer",
        role: :engineer,
        company_id: company.id,
        status: :error,
        adapter: :process,
        config: %{"command" => "echo"}
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Preview error agent",
        company_id: company.id,
        assignee_id: agent.id,
        assigned_role: "engineer"
      })

    assert %{agent_id: agent_id} = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
    assert agent_id == agent.id
    assert Agents.get_agent!(agent.id).status == :error
  end

  test "previewing an error-state auto-route candidate does not recover its status" do
    {:ok, company} =
      Companies.create_company(%{
        name: "Auto Preview Co",
        slug: "auto-preview-co-#{System.unique_integer([:positive])}"
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Auto Preview Engineer",
        role: :engineer,
        company_id: company.id,
        status: :error,
        adapter: :claude_code,
        config: %{"command" => "echo"}
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Preview auto-route",
        company_id: company.id,
        assigned_role: "engineer"
      })

    assert %{agent_id: agent_id} = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
    assert agent_id == agent.id
    assert Agents.get_agent!(agent.id).status == :error
  end

  test "the shell probe for an off-PATH command is cached and bounded" do
    # for_agent/for_issue is mapped over every card the kanban board and issues
    # index render. When the configured command is not on the BEAM's PATH —
    # which is the documented ~/.cld wrapper setup — off Linux this falls back to a
    # `bash -lc` login shell. Uncached, that forked one login shell per card,
    # serially, inside the LiveView process.
    # Unique per run, so no prior entry exists whether or not the table does.
    command = "cympho-not-a-real-command-#{System.unique_integer([:positive])}"

    agent = %{
      adapter: :claude_code,
      config: %{"command" => command},
      runtime_config: %{"env" => %{"ANTHROPIC_API_KEY" => "test-key"}}
    }

    if LocalSandbox.required?() do
      table = :cympho_shell_command_probe

      for _ <- 1..2 do
        preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: false)
        item = Enum.find(preflight.items, &(&1.label == "Runtime command"))
        assert item.status == :blocked
        assert item.detail == "#{command} was not found in /usr or a listed tool directory."
        assert :ets.whereis(table) == :undefined or :ets.lookup(table, command) == []
      end
    else
      home = Path.join(System.tmp_dir!(), command)
      File.mkdir!(home)
      original_home = System.get_env("HOME")
      System.put_env("HOME", home)

      on_exit(fn ->
        if original_home,
          do: System.put_env("HOME", original_home),
          else: System.delete_env("HOME")

        File.rm_rf!(home)
      end)

      assert %{} = RuntimePreflight.for_agent(agent, autonomy_enabled?: false)

      assert [{^command, available?, expires_at}] =
               :ets.lookup(:cympho_shell_command_probe, command)

      refute available?

      # A second render inside the TTL must reuse the answer rather than fork again.
      assert %{} = RuntimePreflight.for_agent(agent, autonomy_enabled?: false)

      assert [{^command, ^available?, ^expires_at}] =
               :ets.lookup(:cympho_shell_command_probe, command)
    end
  end

  test "a missing Claude Code command links to How it runs" do
    agent = %{
      id: Ecto.UUID.generate(),
      adapter: :claude_code,
      config: %{"command" => "/nonexistent/cympho-no-such-claude"},
      runtime_config: %{"env" => %{"ANTHROPIC_API_KEY" => "test-key"}}
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: false)
    item = Enum.find(preflight.items, &(&1.label == "Runtime command"))

    assert item.target_label == "Open How it runs"
    assert item.target_path == "/agents/#{agent.id}?tab=configuration#agent-runtime-profile"
  end

  test "treats a found Claude wrapper command as review-mode ready without exposing secrets" do
    agent = %{
      adapter: :claude_code,
      config: %{"command" => "echo"},
      runtime_config: %{
        "env" => %{"ANTHROPIC_MODEL" => "test-model", "ANTHROPIC_API_KEY" => "test-key"}
      }
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: false)

    assert preflight.status == :review_mode
    assert preflight.label == "Review mode only"
    assert preflight.command == "echo"
    assert preflight.model == "test-model"
    assert Enum.any?(preflight.items, &(&1.label == "Runtime command" and &1.status == :ok))
    assert Enum.any?(preflight.items, &(&1.label == "Credentials" and &1.status == :ok))
    refute inspect(preflight) =~ "test-key"
  end

  test "surfaces Claude-compatible model and gateway endpoint without exposing the key" do
    agent = %{
      adapter: :claude_code,
      config: %{"command" => "echo"},
      runtime_config: %{
        "env" => %{
          "ANTHROPIC_API_KEY" => "secret-key",
          "ANTHROPIC_MODEL" => "qwen3.7-plus",
          "ANTHROPIC_BASE_URL" => "https://dashscope.aliyuncs.com/compatible-mode/v1"
        }
      }
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)

    assert preflight.status == :ready
    assert preflight.model == "qwen3.7-plus"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Provider model" and &1.detail == "qwen3.7-plus")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Gateway endpoint" and
                 &1.detail ==
                   "https://dashscope.aliyuncs.com/compatible-mode/v1")
           )

    refute inspect(preflight) =~ "secret-key"
  end

  test "surfaces OpenAI-compatible chat readiness without exposing the key" do
    agent = %{
      adapter: :openai_chat,
      config: %{
        "endpoint" => "https://dashscope.example.com/compatible-mode/v1/",
        "model" => "qwen3.7-plus"
      },
      runtime_config: %{"env" => %{"DASHSCOPE_API_KEY" => "secret-key"}}
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)

    assert preflight.status == :ready
    assert preflight.model == "qwen3.7-plus"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Chat model" and &1.detail == "qwen3.7-plus")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Configured endpoint" and
                 &1.detail == "https://dashscope.example.com/compatible-mode/v1/")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Request URL" and
                 &1.detail ==
                   "https://dashscope.example.com/compatible-mode/v1/chat/completions")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Chat completion key" and &1.status == :ok)
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Execution capability" and &1.status == :info and
                 &1.detail =~ "cannot edit files")
           )

    refute inspect(preflight) =~ "secret-key"
  end

  test "surfaces LLMotions chat readiness without exposing the key" do
    agent = %{
      adapter: :openai_chat,
      config: %{
        "endpoint" => "https://cli.llmotions.com/v1",
        "model" => "gemma-4-31b"
      },
      runtime_config: %{"env" => %{"LLMOTIONS_API_KEY" => "secret-key"}}
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)

    assert preflight.status == :ready
    assert preflight.model == "gemma-4-31b"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Configured endpoint" and
                 &1.detail == "https://cli.llmotions.com/v1")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Request URL" and
                 &1.detail == "https://cli.llmotions.com/v1/chat/completions")
           )

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Chat completion key" and &1.status == :ok)
           )

    refute inspect(preflight) =~ "secret-key"
  end

  test "surfaces model and harness mismatch before launch" do
    agent = %{
      id: Ecto.UUID.generate(),
      adapter: :openai_chat,
      config: %{
        "endpoint" => "https://api.openai.com/v1",
        "model" => "claude-sonnet-4-6"
      },
      runtime_config: %{"env" => %{"OPENAI_API_KEY" => "secret-key"}}
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
    item = Enum.find(preflight.items, &(&1.label == "Model/harness match"))

    assert preflight.status == :attention
    assert item.status == :attention
    assert item.detail =~ "OpenAI chat endpoint"
    assert item.detail =~ "claude-sonnet-4-6"
    assert item.target_path == "/agents/#{agent.id}?tab=configuration#agent-runtime-profile"
    assert item.target_label == "Fix model"
    refute inspect(preflight) =~ "secret-key"
  end

  test "links missing DashScope chat credentials to DASHSCOPE_API_KEY" do
    without_chat_provider_env(fn ->
      agent = %{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://dashscope.aliyuncs.com/compatible-mode/v1",
          "model" => "qwen3.6-flash"
        },
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "Chat completion key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert preflight.status == :attention
      assert item.status == :attention
      assert item.detail =~ "Add DASHSCOPE_API_KEY or OPENAI_API_KEY or ANTHROPIC_API_KEY"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "DASHSCOPE_API_KEY"
      assert query["scope"] == "company"
      assert query["description"] == "Chat completion key for agent runtime"
    end)
  end

  test "links missing LLMotions chat credentials to LLMOTIONS_API_KEY" do
    without_chat_provider_env(fn ->
      agent = %{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://cli.llmotions.com/v1",
          "model" => "gemma-4-31b"
        },
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "Chat completion key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert preflight.status == :attention
      assert item.status == :attention
      assert item.detail =~ "Add LLMOTIONS_API_KEY or OPENAI_API_KEY"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "LLMOTIONS_API_KEY"
      assert query["scope"] == "company"
      assert query["description"] == "Chat completion key for agent runtime"
    end)
  end

  test "links missing generic chat credentials to OPENAI_API_KEY" do
    without_chat_provider_env(fn ->
      agent = %{
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://api.openai.example.com/v1",
          "model" => "gpt-compatible"
        },
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "Chat completion key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert preflight.status == :attention
      assert item.status == :attention
      assert item.detail =~ "Add OPENAI_API_KEY or DASHSCOPE_API_KEY or ANTHROPIC_API_KEY"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "OPENAI_API_KEY"
      assert query["scope"] == "company"
    end)
  end

  test "blocks when a local process command is missing" do
    agent = %{
      adapter: :process,
      config: %{"command" => "__missing_cympho_test_command__", "model" => "custom"}
    }

    preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)

    assert preflight.status == :blocked
    assert preflight.label == "Blocked"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Command" and &1.status == :blocked and
                 &1.detail =~ "__missing_cympho_test_command__ was not found")
           )
  end

  test "process Codex preset flags missing OpenAI/Codex keys with setup path" do
    without_process_provider_env(fn ->
      agent = %{
        adapter: :process,
        config: %{
          "command" => "echo",
          "process_preset" => "codex",
          "model" => "gpt-5.5"
        },
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "OpenAI/Codex key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert preflight.status == :attention
      assert item.status == :attention
      assert item.detail =~ "Add OPENAI_API_KEY or CODEX_API_KEY"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "OPENAI_API_KEY"
      assert query["scope"] == "company"
      assert query["description"] == "OpenAI/Codex key for agent runtime"
    end)
  end

  test "process Claude preset flags missing Anthropic key with setup path" do
    without_process_provider_env(fn ->
      agent = %{
        adapter: :process,
        config: %{
          "command" => "claude",
          "process_preset" => "claude_code",
          "model" => "sonnet"
        },
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "Anthropic key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert item.status == :attention
      assert item.detail =~ "Add ANTHROPIC_API_KEY"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "ANTHROPIC_API_KEY"
      assert query["scope"] == "company"
      # Command may be blocked if claude is not on PATH; credentials attention still required.
      assert preflight.status in [:attention, :blocked]
    end)
  end

  test "process Codex preset is ready when OpenAI key is present in secrets" do
    without_process_provider_env(fn ->
      agent = %{
        adapter: :process,
        config: %{
          "command" => "echo",
          "process_preset" => "codex",
          "model" => "gpt-5.5"
        },
        runtime_config: %{}
      }

      preflight =
        RuntimePreflight.for_agent(agent,
          autonomy_enabled?: true,
          secret_keys: ["OPENAI_API_KEY"]
        )

      item = Enum.find(preflight.items, &(&1.label == "OpenAI/Codex key"))

      assert item.status == :ok
      assert item.detail =~ "Credential source is configured"
      assert preflight.status == :ready
    end)
  end

  test "links missing provider credentials to company secrets" do
    without_agrenting_env(fn ->
      agent = %{
        id: Ecto.UUID.generate(),
        adapter: :agrenting,
        config: %{},
        runtime_config: %{}
      }

      preflight = RuntimePreflight.for_agent(agent, autonomy_enabled?: true)

      item = Enum.find(preflight.items, &(&1.label == "Agrenting API key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert item.status == :attention
      assert item.target_label == "Add secret"
      assert uri.path == "/settings/secrets"
      assert query["key"] == "AGRENTING_API_KEY"
      assert query["scope"] == "company"
      assert query["description"] == "Agrenting API key for agent runtime"
    end)
  end

  test "for_issue links missing assigned-agent command to agent config" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Command Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Misconfigured Engineer",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "__missing_cympho_test_command__", "model" => "custom"},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Missing command issue",
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Command" and &1.status == :blocked and
                 &1.target_path ==
                   "/agents/#{agent.id}?tab=configuration#agent-process-command" and
                 &1.target_label == "Edit command")
           )
  end

  test "for_issue reports paused company runtime before agent staffing blockers" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Paused Co", slug: unique_slug()})

    {:ok, _paused} =
      Companies.execute_company_update(company, %{
        status: "paused",
        paused_at: DateTime.utc_now() |> DateTime.truncate(:second),
        paused_reason: "operator hold"
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Paused runtime issue",
        status: :todo,
        priority: :high,
        assigned_role: "ceo",
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :blocked
    assert preflight.label == "Paused"
    assert preflight.summary =~ "Company runtime is paused"
    assert preflight.first_action.label == "Runtime paused"
    assert preflight.first_action.detail =~ "operator hold"
    assert preflight.first_action.target_path == "/operations"
    assert preflight.first_action.target_label == "Resume the team"
  end

  test "for_issue counts scoped secrets for assigned agent credentials" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Secrets Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Remote Engineer",
        role: :engineer,
        status: :idle,
        adapter: :agrenting,
        config: %{
          "agent_did" => "did:example:remote-engineer",
          "capability" => "implementation",
          "delivery_mode" => "push",
          "max_price" => "1.00"
        },
        company_id: company.id
      })

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "AGRENTING_API_KEY",
        value: "test-api-key",
        description: "Agrenting API key for agent runtime"
      })

    {:ok, _repo_secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "AGRENTING_REPO_ACCESS_TOKEN",
        value: "repo-token",
        description: "Agrenting repo access token"
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Secret-backed issue",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :ready
    assert Enum.any?(preflight.items, &(&1.label == "Agrenting API key" and &1.status == :ok))
    assert Enum.any?(preflight.items, &(&1.label == "Delivery mode" and &1.status == :ok))
    refute inspect(preflight) =~ "test-api-key"
    refute inspect(preflight) =~ "repo-token"
  end

  test "for_issue warns when Agrenting output mode is assigned to repo delivery" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Agrenting Output Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Output Remote Engineer",
        role: :engineer,
        status: :idle,
        adapter: :agrenting,
        config: %{
          "agent_did" => "did:example:output-remote-engineer",
          "capability" => "implementation",
          "max_price" => "1.00"
        },
        company_id: company.id
      })

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "AGRENTING_API_KEY",
        value: "test-api-key",
        description: "Agrenting API key for agent runtime"
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Remote repo delivery without push mode",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :attention
    assert preflight.first_action.label == "Repo-capable runtime"
    assert preflight.first_action.detail =~ "not configured for repo-delivery capability"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Delivery mode" and &1.status == :info and
                 &1.detail =~ "Output mode")
           )

    refute inspect(preflight) =~ "test-api-key"
  end

  test "for_issue warns when repo delivery is assigned to a text-only chat adapter" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Text Only Repo Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Chat Engineer",
        role: :engineer,
        status: :idle,
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://dashscope.example.com/compatible-mode/v1/chat/completions",
          "model" => "qwen3.6-flash"
        },
        company_id: company.id
      })

    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "DASHSCOPE_API_KEY",
        value: "test-api-key",
        description: "DashScope key"
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Implement owner-intake scaffold button",
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :attention
    assert preflight.agent_id == agent.id
    assert preflight.first_action.label == "Repo-capable runtime"
    assert preflight.first_action.detail =~ "not configured for repo-delivery capability"
    assert preflight.first_action.detail =~ "file changes, tests, branches, or PRs"

    assert preflight.first_action.target_path ==
             "/agents/#{agent.id}?tab=configuration#agent-runtime-profile"

    assert preflight.first_action.target_label == "Open How it runs"

    assert Enum.any?(
             preflight.items,
             &(&1.label == "Chat completion key" and &1.status == :ok)
           )

    refute inspect(preflight) =~ "test-api-key"
  end

  test "for_issue falls back to CTO when engineer lane has only text-only capacity" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight CTO Fallback Co", slug: unique_slug()})

    {:ok, _chat_engineer} =
      Agents.create_agent(%{
        name: "Chat Engineer",
        role: :engineer,
        status: :idle,
        adapter: :openai_chat,
        config: %{
          "endpoint" => "https://dashscope.example.com/compatible-mode/v1/chat/completions",
          "model" => "qwen3.6-flash"
        },
        company_id: company.id
      })

    {:ok, cto} =
      Agents.create_agent(%{
        name: "Fallback CTO",
        role: :cto,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom"},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Implement fallback routing",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.agent_id == cto.id
    assert preflight.agent_name == "Fallback CTO"
    assert preflight.agent_role == :cto
    assert preflight.routed? == true
    assert preflight.summary =~ "Auto-route would choose Fallback CTO"
  end

  test "for_issue warns when repo delivery is assigned to a no-op custom process" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Noop Process Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Echo Process Engineer",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom"},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Implement owner-intake scaffold button",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :attention
    assert preflight.first_action.label == "Repo-capable runtime"
    assert preflight.first_action.detail =~ "not configured for repo-delivery capability"
    assert preflight.first_action.detail =~ "file changes, tests, branches, or PRs"

    assert preflight.first_action.target_path ==
             "/agents/#{agent.id}?tab=configuration#agent-runtime-profile"
  end

  @configured_workspace_detail "This agent has a working directory set. Local agents on this server run only in the issue's own checkout. Remove the working directory from the agent's settings, or assign a remote agent."
  @inherited_workspace_detail "This issue inherits a workspace from its project. Local agents on this server run only in the issue's own checkout. Archive that workspace, or assign a remote agent."

  defp shared_workspace_issue do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Shared Workspace Co", slug: unique_slug()})

    {:ok, project} =
      Projects.create_project(%{
        name: "Shared Workspace Project",
        prefix: unique_prefix(),
        company_id: company.id
      })

    {:ok, project_workspace} =
      Workspaces.create_project_workspace(%{
        name: "Primary shared checkout",
        cwd: "/tmp/cympho/shared-checkout-#{System.unique_integer([:positive])}",
        is_primary: true,
        project_id: project.id,
        company_id: company.id
      })

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Workspace-aware Engineer",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom", "repo_capable" => true},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Parallel repo delivery",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id,
        project_id: project.id
      })

    {issue, agent, project_workspace}
  end

  test "for_issue reports inherited project workspace readiness on the current server" do
    {issue, agent, project_workspace} = shared_workspace_issue()
    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
    item = workspace_isolation(preflight)

    if LocalSandbox.required?() do
      assert preflight.status == :blocked
      assert item.status == :blocked
      assert item.detail == @inherited_workspace_detail

      assert preflight.summary ==
               "#{agent.name} is assigned. Process cannot use this issue's workspace settings on this server."

      refute item.detail =~ project_workspace.name
      refute item.detail =~ project_workspace.cwd
    else
      assert preflight.status == :attention
      assert item.status == :attention
      assert item.detail =~ "shared project workspace"
      assert item.detail =~ "Primary shared checkout"
      assert item.detail =~ "execution workspace or worktree"
    end

    assert preflight.first_action.label == "Workspace isolation"
    assert item.target_path == "/workspaces/#{project_workspace.id}"
    assert item.target_label == "Open workspace"
  end

  describe "workspace isolation readiness" do
    setup do
      {issue, agent, project_workspace} = shared_workspace_issue()
      %{issue: issue, agent: agent, project_workspace: project_workspace}
    end

    test "a configured working directory takes precedence over workspace selections", %{
      issue: issue,
      agent: agent,
      project_workspace: project_workspace
    } do
      {:ok, _agent} =
        Agents.update_agent(agent, %{runtime_config: %{"workspace_path" => project_workspace.cwd}})

      issue = %{issue | project_workspace_id: project_workspace.id}

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert %{status: :blocked, detail: @configured_workspace_detail} =
                 issue
                 |> RuntimePreflight.for_issue(autonomy_enabled?: true)
                 |> workspace_isolation()
      end
    end

    test "an execution workspace selection takes precedence over project sources", %{
      issue: issue,
      project_workspace: project_workspace
    } do
      {:ok, execution_workspace} =
        Workspaces.create_execution_workspace(%{
          name: "Selected execution workspace",
          cwd: project_workspace.cwd,
          project_workspace_id: project_workspace.id,
          project_id: issue.project_id,
          company_id: issue.company_id
        })

      issue = %{
        issue
        | execution_workspace_id: execution_workspace.id,
          project_workspace_id: project_workspace.id
      }

      detail =
        "An execution workspace is selected on this issue. Local agents on this server run only in the issue's own checkout. Clear the selection on the issue, or assign a remote agent."

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert %{status: :blocked, detail: ^detail} =
                 issue
                 |> RuntimePreflight.for_issue(autonomy_enabled?: true)
                 |> workspace_isolation()
      end
    end

    test "an explicit project workspace selection is blocked even when archived", %{
      issue: issue,
      project_workspace: project_workspace
    } do
      {:ok, _archived} =
        Workspaces.update_project_workspace(project_workspace, %{visibility: "archived"})

      issue = %{issue | project_workspace_id: project_workspace.id}

      detail =
        "A project workspace is selected on this issue. Local agents on this server run only in the issue's own checkout. Clear the selection on the issue, or assign a remote agent."

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        assert %{status: :blocked, detail: ^detail} =
                 issue
                 |> RuntimePreflight.for_issue(autonomy_enabled?: true)
                 |> workspace_isolation()
      end
    end

    test "an inherited workspace blocks when the merged working directory is blank", %{
      issue: issue,
      agent: agent,
      project_workspace: project_workspace
    } do
      {:ok, _agent} =
        Agents.update_agent(agent, %{
          config: Map.put(agent.config, "cwd", project_workspace.cwd),
          runtime_config: %{"cwd" => "  "}
        })

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

        assert %{status: :blocked, detail: @inherited_workspace_detail} =
                 workspace_isolation(preflight)

        assert preflight.first_action == workspace_isolation(preflight)

        assert preflight.summary ==
                 "#{agent.name} is assigned. Process cannot use this issue's workspace settings on this server."
      end
    end

    test "an archived inherited workspace is skipped without looking for a later record", %{
      issue: issue,
      project_workspace: project_workspace
    } do
      {:ok, _archived} =
        Workspaces.update_project_workspace(project_workspace, %{visibility: "archived"})

      {:ok, _later_workspace} =
        Workspaces.create_project_workspace(%{
          name: "Active secondary checkout",
          cwd: "/tmp/cympho/secondary-checkout-#{System.unique_integer([:positive])}",
          project_id: issue.project_id,
          company_id: issue.company_id
        })

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        refute issue
               |> RuntimePreflight.for_issue(autonomy_enabled?: true)
               |> workspace_isolation()
      end
    end

    test "a CEO agent with no explicit adapter is subject to the local checkout rule", %{
      issue: issue
    } do
      {:ok, agent} =
        Agents.create_agent(%{
          name: "Workspace-aware CEO",
          role: :ceo,
          status: :idle,
          company_id: issue.company_id
        })

      assert is_nil(agent.adapter)
      issue = %{issue | assignee_id: agent.id, assigned_role: "ceo"}

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

        assert %{status: :blocked, detail: @inherited_workspace_detail} =
                 workspace_isolation(preflight)

        assert preflight.summary =~
                 "Claude Code cannot use this issue's workspace settings on this server."
      end
    end

    test "an earlier blocked command still determines the summary", %{issue: issue, agent: agent} do
      {:ok, _agent} =
        Agents.update_agent(agent, %{
          config: Map.put(agent.config, "command", "not-a-cympho-command")
        })

      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
        assert %{status: :blocked} = workspace_isolation(preflight)
        assert %{status: :blocked, label: "Command"} = preflight.first_action

        assert preflight.summary ==
                 "#{agent.name} is assigned. Process points at a command Cympho cannot find on this machine."
      end
    end

    test "HTTP and OpenClaw keep their legacy workspace readiness", %{
      issue: issue,
      agent: agent,
      project_workspace: project_workspace
    } do
      with_mock LocalSandbox, [:passthrough], required?: fn -> true end do
        {:ok, agent} = Agents.update_agent(agent, %{adapter: :http})

        refute issue
               |> RuntimePreflight.for_issue(autonomy_enabled?: true)
               |> workspace_isolation()

        {:ok, _agent} = Agents.update_agent(agent, %{adapter: :openclaw})

        assert issue
               |> RuntimePreflight.for_issue(autonomy_enabled?: true)
               |> workspace_isolation() ==
                 legacy_workspace_item(project_workspace)
      end
    end

    test "local Process keeps its legacy workspace readiness off Linux", %{
      issue: issue,
      project_workspace: project_workspace
    } do
      with_mock LocalSandbox, [:passthrough], required?: fn -> false end do
        preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
        assert preflight.status == :attention
        assert workspace_isolation(preflight) == legacy_workspace_item(project_workspace)
      end
    end
  end

  defp workspace_isolation(preflight),
    do: Enum.find(preflight.items, &(&1.label == "Workspace isolation"))

  defp legacy_workspace_item(project_workspace) do
    %{
      status: :attention,
      label: "Workspace isolation",
      detail:
        "Repo-delivery work would run from shared project workspace `#{project_workspace.name}`. Attach an execution workspace or worktree before parallel file edits so temporary agents do not write into the same checkout.",
      target_path: "/workspaces/#{project_workspace.id}",
      target_label: "Open workspace"
    }
  end

  test "for_issue accepts preloaded non-secret credential metadata" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Cached Secrets Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Cached Remote Engineer",
        role: :engineer,
        status: :idle,
        adapter: :agrenting,
        config: %{
          "agent_did" => "did:example:cached-remote-engineer",
          "capability" => "implementation",
          "delivery_mode" => "push",
          "max_price" => "1.00"
        },
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Secret-cache-backed issue",
        description: complete_delivery_brief(),
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight =
      RuntimePreflight.for_issue(issue,
        autonomy_enabled?: true,
        secret_summary_by_agent: %{
          agent.id => %{count: 2, keys: ["AGRENTING_API_KEY", "AGRENTING_REPO_ACCESS_TOKEN"]}
        }
      )

    assert preflight.status == :ready
    assert Enum.any?(preflight.items, &(&1.label == "Agrenting API key" and &1.status == :ok))
    refute inspect(preflight) =~ "secret-cache"
  end

  test "for_issue warns when delegated repo work has a thin delivery brief" do
    {:ok, company} =
      Companies.create_company(%{name: "Preflight Thin Delivery Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Thin Brief Engineer",
        role: :engineer,
        status: :idle,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom", "repo_capable" => true},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Build vague thing",
        description: "Do it.",
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :attention
    assert preflight.first_action.label == "Delivery brief"
    assert preflight.first_action.detail =~ "Too thin for delivery (0/4 signals)"
    assert preflight.first_action.detail =~ "Acceptance criteria"
    assert preflight.first_action.target_path == "/issues/#{issue.id}#issue-description"
    assert preflight.first_action.target_label == "Edit issue brief"
  end

  test "for_issue ignores unrelated scoped secrets for provider credentials" do
    without_agrenting_env(fn ->
      {:ok, company} =
        Companies.create_company(%{name: "Preflight Wrong Secret Co", slug: unique_slug()})

      {:ok, agent} =
        Agents.create_agent(%{
          name: "Remote Engineer Wrong Secret",
          role: :engineer,
          status: :idle,
          adapter: :agrenting,
          config: %{
            "agent_did" => "did:example:remote-engineer",
            "capability" => "implementation",
            "max_price" => "1.00"
          },
          company_id: company.id
        })

      {:ok, _secret} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "company",
          key: "OPENAI_API_KEY",
          value: "wrong-provider-key",
          description: "Wrong provider key"
        })

      {:ok, issue} =
        Issues.create_issue(%{
          title: "Wrong secret issue",
          status: :todo,
          priority: :high,
          assigned_role: "engineer",
          assignee_id: agent.id,
          company_id: company.id
        })

      preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)
      item = Enum.find(preflight.items, &(&1.label == "Agrenting API key"))
      uri = URI.parse(item.target_path)
      query = URI.decode_query(uri.query)

      assert preflight.status == :attention
      assert item.status == :attention
      assert query["return_to"] == "/issues/#{issue.id}"
      refute inspect(preflight) =~ "wrong-provider-key"
    end)
  end

  test "for_issue blocks when the assigned agent is not dispatch-eligible" do
    {:ok, company} = Companies.create_company(%{name: "Preflight Co", slug: unique_slug()})

    {:ok, agent} =
      Agents.create_agent(%{
        name: "Busy Engineer",
        role: :engineer,
        status: :running,
        adapter: :process,
        config: %{"command" => "echo", "model" => "custom"},
        company_id: company.id
      })

    {:ok, issue} =
      Issues.create_issue(%{
        title: "Busy assigned issue",
        status: :todo,
        priority: :high,
        assigned_role: "engineer",
        assignee_id: agent.id,
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :blocked
    assert preflight.label == "No agent"
    assert preflight.summary =~ "Busy Engineer is running"
    assert preflight.first_action.label == "Dispatch eligibility"
    assert preflight.first_action.detail =~ "return idle"
  end

  test "for_issue points CEO-lane work without a CEO agent to CEO setup" do
    {:ok, company} = Companies.create_company(%{name: "No CEO Co", slug: unique_slug()})

    {:ok, issue} =
      Issues.create_issue(%{
        title: "CEO lane without agent",
        status: :todo,
        priority: :high,
        assigned_role: "ceo",
        company_id: company.id
      })

    preflight = RuntimePreflight.for_issue(issue, autonomy_enabled?: true)

    assert preflight.status == :blocked
    assert preflight.label == "No agent"
    assert preflight.agent_role == :ceo
    assert preflight.first_action.label == "Dispatch eligibility"
    assert preflight.first_action.detail =~ "eligible CEO"
    assert preflight.first_action.target_path == "/agents/new"
    assert preflight.first_action.target_label == "Add CEO agent"
  end

  defp unique_slug, do: "preflight-#{System.unique_integer([:positive])}"

  defp without_agrenting_env(fun), do: without_env(~w(AGRENTING_API_KEY), fun)

  defp without_chat_provider_env(fun) do
    keys = ~w(DASHSCOPE_API_KEY OPENAI_API_KEY ANTHROPIC_API_KEY LLMOTIONS_API_KEY)
    without_env(keys, fun)
  end

  defp without_process_provider_env(fun) do
    keys = ~w(OPENAI_API_KEY CODEX_API_KEY ANTHROPIC_API_KEY)
    without_env(keys, fun)
  end

  defp without_env(keys, fun) do
    original = Map.new(keys, &{&1, System.get_env(&1)})

    Enum.each(keys, &System.delete_env/1)

    try do
      fun.()
    after
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp unique_prefix do
    suffix =
      System.unique_integer([:positive])
      |> Integer.digits(26)
      |> Enum.map_join(fn digit -> <<?A + digit>> end)
      |> String.slice(0, 8)

    "P" <> suffix
  end

  defp complete_delivery_brief do
    """
    Acceptance criteria:
    - Scoped implementation satisfies the parent request.

    Evidence required:
    - Pull request or work product is linked.

    Verification required:
    - Focused test or manual smoke path is recorded.

    Definition of done:
    - Ready for review after evidence and verification are attached.
    """
  end

  test "Native provider and model links point at the Native model field" do
    agent = %{id: Ecto.UUID.generate(), company_id: nil, config: %{"provider" => "bogus"}}
    items = RuntimePreflight.native_readiness_items(%{agent: agent})
    path = "/agents/#{agent.id}?tab=configuration#agent-native-model"

    assert %{target_path: ^path} = Enum.find(items, &(&1.label == "Provider"))

    assert %{target_path: ^path, target_label: "Choose model"} =
             Enum.find(items, &(&1.label == "Native model"))
  end

  test "readiness shows display names, not raw ids" do
    agent = %{
      id: Ecto.UUID.generate(),
      company_id: nil,
      config: %{"provider" => "openai_compatible"}
    }

    items = RuntimePreflight.native_readiness_items(%{agent: agent})
    assert %{detail: "OpenAI-compatible"} = Enum.find(items, &(&1.label == "Provider"))

    for {adapter, preset, title} <- [
          {:process, "antigravity", "Antigravity"},
          {:process, nil, "Custom command"},
          {:cursor, nil, "Grok Build"}
        ] do
      agent = %{adapter: adapter, config: %{"process_preset" => preset}}
      items = RuntimePreflight.for_agent(agent, autonomy_enabled?: false).items
      assert %{detail: ^title} = Enum.find(items, &(&1.label == "Selected adapter"))
    end
  end

  describe "a named key (config api_key_secret)" do
    test "an env harness needs the named secret; env rows and a wrapper do not count" do
      for {adapter, config, label} <- [
            {:claude_code, %{"command" => "echo"}, "Credentials"},
            {:codex, %{"model" => "gpt-5.4"}, "OpenAI/Codex key"},
            {:openai_chat, %{"endpoint" => "https://api.openai.com/v1", "model" => "m"},
             "Chat completion key"}
          ] do
        agent = %{
          id: Ecto.UUID.generate(),
          adapter: adapter,
          config: Map.put(config, "api_key_secret", "TEAM_KEY_2"),
          runtime_config: %{
            "env" => %{
              "TEAM_KEY_2" => "env-row-value",
              "ANTHROPIC_API_KEY" => "env-row-value",
              "OPENAI_API_KEY" => "env-row-value"
            }
          }
        }

        opts = [autonomy_enabled?: false, secret_keys: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]]
        item = Enum.find(RuntimePreflight.for_agent(agent, opts).items, &(&1.label == label))
        query = item.target_path |> URI.parse() |> Map.get(:query) |> URI.decode_query()

        assert item.status == :attention
        assert item.detail == "Add TEAM_KEY_2 in Settings > Secrets."
        assert query["key"] == "TEAM_KEY_2"

        opts = Keyword.put(opts, :secret_keys, ["TEAM_KEY_2"])
        item = Enum.find(RuntimePreflight.for_agent(agent, opts).items, &(&1.label == label))

        assert %{status: :ok, detail: "TEAM_KEY_2 in Secrets"} = item
        refute inspect(item) =~ "env-row-value"
      end
    end

    test "named_key_item/3 counts a pending key of the same name, not another one" do
      runtime = %{secret_keys: [], pending_key: "TEAM_KEY_2"}

      assert RuntimePreflight.named_key_item(runtime, "TEAM_KEY_2", "Credentials") ==
               %{
                 status: :ok,
                 label: "Credentials",
                 detail: "TEAM_KEY_2 will be saved with this change."
               }

      assert %{status: :attention, detail: "Add TEAM_KEY_3 in Settings > Secrets."} =
               RuntimePreflight.named_key_item(runtime, "TEAM_KEY_3", "Credentials")
    end

    test "Native asks for the named key, accepts a pending one, and a cleared name does not show through" do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Companies.create_company(%{name: "Named Key #{unique}", slug: "named-key-#{unique}"})

      {:ok, _secret} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "company",
          key: "ANTHROPIC_API_KEY",
          value: "sk-default"
        })

      config = %{"provider" => "anthropic", "model" => "m", "api_key_secret" => "TEAM_KEY_2"}
      agent = %{id: Ecto.UUID.generate(), company_id: company.id, config: config}
      key_item = &Enum.find(&1, fn item -> item.label == "Model API key" end)

      missing = key_item.(RuntimePreflight.native_readiness_items(%{agent: agent}))
      assert missing.status == :attention
      assert missing.detail == "Add TEAM_KEY_2 in Settings > Secrets."
      assert URI.decode_query(URI.parse(missing.target_path).query)["key"] == "TEAM_KEY_2"

      pending =
        key_item.(
          RuntimePreflight.native_readiness_items(%{agent: agent, pending_key: "TEAM_KEY_2"})
        )

      assert %{status: :ok, detail: "TEAM_KEY_2 will be saved with this change."} = pending

      # A Setup draft that cleared the name omits it from the profile.
      cleared =
        key_item.(
          RuntimePreflight.native_readiness_items(%{
            agent: agent,
            native_profile: %{"provider" => "anthropic", "model" => "m"}
          })
        )

      assert %{status: :ok, detail: "ANTHROPIC_API_KEY in Secrets"} = cleared
    end
  end
end
