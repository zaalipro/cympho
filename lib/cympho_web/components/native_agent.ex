defmodule CymphoWeb.NativeAgentComponents do
  @moduledoc "Harness cards, the Native panel and the Native summary, shared by Hire and Setup."
  use Phoenix.Component

  alias Cympho.Native.{Models, Options}

  @harnesses [
    %{
      id: "claude_code",
      title: "Claude Code",
      sub: "Anthropic's CLI. Starts a process for every run.",
      meta: "187 MB per running agent",
      badge: nil
    },
    %{
      id: "codex",
      title: "Codex",
      sub: "OpenAI's CLI. Starts a process for every run.",
      meta: "467 MB per running agent",
      badge: nil
    },
    %{
      id: "antigravity",
      title: "Antigravity",
      sub: "Google's agent CLI (agy). Starts a process for every run.",
      meta: "CLI not measured yet",
      badge: nil
    },
    %{
      id: "native",
      title: "Native agent",
      sub: "Runs inside Cympho on Elixir. Your model, your tools.",
      meta: "About 2 MB per running agent (estimate)",
      badge: "Best for small servers"
    }
  ]

  @tools [
    %{id: "files", label: "Files", sub: "Read, write, edit and search code"},
    %{id: "commands", label: "Commands", sub: "Tests, git, builds. Sandboxed on Linux"},
    %{id: "web", label: "Web", sub: "Read pages and search"}
  ]

  @notebooks [
    %{id: "agent", label: "This agent"},
    %{id: "company", label: "Whole company"},
    %{id: "off", label: "Off"}
  ]

  @spec harness_for(String.t() | nil, String.t() | nil) :: String.t() | nil
  def harness_for("native", _), do: "native"
  def harness_for("claude_code", _), do: "claude_code"
  def harness_for("codex", _), do: "codex"
  def harness_for("process", "antigravity"), do: "antigravity"
  def harness_for(_adapter, _preset), do: nil

  attr :selected, :string, default: nil

  def harness_cards(assigns) do
    assigns = assign(assigns, :harnesses, @harnesses)

    ~H"""
    <div class="nat-harness" role="group" aria-label="Harness" data-testid="native-harness-cards">
      <button
        :for={h <- @harnesses}
        type="button"
        class={["nat-hcard", @selected == h.id && "is-on"]}
        phx-click="pick_harness"
        phx-value-harness={h.id}
        aria-pressed={to_string(@selected == h.id)}
        data-harness={h.id}
        data-runtime-preset
      >
        <span :if={h.badge} class="nat-badge">{h.badge}</span>
        <span class="nat-hcard-t">{h.title}</span>
        <span class="nat-hcard-s">{h.sub}</span>
        <span class="nat-hcard-m">{h.meta}</span>
      </button>
    </div>
    """
  end

  attr :options, :map, required: true
  attr :provider, :string, default: nil
  attr :model, :string, default: nil
  attr :endpoint, :string, default: nil
  attr :profile_id, :string, default: nil
  attr :profiles, :list, default: []
  attr :profile_select?, :boolean, default: true
  attr :hidden, :boolean, default: false
  attr :agent_id, :string, default: nil
  attr :key_name, :string, default: nil
  attr :missing_key, :string, default: nil
  attr :budget_id, :string, default: nil
  attr :show_reset, :boolean, default: false
  attr :reset_label, :string, default: "Recommended"
  attr :max_summarize, :integer, default: 1_000_000

  def native_panel(assigns) do
    assigns =
      assign(assigns,
        tools: @tools,
        notebooks: @notebooks,
        presets: Options.presets(),
        thinking_options: Options.thinking_options()
      )

    ~H"""
    <div data-adapter-panel="native" hidden={@hidden} data-testid="native-panel">
      <div class="nat-panel">
        <label :if={@profile_select?} class="nat-field">
          <span class="nat-label">Model</span>
          <select id="native-runtime-profile" name="agent[runtime_profile_id]" disabled={@hidden}>
            <option
              :for={p <- @profiles}
              value={p.id}
              data-adapter="native"
              selected={p.id == @profile_id}
            >
              {p.name}
            </option>
          </select>
        </label>
        <span :if={@key_name} class="nat-chip">{@key_name} in Secrets</span>
        <a :if={!@key_name} href="/settings/secrets" class="nat-link">
          Add {@missing_key} in Settings &gt; Secrets
        </a>

        <%= if @provider == "openai_compatible" do %>
          <label class="nat-field">
            <span class="nat-label">Endpoint</span>
            <input
              type="url"
              name="agent[native][endpoint]"
              value={@endpoint}
              placeholder="https://api.example.com/v1/chat/completions"
              disabled={@hidden}
            />
          </label>
          <label class="nat-field">
            <span class="nat-label">Model name</span>
            <input type="text" name="agent[native][model]" value={@model} disabled={@hidden} />
          </label>
        <% end %>

        <fieldset class="nat-group">
          <legend>Preset</legend>
          <label :for={p <- @presets} class="nat-tile">
            <input
              type="radio"
              name="agent[native][preset]"
              value={p.id}
              checked={@options.preset == p.id}
              disabled={@hidden}
            />
            <span>
              <span class="nat-tile-t">{p.label}</span>
              <span class="nat-tile-s">{p.sub}</span>
            </span>
          </label>
          <button
            :if={@show_reset}
            type="button"
            class="nat-reset"
            phx-click="reset_native_options"
            data-runtime-preset
            disabled={@hidden}
          >
            Reset to {@reset_label}
          </button>
        </fieldset>

        <fieldset class="nat-group">
          <legend>Thinking</legend>
          <%= if Models.provider_controls_thinking?(@provider) do %>
            <p class="nat-note">This provider controls thinking.</p>
          <% else %>
            <label :for={t <- @thinking_options} class="nat-tile">
              <input
                type="radio"
                name="agent[native][thinking]"
                value={t.id}
                checked={@options.thinking == t.id}
                disabled={@hidden}
              />
              <span>
                <span class="nat-tile-t">{t.label}</span>
                <span class="nat-tile-s">{t.sub}</span>
              </span>
            </label>
            <p :if={note = Models.off_note(@provider, @model)} class="nat-note">{note}</p>
          <% end %>
        </fieldset>

        <fieldset class="nat-group">
          <legend>Tools</legend>
          <input type="hidden" name="agent[native][tools][]" value="" disabled={@hidden} />
          <label :for={t <- @tools} class="nat-tile">
            <input
              type="checkbox"
              name="agent[native][tools][]"
              value={t.id}
              checked={t.id in @options.tools}
              disabled={@hidden}
            />
            <span>
              <span class="nat-tile-t">{t.label}</span>
              <span class="nat-tile-s">{t.sub}</span>
            </span>
          </label>
          <label class="nat-tile">
            <input type="checkbox" disabled data-keep-disabled />
            <span>
              <span class="nat-tile-t">MCP servers</span>
              <span class="nat-badge">Coming soon</span>
            </span>
          </label>
        </fieldset>

        <fieldset class="nat-group">
          <legend>Memory</legend>
          <label class="nat-field">
            <span class="nat-label">Summarise at</span>
            <input
              type="range"
              name="agent[native][summarize_at]"
              min="50000"
              max={@max_summarize}
              step="10000"
              value={@options.summarize_at}
              disabled={@hidden}
            />
            <output>{@options.summarize_at}</output>
            <span class="nat-hint">
              Older messages become a summary past this point. Never above the model's own window.
            </span>
          </label>
          <div class="nat-field">
            <span class="nat-label">Agent notebook</span>
            <label :for={n <- @notebooks} class="nat-tile">
              <input
                type="radio"
                name="agent[native][notebook]"
                value={n.id}
                checked={@options.notebook == n.id}
                disabled={@hidden}
              />
              <span class="nat-tile-t">{n.label}</span>
            </label>
            <span class="nat-hint">Long-term notes it reads and updates</span>
          </div>
          <input type="hidden" name="agent[native][resume]" value="false" disabled={@hidden} />
          <label class="nat-tile">
            <input
              type="checkbox"
              name="agent[native][resume]"
              value="true"
              checked={@options.resume}
              disabled={@hidden}
            />
            <span>
              <span class="nat-tile-t">Resume runs</span>
              <span class="nat-tile-s">
                The next run on the same issue continues the saved conversation
              </span>
            </span>
          </label>
        </fieldset>

        <fieldset class="nat-group">
          <legend>Planning and helpers</legend>
          <input type="hidden" name="agent[native][todos]" value="false" disabled={@hidden} />
          <label class="nat-tile">
            <input
              type="checkbox"
              name="agent[native][todos]"
              value="true"
              checked={@options.todos}
              disabled={@hidden}
            />
            <span>
              <span class="nat-tile-t">Plan with a to-do list</span>
              <span class="nat-tile-s">Shown live on the issue</span>
            </span>
          </label>
          <label class="nat-field">
            <span class="nat-label">Helpers at once</span>
            <input
              type="number"
              name="agent[native][helpers]"
              min="0"
              max="8"
              value={@options.helpers}
              disabled={@hidden}
            />
          </label>
          <label class="nat-field">
            <span class="nat-label">Steps per run</span>
            <input
              type="number"
              name="agent[native][max_steps]"
              min="20"
              max="500"
              step="10"
              value={@options.max_steps}
              disabled={@hidden}
            />
            <span class="nat-hint">
              Main-agent model calls. Helpers and summaries are billed but not counted.
            </span>
          </label>
        </fieldset>

        <div class="nat-group">
          <p class="nat-h">Set on other pages</p>
          <ul class="nat-links">
            <li class={!@agent_id && "ui-advanced-only"}>
              <a href={if @agent_id, do: "/agents/#{@agent_id}?tab=instructions", else: "#hr-guide-t"}>
                Instructions
              </a>
            </li>
            <li :if={!@agent_id} class="ui-simple-only">Instructions: switch to Advanced</li>
            <li>
              <a href={if @agent_id, do: "/agents/#{@agent_id}?tab=skills", else: "/skills"}>
                Skills
              </a>
            </li>
            <li>
              <a href={if @budget_id, do: "/budgets/#{@budget_id}", else: "/budgets"}>Budget</a>
            </li>
            <li><a href="/settings/policies">Approval rules</a></li>
            <li><a href="/settings/secrets">API keys</a></li>
            <li><a href="/settings/adapters/native">Native agent defaults</a></li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  attr :options, :map, required: true
  attr :model, :string, default: nil
  attr :preset_label, :string, default: nil

  def native_summary(assigns) do
    assigns = assign(assigns, :changes, Options.changes(assigns.options))

    ~H"""
    <div class="nat-sum" data-testid="native-summary">
      <p class="nat-sum-h">Memory per running agent (estimates)</p>
      <ul class="nat-bars">
        <li><span>Codex</span><span class="nat-bar nat-bar-codex"></span><span>467 MB</span></li>
        <li>
          <span>Claude Code</span><span class="nat-bar nat-bar-claude"></span><span>187 MB</span>
        </li>
        <li>
          <span>Native agent</span><span class="nat-bar nat-bar-native"></span><span>about 2 MB</span>
        </li>
      </ul>
      <p class="nat-sum-note">
        Estimates from a loop benchmark with a 200k-token conversation; Native agents are not measured yet.
      </p>
      <p class="nat-sum-note">
        With {@options.helpers} helpers this agent may use about {Options.memory_estimate_mb(@options)} MB (estimate). Commands it runs (tests, builds) use memory as usual.
      </p>
      <dl>
        <dt>Model</dt>
        <dd>{@model}</dd>
        <dt>Thinking</dt>
        <dd>{@options.thinking}</dd>
        <dt>Tools</dt>
        <dd>{Enum.join(@options.tools, ", ")}</dd>
        <dt>Summarise at</dt>
        <dd>{@options.summarize_at}</dd>
        <dt>Helpers at once</dt>
        <dd>{@options.helpers}</dd>
        <dt>Steps per run</dt>
        <dd>{@options.max_steps}</dd>
      </dl>
      <ul :if={@changes != []}>
        <li :for={line <- @changes}>{line}</li>
      </ul>
      <p :if={@changes == []}>No changes from {@preset_label}.</p>
      <button type="button" class="nat-reset" phx-click="reset_native_options" data-runtime-preset>
        Reset to {@preset_label}
      </button>
    </div>
    """
  end
end
