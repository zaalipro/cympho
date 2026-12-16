defmodule Cympho.Agents.HarnessSetupTest do
  use ExUnit.Case, async: false

  alias Cympho.Adapters.RuntimeOptions
  alias Cympho.Agents.Agent
  alias Cympho.Agents.HarnessSetup
  alias Cympho.RuntimeProfiles

  @rates %{
    "input_usd_per_mtok" => "1.00",
    "output_usd_per_mtok" => "4.00",
    "cached_input_usd_per_mtok" => "0.10"
  }
  @no_rates %{
    "input_usd_per_mtok" => "",
    "output_usd_per_mtok" => "",
    "cached_input_usd_per_mtok" => ""
  }

  defp agent(adapter, config, runtime_config \\ %{}) do
    %Agent{adapter: adapter, config: config, runtime_config: runtime_config}
  end

  defp save(agent, params) do
    draft = agent |> HarnessSetup.from_agent() |> HarnessSetup.put_params(params)
    HarnessSetup.to_attrs(agent, draft)
  end

  defp save!(agent, params \\ %{}) do
    {:ok, attrs} = save(agent, params)
    attrs
  end

  defp saved_agent(attrs), do: agent(:codex, attrs["config"], attrs["runtime_config"])

  defp legacy_agent(map, key, list) do
    config = %{"model" => "gpt-5.4-mini"}
    rc = %{"profile_id" => "codex-mini"}

    case map do
      :config -> agent(:codex, Map.put(config, key, list), rc)
      :runtime_config -> agent(:codex, config, Map.put(rc, key, list))
    end
  end

  # The value each adapter actually runs with: runtime_config beats config
  # (runtime.ex agent_config/1), then the adapter's own alias order.
  defp route(adapter, %Agent{config: c, runtime_config: rc}), do: route(adapter, c, rc)
  defp route(adapter, %{"config" => c, "runtime_config" => rc}), do: route(adapter, c, rc)

  defp route(adapter, config, runtime_config) do
    merged = Map.merge(config, runtime_config)

    case adapter do
      :codex -> {merged["model"], merged["base_url"] || merged["endpoint"]}
      :openai_chat -> {merged["model"], merged["endpoint"] || merged["base_url"]}
      :agrenting -> merged["base_url"] || merged["agrenting_url"]
    end
  end

  describe "catalog/0 and memory/1" do
    test "every one of the 10 harness cards has a non-empty MB line (R2)" do
      catalog = HarnessSetup.catalog()

      assert Enum.map(catalog, & &1.id) ==
               ~w(claude_code codex antigravity native cursor openclaw openai_chat process http agrenting)

      for card <- catalog do
        assert is_binary(card.mb) and card.mb != "", card.id
        assert is_binary(card.title) and is_binary(card.sub) and is_binary(card.class)
      end

      antigravity = Enum.find(catalog, &(&1.id == "antigravity"))
      assert "#{antigravity.mb} #{antigravity.note}" == "125–300 MB per running agent (reported)"
      assert Enum.find(catalog, &(&1.id == "cursor")).title == "Grok Build"
      assert Enum.find(catalog, &(&1.id == "native")).badge == "Best for small servers"

      assert Enum.filter(catalog, & &1.more) |> Enum.map(& &1.id) ==
               ~w(cursor openclaw openai_chat process http agrenting)

      assert Enum.find(catalog, &(&1.id == "antigravity")).adapter == "process"
    end

    test "templates exclude antigravity and carry the 2.2 figures" do
      templates = HarnessSetup.catalog_templates()

      assert Enum.map(templates, & &1.id) ==
               ~w(custom codex claude_code cursor openclaw kimi_code cline gemini aider opencode)

      codex = Enum.find(templates, &(&1.id == "codex"))
      assert {codex.mb, codex.bar, codex.command} == {"467 MB", 512, "codex"}
      assert Enum.find(templates, &(&1.id == "custom")).note == "Depends on your command"
    end

    test "Native memory follows helpers; Custom command shows its template (R4)" do
      draft = HarnessSetup.blank("native")
      draft = put_in(draft, ["native", :helpers], 4)
      memory = HarnessSetup.memory(draft)

      assert memory.mb == "≈10 MB"
      assert memory.note =~ "(estimate)"
      assert [%{id: "native", me: true} | _] = memory.bars

      custom = HarnessSetup.memory(HarnessSetup.blank("process"))
      assert {custom.mb, custom.note} == {nil, "Depends on your command"}

      gemini =
        "process"
        |> HarnessSetup.blank()
        |> HarnessSetup.put_params(%{"h" => %{"template" => "gemini"}})
        |> HarnessSetup.memory()

      assert gemini.mb == "About 200 MB"
      assert List.last(gemini.bars).id == "process"
      assert Enum.max_by(gemini.bars, & &1.w).w == 1.0

      assert HarnessSetup.memory(HarnessSetup.blank(nil)) == nil
    end
  end

  describe "draft editing" do
    test "switching A to B to A keeps A's typed values (R5)" do
      draft =
        "codex"
        |> HarnessSetup.blank()
        |> HarnessSetup.put_params(%{
          "h" => %{"model" => "gpt-5.5", "base_url" => "https://x.io"}
        })
        |> HarnessSetup.put_params(%{"harness" => "openai_chat"})
        |> HarnessSetup.put_params(%{"h" => %{"model" => "qwen3.7-plus"}})
        |> HarnessSetup.put_harness("codex")

      assert draft["harness"] == "codex"
      assert draft["h"]["codex"]["model"] == "gpt-5.5"
      assert draft["h"]["codex"]["base_url"] == "https://x.io"
      assert draft["h"]["openai_chat"]["model"] == "qwen3.7-plus"
    end

    test "Summarise at is clamped to the context window (R9)" do
      draft =
        "native"
        |> HarnessSetup.blank()
        |> HarnessSetup.put_params(%{
          "h" => %{"model" => "claude-sonnet-5-5", "context_window" => "128000"},
          "native" => %{"summarize_at" => "300000"}
        })

      assert draft["native"].summarize_at == 120_000

      {:ok, attrs} = HarnessSetup.to_attrs(%Agent{}, draft)
      assert attrs["config"]["native"]["summarize_at"] == 120_000
      assert attrs["config"]["context_window"] == 128_000
    end

    test "a template pick fills the command line from the template" do
      draft =
        "process"
        |> HarnessSetup.blank()
        |> HarnessSetup.put_params(%{"h" => %{"model" => "kimi-k2", "command" => "mine"}})
        |> HarnessSetup.put_params(%{"h" => %{"template" => "kimi_code", "command" => "mine"}})

      h = draft["h"]["process"]
      assert h["command"] == "kimi"
      assert h["model_arg_template"] == ["-m", "{{model}}"]
      assert h["prompt_stdin"] == false
      assert HarnessSetup.model(draft) == "kimi-k2"
    end

    test "changes/2 lists one line per changed value" do
      saved = HarnessSetup.from_agent(agent(:codex, %{"model" => "gpt-5.4-mini"}))
      assert HarnessSetup.changes(saved, saved) == []

      draft =
        HarnessSetup.put_params(saved, %{
          "h" => %{"model" => "gpt-5.5"},
          "max_concurrent_jobs" => "5"
        })

      assert [
               %{label: "Model", from: "gpt-5.4-mini", to: "gpt-5.5"},
               %{label: "Max concurrent jobs", from: "3", to: "5"}
             ] = HarnessSetup.changes(saved, draft)

      switched = HarnessSetup.put_harness(saved, "native")

      assert [%{label: "Harness", from: "Codex", to: "Native agent"} | _] =
               HarnessSetup.changes(saved, switched)

      http =
        HarnessSetup.from_agent(
          agent(:http, %{"url" => "https://h.example.com", "auth_token" => "a"})
        )

      new_token = HarnessSetup.put_params(http, %{"h" => %{"auth_token" => "b"}})

      assert [%{label: "Bearer token", from: "set", to: "changed"}] =
               HarnessSetup.changes(http, new_token)
    end

    test "changes/2 names providers and lists the backup's own fields" do
      saved =
        HarnessSetup.from_agent(agent(:native, %{"provider" => "anthropic", "model" => "m"}))

      moved = HarnessSetup.put_params(saved, %{"h" => %{"provider" => "openai_compatible"}})

      assert %{label: "Provider", from: "Anthropic", to: "OpenAI-compatible"} in HarnessSetup.changes(
               saved,
               moved
             )

      on =
        HarnessSetup.put_params(
          HarnessSetup.from_agent(agent(:codex, %{"model" => "gpt-5.4-mini"})),
          %{
            "backup" => %{
              "on" => "true",
              "adapter" => "native",
              "provider" => "anthropic",
              "model" => "ds-flash"
            }
          }
        )

      edit = &HarnessSetup.changes(on, HarnessSetup.put_params(on, %{"backup" => &1}))

      assert [
               %{label: "Backup provider", from: "Anthropic", to: "OpenAI-compatible"},
               %{label: "Backup endpoint", from: "—", to: "https://a.example.com/v1"}
             ] =
               edit.(%{
                 "provider" => "openai_compatible",
                 "endpoint" => "https://a.example.com/v1"
               })

      assert [%{label: "Backup input rate", from: "—", to: "$1"}] =
               edit.(%{"rates" => %{"input_usd_per_mtok" => "1"}})

      claude =
        HarnessSetup.put_params(on, %{
          "backup" => %{"adapter" => "claude_code", "command" => "claude", "model" => "x"}
        })

      assert [%{label: "Backup command", from: "claude", to: "cz"}] =
               HarnessSetup.changes(
                 claude,
                 HarnessSetup.put_params(claude, %{"backup" => %{"command" => "cz"}})
               )
    end

    test "readiness_input/1 and runtime_label/1" do
      codex = agent(:codex, %{"model" => "gpt-5.4-mini"})
      assert HarnessSetup.runtime_label(codex) == "Codex · gpt-5.4-mini"

      input = codex |> HarnessSetup.from_agent() |> HarnessSetup.readiness_input()
      assert %{adapter: "codex", model: "gpt-5.4-mini", command: nil} = input

      native =
        agent(:native, %{
          "provider" => "openai_compatible",
          "endpoint" => "https://api.example.com/v1",
          "model" => "ds-flash",
          "context_window" => 128_000
        })

      assert %{
               adapter: "native",
               native_profile: %{
                 "provider" => "openai_compatible",
                 "endpoint" => "https://api.example.com/v1",
                 "model" => "ds-flash",
                 "context_window" => 128_000
               }
             } = native |> HarnessSetup.from_agent() |> HarnessSetup.readiness_input()

      antigravity = agent(:process, %{"process_preset" => "antigravity", "command" => "agy"})
      assert HarnessSetup.runtime_label(antigravity) == "Antigravity"
    end
  end

  describe "to_attrs/2 per harness (R15, R16, R18, R19)" do
    @foreign %{
      "url" => "https://old.example.com",
      "mode" => "plan",
      "process_preset" => "codex",
      "agent_runtime" => "acp",
      "max_output_bytes" => 1000,
      "callback_url" => "https://cb.example.com",
      "cursor_path" => "/opt/cursor",
      "agent_did" => "did:x",
      "runtime_profile_id" => "codex-mini"
    }

    defp keeps_foreign_survivors(config) do
      for key <- ~w(max_output_bytes callback_url cursor_path agent_did),
          do: assert(Map.has_key?(config, key), key)

      refute Map.has_key?(config, "runtime_profile_id")
    end

    test "native" do
      attrs =
        save!(agent(:native, @foreign), %{
          "h" => %{
            "provider" => "openai_compatible",
            "endpoint" => "https://api.example.com/v1",
            "model" => "ds-flash",
            "context_window" => "200,000"
          },
          "native" => %{"helpers" => "2"}
        })

      assert attrs["adapter"] == "native"
      config = attrs["config"]
      assert config["provider"] == "openai_compatible"
      assert config["endpoint"] == "https://api.example.com/v1"
      assert config["model"] == "ds-flash"
      assert config["context_window"] == 200_000
      assert config["native"]["helpers"] == 2
      refute Map.has_key?(config, "url") or Map.has_key?(config, "mode")
      keeps_foreign_survivors(config)
    end

    test "native drops the endpoint for a non-compatible provider" do
      attrs =
        save!(
          agent(:native, %{
            "provider" => "openai_compatible",
            "endpoint" => "https://api.example.com/v1",
            "model" => "m",
            "context_window" => 400_000
          }),
          %{"h" => %{"provider" => "anthropic", "model" => "claude-sonnet-5-5"}}
        )

      refute Map.has_key?(attrs["config"], "endpoint")
      assert attrs["config"]["provider"] == "anthropic"
    end

    test "claude_code writes the model and base URL to env, never config.model (R18)" do
      attrs =
        save!(
          agent(:claude_code, Map.put(@foreign, "model", "stale"), %{"env" => %{"FOO" => "1"}}),
          %{
            "h" => %{
              "command" => "cz",
              "model" => "claude-sonnet-5-5",
              "base_url" => "https://gw.example.com",
              "resume" => "true",
              "stall_sec" => "120",
              "max_run_sec" => "3600"
            }
          }
        )

      assert attrs["adapter"] == "claude_code"
      config = attrs["config"]
      refute Map.has_key?(config, "model")
      assert config["command"] == "cz"
      assert config["resume"] == true
      assert config["stall_timeout"] == 120_000
      refute Map.has_key?(config, "max_run_ms")

      assert attrs["runtime_config"]["env"] == %{
               "FOO" => "1",
               "ANTHROPIC_MODEL" => "claude-sonnet-5-5",
               "ANTHROPIC_BASE_URL" => "https://gw.example.com"
             }

      keeps_foreign_survivors(config)
    end

    test "claude_code shows its env model and refuses an env row with the same name" do
      claude =
        agent(:claude_code, %{}, %{
          "env" => %{"ANTHROPIC_MODEL" => "claude-opus-5-5", "BAR" => "2"}
        })

      draft = HarnessSetup.from_agent(claude)
      assert draft["h"]["claude_code"]["model"] == "claude-opus-5-5"
      assert draft["env"] == %{"BAR" => "2"}

      assert {:error, %{"env" => "ANTHROPIC_MODEL comes from the Model card. Remove this row."}} =
               save(claude, %{"env" => %{"ANTHROPIC_MODEL" => "x", "BAR" => "2"}})

      assert {:error, %{"env" => message}} = save(claude, %{"env" => %{"1BAD" => "x"}})
      assert message =~ "letters, digits"
    end

    test "codex: blank base URL removes the key, default timeout is not stored (R16, R19)" do
      codex =
        agent(:codex, %{
          "provider" => "openai-codex",
          "model" => "gpt-5.4-mini",
          "base_url" => "https://api.example.com/v1",
          "timeout_sec" => 600,
          "timeout" => 600_000
        })

      config = save!(codex, %{"h" => %{"base_url" => "", "timeout_sec" => "300"}})["config"]

      assert config == %{"model" => "gpt-5.4-mini"}

      config = save!(codex, %{"h" => %{"timeout_sec" => "900"}})["config"]
      assert config["timeout_sec"] == 900
      refute Map.has_key?(config, "timeout")
    end

    test "antigravity" do
      attrs =
        save!(agent(:process, %{"process_preset" => "antigravity", "command" => "agy"}), %{
          "h" => %{"args" => ["--yolo"], "timeout_sec" => "900", "cwd" => ""}
        })

      assert attrs["adapter"] == "process"
      config = attrs["config"]
      assert config["process_preset"] == "antigravity"
      assert config["command"] == "agy"
      assert config["args"] == ["--yolo"]
      assert config["prompt_arg_template"] == ["{{prompt}}"]
      assert config["timeout_sec"] == 900
      refute Map.has_key?(config, "cwd")
    end

    test "cursor" do
      config =
        save!(agent(:cursor, @foreign), %{
          "h" => %{
            "model" => "auto",
            "command" => "agent",
            "mode" => "plan",
            "force" => "true",
            "headless" => "false"
          }
        })["config"]

      assert config["model"] == "auto"
      assert config["command"] == "agent"
      assert config["mode"] == "plan"
      assert config["force"] == true
      refute Map.has_key?(config, "headless")
      refute Map.has_key?(config, "url") or Map.has_key?(config, "process_preset")
      keeps_foreign_survivors(config)
    end

    test "openai_chat" do
      config =
        save!(agent(:openai_chat, %{}), %{
          "h" => %{
            "endpoint" => "https://api.example.com/v1",
            "model" => "qwen3.7-plus",
            "temperature" => "0.2",
            "max_tokens" => "2000",
            "system_prompt" => "Be brief.",
            "timeout_sec" => "120"
          }
        })["config"]

      assert config == %{
               "endpoint" => "https://api.example.com/v1",
               "model" => "qwen3.7-plus",
               "max_tokens" => 2000,
               "system_prompt" => "Be brief."
             }

      assert {:error, %{"h.endpoint" => _}} =
               save(agent(:openai_chat, %{}), %{"h" => %{"endpoint" => "http://localhost:8080"}})
    end

    test "openclaw" do
      config =
        save!(agent(:openclaw, %{}), %{
          "h" => %{
            "provider" => "zai",
            "model" => "zai/glm-4.7",
            "endpoint" => "https://openclaw.example.com",
            "agent_runtime" => "acp",
            "harness_id" => "codex",
            "context" => %{"0" => %{"key" => "team", "value" => "core"}}
          }
        })["config"]

      assert config == %{
               "provider" => "zai",
               "model" => "zai/glm-4.7",
               "endpoint" => "https://openclaw.example.com",
               "agent_runtime" => "acp",
               "harness_id" => "codex",
               "context" => %{"team" => "core"}
             }

      assert {:error, %{"h.model" => "Must start with zai/ for this provider."}} =
               save(agent(:openclaw, %{}), %{"h" => %{"provider" => "zai", "model" => "glm-4.7"}})
    end

    test "openclaw: a no-op save keeps the context values and the runtime as stored (R20)" do
      context = %{"limits" => %{"max" => 5}, "priority" => 1, "on" => true, "team" => "core"}

      stored = %{
        "endpoint" => "https://openclaw.example.com",
        "agent_runtime" => "subagent",
        "harness_id" => "codex",
        "context" => context
      }

      openclaw = agent(:openclaw, stored)
      h = HarnessSetup.from_agent(openclaw)["h"]["openclaw"]
      assert ["limits", ~s({"max":5})] in h["context"]
      assert ["priority", "1"] in h["context"]

      assert save!(openclaw)["config"] == stored

      # An edited row is saved as typed; the other rows keep their values.
      rows =
        Map.new(Enum.with_index(h["context"]), fn {[k, v], i} ->
          {"#{i}", %{"key" => k, "value" => v}}
        end)

      {i, _row} = Enum.find(rows, fn {_i, row} -> row["key"] == "priority" end)
      rows = put_in(rows, [i, "value"], "2")

      config = save!(openclaw, %{"h" => %{"context" => rows}})["config"]
      assert config["context"] == %{context | "priority" => "2"}

      # A missing runtime shows blank and stays missing: the gateway then gets no runtime type.
      plain = agent(:openclaw, %{"endpoint" => "https://openclaw.example.com"})
      assert HarnessSetup.from_agent(plain)["h"]["openclaw"]["agent_runtime"] == ""
      assert save!(plain)["config"] == plain.config
      assert HarnessSetup.blank("openclaw")["h"]["openclaw"]["agent_runtime"] == ""
    end

    test "process with the codex template stores the template keys" do
      config =
        save!(agent(:process, @foreign), %{
          "h" => %{"template" => "codex"},
          "pricing" => @no_rates
        })
        |> Map.fetch!("config")

      defaults = RuntimeOptions.process_defaults("codex")

      for {key, value} <- defaults, do: assert(config[key] == value, key)
      assert config["process_preset"] == "codex"
      refute Map.has_key?(config, "url") or Map.has_key?(config, "mode")
      keeps_foreign_survivors(config)
    end

    test "http" do
      config =
        save!(agent(:http, %{}), %{
          "h" => %{
            "url" => "https://hooks.example.com/cympho",
            "method" => "put",
            "headers" => %{"0" => %{"key" => "x-team", "value" => "core"}},
            "auth_token" => "tok",
            "payload_template" => ~s({"source": "cympho"}),
            "health_timeout_sec" => "10",
            "timeout_sec" => "30"
          }
        })["config"]

      assert config == %{
               "url" => "https://hooks.example.com/cympho",
               "method" => "put",
               "headers" => %{"x-team" => "core"},
               "auth_token" => "tok",
               "payload_template" => %{"source" => "cympho"},
               "health_timeout" => 10_000
             }

      assert {:error, %{"h.payload_template" => "Use a JSON object."}} =
               save(agent(:http, %{}), %{"h" => %{"payload_template" => "[1]"}})
    end

    test "stored secrets: a blank post keeps them, the clear switch removes the token" do
      stored =
        agent(:http, %{
          "url" => "https://hooks.example.com/cympho",
          "auth_token" => "s3cret",
          "headers" => %{"Authorization" => "Bearer s3cret", "x-team" => "core"}
        })

      # What the form posts when nothing was typed: secrets render empty.
      noop = %{
        "h" => %{
          "auth_token" => "",
          "auth_token_clear" => "false",
          "headers" => %{
            "0" => %{"key" => "Authorization", "value" => ""},
            "1" => %{"key" => "x-team", "value" => "core"}
          }
        }
      }

      config = save!(stored, noop)["config"]
      assert config["auth_token"] == "s3cret"
      assert config["headers"] == %{"Authorization" => "Bearer s3cret", "x-team" => "core"}

      cleared = save!(stored, put_in(noop, ["h", "auth_token_clear"], "true"))["config"]
      refute Map.has_key?(cleared, "auth_token")
      assert cleared["headers"]["Authorization"] == "Bearer s3cret"

      typed = save!(stored, put_in(noop, ["h", "auth_token"], "new"))["config"]
      assert typed["auth_token"] == "new"
    end

    test "a blank secret-like env value keeps the stored one" do
      draft =
        HarnessSetup.blank("codex")
        |> HarnessSetup.put_params(%{"env" => %{"GITHUB_TOKEN" => "s3cret", "FOO" => "1"}})
        |> HarnessSetup.put_params(%{"env" => %{"GITHUB_TOKEN" => "", "FOO" => ""}})

      assert draft["env"] == %{"GITHUB_TOKEN" => "s3cret", "FOO" => ""}
      assert HarnessSetup.secret_name?("x-api-key")
      refute HarnessSetup.secret_name?("x-team")
    end

    test "agrenting keeps the remote hire keys and stores ms" do
      config =
        save!(
          agent(:agrenting, %{"agent_did" => "did:a", "capability" => "c", "max_price" => 5}),
          %{
            "h" => %{"delivery_mode" => "push", "timeout_sec" => "1800", "poll_sec" => "5"}
          }
        )["config"]

      assert config == %{
               "agent_did" => "did:a",
               "capability" => "c",
               "max_price" => 5,
               "delivery_mode" => "push",
               "poll_interval_ms" => 5_000
             }
    end

    test "a 1,500 ms timeout survives a no-op save and is replaced once edited (R19)" do
      codex = agent(:codex, %{"model" => "gpt-5.4-mini", "timeout_ms" => 1500})
      draft = HarnessSetup.from_agent(codex)
      assert draft["h"]["codex"]["timeout_sec"] == "2"

      assert save!(codex)["config"] == %{"model" => "gpt-5.4-mini", "timeout_ms" => 1500}

      config = save!(codex, %{"h" => %{"timeout_sec" => "5"}})["config"]
      assert config == %{"model" => "gpt-5.4-mini", "timeout_sec" => 5}
    end
  end

  describe "existing agents (R17, R20, R21)" do
    test "stored timeouts the runtime accepts save untouched" do
      cases = [
        agent(:claude_code, %{"stall_timeout" => 3_600_000, "max_run_ms" => 28_800_000}),
        agent(:agrenting, %{"timeout" => 7_200_000, "poll_interval_ms" => 100}),
        agent(:http, %{"url" => "https://h.example.com", "health_timeout" => 120_000})
      ]

      for saved <- cases, do: assert(save!(saved)["config"] == saved.config, inspect(saved))

      assert {:error, %{"h.stall_sec" => _}} =
               save(agent(:claude_code, %{}), %{"h" => %{"stall_sec" => "0"}})

      # claude_code_adapter.ex refuses a stall timeout over 1 hour.
      assert {:error, %{"h.stall_sec" => "A whole number from 1 to 3600."}} =
               save(agent(:claude_code, %{}), %{"h" => %{"stall_sec" => "3601"}})

      assert {:error, %{"h.poll_sec" => _}} =
               save(agent(:agrenting, %{}), %{"h" => %{"poll_sec" => "0"}})

      assert {:error, %{"h.timeout_sec" => _}} =
               save(agent(:codex, %{}), %{"h" => %{"timeout_sec" => "3601"}})
    end

    test "jobs above the slider's 10 are kept until the slider moves (R22)" do
      busy = %Agent{adapter: :codex, config: %{"model" => "m"}, max_concurrent_jobs: 20}
      saved = HarnessSetup.from_agent(busy)

      assert saved["jobs"] == 20
      assert HarnessSetup.changes(saved, saved) == []
      assert save!(busy)["max_concurrent_jobs"] == 20

      moved = HarnessSetup.put_params(saved, %{"max_concurrent_jobs" => "10"})

      assert [%{label: "Max concurrent jobs", from: "20", to: "10"}] =
               HarnessSetup.changes(saved, moved)

      assert {:ok, %{"max_concurrent_jobs" => 10}} = HarnessSetup.to_attrs(busy, moved)
    end

    test "stale runtime_config overrides and profile ids are removed; other keys survive (R17)" do
      codex =
        agent(
          :codex,
          %{"model" => "gpt-5.4-mini", "runtime_profile_id" => "codex-mini"},
          %{
            "model" => "old",
            "command" => "codex",
            "provider" => "openai-codex",
            "profile_id" => "codex-mini",
            "env" => %{"A" => "1"},
            "billing_mode" => "flat_rate",
            "custom_key" => 1
          }
        )

      assert HarnessSetup.from_agent(codex)["h"]["codex"]["model"] == "old"

      attrs = save!(codex, %{"h" => %{"model" => "gpt-5.5"}})

      assert attrs["config"] == %{"model" => "gpt-5.5"}

      assert attrs["runtime_config"] == %{
               "env" => %{"A" => "1"},
               "billing_mode" => "flat_rate",
               "custom_key" => 1
             }
    end

    test "a codex-mini profile agent saved untouched keeps its route (R20)" do
      profile = RuntimeProfiles.get("codex-mini")

      codex =
        agent(:codex, profile.config, %{"profile_id" => "codex-mini"})

      attrs = save!(codex)

      assert attrs["adapter"] == "codex"
      assert route(:codex, attrs) == route(:codex, codex)
      assert route(:codex, attrs) == {"gpt-5.4-mini", nil}
      refute Map.has_key?(attrs["runtime_config"], "profile_id")
      assert attrs["runtime_config"]["pricing"]["gpt-5.4-mini"]["input_usd_per_mtok"] == "0.75"
      refute Map.has_key?(attrs["config"], "pricing")
      assert RuntimeProfiles.from_agent(saved_agent(attrs)) == "custom"
    end

    test "no-op saves keep alias-only routes in either map and with both spellings (R20)" do
      cases = [
        {:codex, agent(:codex, %{"model" => "m", "endpoint" => "https://e.example.com/v1"})},
        {:codex, agent(:codex, %{"model" => "m"}, %{"endpoint" => "https://e.example.com/v1"})},
        {:codex,
         agent(:codex, %{
           "model" => "m",
           "base_url" => "https://a.example.com/v1",
           "endpoint" => "https://b.example.com/v1"
         })},
        {:codex,
         agent(:codex, %{"model" => "m", "base_url" => "https://a.example.com/v1"}, %{
           "endpoint" => "https://b.example.com/v1"
         })},
        {:openai_chat,
         agent(:openai_chat, %{"model" => "m", "base_url" => "https://e.example.com/v1"})},
        {:openai_chat,
         agent(:openai_chat, %{"model" => "m"}, %{"base_url" => "https://e.example.com/v1"})},
        {:openai_chat,
         agent(:openai_chat, %{
           "model" => "m",
           "endpoint" => "https://a.example.com/v1",
           "base_url" => "https://b.example.com/v1"
         })},
        {:agrenting, agent(:agrenting, %{"agrenting_url" => "https://ag.example.com"})},
        {:agrenting, agent(:agrenting, %{}, %{"agrenting_url" => "https://ag.example.com"})},
        {:agrenting,
         agent(:agrenting, %{
           "base_url" => "https://a.example.com",
           "agrenting_url" => "https://b.example.com"
         })}
      ]

      for {adapter, saved} <- cases do
        attrs = save!(saved)
        assert route(adapter, attrs) == route(adapter, saved), inspect(saved)
        assert route(adapter, attrs) != nil
      end
    end

    test "an adapter outside the 10 leaves adapter and config unchanged (R21)" do
      for saved <- [
            agent(nil, %{"x" => 1}, %{"profile_id" => "codex-mini"}),
            %{adapter: "mock", config: %{"x" => 1}, runtime_config: %{}}
          ] do
        draft = HarnessSetup.from_agent(saved)
        assert draft["harness"] == nil
        assert HarnessSetup.memory(draft) == nil

        attrs = save!(saved)
        assert attrs["config"] == %{"x" => 1}
        assert attrs["adapter"] == (saved.adapter && to_string(saved.adapter))
        refute Map.has_key?(attrs["runtime_config"], "profile_id")
      end
    end
  end

  describe "legacy fallback lists (R17)" do
    test "the old profile id does not become a fallback after the save" do
      saved =
        legacy_agent(:runtime_config, "fallback_profile_ids", ["codex-mini", "codex-gpt-5.5"])

      rc = save!(saved)["runtime_config"]
      assert rc["fallback_profile_ids"] == ["codex-gpt-5.5"]
      refute Map.has_key?(rc, "profile_id")
    end

    for map <- [:config, :runtime_config],
        key <- ~w(fallback_profile_ids fallback_profiles fallback_runtime_profile_ids) do
      test "#{map}.#{key} with the old id inside keeps only the eligible entries" do
        saved = legacy_agent(unquote(map), unquote(key), ["codex-mini", "codex-gpt-5.5"])
        assert RuntimeProfiles.fallback_profile_ids(saved) == ["codex-gpt-5.5"]

        attrs = save!(saved)
        rc = attrs["runtime_config"]

        assert rc["fallback_profile_ids"] == ["codex-gpt-5.5"]
        refute Map.has_key?(rc, "fallback_profiles")
        refute Map.has_key?(rc, "fallback_runtime_profile_ids")
        refute Map.has_key?(attrs["config"], unquote(key))
        assert RuntimeProfiles.fallback_profile_ids(saved_agent(attrs)) == ["codex-gpt-5.5"]
      end

      test "#{map}.#{key} self-only or empty is removed" do
        for list <- [["codex-mini"], []] do
          attrs = save!(legacy_agent(unquote(map), unquote(key), list))
          refute Map.has_key?(attrs["runtime_config"], unquote(key))
          refute Map.has_key?(attrs["runtime_config"], "fallback_profile_ids")
          refute Map.has_key?(attrs["config"], unquote(key))
        end
      end
    end
  end

  describe "billing (R30-R32)" do
    test "a model change in one edit brings that model's rates, not the typed ones (3.5)" do
      other = %{"input_usd_per_mtok" => "2", "output_usd_per_mtok" => "8"}
      pricing = %{"m1" => @rates, "m2" => other}
      codex = agent(:codex, %{"model" => "m1"}, %{"pricing" => pricing})

      draft =
        codex
        |> HarnessSetup.from_agent()
        |> HarnessSetup.put_params(%{"h" => %{"model" => "m2"}, "pricing" => @rates})

      assert draft["rates"] == Map.put(other, "cached_input_usd_per_mtok", "")

      assert {:ok, %{"runtime_config" => %{"pricing" => ^pricing}}} =
               HarnessSetup.to_attrs(codex, draft)

      attrs = save!(codex, %{"h" => %{"model" => "m3"}, "pricing" => @rates})
      assert attrs["runtime_config"]["pricing"] == pricing

      # The next change, on the same model, does set its rates.
      draft = HarnessSetup.put_params(draft, %{"pricing" => %{"input_usd_per_mtok" => "3"}})
      assert draft["rates"]["input_usd_per_mtok"] == "3"
    end

    test "rates are not carried by a harness switch, and only :tokens harnesses write them" do
      codex = agent(:codex, %{"model" => "m1"}, %{"pricing" => %{"m1" => @rates}})
      bad = %{"input_usd_per_mtok" => "abc", "output_usd_per_mtok" => "1"}

      for {harness, model} <- [{"claude_code", "claude-sonnet-5-5"}, {"cursor", "auto"}] do
        attrs =
          save!(codex, %{"harness" => harness, "h" => %{"model" => model}, "pricing" => bad})

        assert attrs["runtime_config"]["pricing"] == %{"m1" => @rates}, harness
      end

      # put_harness/2 alone (the switcher) also leaves the old model's rates behind.
      draft =
        codex
        |> HarnessSetup.from_agent()
        |> HarnessSetup.put_harness("openai_chat")
        |> HarnessSetup.put_params(%{"h" => %{"model" => "qwen3.7-plus"}})

      assert draft["rates"] == @no_rates

      assert {:ok, %{"runtime_config" => %{"pricing" => %{"m1" => @rates}} = rc}} =
               HarnessSetup.to_attrs(codex, draft)

      refute Map.has_key?(rc["pricing"], "qwen3.7-plus")
    end

    test "all rates blank removes this model's entry from both maps, others kept (R31)" do
      codex =
        agent(
          :codex,
          %{"model" => "m", "pricing" => %{"m" => @rates, "x" => @rates}},
          %{"pricing" => %{"m" => @rates, "other" => @rates}}
        )

      assert HarnessSetup.from_agent(codex)["rates"] == @rates

      attrs = save!(codex, %{"pricing" => @no_rates})
      assert attrs["runtime_config"]["pricing"] == %{"other" => @rates}
      assert attrs["config"]["pricing"] == %{"x" => @rates}
    end

    test "rates are written to runtime_config.pricing[model] as trimmed strings" do
      attrs =
        save!(agent(:codex, %{"model" => "m"}), %{
          "pricing" => %{"input_usd_per_mtok" => " 1.5 ", "output_usd_per_mtok" => "6"}
        })

      assert attrs["runtime_config"]["pricing"] == %{
               "m" => %{"input_usd_per_mtok" => "1.5", "output_usd_per_mtok" => "6"}
             }
    end

    test "half-set or negative rates are refused with today's messages (R32)" do
      codex = agent(:codex, %{"model" => "m"})

      assert {:error, %{"rates" => "Billing needs both an input and an output rate."}} =
               save(codex, %{"pricing" => %{"input_usd_per_mtok" => "1"}})

      assert {:error,
              %{
                "rates" =>
                  "Billing rates must be zero or positive USD amounts per million tokens."
              }} =
               save(codex, %{
                 "pricing" => %{"input_usd_per_mtok" => "-1", "output_usd_per_mtok" => "2"}
               })
    end

    test "billing mode is written only when it changes the outcome" do
      refute Map.has_key?(
               save!(agent(:codex, %{"model" => "m"}))["runtime_config"],
               "billing_mode"
             )

      assert save!(agent(:codex, %{"model" => "m"}), %{"billing_mode" => "flat_rate"})[
               "runtime_config"
             ]["billing_mode"] == "flat_rate"

      flat = agent(:codex, %{"model" => "m", "billing_mode" => "flat_rate"})

      assert save!(flat, %{"billing_mode" => "metered"})["runtime_config"]["billing_mode"] ==
               "metered"
    end

    test "usage reporting follows the harness" do
      assert HarnessSetup.usage_reporting(HarnessSetup.blank("codex")) == :tokens
      assert HarnessSetup.usage_reporting(HarnessSetup.blank("claude_code")) == :cost
      assert HarnessSetup.usage_reporting(HarnessSetup.blank("cursor")) == :none
      assert HarnessSetup.usage_reporting(HarnessSetup.blank("process")) == :none

      codex_template =
        HarnessSetup.put_params(HarnessSetup.blank("process"), %{"h" => %{"template" => "codex"}})

      assert HarnessSetup.usage_reporting(codex_template) == :tokens
    end
  end

  describe "context window (R10)" do
    for value <- ["", "49999", "2000001", "abc"] do
      test "#{inspect(value)} is refused" do
        assert {:error, %{"h.context_window" => _}} = save_window(unquote(value))
      end
    end

    for value <- ["50000", "2,000,000"] do
      test "#{inspect(value)} is accepted" do
        assert {:ok, _} = save_window(unquote(value))
      end
    end

    defp save_window(value) do
      save(agent(:native, %{"provider" => "anthropic", "model" => "m"}), %{
        "h" => %{"context_window" => value}
      })
    end
  end

  describe "backup runtime (R34, R39)" do
    @main %{"model" => "gpt-5.4-mini"}

    test "a backup model change does not carry the old model's rates (3.5)" do
      backup = %{
        "adapter" => "openai_chat",
        "model" => "qwen3.7-plus",
        "endpoint" => "https://api.example.com/v1"
      }

      main =
        agent(:codex, @main, %{"backup" => backup, "pricing" => %{"qwen3.7-plus" => @rates}})

      assert HarnessSetup.from_agent(main)["backup"]["rates"] == @rates

      rc =
        save!(main, %{"backup" => %{"model" => "glm-5", "rates" => @rates}})["runtime_config"]

      assert rc["backup"]["model"] == "glm-5"
      assert rc["pricing"] == %{"qwen3.7-plus" => @rates}
    end

    test "off leaves no backup; on stores the typed backup with blank keys omitted (R34)" do
      with_backup = agent(:codex, @main, %{"backup" => %{"adapter" => "codex", "model" => "x"}})

      refute Map.has_key?(
               save!(with_backup, %{"backup" => %{"on" => "false"}})["runtime_config"],
               "backup"
             )

      refute Map.has_key?(save!(agent(:codex, @main))["runtime_config"], "backup")

      rc =
        save!(agent(:codex, @main), %{
          "backup" => %{
            "on" => "true",
            "adapter" => "claude_code",
            "model" => "claude-sonnet-5-5",
            "endpoint" => "",
            "command" => ""
          }
        })["runtime_config"]

      assert rc["backup"] == %{"adapter" => "claude_code", "model" => "claude-sonnet-5-5"}

      rc =
        save!(agent(:codex, @main), %{
          "backup" => %{
            "on" => "true",
            "adapter" => "native",
            "provider" => "openai_compatible",
            "endpoint" => "https://api.example.com/v1",
            "model" => "ds-flash",
            "command" => "ignored"
          }
        })["runtime_config"]

      assert rc["backup"] == %{
               "adapter" => "native",
               "provider" => "openai_compatible",
               "endpoint" => "https://api.example.com/v1",
               "model" => "ds-flash"
             }

      reloaded = HarnessSetup.from_agent(agent(:codex, @main, rc))
      assert reloaded["backup"]["model"] == "ds-flash"
    end

    test "a backup equal to the main runtime is refused (R39)" do
      main =
        agent(:codex, %{"model" => "gpt-5.4-mini", "base_url" => "https://api.example.com/v1"})

      assert {:error, %{"backup" => "The backup must differ from the main runtime."}} =
               save(main, %{
                 "backup" => %{
                   "on" => "true",
                   "adapter" => "codex",
                   "model" => "gpt-5.4-mini",
                   "endpoint" => "https://api.example.com/v1"
                 }
               })

      assert {:ok, _} =
               save(main, %{
                 "backup" => %{"on" => "true", "adapter" => "codex", "model" => "gpt-5.5"}
               })
    end

    test "a Native backup on another provider differs from a Native main" do
      main =
        agent(:native, %{"provider" => "anthropic", "model" => "m", "context_window" => 200_000})

      backup = %{"on" => "true", "adapter" => "native", "model" => "m"}

      assert {:error, %{"backup" => _}} =
               save(main, %{"backup" => Map.put(backup, "provider", "anthropic")})

      assert {:ok, _} = save(main, %{"backup" => Map.put(backup, "provider", "google")})
    end

    test "a backup on the main model keeps the main rates (R34)" do
      main = agent(:codex, @main, %{"pricing" => %{"gpt-5.4-mini" => @rates}})

      rc =
        save!(main, %{
          "backup" => %{
            "on" => "true",
            "adapter" => "openai_chat",
            "model" => "gpt-5.4-mini",
            "endpoint" => "https://api.example.com/v1",
            "rates" => %{"input_usd_per_mtok" => "9", "output_usd_per_mtok" => "9"}
          }
        })["runtime_config"]

      assert rc["pricing"] == %{"gpt-5.4-mini" => @rates}

      draft =
        main
        |> HarnessSetup.from_agent()
        |> HarnessSetup.put_params(%{
          "backup" => %{
            "on" => "true",
            "adapter" => "openai_chat",
            "model" => "qwen3.7-plus",
            "endpoint" => "https://api.example.com/v1"
          }
        })
        |> HarnessSetup.put_params(%{
          "backup" => %{"rates" => %{"input_usd_per_mtok" => "9", "output_usd_per_mtok" => "8"}}
        })

      {:ok, %{"runtime_config" => rc}} = HarnessSetup.to_attrs(main, draft)

      assert rc["pricing"]["qwen3.7-plus"] == %{
               "input_usd_per_mtok" => "9",
               "output_usd_per_mtok" => "8"
             }

      assert rc["pricing"]["gpt-5.4-mini"] == @rates
    end

    test "Claude Code model mismatch: default command refused, wrapper passes (R39)" do
      claude = agent(:claude_code, %{})

      assert {:error, %{"h.model" => message}} = save(claude, %{"h" => %{"model" => "gpt-5"}})
      assert message =~ "default `claude` command"
      assert {:ok, _} = save(claude, %{"h" => %{"model" => "gpt-5", "command" => "cz"}})

      codex = agent(:codex, @main)
      backup = %{"on" => "true", "adapter" => "claude_code", "model" => "gpt-5"}

      assert {:error, %{"backup.model" => _}} = save(codex, %{"backup" => backup})
      assert {:ok, _} = save(codex, %{"backup" => Map.put(backup, "command", "cm")})

      assert {:error, %{"h.model" => _}} = save(codex, %{"h" => %{"model" => "claude-opus-5-5"}})
    end

    test "a blank Claude Code command uses the server default command" do
      previous = Application.get_env(:cympho, :claude_code_command)
      Application.put_env(:cympho, :claude_code_command, "cz")

      on_exit(fn ->
        if previous,
          do: Application.put_env(:cympho, :claude_code_command, previous),
          else: Application.delete_env(:cympho, :claude_code_command)
      end)

      assert {:ok, _} = save(agent(:claude_code, %{}), %{"h" => %{"model" => "gpt-5"}})
    end
  end

  describe "Native context window default (spec 03 R2, R4)" do
    test "no stored window reads 256000 with no change line; a stored window is kept" do
      bare = agent(:native, %{"provider" => "anthropic", "model" => "m"})
      saved = HarnessSetup.from_agent(bare)

      assert saved["h"]["native"]["context_window"] == "256000"
      assert HarnessSetup.changes(saved, saved) == []

      stored =
        agent(:native, %{"provider" => "anthropic", "model" => "m", "context_window" => 400_000})

      assert HarnessSetup.from_agent(stored)["h"]["native"]["context_window"] == "400000"

      assert HarnessSetup.blank("native")["h"]["native"]["context_window"] == "256000"

      switched = agent(:codex, %{"model" => "gpt-5.5"}) |> HarnessSetup.from_agent()

      assert HarnessSetup.put_harness(switched, "native")["h"]["native"]["context_window"] ==
               "256000"
    end

    test "a stored Summarise at above the 256k default opens clamped, with no change line" do
      native = %{"preset" => "max_quality", "thinking" => "high", "summarize_at" => 300_000}

      saved =
        agent(:native, %{"provider" => "anthropic", "model" => "m", "native" => native})
        |> HarnessSetup.from_agent()

      assert saved["native"].summarize_at == 250_000

      assert HarnessSetup.changes(
               saved,
               HarnessSetup.put_params(saved, %{"native" => %{"thinking" => "high"}})
             ) == []
    end

    test "Max quality clamps Summarise at to 250k under the 256k default" do
      draft =
        "native"
        |> HarnessSetup.blank()
        |> HarnessSetup.put_params(%{"native" => %{"preset" => "max_quality"}})

      assert draft["native"].summarize_at == 250_000

      {:ok, attrs} =
        HarnessSetup.to_attrs(
          %Agent{},
          HarnessSetup.put_params(draft, %{"h" => %{"model" => "m"}})
        )

      assert attrs["config"]["native"]["summarize_at"] == 250_000
      assert attrs["config"]["context_window"] == 256_000
    end

    test "a cleared window is still refused (R6)" do
      draft =
        HarnessSetup.put_params(HarnessSetup.blank("native"), %{"h" => %{"context_window" => ""}})

      assert HarnessSetup.errors(draft)["h.context_window"] == "Type the window in tokens."
    end
  end

  describe "named API key (spec 03 R7, R8, R12)" do
    test "the name round-trips, shows in changes, and Default deletes it" do
      for {adapter, h} <- [
            {:native, %{"provider" => "anthropic", "model" => "m"}},
            {:claude_code, %{"command" => "cz"}},
            {:codex, %{"model" => "gpt-5.5"}},
            {:openai_chat, %{"endpoint" => "https://api.openai.com/v1", "model" => "m"}}
          ] do
        harness = to_string(adapter)

        start =
          agent(adapter, %{})
          |> HarnessSetup.from_agent()
          |> HarnessSetup.put_params(%{"harness" => harness, "h" => h})

        named =
          HarnessSetup.put_params(start, %{"h" => %{"api_key_secret" => "LLMOTIONS_API_KEY_2"}})

        assert %{label: "API key", from: "—", to: "LLMOTIONS_API_KEY_2"} in HarnessSetup.changes(
                 start,
                 named
               ),
               harness

        {:ok, attrs} = HarnessSetup.to_attrs(%Agent{}, named)
        assert attrs["config"]["api_key_secret"] == "LLMOTIONS_API_KEY_2", harness

        reloaded =
          HarnessSetup.from_agent(agent(adapter, attrs["config"], attrs["runtime_config"]))

        assert reloaded["h"][harness]["api_key_secret"] == "LLMOTIONS_API_KEY_2", harness

        assert HarnessSetup.readiness_input(reloaded).api_key_secret == "LLMOTIONS_API_KEY_2"

        default = HarnessSetup.put_params(reloaded, %{"h" => %{"api_key_secret" => ""}})
        {:ok, attrs} = HarnessSetup.to_attrs(agent(adapter, attrs["config"]), default)
        refute Map.has_key?(attrs["config"], "api_key_secret"), harness
        assert HarnessSetup.readiness_input(default).api_key_secret == nil
      end
    end

    test "a harness switch drops the name; Native's profile carries it" do
      native =
        agent(:native, %{"provider" => "anthropic", "model" => "m", "api_key_secret" => "MY_KEY"})

      draft = HarnessSetup.from_agent(native)

      assert HarnessSetup.readiness_input(draft).native_profile["api_key_secret"] == "MY_KEY"

      {:ok, attrs} =
        HarnessSetup.to_attrs(native, HarnessSetup.put_params(draft, %{"harness" => "cursor"}))

      refute Map.has_key?(attrs["config"], "api_key_secret")

      # Harnesses outside the four have no name.
      http = HarnessSetup.from_agent(agent(:http, %{"url" => "https://h.example.com"}))
      assert HarnessSetup.readiness_input(http).api_key_secret == nil
    end

    test "a name that is not an env name is refused" do
      draft =
        HarnessSetup.blank("codex")
        |> HarnessSetup.put_params(%{"h" => %{"model" => "m", "api_key_secret" => "bad name"}})

      assert HarnessSetup.errors(draft)["h.api_key_secret"] ==
               "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."

      assert HarnessSetup.errors(
               HarnessSetup.put_params(draft, %{"h" => %{"api_key_secret" => "+new"}})
             )["h.api_key_secret"]
    end

    test "key_choice?/1 and default_key_names/2" do
      for name <- ~w(LLMOTIONS_API_KEY GITHUB_TOKEN OPENAI_KEY DB_PASSWORD),
          do: assert(HarnessSetup.key_choice?(name), name)

      for name <- ["OPENAI_CHAT_ENDPOINT", "LLMOTIONS_BASE_URL", "", nil],
          do: refute(HarnessSetup.key_choice?(name), inspect(name))

      assert HarnessSetup.default_key_names("native", %{"provider" => "anthropic"}) ==
               ["ANTHROPIC_API_KEY"]

      assert hd(
               HarnessSetup.default_key_names("native", %{
                 "provider" => "openai_compatible",
                 "endpoint" => "https://cli.llmotions.com/v1"
               })
             ) == "LLMOTIONS_API_KEY"

      assert HarnessSetup.default_key_names("claude_code", %{}) == ["ANTHROPIC_API_KEY"]
      assert HarnessSetup.default_key_names("codex", %{}) == ["OPENAI_API_KEY", "CODEX_API_KEY"]

      assert hd(
               HarnessSetup.default_key_names("openai_chat", %{
                 "endpoint" => "https://cli.llmotions.com/v1"
               })
             ) == "LLMOTIONS_API_KEY"

      assert HarnessSetup.default_key_names("openclaw", %{}) == []
      assert HarnessSetup.default_key_names(nil, nil) == []
    end
  end

  describe "connections (spec 03 R22-R25)" do
    @llm "https://cli.llmotions.com/v1/chat/completions"
    @shared ["LLMOTIONS_API_KEY"]

    defp company_agent(name, adapter, config, opts \\ []) do
      %Agent{
        id: Keyword.get(opts, :id, name),
        name: name,
        adapter: adapter,
        config: config,
        runtime_config: Keyword.get(opts, :rc, %{}),
        governance_status: Keyword.get(opts, :status, "active"),
        updated_at: DateTime.from_unix!(Keyword.get(opts, :at, 0))
      }
    end

    defp compat(window \\ 400_000) do
      %{
        "provider" => "openai_compatible",
        "endpoint" => @llm,
        "model" => "muse-ember-1.1",
        "context_window" => window,
        "api_key_secret" => "LLMOTIONS_API_KEY"
      }
    end

    test "agents equal but the window are one connection, with the latest window" do
      [c] =
        HarnessSetup.connections(
          [
            company_agent("CEO", :native, compat(400_000), at: 10),
            company_agent("Dev", :native, compat(128_000), at: 20)
          ],
          nil,
          @shared
        )

      assert c.harness == "native"
      assert c.agents == ["Dev", "CEO"]
      assert c.label == "cli.llmotions.com · muse-ember-1.1 · LLMOTIONS_API_KEY"
      assert "c" <> _ = c.id

      assert c.fields == %{
               "provider" => "openai_compatible",
               "endpoint" => @llm,
               "model" => "muse-ember-1.1",
               "context_window" => "128000",
               "api_key_secret" => "LLMOTIONS_API_KEY"
             }
    end

    test "order is most agents, then latest; at most 6 per harness" do
      agents =
        [
          company_agent("A", :codex, %{"model" => "solo-old"}, at: 1),
          company_agent("B", :codex, %{"model" => "pair"}, at: 2),
          company_agent("C", :codex, %{"model" => "pair"}, at: 3),
          company_agent("D", :codex, %{"model" => "solo-new"}, at: 9)
        ] ++
          for(
            i <- 1..7,
            do:
              company_agent(
                "O#{i}",
                :openai_chat,
                %{"endpoint" => "https://api.openai.com/v1", "model" => "m#{i}"},
                at: i
              )
          )

      cs = HarnessSetup.connections(agents, nil, @shared)
      codex = for c <- cs, c.harness == "codex", do: c.fields["model"]
      assert codex == ["pair", "solo-new", "solo-old"]

      chat = for c <- cs, c.harness == "openai_chat", do: c.fields["model"]
      assert chat == ~w(m7 m6 m5 m4 m3 m2)
    end

    test "leaves out self, terminated, other harnesses, blank and credential URLs" do
      agents = [
        company_agent("Self", :native, compat(), id: "self"),
        company_agent("Gone", :codex, %{"model" => "x"}, status: "terminated"),
        company_agent("Cursor", :cursor, %{"model" => "auto"}),
        company_agent("Http", :http, %{"url" => "https://h.example.com"}),
        company_agent("Blank", :codex, %{}),
        company_agent("Claude", :claude_code, %{}),
        company_agent("Claude2", :claude_code, %{"command" => "claude"}),
        company_agent("Userinfo", :codex, %{
          "model" => "m",
          "base_url" => "https://u:p@x.example.com/v1"
        }),
        company_agent("Query", :openai_chat, %{
          "endpoint" => "https://x.example.com/v1?key=abc",
          "model" => "m"
        }),
        company_agent("Wrapper", :claude_code, %{"command" => "cz"})
      ]

      assert [%{agents: ["Wrapper"], harness: "claude_code"} = c] =
               HarnessSetup.connections(agents, "self", @shared)

      assert c.fields == %{
               "command" => "cz",
               "model" => "",
               "base_url" => "",
               "api_key_secret" => ""
             }

      assert c.label == "cz"
    end

    test "Native Anthropic shows the provider label; Claude Code reads its env model" do
      cs =
        HarnessSetup.connections(
          [
            company_agent("A", :native, %{
              "provider" => "anthropic",
              "model" => "claude-sonnet-5-5"
            }),
            company_agent("B", :claude_code, %{"command" => "cz"},
              rc: %{
                "env" => %{
                  "ANTHROPIC_MODEL" => "glm-5",
                  "ANTHROPIC_BASE_URL" => "https://gw.example.com",
                  "FOO_TOKEN" => "x"
                }
              }
            )
          ],
          nil,
          @shared
        )

      native = Enum.find(cs, &(&1.harness == "native"))
      assert native.label == "Anthropic · claude-sonnet-5-5"
      assert native.fields["context_window"] == "256000"
      assert native.fields["endpoint"] == ""

      claude = Enum.find(cs, &(&1.harness == "claude_code"))
      assert claude.label == "cz · gw.example.com · glm-5"
      assert claude.fields["model"] == "glm-5"
    end

    test "never carries key values, tokens, headers or env rows" do
      agents = [
        company_agent(
          "Sentinel",
          :openai_chat,
          %{
            "endpoint" => "https://api.openai.com/v1",
            "model" => "m",
            "api_key" => "sk-SENTINEL",
            "auth_token" => "sk-SENTINEL",
            "headers" => %{"Authorization" => "Bearer sk-SENTINEL"},
            "reasoning_effort" => "high"
          },
          rc: %{"env" => %{"FOO_TOKEN" => "sk-SENTINEL2"}}
        ),
        company_agent(
          "Claude",
          :claude_code,
          %{"command" => "cz", "api_key" => "sk-SENTINEL"},
          rc: %{"env" => %{"FOO_TOKEN" => "sk-SENTINEL2", "ANTHROPIC_API_KEY" => "sk-SENTINEL"}}
        ),
        company_agent("Http", :http, %{
          "url" => "https://h.example.com",
          "auth_token" => "sk-SENTINEL",
          "headers" => %{"x-api-key" => "sk-SENTINEL"}
        })
      ]

      cs = HarnessSetup.connections(agents, nil, @shared)
      assert length(cs) == 2
      refute inspect(cs) =~ "SENTINEL"
      refute inspect(cs) =~ "high"

      allowed = %{
        "openai_chat" => ~w(endpoint model api_key_secret),
        "claude_code" => ~w(command model base_url api_key_secret)
      }

      for c <- cs, do: assert(Enum.sort(Map.keys(c.fields)) == Enum.sort(allowed[c.harness]))
    end

    test "a key name outside shared_keys (another agent's own secret) is copied blank" do
      own = %{"model" => "gpt-5.4-mini", "api_key_secret" => "A_OWN_KEY"}

      agents = [
        company_agent("A", :codex, own, at: 2),
        company_agent("B", :codex, %{"model" => "gpt-5.4-mini"}, at: 1)
      ]

      assert [c] = HarnessSetup.connections(agents, nil, @shared)
      assert c.fields["api_key_secret"] == ""
      assert c.agents == ["A", "B"]
      assert c.label == "gpt-5.4-mini"

      assert [c] = HarnessSetup.connections(Enum.take(agents, 1), nil, ["A_OWN_KEY"])
      assert c.fields["api_key_secret"] == "A_OWN_KEY"
    end

    test "put_connection replaces stale fields, moves rates and clamps Summarise at" do
      [c] =
        HarnessSetup.connections([company_agent("CEO", :native, compat(128_000))], nil, @shared)

      pricing = %{"muse-ember-1.1" => @rates}

      draft =
        agent(:codex, %{"model" => "gpt-5.5"}, %{"pricing" => pricing})
        |> HarnessSetup.from_agent()
        |> HarnessSetup.put_harness("native")
        |> HarnessSetup.put_params(%{
          "h" => %{"endpoint" => "https://stale.example.com/v1", "model" => "typed"},
          "native" => %{"preset" => "max_quality"}
        })

      assert draft["native"].summarize_at == 250_000

      used = HarnessSetup.put_connection(draft, c)
      h = used["h"]["native"]

      assert h["endpoint"] == @llm
      assert h["model"] == "muse-ember-1.1"
      assert h["provider"] == "openai_compatible"
      assert h["api_key_secret"] == "LLMOTIONS_API_KEY"
      assert h["context_window"] == "128000"
      assert used["native"].summarize_at == 120_000
      assert used["rates"] == @rates
      # D20: a level the new provider takes is kept.
      assert used["native"].thinking == "high"
    end

    test "prefill_connection fills a blank draft, never a typed model or another harness" do
      cs = HarnessSetup.connections([company_agent("CEO", :native, compat())], nil, @shared)

      filled = HarnessSetup.prefill_connection(HarnessSetup.blank("native"), cs)
      assert filled["h"]["native"]["model"] == "muse-ember-1.1"
      assert filled["h"]["native"]["context_window"] == "400000"

      typed =
        HarnessSetup.blank("native") |> HarnessSetup.put_params(%{"h" => %{"model" => "mine"}})

      assert HarnessSetup.prefill_connection(typed, cs) == typed

      codex = HarnessSetup.blank("codex")
      assert HarnessSetup.prefill_connection(codex, cs) == codex

      assert HarnessSetup.prefill_connection(HarnessSetup.blank("native"), []) ==
               HarnessSetup.blank("native")
    end
  end

  describe "reasoning effort (spec 03 R27-R30)" do
    test "Claude Code stores it as env, Codex and OpenAI Chat in config; Default stores nothing" do
      claude = agent(:claude_code, %{"command" => "cz"}, %{"env" => %{"FOO" => "1"}})
      attrs = save!(claude, %{"h" => %{"effort" => "max"}})

      assert attrs["runtime_config"]["env"] == %{
               "FOO" => "1",
               "CLAUDE_CODE_EFFORT_LEVEL" => "max"
             }

      refute Map.has_key?(attrs["config"], "reasoning_effort")

      reloaded =
        HarnessSetup.from_agent(agent(:claude_code, attrs["config"], attrs["runtime_config"]))

      assert reloaded["h"]["claude_code"]["effort"] == "max"
      assert reloaded["env"] == %{"FOO" => "1"}

      assert [%{label: "Effort", from: "max", to: "—"}] =
               HarnessSetup.changes(
                 reloaded,
                 HarnessSetup.put_params(reloaded, %{"h" => %{"effort" => ""}})
               )

      for adapter <- [:codex, :openai_chat] do
        base = %{"model" => "m", "endpoint" => "https://api.openai.com/v1"}
        attrs = save!(agent(adapter, base), %{"h" => %{"effort" => "high"}})
        assert attrs["config"]["reasoning_effort"] == "high", inspect(attrs)

        saved = HarnessSetup.from_agent(agent(adapter, attrs["config"]))
        assert saved["h"][to_string(adapter)]["effort"] == "high"

        cleared = save!(agent(adapter, attrs["config"]), %{"h" => %{"effort" => ""}})
        refute Map.has_key?(cleared["config"], "reasoning_effort"), inspect(adapter)
      end

      fresh = HarnessSetup.from_agent(agent(:codex, %{"model" => "m"}))

      assert [%{label: "Effort", from: "—", to: "high"}] =
               HarnessSetup.changes(
                 fresh,
                 HarnessSetup.put_params(fresh, %{"h" => %{"effort" => "high"}})
               )
    end

    test "an env row with the effort name is read; a new one is refused; a switch drops it" do
      claude = agent(:claude_code, %{}, %{"env" => %{"CLAUDE_CODE_EFFORT_LEVEL" => "low"}})
      draft = HarnessSetup.from_agent(claude)
      assert draft["h"]["claude_code"]["effort"] == "low"
      assert draft["env"] == %{}

      assert {:error,
              %{"env" => "CLAUDE_CODE_EFFORT_LEVEL comes from the Model card. Remove this row."}} =
               save(claude, %{"env" => %{"CLAUDE_CODE_EFFORT_LEVEL" => "high"}})

      codex = agent(:codex, %{"model" => "m", "reasoning_effort" => "high"})
      attrs = save!(codex, %{"harness" => "cursor", "h" => %{"model" => "auto"}})
      refute Map.has_key?(attrs["config"], "reasoning_effort")
    end

    test "levels per harness; a value outside them is refused" do
      assert HarnessSetup.effort_levels("claude_code") == ~w(low medium high xhigh max)
      assert HarnessSetup.effort_levels("codex") == ~w(low medium high xhigh max)
      assert HarnessSetup.effort_levels("openai_chat") == ~w(low medium high)
      assert HarnessSetup.effort_levels("native") == []

      assert {:error, %{"h.effort" => "Pick one of the levels shown."}} =
               save(agent(:codex, %{"model" => "m"}), %{"h" => %{"effort" => "ultra"}})

      assert {:error, %{"h.effort" => _}} =
               save(
                 agent(:openai_chat, %{"endpoint" => "https://api.openai.com/v1", "model" => "m"}),
                 %{
                   "h" => %{"effort" => "max"}
                 }
               )
    end

    test "Native thinking: Off falls back to Provider default where it is not offered" do
      anthropic =
        agent(:native, %{
          "provider" => "anthropic",
          "model" => "m",
          "native" => %{"thinking" => "off"}
        })

      draft = HarnessSetup.from_agent(anthropic)
      assert draft["native"].thinking == "off"

      # The form re-posts the old seg value with the new provider.
      moved =
        HarnessSetup.put_params(draft, %{
          "h" => %{"provider" => "openai_compatible", "endpoint" => @llm},
          "native" => %{"thinking" => "off"}
        })

      assert moved["native"].thinking == "auto"

      # D20/R29: a level the new provider takes is kept.
      medium =
        HarnessSetup.put_params(HarnessSetup.blank("native"), %{
          "h" => %{"provider" => "google"},
          "native" => %{"thinking" => "medium"}
        })

      assert medium["native"].thinking == "medium"

      openai_off =
        agent(:native, %{
          "provider" => "openai",
          "model" => "m",
          "native" => %{"thinking" => "off"}
        })

      saved = HarnessSetup.from_agent(openai_off)
      assert saved["native"].thinking == "auto"
      assert HarnessSetup.changes(saved, saved) == []

      assert %{label: "Thinking", from: "Provider default", to: "High"} in HarnessSetup.changes(
               saved,
               HarnessSetup.put_params(saved, %{"native" => %{"thinking" => "high"}})
             )
    end
  end

  describe "prefill_from_profile/1 (R26)" do
    test "process-codex selects Custom command with the Codex template values" do
      draft = HarnessSetup.prefill_from_profile("process-codex")

      assert draft["harness"] == "process"
      h = draft["h"]["process"]
      assert h["template"] == "codex"
      assert h["command"] == "codex"
      assert h["model"] == "gpt-5.4-mini"
      assert h["args"] == RuntimeOptions.process_defaults("codex")["args"]
      assert draft["rates"] == @no_rates

      {:ok, attrs} = HarnessSetup.to_attrs(%Agent{}, draft)
      assert attrs["adapter"] == "process"
      assert attrs["config"]["process_preset"] == "codex"
      refute Map.has_key?(attrs["runtime_config"], "profile_id")
      refute Map.has_key?(attrs["runtime_config"], "pricing")
      assert attrs["max_concurrent_jobs"] == 3
    end

    test "an unknown, custom or nil id gives nil, so Hire uses its own default draft" do
      for id <- ["nope", "custom", "", nil],
          do: assert(HarnessSetup.prefill_from_profile(id) == nil, inspect(id))
    end
  end
end
