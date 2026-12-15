defmodule Cympho.Native.WiringTest do
  # Task 48: registration, fail-closed resolution, runtime key handling, the
  # effective attempt's capability check, guidance, swarm refusal, error
  # comments, readiness and Monitor/capacity labels of the Native adapter.
  use Cympho.DataCase, async: false

  import Mock

  alias Cympho.{
    AgentPrompt,
    AgentRuntimeCapabilities,
    Agents,
    Companies,
    Issues,
    Monitor,
    Runtime,
    RuntimeCapacity,
    RuntimePreflight,
    RuntimeProfiles,
    Secrets,
    Workspace
  }

  alias Cympho.Adapters
  alias Cympho.Adapters.{Error, NativeAdapter, Registry}
  alias Cympho.Agents.Agent
  alias Cympho.Issues.{Swarm, SwarmEvents}
  alias Cympho.Native.Options

  @moduletag :capture_log

  @missing "Native agent is not registered on this server."
  @no_key "Native agent needs a model API key: add ANTHROPIC_API_KEY in Settings > Secrets."
  @guidance "Native agent: you work inside the issue workspace through Cympho tools. Use relative paths with read_file, write_file, edit_file, search_files and list_files; run tests and git with run_command when it is offered. Finish with a short summary of what you changed and how you checked it."

  setup do
    n = System.unique_integer([:positive])

    {:ok, company} =
      Companies.create_company(%{name: "Native Wiring #{n}", slug: "native-wiring-#{n}"})

    files_only =
      Map.put(sonnet_config(), "native", %{"tools" => ["files"]})

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Wiring Agent #{n}",
        role: :product_manager,
        status: :idle,
        adapter: :native,
        config: files_only
      })

    issue = issue!(company, "product_manager")

    %{company: company, agent: agent, issue: issue, n: n}
  end

  defp sonnet_config, do: RuntimeProfiles.get("native-claude-sonnet").config

  defp issue!(company, role) do
    {:ok, issue} =
      Issues.create_issue(%{
        company_id: company.id,
        title: "Native wiring issue",
        status: :todo,
        assigned_role: role
      })

    on_exit(fn -> File.rm_rf(Workspace.workspace_path(issue.id)) end)
    issue
  end

  defp company_key!(company) do
    {:ok, _secret} =
      Secrets.create_secret(%{
        company_id: company.id,
        scope: "company",
        key: "ANTHROPIC_API_KEY",
        value: "sk-co"
      })
  end

  test "registration and adapter identity" do
    assert Registry.lookup(:native) == {:ok, NativeAdapter}
    assert NativeAdapter.name() == "Native agent"
    assert NativeAdapter.type() == :native
    assert NativeAdapter.execution_class() == :gateway
    assert NativeAdapter.usage_reporting(%{}) == :tokens

    health = NativeAdapter.health_check(%{})
    assert health.status == :healthy
    assert health.message == "Native agent runs inside Cympho."
  end

  test "both resolvers fail closed when Native is not registered" do
    on_exit(fn -> Registry.register(:native, NativeAdapter) end)

    :sys.replace_state(Registry, fn s ->
      :ets.delete(Registry, :native)
      s
    end)

    expected = {:error, {:no_adapter_available, [{:native, @missing}]}}
    assert Adapters.resolve(%{adapter: :native, config: %{}}) == expected
    assert Registry.resolve_agent(%{adapter: :native, config: %{}}) == expected
  end

  test "validate_config messages" do
    assert NativeAdapter.validate_config(%{}) ==
             {:error,
              "Native agent supports anthropic, openai, openai_compatible, and google providers; this runtime has none."}

    assert {:error, message} =
             NativeAdapter.validate_config(%{"provider" => "mistral", "model" => "m"})

    assert message =~ "mistral"

    assert NativeAdapter.validate_config(%{"provider" => "openai_compatible", "model" => "m"}) ==
             {:error,
              "Native agent requires a model and provider endpoint in its runtime profile."}

    assert NativeAdapter.validate_config(%{
             "provider" => "openai_compatible",
             "model" => "m",
             "endpoint" => "http://x"
           }) == {:error, "Native agent requires an HTTPS endpoint."}

    assert NativeAdapter.validate_config(%{
             "provider" => "anthropic",
             "model" => "claude-sonnet-5-5",
             "native" => %{"helpers" => 9}
           }) == {:error, "Native option helpers must be between 0 and 8."}
  end

  test "runtime key handling, managed checkout and the files-only repo check", %{
    company: company,
    agent: agent,
    issue: issue
  } do
    assert Runtime.preflight(issue, agent) ==
             {:error, {:no_adapter_available, [{:native, @no_key}]}}

    company_key!(company)

    assert {:ok, ctx} = Runtime.preflight(issue, agent)
    assert ctx.adapter == NativeAdapter
    assert ctx.adapter_config["api_key"] == "sk-co"

    assert Runtime.managed_checkout_required?(:native) ==
             Cympho.Adapters.LocalSandbox.required?()

    engineer_issue = issue!(company, "engineer")

    assert Runtime.preflight(engineer_issue, agent) ==
             {:error, {:repo_delivery_runtime_unavailable, :engineer}}
  end

  test "the effective attempt is judged, not the saved agent (20.2)", %{
    company: company,
    issue: issue,
    n: n
  } do
    company_key!(company)

    {:ok, codex} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Saved Codex #{n}",
        role: :product_manager,
        status: :idle,
        adapter: :codex,
        config: %{}
      })

    assert {:ok, ctx} =
             Runtime.preflight(issue, codex, adapter: "native", adapter_config: sonnet_config())

    assert ctx.adapter == NativeAdapter

    engineer_issue = issue!(company, "engineer")

    assert Runtime.preflight(engineer_issue, codex,
             adapter: :native,
             adapter_config: Map.put(sonnet_config(), "native", %{"tools" => ["files"]})
           ) == {:error, {:repo_delivery_runtime_unavailable, :engineer}}

    {:ok, native} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Default Native #{n}",
        role: :engineer,
        status: :idle,
        adapter: :native,
        config: sonnet_config()
      })

    assert Runtime.preflight(engineer_issue, native,
             adapter_config: %{"native" => %{"tools" => ["files"]}}
           ) == {:error, {:repo_delivery_runtime_unavailable, :engineer}}

    refute match?(
             {:error, {:repo_delivery_runtime_unavailable, _}},
             Runtime.preflight(engineer_issue, native,
               adapter_config: %{"native" => %{"tools" => "files"}}
             )
           )
  end

  test "capability, labels, capacity and profiles" do
    assert AgentRuntimeCapabilities.repo_delivery_capable?(%{adapter: :native, config: %{}})

    refute AgentRuntimeCapabilities.repo_delivery_capable?(%{
             adapter: :native,
             config: %{"native" => %{"tools" => ["files"]}}
           })

    refute AgentRuntimeCapabilities.repo_delivery_capable?(%{
             adapter: :native,
             config: %{},
             runtime_config: %{"native" => %{"tools" => ["files"]}}
           })

    assert Monitor.label(:native) == "Native agent"
    assert RuntimeCapacity.runtime_type(:native) == "Runs inside Cympho"

    one = RuntimeCapacity.agent(%{adapter: :native, max_concurrent_jobs: 1})
    assert one.slot_label == "1 in-process slot"
    refute to_string(one.hint) =~ "remote"

    default = RuntimeCapacity.agent(%Agent{adapter: :native})
    assert default.slot_label == "3 in-process slots"
    refute to_string(default.hint) =~ "remote"

    assert RuntimeProfiles.native?("native-claude-opus")
    assert RuntimeProfiles.coerce_for_adapter("claude-cz", "native") == "native-claude-sonnet"

    assert RuntimeProfiles.coerce_for_adapter("native-claude-opus", "codex") ==
             RuntimeProfiles.custom_id()

    assert RuntimeProfiles.get("native-claude-haiku").config["pricing"]["claude-haiku-5-5"][
             "cached_input_usd_per_mtok"
           ] == "0.05"

    assert RuntimeProfiles.get("native-openai-responses").config["context_window"] == 400_000
  end

  test "Native guidance in the runtime prompt section (20.3)", %{
    company: company,
    agent: agent,
    issue: issue
  } do
    company_key!(company)
    {:ok, %Cympho.RuntimeContext{} = ctx} = Runtime.preflight(issue, agent)

    sections =
      AgentPrompt.build_sections(issue, agent,
        runtime_context: %Cympho.RuntimeContext{ctx | adapter: NativeAdapter}
      )

    runtime = Enum.find(sections, &(Map.get(&1, :id) == :runtime))
    assert runtime.content =~ @guidance
    assert runtime.content =~ "`cympho-actions` is not a tool"
  end

  test "swarm refuses Native rows (19.4)", %{company: company} do
    config =
      Swarm.normalize_config(%{
        "swarm" => %{
          "enabled" => "true",
          "agent_count" => "2",
          "mix" => "product_manager | native"
        }
      })

    assert config.mix == []
    assert config.native_rejected?

    config =
      Swarm.normalize_config(%{
        "swarm" => %{
          "enabled" => "true",
          "agent_count" => "2",
          "mix" => "product_manager | native\nproduct_manager | codex"
        }
      })

    assert [%{adapter: adapter}] = config.mix
    assert to_string(adapter) == "codex"

    config =
      Swarm.normalize_config(%{
        "swarm" => %{
          "enabled" => "true",
          "agent_count" => "2",
          "mix" => [%{"harness" => "codex", "adapter" => "native"}, %{"harness" => "native"}]
        }
      })

    assert config.mix == []
    assert config.native_rejected?

    {:ok, parent} =
      Issues.create_issue(%{company_id: company.id, title: "Swarm parent", status: :todo})

    count = fn -> Repo.aggregate(Agent, :count) end
    before = count.()

    assert Swarm.launch(parent, %{
             "swarm" => %{
               "enabled" => "true",
               "agent_count" => "2",
               "mix" => "product_manager | native"
             }
           }) == {:error, :native_swarm_unsupported}

    assert count.() == before

    assert Enum.any?(
             SwarmEvents.list_for_issue(parent),
             &(&1.event_type == "launch_failed" and
                 &1.message == "Swarm launch failed: Native agents cannot join a swarm yet.")
           )
  end

  test "error comments" do
    assert Error.comment({:no_adapter_available, [{:native, @missing}]}) ==
             "Unclassified failure: Native agent is not registered on this server. Review the raw error details and the agent adapter settings."

    assert Error.comment({:no_adapter_available, [{:native, @no_key}]}) ==
             "Unclassified failure: #{@no_key} Review the raw error details and the agent adapter settings."

    assert Error.comment(
             {:provider_failure, :rate_limited,
              "The Native agent stopped after repeated provider failures. Last error: HTTP 429."}
           ) ==
             "Provider rate limited: The provider rejected the run because a rate limit was exceeded. Wait for the provider limit window to reset or switch this agent to another runtime profile."

    assert Error.comment({:http_error, 401, "The provider rejected the Native agent's API key."}) ==
             "Provider authentication failed: The provider rejected the configured credential. Verify the API key, base URL, model, and provider account access."
  end

  test "readiness items and the Monitor harness row", %{company: company, agent: agent} do
    native_labels = ["Provider", "Native model", "Endpoint", "Model API key", "Command sandbox"]

    labels =
      RuntimePreflight.for_agent(agent).items
      |> Enum.map(& &1.label)
      |> Enum.filter(&(&1 in native_labels))

    assert labels == ["Provider", "Native model", "Model API key", "Command sandbox"]

    custom = %{
      agent
      | config: %{"provider" => "openai_compatible", "model" => "m", "endpoint" => "http://x"}
    }

    items = RuntimePreflight.for_agent(custom).items

    assert items |> Enum.map(& &1.label) |> Enum.filter(&(&1 in native_labels)) ==
             ["Provider", "Native model", "Endpoint", "Model API key", "Command sandbox"]

    endpoint = Enum.find(items, &(&1.label == "Endpoint"))
    assert endpoint.status == :blocked
    assert endpoint.detail == "Native agent requires an HTTPS endpoint."

    # A saved agent with Commands on and bubblewrap missing: the files-only draft wins.
    commands = %{
      agent
      | config: Map.put(sonnet_config(), "native", %{"tools" => ["files", "commands"]})
    }

    sandbox_status = fn runtime ->
      runtime
      |> RuntimePreflight.native_readiness_items()
      |> Enum.find(&(&1.label == "Command sandbox"))
      |> Map.fetch!(:status)
    end

    with_mock Cympho.Adapters.LocalSandbox, [:passthrough],
      missing_prerequisite: fn -> "bubblewrap is not installed" end do
      assert sandbox_status.(%{agent: commands}) == :blocked

      assert sandbox_status.(%{
               agent: commands,
               native_options: %{Options.defaults() | tools: ["files"]}
             }) == :ok
    end

    data = Monitor.read(company.id, :minute)

    %{harnesses: hs} =
      Monitor.storage_rows(data, %{
        workspace_bytes: nil,
        harness_status: :unavailable,
        harness_bytes: nil,
        by_agent: %{},
        homes: [],
        eligible: []
      })

    native = Enum.find(hs, &(&1.adapter == :native))
    assert native.status == :in_process
    assert native.label == "Native agent"
  end
end
