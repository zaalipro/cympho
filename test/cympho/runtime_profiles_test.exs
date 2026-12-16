defmodule Cympho.RuntimeProfilesTest do
  use Cympho.DataCase, async: true

  alias Cympho.Adapters.RuntimeOptions
  alias Cympho.RuntimeProfiles

  describe "catalog" do
    test "normalizes unknown profile ids to custom" do
      assert RuntimeProfiles.normalize_id(nil) == "custom"
      assert RuntimeProfiles.normalize_id("") == "custom"
      assert RuntimeProfiles.normalize_id("missing") == "custom"
    end

    test "exposes adapter defaults for built-in profiles" do
      profile = RuntimeProfiles.get!("codex-gpt-5.5")

      assert profile.adapter == "codex"
      assert profile.config["provider"] == "openai-codex"
      assert profile.config["model"] == "gpt-5.5"
    end

    test "exposes non-secret DashScope Qwen defaults" do
      profile = RuntimeProfiles.get!("openai-chat-qwen-dashscope")

      assert profile.adapter == "openai_chat"
      assert profile.config["model"] == "qwen3.7-plus"

      assert profile.config["endpoint"] ==
               "https://dashscope.aliyuncs.com/compatible-mode/v1"

      assert profile.description =~ "Add DASHSCOPE_API_KEY"
      assert profile.description =~ "accepted aliases"
      refute Map.has_key?(profile.config, "api_key")
    end

    test "exposes non-secret low-cost DashScope Qwen flash defaults" do
      profile = RuntimeProfiles.get!("openai-chat-qwen-dashscope-flash")

      assert profile.adapter == "openai_chat"
      assert profile.posture == "Low-cost gateway"
      assert profile.config["model"] == "qwen3.6-flash"

      assert profile.config["endpoint"] ==
               "https://dashscope.aliyuncs.com/compatible-mode/v1"

      assert profile.description =~ "cheap CEO smoke tests"
      assert profile.description =~ "Add DASHSCOPE_API_KEY"
      refute Map.has_key?(profile.config, "api_key")
    end

    test "exposes non-secret DashScope international Qwen defaults" do
      profile = RuntimeProfiles.get!("openai-chat-qwen-dashscope-intl")

      assert profile.adapter == "openai_chat"
      assert profile.config["model"] == "qwen3.7-plus"

      assert profile.config["endpoint"] ==
               "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"

      refute Map.has_key?(profile.config, "api_key")
    end

    test "exposes non-secret LLMotions defaults" do
      profile = RuntimeProfiles.get!("openai-chat-llmotions-gemma")

      assert profile.adapter == "openai_chat"
      assert profile.posture == "Low-cost gateway"
      assert profile.config["model"] == "gemma-4-31b"
      assert profile.config["endpoint"] == "https://cli.llmotions.com/v1"
      assert profile.description =~ "LLMOTIONS_API_KEY"
      refute Map.has_key?(profile.config, "api_key")

      assert RuntimeProfiles.get!("openai-chat-llmotions-gemini-flash-low").config["model"] ==
               "gemini-3.5-flash-low"

      assert RuntimeProfiles.get!("openai-chat-llmotions-gemini-flash").config["model"] ==
               "gemini-3.5-flash"
    end

    test "resolves selected agent profile from runtime_config" do
      agent = %{
        runtime_config: %{"profile_id" => "claude-cm"},
        config: %{"runtime_profile_id" => "codex-mini"}
      }

      assert RuntimeProfiles.from_agent(agent) == "claude-cm"
    end

    test "resolves an explicit fallback list, dropping unknown and custom ids" do
      agent = %{
        runtime_config: %{
          "profile_id" => "codex-gpt-5.5",
          "fallback_profile_ids" => ["openai-chat-qwen-dashscope-flash", "missing", "custom"]
        },
        config: %{}
      }

      assert RuntimeProfiles.fallback_profile_ids(agent) == ["openai-chat-qwen-dashscope-flash"]
    end

    test "honours a list under config.fallback_profiles when earlier keys are missing" do
      agent = %{
        runtime_config: %{"profile_id" => "codex-gpt-5.5"},
        config: %{"fallback_profiles" => ["openai-chat-qwen-dashscope-flash"]}
      }

      assert RuntimeProfiles.fallback_profile_ids(agent) == ["openai-chat-qwen-dashscope-flash"]
    end

    test "has no default fallback chain for any profile" do
      for %{id: id} <- RuntimeProfiles.all() do
        agent = %{runtime_config: %{"profile_id" => id}, config: %{"runtime_profile_id" => id}}
        assert RuntimeProfiles.fallback_profile_ids(agent) == []
      end
    end

    test "process runtime options expose researched CLI presets" do
      preset_values =
        RuntimeOptions.process_preset_options()
        |> Enum.map(fn {_label, value} -> value end)

      assert "antigravity" in preset_values
      assert "kimi_code" in preset_values
      assert "cline" in preset_values
      assert "gemini" in preset_values
      assert "aider" in preset_values
      assert "opencode" in preset_values

      assert RuntimeOptions.process_defaults("kimi_code")["prompt_arg_template"] == [
               "-p",
               "{{prompt}}",
               "--output-format",
               "stream-json"
             ]

      assert RuntimeOptions.process_defaults("cline")["args"] == ["--json"]

      assert RuntimeOptions.process_defaults("opencode")["args"] == [
               "run",
               "--format",
               "json",
               "--quiet"
             ]
    end

    test "process-codex profile keeps its Codex template" do
      assert RuntimeProfiles.get!("process-codex").config["model"] == "gpt-5.4-mini"

      assert RuntimeProfiles.get!("process-codex").config["args"] ==
               [
                 "exec",
                 "--sandbox",
                 "workspace-write",
                 "--skip-git-repo-check",
                 "--color",
                 "never",
                 "--json"
               ]

      assert RuntimeProfiles.get!("process-codex").config["timeout_sec"] == 1200
    end
  end

  describe "backup_profile/1" do
    @routing_keys ~w(model endpoint base_url command provider process_preset args cwd
      context_window model_arg_template prompt_arg_template prompt_stdin model_env_key url
      method headers agent_runtime harness_id mode force headless reasoning_effort)

    test "is nil without a backup, with a blank or unknown adapter, or without runtime_config" do
      assert RuntimeProfiles.backup_profile(%{config: %{}, runtime_config: %{}}) == nil
      assert RuntimeProfiles.backup_profile(%{config: %{}, runtime_config: nil}) == nil
      assert RuntimeProfiles.backup_profile(backup_agent(nil)) == nil
      assert RuntimeProfiles.backup_profile(backup_agent(%{"adapter" => ""})) == nil
      assert RuntimeProfiles.backup_profile(backup_agent(%{"adapter" => "process"})) == nil
    end

    test "routes Codex to base_url and resets every other routing key" do
      profile =
        RuntimeProfiles.backup_profile(
          backup_agent(%{
            "adapter" => "codex",
            "model" => "gpt-5.4-mini",
            "endpoint" => "https://gateway.example.com/v1",
            "command" => "ignored",
            "provider" => "ignored"
          })
        )

      assert %{id: "backup", name: "Codex · gpt-5.4-mini", adapter: "codex"} = profile
      assert profile.runtime_config == %{"env" => %{}}
      assert Enum.sort(Map.keys(profile.config)) == Enum.sort(@routing_keys)

      assert Map.reject(profile.config, fn {_key, value} -> is_nil(value) end) == %{
               "model" => "gpt-5.4-mini",
               "base_url" => "https://gateway.example.com/v1"
             }
    end

    test "puts Claude Code's model and base URL in env, never in config" do
      profile =
        RuntimeProfiles.backup_profile(
          backup_agent(%{
            "adapter" => "claude_code",
            "model" => "claude-haiku-4-5",
            "endpoint" => "https://claude-gateway.example.com",
            "command" => "cz"
          })
        )

      assert profile.name == "Claude Code · claude-haiku-4-5"
      assert profile.adapter == "claude_code"
      assert profile.config["command"] == "cz"
      assert profile.config["model"] == nil
      assert profile.config["base_url"] == nil

      assert profile.runtime_config == %{
               "env" => %{
                 "ANTHROPIC_MODEL" => "claude-haiku-4-5",
                 "ANTHROPIC_BASE_URL" => "https://claude-gateway.example.com"
               }
             }
    end

    test "omits blank Claude Code values instead of sending empty env" do
      profile =
        RuntimeProfiles.backup_profile(
          backup_agent(%{"adapter" => "claude_code", "model" => " ", "endpoint" => ""})
        )

      assert profile.name == "Claude Code"
      assert profile.runtime_config == %{"env" => %{}}
      assert profile.config["command"] == nil
    end

    test "carries the Native provider, endpoint and model" do
      profile =
        RuntimeProfiles.backup_profile(
          backup_agent(%{
            "adapter" => "native",
            "provider" => "openai_compatible",
            "endpoint" => "https://llm.example.com/v1",
            "model" => "qwen3.7-plus"
          })
        )

      assert profile.name == "Native agent · qwen3.7-plus"

      assert Map.reject(profile.config, fn {_key, value} -> is_nil(value) end) == %{
               "provider" => "openai_compatible",
               "endpoint" => "https://llm.example.com/v1",
               "model" => "qwen3.7-plus"
             }

      assert Map.has_key?(profile.config, "context_window")
    end

    test "routes OpenAI Chat by endpoint and model" do
      profile =
        RuntimeProfiles.backup_profile(
          backup_agent(%{
            "adapter" => "openai_chat",
            "endpoint" => "https://chat.example.com/v1",
            "model" => "qwen3.6-flash"
          })
        )

      assert profile.name == "OpenAI Chat · qwen3.6-flash"

      assert Map.reject(profile.config, fn {_key, value} -> is_nil(value) end) == %{
               "endpoint" => "https://chat.example.com/v1",
               "model" => "qwen3.6-flash"
             }
    end
  end

  defp backup_agent(backup),
    do: %{config: %{}, runtime_config: %{"profile_id" => "codex-gpt-5.5", "backup" => backup}}
end
