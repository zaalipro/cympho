defmodule CymphoWeb.HarnessSetupComponents do
  @moduledoc """
  Direction A's "How it runs" parts, shared by the agent Setup tab and Hire
  (spec 02 §2.1–2.3, §3.6): the harness switcher, the bezel cards of the
  selected harness, the Setup-only cards (environment, permissions, identity,
  links, "The rest lives in Advanced") and the ink blocks (summary, memory,
  changes, readiness).

  Everything reads the `Cympho.Agents.HarnessSetup` draft and catalog. Only
  the selected harness's cards render, so no hidden panel posts. Field names
  follow `HarnessSetup.put_params/2`: `agent[harness]`, `agent[h][<field>]`,
  `agent[native][...]`, `agent[max_concurrent_jobs]`, `agent[billing_mode]`,
  `agent[pricing][...]` and `agent[backup][...]`. Env rows post
  `env_keys[i]`/`env_values[i]`; the LiveView turns them into `agent[env]`.

  Events the LiveView handles: `pick_harness` (`harness`), `use_connection`
  (`id`), `toggle_more_harnesses`, `reset_native_options`, `kv_add`/`kv_remove`
  (`field`: headers, context), `tok_add`/`tok_remove` (`field`: args,
  model_arg_template, prompt_arg_template), `add_env_row`/`remove_env_row`,
  `test_adapter` and `set_tab`.
  """
  use Phoenix.Component

  import CymphoWeb.SetupControls
  import CymphoWeb.Components.R3, only: [r3_icon: 1, pill: 1, text_link: 1]

  alias Cympho.Adapters.RuntimeOptions
  alias Cympho.Agents.{Agent, HarnessSetup}
  alias Cympho.Finances.Pricing
  alias Cympho.Native.{Defaults, Models, Options, Provider}
  alias Cympho.RuntimeCapacity

  @icons %{
    "claude_code" => "i-term",
    "codex" => "i-term",
    "antigravity" => "i-orbit",
    "native" => "i-bolt",
    "cursor" => "i-cursor",
    "openclaw" => "i-hub",
    "openai_chat" => "i-chat",
    "process" => "i-cmd",
    "http" => "i-send",
    "agrenting" => "i-store"
  }

  @native_providers [
    %{value: "anthropic", label: "Anthropic", sub: "Claude API"},
    %{value: "openai", label: "OpenAI", sub: "OpenAI API"},
    %{value: "google", label: "Google", sub: "Gemini API"},
    %{value: "openai_compatible", label: "OpenAI-compatible", sub: "Your HTTPS endpoint"}
  ]

  @backup_harnesses [
    {"claude_code", "Claude Code"},
    {"codex", "Codex"},
    {"native", "Native agent"},
    {"openai_chat", "OpenAI Chat"}
  ]

  @rate_fields [
    {"input_usd_per_mtok", "Input"},
    {"output_usd_per_mtok", "Output"},
    {"cached_input_usd_per_mtok", "Cached input"}
  ]

  @window_marks [
    {64_000, "64k"},
    {128_000, "128k"},
    {200_000, "200k"},
    {256_000, "256k"},
    {400_000, "400k"},
    {1_000_000, "1M"},
    {2_000_000, "2M"}
  ]

  @notebooks [{"agent", "This agent"}, {"company", "Whole company"}, {"off", "Off"}]
  @openclaw_free ~w(custom openrouter ollama vllm)

  # Stepper bounds per {harness, field}: a superset of what HarnessSetup.errors/1
  # accepts, so the browser never blocks a submit the server would take.
  # nil max: errors/1 has none. Poll is whole ms (step "any" would make the
  # +/- buttons' stepUp/stepDown throw).
  @secs_bounds %{
    {"claude_code", "stall_sec"} => {1, 3600, 1},
    {"claude_code", "max_run_sec"} => {1, nil, 1},
    {"http", "health_timeout_sec"} => {1, nil, 1},
    {"agrenting", "timeout_sec"} => {1, nil, 1},
    {"agrenting", "poll_sec"} => {0.001, nil, 0.001}
  }

  ## ── Switcher ──────────────────────────────────────────────────

  attr :selected, :string, default: nil, doc: "the draft's harness; nil presses none"
  attr :more_open, :boolean, default: false, doc: "the More row is open (toggle_more_harnesses)"

  attr :id, :string,
    default: "agent-runtime-profile",
    doc: "keeps old #agent-runtime-profile links"

  @doc """
  The harness cards: Claude Code, Codex, Antigravity, Native agent and More
  harnesses, each with its MB line (2.2). The More row is open while
  `more_open` is set or one of its six harnesses is selected; the More card
  then carries that harness's title. With none selected, ends with the
  "Pick a harness" hint.
  """
  def harness_switcher(assigns) do
    {more, main} = Enum.split_with(HarnessSetup.catalog(), & &1.more)
    picked = Enum.find(more, &(&1.id == assigns.selected))

    assigns =
      assign(assigns,
        main: main,
        more: more,
        picked: picked,
        open: assigns.more_open || picked != nil,
        current: Enum.find(main ++ more, &(&1.id == assigns.selected))
      )

    ~H"""
    <div id={@id}>
      <div class="su-hz" role="group" aria-label="Harness">
        <button
          :for={h <- @main}
          type="button"
          class="su-hcard"
          phx-click="pick_harness"
          phx-value-harness={h.id}
          aria-pressed={to_string(@selected == h.id)}
          data-harness={h.id}
        >
          <span :if={h.badge} class="su-flag">{h.badge}</span>
          <span class="su-rd" aria-hidden="true"></span>
          <span class="su-gly"><.r3_icon name={icon(h.id)} class="ico" /></span>
          <span>
            <span class="su-hn">{h.title}</span>
            <span class="su-hd">{h.sub}</span>
          </span>
          <.mb_line h={h} />
        </button>
        <button
          type="button"
          class="su-hcard"
          phx-click="toggle_more_harnesses"
          aria-expanded={to_string(@open)}
          aria-controls={@open && "#{@id}-more"}
          aria-pressed={to_string(@picked != nil)}
          data-harness="more"
        >
          <span class="su-gly">
            <.r3_icon name={if @picked, do: icon(@picked.id), else: "i-grid"} class="ico" />
          </span>
          <span>
            <span class="su-hn">{if @picked, do: @picked.title, else: "More harnesses"}</span>
            <span class="su-hd">
              {if @picked, do: @picked.sub, else: Enum.map_join(@more, ", ", & &1.title)}
            </span>
          </span>
          <span class="su-hm"><b>{length(@more)}</b> <span>more ways to run</span></span>
        </button>
      </div>
      <div :if={@open} id={"#{@id}-more"} class="su-more" role="group" aria-label="More harnesses">
        <button
          :for={h <- @more}
          type="button"
          class="su-mcard"
          phx-click="pick_harness"
          phx-value-harness={h.id}
          aria-pressed={to_string(@selected == h.id)}
          data-harness={h.id}
        >
          <span class="su-gly"><.r3_icon name={icon(h.id)} class="ico" /></span>
          <span>
            <span class="su-cls">{h.class}</span>
            <span class="su-hn">{h.title}</span>
            <span class="su-hd">{h.sub}</span>
          </span>
          <.mb_line h={h} />
        </button>
      </div>
      <p :if={!@current} class="su-cfg-h">
        <.r3_icon name="i-info" class="ico s14" />
        <span>Pick a harness. Until you do, this agent keeps the runtime it has.</span>
      </p>
    </div>
    """
  end

  defp mb_line(assigns) do
    ~H"""
    <span class="su-hm"><b>{@h.mb}</b> <span :if={@h.note}>{@h.note}</span></span>
    """
  end

  ## ── The selected harness's cards ──────────────────────────────

  attr :draft, :map, required: true, doc: "the HarnessSetup draft"
  attr :errors, :map, default: %{}, doc: "HarnessSetup.errors/1"
  attr :page, :atom, default: :setup, values: [:setup, :hire]
  attr :secret_keys, :list, default: [], doc: "key names this agent's runs receive"

  attr :native_defaults, :map,
    default: nil,
    doc: "Native.Defaults.effective/1 for the company; nil uses the built-in defaults"

  attr :running, :integer, default: 0, doc: "active runs, for the capacity hint"
  attr :legacy_fallback, :list, default: [], doc: "ids of a legacy explicit fallback list"

  attr :native_keys, :list,
    default: nil,
    doc: "company key names with a value, the only ones Native reads; nil uses secret_keys"

  attr :new_key, :map,
    default: nil,
    doc: "the pending new key, %{name, ready?, error} (never its value); nil when none"

  attr :connections, :list,
    default: [],
    doc: "HarnessSetup.connections/3: other agents' setups for the Same as row"

  @doc """
  The hidden `agent[harness]` input, then the selected harness's cards
  (2.3): Model, Context and memory, Tools, Run limits (Adv), Backup runtime
  (Adv) and Billing. A draft without a harness renders no card (R21).

  The Model card of Native, Claude Code, Codex and OpenAI Chat starts with
  "Same as" (`use_connection`, `id`) when `connections` has that harness, and
  holds the API key row (`agent[h][api_key_secret]`, plus
  `agent[new_api_key][name|value]` while `new_key` is set).
  """
  def harness_cards(%{draft: %{"harness" => nil}} = assigns) do
    ~H"""
    <.quiet>
      This agent's adapter is not one of the harnesses above. Pick one to set it up here.
    </.quiet>
    """
  end

  def harness_cards(assigns) do
    assigns = card_assigns(assigns)

    ~H"""
    <input type="hidden" name="agent[harness]" value={@harness} />
    <.model_card {card_attrs(assigns)} />
    <.memory_card {card_attrs(assigns)} />
    <.tools_card {card_attrs(assigns)} />
    <.limits_card {card_attrs(assigns)} running={@running} />
    <.backup_card {card_attrs(assigns)} legacy={@legacy_fallback} />
    <.billing_card {card_attrs(assigns)} />
    """
  end

  defp card_assigns(assigns) do
    draft = assigns.draft
    harness = draft["harness"]

    assign(assigns,
      harness: harness,
      h: get_in(draft, ["h", harness]) || %{},
      native: draft["native"] || Options.defaults(),
      native_defaults: assigns.native_defaults || Defaults.effective(nil),
      key_pool: key_pool(harness, assigns),
      secret_keys: known_keys(draft, assigns.secret_keys)
    )
  end

  # The secrets a named key may come from: Native reads company keys with a
  # value only (`native_keys`; nil uses `secret_keys`).
  defp key_pool("native", %{native_keys: keys}) when is_list(keys), do: keys
  defp key_pool(_harness, assigns), do: assigns.secret_keys

  # A key counts when a company Secret holds it or, except on Native (its
  # model key comes only from Secrets), the draft's env sets it.
  defp known_keys(%{"harness" => "native"}, secret_keys), do: secret_keys
  defp known_keys(draft, secret_keys), do: secret_keys ++ Map.keys(draft["env"] || %{})

  # The key the summary and the env card find: a named key comes from Secrets
  # only (spec 03 R14), never the draft's env rows.
  defp found_key(draft, h, names, secret_keys) do
    pool = if present(h["api_key_secret"]), do: secret_keys, else: known_keys(draft, secret_keys)
    Enum.find(names, &(&1 in pool))
  end

  defp card_attrs(assigns),
    do:
      Map.take(assigns, [
        :draft,
        :errors,
        :page,
        :secret_keys,
        :harness,
        :h,
        :native,
        :native_defaults,
        :key_pool,
        :new_key,
        :connections
      ])

  ## Model card

  defp model_card(%{harness: "native"} = assigns) do
    provider = assigns.h["provider"]
    window = window_int(assigns.h["context_window"])
    {sent_as, level_text} = thinking_hint(assigns.native.thinking, provider, assigns.h["model"])

    assigns =
      assign(assigns,
        providers: @native_providers,
        compat: provider == "openai_compatible",
        sends_to: native_target(assigns.h),
        thinking: Enum.map(Options.thinking_levels(provider), &{&1, Options.thinking_label(&1)}),
        sent_as: sent_as,
        level_text: level_text,
        presets: Options.presets(),
        preset: Options.preset_label(assigns.native.preset),
        cap: cap_for(window),
        native_changes: Options.changes(assigns.native)
      )

    ~H"""
    <.bezel
      id="agent-model"
      icon="i-spark"
      title="Model and effort"
      sub="What this agent thinks with, and how hard"
      index={0}
    >
      <:block title="Model">
        <.same_as_row connections={@connections} harness={@harness} h={@h} />
        <.row label="Provider" sub="Who serves the model">
          <.pick
            id="agent-native-provider"
            name="agent[h][provider]"
            value={@h["provider"]}
            label="Provider"
            options={@providers}
          />
          <.field_error message={@errors["h.provider"]} />
        </.row>
        <.row :if={@compat} label="Endpoint" sub="Your provider's HTTPS URL">
          <.text_field
            id="agent-native-endpoint"
            name="agent[h][endpoint]"
            value={@h["endpoint"]}
            label="Endpoint"
            mono
            placeholder="https://api.example.com/v1/chat/completions"
            {state(@errors, "h.endpoint", need(@h["endpoint"], "Add the endpoint. This provider needs it."))}
          />
        </.row>
        <.row label="Model" sub="Exactly as the provider names it">
          <.text_field
            id="agent-native-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="model id"
            {state(@errors, "h.model", need(@h["model"], "Native agent requires a model."))}
          />
          <:hint>Sends to <b>{@sends_to}</b></:hint>
        </.row>
        <.api_key_row {card_attrs(assigns)} />
      </:block>
      <:block title="Effort">
        <.row label="Starting point" sub="Sets thinking, memory, helpers and steps">
          <fieldset id="agent-native-preset" class="su-pz">
            <legend class="sr">Starting point</legend>
            <%= for {p, j} <- Enum.with_index(@presets) do %>
              <input
                type="radio"
                class="sr"
                id={"agent-native-preset-#{j}"}
                name="agent[native][preset]"
                value={p.id}
                checked={@native.preset == p.id}
              />
              <label for={"agent-native-preset-#{j}"}>
                <b>{p.label}</b>
                <span>{p.sub}</span>
                <span>{preset_line(p.id, @cap)}</span>
              </label>
            <% end %>
          </fieldset>
          <p class="su-hint">
            <%= if @native_changes == [] do %>
              No changes from {@preset}.
            <% else %>
              <b>{plural(length(@native_changes), "change")} from {@preset}:</b>
              {Enum.join(@native_changes, " · ")}
            <% end %>
          </p>
          <.pill :if={@native_changes != []} phx-click="reset_native_options">
            <.r3_icon name="i-refresh" class="ico s14" />Reset to {@preset}
          </.pill>
        </.row>
        <.row label="Thinking" sub="How long it reasons before acting">
          <.seg
            id="agent-native-thinking"
            name="agent[native][thinking]"
            value={@native.thinking}
            label="Thinking"
            options={@thinking}
          />
          <:hint>
            <.effort_hint level={@native.thinking} sent_as={@sent_as} text={@level_text} />
          </:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "claude_code"} = assigns) do
    assigns = assign(assigns, :command, claude_command(assigns.h["command"]))

    ~H"""
    <.bezel
      id="agent-model"
      icon="i-spark"
      title="Model and effort"
      sub="What Cympho starts, and the model it asks for"
      index={0}
    >
      <:block title="Command">
        <.same_as_row connections={@connections} harness={@harness} h={@h} />
        <.row label="Command" sub="What Cympho starts" simple_only>
          <.ro value={@command} icon="i-term" />
          <:hint>Set on the server, or name a wrapper such as <code>cz</code> in Advanced.</:hint>
        </.row>
        <.row label="Command" sub="One executable name" adv>
          <.text_field
            id="agent-claude-code-command"
            name="agent[h][command]"
            value={@h["command"]}
            label="Command"
            mono
            placeholder="claude"
            {state(@errors, "h.command")}
          />
          <:hint>
            Blank uses the server default: <code>CYMPHO_CLAUDE_COMMAND</code>, else <code>claude</code>.
            A Claude-compatible wrapper such as <code>cz</code> works too.
          </:hint>
        </.row>
      </:block>
      <:block title="Model">
        <.row label="Model" sub="Optional">
          <.text_field
            id="agent-claude-code-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="CLI default"
            {state(@errors, "h.model")}
          />
          <:hint>
            Sent as <code>ANTHROPIC_MODEL</code>
            in the run's environment. Claude Code gets no <code>--model</code>
            flag.
          </:hint>
        </.row>
        <.api_key_row {card_attrs(assigns)} />
        <.row label="Base URL" sub="Optional" adv>
          <.text_field
            id="agent-claude-code-base-url"
            name="agent[h][base_url]"
            value={@h["base_url"]}
            label="Base URL"
            mono
            placeholder="Anthropic default"
            {state(@errors, "h.base_url")}
          />
          <:hint>Sent as <code>ANTHROPIC_BASE_URL</code>.</:hint>
        </.row>
      </:block>
      <:block title="Effort">
        <.row label="Effort" sub="How hard it reasons">
          <.effort_seg harness={@harness} h={@h} default="CLI default" />
          <.field_error message={@errors["h.effort"]} />
          <:hint>
            <.effort_hint
              level={@h["effort"]}
              sent_as={["CLAUDE_CODE_EFFORT_LEVEL"]}
              text="A level the model lacks runs at the nearest lower one."
            />
          </:hint>
          <:hint :if={present(@h["base_url"])}>
            Through a gateway, add <code>CLAUDE_CODE_ALWAYS_ENABLE_EFFORT=1</code>
            under Environment if the level does not arrive.
          </:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "codex"} = assigns) do
    ~H"""
    <.bezel
      id="agent-model"
      icon="i-spark"
      title="Model and effort"
      sub="What Codex thinks with"
      index={0}
    >
      <:block title="Model">
        <.same_as_row connections={@connections} harness={@harness} h={@h} />
        <.row label="Model" sub="Passed as --model">
          <.text_field
            id="agent-codex-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="model id"
            {state(@errors, "h.model", need(@h["model"], "Type a model; blank runs the adapter default o4-mini."))}
          />
          <:hint>Claude-family models are refused when it runs.</:hint>
        </.row>
        <.api_key_row {card_attrs(assigns)} />
        <.row label="Base URL" sub="Optional, HTTPS" adv>
          <.text_field
            id="agent-codex-base-url"
            name="agent[h][base_url]"
            value={@h["base_url"]}
            label="Base URL"
            mono
            placeholder="https://api.openai.com/v1"
            {state(@errors, "h.base_url")}
          />
          <:hint>
            Reached through a per-run proxy that allows only <code>POST /v1/responses</code>.
          </:hint>
        </.row>
      </:block>
      <:block title="Effort">
        <.row label="Effort" sub="How hard it reasons">
          <.effort_seg harness={@harness} h={@h} default="CLI default" />
          <.field_error message={@errors["h.effort"]} />
          <:hint>
            <.effort_hint
              level={@h["effort"]}
              sent_as={[~s(-c model_reasoning_effort="<level>")]}
              text="A level the model doesn't offer can fail the run."
            />
          </:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "antigravity"} = assigns) do
    ~H"""
    <.bezel
      id="agent-model"
      icon="i-cmd"
      title="Command and model"
      sub="What Cympho starts. agy picks its own model"
      index={0}
    >
      <:block title="Command">
        <.row label="Command" sub="What Cympho starts" simple_only>
          <.ro value={"#{present(@h["command"]) || "agy"} ‹prompt›"} icon="i-term" />
          <:hint>The prompt goes in as the last argument.</:hint>
        </.row>
        <.row label="Command" sub="Required" adv>
          <.text_field
            id="agent-antigravity-command"
            name="agent[h][command]"
            value={@h["command"]}
            label="Command"
            mono
            placeholder="agy"
            {state(@errors, "h.command", need(@h["command"], "Required before it can run."))}
          />
        </.row>
        <.row label="Extra args" sub="One per entry" adv>
          <.tokens
            id="agent-antigravity-args"
            name="agent[h][args]"
            field="args"
            tokens={@h["args"] || []}
            label="Extra args"
            placeholder="Add an argument, then Enter"
          />
          <:hint>agy takes <code>--effort</code> (none to max).</:hint>
        </.row>
        <.row label="Runs as" adv>
          <.ro value={runs_as("antigravity", @h)} icon="i-term" />
        </.row>
      </:block>
      <:block title="Model">
        <.row label="Model">
          <.quiet>
            <b>agy picks its own model.</b>
            The Antigravity template has no model flag, so Cympho never sends one.
          </.quiet>
        </.row>
        <.row label="Key">
          <.quiet icon="i-key">Cympho checks no provider key for agy.</.quiet>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "cursor"} = assigns) do
    ~H"""
    <.bezel
      id="agent-model"
      icon="i-cursor"
      title="Model and command"
      sub="What Grok Build thinks with, and how it starts"
      index={0}
    >
      <:block title="Model">
        <.row label="Model" sub="auto lets the CLI choose">
          <.text_field
            id="agent-cursor-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="auto"
            {state(@errors, "h.model")}
          />
          <:hint>
            <code>auto</code>
            sends no <code>--model</code>
            flag; anything else is passed as <code>--model</code>.
          </:hint>
        </.row>
        <.row label="Account">
          <.quiet icon="i-key">
            Uses <code>CURSOR_API_KEY</code> from the server's environment, or the CLI's local login.
          </.quiet>
        </.row>
      </:block>
      <:block title="Command" adv>
        <.row label="Command" sub="agent, cursor-agent, cursor or a path">
          <.text_field
            id="agent-cursor-command"
            name="agent[h][command]"
            value={@h["command"]}
            label="Command"
            mono
            placeholder="agent"
            {state(@errors, "h.command")}
          />
          <:hint>
            <code>agent</code>
            and <code>cursor-agent</code>
            run <code>-p ‹prompt› --output-format json</code>. Other commands use the legacy mode with the prompt on stdin.
          </:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "openai_chat"} = assigns) do
    ~H"""
    <.bezel
      id="agent-model"
      icon="i-spark"
      title="Model and sampling"
      sub="Where requests go, and how the model answers"
      index={0}
    >
      <:block title="Model">
        <.same_as_row connections={@connections} harness={@harness} h={@h} />
        <.row label="Endpoint" sub="Chat completions URL">
          <.text_field
            id="agent-openai-chat-endpoint"
            name="agent[h][endpoint]"
            value={@h["endpoint"]}
            label="Endpoint"
            mono
            placeholder="https://api.example.com/v1"
            {state(@errors, "h.endpoint", need(@h["endpoint"], "Required before it can run."))}
          />
          <:hint><code>/chat/completions</code> is added if missing.</:hint>
        </.row>
        <.row label="Model" sub="Exactly as the provider names it">
          <.text_field
            id="agent-openai-chat-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="model id"
            {state(@errors, "h.model", need(@h["model"], "Required before it can run."))}
          />
        </.row>
        <.api_key_row {card_attrs(assigns)} />
      </:block>
      <:block title="Effort">
        <.row label="Effort" sub="How hard it reasons">
          <.effort_seg harness={@harness} h={@h} default="Provider default" />
          <.field_error message={@errors["h.effort"]} />
          <:hint>
            <.effort_hint
              level={@h["effort"]}
              sent_as={["reasoning_effort"]}
              text="Some services ignore it; one that rejects it fails the run."
            />
          </:hint>
        </.row>
      </:block>
      <:block title="Sampling" adv>
        <.row label="Temperature" sub="0 is focused, 2 is loose">
          <.slider
            id="agent-openai-chat-temperature"
            name="agent[h][temperature]"
            value={@h["temperature"]}
            label="Temperature"
            min={0}
            max={2}
            step="any"
          />
          <.field_error message={@errors["h.temperature"]} />
        </.row>
        <.row label="Max tokens" sub="Per reply">
          <.text_field
            id="agent-openai-chat-max-tokens"
            name="agent[h][max_tokens]"
            value={@h["max_tokens"]}
            label="Max tokens"
            mono
            inputmode="numeric"
            placeholder="Provider default"
            {state(@errors, "h.max_tokens")}
          />
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "openclaw"} = assigns) do
    provider = present(assigns.h["provider"])
    free? = provider in @openclaw_free

    assigns =
      assign(assigns,
        free: free?,
        providers: Enum.map(RuntimeOptions.openclaw_provider_options(), fn {_l, v} -> {v, v} end),
        model_placeholder:
          if(free? or is_nil(provider), do: "model id", else: "#{provider}/model-id"),
        names: key_names("openclaw", assigns.h)
      )

    ~H"""
    <.bezel
      id="agent-model"
      icon="i-hub"
      title="Model and gateway"
      sub="Which model the gateway runs, and where it lives"
      index={0}
    >
      <:block title="Model">
        <.row label="Provider" sub="Model family at the gateway">
          <.chips
            id="agent-openclaw-provider"
            name="agent[h][provider]"
            value={@h["provider"]}
            label="Provider"
            options={@providers}
            mono
          />
        </.row>
        <.row label="Model" sub="provider/model">
          <.text_field
            id="agent-openclaw-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder={@model_placeholder}
            {state(@errors, "h.model", need(@h["model"], "Required before it can run."))}
          />
          <:hint :if={@free}>Any model id: this provider takes free-form ids.</:hint>
        </.row>
        <.row label="Gateway" sub="Public URL">
          <.text_field
            id="agent-openclaw-endpoint"
            name="agent[h][endpoint]"
            value={@h["endpoint"]}
            label="Gateway endpoint"
            mono
            placeholder="https://openclaw.example.com"
            {state(@errors, "h.endpoint", need(@h["endpoint"], "Required before it can run."))}
          />
          <.key_line names={@names} secret_keys={@secret_keys} optional />
          <:hint>Tasks go to <code>POST ‹endpoint›/openclaw/v1/tasks</code>.</:hint>
        </.row>
      </:block>
      <:block title="At the gateway">
        <.row label="Runtime">
          <.seg
            id="agent-openclaw-agent-runtime"
            name="agent[h][agent_runtime]"
            value={@h["agent_runtime"]}
            label="Runtime"
            options={[{"", "Gateway default"}, {"subagent", "Subagent"}, {"acp", "ACP"}]}
          />
          <:hint>Sent as the task's runtime type. Gateway default sends none.</:hint>
        </.row>
        <.row label="Harness id" sub="Optional">
          <.text_field
            id="agent-openclaw-harness-id"
            name="agent[h][harness_id]"
            value={@h["harness_id"]}
            label="Harness id"
            mono
            placeholder="e.g. codex"
          />
          <:hint>Sent as the runtime's agent id.</:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "process"} = assigns) do
    assigns =
      assign(assigns,
        templates:
          Enum.map(HarnessSetup.catalog_templates(), fn t ->
            command = if t.command == "", do: "your own command", else: t.command
            %{value: t.id, label: t.label, sub: "#{command} · #{t.mb || t.note}"}
          end)
      )

    ~H"""
    <.bezel
      id="agent-model"
      icon="i-cmd"
      title="Command and model"
      sub="What Cympho starts, and the model it forwards"
      index={0}
    >
      <:block title="Command">
        <.row label="CLI template" sub="Fills the command line">
          <.pick
            id="agent-process-template"
            name="agent[h][template]"
            value={@h["template"]}
            label="CLI template"
            options={@templates}
          />
        </.row>
        <.row label="Command" sub="Required">
          <.text_field
            id="agent-process-command"
            name="agent[h][command]"
            value={@h["command"]}
            label="Command"
            mono
            placeholder="executable"
            {state(@errors, "h.command", need(@h["command"], "Required before it can run."))}
          />
        </.row>
        <.row label="Extra args" sub="Replace the template's args" adv>
          <.tokens
            id="agent-process-args"
            name="agent[h][args]"
            field="args"
            tokens={@h["args"] || []}
            label="Extra args"
            placeholder="Add an argument, then Enter"
          />
        </.row>
        <.row label="Model flag" sub="Use {{model}}" adv>
          <.tokens
            id="agent-process-model-arg-template"
            name="agent[h][model_arg_template]"
            field="model_arg_template"
            tokens={@h["model_arg_template"] || []}
            label="Model flag template"
            placeholder="e.g. --model, then {{model}}"
          />
        </.row>
        <.row label="Prompt template" sub="Use {{prompt}}" adv>
          <.tokens
            id="agent-process-prompt-arg-template"
            name="agent[h][prompt_arg_template]"
            field="prompt_arg_template"
            tokens={@h["prompt_arg_template"] || []}
            label="Prompt template"
            placeholder="e.g. -p, then {{prompt}}"
          />
        </.row>
        <.row label="Prompt on stdin" adv>
          <.switch
            id="agent-process-prompt-stdin"
            name="agent[h][prompt_stdin]"
            checked={@h["prompt_stdin"]}
            label="Prompt on stdin"
          >
            Also pipes the prompt in on stdin.
          </.switch>
        </.row>
        <.row label="Runs as">
          <.ro value={runs_as("process", @h)} icon="i-term" />
        </.row>
      </:block>
      <:block title="Model">
        <.row label="Model" sub="Optional">
          <.text_field
            id="agent-process-model"
            name="agent[h][model]"
            value={@h["model"]}
            label="Model"
            mono
            placeholder="Runtime default"
            {state(@errors, "h.model")}
          />
          <:hint>{process_model_hint(@h)}</:hint>
        </.row>
        <.row label="Model env key" sub="Optional" adv>
          <.text_field
            id="agent-process-model-env-key"
            name="agent[h][model_env_key]"
            value={@h["model_env_key"]}
            label="Model env key"
            mono
            placeholder="e.g. ANTHROPIC_MODEL"
            {state(@errors, "h.model_env_key")}
          />
          <:hint>Also passes the model as this variable.</:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "http"} = assigns) do
    ~H"""
    <.bezel
      id="agent-model"
      icon="i-send"
      title="Webhook"
      sub="Where each task is sent, and how"
      index={0}
    >
      <:block title="Request">
        <.row label="URL" sub="Public http(s)">
          <.text_field
            id="agent-http-url"
            name="agent[h][url]"
            value={@h["url"]}
            label="URL"
            mono
            placeholder="https://hooks.example.com/cympho"
            {state(@errors, "h.url", need(@h["url"], "Required before it can run."))}
          />
        </.row>
        <.row label="Method">
          <.seg
            id="agent-http-method"
            name="agent[h][method]"
            value={@h["method"]}
            label="Method"
            options={for m <- ~w(get post put patch delete), do: {m, String.upcase(m)}}
          />
          <.field_error message={@errors["h.method"]} />
        </.row>
        <.row label="Headers">
          <.kv_rows
            id="agent-http-headers"
            rows={hide_secret_values(@h["headers"])}
            name="agent[h][headers]"
            field="headers"
            add_event="kv_add"
            remove_event="kv_remove"
            label="Headers"
            key_placeholder="header"
            add_label="Add header"
            empty="No extra headers."
          />
          <.saved_secrets_hint rows={@h["headers"]} />
        </.row>
        <.row label="Bearer token" sub="Optional">
          <.text_field
            id="agent-http-auth-token"
            name="agent[h][auth_token]"
            value=""
            label="Bearer token"
            type="password"
            mono
            placeholder={if present(@h["auth_token"]), do: "Saved. Type to replace", else: "none"}
          />
          <.switch
            :if={present(@h["auth_token"])}
            id="agent-http-auth-token-clear"
            name="agent[h][auth_token_clear]"
            label="Remove token"
          >
            Remove token
          </.switch>
          <:hint>
            Sent as <code>Authorization: Bearer …</code>. Stored in this agent's config and its revisions.
          </:hint>
        </.row>
      </:block>
      <:block title="Payload and health" adv>
        <.row label="Payload template" sub="JSON object">
          <.text_field
            id="agent-http-payload-template"
            name="agent[h][payload_template]"
            value={@h["payload_template"]}
            label="Payload template"
            type="textarea"
            mono
            placeholder={~s({ "source": "cympho" })}
            {state(@errors, "h.payload_template")}
          />
          <:hint>Deep-merged over the issue payload.</:hint>
        </.row>
        <.row label="Health check URL" sub="Optional">
          <.text_field
            id="agent-http-health-endpoint"
            name="agent[h][health_endpoint]"
            value={@h["health_endpoint"]}
            label="Health check URL"
            mono
            placeholder="Same as URL"
            {state(@errors, "h.health_endpoint")}
          />
        </.row>
        <.row label="Health timeout">
          <.secs_stepper
            harness="http"
            field="health_timeout_sec"
            label="Health timeout"
            h={@h}
            errors={@errors}
          />
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp model_card(%{harness: "agrenting"} = assigns) do
    assigns = assign(assigns, :names, key_names("agrenting", assigns.h))

    ~H"""
    <.bezel
      id="agent-model"
      icon="i-store"
      title="Remote agent"
      sub="The marketplace agent this harness calls"
      index={0}
    >
      <:block title="Remote agent">
        <.row :if={@page == :hire} label="Hire">
          <.quiet warn>Hire Agrenting agents from the marketplace.</.quiet>
          <.text_link navigate="/agents/remote">Hire a remote agent</.text_link>
        </.row>
        <.row label="Remote agent ID">
          <.ro value={present(@h["agent_did"]) || "not set"}>
            <span>Set when you hire from the marketplace.</span>
            <.text_link :if={@page != :hire} navigate="/agents/remote">
              Hire a remote agent
            </.text_link>
          </.ro>
        </.row>
        <.row label="Default capability">
          <.ro value={present(@h["capability"]) || "not set"}>
            <span>Set by the remote hire.</span>
          </.ro>
        </.row>
        <.row label="Max price per run">
          <.ro value={present(@h["max_price"]) || "not set"}>
            <span>Set by the remote hire.</span>
          </.ro>
        </.row>
        <.row label="Delivery">
          <.seg
            id="agent-agrenting-delivery-mode"
            name="agent[h][delivery_mode]"
            value={@h["delivery_mode"]}
            label="Delivery mode"
            options={[{"output", "Output"}, {"push", "Push"}]}
          />
          <:hint>
            <%= if @h["delivery_mode"] == "push" do %>
              Push needs <code>AGRENTING_REPO_ACCESS_TOKEN</code>
              or <code>GITHUB_TOKEN</code>
              in the environment.
            <% else %>
              The result comes back as output.
            <% end %>
          </:hint>
        </.row>
        <.row label="Key">
          <.key_line names={@names} secret_keys={@secret_keys} />
        </.row>
      </:block>
      <:block title="Service" adv>
        <.row label="Base URL" sub="Optional">
          <.text_field
            id="agent-agrenting-base-url"
            name="agent[h][base_url]"
            value={@h["base_url"]}
            label="Base URL"
            mono
            placeholder="https://www.agrenting.com"
            {state(@errors, "h.base_url")}
          />
        </.row>
      </:block>
    </.bezel>
    """
  end

  ## Context and memory card

  defp memory_card(%{harness: "native"} = assigns) do
    window = window_int(assigns.h["context_window"])
    cap = cap_for(window)
    sum = min(assigns.native.summarize_at, cap)

    assigns =
      assign(assigns,
        window: window,
        cap: cap,
        sum: sum,
        marks: @window_marks,
        notebooks: @notebooks
      )

    ~H"""
    <.bezel
      id="agent-memory"
      icon="i-layers"
      title="Context and memory"
      sub="How much it keeps in mind, and between runs"
      index={1}
    >
      <:block>
        <.row label="Context window" sub="The model's own limit">
          <.text_field
            id="agent-native-context-window"
            name="agent[h][context_window]"
            value={@h["context_window"]}
            label="Context window in tokens"
            mono
            inputmode="numeric"
            suffix="tokens"
            {state(@errors, "h.context_window")}
          />
          <.marks
            for="agent-native-context-window"
            value={@window}
            marks={@marks}
            min={50_000}
            max={2_000_000}
            label="Context window"
          />
          <:hint>From your provider. Cympho never summarises above it.</:hint>
        </.row>
        <.row label="Summarise at" sub="Older messages become a summary past this point">
          <.slider
            id="agent-native-summarize-at"
            name="agent[native][summarize_at]"
            value={@sum}
            label="Summarise at"
            min={50_000}
            max={@cap}
            step={10_000}
            output={tok(@sum)}
          />
          <:hint>
            Up to <b>{tok(@sum)}</b>
            kept word for word, then older messages become a summary. It can go up to {tok(@cap)}{if @window,
              do: " with this window",
              else: ""}.
          </:hint>
        </.row>
        <.row label="Agent notebook" sub="Long-term notes it reads and updates" adv>
          <.seg
            id="agent-native-notebook"
            name="agent[native][notebook]"
            value={@native.notebook}
            label="Agent notebook"
            options={@notebooks}
          />
          <:hint>{notebook_note(@native.notebook)}</:hint>
        </.row>
        <.row label="Resume runs" adv>
          <.switch
            id="agent-native-resume"
            name="agent[native][resume]"
            checked={@native.resume}
            label="Resume runs"
          >
            The next run on the same issue continues the saved conversation. A comment wake starts fresh.
          </.switch>
        </.row>
        <.row label="Recent messages kept" sub="Company default" adv>
          <.ro value={to_string(@native_defaults.keep_recent_messages)}>
            <span>kept word for word when a conversation is summarised.</span>
            <.text_link navigate="/settings/adapters/native">
              Change in Settings › Adapters
            </.text_link>
          </.ro>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp memory_card(%{harness: "claude_code"} = assigns) do
    ~H"""
    <.bezel
      id="agent-memory"
      icon="i-layers"
      title="Context and memory"
      sub="Between runs"
      adv
      index={1}
    >
      <:block>
        <.row label="Resume session">
          <.switch
            id="agent-claude-code-resume"
            name="agent[h][resume]"
            checked={@h["resume"]}
            label="Resume session"
          >
            Adds <code>--resume</code>
            when the run is in the issue's own workspace. A comment wake starts fresh.
          </.switch>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp memory_card(%{harness: "openclaw"} = assigns) do
    ~H"""
    <.bezel
      id="agent-memory"
      icon="i-layers"
      title="Context and memory"
      sub="Extra context for each task"
      adv
      index={1}
    >
      <:block>
        <.row label="Task context" sub="Sent as task.context">
          <.kv_rows
            id="agent-openclaw-context"
            rows={hide_secret_values(@h["context"])}
            name="agent[h][context]"
            field="context"
            add_event="kv_add"
            remove_event="kv_remove"
            label="Task context"
            key_placeholder="key"
            add_label="Add entry"
            empty="No extra context."
          />
          <.saved_secrets_hint rows={@h["context"]} />
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp memory_card(%{harness: "openai_chat"} = assigns) do
    ~H"""
    <.bezel
      id="agent-memory"
      icon="i-layers"
      title="Context and memory"
      sub="What the model is told first"
      adv
      index={1}
    >
      <:block>
        <.row label="System prompt" sub="Optional">
          <.text_field
            id="agent-openai-chat-system-prompt"
            name="agent[h][system_prompt]"
            value={@h["system_prompt"]}
            label="System prompt"
            type="textarea"
            placeholder="Blank uses Cympho's runtime prompt"
          />
          <:hint>Replaces Cympho's built-in runtime prompt. Leave it blank unless you need it.</:hint>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp memory_card(assigns), do: ~H""

  ## Tools card

  defp tools_card(%{harness: "native"} = assigns) do
    assigns = assign(assigns, :tiles, native_tiles(assigns.h["provider"]))

    ~H"""
    <.bezel
      id="agent-tools"
      icon="i-tool"
      title="Tools"
      sub="What it can touch. Files and commands stay in the issue workspace"
      index={2}
    >
      <:block>
        <.row label="Tools" sub="Pick any, or none">
          <.tiles
            id="agent-native-tools"
            name="agent[native][tools]"
            options={@tiles}
            selected={@native.tools}
            label="Tools"
          />
          <:hint>Planning and Ask tasks are read-only: writes and commands are refused.</:hint>
        </.row>
        <.row label="Plan with a to-do list" adv>
          <.switch
            id="agent-native-todos"
            name="agent[native][todos]"
            checked={@native.todos}
            label="Plan with a to-do list"
          >
            Shown live on the issue.
          </.switch>
        </.row>
        <.row label="Built-in limits" sub="Fixed, not settings" adv>
          <dl class="su-fx">
            <dt>Files</dt>
            <dd>Reads stop at 2 MB · 200 search matches · 1,000 list entries</dd>
            <dt>Commands</dt>
            <dd>bash in the issue workspace · waits up to 300 s for a free slot</dd>
            <dt>Web</dt>
            <dd>Public HTTPS only, no redirects · 15 s · 1 MB · 20,000 characters by default</dd>
          </dl>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: "claude_code"} = assigns) do
    ~H"""
    <.bezel
      id="agent-tools"
      icon="i-tool"
      title="Tools and sandbox"
      sub="Fixed by Cympho for this CLI"
      index={2}
    >
      <:block>
        <.row label="Tools">
          <.quiet icon="i-tool">Tools come from the Claude Code CLI itself.</.quiet>
        </.row>
        <.row label="Permission flags" sub="Not configurable">
          <dl class="su-fx">
            <dt>Most tasks</dt>
            <dd><code>--dangerously-skip-permissions</code></dd>
            <dt>Plan and Ask</dt>
            <dd><code>--permission-mode plan</code></dd>
          </dl>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: "codex"} = assigns) do
    ~H"""
    <.bezel
      id="agent-tools"
      icon="i-tool"
      title="Tools and sandbox"
      sub="Always under bubblewrap; it never asks for approval"
      index={2}
    >
      <:block>
        <.row label="Sandbox" sub="Not configurable">
          <dl class="su-fx">
            <dt>Plan and Ask</dt>
            <dd>Read-only</dd>
            <dt>Verified issue checkout</dt>
            <dd>Writes the workspace, network on</dd>
            <dt>Anything else</dt>
            <dd>Restricted, network off</dd>
          </dl>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: "cursor"} = assigns) do
    ~H"""
    <.bezel
      id="agent-tools"
      icon="i-tool"
      title="Tools and sandbox"
      sub="How the CLI may act"
      index={2}
    >
      <:block>
        <.row label="Sandbox">
          <.quiet icon="i-shield">Plan and Ask tasks run in a read-only sandbox.</.quiet>
        </.row>
        <.row label="Mode" adv>
          <.seg
            id="agent-cursor-mode"
            name="agent[h][mode]"
            value={@h["mode"]}
            label="Mode"
            options={[{"", "Agent"}, {"ask", "Ask"}, {"plan", "Plan"}]}
          />
          <:hint>
            Ask and Plan add <code>--mode</code>
            (<code>agent</code> and <code>cursor-agent</code>
            only).
          </:hint>
        </.row>
        <.row label="Write without asking" adv>
          <.switch
            id="agent-cursor-force"
            name="agent[h][force]"
            checked={@h["force"]}
            label="Write without asking"
          >
            Adds <code>--force</code>, so print mode writes files without confirmation.
          </.switch>
        </.row>
        <.row label="Headless" adv>
          <.switch
            id="agent-cursor-headless"
            name="agent[h][headless]"
            checked={@h["headless"]}
            label="Headless"
          >
            Only for the legacy <code>cursor</code> command.
          </.switch>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: harness} = assigns) when harness in ["antigravity", "process"] do
    ~H"""
    <.bezel
      id="agent-tools"
      icon="i-tool"
      title="Tools and sandbox"
      sub="Tools come from the CLI"
      index={2}
    >
      <:block>
        <.row label="Sandbox">
          <.quiet icon="i-shield">Plan and Ask tasks run in a read-only sandbox.</.quiet>
        </.row>
        <.row label="Working directory" sub="Optional" adv>
          <.text_field
            id={fid(@harness, "cwd")}
            name="agent[h][cwd]"
            value={@h["cwd"]}
            label="Working directory"
            mono
            placeholder="issue workspace"
            {state(@errors, "h.cwd", present(@h["cwd"]) && "On Linux any working directory makes the run refuse: agents run only in the issue checkout there.")}
          />
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: "openai_chat"} = assigns) do
    ~H"""
    <.bezel id="agent-tools" icon="i-tool" title="Tools" sub="What a chat endpoint can do" index={2}>
      <:block>
        <.row label="Capability">
          <.quiet>
            Chat adapters can emit Cympho actions, but cannot edit files, run tests, create branches or open real PRs without a repo-capable runtime.
          </.quiet>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(%{harness: "openclaw"} = assigns) do
    ~H"""
    <.bezel id="agent-tools" icon="i-tool" title="Tools" sub="Run at the gateway" index={2}>
      <:block>
        <.row label="Tools">
          <.quiet icon="i-hub">
            Tools run at the gateway, under the runtime and harness id above.
          </.quiet>
        </.row>
      </:block>
    </.bezel>
    """
  end

  defp tools_card(assigns), do: ~H""

  ## Run limits card (Advanced)

  defp limits_card(assigns) do
    jobs = assigns.draft["jobs"] || 3
    adapter = HarnessSetup.readiness_input(assigns.draft).adapter

    assigns =
      assign(assigns,
        jobs: jobs,
        timeouts: limit_fields(assigns.harness),
        capacity:
          RuntimeCapacity.agent(%{adapter: adapter, max_concurrent_jobs: jobs}, assigns.running)
      )

    ~H"""
    <.bezel
      id="agent-run-limits"
      icon="i-gauge"
      title="Run limits"
      sub="How long and how wide it runs"
      adv
      index={3}
    >
      <:block>
        <.row :for={{field, label} <- @timeouts} label={label}>
          <.secs_stepper harness={@harness} field={field} label={label} h={@h} errors={@errors} />
          <:hint :if={stored_timeout(@h, field)}>Stored as {stored_timeout(@h, field)} ms.</:hint>
        </.row>
        <.row :if={@harness == "native"} label="Steps per run" sub="Main-agent model calls">
          <.stepper
            id="agent-native-max-steps"
            name="agent[native][max_steps]"
            value={@native.max_steps}
            label="Steps per run"
            min={20}
            max={500}
            step={10}
            unit="calls"
          />
          <:hint>Helpers and summaries are billed but not counted.</:hint>
        </.row>
        <.row :if={@harness == "native"} label="Helpers at once" sub="Sub-agents on the same model">
          <.stepper
            id="agent-native-helpers"
            name="agent[native][helpers]"
            value={@native.helpers}
            label="Helpers at once"
            min={0}
            max={8}
          />
          <:hint>0 removes the helper tool.</:hint>
        </.row>
        <.row label="Max concurrent jobs" sub="Runs at the same time">
          <.slider
            id="agent-max-concurrent-jobs"
            name="agent[max_concurrent_jobs]"
            value={@jobs}
            label="Max concurrent jobs"
            min={1}
            max={max(10, @jobs)}
            output={plural(@jobs, "slot")}
            ticks={for n <- 1..10, do: {n, to_string(n)}}
          />
          <:hint><b>{@capacity.label}</b> · {@capacity.slot_label}. {@capacity.hint}</:hint>
        </.row>
      </:block>
      <:block :if={@harness == "native"} title="Company defaults for every Native agent">
        <dl class="su-fx">
          <dt>Whole run</dt>
          <dd>{number(@native_defaults.timeout_sec)} s</dd>
          <dt>One command</dt>
          <dd>{number(@native_defaults.command_timeout_sec)} s</dd>
          <dt>Command output kept</dt>
          <dd>{number(@native_defaults.command_output_chars)} characters</dd>
          <dt>Provider retries</dt>
          <dd>{@native_defaults.provider_retries}</dd>
          <dt>Idle agent released after</dt>
          <dd>{number(@native_defaults.idle_release_sec)} s</dd>
          <dt>Debug log</dt>
          <dd>{if @native_defaults.debug_log, do: "on", else: "off"}</dd>
        </dl>
        <p class="su-hint">
          Set for the whole company in
          <.text_link navigate="/settings/adapters/native">
            Settings › Adapters › Native agent
          </.text_link>
        </p>
      </:block>
    </.bezel>
    """
  end

  defp secs_stepper(assigns) do
    {min, max, step} = Map.get(@secs_bounds, {assigns.harness, assigns.field}, {1, 3600, 1})

    assigns =
      assign(assigns,
        min: min,
        max: max,
        step: step,
        id: fid(assigns.harness, assigns.field),
        state: state(assigns.errors, "h.#{assigns.field}")
      )

    ~H"""
    <.stepper
      id={@id}
      name={"agent[h][#{@field}]"}
      value={@h[@field]}
      label={@label}
      min={@min}
      max={@max}
      step={@step}
      unit="s"
      {@state}
    />
    """
  end

  ## Backup runtime card (Advanced)

  defp backup_card(assigns) do
    assigns =
      assigns
      |> assign(backup_view(assigns.draft))
      |> assign(harnesses: @backup_harnesses, providers: @native_providers)

    ~H"""
    <.bezel
      id="agent-backup"
      icon="i-refresh"
      title="Backup runtime"
      sub="Runs only when the main runtime cannot"
      adv
      index={4}
    >
      <:block>
        <.row label="Backup runtime">
          <.switch
            id="agent-backup-on"
            name="agent[backup][on]"
            checked={@backup != nil}
            label="Use a backup runtime"
          >
            Used only when the main runtime hits a provider limit (429, quota) or the provider is down (500, 502, 503, 504, 529). Flat rate does not cover it.
          </.switch>
          <:hint :if={@legacy != []}>
            This agent has a legacy fallback list: <code>{Enum.join(@legacy, ", ")}</code>. Turning on a backup replaces it.
          </:hint>
        </.row>
        <%= if @backup do %>
          <.row label="Harness">
            <.chips
              id="agent-backup-adapter"
              name="agent[backup][adapter]"
              value={@adapter}
              label="Backup harness"
              options={@harnesses}
            />
            <.field_error message={@errors["backup.adapter"] || @errors["backup"]} />
          </.row>
          <.row label="Model" sub="Exactly as the provider names it">
            <.text_field
              id="agent-backup-model"
              name="agent[backup][model]"
              value={@backup["model"]}
              label="Backup model"
              mono
              placeholder="model id"
              {state(@errors, "backup.model")}
            />
          </.row>
          <.row :if={@adapter == "native"} label="Provider" sub="Who serves the model">
            <.pick
              id="agent-backup-provider"
              name="agent[backup][provider]"
              value={@backup["provider"]}
              label="Backup provider"
              options={@providers}
            />
            <.field_error message={@errors["backup.provider"]} />
          </.row>
          <.row :if={@endpoint} label={elem(@endpoint, 0)} sub={elem(@endpoint, 1)}>
            <.text_field
              id="agent-backup-endpoint"
              name="agent[backup][endpoint]"
              value={@backup["endpoint"]}
              label={"Backup #{String.downcase(elem(@endpoint, 0))}"}
              mono
              placeholder={elem(@endpoint, 2)}
              {state(@errors, "backup.endpoint")}
            />
          </.row>
          <.row :if={@adapter == "claude_code"} label="Command" sub="Optional">
            <.text_field
              id="agent-backup-command"
              name="agent[backup][command]"
              value={@backup["command"]}
              label="Backup command"
              mono
              placeholder="claude"
              {state(@errors, "backup.command")}
            />
          </.row>
          <.row :if={@own_rates} label="Price per 1M tokens" sub="Optional, USD">
            <p class="su-hint">Rates for <code>{@model}</code>.</p>
            <.rate_fields
              id="agent-backup-rate"
              name="agent[backup][rates]"
              rates={@backup["rates"] || %{}}
              error={@errors["backup.rates"]}
            />
          </.row>
          <.row :if={@shared} label="Price per 1M tokens">
            <.quiet>Uses the rates for <code>{@model}</code> above.</.quiet>
          </.row>
        <% end %>
      </:block>
    </.bezel>
    """
  end

  # What the backup card shows. Rates are keyed by model only (3.5): a backup
  # on the main model shares the main rate fields, so it gets the quiet line.
  defp backup_view(draft) do
    backup = draft["backup"]
    adapter = backup && backup["adapter"]
    model = backup && present(backup["model"])
    tokens? = adapter in ["codex", "native", "openai_chat"] and not is_nil(model)

    shared? =
      tokens? and model == HarnessSetup.model(draft) and
        HarnessSetup.usage_reporting(draft) == :tokens

    %{
      backup: backup,
      adapter: adapter,
      model: model,
      shared: shared?,
      own_rates: tokens? and not shared?,
      endpoint: backup_endpoint(backup)
    }
  end

  defp backup_endpoint(%{"adapter" => "openai_chat"}),
    do: {"Endpoint", "Public URL, required", "https://api.example.com/v1"}

  defp backup_endpoint(%{"adapter" => "native", "provider" => "openai_compatible"}),
    do: {"Endpoint", "HTTPS, required", "https://api.example.com/v1/chat/completions"}

  defp backup_endpoint(%{"adapter" => "codex"}),
    do: {"Base URL", "Optional, HTTPS", "https://api.openai.com/v1"}

  defp backup_endpoint(%{"adapter" => "claude_code"}),
    do: {"Base URL", "Optional", "Anthropic default"}

  defp backup_endpoint(_backup), do: nil

  ## Billing card

  defp billing_card(assigns) do
    draft = assigns.draft
    rates = draft["rates"] || %{}

    assigns =
      assign(assigns,
        usage: HarnessSetup.usage_reporting(draft),
        model: HarnessSetup.model(draft),
        flat: draft["billing_mode"] == "flat_rate",
        rates: rates,
        estimate: estimate(rates),
        title: harness_title(assigns.harness)
      )

    ~H"""
    <.bezel
      id="agent-billing"
      icon="i-coin"
      title="Billing"
      sub="How its tokens are counted in Spending"
      index={5}
    >
      <:block>
        <.row label="Billing mode">
          <.seg
            id="agent-billing-mode"
            name="agent[billing_mode]"
            value={@draft["billing_mode"]}
            label="Billing mode"
            options={[{"metered", "Metered"}, {"flat_rate", "Flat rate"}]}
          />
          <:hint :if={@flat}>
            Flat rate counts this runtime's tokens at zero cost. It does not cover a backup runtime.
          </:hint>
          <:hint :if={!@flat and @usage == :tokens}>Tokens are priced with the rates below.</:hint>
        </.row>
        <%= cond do %>
          <% @usage == :tokens and @model -> %>
            <.row label="Price per 1M tokens" sub="Optional, USD">
              <p class="su-hint">
                Rates for <code>{@model}</code>. Leave them empty and its cost shows as Unknown.
              </p>
              <.rate_fields
                id="agent-billing"
                name="agent[pricing]"
                rates={@rates}
                error={@errors["rates"]}
              />
              <p :if={@flat} class="su-hint">Counts as $0.00 in Spending.</p>
              <p :if={!@flat and @estimate} class="su-hint">
                A run with 1M input and 100k output tokens costs about <b>${@estimate}</b>.
              </p>
              <p :if={!@flat and !@estimate} class="su-hint">
                Cost shows as <b>Unknown</b> until both rates are set.
              </p>
              <.quiet :if={!@flat and !@estimate} warn icon="i-alert">
                {@title} reports tokens only. A spending limit in USD that blocks runs refuses this agent's runs until rates are set or billing is Flat rate.
              </.quiet>
            </.row>
          <% @usage == :tokens -> %>
            <.row label="Price per 1M tokens">
              <.quiet>
                <b>Set a model first.</b> Rates belong to a model, and this harness has none set.
              </.quiet>
            </.row>
          <% @usage == :cost -> %>
            <.row label="Cost">
              <.quiet>{@title} reports its cost itself.</.quiet>
            </.row>
          <% true -> %>
            <.row label="Cost">
              <.quiet>This harness reports no usage. Only Flat rate makes it priceable.</.quiet>
            </.row>
        <% end %>
      </:block>
    </.bezel>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :rates, :map, required: true
  attr :error, :string, default: nil

  defp rate_fields(assigns) do
    assigns = assign(assigns, :fields, @rate_fields)

    ~H"""
    <div class="su-rate">
      <label :for={{key, label} <- @fields}>
        {label}
        <.text_field
          id={"#{@id}-#{key}"}
          name={"#{@name}[#{key}]"}
          value={@rates[key]}
          label={"#{label}, USD per 1M tokens"}
          mono
          inputmode="decimal"
          prefix="$"
          suffix="/ 1M"
          placeholder="—"
          status={@error && :err}
        />
      </label>
    </div>
    <p :if={@error} class="su-vm is-err" id={"#{@id}-rates-m"}>{@error}</p>
    """
  end

  ## ── Setup-only cards ──────────────────────────────────────────

  attr :draft, :map, required: true
  attr :rows, :list, default: nil, doc: "env rows `%{key, value}`; nil lists the draft's env"
  attr :secret_keys, :list, default: []
  attr :native_keys, :list, default: nil, doc: "as given to harness_cards"
  attr :errors, :map, default: %{}

  @doc """
  Environment and keys (Adv, `#agent-env-vars`): the key lookup order, then
  env rows on the existing `add_env_row`/`remove_env_row` events. Claude
  Code shows its ANTHROPIC_MODEL and ANTHROPIC_BASE_URL as locked rows.
  """
  def env_card(assigns) do
    draft = assigns.draft
    harness = draft["harness"]
    h = (harness && get_in(draft, ["h", harness])) || %{}

    rows =
      assigns.rows ||
        (draft["env"] || %{}) |> Enum.sort() |> Enum.map(fn {k, v} -> %{key: k, value: v} end)

    names = key_names(harness, h)

    assigns =
      assign(assigns,
        harness: harness,
        names: names,
        found: found_key(draft, h, names, key_pool(harness, assigns)),
        env_rows: hide_secret_values(rows),
        env_saved: rows,
        locked: locked_rows(harness, h),
        secrets: length(assigns.secret_keys)
      )

    ~H"""
    <.bezel
      id="agent-env-vars"
      icon="i-env"
      title="Environment and keys"
      sub="Keys from Secrets, plus extra variables"
      adv
      index={6}
    >
      <:block>
        <.row
          :if={@names != []}
          label="Key lookup"
          sub={if @harness == "native", do: "Company Secrets only", else: "First one found wins"}
        >
          <div class="su-chips">
            <.key_chip
              :for={name <- @names}
              status={if name == @found, do: :ok, else: :none}
              key={name}
            >
              {if name == @found, do: "in Secrets", else: "not in Secrets"}
            </.key_chip>
          </div>
        </.row>
        <.row label="Environment variables" sub="Passed to the harness when it runs">
          <p class="su-hint">
            {plural(@secrets, "encrypted secret")} available to this agent. A secret with the same name wins.
          </p>
          <.kv_rows
            id="agent-env-rows"
            rows={@env_rows}
            keys_name="env_keys"
            values_name="env_values"
            add_event="add_env_row"
            remove_event="remove_env_row"
            label="Environment variables"
            add_label="Add variable"
            empty="No variables. Most agents need none."
            locked={@locked}
            status={@errors["env"] && :err}
            message={@errors["env"]}
          />
          <.saved_secrets_hint rows={@env_saved} />
          <.env_note harness={@harness} />
        </.row>
      </:block>
    </.bezel>
    """
  end

  # Stored values of secret-like names (HarnessSetup.secret_name?/1) never
  # reach the page: they render empty, and a blank one keeps the stored value.
  defp hide_secret_values(rows) when is_list(rows) do
    Enum.map(rows, fn
      [k, v] -> [k, if(HarnessSetup.secret_name?(k), do: "", else: v)]
      {k, v} -> {k, if(HarnessSetup.secret_name?(k), do: "", else: v)}
      %{key: k} = row -> if(HarnessSetup.secret_name?(k), do: %{row | value: ""}, else: row)
    end)
  end

  defp hide_secret_values(_rows), do: []

  attr :rows, :any, required: true

  defp saved_secrets_hint(assigns) do
    assigns =
      assign(assigns,
        hidden?:
          Enum.any?(List.wrap(assigns.rows), fn
            [k, v] -> HarnessSetup.secret_name?(k) and present(v)
            {k, v} -> HarnessSetup.secret_name?(k) and present(v)
            %{key: k, value: v} -> HarnessSetup.secret_name?(k) and present(v)
          end)
      )

    ~H"""
    <p :if={@hidden?} class="su-hint">
      Saved. Type to replace: secret values show empty, and a blank one keeps the saved value.
    </p>
    """
  end

  defp env_note(%{harness: "native"} = assigns) do
    ~H"""
    <.quiet icon="i-key">
      The model key comes only from company Secrets, never from these rows or agent secrets.
    </.quiet>
    """
  end

  defp env_note(%{harness: "codex"} = assigns) do
    ~H"""
    <.quiet warn icon="i-alert">
      Its sandbox gets a fixed environment, so these rows do not reach the Codex CLI.
    </.quiet>
    """
  end

  defp env_note(%{harness: "claude_code"} = assigns) do
    ~H"""
    <p class="su-hint">
      <code>ANTHROPIC_MODEL</code>
      and <code>ANTHROPIC_BASE_URL</code>
      come from the Model card; a row with either name is refused.
    </p>
    """
  end

  defp env_note(%{harness: harness} = assigns) when harness in ["antigravity", "process"] do
    ~H"""
    <p class="su-hint">
      Cympho also sets <code>ISSUE_PAYLOAD</code>, <code>ISSUE_ID</code>
      and <code>AGENT_ID</code>. From the host only <code>HOME</code>, <code>PATH</code>,
      <code>USER</code>
      and <code>LOGNAME</code>
      pass.
    </p>
    """
  end

  defp env_note(assigns), do: ~H""

  attr :permissions, :map, required: true, doc: "string keys, as show.ex assigns them"

  @doc """
  Permissions (Adv): three switches posting `permissions[...]` (hidden
  `false`, checkbox `true`), and the note on what is checked today.
  """
  def permissions_card(assigns) do
    ~H"""
    <.bezel
      id="agent-permissions"
      icon="i-shield"
      title="Permissions"
      sub="What it may do to other agents and their work"
      adv
      index={7}
    >
      <:block>
        <.row label="Create new agents">
          <.switch
            id="agent-perm-can-create-agents"
            name="permissions[can_create_agents]"
            checked={!!@permissions["can_create_agents"]}
            label="Can create new agents"
          >
            Lets this agent hire or spawn other agents.
          </.switch>
        </.row>
        <.row label="Assign tasks">
          <.switch
            id="agent-perm-can-assign-tasks"
            name="permissions[can_assign_tasks]"
            checked={!!@permissions["can_assign_tasks"]}
            label="Can assign tasks"
          >
            Lets it hand tasks to other agents.
          </.switch>
        </.row>
        <.row label="Approve work">
          <.switch
            id="agent-perm-can-approve"
            name="permissions[can_approve]"
            checked={!!@permissions["can_approve"]}
            label="Can approve work"
          >
            Approve, or ask for changes on, reviewed work.
          </.switch>
        </.row>
      </:block>
      <:block>
        <.quiet>
          Only <b>Assign tasks</b>
          is checked when this agent acts. The other two are stored but not enforced today.
        </.quiet>
      </:block>
    </.bezel>
    """
  end

  attr :form, :any, required: true, doc: "the agent form (name, title, role, parent_id)"
  attr :reports_to, :list, required: true, doc: "[{label, id}], \"\" = No manager"
  attr :saved_role, :any, default: nil, doc: "the saved role; a change shows the board note"

  @doc "Identity (Setup): name, title, role chips and reports-to chips."
  def identity_card(assigns) do
    role = assigns.form[:role].value

    assigns =
      assign(assigns,
        role: role,
        role_changed:
          assigns.saved_role != nil and to_string(role) != to_string(assigns.saved_role)
      )

    ~H"""
    <.bezel
      id="agent-identity"
      icon="i-id"
      title="Identity"
      sub="Who this agent is on the team"
      index={8}
    >
      <:block>
        <.row label="Name">
          <.text_field
            id="agent-name"
            name="agent[name]"
            value={@form[:name].value}
            label="Name"
            {form_state(@form[:name])}
          />
        </.row>
        <.row label="Title" sub="Optional">
          <.text_field
            id="agent-title"
            name="agent[title]"
            value={@form[:title].value}
            label="Title"
            placeholder="e.g. Software Engineer"
            {form_state(@form[:title])}
          />
        </.row>
        <.row label="Role">
          <.role_chips value={@role} />
        </.row>
        <.row label="Reports to">
          <.reports_to_chips value={@form[:parent_id].value} options={@reports_to} />
        </.row>
        <.quiet :if={@role_changed} warn icon="i-alert">
          If your company needs the board for promotions, saving asks the board first, and nothing in this save applies until it is approved.
        </.quiet>
      </:block>
    </.bezel>
    """
  end

  attr :name, :string, default: "agent[role]"
  attr :id, :string, default: "agent-role"
  attr :value, :any, default: nil

  @doc "Role chips (Setup identity and Hire's Who band)."
  def role_chips(assigns) do
    assigns =
      assign(
        assigns,
        :options,
        Enum.map(Agent.role_options(), &{to_string(&1), Agent.role_label(&1)})
      )

    ~H"""
    <.chips id={@id} name={@name} value={@value} label="Role" options={@options} />
    """
  end

  attr :name, :string, default: "agent[parent_id]"
  attr :id, :string, default: "agent-parent-id"
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "[{label, id}] as the LiveViews build them"

  @doc """
  Reports-to chips with initials avatars; the `""` option reads No manager.
  A chip shows the name only ("Jun · Engineer" → "Jun"), so its avatar reads JU.
  """
  def reports_to_chips(assigns) do
    options =
      Enum.map(assigns.options, fn
        {_label, id} when id in [nil, ""] -> {"", "No manager"}
        {label, id} -> {id, label |> String.split(" · ") |> hd()}
      end)

    assigns = assign(assigns, :people, options)

    ~H"""
    <.chips id={@id} name={@name} value={@value || ""} label="Reports to" options={@people} people />
    """
  end

  attr :draft, :map, required: true
  attr :budget_id, :string, default: nil

  @doc "Instructions and more (Setup): link cards to the pages that hold the rest."
  def links_card(assigns) do
    assigns = assign(assigns, :native, assigns.draft["harness"] == "native")

    ~H"""
    <.bezel
      id="agent-links"
      icon="i-ext"
      title="Instructions and more"
      sub="Set on other pages and shared by every harness"
      index={9}
    >
      <div class="su-lks">
        <button type="button" class="su-lk" phx-click="set_tab" phx-value-tab="instructions">
          <span class="su-gly"><.r3_icon name="i-doc" class="ico" /></span>
          <span>
            <b>Instructions</b>
            <span>
              The role sets the working defaults. <code>AGENTS.md</code> holds what your company adds.
            </span>
            <em>Open Instructions</em>
          </span>
        </button>
        <button type="button" class="su-lk" phx-click="set_tab" phx-value-tab="skills">
          <span class="su-gly"><.r3_icon name="i-star" class="ico" /></span>
          <span><b>Skills</b><span>Reusable know-how it loads</span><em>Open Skills</em></span>
        </button>
        <.link
          class="su-lk"
          navigate={if @budget_id, do: "/budgets/#{@budget_id}", else: "/budgets"}
        >
          <span class="su-gly"><.r3_icon name="i-coin" class="ico" /></span>
          <span>
            <b>Spending limit</b><span>A monthly limit for this agent</span><em>Spending</em>
          </span>
        </.link>
        <.link class="su-lk" navigate="/settings/policies">
          <span class="su-gly"><.r3_icon name="i-shield" class="ico" /></span>
          <span>
            <b>Approval rules</b><span>What needs a yes first</span><em>Settings › Policies</em>
          </span>
        </.link>
        <.link class="su-lk" navigate="/settings/secrets">
          <span class="su-gly"><.r3_icon name="i-key" class="ico" /></span>
          <span>
            <b>API keys</b><span>Provider keys for the company</span><em>Settings › Secrets</em>
          </span>
        </.link>
        <.link :if={@native} class="su-lk" navigate="/settings/adapters/native">
          <span class="su-gly"><.r3_icon name="i-gauge" class="ico" /></span>
          <span>
            <b>Native agent defaults</b><span>Time limits, retries, output size</span><em>Settings › Adapters</em>
          </span>
        </.link>
      </div>
    </.bezel>
    """
  end

  attr :draft, :map, required: true
  attr :page, :atom, default: :setup, values: [:setup, :hire]
  attr :secret_keys, :list, default: [], doc: "as given to env_card (its key lookup row)"

  attr :extra_cards, :list,
    default: [],
    doc: "titles of other Advanced cards (Instruction Studio)"

  @doc """
  "The rest lives in Advanced" (Simple only): counts the Advanced rows the
  selected harness's cards hold (`advanced_rows/2`) and a button that turns
  Advanced on (`data-ui-mode-option`, handled by app.js).
  """
  def advanced_more(assigns) do
    {cards, inline} = advanced_rows(assigns.draft, assigns.page)
    titles = Enum.map(cards, &elem(&1, 0)) ++ assigns.extra_cards
    total = Enum.sum(Enum.map(cards, &elem(&1, 1))) + inline
    assigns = assign(assigns, titles: titles, total: total, inline: inline)

    ~H"""
    <section class="su-bz ui-simple-only" aria-labelledby="agent-adv-more-h">
      <div class="su-am">
        <div>
          <h3 id="agent-adv-more-h">The rest lives in Advanced</h3>
          <p>
            Advanced adds <b>{plural(@total, "more setting")}</b>{if @titles != [],
              do: ": " <> Enum.join(@titles, ", "),
              else: ""}{if @inline > 0,
              do: ", and #{plural(@inline, "more row")} in the cards above",
              else: ""}. Simple keeps the defaults you see.
          </p>
        </div>
        <.pill data-ui-mode-option="advanced">
          Show Advanced<.r3_icon name="i-arrow-right" class="ico s14" />
        </.pill>
      </div>
    </section>
    """
  end

  @doc """
  The Advanced rows of the selected harness's cards: `{[{adv card title,
  rows}], rows in Advanced blocks or rows of the other cards}`. It mirrors the
  markup above; a test renders every harness and compares.
  """
  @spec advanced_rows(map(), :setup | :hire) ::
          {[{String.t(), non_neg_integer()}], non_neg_integer()}
  def advanced_rows(%{"harness" => nil}, :setup),
    do: {[{"Environment and keys", 1}, {"Permissions", 3}], 0}

  def advanced_rows(%{"harness" => nil}, _page), do: {[], 0}

  def advanced_rows(%{"harness" => harness} = draft, page) do
    h = get_in(draft, ["h", harness]) || %{}

    inline =
      case harness do
        "native" -> 3 + 2
        "claude_code" -> 2
        "codex" -> 1
        "antigravity" -> 3 + 1
        "cursor" -> 1 + 3
        "openai_chat" -> 2
        "process" -> 5 + 1
        "http" -> 3
        "agrenting" -> 1
        _ -> 0
      end

    memory =
      if harness in ["claude_code", "openclaw", "openai_chat"],
        do: [{"Context and memory", 1}],
        else: []

    limits = length(limit_fields(harness)) + if(harness == "native", do: 2, else: 0) + 1

    setup =
      if page == :setup,
        do: [{"Environment and keys", env_rows(harness, h)}, {"Permissions", 3}],
        else: []

    {memory ++ [{"Run limits", limits}, {"Backup runtime", backup_rows(draft)}] ++ setup, inline}
  end

  defp env_rows(harness, h), do: if(key_names(harness, h) == [], do: 1, else: 2)

  defp backup_rows(draft) do
    case backup_view(draft) do
      %{backup: nil} ->
        1

      view ->
        # switch, harness and model, then the rows the card shows for this backup
        Enum.count(
          [
            view.adapter == "native",
            view.endpoint != nil,
            view.adapter == "claude_code",
            view.own_rates or view.shared
          ],
          & &1
        ) + 3
    end
  end

  ## ── Ink blocks ────────────────────────────────────────────────

  attr :draft, :map, required: true

  attr :status, :any,
    default: nil,
    doc: "{:ok | :warn | :err, word}, e.g. {:warn, \"Needs a key\"}"

  attr :secret_keys, :list, default: []
  attr :native_keys, :list, default: nil, doc: "as given to harness_cards"

  @doc "The ink's top: status pill, the model line and a summary list (`.su-ikv`)."
  def ink_summary(assigns) do
    assigns =
      assign(assigns,
        model_line: model_line(assigns.draft),
        rows: summary_rows(assigns.draft, key_pool(assigns.draft["harness"], assigns))
      )

    ~H"""
    <div>
      <p :if={@status} class="ink-note">
        <span class={["su-stt", stt_class(elem(@status, 0))]}>{elem(@status, 1)}</span>
      </p>
      <p class="ink-note">{@model_line}</p>
    </div>
    <dl :if={@rows != []} class="su-ikv">
      <%= for {label, value, state} <- @rows do %>
        <dt>{label}</dt>
        <dd><span class={state}>{value}</span></dd>
      <% end %>
    </dl>
    """
  end

  attr :draft, :map, required: true

  @doc "Memory per running agent: the selected harness's figure, its basis and the bars."
  def ink_memory(assigns) do
    assigns =
      assign(assigns,
        mem: HarnessSetup.memory(assigns.draft),
        helpers: (assigns.draft["native"] || Options.defaults()).helpers
      )

    ~H"""
    <section :if={@mem} class="su-mem" aria-labelledby="agent-ink-mem-h">
      <h4 id="agent-ink-mem-h"><span>Memory</span> <span>per running agent</span></h4>
      <div class="su-big">
        <%= case figure(@mem.mb || @mem.note) do %>
          <% {number, unit} -> %>
            <b>{number}</b> <small>{unit}</small>
          <% text -> %>
            <small>{text}</small>
        <% end %>
      </div>
      <%= if @draft["harness"] == "native" do %>
        <p>
          With {plural(@helpers, "helper")} this agent may use about {2 * (1 + @helpers)} MB (estimate). Commands it runs (tests, builds) use memory as usual.
        </p>
      <% else %>
        <p :if={@mem.mb && @mem.note}>{@mem.note}</p>
      <% end %>
      <p :if={@mem.basis}>{@mem.basis}</p>
      <ul class="su-bars">
        <li :for={bar <- @mem.bars} class={bar.me && "is-on"} style={"--w:#{bar.w}"}>
          <span>{bar.label}</span><i aria-hidden="true"></i><b>{bar.text}</b>
        </li>
      </ul>
    </section>
    """
  end

  attr :changes, :list,
    required: true,
    doc: "[%{label, from, to}]: HarnessSetup.changes/2 and more"

  attr :notes, :list, default: [], doc: "what the save also does (\"Its next run starts on …\")"

  @doc "Unsaved changes: one line per change, or \"Everything is saved.\""
  def ink_diff(assigns) do
    ~H"""
    <section class="su-diff" aria-label="Unsaved changes">
      <%= if @changes == [] do %>
        <p>Everything is saved.</p>
      <% else %>
        <h4><span>Unsaved changes</span> <span>{length(@changes)}</span></h4>
        <ul>
          <li :for={c <- @changes}>
            <span>{c.label}</span>
            <em><s>{c.from}</s> → <b>{c.to}</b></em>
          </li>
        </ul>
        <p :for={note <- @notes}>{note}</p>
      <% end %>
    </section>
    """
  end

  attr :items, :list, required: true, doc: "adapter readiness items: %{status, label, detail}"
  attr :test, :boolean, default: true, doc: "show the Test adapter button"
  slot :inner_block, doc: "the test result"

  @doc "Readiness (Adv): the readiness items and Test adapter (`test_adapter`)."
  def ink_ready(assigns) do
    ~H"""
    <section class="su-ready ui-advanced-only" aria-labelledby="agent-ink-ready-h">
      <h4>
        <span id="agent-ink-ready-h">Readiness</span>
        <button :if={@test} type="button" class="pd" phx-click="test_adapter">
          <.r3_icon name="i-flask" class="ico s14" />Test adapter
        </button>
      </h4>
      <ul>
        <li :for={item <- @items} class={ready_class(item.status)}>
          <.r3_icon name={ready_icon(item.status)} class="ico s14" />
          <span>
            <b>{item.label}</b>{item.detail}
            <a :if={item[:target_id]} href={"##{item.target_id}"}>{item[:target_label] || "Open"}</a>
            <.link :if={!item[:target_id] && item[:target_path]} navigate={item.target_path}>
              {item[:target_label] || "Open"}
            </.link>
          </span>
        </li>
      </ul>
      {render_slot(@inner_block)}
    </section>
    """
  end

  ## ── Shared pieces ─────────────────────────────────────────────

  attr :names, :list, required: true
  attr :secret_keys, :list, required: true
  attr :optional, :boolean, default: false

  defp key_line(assigns) do
    assigns = assign(assigns, :found, Enum.find(assigns.names, &(&1 in assigns.secret_keys)))

    ~H"""
    <%= cond do %>
      <% @names == [] -> %>
      <% @found -> %>
        <.key_chip status={:ok} key={@found}>in Secrets</.key_chip>
      <% @optional -> %>
        <.key_chip status={:none} key={hd(@names)}>optional bearer token in Secrets</.key_chip>
      <% true -> %>
        <.key_chip status={:miss} key={hd(@names)}>missing</.key_chip>
        <.text_link navigate="/settings/secrets">Add {hd(@names)} in Settings › Secrets</.text_link>
    <% end %>
    """
  end

  # R7, R9, R10: which company secret Native, Claude Code, Codex and OpenAI
  # Chat send, as chips: Default (the automatic lookup), the saved key names,
  # the pending new name, then "+ New key". A pending key adds its name and a
  # password field that always renders empty: the value never comes back.
  defp api_key_row(assigns) do
    h = assigns.h
    expected = HarnessSetup.default_key_names(assigns.harness, h)
    # Native reads company keys only; the others also count the draft's env rows.
    pool = if assigns.harness == "native", do: assigns.key_pool, else: assigns.secret_keys
    found = Enum.find(expected, &(&1 in pool))
    picked = present(h["api_key_secret"])
    pending = assigns.new_key && assigns.new_key.name
    name_error = assigns.errors["h.api_key_secret"] || (assigns.new_key && assigns.new_key.error)
    # A refused pending name (taken or badly formed) gets no "(new)" chip: "+ New
    # key" stays checked, and a saved key of that name stays a chip that picks it.
    new_chip = if name_error, do: nil, else: pending

    default =
      cond do
        found -> "#{found} (default)"
        assigns.harness == "claude_code" -> "CLI login or wrapper (default)"
        true -> "#{List.first(expected, "No key")} (missing)"
      end

    saved =
      assigns.key_pool
      |> Enum.filter(&HarnessSetup.key_choice?/1)
      |> Enum.concat(List.wrap(picked))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in [new_chip, "+new"] or (&1 == found and &1 != picked)))
      |> Enum.reject(&(&1 == pending and &1 not in assigns.key_pool))
      |> Enum.sort()
      |> Enum.map(&{&1, if(&1 in assigns.key_pool, do: &1, else: "#{&1} (missing)")})

    assigns =
      assign(assigns,
        options:
          [{"", default}] ++
            saved ++
            if(new_chip, do: [{new_chip, "#{new_chip} (new)"}], else: []) ++
            [{"+new", "+ New key"}],
        checked: if(pending && !new_chip, do: "+new", else: h["api_key_secret"] || ""),
        name_state: if(name_error, do: %{status: :err, message: name_error}, else: %{})
      )

    ~H"""
    <.row label="API key" sub="Which company secret it sends">
      <.chips
        id={fid(@harness, "api_key_secret")}
        name="agent[h][api_key_secret]"
        value={@checked}
        label="API key"
        options={@options}
        mono
      />
      <%= if @new_key do %>
        <.text_field
          id="agent-new-api-key-name"
          name="agent[new_api_key][name]"
          value={@new_key.name}
          label="New key name"
          prefix="Name"
          mono
          placeholder="e.g. LLMOTIONS_API_KEY_2"
          {@name_state}
        />
        <.text_field
          id="agent-new-api-key-value"
          name="agent[new_api_key][value]"
          value=""
          type="password"
          label="Key"
          prefix="Key"
          mono
          placeholder={if @new_key.ready?, do: "Key ready (hidden)", else: "Paste the key"}
        />
        <.key_chip :if={@new_key.ready?} status={:ok}>
          <code>{@new_key.name}</code> · key ready
        </.key_chip>
      <% else %>
        <.field_error message={@name_state[:message]} />
      <% end %>
      <:hint :if={@new_key && @name_state == %{}}>
        Saved to Settings › Secrets as <code>{@new_key.name}</code>
        when you click {if @page == :hire, do: "Hire", else: "Save changes"}. Cympho never shows it again.
      </:hint>
    </.row>
    """
  end

  # R22, R24: one button per connection other agents of the company run on
  # this harness (use_connection); the one matching the draft, window aside,
  # is pressed.
  defp same_as_row(assigns) do
    assigns =
      assign(assigns, :list, Enum.filter(assigns.connections, &(&1.harness == assigns.harness)))

    ~H"""
    <.row :if={@list != []} label="Same as" sub="A setup another agent uses">
      <div class="su-chips" role="group" aria-label="Same as">
        <button
          :for={c <- @list}
          type="button"
          class="su-chip"
          phx-click="use_connection"
          phx-value-id={c.id}
          aria-pressed={to_string(same_connection?(c, @h))}
          title={Enum.join(c.agents, ", ")}
        >
          {users(c.agents)} · {c.label}
        </button>
      </div>
    </.row>
    """
  end

  defp same_connection?(connection, h) do
    # Off openai_compatible a Native endpoint is never stored, so a stale one
    # left in the draft does not count (as in HarnessSetup.connections/3).
    h =
      if connection.harness == "native" and h["provider"] != "openai_compatible",
        do: Map.put(h, "endpoint", ""),
        else: h

    connection.fields
    |> Map.delete("context_window")
    |> Enum.all?(fn {field, value} -> present(h[field]) == present(value) end)
  end

  defp users([name]), do: name
  defp users([name | rest]), do: "#{name} +#{length(rest)}"

  # R27: the Effort seg of Claude Code, Codex and OpenAI Chat. Its first
  # segment posts "" and stores nothing.
  defp effort_seg(assigns) do
    levels = Enum.map(HarnessSetup.effort_levels(assigns.harness), &{&1, String.capitalize(&1)})
    assigns = assign(assigns, :options, [{"", assigns.default} | levels])

    ~H"""
    <.seg
      id={fid(@harness, "effort")}
      name="agent[h][effort]"
      value={@h["effort"]}
      label="Effort"
      options={@options}
    />
    """
  end

  attr :level, :any, default: nil, doc: "the picked level; nil, \"\" and \"auto\" send none"
  attr :sent_as, :list, required: true, doc: "the field names the level is sent as"
  attr :text, :string, required: true, doc: "the line once a level is picked"

  # R28: "Sent as <field>." then the default's line or the picked level's.
  defp effort_hint(assigns) do
    assigns =
      assign(assigns,
        line:
          if(assigns.level in [nil, "", "auto"],
            do: "Sends no level; the provider decides.",
            else: assigns.text
          )
      )

    ~H"""
    Sent as
    <code>{hd(@sent_as)}</code><span :for={name <- tl(@sent_as)}> and <code>{name}</code></span>. {@line}
    """
  end

  attr :message, :string, default: nil

  defp field_error(assigns) do
    ~H"""
    <p :if={@message} class="su-vm is-err">{@message}</p>
    """
  end

  defp native_tiles(provider) do
    web =
      case provider do
        "openai" -> "Read pages, plus OpenAI web search"
        "google" -> "Read pages, plus Google search"
        _ -> "Read public pages. This provider adds no search"
      end

    [
      %{value: "files", label: "Files", sub: "Read, write, edit and search code", icon: "i-file"},
      %{
        value: "commands",
        label: "Commands",
        sub: "Tests, git, builds. Sandboxed on Linux",
        icon: "i-term"
      },
      %{value: "web", label: "Web", sub: web, icon: "i-globe"},
      %{
        value: "mcp",
        label: "MCP servers",
        sub: "Coming soon. Not selectable yet",
        icon: "i-plug",
        disabled: true
      }
    ]
  end

  # Timeout steppers the Run limits card holds (HTTP's health timeout sits
  # in its Webhook card).
  defp limit_fields(harness) do
    for {field, label, :secs} <- HarnessSetup.fields(harness),
        field != "health_timeout_sec",
        do: {field, label}
  end

  defp stored_timeout(
         %{"stored_timeout" => %{"value" => value, "shown" => shown}} = h,
         "timeout_sec"
       ) do
    if String.trim(to_string(h["timeout_sec"])) == shown, do: value
  end

  defp stored_timeout(_h, _field), do: nil

  # A named key (agent[h][api_key_secret]) is the only one looked up; Claude
  # Code otherwise checks none here, since a wrapper brings its own login.
  defp key_names(_harness, %{"api_key_secret" => name}) when is_binary(name) and name != "",
    do: [name]

  defp key_names("native", h), do: Provider.key_names(h["provider"], h["endpoint"], h["model"])
  defp key_names("codex", _h), do: ["OPENAI_API_KEY", "CODEX_API_KEY"]

  defp key_names("openai_chat", h),
    do: Provider.key_names("openai_compatible", h["endpoint"], h["model"])

  defp key_names("openclaw", _h), do: ["OPENCLAW_API_KEY"]
  defp key_names("agrenting", _h), do: ["AGRENTING_API_KEY"]
  defp key_names(_harness, _h), do: []

  defp locked_rows("claude_code", h) do
    for {name, field} <- [{"ANTHROPIC_MODEL", "model"}, {"ANTHROPIC_BASE_URL", "base_url"}],
        value = present(h[field]),
        do: {name, value}
  end

  defp locked_rows(_harness, _h), do: []

  defp native_target(%{"provider" => "openai_compatible"} = h),
    do: host(h["endpoint"]) || "your endpoint"

  defp native_target(%{"provider" => "anthropic"}), do: "Anthropic"
  defp native_target(%{"provider" => "openai"}), do: "OpenAI"
  defp native_target(%{"provider" => "google"}), do: "Google"
  defp native_target(_h), do: "the provider you pick"

  defp preset_line(id, cap) do
    p = Options.preset_values(id)

    "Thinking #{p.thinking} · Summarise #{tok(min(p.summarize_at, cap))} · " <>
      "#{plural(p.helpers, "helper")} · #{p.max_steps} steps"
  end

  # R28: {what Native sends the level as, the line once a level is picked}.
  # Anthropic and OpenAI keep the level's own line (and the Off note).
  defp thinking_hint(level, provider, model) when provider in ["anthropic", "openai"] do
    sub = Enum.find_value(Options.thinking_options(), "", &(&1.id == level && &1.sub))

    sent_as =
      if provider == "anthropic",
        do: ~w(thinking output_config.effort),
        else: ~w(reasoning.effort)

    case Models.off_note(provider, model) do
      nil -> {sent_as, "#{sub}."}
      note -> {sent_as, "#{sub}. #{note}"}
    end
  end

  defp thinking_hint(_level, "google", _model),
    do:
      {["generationConfig.thinkingConfig.thinkingLevel"],
       "Levels vary by model; Gemini 2.5 models take a budget and reject one."}

  defp thinking_hint(_level, _provider, _model),
    do: {["reasoning_effort"], "Some services ignore it; one that rejects it fails the run."}

  defp notebook_note("company"), do: "One notebook shared by every agent in the company."
  defp notebook_note("off"), do: "No notebook tool and no notes in the prompt."
  defp notebook_note(_agent), do: "Its own notebook, up to 100,000 characters."

  defp claude_command(command) do
    present(command) || Application.get_env(:cympho, :claude_code_command) ||
      System.get_env("CYMPHO_CLAUDE_COMMAND") || "claude"
  end

  # The command line a process harness runs (process_adapter.ex build_args/4).
  defp runs_as("antigravity", h) do
    Enum.join([present(h["command"]) || "agy"] ++ (h["args"] || []) ++ ["‹prompt›"], " ")
  end

  defp runs_as("process", h) do
    model = present(h["model"])

    model_args =
      if model,
        do: Enum.map(h["model_arg_template"] || [], &String.replace(&1, "{{model}}", model)),
        else: []

    prompt_args =
      Enum.map(h["prompt_arg_template"] || [], &String.replace(&1, "{{prompt}}", "‹prompt›"))

    stdin = if h["prompt_stdin"] == true, do: [" < prompt on stdin"], else: []

    Enum.join(
      [present(h["command"]) || "‹command›"] ++ (h["args"] || []) ++ model_args ++ prompt_args,
      " "
    ) <>
      Enum.join(stdin)
  end

  defp process_model_hint(h) do
    template = h["model_arg_template"] || []
    env_key = present(h["model_env_key"])

    cond do
      Enum.any?(template, &String.contains?(&1, "{{model}}")) ->
        "Forwarded as #{Enum.join(template, " ")}" <>
          if(env_key, do: " and as #{env_key}.", else: ".")

      env_key ->
        "Forwarded as #{env_key} in the environment."

      true ->
        "Not forwarded: this template has no model flag or model variable."
    end
  end

  defp model_line(%{"harness" => nil}), do: "Runs on an adapter this page does not set up"

  defp model_line(draft) do
    case HarnessSetup.model(draft) do
      nil ->
        case draft["harness"] do
          "antigravity" -> "agy picks its own model"
          "claude_code" -> "CLI default model"
          "http" -> "Webhook, no model"
          "agrenting" -> "Remote marketplace agent"
          _ -> "No model set yet"
        end

      model ->
        model
    end
  end

  defp summary_rows(%{"harness" => nil}, _secret_keys), do: []

  defp summary_rows(%{"harness" => harness} = draft, secret_keys) do
    h = get_in(draft, ["h", harness]) || %{}
    native = draft["native"] || Options.defaults()
    names = key_names(harness, h)
    found = found_key(draft, h, names, secret_keys)

    key =
      cond do
        found -> {"Key", found, "is-ok"}
        harness == "openclaw" -> {"Key", "none", nil}
        names != [] -> {"Key", "#{hd(names)} missing", "is-miss"}
        true -> nil
      end

    own =
      case harness do
        "native" ->
          window = window_int(h["context_window"])
          cap = cap_for(window)

          [
            {"Provider", provider_label(h["provider"]), nil},
            h["provider"] == "openai_compatible" && {"Endpoint", host(h["endpoint"]) || "—", nil},
            key,
            {"Thinking", Options.thinking_label(native.thinking), nil},
            context_item(window, min(native.summarize_at, cap)),
            {"Tools", if(native.tools == [], do: "none", else: Enum.join(native.tools, ", ")),
             nil},
            {"Helpers", "#{native.helpers} · #{native.max_steps} steps", nil}
          ]

        "claude_code" ->
          [{"Command", claude_command(h["command"]), nil}, key]

        "codex" ->
          [key]

        "antigravity" ->
          [{"Command", present(h["command"]) || "agy", nil}, {"Key", "not checked", nil}]

        "cursor" ->
          [
            {"Command", present(h["command"]) || "agent", nil},
            {"Mode", present(h["mode"]) || "agent", nil}
          ]

        "openai_chat" ->
          [{"Endpoint", host(h["endpoint"]) || "—", nil}, key]

        "openclaw" ->
          [
            {"Provider", present(h["provider"]) || "—", nil},
            {"Gateway", host(h["endpoint"]) || "—", nil},
            {"Runtime", present(h["agent_runtime"]) || "gateway default", nil}
          ]

        "process" ->
          template = Enum.find(HarnessSetup.catalog_templates(), &(&1.id == h["template"]))

          [
            {"Template", (template && template.label) || "Custom command", nil},
            {"Command", present(h["command"]) || "—", nil}
          ]

        "http" ->
          [
            {"URL", host(h["url"]) || "—", nil},
            {"Method", String.upcase(present(h["method"]) || "post"), nil}
          ]

        "agrenting" ->
          [
            agent_did_row(h),
            {"Delivery", present(h["delivery_mode"]) || "output", nil},
            key
          ]
      end

    backup =
      case draft["backup"] do
        %{} = b ->
          title = harness_title(b["adapter"])
          {"Backup", if(present(b["model"]), do: "#{title} · #{b["model"]}", else: title), nil}

        _ ->
          nil
      end

    Enum.filter(
      own ++
        [{"Slots", "#{draft["jobs"] || 3} at once", nil}, cost_row(draft), backup],
      & &1
    )
  end

  defp agent_did_row(h) do
    case present(h["agent_did"]) do
      nil -> {"Remote agent", "not set", "is-miss"}
      did -> {"Remote agent", did, nil}
    end
  end

  defp cost_row(draft) do
    flat? = draft["billing_mode"] == "flat_rate"

    case HarnessSetup.usage_reporting(draft) do
      :cost ->
        {"Cost", "Reported by the CLI", nil}

      :none ->
        {"Cost", if(flat?, do: "Flat rate", else: "Not reported"), nil}

      :tokens ->
        rates = draft["rates"] || %{}

        cond do
          flat? ->
            {"Cost", "Flat rate", nil}

          estimate(rates) ->
            {"Cost",
             "$#{String.trim(rates["input_usd_per_mtok"])} in · $#{String.trim(rates["output_usd_per_mtok"])} out",
             nil}

          true ->
            {"Cost", "Unknown", "is-miss"}
        end
    end
  end

  # The cost of 1M input and 100k output tokens, or nil without two valid rates.
  defp estimate(rates) do
    with input when is_binary(input) <- rates["input_usd_per_mtok"],
         output when is_binary(output) <- rates["output_usd_per_mtok"],
         true <-
           Pricing.valid_rate?(String.trim(input)) and Pricing.valid_rate?(String.trim(output)),
         {i, _} <- Float.parse(String.trim(input)),
         {o, _} <- Float.parse(String.trim(output)) do
      :erlang.float_to_binary(i + o * 0.1, decimals: 2)
    else
      _ -> nil
    end
  end

  # "≈8 MB" → {"≈8", "MB"}; phrases without a figure stay whole.
  defp figure(text) do
    case Regex.run(~r/^(.*\d)\s*MB$/u, to_string(text)) do
      [_, number] -> {number, "MB"}
      _ -> text
    end
  end

  defp provider_label(provider),
    do: Enum.find_value(@native_providers, "—", &(&1.value == provider && &1.label))

  defp harness_title(harness),
    do: Enum.find_value(HarnessSetup.catalog(), "None", &(&1.id == harness && &1.title))

  defp stt_class(:warn), do: "is-warn"
  defp stt_class(:err), do: "is-err"
  defp stt_class(_kind), do: nil

  defp ready_class(:ok), do: "is-ok"
  defp ready_class(:attention), do: "is-warn"
  defp ready_class(:blocked), do: "is-err"
  defp ready_class(_status), do: nil

  defp ready_icon(:ok), do: "i-ok"
  defp ready_icon(status) when status in [:attention, :blocked], do: "i-alert"
  defp ready_icon(_status), do: "i-info"

  # The field's server message (:err), else a readiness warning when given.
  defp state(errors, path, warning \\ nil) do
    case errors[path] do
      message when is_binary(message) -> %{status: :err, message: message}
      _ when is_binary(warning) -> %{status: :warn, message: warning}
      _ -> %{}
    end
  end

  defp form_state(field) do
    case field.errors do
      [error | _] -> %{status: :err, message: CymphoWeb.CoreComponents.translate_error(error)}
      [] -> %{}
    end
  end

  defp need(value, message), do: if(present(value), do: nil, else: message)

  defp fid(harness, field),
    do: "agent-#{String.replace(harness, "_", "-")}-#{String.replace(field, "_", "-")}"

  defp icon(harness), do: Map.fetch!(@icons, harness)

  defp host(url) do
    case url |> to_string() |> String.trim() |> URI.parse() do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        host

      _ ->
        nil
    end
  end

  defp window_int(value) do
    case value |> to_string() |> String.replace(~r/[\s,_]/, "") |> Integer.parse() do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  # A window the save refuses gets no summarise point: it could read above
  # the typed window.
  defp context_item(window, sum) when is_integer(window) and window in 50_000..2_000_000,
    do: {"Context", "#{tok(window)} · summarise #{tok(sum)}", nil}

  defp context_item(window, _sum),
    do: {"Context", "#{if window, do: tok(window), else: "—"} · fix the window", "is-miss"}

  # The Summarise slider's max (R9). A window the save would refuse (under
  # 50,000 or over 2,000,000) counts as none, so the cap never drops below 50k.
  defp cap_for(window) when is_integer(window) and window in 50_000..2_000_000,
    do: Options.summarize_max(%{"context_window" => window})

  defp cap_for(_window), do: Options.summarize_max(%{})

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp present(_value), do: nil

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp number(n) when is_integer(n),
    do: n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")

  defp number(n), do: to_string(n)

  # 170_000 → "170k", 1_000_000 → "1M", 1_500_000 → "1.5M".
  defp tok(n) when is_integer(n) and n >= 1_000_000, do: short(n / 1_000_000) <> "M"
  defp tok(n) when is_integer(n) and n >= 1_000, do: short(n / 1_000) <> "k"
  defp tok(n), do: to_string(n)

  defp short(f) do
    f
    |> :erlang.float_to_binary(decimals: 2)
    |> String.trim_trailing("0")
    |> String.trim_trailing(".")
  end
end
