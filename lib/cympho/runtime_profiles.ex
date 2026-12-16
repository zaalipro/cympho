defmodule Cympho.RuntimeProfiles do
  @moduledoc """
  Built-in runtime profile data, no longer shown in the UI.

  It backs the Hire `?runtime_profile_id=` deep-link prefill, resolves legacy
  explicit fallback lists (`fallback_profile_ids/1`), and reads the typed
  backup runtime (`backup_profile/1`). Saves no longer store a profile id;
  `from_agent/1` only reads one left on older agents.
  """

  @custom_id "custom"
  @backup_titles %{
    "claude_code" => "Claude Code",
    "codex" => "Codex",
    "native" => "Native agent",
    "openai_chat" => "OpenAI Chat"
  }
  @backup_routing_keys ~w(model endpoint base_url command provider process_preset args cwd
    context_window model_arg_template prompt_arg_template prompt_stdin model_env_key url method
    headers agent_runtime harness_id mode force headless reasoning_effort)

  # OpenAI standard-tier list price, developers.openai.com/api/docs/models/gpt-5.4-mini,
  # checked 2026-10-19; regional processing adds 10%.
  @gpt_5_4_mini_pricing %{
    "gpt-5.4-mini" => %{
      "input_usd_per_mtok" => "0.75",
      "cached_input_usd_per_mtok" => "0.075",
      "output_usd_per_mtok" => "4.50"
    }
  }

  def custom_id, do: @custom_id

  def all do
    [
      %{
        id: @custom_id,
        name: "Custom adapter config",
        adapter: nil,
        posture: "Manual",
        description: "Use the adapter fields below without applying a runtime profile.",
        config: %{},
        runtime_config: %{}
      },
      %{
        id: "claude-cz",
        name: "Claude-compatible via cz",
        adapter: "claude_code",
        posture: "Low-cost wrapper",
        description: "Runs Claude Code through the cz wrapper. Good for Z.AI-compatible routing.",
        config: %{"command" => "cz"},
        runtime_config: %{}
      },
      %{
        id: "claude-cm",
        name: "Claude-compatible via cm",
        adapter: "claude_code",
        posture: "Low-cost wrapper",
        description:
          "Runs Claude Code through the cm wrapper. Good for MiniMax-compatible routing.",
        config: %{"command" => "cm"},
        runtime_config: %{}
      },
      %{
        id: "claude-qwen-dashscope",
        name: "Claude-compatible Qwen DashScope",
        adapter: "claude_code",
        posture: "Gateway",
        description:
          "Legacy Claude CLI route for providers that speak Anthropic-style messages. Use the OpenAI Chat Qwen profile for /chat/completions endpoints.",
        config: %{"command" => "claude"},
        runtime_config: %{
          "env" => %{
            "ANTHROPIC_MODEL" => "qwen3.7-plus",
            "ANTHROPIC_BASE_URL" => "https://dashscope.aliyuncs.com/compatible-mode/v1"
          }
        }
      },
      %{
        id: "openai-chat-qwen-dashscope-flash",
        name: "OpenAI Chat Qwen DashScope Flash",
        adapter: "openai_chat",
        posture: "Low-cost gateway",
        description:
          "Calls DashScope compatible-mode chat completions directly with qwen3.6-flash for cheap CEO smoke tests. Add DASHSCOPE_API_KEY in Secrets before execution; OPENAI_API_KEY and ANTHROPIC_API_KEY remain accepted aliases for compatible gateways.",
        config: %{
          "endpoint" => "https://dashscope.aliyuncs.com/compatible-mode/v1",
          "model" => "qwen3.6-flash"
        },
        runtime_config: %{}
      },
      %{
        id: "openai-chat-qwen-dashscope",
        name: "OpenAI Chat Qwen DashScope",
        adapter: "openai_chat",
        posture: "Gateway",
        description:
          "Calls DashScope compatible-mode chat completions directly with qwen3.7-plus for stronger CEO planning. Add DASHSCOPE_API_KEY in Secrets before execution; OPENAI_API_KEY and ANTHROPIC_API_KEY remain accepted aliases for compatible gateways.",
        config: %{
          "endpoint" => "https://dashscope.aliyuncs.com/compatible-mode/v1",
          "model" => "qwen3.7-plus"
        },
        runtime_config: %{}
      },
      %{
        id: "openai-chat-qwen-dashscope-intl",
        name: "OpenAI Chat Qwen DashScope Intl",
        adapter: "openai_chat",
        posture: "Gateway",
        description:
          "Calls DashScope International compatible-mode chat completions directly. Add DASHSCOPE_API_KEY or OPENAI_API_KEY in Secrets before execution.",
        config: %{
          "endpoint" => "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
          "model" => "qwen3.7-plus"
        },
        runtime_config: %{}
      },
      %{
        id: "openai-chat-llmotions-gemma",
        name: "OpenAI Chat LLMotions Gemma",
        adapter: "openai_chat",
        posture: "Low-cost gateway",
        description:
          "Calls LLMotions OpenAI-compatible chat completions with gemma-4-31b for CEO/CTO smoke tests. Add LLMOTIONS_API_KEY in Secrets before execution; OPENAI_API_KEY remains accepted as a compatible-gateway alias.",
        config: %{
          "endpoint" => "https://cli.llmotions.com/v1",
          "model" => "gemma-4-31b"
        },
        runtime_config: %{}
      },
      %{
        id: "openai-chat-llmotions-gemini-flash-low",
        name: "OpenAI Chat LLMotions Gemini Flash Low",
        adapter: "openai_chat",
        posture: "Low-cost gateway",
        description:
          "Calls LLMotions OpenAI-compatible chat completions with gemini-3.5-flash-low for cheap governance and routing smoke tests. Add LLMOTIONS_API_KEY in Secrets before execution.",
        config: %{
          "endpoint" => "https://cli.llmotions.com/v1",
          "model" => "gemini-3.5-flash-low"
        },
        runtime_config: %{}
      },
      %{
        id: "openai-chat-llmotions-gemini-flash",
        name: "OpenAI Chat LLMotions Gemini Flash",
        adapter: "openai_chat",
        posture: "Gateway",
        description:
          "Calls LLMotions OpenAI-compatible chat completions with gemini-3.5-flash for stronger CEO/CTO planning turns. Add LLMOTIONS_API_KEY in Secrets before execution.",
        config: %{
          "endpoint" => "https://cli.llmotions.com/v1",
          "model" => "gemini-3.5-flash"
        },
        runtime_config: %{}
      },
      %{
        id: "codex-gpt-5.5",
        name: "Codex GPT-5.5",
        adapter: "codex",
        posture: "Highest reasoning",
        description: "Uses Codex CLI with GPT-5.5 for difficult engineering and review work.",
        config: %{"provider" => "openai-codex", "model" => "gpt-5.5"},
        runtime_config: %{}
      },
      %{
        id: "codex-mini",
        name: "Codex mini",
        adapter: "codex",
        posture: "Fast/cheap",
        description: "Uses Codex CLI with a smaller model for routine changes and QA passes.",
        config: %{
          "provider" => "openai-codex",
          "model" => "gpt-5.4-mini",
          "pricing" => @gpt_5_4_mini_pricing
        },
        runtime_config: %{}
      },
      %{
        id: "cursor-auto",
        name: "Cursor auto",
        adapter: "cursor",
        posture: "Local account",
        description: "Uses Cursor's agent CLI and lets Cursor pick the model from the account.",
        config: %{"command" => "agent", "model" => "auto"},
        runtime_config: %{}
      },
      %{
        id: "openclaw-zai",
        name: "OpenClaw Z.AI",
        adapter: "openclaw",
        posture: "Gateway",
        description: "Routes through OpenClaw with the Z.AI provider profile.",
        config: %{
          "provider" => "zai",
          "model" => "zai/glm-4.7",
          "agent_runtime" => "subagent"
        },
        runtime_config: %{}
      },
      %{
        id: "openclaw-minimax",
        name: "OpenClaw MiniMax",
        adapter: "openclaw",
        posture: "Gateway",
        description: "Routes through OpenClaw with a MiniMax provider profile.",
        config: %{
          "provider" => "minimax",
          "model" => "minimax/MiniMax-M2.7-highspeed",
          "agent_runtime" => "subagent"
        },
        runtime_config: %{}
      },
      %{
        id: "process-codex",
        name: "Process Codex CLI",
        adapter: "process",
        posture: "Local process",
        description: "Runs Codex as a generic process adapter with lower-cost model forwarding.",
        config:
          Map.merge(Cympho.Adapters.RuntimeOptions.process_defaults("codex"), %{
            "process_preset" => "codex",
            "model" => "gpt-5.4-mini",
            "pricing" => @gpt_5_4_mini_pricing
          }),
        runtime_config: %{}
      },
      %{
        id: "native-claude-sonnet",
        name: "Native: Claude Sonnet 5.5",
        adapter: "native",
        posture: "Recommended",
        description:
          "Runs inside Cympho with Claude Sonnet 5.5. Needs ANTHROPIC_API_KEY in Settings > Secrets.",
        config: %{
          "provider" => "anthropic",
          "model" => "claude-sonnet-5-5",
          "context_window" => 1_000_000,
          "pricing" => %{
            "claude-sonnet-5-5" => %{
              "input_usd_per_mtok" => "2.00",
              "cached_input_usd_per_mtok" => "0.10",
              "output_usd_per_mtok" => "10.00"
            }
          }
        },
        runtime_config: %{}
      },
      %{
        id: "native-claude-haiku",
        name: "Native: Claude Haiku 5.5",
        adapter: "native",
        posture: "Low cost",
        description:
          "Runs inside Cympho with Claude Haiku 5.5. Needs ANTHROPIC_API_KEY in Settings > Secrets.",
        config: %{
          "provider" => "anthropic",
          "model" => "claude-haiku-5-5",
          "context_window" => 1_000_000,
          "pricing" => %{
            "claude-haiku-5-5" => %{
              "input_usd_per_mtok" => "0.50",
              "cached_input_usd_per_mtok" => "0.05",
              "output_usd_per_mtok" => "2.50"
            }
          }
        },
        runtime_config: %{}
      },
      %{
        id: "native-claude-opus",
        name: "Native: Claude Opus 5.5",
        adapter: "native",
        posture: "Highest quality",
        description:
          "Runs inside Cympho with Claude Opus 5.5. Needs ANTHROPIC_API_KEY in Settings > Secrets.",
        config: %{
          "provider" => "anthropic",
          "model" => "claude-opus-5-5",
          "context_window" => 1_000_000,
          "pricing" => %{
            "claude-opus-5-5" => %{
              "input_usd_per_mtok" => "4.00",
              "cached_input_usd_per_mtok" => "0.20",
              "output_usd_per_mtok" => "20.00"
            }
          }
        },
        runtime_config: %{}
      },
      %{
        id: "native-openai-responses",
        name: "Native: OpenAI GPT-5.4 mini",
        adapter: "native",
        posture: "OpenAI",
        description:
          "Runs inside Cympho with OpenAI GPT-5.4 mini. Needs OPENAI_API_KEY in Settings > Secrets.",
        config: %{
          "provider" => "openai",
          "model" => "gpt-5.4-mini",
          "context_window" => 400_000,
          "pricing" => @gpt_5_4_mini_pricing
        },
        runtime_config: %{}
      },
      %{
        id: "native-google-gemini",
        name: "Native: Gemini 3.5 Flash-Lite",
        adapter: "native",
        posture: "Google",
        description:
          "Runs inside Cympho with Gemini 3.5 Flash-Lite. Needs GOOGLE_API_KEY in Settings > Secrets.",
        config: %{
          "provider" => "google",
          "model" => "gemini-3.5-flash-lite",
          "context_window" => 1_048_576,
          "pricing" => %{
            "gemini-3.5-flash-lite" => %{
              "input_usd_per_mtok" => "0.30",
              "cached_input_usd_per_mtok" => "0.03",
              "output_usd_per_mtok" => "2.50"
            }
          }
        },
        runtime_config: %{}
      },
      %{
        id: "native-compatible-custom",
        name: "Native: OpenAI-compatible endpoint",
        adapter: "native",
        posture: "Custom endpoint",
        description:
          "Runs inside Cympho against an OpenAI-compatible endpoint you enter. Set the endpoint and model in How it runs.",
        config: %{"provider" => "openai_compatible"},
        runtime_config: %{}
      }
    ]
  end

  def get(id) do
    id = normalize_id(id)
    Enum.find(all(), &(&1.id == id))
  end

  def get!(id), do: get(id) || get!(@custom_id)

  def known?(id), do: not is_nil(get(id))

  def normalize_id(nil), do: @custom_id
  def normalize_id(""), do: @custom_id

  def normalize_id(id) when is_atom(id),
    do: id |> Atom.to_string() |> normalize_id()

  def normalize_id(id) when is_binary(id) do
    if Enum.any?(all(), &(&1.id == id)), do: id, else: @custom_id
  end

  def normalize_id(_), do: @custom_id

  def from_agent(%{runtime_config: runtime_config, config: config}) do
    normalize_id(
      Map.get(runtime_config || %{}, "profile_id") ||
        Map.get(config || %{}, "runtime_profile_id")
    )
  end

  def config(profile_id), do: get!(profile_id).config || %{}

  # Only an explicit (legacy) list switches runtime; there is no default chain.
  def fallback_profile_ids(%{runtime_config: runtime_config, config: config} = agent) do
    current = from_agent(agent)

    [
      map_get(runtime_config || %{}, "fallback_profile_ids"),
      map_get(runtime_config || %{}, "fallback_profiles"),
      map_get(runtime_config || %{}, "fallback_runtime_profile_ids"),
      map_get(config || %{}, "fallback_profile_ids"),
      map_get(config || %{}, "fallback_profiles"),
      map_get(config || %{}, "fallback_runtime_profile_ids")
    ]
    |> first_present_list()
    |> normalize_fallback_ids(current)
  end

  # The agent's typed backup runtime (`runtime_config["backup"]`) as a
  # profile-shaped map, or nil when it is off. `Cympho.Runtime` merges the
  # agent's own config under this one, so every routing key the backup does
  # not set is nil.
  def backup_profile(%{runtime_config: %{} = runtime_config}) do
    case map_get(runtime_config, "backup") do
      %{"adapter" => adapter} = backup when is_map_key(@backup_titles, adapter) ->
        fields = for {key, value} <- backup, present?(value), into: %{}, do: {key, value}
        {route, env} = backup_route(adapter, fields)

        %{
          id: "backup",
          name: Enum.join([@backup_titles[adapter] | List.wrap(fields["model"])], " · "),
          adapter: adapter,
          config: Map.merge(Map.new(@backup_routing_keys, &{&1, nil}), route),
          runtime_config: %{"env" => env}
        }

      _ ->
        nil
    end
  end

  def backup_profile(_agent), do: nil

  # Claude Code reads its model and base URL from env only.
  defp backup_route("claude_code", fields) do
    env =
      %{"ANTHROPIC_MODEL" => fields["model"], "ANTHROPIC_BASE_URL" => fields["endpoint"]}
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    {%{"command" => fields["command"]}, env}
  end

  defp backup_route("codex", fields),
    do: {%{"model" => fields["model"], "base_url" => fields["endpoint"]}, %{}}

  defp backup_route("native", fields) do
    {%{
       "provider" => fields["provider"],
       "endpoint" => fields["endpoint"],
       "model" => fields["model"]
     }, %{}}
  end

  defp backup_route("openai_chat", fields),
    do: {%{"endpoint" => fields["endpoint"], "model" => fields["model"]}, %{}}

  defp first_present_list(values) do
    Enum.find_value(values, [], fn value ->
      ids = normalize_list(value)
      if ids == [], do: nil, else: ids
    end)
  end

  defp normalize_list(value) when is_list(value) do
    value
    |> Enum.flat_map(&normalize_list/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_list(value) when is_binary(value) do
    value
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_list(nil), do: []
  defp normalize_list(value) when is_atom(value), do: [Atom.to_string(value)]
  defp normalize_list(_), do: []

  defp normalize_fallback_ids(ids, current) do
    ids
    |> normalize_list()
    |> Enum.map(&normalize_id/1)
    |> Enum.reject(&(&1 in [@custom_id, current]))
    |> Enum.uniq()
  end

  defp map_get(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, existing_atom_key(key))
  end

  defp map_get(_map, _key), do: nil

  defp existing_atom_key(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp existing_atom_key(key), do: key

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_), do: false
end
