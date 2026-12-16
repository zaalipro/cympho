defmodule Cympho.Agents.HarnessSetup do
  @moduledoc """
  The "How it runs" draft shared by the agent Setup tab and Hire (spec 02,
  sections 2.2, 3.1-3.5). Pure: no database, no profile lookup except the
  Hire deep-link prefill.

  ## Draft (string keys)

      %{"harness" => "native" | nil,   # nil: adapter is not one of the 10; adapter and config stay untouched
        "h" => %{"<harness>" => %{field => value}},  # one map per harness touched; switching keeps the others
        "native" => Cympho.Native.Options.t(),
        "jobs" => pos_integer(),      # the stored value; the slider sets 1..10
        "billing_mode" => "metered" | "flat_rate",
        "rates" => %{"input_usd_per_mtok" => "", "output_usd_per_mtok" => "", "cached_input_usd_per_mtok" => ""},
        "saved_pricing" => %{model => rates},  # read-only: the stored rates per model
        "env" => %{name => value},
        "backup" => nil | %{"adapter", "model", "endpoint", "provider", "command", "rates"}}

  `rates` always belong to `model/1`, and `backup.rates` to the backup's
  model: when a model changes, its rates become that model's stored rates
  from `saved_pricing` (rates sent in the same change were for the old model).

  Harness fields (`fields/1` lists them with labels). Text values are kept as
  typed; timeouts are whole seconds as strings (Agrenting's poll interval may
  be "2.5"):

    * native: provider, endpoint, model, api_key_secret, context_window
    * claude_code: command, model, api_key_secret, effort, base_url, resume, stall_sec,
      max_run_sec
    * codex: model, api_key_secret, effort, base_url, timeout_sec
    * antigravity: command, args, cwd, timeout_sec
    * cursor: model, command, mode, force, headless, timeout_sec
    * openai_chat: endpoint, model, api_key_secret, effort, temperature, max_tokens,
      system_prompt, timeout_sec
    * openclaw: provider, model, endpoint, agent_runtime, harness_id, context, timeout_sec
    * process: template, command, model, args, model_arg_template, prompt_arg_template,
      prompt_stdin, model_env_key, cwd, timeout_sec
    * http: url, method, headers, auth_token, payload_template, health_endpoint,
      health_timeout_sec, timeout_sec
    * agrenting: delivery_mode, base_url, timeout_sec, poll_sec

  `api_key_secret` names the company secret that holds the key (blank = the
  automatic lookup, `default_key_names/2`); never a key value. `effort` is
  blank (CLI or provider default) or one of `effort_levels/1`: Claude Code
  stores it as env `CLAUDE_CODE_EFFORT_LEVEL`, Codex and OpenAI Chat as
  `config["reasoning_effort"]`. Native keeps its level in `native.thinking`.

  `args` and the two templates are lists of strings; `headers` and `context`
  are lists of `[name, value]` rows. Read-only extras that `put_params/2`
  never changes: Agrenting's `agent_did`, `capability` and `max_price`,
  `stored_timeout` (`%{"key", "value", "shown"}`) when a stored timeout is not
  whole seconds (shown rounded up; kept on save until the stepper changes),
  and OpenClaw's `stored_context` when a context value is not a string (such
  values show as JSON, and a row still showing that text keeps the value).

  ## Params (`put_params/2` takes the `agent` params map)

  `harness`, `h` (fields of that harness), `native` (`Options.from_params/2`),
  `max_concurrent_jobs`, `billing_mode`, `pricing` (the three rate keys),
  `backup` (`on` = "true"/"false", the five fields, `rates`), and `env`
  (a ready `%{name => value}` map built from the env rows).

  ## Errors (`errors/1`, `to_attrs/2`)

  A map of path => message. Paths: `"h.<field>"`, `"env"`, `"rates"`,
  `"backup"` (equals the main runtime), `"backup.<field>"`, `"backup.rates"`.
  Only format faults are errors; a required field left blank is a readiness
  warning.

  ## MB per running agent (2.2)

  Claude Code 187 MB and Codex 467 MB are Cympho's bench (2026-12-13); Native
  is `Options.memory_estimate_mb/1`; gateways are derived from the Native
  bench. No CLI was run for the others; public reports, searched 2026-12-15:

    * Antigravity `agy` 125-300 MB: x-cmd.com/install/antigravity-cli
      (about 125 MB); github.com/Crokily/pi-agy (233-297 MB, a main agent and a child)
    * OpenClaw CLI 230-550 MB: openclawplaybook.ai/guides/openclaw-high-memory-usage-fix
      (200-300 MB active); github.com/openclaw/openclaw/issues/45440 (581-608 MiB RSS)
    * Kimi Code CLI, a few hundred MB: wiki.yumi-lab.com/SmartPI/AI/SmartPi_AI_Kimi_Code
    * Gemini CLI about 200 MB at start: bigiron.cc/guides/what-ai-coding-clis-leave-running-codexs-background-daemon-audited
      (about 400 MB RSS for its two node processes); github.com/google-gemini/gemini-cli/issues/15873 (119 MB idle)
    * OpenCode about 450 MB: github.com/anomalyco/opencode/issues/35107 (about 450 MB at
      startup); github.com/anomalyco/opencode/issues/66901 (443 MiB RSS)
    * Grok Build (formerly Cursor CLI), Cline, Aider: no public figure found; the
      100-500 MB range is the span of the other local CLIs (125-512 MB)
  """

  alias Cympho.Adapters.{
    AgrentingAdapter,
    ClaudeCodeAdapter,
    CodexAdapter,
    CursorAdapter,
    HttpAdapter,
    ModelCompatibility,
    NativeAdapter,
    OpenAIChatAdapter,
    OpenClawAdapter,
    ProcessAdapter,
    RuntimeOptions
  }

  alias Cympho.Agents.RuntimeEnv
  alias Cympho.Finances.Pricing
  alias Cympho.Native.{Options, Provider}
  alias Cympho.RuntimeProfiles

  @type draft :: %{optional(String.t()) => term()}
  @type connection :: %{
          id: String.t(),
          harness: String.t(),
          fields: %{String.t() => String.t()},
          agents: [String.t()],
          label: String.t()
        }

  @bench "Cympho bench, 2026-12-13"
  @measured "per running agent (measured)"
  @reported "per running agent (reported)"
  @public "Public reports, Dec 2026"
  @rough "per running agent (rough)"
  @rough_basis "No public figure; other local CLIs measure or report 125–512 MB"
  @gateway %{
    class: "Gateway",
    mb: "under 1 MB",
    note: "in Cympho · no local process (estimate)",
    basis: "Derived from the Native bench",
    bar: nil,
    badge: nil
  }

  @catalog [
    %{
      id: "claude_code",
      title: "Claude Code",
      sub: "Anthropic's CLI. Starts a process for every run.",
      class: "Local CLI",
      mb: "187 MB",
      note: @measured,
      basis: @bench,
      bar: 190,
      badge: nil
    },
    %{
      id: "codex",
      title: "Codex",
      sub: "OpenAI's CLI. Starts a process for every run.",
      class: "Local CLI",
      mb: "467 MB",
      note: @measured,
      basis: @bench,
      bar: 512,
      badge: nil
    },
    %{
      id: "antigravity",
      title: "Antigravity",
      sub: "Google's agent CLI (agy). Starts a process for every run.",
      class: "Local CLI",
      mb: "125–300 MB",
      note: @reported,
      basis: @public,
      bar: 300,
      badge: nil
    },
    %{
      id: "native",
      title: "Native agent",
      sub: "Runs inside Cympho on Elixir. Your model, your tools.",
      class: "Runs inside Cympho",
      mb: "≈2 MB",
      note: "per running agent (estimate)",
      basis: @bench,
      # memory/1 computes Native's bar: 2 × (1 + helpers).
      bar: nil,
      badge: "Best for small servers"
    },
    %{
      id: "cursor",
      title: "Grok Build",
      sub: "Grok Build CLI 2.x, formerly Cursor CLI. Starts a process for every run.",
      class: "Local CLI",
      mb: "100–500 MB",
      note: @rough,
      basis: @rough_basis,
      bar: nil,
      badge: nil
    },
    Map.merge(@gateway, %{
      id: "openclaw",
      title: "OpenClaw",
      sub: "Hands each task to an OpenClaw gateway."
    }),
    Map.merge(@gateway, %{
      id: "openai_chat",
      title: "OpenAI Chat",
      sub: "Any OpenAI-compatible chat completions URL."
    }),
    %{
      id: "process",
      title: "Custom command",
      sub: "Runs any CLI from a command template.",
      class: "Local CLI",
      # The selected template's figure shows in the ink (memory/1).
      mb: "Depends on your command",
      note: nil,
      basis: nil,
      bar: nil,
      badge: nil
    },
    Map.merge(@gateway, %{id: "http", title: "HTTP", sub: "Sends each task to your webhook."}),
    Map.merge(@gateway, %{
      id: "agrenting",
      title: "Agrenting",
      sub: "A remote agent hired from the marketplace."
    })
  ]

  @harnesses Enum.map(@catalog, & &1.id)
  @more ~w(cursor openclaw openai_chat process http agrenting)

  # {id, mb, note, basis, bar}; the antigravity template is the Antigravity card.
  @templates [
    {"custom", nil, "Depends on your command", nil, nil},
    {"codex", "467 MB", @measured, @bench, 512},
    {"claude_code", "187 MB", @measured, @bench, 190},
    {"cursor", "100–500 MB", @rough, @rough_basis, nil},
    {"openclaw", "230–550 MB", @reported, @public, 550},
    {"kimi_code", "A few hundred MB", @reported, @public, nil},
    {"cline", "100–500 MB", @rough, @rough_basis, nil},
    {"gemini", "About 200 MB", "per running agent at start (reported)", @public, 200},
    {"aider", "100–500 MB", @rough, @rough_basis, nil},
    {"opencode", "About 450 MB", @reported, @public, 600}
  ]

  @template_ids Enum.map(@templates, &elem(&1, 0))

  @modules %{
    "claude_code" => ClaudeCodeAdapter,
    "codex" => CodexAdapter,
    "cursor" => CursorAdapter,
    "openai_chat" => OpenAIChatAdapter,
    "openclaw" => OpenClawAdapter,
    "process" => ProcessAdapter,
    "http" => HttpAdapter,
    "agrenting" => AgrentingAdapter,
    "native" => NativeAdapter
  }

  # Every config key a harness form writes (3.2), plus the profile id. Save
  # drops them all from config and runtime_config, then puts the selected
  # harness's values. `native` is not here: it survives other harnesses.
  @owned_config_keys ~w(
    provider endpoint model context_window
    command resume stall_timeout max_run_ms
    base_url timeout_sec timeout timeout_ms
    process_preset args cwd model_arg_template prompt_arg_template prompt_stdin model_env_key
    mode force headless
    temperature max_tokens system_prompt
    api_key_secret reasoning_effort
    agent_runtime harness_id context
    url method headers auth_token payload_template health_endpoint health_timeout
    delivery_mode poll_interval_ms agrenting_url
    runtime_profile_id
  )

  @fields %{
    "native" => [
      {"provider", "Provider", :text},
      {"endpoint", "Endpoint", :text},
      {"model", "Model", :text},
      {"api_key_secret", "API key", :text},
      {"context_window", "Context window", :text}
    ],
    "claude_code" => [
      {"command", "Command", :text},
      {"model", "Model", :text},
      {"api_key_secret", "API key", :text},
      {"effort", "Effort", :text},
      {"base_url", "Base URL", :text},
      {"resume", "Resume session", :bool},
      {"stall_sec", "Stall timeout", :secs},
      {"max_run_sec", "Longest run", :secs}
    ],
    "codex" => [
      {"model", "Model", :text},
      {"api_key_secret", "API key", :text},
      {"effort", "Effort", :text},
      {"base_url", "Base URL", :text},
      {"timeout_sec", "Stall timeout", :secs}
    ],
    "antigravity" => [
      {"command", "Command", :text},
      {"args", "Extra args", :list},
      {"cwd", "Working directory", :text},
      {"timeout_sec", "Stall timeout", :secs}
    ],
    "cursor" => [
      {"model", "Model", :text},
      {"command", "Command", :text},
      {"mode", "Mode", :text},
      {"force", "Write without asking", :bool},
      {"headless", "Headless", :bool},
      {"timeout_sec", "Stall timeout", :secs}
    ],
    "openai_chat" => [
      {"endpoint", "Endpoint", :text},
      {"model", "Model", :text},
      {"api_key_secret", "API key", :text},
      {"effort", "Effort", :text},
      {"temperature", "Temperature", :text},
      {"max_tokens", "Max tokens", :text},
      {"system_prompt", "System prompt", :long},
      {"timeout_sec", "Request timeout", :secs}
    ],
    "openclaw" => [
      {"provider", "Provider", :text},
      {"model", "Model", :text},
      {"endpoint", "Gateway", :text},
      {"agent_runtime", "Runtime", :text},
      {"harness_id", "Harness id", :text},
      {"context", "Task context", :rows},
      {"timeout_sec", "Task timeout", :secs}
    ],
    "process" => [
      {"template", "CLI template", :text},
      {"command", "Command", :text},
      {"model", "Model", :text},
      {"args", "Extra args", :list},
      {"model_arg_template", "Model flag", :list},
      {"prompt_arg_template", "Prompt template", :list},
      {"prompt_stdin", "Prompt on stdin", :bool},
      {"model_env_key", "Model env key", :text},
      {"cwd", "Working directory", :text},
      {"timeout_sec", "Stall timeout", :secs}
    ],
    "http" => [
      {"url", "URL", :text},
      {"method", "Method", :text},
      {"headers", "Headers", :rows},
      {"auth_token", "Bearer token", :secret},
      {"payload_template", "Payload template", :long},
      {"health_endpoint", "Health check URL", :text},
      {"health_timeout_sec", "Health timeout", :secs},
      {"timeout_sec", "Request timeout", :secs}
    ],
    "agrenting" => [
      {"delivery_mode", "Delivery", :text},
      {"base_url", "Base URL", :text},
      {"timeout_sec", "Polling budget", :secs},
      {"poll_sec", "Poll interval", :secs}
    ]
  }

  @model_harnesses ~w(native claude_code codex cursor openai_chat openclaw process)
  @backup_adapters ~w(claude_code codex native openai_chat)
  @rate_keys ~w(input_usd_per_mtok output_usd_per_mtok cached_input_usd_per_mtok)
  @fallback_keys ~w(fallback_profile_ids fallback_profiles fallback_runtime_profile_ids)
  @claude_env ~w(ANTHROPIC_MODEL ANTHROPIC_BASE_URL CLAUDE_CODE_EFFORT_LEVEL)
  # The harnesses that pair a model with a provider key Cympho supplies (spec 03 D6).
  @named_key_harnesses ~w(native claude_code codex openai_chat)
  # Levels each CLI or API documents (spec 03 R27); blank sends none.
  @effort_levels %{
    "claude_code" => ~w(low medium high xhigh max),
    "codex" => ~w(low medium high xhigh max),
    "openai_chat" => ~w(low medium high)
  }
  # What a "Same as" connection copies (spec 03 D17): names only, never values.
  @connection_fields %{
    "native" => ~w(provider endpoint model context_window api_key_secret),
    "claude_code" => ~w(command model base_url api_key_secret),
    "codex" => ~w(model base_url api_key_secret),
    "openai_chat" => ~w(endpoint model api_key_secret)
  }
  @connection_cap 6
  @env_name ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  # Same rule as ClaudeCodeAdapter.validate_command/1.
  @shell_chars ~r/[\s;|&$`<>(){}\n]/
  @openclaw_free ~w(custom openrouter ollama vllm)
  @http_methods ~w(get post put patch delete)

  # Literal defaults where no adapter schema entry exists.
  # agent_runner.ex:20,23
  @claude_stall_sec 300
  @claude_max_run_sec 3600
  # agrenting_adapter.ex:17
  @agrenting_poll_ms 2_500

  # ── Catalog and memory ────────────────────────────────────────────────

  @doc "The 10 harness cards in switcher order (2.2). `more` marks the six behind More."
  @spec catalog() :: [map()]
  def catalog do
    Enum.map(@catalog, &Map.merge(&1, %{adapter: adapter(&1.id), more: &1.id in @more}))
  end

  @doc "Custom command templates (2.2), each with its label, command and MB figure."
  @spec catalog_templates() :: [map()]
  def catalog_templates do
    labels = Map.new(RuntimeOptions.process_preset_options(), fn {label, id} -> {id, label} end)

    Enum.map(@templates, fn {id, mb, note, basis, bar} ->
      %{
        id: id,
        label: labels[id],
        command: RuntimeOptions.process_defaults(id)["command"] || "",
        mb: mb,
        note: note,
        basis: basis,
        bar: bar
      }
    end)
  end

  @doc "Labelled fields of a harness: `[{field, label, kind}]`."
  @spec fields(String.t()) :: [{String.t(), String.t(), atom()}]
  def fields(harness), do: Map.get(@fields, harness, [])

  @doc """
  The ink memory block: the selected harness's figure (`mb` may be nil, then
  `note` is the figure) and the bars. Bars are Native (computed), Claude Code
  and Codex, plus the selected harness when it has a bar value; `w` is the
  width relative to the largest bar.
  """
  @spec memory(draft()) :: map() | nil
  def memory(%{"harness" => nil}), do: nil

  def memory(%{"harness" => harness} = draft) do
    native_mb = Options.memory_estimate_mb(draft["native"])
    own = own_memory(harness, draft, native_mb)

    bars = [
      {"native", "Native agent", native_mb, "≈#{native_mb} MB"},
      {"claude_code", "Claude Code", 190, "187 MB"},
      {"codex", "Codex", 512, "467 MB"}
    ]

    bars =
      if own.bar && harness not in ~w(native claude_code codex),
        do: bars ++ [{harness, own.label, own.bar, own.mb}],
        else: bars

    widest = bars |> Enum.map(&elem(&1, 2)) |> Enum.max()

    %{
      mb: own.mb,
      note: own.note,
      basis: own.basis,
      bars:
        Enum.map(bars, fn {id, label, value, text} ->
          %{
            id: id,
            label: label,
            text: text,
            w: Float.round(value / widest, 3),
            me: id == harness
          }
        end)
    }
  end

  defp own_memory("native", _draft, mb),
    do: %{
      label: "Native agent",
      mb: "≈#{mb} MB",
      note: "per running agent (estimate)",
      basis: @bench,
      bar: mb
    }

  defp own_memory("process", draft, _mb) do
    template = template_of(current_h(draft))
    entry = Enum.find(catalog_templates(), &(&1.id == template))
    Map.take(entry, [:label, :mb, :note, :basis, :bar])
  end

  defp own_memory(harness, _draft, _mb) do
    entry = Enum.find(@catalog, &(&1.id == harness))
    %{label: entry.title, mb: entry.mb, note: entry.note, basis: entry.basis, bar: entry.bar}
  end

  # ── Building a draft ──────────────────────────────────────────────────

  @doc "A fresh draft for `harness` (nil or an unknown id gives no harness)."
  @spec blank(String.t() | nil) :: draft()
  def blank(harness) do
    harness = if harness in @harnesses, do: harness

    %{
      "harness" => harness,
      "h" => if(harness, do: %{harness => harness_defaults(harness)}, else: %{}),
      "native" => Options.defaults(),
      "jobs" => 3,
      "billing_mode" => "metered",
      "rates" => blank_rates(),
      "saved_pricing" => %{},
      "env" => %{},
      "backup" => nil
    }
  end

  @doc """
  The draft for a saved agent, from the values that actually run
  (`runtime_config` routing keys beat `config`). Never filled from a profile.
  """
  @spec from_agent(map()) :: draft()
  def from_agent(agent) do
    config = map(Map.get(agent, :config))
    rc = map(Map.get(agent, :runtime_config))
    effective = Map.merge(config, Map.take(rc, @owned_config_keys))
    env = RuntimeEnv.from_runtime_config(rc)
    harness = harness_for(Map.get(agent, :adapter), effective)
    draft = blank(harness)

    draft =
      if harness,
        do: put_in(draft, ["h", harness], read(harness, effective, env)),
        else: draft

    mode = Map.merge(config, rc)["billing_mode"]
    pricing = saved_pricing(config, rc)

    %{
      draft
      | "native" => Options.from_config(Map.merge(config, Map.take(rc, ["native"]))),
        "jobs" => agent |> Map.get(:max_concurrent_jobs) |> jobs(),
        "billing_mode" => if(mode == "flat_rate", do: "flat_rate", else: "metered"),
        "rates" => rates_for(pricing, model(draft)),
        "saved_pricing" => pricing,
        "env" => if(harness == "claude_code", do: Map.drop(env, @claude_env), else: env),
        "backup" => saved_backup(rc["backup"], pricing)
    }
    |> clamp_draft()
    |> fit_thinking()
  end

  @doc """
  The draft for a Hire deep link `?runtime_profile_id=`: the profile's
  concrete values, without its pricing. The id is not kept. An unknown,
  custom or nil id gives `nil`, so Hire falls back to its own default draft
  (which depends on the company).
  """
  @spec prefill_from_profile(String.t() | nil) :: draft() | nil
  def prefill_from_profile(id) do
    case RuntimeProfiles.get(id) do
      %{adapter: adapter} = profile when is_binary(adapter) ->
        from_agent(%{
          adapter: adapter,
          config: Map.delete(profile.config || %{}, "pricing"),
          runtime_config: Map.delete(profile.runtime_config || %{}, "pricing"),
          max_concurrent_jobs: 3
        })

      _ ->
        nil
    end
  end

  @doc "Switches the harness, keeping every harness's typed values."
  @spec put_harness(draft(), String.t()) :: draft()
  def put_harness(draft, harness) when harness in @harnesses do
    model = model(draft)

    draft
    |> Map.put("harness", harness)
    |> Map.update("h", %{harness => harness_defaults(harness)}, fn h ->
      Map.put_new_lazy(h, harness, fn -> harness_defaults(harness) end)
    end)
    |> put_rates(nil, model)
  end

  def put_harness(draft, _harness), do: draft

  @doc "Applies the `agent` params of one form change (see the moduledoc)."
  @spec put_params(draft(), map()) :: draft()
  def put_params(draft, params) when is_map(params) do
    harness = if params["harness"] in @harnesses, do: params["harness"], else: draft["harness"]
    model = model(draft)

    draft
    |> put_harness_fields(harness, params["h"])
    |> put_harness(harness)
    |> put_native_params(params["native"])
    |> fit_thinking()
    |> put_jobs(params["max_concurrent_jobs"])
    |> put_billing(params["billing_mode"])
    |> put_rates(params["pricing"], model)
    |> put_env(params["env"])
    |> put_backup(params["backup"])
  end

  def put_params(draft, _params), do: draft

  defp put_harness_fields(draft, harness, %{} = params) when harness in @harnesses do
    old = get_in(draft, ["h", harness]) || harness_defaults(harness)

    new =
      Enum.reduce(fields(harness), old, fn {field, _label, kind}, acc ->
        case parse_field(kind, Map.get(params, field)) do
          :skip -> acc
          value -> Map.put(acc, field, keep_secret(kind, value, old[field], params, field))
        end
      end)

    new =
      if harness == "process" and new["template"] != old["template"],
        do: apply_template(old, new["template"]),
        else: new

    put_in(draft, [Access.key("h", %{}), harness], new)
  end

  defp put_harness_fields(draft, _harness, _params), do: draft

  # Stored secrets are never rendered back (the form shows them empty), so a
  # blank secret keeps the stored value; `<field>_clear` = "true" removes it.
  defp keep_secret(:secret, value, old, params, field) do
    cond do
      params["#{field}_clear"] == "true" -> ""
      String.trim(value) == "" -> str(old)
      true -> value
    end
  end

  defp keep_secret(:rows, rows, old, _params, _field) do
    stored = Map.new(rows(old), fn [k, v] -> {String.trim(k), v} end)

    Enum.map(rows, fn [k, v] ->
      if secret_name?(k) and String.trim(v) == "",
        do: [k, Map.get(stored, String.trim(k), v)],
        else: [k, v]
    end)
  end

  defp keep_secret(_kind, value, _old, _params, _field), do: value

  @sensitive ~w(TOKEN SECRET PASSWORD API_KEY AUTH)

  @doc """
  True when a header, context or env name looks secret (the rule of
  `AgentLive.Show.mask_secret_like/2`; `-` counts as `_`). Such values are
  shown empty, and a blank one keeps the stored value.
  """
  @spec secret_name?(term()) :: boolean()
  def secret_name?(name) when is_binary(name) do
    upper = name |> String.upcase() |> String.replace("-", "_")
    Enum.any?(@sensitive, &String.contains?(upper, &1))
  end

  def secret_name?(_name), do: false

  defp parse_field(_kind, nil), do: :skip
  defp parse_field(:bool, value) when is_boolean(value), do: value
  defp parse_field(:bool, value) when is_binary(value), do: value == "true"
  defp parse_field(:list, value) when is_list(value), do: Enum.map(value, &to_string/1)
  defp parse_field(:rows, value), do: rows(value)
  defp parse_field(_kind, value) when is_binary(value), do: value
  defp parse_field(_kind, _value), do: :skip

  # A template pick fills the command line from the template (mockup applyTpl).
  defp apply_template(h, template) when template in @template_ids do
    Map.merge(h, read("process", RuntimeOptions.process_defaults(template), %{}))
    |> Map.merge(%{"template" => template, "model" => h["model"], "cwd" => h["cwd"]})
    |> Map.delete("stored_timeout")
  end

  defp apply_template(h, _template), do: h

  defp put_native_params(draft, %{} = params) do
    native = Options.from_params(params, draft["native"])
    Map.put(draft, "native", clamp_summarize(native, draft))
  end

  defp put_native_params(draft, _params), do: draft

  # Spec 03 R29: a level the Native provider does not offer (Off away from
  # Anthropic) reads as Provider default; any other level is kept (D20).
  defp fit_thinking(
         %{"h" => %{"native" => %{} = h}, "native" => %{thinking: level} = native} = draft
       ) do
    if level in Options.thinking_levels(h["provider"]),
      do: draft,
      else: Map.put(draft, "native", %{native | thinking: "auto"})
  end

  defp fit_thinking(draft), do: draft

  # Summarise at never exceeds the typed context window (R9).
  defp clamp_summarize(native, draft) do
    case window(get_in(draft, ["h", "native", "context_window"])) do
      {:ok, window} ->
        %{native | summarize_at: Options.summarize_limit(native, %{"context_window" => window})}

      _ ->
        native
    end
  end

  defp put_jobs(draft, value) do
    case int(value) do
      n when is_integer(n) and n in 1..10 -> Map.put(draft, "jobs", n)
      _ -> draft
    end
  end

  defp put_billing(draft, mode) when mode in ["metered", "flat_rate"],
    do: Map.put(draft, "billing_mode", mode)

  defp put_billing(draft, _mode), do: draft

  # Rates belong to model/1 (3.5): a model change shows the new model's stored
  # rates, and rates sent with that change (typed for the old model) are dropped.
  defp put_rates(draft, params, model_before) do
    model = model(draft)

    cond do
      model != model_before -> Map.put(draft, "rates", rates_for(draft["saved_pricing"], model))
      is_map(params) -> Map.update(draft, "rates", blank_rates(), &merge_rates(&1, params))
      true -> draft
    end
  end

  defp merge_rates(rates, params) do
    Enum.reduce(@rate_keys, rates || blank_rates(), fn key, acc ->
      if is_binary(params[key]), do: Map.put(acc, key, String.trim(params[key])), else: acc
    end)
  end

  # A blank secret-like value keeps the stored one (it is shown empty).
  defp put_env(draft, %{} = env) do
    stored = draft["env"] || %{}

    env =
      Map.new(env, fn {k, v} ->
        {k, v} = {to_string(k), to_string(v)}

        if secret_name?(k) and String.trim(v) == "" and Map.has_key?(stored, k),
          do: {k, stored[k]},
          else: {k, v}
      end)

    Map.put(draft, "env", env)
  end

  defp put_env(draft, _env), do: draft

  defp put_backup(draft, %{"on" => "false"}), do: Map.put(draft, "backup", nil)

  defp put_backup(draft, %{} = params) do
    if params["on"] == "true" or draft["backup"] do
      typed =
        Map.filter(
          Map.take(params, ~w(adapter model endpoint provider command)),
          &is_binary(elem(&1, 1))
        )

      old = draft["backup"] || blank_backup(draft)
      backup = Map.merge(old, typed)
      model = present(backup["model"])

      # As for the main rates: a backup model change brings that model's rates.
      rates =
        if model != present(old["model"]),
          do: rates_for(draft["saved_pricing"], model),
          else: merge_rates(backup["rates"], params["rates"] || %{})

      Map.put(draft, "backup", Map.put(backup, "rates", rates))
    else
      draft
    end
  end

  defp put_backup(draft, _params), do: draft

  defp blank_backup(draft) do
    %{
      "adapter" => if(draft["harness"] == "claude_code", do: "codex", else: "claude_code"),
      "model" => "",
      "endpoint" => "",
      "provider" => "anthropic",
      "command" => "",
      "rates" => blank_rates()
    }
  end

  # ── Reading stored config into harness fields ─────────────────────────

  defp harness_for(adapter, effective) do
    adapter = if adapter, do: to_string(adapter)

    cond do
      adapter == "process" and effective["process_preset"] == "antigravity" -> "antigravity"
      adapter in @harnesses and adapter != "antigravity" -> adapter
      true -> nil
    end
  end

  defp harness_defaults("native"), do: read("native", %{"provider" => "anthropic"}, %{})

  defp harness_defaults("antigravity"),
    do: read("antigravity", RuntimeOptions.process_defaults("antigravity"), %{})

  defp harness_defaults("openclaw"),
    do: read("openclaw", %{"provider" => RuntimeOptions.openclaw_default_provider()}, %{})

  defp harness_defaults(harness), do: read(harness, %{}, %{})

  defp read("native", c, _env) do
    %{
      "provider" => str(c["provider"]),
      "endpoint" => str(c["endpoint"]),
      "model" => str(c["model"]),
      "api_key_secret" => str(c["api_key_secret"]),
      "context_window" => str(c["context_window"] || Options.default_context_window())
    }
  end

  defp read("claude_code", c, env) do
    %{
      "command" => str(c["command"]),
      "model" => str(env["ANTHROPIC_MODEL"]),
      "api_key_secret" => str(c["api_key_secret"]),
      "effort" => str(env["CLAUDE_CODE_EFFORT_LEVEL"]),
      "base_url" => str(env["ANTHROPIC_BASE_URL"]),
      "resume" => c["resume"] in [true, "true"],
      "stall_sec" => ms_to_secs(c["stall_timeout"], @claude_stall_sec),
      "max_run_sec" => ms_to_secs(c["max_run_ms"], @claude_max_run_sec)
    }
  end

  defp read("codex", c, _env) do
    %{
      "model" => str(c["model"]),
      "api_key_secret" => str(c["api_key_secret"]),
      "effort" => str(c["reasoning_effort"]),
      "base_url" => first(c, ["base_url", "endpoint"])
    }
    |> read_timeout(c, timeout_default("codex", c))
  end

  defp read("antigravity", c, _env) do
    %{"command" => str(c["command"]), "args" => list(c["args"]), "cwd" => str(c["cwd"])}
    |> read_timeout(c, timeout_default("antigravity", c))
  end

  defp read("cursor", c, _env) do
    %{
      "model" => str(c["model"]),
      "command" => str(c["command"]),
      "mode" => if(c["mode"] in ["ask", "plan"], do: c["mode"], else: ""),
      "force" => c["force"] in [true, "true"],
      "headless" => c["headless"] in [true, "true"]
    }
    |> read_timeout(c, timeout_default("cursor", c))
  end

  defp read("openai_chat", c, _env) do
    %{
      "endpoint" => first(c, ["endpoint", "base_url"]),
      "model" => str(c["model"]),
      "api_key_secret" => str(c["api_key_secret"]),
      "effort" => str(c["reasoning_effort"]),
      "temperature" => str(c["temperature"] || schema_default("openai_chat", :temperature)),
      "max_tokens" => str(c["max_tokens"]),
      "system_prompt" => str(c["system_prompt"])
    }
    |> read_timeout(c, timeout_default("openai_chat", c))
  end

  # A blank runtime sends no runtime type (openclaw_adapter.ex maybe_put_runtime/2),
  # so a missing agent_runtime shows blank, not the schema's "subagent".
  defp read("openclaw", c, _env) do
    context = map(c["context"])
    stored_context = Map.reject(context, fn {_key, value} -> is_binary(value) end)

    %{
      "provider" => str(c["provider"]),
      "model" => str(c["model"]),
      "endpoint" => str(c["endpoint"]),
      "agent_runtime" => str(c["agent_runtime"]),
      "harness_id" => str(c["harness_id"]),
      "context" =>
        context |> Enum.sort() |> Enum.map(fn {key, value} -> [str(key), context_text(value)] end)
    }
    |> then(
      &if stored_context == %{}, do: &1, else: Map.put(&1, "stored_context", stored_context)
    )
    |> read_timeout(c, timeout_default("openclaw", c))
  end

  defp read("process", c, _env) do
    template = if c["process_preset"] in @template_ids, do: c["process_preset"], else: "custom"

    %{
      "template" => template,
      "command" => str(c["command"]),
      "model" => str(c["model"]),
      "args" => list(c["args"]),
      "model_arg_template" => list(c["model_arg_template"]),
      "prompt_arg_template" => list(c["prompt_arg_template"]),
      "prompt_stdin" => c["prompt_stdin"] not in [false, "false"],
      "model_env_key" => str(c["model_env_key"]),
      "cwd" => str(c["cwd"])
    }
    |> read_timeout(c, timeout_default("process", %{"template" => template}))
  end

  defp read("http", c, _env) do
    %{
      "url" => str(c["url"]),
      "method" => c["method"] |> str() |> String.downcase() |> default_to("post"),
      "headers" => rows(c["headers"]),
      "auth_token" => str(c["auth_token"]),
      "payload_template" => payload_text(c["payload_template"]),
      "health_endpoint" => str(c["health_endpoint"]),
      "health_timeout_sec" =>
        ms_to_secs(c["health_timeout"], div(schema_default("http", :health_timeout), 1_000))
    }
    |> read_timeout(c, timeout_default("http", c))
  end

  defp read("agrenting", c, _env) do
    %{
      "delivery_mode" => str(c["delivery_mode"]) |> default_to("output"),
      "base_url" => first(c, ["base_url", "agrenting_url"]),
      "timeout_sec" => ms_to_secs(c["timeout"], agrenting_timeout_sec()),
      "poll_sec" => poll_text(int(c["poll_interval_ms"]) || @agrenting_poll_ms),
      "agent_did" => str(c["agent_did"]),
      "capability" => str(c["capability"]),
      "max_price" => str(c["max_price"])
    }
  end

  # RuntimeTimeout harnesses show whole seconds. A stored value that is not
  # whole seconds shows rounded up and is kept on save until edited (3.2).
  defp read_timeout(h, c, default) do
    sec = int(c["timeout_sec"])
    {key, ms} = Enum.find_value(["timeout_ms", "timeout"], {nil, nil}, &ms_entry(c, &1))

    cond do
      is_integer(sec) ->
        Map.put(h, "timeout_sec", to_string(sec))

      is_integer(ms) and rem(ms, 1_000) == 0 ->
        Map.put(h, "timeout_sec", to_string(div(ms, 1_000)))

      is_integer(ms) ->
        shown = to_string(div(ms + 999, 1_000))

        h
        |> Map.put("timeout_sec", shown)
        |> Map.put("stored_timeout", %{"key" => key, "value" => c[key], "shown" => shown})

      true ->
        Map.put(h, "timeout_sec", to_string(default))
    end
  end

  defp ms_entry(c, key) do
    case int(c[key]) do
      ms when is_integer(ms) -> {key, ms}
      _ -> nil
    end
  end

  defp timeout_default("process", h) do
    RuntimeOptions.process_defaults(template_of(h))["timeout_sec"] ||
      schema_default("process", :timeout_sec)
  end

  defp timeout_default("antigravity", _h),
    do:
      RuntimeOptions.process_defaults("antigravity")["timeout_sec"] ||
        schema_default("process", :timeout_sec)

  defp timeout_default(harness, _h), do: schema_default(harness, :timeout_sec)

  defp agrenting_timeout_sec, do: div(schema_default("agrenting", :timeout), 1_000)

  defp schema_default(harness, key) do
    @modules
    |> Map.fetch!(harness)
    |> then(& &1.config_schema())
    |> Enum.find_value(fn entry -> if entry.key == key, do: entry.default end)
  end

  # Stored rates per model as rate strings: runtime_config.pricing[model], else
  # config.pricing[model] (3.5).
  defp saved_pricing(config, rc) do
    entries = fn source ->
      for {model, %{} = rates} <- map(source["pricing"]),
          into: %{},
          do: {model, Map.new(@rate_keys, &{&1, str(rates[&1])})}
    end

    Map.merge(entries.(config), entries.(rc))
  end

  defp rates_for(pricing, model), do: (model && map(pricing)[model]) || blank_rates()

  defp saved_backup(%{} = backup, pricing) do
    model = str(backup["model"])

    %{
      "adapter" => str(backup["adapter"]),
      "model" => model,
      "endpoint" => str(backup["endpoint"]),
      "provider" => str(backup["provider"]) |> default_to("anthropic"),
      "command" => str(backup["command"]),
      "rates" => rates_for(pricing, present(model))
    }
  end

  defp saved_backup(_backup, _pricing), do: nil

  # ── Reading the draft ─────────────────────────────────────────────────

  @doc "The model the rates belong to (3.5), or nil."
  @spec model(draft()) :: String.t() | nil
  def model(%{"harness" => harness} = draft) when harness in @model_harnesses,
    do: present(current_h(draft)["model"])

  def model(_draft), do: nil

  @doc "What the selected harness reports: `:cost`, `:tokens` or `:none` (`Pricing.usage_reporting/2`)."
  @spec usage_reporting(draft()) :: :cost | :tokens | :none
  def usage_reporting(%{"harness" => harness} = draft) when harness in @harnesses do
    config = if harness == "process", do: %{"process_preset" => template_of(current_h(draft))}
    Pricing.usage_reporting(@modules[adapter(harness)], config || %{})
  end

  def usage_reporting(_draft), do: :none

  @doc "\"Codex · gpt-5.4-mini\" for a saved agent or a draft."
  @spec runtime_label(map()) :: String.t()
  def runtime_label(%{"harness" => nil}), do: "Not set"

  def runtime_label(%{"harness" => harness} = draft) do
    title = Enum.find(@catalog, &(&1.id == harness)).title

    case model(draft) do
      nil -> title
      model -> "#{title} · #{model}"
    end
  end

  def runtime_label(agent) do
    case from_agent(agent) do
      %{"harness" => nil} -> to_s(Map.get(agent, :adapter)) || "Not set"
      draft -> runtime_label(draft)
    end
  end

  @doc """
  The keys `adapter_readiness/2` (Overview, Hire gate) reads, from the draft:
  `adapter command model provider endpoint process_preset native_profile
  native_options api_key_secret`. Blank values are nil; `api_key_secret` is
  set only for the four named-key harnesses (spec 03 D6).
  """
  @spec readiness_input(draft()) :: map()
  def readiness_input(%{"harness" => harness} = draft) do
    h = current_h(draft)

    base = %{
      adapter: adapter(harness),
      command: nil,
      model: model(draft),
      provider: nil,
      endpoint: nil,
      process_preset: nil,
      native_profile: nil,
      native_options: draft["native"],
      api_key_secret: if(harness in @named_key_harnesses, do: present(h["api_key_secret"]))
    }

    case harness do
      "native" ->
        %{
          base
          | provider: present(h["provider"]),
            endpoint: native_endpoint(h),
            native_profile: native_profile(h)
        }

      "claude_code" ->
        %{base | command: present(h["command"]), endpoint: present(h["base_url"])}

      "codex" ->
        %{base | endpoint: present(h["base_url"])}

      "antigravity" ->
        %{base | command: present(h["command"]), process_preset: "antigravity"}

      "cursor" ->
        %{base | command: present(h["command"])}

      "openai_chat" ->
        %{base | endpoint: present(h["endpoint"])}

      "openclaw" ->
        %{base | provider: present(h["provider"]), endpoint: present(h["endpoint"])}

      "process" ->
        %{base | command: present(h["command"]), process_preset: template_of(h)}

      "http" ->
        %{base | endpoint: present(h["url"])}

      "agrenting" ->
        %{base | endpoint: present(h["base_url"])}

      _ ->
        base
    end
  end

  defp native_profile(h) do
    %{
      "provider" => present(h["provider"]),
      "endpoint" => native_endpoint(h),
      "model" => present(h["model"]),
      "context_window" => window_int(h["context_window"]),
      "api_key_secret" => present(h["api_key_secret"])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp native_endpoint(h),
    do: if(h["provider"] == "openai_compatible", do: present(h["endpoint"]))

  # ── Keys, effort and connections (spec 03 C, E, F) ────────────────────

  @doc "True for a name the API key row offers (spec 03 D8): secret-like or ending in `_KEY`."
  @spec key_choice?(term()) :: boolean()
  def key_choice?(name) when is_binary(name),
    do: secret_name?(name) or String.ends_with?(String.upcase(name), "_KEY")

  def key_choice?(_name), do: false

  @doc """
  The names the automatic key lookup tries, in order (the API key row's
  Default, spec 03 R7): Native per provider and endpoint, Claude Code
  `ANTHROPIC_API_KEY`, Codex `OPENAI_API_KEY` then `CODEX_API_KEY`, OpenAI
  Chat per endpoint. `[]` for the other harnesses.
  """
  @spec default_key_names(String.t() | nil, map() | nil) :: [String.t()]
  def default_key_names("native", h),
    do: Provider.key_names(h["provider"], h["endpoint"], h["model"])

  def default_key_names("claude_code", _h), do: ["ANTHROPIC_API_KEY"]
  def default_key_names("codex", _h), do: ["OPENAI_API_KEY", "CODEX_API_KEY"]

  def default_key_names("openai_chat", h),
    do: Provider.key_names("openai_compatible", h["endpoint"], h["model"])

  def default_key_names(_harness, _h), do: []

  @doc "The levels a harness's Effort control offers after its default (spec 03 R27)."
  @spec effort_levels(String.t() | nil) :: [String.t()]
  def effort_levels(harness), do: Map.get(@effort_levels, harness, [])

  @doc """
  The "Same as" connections (spec 03 R22, R23): one per distinct setup that
  other agents run on the four named-key harnesses, holding only
  `@connection_fields` (every key present, "" when blank; key names, never
  values). Left out: `exclude_id`, terminated agents, setups naming nothing,
  and URLs with userinfo, a query or no host. Agents equal but for the
  window are one connection with the latest-updated agent's window. Most
  agents first, then the latest `updated_at`; at most 6 per harness.
  `agents` are names, most recent first; `label` is the button text after
  the names. An `api_key_secret` not in `shared_keys` (the company and
  instance secret names; another agent's own secret is not readable) is
  copied as "".
  """
  @spec connections([map()], String.t() | nil, [String.t()]) :: [connection()]
  def connections(agents, exclude_id, shared_keys) do
    agents
    |> Enum.reject(fn agent ->
      (exclude_id != nil and Map.get(agent, :id) == exclude_id) or
        Map.get(agent, :governance_status) == "terminated"
    end)
    |> Enum.flat_map(&connection_entry(&1, shared_keys))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(&connection/1)
    |> Enum.group_by(& &1.harness)
    |> Enum.flat_map(fn {_harness, cs} ->
      cs |> Enum.sort_by(&{length(&1.agents), &1.at}, :desc) |> Enum.take(@connection_cap)
    end)
    |> Enum.map(&Map.delete(&1, :at))
  end

  @doc """
  Copies a connection into the draft (spec 03 R24): its fields replace the
  draft's, blank ones too; the empty `native` re-clamps Summarise at.
  """
  @spec put_connection(draft(), connection()) :: draft()
  def put_connection(draft, %{harness: harness, fields: fields}),
    do: put_params(draft, %{"harness" => harness, "h" => fields, "native" => %{}})

  @doc """
  Spec 03 R25: fills the draft from its harness's first connection when
  model, endpoint, base URL and command are all blank. The caller decides
  that this is the harness's first visit.
  """
  @spec prefill_connection(draft(), [connection()]) :: draft()
  def prefill_connection(draft, connections) do
    h = current_h(draft)
    blank? = Enum.all?(~w(model endpoint base_url command), &is_nil(present(h[&1])))

    case blank? && Enum.find(connections, &(&1.harness == draft["harness"])) do
      %{} = connection -> put_connection(draft, connection)
      _ -> draft
    end
  end

  defp connection_entry(agent, shared_keys) do
    draft = from_agent(agent)
    harness = draft["harness"]

    if Map.has_key?(@connection_fields, harness) do
      fields = harness |> connection_fields(current_h(draft)) |> shared_key(shared_keys)

      if named?(harness, fields) and safe_urls?(fields) do
        entry = %{
          fields: fields,
          name: str(Map.get(agent, :name)),
          at: stamp(Map.get(agent, :updated_at))
        }

        [{{harness, Map.delete(fields, "context_window")}, entry}]
      else
        []
      end
    else
      []
    end
  end

  # A Native endpoint runs only on openai_compatible (harness_config/4).
  defp connection_fields("native", h) do
    fields = Map.new(@connection_fields["native"], &{&1, str(h[&1])})
    if h["provider"] == "openai_compatible", do: fields, else: %{fields | "endpoint" => ""}
  end

  defp connection_fields(harness, h), do: Map.new(@connection_fields[harness], &{&1, str(h[&1])})

  defp shared_key(%{"api_key_secret" => name} = fields, shared_keys),
    do: if(name in shared_keys, do: fields, else: %{fields | "api_key_secret" => ""})

  defp named?(harness, fields) do
    Enum.any?(~w(model endpoint base_url), &present(fields[&1])) or
      (harness == "claude_code" and present(fields["command"]) not in [nil, "claude"])
  end

  defp safe_urls?(fields) do
    Enum.all?(~w(endpoint base_url), fn key ->
      case present(fields[key]) do
        nil ->
          true

        url ->
          match?(
            %URI{userinfo: nil, query: nil, host: host} when is_binary(host) and host != "",
            URI.parse(url)
          )
      end
    end)
  end

  defp stamp(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp stamp(_at), do: 0

  defp connection({{harness, _identity} = key, entries}) do
    [latest | _] = entries = Enum.sort_by(entries, & &1.at, :desc)

    %{
      id: "c" <> to_string(:erlang.phash2(key)),
      harness: harness,
      fields: latest.fields,
      agents: Enum.map(entries, & &1.name),
      label: connection_label(harness, latest.fields),
      at: latest.at
    }
  end

  # "cli.llmotions.com · muse-ember-1.1 · LLMOTIONS_API_KEY": a wrapper command
  # (Claude Code), the host (Native's provider label off openai_compatible),
  # the model and the key name.
  defp connection_label(harness, f) do
    place =
      cond do
        harness == "native" and f["provider"] != "openai_compatible" ->
          provider_label(f["provider"])

        harness in ["native", "openai_chat"] ->
          url_host(f["endpoint"])

        true ->
          url_host(f["base_url"])
      end

    command = if harness == "claude_code", do: present(f["command"])

    [
      if(command != "claude", do: command),
      place,
      present(f["model"]),
      present(f["api_key_secret"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp url_host(url) do
    case present(url) do
      nil -> nil
      url -> URI.parse(url).host
    end
  end

  # ── Changes ───────────────────────────────────────────────────────────

  @doc """
  One `%{label, from, to}` per draft value that differs from `saved`
  (identity and permissions are not in the draft).
  """
  @spec changes(draft(), draft()) :: [%{label: String.t(), from: String.t(), to: String.t()}]
  def changes(saved, draft) do
    harness = draft["harness"]

    harness_line =
      if saved["harness"] != harness,
        do: [line("Harness", title(saved["harness"]), title(harness))],
        else: []

    field_lines =
      if harness do
        old = get_in(saved, ["h", harness]) || harness_defaults(harness)
        new = current_h(draft)

        harness
        |> fields()
        |> Enum.map(&field_change(&1, old, new))
        |> Enum.reject(&is_nil/1)
      else
        []
      end

    native_lines =
      if harness == "native", do: native_changes(saved["native"], draft["native"]), else: []

    harness_line ++
      field_lines ++
      native_lines ++
      rate_changes(saved["rates"], draft["rates"]) ++
      Enum.reject(
        [
          change("Max concurrent jobs", saved["jobs"], draft["jobs"]),
          change(
            "Billing mode",
            billing_label(saved["billing_mode"]),
            billing_label(draft["billing_mode"])
          ),
          env_change(saved["env"] || %{}, draft["env"] || %{}),
          change("Backup runtime", backup_label(saved["backup"]), backup_label(draft["backup"]))
        ],
        &is_nil/1
      ) ++
      backup_changes(saved["backup"], draft)
  end

  # The backup's other fields; nothing extra when the backup is off. Rates
  # only when a save writes them (backup_rates?/1).
  defp backup_changes(old, %{"backup" => %{} = new} = draft) do
    old = old || %{}
    rates = if backup_rates?(draft), do: rate_changes(old["rates"], new["rates"]), else: []

    Enum.reject(
      [
        change("Backup provider", backup_provider(old), backup_provider(new)),
        change("Backup endpoint", backup_endpoint(old), backup_endpoint(new)),
        change("Backup command", backup_command(old), backup_command(new))
      ],
      &is_nil/1
    ) ++
      Enum.map(rates, &%{&1 | label: "Backup " <> String.downcase(&1.label, :ascii)})
  end

  defp backup_changes(_old, _draft), do: []

  defp backup_provider(%{"adapter" => "native"} = b), do: provider_label(b["provider"])
  defp backup_provider(_b), do: "—"

  defp backup_endpoint(%{"adapter" => _} = b),
    do: if(backup_endpoint?(b), do: show(:text, "endpoint", b["endpoint"]), else: "—")

  defp backup_endpoint(_b), do: "—"

  defp backup_command(%{"adapter" => "claude_code"} = b), do: show(:text, "command", b["command"])
  defp backup_command(_b), do: "—"

  defp field_change({field, label, kind}, old, new) do
    {from, to} = {show(kind, field, old[field]), show(kind, field, new[field])}

    # A token or JSON body can change without changing its summary.
    if from == to and kind in [:secret, :long] and old[field] != new[field],
      do: line(label, from, "changed"),
      else: change(label, from, to)
  end

  defp native_changes(old, new) do
    [
      {"Starting point", &Options.preset_label/1, :preset},
      {"Thinking", &Options.thinking_label/1, :thinking},
      {"Tools", &tools_label/1, :tools},
      {"Summarise at", &"#{&1} tokens", :summarize_at},
      {"Notebook", &to_string/1, :notebook},
      {"Resume runs", &on_off/1, :resume},
      {"To-do list", &on_off/1, :todos},
      {"Helpers at once", &to_string/1, :helpers},
      {"Steps per run", &to_string/1, :max_steps}
    ]
    |> Enum.map(fn {label, fun, key} -> change(label, fun.(old[key]), fun.(new[key])) end)
    |> Enum.reject(&is_nil/1)
  end

  defp rate_changes(old, new) do
    [
      {"input_usd_per_mtok", "Input rate"},
      {"output_usd_per_mtok", "Output rate"},
      {"cached_input_usd_per_mtok", "Cached input rate"}
    ]
    |> Enum.map(fn {key, label} ->
      change(label, rate_label(old && old[key]), rate_label(new && new[key]))
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp env_change(old, new) when old == new, do: nil

  defp env_change(old, new) do
    {from, to} = {env_label(old), env_label(new)}
    if from == to, do: line("Environment values", from, to), else: line("Environment", from, to)
  end

  defp change(_label, same, same), do: nil
  defp change(label, from, to), do: line(label, to_string(from), to_string(to))

  defp line(label, from, to), do: %{label: label, from: from, to: to}

  defp show(:bool, _field, value), do: on_off(value)
  defp show(:secret, _field, value), do: if(present(value), do: "set", else: "none")

  defp show(:long, _field, value),
    do: if(present(value), do: "#{String.length(value)} characters", else: "none")

  defp show(:list, _field, value), do: value |> List.wrap() |> Enum.join(" ") |> dash()

  defp show(:rows, _field, value),
    do: value |> clean_rows() |> Enum.map_join(", ", &hd/1) |> dash()

  defp show(:secs, _field, value),
    do: if(present(value), do: "#{String.trim(value)} s", else: "—")

  defp show(:text, "template", value) do
    case Enum.find(catalog_templates(), &(&1.id == value)) do
      %{label: label} -> label
      nil -> dash(str(value))
    end
  end

  defp show(:text, "provider", value), do: provider_label(value)
  defp show(:text, _field, value), do: value |> str() |> String.trim() |> dash()

  @provider_labels %{
    "anthropic" => "Anthropic",
    "openai" => "OpenAI",
    "google" => "Google",
    "openai_compatible" => "OpenAI-compatible"
  }

  @doc "A Native provider's display name: \"openai_compatible\" is \"OpenAI-compatible\"."
  @spec provider_label(term()) :: String.t()
  def provider_label(value) do
    value = value |> str() |> String.trim()
    Map.get(@provider_labels, value, dash(value))
  end

  @doc """
  The harness title for a saved adapter and its process preset: "Antigravity"
  for process with the antigravity preset, "Custom command" for other process,
  "Grok Build" for cursor. nil for an adapter outside the catalog.
  """
  @spec harness_title(atom() | String.t() | nil, String.t() | nil) :: String.t() | nil
  def harness_title(adapter, process_preset \\ nil) do
    case harness_for(adapter, %{"process_preset" => process_preset}) do
      nil -> nil
      harness -> title(harness)
    end
  end

  defp title(nil), do: "None"
  defp title(harness), do: Enum.find(@catalog, &(&1.id == harness)).title

  defp on_off(true), do: "on"
  defp on_off(_value), do: "off"

  defp tools_label([]), do: "none"
  defp tools_label(tools), do: Enum.join(tools, ", ")

  defp billing_label("flat_rate"), do: "Flat rate"
  defp billing_label(_mode), do: "Metered"

  defp rate_label(value), do: if(present(value), do: "$#{String.trim(value)}", else: "—")

  defp env_label(env) when env == %{}, do: "none"
  defp env_label(env), do: env |> Map.keys() |> Enum.sort() |> Enum.join(", ")

  defp backup_label(nil), do: "off"

  defp backup_label(backup) do
    title = title(if backup["adapter"] in @backup_adapters, do: backup["adapter"])

    case present(backup["model"]) do
      nil -> title
      model -> "#{title} · #{model}"
    end
  end

  defp dash(""), do: "—"
  defp dash(value), do: value

  # ── Errors ────────────────────────────────────────────────────────────

  @doc "Format faults that block a save: `%{path => message}` (see the moduledoc)."
  @spec errors(draft()) :: %{optional(String.t()) => String.t()}
  def errors(draft) do
    harness = draft["harness"]

    # Rate fields render only for :tokens harnesses (2.3).
    rate_model = if usage_reporting(draft) == :tokens, do: model(draft)

    (harness_errors(harness, current_h(draft)) ++
       env_errors(harness, draft["env"] || %{}) ++
       rate_errors("rates", rate_model, draft["rates"]) ++ backup_errors(draft))
    |> Enum.reject(&is_nil/1)
    |> Enum.reverse()
    |> Map.new()
  end

  defp harness_errors("native", h) do
    [
      if(present(h["provider"]) && h["provider"] not in Provider.providers(),
        do: {"h.provider", "Pick Anthropic, OpenAI, Google or OpenAI-compatible."}
      ),
      if(h["provider"] == "openai_compatible",
        do: url_error("h.endpoint", h["endpoint"], :https)
      ),
      key_name_error(h),
      window_error(h["context_window"])
    ]
  end

  defp harness_errors("claude_code", h) do
    [
      command_error("h.command", h["command"]),
      url_error("h.base_url", h["base_url"], :url),
      compat_error("h.model", "claude_code", %{
        "model" => h["model"],
        "command" => claude_command(h["command"])
      }),
      key_name_error(h),
      effort_error("claude_code", h),
      # claude_code_adapter.ex validate_stall_timeout/1 refuses over 3_600_000 ms;
      # agent_runner.ex takes any positive max_run_ms.
      secs_error("h.stall_sec", h["stall_sec"], 1, 3600),
      secs_error("h.max_run_sec", h["max_run_sec"], 1, nil)
    ]
  end

  defp harness_errors("codex", h) do
    [
      url_error("h.base_url", h["base_url"], :https),
      compat_error("h.model", "codex", %{"model" => h["model"], "base_url" => h["base_url"]}),
      key_name_error(h),
      effort_error("codex", h),
      timeout_error(h)
    ]
  end

  defp harness_errors(harness, h) when harness in ["antigravity", "cursor"],
    do: [timeout_error(h)]

  defp harness_errors("openai_chat", h) do
    [
      url_error("h.endpoint", h["endpoint"], :public),
      compat_error("h.model", "openai_chat", %{"model" => h["model"], "endpoint" => h["endpoint"]}),
      key_name_error(h),
      effort_error("openai_chat", h),
      number_error("h.temperature", h["temperature"], 0, 2),
      secs_error("h.max_tokens", h["max_tokens"], 1, nil),
      timeout_error(h)
    ]
  end

  defp harness_errors("openclaw", h) do
    provider = String.trim(str(h["provider"]))
    model = String.trim(str(h["model"]))

    [
      url_error("h.endpoint", h["endpoint"], :public),
      if(
        model != "" and provider not in ["" | @openclaw_free] and
          not String.starts_with?(model, provider <> "/"),
        do: {"h.model", "Must start with #{provider}/ for this provider."}
      ),
      compat_error("h.model", "openclaw", %{"model" => model, "provider" => provider}),
      timeout_error(h)
    ]
  end

  defp harness_errors("process", h) do
    [env_name_error("h.model_env_key", h["model_env_key"]), timeout_error(h)]
  end

  defp harness_errors("http", h) do
    [
      url_error("h.url", h["url"], :public),
      if(h["method"] not in @http_methods,
        do: {"h.method", "Pick GET, POST, PUT, PATCH or DELETE."}
      ),
      url_error("h.health_endpoint", h["health_endpoint"], :url),
      payload_error(h["payload_template"]),
      secs_error("h.health_timeout_sec", h["health_timeout_sec"], 1, nil),
      timeout_error(h)
    ]
  end

  defp harness_errors("agrenting", h) do
    [
      url_error("h.base_url", h["base_url"], :url),
      secs_error("h.timeout_sec", h["timeout_sec"], 1, nil),
      poll_error(h["poll_sec"])
    ]
  end

  defp harness_errors(_harness, _h), do: []

  defp key_name_error(h) do
    case present(h["api_key_secret"]) do
      nil ->
        nil

      name ->
        if not Regex.match?(@env_name, name),
          do: {"h.api_key_secret", "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."}
    end
  end

  defp effort_error(harness, h) do
    level = present(h["effort"])

    if level && level not in effort_levels(harness),
      do: {"h.effort", "Pick one of the levels shown."}
  end

  # RuntimeTimeout adapters refuse more than their @max_timeout, 3,600,000 ms.
  defp timeout_error(h), do: secs_error("h.timeout_sec", h["timeout_sec"], 1, 3600)

  defp env_errors(harness, env) do
    env
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn name ->
      cond do
        not Regex.match?(@env_name, name) ->
          {"env", "#{name}: use letters, digits and _ only, not starting with a digit."}

        harness == "claude_code" and name in @claude_env ->
          {"env", "#{name} comes from the Model card. Remove this row."}

        true ->
          nil
      end
    end)
  end

  # Port of show.ex billing_error/1.
  defp rate_errors(_path, nil, _rates), do: []

  defp rate_errors(path, _model, rates) do
    rates = Map.new(@rate_keys, &{&1, String.trim(str((rates || %{})[&1]))})
    entered = Enum.reject(rates, fn {_key, value} -> value == "" end)

    cond do
      entered == [] ->
        []

      not Enum.all?(entered, fn {_key, value} -> Pricing.valid_rate?(value) end) ->
        [{path, "Billing rates must be zero or positive USD amounts per million tokens."}]

      rates["input_usd_per_mtok"] == "" or rates["output_usd_per_mtok"] == "" ->
        [{path, "Billing needs both an input and an output rate."}]

      true ->
        []
    end
  end

  defp backup_errors(%{"backup" => %{} = b} = draft) do
    adapter = b["adapter"]

    if adapter in @backup_adapters do
      endpoint_mode =
        case adapter do
          "openai_chat" -> :public
          "claude_code" -> :url
          _ -> :https
        end

      [
        if(backup_endpoint?(b), do: url_error("backup.endpoint", b["endpoint"], endpoint_mode)),
        if(adapter == "claude_code", do: command_error("backup.command", b["command"])),
        if(adapter == "native" and b["provider"] not in Provider.providers(),
          do: {"backup.provider", "Pick Anthropic, OpenAI, Google or OpenAI-compatible."}
        ),
        compat_error("backup.model", adapter, %{
          "model" => b["model"],
          "endpoint" => b["endpoint"],
          "command" =>
            if(adapter == "claude_code", do: claude_command(b["command"]), else: b["command"])
        }),
        if(route(backup_route(b)) == route(main_route(draft)),
          do: {"backup", "The backup must differ from the main runtime."}
        )
      ] ++
        if(backup_rates?(draft),
          do: rate_errors("backup.rates", b["model"], b["rates"]),
          else: []
        )
    else
      [{"backup.adapter", "Pick Claude Code, Codex, Native agent or OpenAI Chat."}]
    end
  end

  defp backup_errors(_draft), do: []

  defp url_error(path, value, mode) do
    value = String.trim(str(value))
    uri = URI.parse(value)
    host? = is_binary(uri.host) and uri.host != ""

    cond do
      value == "" ->
        nil

      mode == :https and uri.scheme != "https" ->
        {path, "Use an HTTPS URL."}

      uri.scheme not in ["http", "https"] or not host? ->
        {path, "Use a full http(s) URL."}

      mode == :public and HttpAdapter.validate_public_url(value, resolve: false) != :ok ->
        {path, "Must be a public URL: local and private hosts are blocked."}

      true ->
        nil
    end
  end

  defp command_error(path, value) do
    if Regex.match?(@shell_chars, String.trim(str(value))),
      do: {path, "One executable name: no spaces or shell characters."}
  end

  defp compat_error(path, adapter, config) do
    case ModelCompatibility.validate(
           adapter,
           Map.new(config, fn {k, v} -> {k, String.trim(str(v))} end)
         ) do
      :ok -> nil
      {:error, message} -> {path, message}
    end
  end

  # A blank Claude Code command runs the server default, as the adapter does.
  defp claude_command(command) do
    present(command) || Application.get_env(:cympho, :claude_code_command) ||
      System.get_env("CYMPHO_CLAUDE_COMMAND")
  end

  defp window_error(value) do
    case window(value) do
      {:ok, _window} -> nil
      {:error, message} -> {"h.context_window", message}
    end
  end

  defp window(value) do
    text = value |> str() |> String.replace(~r/[\s,_]/, "")

    case Integer.parse(text) do
      _ when text == "" -> {:error, "Type the window in tokens."}
      {n, ""} when n < 50_000 -> {:error, "At least 50,000 tokens: Summarise at starts there."}
      {n, ""} when n > 2_000_000 -> {:error, "At most 2,000,000 tokens."}
      {n, ""} -> {:ok, n}
      _ -> {:error, "Type the window as a whole number of tokens."}
    end
  end

  defp window_int(value) do
    case window(value) do
      {:ok, n} -> n
      _ -> nil
    end
  end

  defp secs_error(path, value, min, max) do
    case String.trim(str(value)) do
      "" ->
        nil

      text ->
        case Integer.parse(text) do
          {n, ""} when n >= min and (is_nil(max) or n <= max) -> nil
          _ when is_nil(max) -> {path, "A whole number above 0."}
          _ -> {path, "A whole number from #{min} to #{max}."}
        end
    end
  end

  defp number_error(path, value, min, max) do
    case String.trim(str(value)) do
      "" ->
        nil

      text ->
        case Float.parse(text) do
          {n, ""} when n >= min and n <= max -> nil
          _ -> {path, "A number from #{min} to #{max}."}
        end
    end
  end

  # Stored as whole ms; agrenting_adapter.ex int_config/3 needs them above 0.
  defp poll_error(value) do
    case String.trim(str(value)) do
      "" ->
        nil

      text ->
        case Float.parse(text) do
          {n, ""} when round(n * 1_000) > 0 -> nil
          _ -> {"h.poll_sec", "A number of seconds above 0."}
        end
    end
  end

  defp env_name_error(path, value) do
    value = String.trim(str(value))

    if value != "" and not Regex.match?(@env_name, value),
      do: {path, "Use letters, digits and _ only, not starting with a digit."}
  end

  defp payload_error(value) do
    case String.trim(str(value)) do
      "" ->
        nil

      text ->
        case Jason.decode(text) do
          {:ok, %{}} -> nil
          {:ok, _other} -> {"h.payload_template", "Use a JSON object."}
          {:error, _} -> {"h.payload_template", "Not valid JSON yet."}
        end
    end
  end

  defp main_route(%{"harness" => harness} = draft) do
    h = current_h(draft)

    endpoint =
      case harness do
        "native" -> native_endpoint(h)
        "openai_chat" -> h["endpoint"]
        _ -> h["base_url"]
      end

    {adapter(harness), h["model"], endpoint, if(harness == "claude_code", do: h["command"]),
     if(harness == "native", do: h["provider"])}
  end

  defp backup_route(b) do
    {b["adapter"], b["model"], if(backup_endpoint?(b), do: b["endpoint"]),
     if(b["adapter"] == "claude_code", do: b["command"]),
     if(b["adapter"] == "native", do: b["provider"])}
  end

  defp route(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&String.trim(str(&1)))

  defp backup_endpoint?(%{"adapter" => "native", "provider" => provider}),
    do: provider == "openai_compatible"

  defp backup_endpoint?(%{"adapter" => adapter}), do: adapter in @backup_adapters

  # The backup shows rate fields when it reports tokens, has a model, and does
  # not share the main model's rate fields (3.5: one entry per model).
  defp backup_rates?(%{"backup" => %{} = b} = draft) do
    model = present(b["model"])

    b["adapter"] in ~w(codex native openai_chat) and not is_nil(model) and
      not (model == model(draft) and usage_reporting(draft) == :tokens)
  end

  defp backup_rates?(_draft), do: false

  # ── Saving ────────────────────────────────────────────────────────────

  @doc """
  The attrs a save writes (3.2, 3.4 `backup`, 3.5):
  `{:ok, %{"adapter", "config", "runtime_config", "max_concurrent_jobs"}}`,
  or `{:error, errors}` when `errors/1` finds a format fault.
  """
  @spec to_attrs(map(), draft()) :: {:ok, map()} | {:error, map()}
  def to_attrs(agent, draft) do
    case errors(draft) do
      errors when errors == %{} -> {:ok, attrs(agent, clamp_draft(draft))}
      errors -> {:error, errors}
    end
  end

  defp clamp_draft(draft), do: Map.put(draft, "native", clamp_summarize(draft["native"], draft))

  defp attrs(agent, draft) do
    harness = draft["harness"]
    config = map(Map.get(agent, :config))
    rc = map(Map.get(agent, :runtime_config))

    {config, rc} =
      if harness do
        h = current_h(draft)

        rc_drop =
          ["profile_id" | @owned_config_keys] ++ if(harness == "native", do: ["native"], else: [])

        {config |> Map.drop(@owned_config_keys) |> harness_config(harness, h, draft),
         Map.drop(rc, rc_drop)}
      else
        {config, Map.delete(rc, "profile_id")}
      end

    # Rate fields show, and are checked, only for :tokens harnesses (2.3).
    rate_model = if usage_reporting(draft) == :tokens, do: model(draft)

    {config, rc} =
      {config, rc}
      |> put_pricing(rate_model, draft["rates"])
      |> put_backup_pricing(draft)
      |> put_legacy_fallback(agent, harness)

    rc =
      rc
      |> put_runtime_env(harness, draft)
      |> put_billing_mode(agent, draft["billing_mode"])
      |> put_backup_attr(draft["backup"])

    %{
      "adapter" => if(harness, do: adapter(harness), else: agent |> Map.get(:adapter) |> to_s()),
      "config" => config,
      "runtime_config" => rc,
      "max_concurrent_jobs" => draft["jobs"]
    }
  end

  defp harness_config(config, "native", h, draft) do
    compat? = h["provider"] == "openai_compatible"

    put_values(config, [
      {"provider", h["provider"]},
      {"endpoint", if(compat?, do: h["endpoint"])},
      {"model", h["model"]},
      {"api_key_secret", present(h["api_key_secret"])},
      {"context_window", window_int(h["context_window"])},
      {"native", Options.to_config(draft["native"])}
    ])
  end

  defp harness_config(config, "claude_code", h, _draft) do
    put_values(config, [
      {"command", h["command"]},
      {"api_key_secret", present(h["api_key_secret"])},
      {"resume", if(h["resume"] == true, do: true)},
      {"stall_timeout", ms_unless(h["stall_sec"], @claude_stall_sec)},
      {"max_run_ms", ms_unless(h["max_run_sec"], @claude_max_run_sec)}
    ])
  end

  defp harness_config(config, "codex", h, _draft) do
    config
    |> put_values([
      {"model", h["model"]},
      {"api_key_secret", present(h["api_key_secret"])},
      {"reasoning_effort", h["effort"]},
      {"base_url", h["base_url"]}
    ])
    |> put_timeout(h, timeout_default("codex", h))
  end

  defp harness_config(config, "antigravity", h, _draft) do
    config
    |> Map.merge(RuntimeOptions.process_defaults("antigravity"))
    |> put_values([
      {"process_preset", "antigravity"},
      {"command", h["command"]},
      {"args", h["args"]},
      {"cwd", h["cwd"]}
    ])
    |> put_timeout(h, timeout_default("antigravity", h))
  end

  defp harness_config(config, "cursor", h, _draft) do
    config
    |> put_values([
      {"model", h["model"]},
      {"command", h["command"]},
      {"mode", if(h["mode"] in ["ask", "plan"], do: h["mode"])},
      {"force", if(h["force"] == true, do: true)},
      {"headless", if(h["headless"] == true, do: true)}
    ])
    |> put_timeout(h, timeout_default("cursor", h))
  end

  defp harness_config(config, "openai_chat", h, _draft) do
    temperature = float(h["temperature"])

    config
    |> put_values([
      {"endpoint", h["endpoint"]},
      {"model", h["model"]},
      {"api_key_secret", present(h["api_key_secret"])},
      {"reasoning_effort", h["effort"]},
      {"temperature",
       if(temperature != schema_default("openai_chat", :temperature), do: temperature)},
      {"max_tokens", int(h["max_tokens"])},
      {"system_prompt", h["system_prompt"]}
    ])
    |> put_timeout(h, timeout_default("openai_chat", h))
  end

  defp harness_config(config, "openclaw", h, _draft) do
    config
    |> put_values([
      {"provider", h["provider"]},
      {"model", h["model"]},
      {"endpoint", h["endpoint"]},
      {"agent_runtime", h["agent_runtime"]},
      {"harness_id", h["harness_id"]},
      {"context", context_map(h)}
    ])
    |> put_timeout(h, timeout_default("openclaw", h))
  end

  # Template keys are always stored; typed values go over them.
  defp harness_config(config, "process", h, _draft) do
    template = template_of(h)
    defaults = RuntimeOptions.process_defaults(template)
    stdin = h["prompt_stdin"] == true

    config
    |> Map.merge(defaults)
    |> put_values([
      {"process_preset", template},
      {"command", h["command"]},
      {"args", h["args"]},
      {"model_arg_template", h["model_arg_template"]},
      {"prompt_arg_template", h["prompt_arg_template"]},
      {"prompt_stdin", if(stdin != Map.get(defaults, "prompt_stdin", true), do: stdin)},
      {"model", h["model"]},
      {"model_env_key", h["model_env_key"]},
      {"cwd", h["cwd"]}
    ])
    |> put_timeout(h, timeout_default("process", h))
  end

  defp harness_config(config, "http", h, _draft) do
    method = h["method"] |> str() |> String.trim() |> String.downcase()
    payload = String.trim(str(h["payload_template"]))

    config
    |> put_values([
      {"url", h["url"]},
      {"method", if(method != "post", do: method)},
      {"headers", rows_map(h["headers"])},
      {"auth_token", h["auth_token"]},
      {"payload_template", if(payload != "", do: Jason.decode!(payload))},
      {"health_endpoint", h["health_endpoint"]},
      {"health_timeout",
       ms_unless(h["health_timeout_sec"], div(schema_default("http", :health_timeout), 1_000))}
    ])
    |> put_timeout(h, timeout_default("http", h))
  end

  defp harness_config(config, "agrenting", h, _draft) do
    poll = h["poll_sec"] |> float() |> then(&(&1 && round(&1 * 1_000)))

    put_values(config, [
      {"delivery_mode", if(present(h["delivery_mode"]) != "output", do: h["delivery_mode"])},
      {"base_url", h["base_url"]},
      {"timeout", ms_unless(h["timeout_sec"], agrenting_timeout_sec())},
      {"poll_interval_ms", if(poll != @agrenting_poll_ms, do: poll)}
    ])
  end

  # A row still showing a stored non-string value as JSON keeps that value.
  defp context_map(h) do
    stored = h["stored_context"] || %{}

    h["context"]
    |> rows_map()
    |> Map.new(fn {key, value} ->
      if Map.has_key?(stored, key) and value == context_text(stored[key]),
        do: {key, stored[key]},
        else: {key, value}
    end)
  end

  # Only timeout_sec is stored (the run is refused when units disagree), and
  # not at all when it equals the default. A stored value that is not whole
  # seconds stays as it was until the stepper changes (3.2).
  defp put_timeout(config, h, default) do
    case h["stored_timeout"] do
      %{"key" => key, "value" => value, "shown" => shown} ->
        if String.trim(str(h["timeout_sec"])) == shown,
          do: config |> Map.drop(["timeout_sec", "timeout", "timeout_ms"]) |> Map.put(key, value),
          else: put_timeout(config, Map.delete(h, "stored_timeout"), default)

      _ ->
        case int(h["timeout_sec"]) do
          sec when is_integer(sec) and sec != default -> Map.put(config, "timeout_sec", sec)
          _ -> config
        end
    end
  end

  # Blank values are skipped (config already lost every owned key).
  defp put_values(config, entries) do
    Enum.reduce(entries, config, fn {key, value}, acc ->
      case clean(value) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp clean(value) when is_binary(value), do: present(value)
  defp clean(value) when value in [[], %{}], do: nil
  defp clean(value) when is_list(value), do: Enum.reject(value, &(String.trim(str(&1)) == ""))
  defp clean(value), do: value

  defp ms_unless(secs, default) do
    case int(secs) do
      sec when is_integer(sec) and sec != default -> sec * 1_000
      _ -> nil
    end
  end

  # Rates live in runtime_config.pricing[model]; the config copy is removed.
  defp put_pricing(pair, nil, _rates), do: pair

  defp put_pricing({config, rc}, model, rates) do
    rates =
      for key <- @rate_keys,
          value = String.trim(str((rates || %{})[key])),
          value != "",
          into: %{},
          do: {key, value}

    rc_pricing =
      if rates == %{},
        do: Map.delete(map(rc["pricing"]), model),
        else: Map.put(map(rc["pricing"]), model, rates)

    {put_map(config, "pricing", Map.delete(map(config["pricing"]), model)),
     put_map(rc, "pricing", rc_pricing)}
  end

  defp put_backup_pricing(pair, %{"backup" => %{} = b} = draft) do
    if backup_rates?(draft), do: put_pricing(pair, present(b["model"]), b["rates"]), else: pair
  end

  defp put_backup_pricing(pair, _draft), do: pair

  defp put_map(map, key, value) when value == %{}, do: Map.delete(map, key)
  defp put_map(map, key, value), do: Map.put(map, key, value)

  # A legacy explicit list is stored once, as the entries eligible before the
  # save (the old profile id would otherwise become eligible); none when empty.
  defp put_legacy_fallback({config, rc}, agent, harness) do
    sources = [map(Map.get(agent, :runtime_config)), map(Map.get(agent, :config))]

    values =
      for source <- sources, key <- @fallback_keys, Map.has_key?(source, key), do: source[key]

    if values == [] do
      {config, rc}
    else
      eligible =
        if Enum.any?(values, &holds_id?/1),
          do: RuntimeProfiles.fallback_profile_ids(agent),
          else: []

      config = if harness, do: Map.drop(config, @fallback_keys), else: config
      rc = Map.drop(rc, @fallback_keys)
      rc = if eligible == [], do: rc, else: Map.put(rc, "fallback_profile_ids", eligible)
      {config, rc}
    end
  end

  defp holds_id?(value) when is_binary(value),
    do: value |> String.split([",", "\n"]) |> Enum.any?(&(String.trim(&1) != ""))

  defp holds_id?(value) when is_list(value), do: Enum.any?(value, &holds_id?/1)
  defp holds_id?(value) when is_atom(value), do: not is_nil(value)
  defp holds_id?(_value), do: false

  defp put_runtime_env(rc, harness, draft) do
    env = draft["env"] || %{}

    env =
      if harness == "claude_code" do
        h = current_h(draft)

        put_values(env, [
          {"ANTHROPIC_MODEL", h["model"]},
          {"ANTHROPIC_BASE_URL", h["base_url"]},
          {"CLAUDE_CODE_EFFORT_LEVEL", h["effort"]}
        ])
      else
        env
      end

    if env == %{} and not Map.has_key?(rc, "env"), do: rc, else: Map.put(rc, "env", env)
  end

  # Port of show.ex put_billing_mode/3: written only when it changes the outcome.
  defp put_billing_mode(rc, _agent, "flat_rate"), do: Map.put(rc, "billing_mode", "flat_rate")

  defp put_billing_mode(rc, agent, "metered") do
    effective = Map.merge(map(Map.get(agent, :config)), map(Map.get(agent, :runtime_config)))

    if effective["billing_mode"] == "flat_rate",
      do: Map.put(rc, "billing_mode", "metered"),
      else: rc
  end

  defp put_billing_mode(rc, _agent, _mode), do: rc

  defp put_backup_attr(rc, nil), do: Map.delete(rc, "backup")

  defp put_backup_attr(rc, %{} = b) do
    adapter = b["adapter"]

    backup =
      put_values(%{}, [
        {"adapter", adapter},
        {"model", b["model"]},
        {"endpoint", if(backup_endpoint?(b), do: b["endpoint"])},
        {"provider", if(adapter == "native", do: b["provider"])},
        {"command", if(adapter == "claude_code", do: b["command"])}
      ])

    Map.put(rc, "backup", backup)
  end

  # ── Small helpers ─────────────────────────────────────────────────────

  defp adapter("antigravity"), do: "process"
  defp adapter(harness), do: harness

  defp current_h(%{"harness" => harness} = draft) when is_binary(harness),
    do: get_in(draft, ["h", harness]) || harness_defaults(harness)

  defp current_h(_draft), do: %{}

  defp template_of(h), do: if(h["template"] in @template_ids, do: h["template"], else: "custom")

  defp blank_rates, do: Map.new(@rate_keys, &{&1, ""})

  # The stored value, even above the slider's 10 (the schema allows any n > 0).
  defp jobs(n) when is_integer(n) and n > 0, do: n
  defp jobs(_n), do: 3

  defp map(%{} = map), do: map
  defp map(_value), do: %{}

  defp str(nil), do: ""
  defp str(value) when is_binary(value), do: value
  defp str(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp str(_value), do: ""

  defp to_s(nil), do: nil
  defp to_s(value), do: to_string(value)

  defp present(value) do
    case String.trim(str(value)) do
      "" -> nil
      text -> text
    end
  end

  defp default_to("", default), do: default
  defp default_to(value, _default), do: value

  defp first(config, keys), do: Enum.find_value(keys, "", &present(config[&1]))

  defp int(value) when is_integer(value), do: value

  defp int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_value), do: nil

  defp float(value) when is_number(value), do: value / 1

  defp float(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp float(_value), do: nil

  defp ms_to_secs(value, default) do
    case int(value) do
      ms when is_integer(ms) and ms > 0 -> to_string(div(ms + 999, 1_000))
      _ -> to_string(default)
    end
  end

  defp poll_text(ms) when rem(ms, 1_000) == 0, do: to_string(div(ms, 1_000))
  defp poll_text(ms), do: ms |> Kernel./(1_000) |> Float.round(3) |> to_string()

  defp list(value) when is_list(value), do: Enum.map(value, &str/1)
  defp list(_value), do: []

  # Rows are [name, value] lists; params may send index maps of key/value.
  defp rows(%{} = value) do
    if Enum.all?(Map.keys(value), &(is_binary(&1) and &1 =~ ~r/^\d+$/)) do
      value
      |> Enum.sort_by(fn {index, _row} -> String.to_integer(index) end)
      |> Enum.map(fn {_index, row} -> [str(row["key"]), str(row["value"])] end)
    else
      value |> Enum.sort() |> Enum.map(fn {k, v} -> [str(k), str(v)] end)
    end
  end

  defp rows(value) when is_list(value) do
    Enum.flat_map(value, fn
      [k, v] -> [[str(k), str(v)]]
      {k, v} -> [[str(k), str(v)]]
      _ -> []
    end)
  end

  defp rows(_value), do: []

  defp clean_rows(value),
    do: value |> rows() |> Enum.reject(fn [k, _v] -> String.trim(k) == "" end)

  defp rows_map(value),
    do: value |> clean_rows() |> Map.new(fn [k, v] -> {String.trim(k), v} end)

  defp context_text(value) when is_binary(value), do: value
  defp context_text(value), do: Jason.encode!(value)

  defp payload_text(%{} = payload), do: Jason.encode!(payload, pretty: true)
  defp payload_text(value), do: str(value)
end
