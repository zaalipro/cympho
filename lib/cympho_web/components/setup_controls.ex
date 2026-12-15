defmodule CymphoWeb.SetupControls do
  @moduledoc """
  The bespoke controls of the agent Setup tab and the Hire page's "How it runs"
  (spec 02 §2.4). There is no `<select>`, and no checkbox or radio keeps its
  browser look: radios and tile checkboxes are visually hidden and drawn
  through the label right after them (`input:checked + label`), and the switch
  is a real checkbox with `appearance:none`. Arrow keys, Space and phx-change
  all stay native.

  Classes follow the §2.5 contract (`su-*` plus the states `is-ok is-warn
  is-err is-on is-miss`); `assets/css/r3-pages/setup.css` styles them. The
  local custom properties set inline are `--i`/`--n` (segmented thumb), `--p`
  (slider fill, context-window fill), `--w` (slider share above its cap) and `--k` (bezel order).

  Two controls need `assets/js/app.js`: the stepper's −/+ buttons
  (`[data-su-step]`) and the context-window marks (`[data-su-set]`,
  `data-su-for`) go through the delegated `setupControlClick` listener, and a
  token input uses the `SetupTokenInput` hook (Enter pushes `tok_add`).

  Options are `{value, label}` tuples or maps `%{value, label, sub?, disabled?}`
  (tiles add `icon`). Values are matched as strings, so `nil` checks the `""`
  option ("No manager", Cursor's Agent mode).
  """
  use Phoenix.Component

  import CymphoWeb.Components.R3, only: [r3_icon: 1, pill: 1]

  ## ── Card shell and rows ───────────────────────────────────────

  attr :id, :string, required: true, doc: "the section id; the title is <id>-h"
  attr :icon, :string, required: true, doc: "sprite id for the icon tile"
  attr :title, :string, required: true
  attr :sub, :string, default: nil
  attr :adv, :boolean, default: false, doc: "Advanced only: hidden in Simple, still submits"
  attr :index, :integer, default: nil, doc: "card order, sets --k for the entry stagger"
  attr :rest, :global, doc: "data-testid, aria-* on the section"

  slot :block, doc: "a block of rows; blocks after the first get a rule" do
    attr :title, :string
    attr :adv, :boolean
  end

  slot :inner_block, doc: "free content after the blocks (link grids)"

  @doc "A bezel card: icon tile, title, sub and an Adv tag, then blocks of rows."
  def bezel(assigns) do
    ~H"""
    <section
      id={@id}
      class={["su-bz", @adv && "ui-advanced-only"]}
      style={@index && "--k:#{@index}"}
      aria-labelledby={"#{@id}-h"}
      {@rest}
    >
      <header class="su-bz-h">
        <span class="su-gly"><.r3_icon name={@icon} class="ico" /></span>
        <div>
          <h3 id={"#{@id}-h"}>{@title}<.adv_tag :if={@adv} /></h3>
          <p :if={@sub}>{@sub}</p>
        </div>
      </header>
      <div :for={block <- @block} class={["su-blk", block[:adv] && "ui-advanced-only"]}>
        <p :if={block[:title]} class="su-blk-t">{block.title}<.adv_tag :if={block[:adv]} /></p>
        {render_slot(block)}
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :label, :string, required: true
  attr :sub, :string, default: nil
  attr :adv, :boolean, default: false, doc: "Advanced only: hidden in Simple, still submits"
  attr :simple_only, :boolean, default: false
  attr :rest, :global
  slot :inner_block, required: true
  slot :hint, doc: "a line under the control; may hold <code> and <b>"

  @doc "A label/control row: the label column, then the control and its hint."
  def row(assigns) do
    ~H"""
    <div class={["su-rw", @adv && "ui-advanced-only", @simple_only && "ui-simple-only"]} {@rest}>
      <div class="su-rw-l">{@label}<.adv_tag :if={@adv} /><small :if={@sub}>{@sub}</small></div>
      <div class="su-rw-c">
        {render_slot(@inner_block)}
        <p :for={hint <- @hint} class="su-hint">{render_slot(hint)}</p>
      </div>
    </div>
    """
  end

  defp adv_tag(assigns) do
    ~H"""
    <span class="su-adv">Adv</span>
    """
  end

  ## ── Radio groups ──────────────────────────────────────────────

  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "[{value, label}] or [%{value, label}]"
  attr :label, :string, required: true, doc: "the group's accessible name (legend)"
  attr :id, :string, default: nil, doc: "defaults to one derived from the name"
  attr :rest, :global

  @doc """
  Segmented control: one row of radios; the lifted thumb sits at --i of --n.
  When no option matches the value, nothing is checked and the fieldset gets
  `is-miss` (no thumb).
  """
  def seg(assigns) do
    assigns = radio_assigns(assigns)
    checked = Enum.find_index(assigns.options, & &1.checked)
    n = "--n:#{length(assigns.options)}"
    thumb = if checked, do: "#{n};--i:#{checked}", else: n
    assigns = assign(assigns, thumb: thumb, miss: is_nil(checked))

    ~H"""
    <fieldset id={@id} class={["su-seg", @miss && "is-miss"]} style={@thumb} {@rest}>
      <legend class="sr">{@label}</legend>
      <%= for {opt, j} <- Enum.with_index(@options) do %>
        <.radio id={"#{@id}-#{j}"} name={@name} opt={opt} />
        <label for={"#{@id}-#{j}"}>
          {opt.label}
        </label>
      <% end %>
    </fieldset>
    """
  end

  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "[%{value, label, sub}]"
  attr :label, :string, required: true, doc: "the group's accessible name (legend)"
  attr :id, :string, default: nil, doc: "defaults to one derived from the name"
  attr :rest, :global

  @doc "Option cards, two per row: title, a dot, and a sub line (provider, CLI template)."
  def pick(assigns) do
    assigns = radio_assigns(assigns)

    ~H"""
    <fieldset id={@id} class="su-pick" {@rest}>
      <legend class="sr">{@label}</legend>
      <%= for {opt, j} <- Enum.with_index(@options) do %>
        <.radio id={"#{@id}-#{j}"} name={@name} opt={opt} />
        <label for={"#{@id}-#{j}"}>
          <b>{opt.label}<i class="dot" aria-hidden="true"></i></b>
          <span :if={opt[:sub]}>{opt.sub}</span>
        </label>
      <% end %>
    </fieldset>
    """
  end

  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true, doc: "[{value, label}] or [%{value, label}]"
  attr :label, :string, required: true, doc: "the group's accessible name (legend)"
  attr :id, :string, default: nil, doc: "defaults to one derived from the name"
  attr :people, :boolean, default: false, doc: "an initials avatar instead of the dot"
  attr :mono, :boolean, default: false, doc: "labels in the mono face (ids, providers)"
  attr :rest, :global

  @doc """
  Pill chips (role, reports to, OpenClaw provider, backup harness). In the
  `people` variant the `""` option ("No manager") gets an empty avatar.
  """
  def chips(assigns) do
    assigns = radio_assigns(assigns)

    ~H"""
    <fieldset id={@id} class={["su-chips", @mono && "mono"]} {@rest}>
      <legend class="sr">{@label}</legend>
      <%= for {opt, j} <- Enum.with_index(@options) do %>
        <.radio id={"#{@id}-#{j}"} name={@name} opt={opt} />
        <label class="su-chip" for={"#{@id}-#{j}"}>
          <span
            :if={@people}
            class={["su-av", opt.value in [nil, ""] && "is-miss"]}
            aria-hidden="true"
          >
            {initials(opt)}
          </span>
          <i :if={!@people} class="dot" aria-hidden="true"></i>
          {opt.label}
        </label>
      <% end %>
    </fieldset>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :opt, :map, required: true

  defp radio(assigns) do
    ~H"""
    <input
      type="radio"
      class="sr"
      id={@id}
      name={@name}
      value={to_string(@opt.value)}
      checked={@opt.checked}
      disabled={@opt[:disabled]}
    />
    """
  end

  defp radio_assigns(assigns) do
    value = to_string(assigns.value)

    options =
      Enum.map(assigns.options, fn opt ->
        opt = option(opt)
        Map.put(opt, :checked, to_string(opt.value) == value)
      end)

    assign(assigns, options: options, id: assigns.id || dom_id(assigns.name))
  end

  defp option({value, label}), do: %{value: value, label: label}
  defp option(%{value: _, label: _} = opt), do: opt

  defp initials(%{value: value}) when value in [nil, ""], do: ""

  defp initials(%{label: label}) do
    case String.split(label) do
      [first, second | _] -> String.first(first) <> String.first(second)
      [word] -> String.slice(word, 0, 2)
      [] -> ""
    end
    |> String.upcase()
  end

  ## ── Switch, stepper, slider, marks ────────────────────────────

  attr :name, :string, required: true
  attr :checked, :any, default: false, doc: "true or \"true\""
  attr :label, :string, required: true, doc: "the switch's accessible name"
  attr :id, :string, default: nil, doc: "defaults to one derived from the name"
  attr :rest, :global
  slot :inner_block, doc: "the line beside the switch; it describes it"

  @doc """
  A switch: a hidden `false` sentinel, then a `role="switch"` checkbox posting
  `true`, so an off switch still submits. Space toggles it.
  """
  def switch(assigns) do
    assigns =
      assign(assigns,
        id: assigns.id || dom_id(assigns.name),
        on: assigns.checked in [true, "true"]
      )

    ~H"""
    <label>
      <input type="hidden" name={@name} value="false" />
      <input
        type="checkbox"
        role="switch"
        class="su-sw"
        id={@id}
        name={@name}
        value="true"
        checked={@on}
        aria-label={@label}
        aria-describedby={@inner_block != [] && "#{@id}-h"}
        {@rest}
      />
      <span :if={@inner_block != []} class="su-hint" id={"#{@id}-h"}>
        {render_slot(@inner_block)}
      </span>
    </label>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil

  attr :label, :string,
    required: true,
    doc: "names the input; the buttons read Less/More: <label>"

  attr :min, :any, required: true
  attr :max, :any, required: true
  attr :step, :any, default: 1
  attr :unit, :string, default: nil, doc: "shown after the number (\"s\", \"calls\")"
  attr :status, :atom, default: nil, values: [nil, :ok, :warn, :err]
  attr :message, :string, default: nil
  attr :rest, :global

  @doc """
  A number input between −/+ buttons. The buttons carry `data-su-step`; app.js
  steps the input within min/max/step and dispatches a bubbling `input`, so the
  form's phx-change sees the new value. A button is disabled at its bound.
  """
  def stepper(assigns) do
    value = num(assigns.value)

    assigns =
      assign(assigns,
        at_min: is_number(value) and value <= num(assigns.min),
        at_max: is_number(value) and value >= num(assigns.max),
        inputmode: if(is_integer(assigns.step), do: "numeric", else: "decimal")
      )

    ~H"""
    <div class={["su-stp", status_class(@status)]}>
      <button type="button" data-su-step="-1" aria-label={"Less: #{@label}"} disabled={@at_min}>
        <.r3_icon name="i-minus" class="ico s14" />
      </button>
      <input
        type="number"
        inputmode={@inputmode}
        id={@id}
        name={@name}
        value={@value}
        min={@min}
        max={@max}
        step={@step}
        aria-label={@label}
        aria-describedby={"#{@id}-m"}
        aria-invalid={@status == :err && "true"}
        phx-debounce="300"
        {@rest}
      />
      <small :if={@unit}>{@unit}</small>
      <button type="button" data-su-step="1" aria-label={"More: #{@label}"} disabled={@at_max}>
        <.r3_icon name="i-plus" class="ico s14" />
      </button>
    </div>
    <.message id={@id} status={@status} message={@message} />
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :label, :string, required: true
  attr :min, :any, required: true
  attr :max, :any, required: true
  attr :step, :any, default: 1

  attr :output, :string,
    default: nil,
    doc: "the value in words (\"3 slots\"); defaults to the value"

  attr :ticks, :list, default: [], doc: "[{value, label}] tick marks (a <datalist>)"

  attr :cap, :any, default: nil, doc: "values above it are hatched (the inline --w)"
  attr :rest, :global

  @doc """
  A range input with a styled track and thumb. The fill is the inline `--p`
  and the hatched share above `cap` is `--w` (both computed here, 0–1); the
  `<output>` is rendered by the server.
  """
  def slider(assigns) do
    assigns =
      assign(assigns,
        fill:
          "--p:#{share(assigns.value, num(assigns.min), num(assigns.max))};--w:#{above(assigns)}",
        text: assigns.output || to_string(assigns.value)
      )

    ~H"""
    <div class="su-sld" style={@fill}>
      <input
        type="range"
        id={@id}
        name={@name}
        value={@value}
        min={@min}
        max={@max}
        step={@step}
        list={@ticks != [] && "#{@id}-ticks"}
        aria-label={@label}
        aria-valuetext={@output}
        {@rest}
      />
      <output for={@id}>{@text}</output>
      <datalist :if={@ticks != []} id={"#{@id}-ticks"}>
        <option :for={{value, label} <- @ticks} value={value} label={label}></option>
      </datalist>
    </div>
    """
  end

  attr :for, :string, required: true, doc: "the id of the number input the marks write to"
  attr :value, :any, default: nil
  attr :marks, :list, required: true, doc: "[{value, label}], e.g. {128_000, \"128k\"}"
  attr :min, :integer, required: true
  attr :max, :integer, required: true
  attr :label, :string, required: true, doc: "prefixes each mark's name: \"Context window 128k\""

  @doc """
  Mark buttons over a fill bar (the context window). The fill's `--p` is
  log-scaled between min and max here; a click writes the mark's value into the
  input with the id `for` (app.js), and that input's phx-change follows.
  """
  def marks(assigns) do
    assigns = assign(assigns, :fill, "--p:#{log_share(assigns.value, assigns.min, assigns.max)}")

    ~H"""
    <div class="su-marks" style={@fill}>
      <button
        :for={{value, label} <- @marks}
        type="button"
        class={num(@value) == value && "is-on"}
        data-su-set={value}
        data-su-for={@for}
        aria-label={"#{@label} #{label}"}
      >
        {label}
      </button>
    </div>
    """
  end

  ## ── Text ──────────────────────────────────────────────────────

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil
  attr :label, :string, required: true, doc: "the input's accessible name"
  attr :type, :string, default: "text", values: ~w(text password number url textarea)
  attr :placeholder, :string, default: nil
  attr :status, :atom, default: nil, values: [nil, :ok, :warn, :err]
  attr :message, :string, default: nil, doc: "the field message (from the server's errors)"
  attr :mono, :boolean, default: false
  attr :prefix, :string, default: nil, doc: "\"$\""
  attr :suffix, :string, default: nil, doc: "\"/ 1M\", \"tokens\""
  attr :rows, :integer, default: 5, doc: "textarea only"
  attr :rest, :global, include: ~w(disabled readonly min max step maxlength)

  @doc """
  A text field: the input (or textarea), a status glyph, and the message
  `<p class="su-vm" id="<id>-m">` linked by `aria-describedby`. The status
  (`:ok`, `:warn`, `:err`) and the message come from the server's errors.
  """
  def text_field(assigns) do
    ~H"""
    <div class={["su-tf", @mono && "mono", status_class(@status)]}>
      <span :if={@prefix} class="su-hint" aria-hidden="true">{@prefix}</span>
      <textarea
        :if={@type == "textarea"}
        id={@id}
        name={@name}
        rows={@rows}
        placeholder={@placeholder}
        aria-label={@label}
        aria-describedby={"#{@id}-m"}
        aria-invalid={@status == :err && "true"}
        spellcheck="false"
        phx-debounce="300"
        {@rest}
      >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      <input
        :if={@type != "textarea"}
        type={@type}
        id={@id}
        name={@name}
        value={@value}
        placeholder={@placeholder}
        aria-label={@label}
        aria-describedby={"#{@id}-m"}
        aria-invalid={@status == :err && "true"}
        spellcheck="false"
        autocomplete={if @type == "password", do: "new-password", else: "off"}
        phx-debounce="300"
        {@rest}
      />
      <span :if={@suffix} class="su-hint" aria-hidden="true">{@suffix}</span>
      <.r3_icon :if={@status} name={status_icon(@status)} class="ico s16" />
    </div>
    <.message id={@id} status={@status} message={@message} />
    """
  end

  attr :id, :string, required: true
  attr :status, :atom, default: nil
  attr :message, :string, default: nil

  defp message(assigns) do
    ~H"""
    <p class={["su-vm", status_class(@status)]} id={"#{@id}-m"}>{@message}</p>
    """
  end

  ## ── Lists: name/value rows, tokens, tiles ─────────────────────

  attr :id, :string, required: true
  attr :rows, :list, required: true, doc: "[{name, value}], [[name, value]] or [%{key, value}]"
  attr :name, :string, default: nil, doc: "row i posts <name>[i][key] and <name>[i][value]"
  attr :keys_name, :string, default: nil, doc: "without name: row i posts <keys_name>[i]"
  attr :values_name, :string, default: nil, doc: "without name: row i posts <values_name>[i]"
  attr :add_event, :string, required: true
  attr :remove_event, :string, required: true, doc: "gets phx-value-index (and -field)"
  attr :field, :string, default: nil, doc: "phx-value-field on add and remove (headers, context)"
  attr :label, :string, required: true, doc: "the group's accessible name"
  attr :key_placeholder, :string, default: "NAME"
  attr :add_label, :string, default: "Add"
  attr :empty, :string, default: nil, doc: "shown when there are no rows"
  attr :locked, :list, default: [], doc: "[{name, value}] read-only rows first; they never post"
  attr :status, :atom, default: nil, values: [nil, :ok, :warn, :err]
  attr :message, :string, default: nil

  @doc """
  Name/value rows, each with a remove button, then an add button. Env rows use
  the existing `add_env_row`/`remove_env_row` with `keys_name`/`values_name`
  (`env_keys[i]`/`env_values[i]`); headers and task context use `kv_add`/
  `kv_remove` with `field` and `name` (`agent[h][headers][i][key]`/`[value]`).
  """
  def kv_rows(assigns) do
    assigns = assign(assigns, :pairs, Enum.map(assigns.rows, &pair/1))

    ~H"""
    <div id={@id} class="su-kv" role="group" aria-label={@label} aria-describedby={"#{@id}-m"}>
      <div :for={{key, value} <- @locked} class="su-kv-r">
        <input type="text" value={key} readonly aria-label={"#{key}, locked"} />
        <input type="text" value={value} readonly aria-label={"Value of #{key}, locked"} />
        <.r3_icon name="i-lock" class="ico s14" />
      </div>
      <div :for={{{key, value}, i} <- Enum.with_index(@pairs)} class="su-kv-r">
        <input
          type="text"
          name={row_name(@name, @keys_name, i, "key")}
          value={key}
          placeholder={@key_placeholder}
          aria-label={"Name, row #{i + 1}"}
          spellcheck="false"
          autocomplete="off"
          phx-debounce="300"
        />
        <input
          type="text"
          name={row_name(@name, @values_name, i, "value")}
          value={value}
          placeholder="value"
          aria-label={"Value, row #{i + 1}"}
          spellcheck="false"
          autocomplete="off"
          phx-debounce="300"
        />
        <button
          type="button"
          phx-click={@remove_event}
          phx-value-index={i}
          phx-value-field={@field}
          aria-label={"Remove row #{i + 1}"}
        >
          <.r3_icon name="i-x" class="ico s14" />
        </button>
      </div>
      <p :if={@pairs == [] and @locked == [] and @empty} class="su-hint">{@empty}</p>
      <.pill phx-click={@add_event} phx-value-field={@field}>
        <.r3_icon name="i-plus" class="ico s14" />{@add_label}
      </.pill>
    </div>
    <.message id={@id} status={@status} message={@message} />
    """
  end

  defp pair({key, value}), do: {key, value}
  defp pair([key, value]), do: {key, value}
  defp pair(%{key: key, value: value}), do: {key, value}

  defp row_name(nil, flat, i, _part), do: "#{flat}[#{i}]"
  defp row_name(name, _flat, i, part), do: "#{name}[#{i}][#{part}]"

  attr :id, :string, required: true, doc: "the text input's id (a hook needs one)"
  attr :name, :string, required: true, doc: "each token posts <name>[]"
  attr :field, :string, required: true, doc: "the draft field: data-field and phx-value-field"
  attr :tokens, :list, default: []
  attr :label, :string, required: true, doc: "the text input's accessible name"
  attr :placeholder, :string, default: "Type, then Enter"

  @doc """
  Tokens (args, templates): chips with a remove button (`tok_remove`), one
  hidden `<name>[]` input each, and a text input whose Enter pushes `tok_add`
  through the `SetupTokenInput` hook instead of submitting. The text input has
  no name, so half-typed text never posts, and `phx-update="ignore"`, so a
  patch (a chip removed) keeps what is half-typed.
  """
  def tokens(assigns) do
    ~H"""
    <div class="su-tok">
      <span :for={{token, i} <- Enum.with_index(@tokens)} class="su-tk">
        {token}<input type="hidden" name={"#{@name}[]"} value={token} />
        <button
          type="button"
          phx-click="tok_remove"
          phx-value-field={@field}
          phx-value-index={i}
          aria-label={"Remove #{token}"}
        >
          <.r3_icon name="i-x" class="ico s12" />
        </button>
      </span>
      <input
        type="text"
        id={@id}
        phx-hook="SetupTokenInput"
        phx-update="ignore"
        phx-debounce="blur"
        data-field={@field}
        placeholder={@placeholder}
        aria-label={@label}
        spellcheck="false"
        autocomplete="off"
      />
    </div>
    """
  end

  attr :name, :string, required: true, doc: "each checked tile posts <name>[]"
  attr :options, :list, required: true, doc: "[%{value, label, sub, icon, disabled?}]"
  attr :selected, :list, default: []
  attr :label, :string, required: true, doc: "the group's accessible name (legend)"
  attr :id, :string, default: nil, doc: "defaults to one derived from the name"

  @doc """
  Tool tiles: visually hidden checkboxes drawn as tiles. A hidden `""` sentinel
  comes first, so unticking every tile still posts an (empty) list.
  """
  def tiles(assigns) do
    selected = Enum.map(assigns.selected, &to_string/1)
    options = Enum.map(assigns.options, &Map.put(&1, :checked, to_string(&1.value) in selected))
    assigns = assign(assigns, options: options, id: assigns.id || dom_id(assigns.name))

    ~H"""
    <fieldset id={@id} class="su-tiles">
      <legend class="sr">{@label}</legend>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <%= for {opt, j} <- Enum.with_index(@options) do %>
        <input
          type="checkbox"
          class="sr"
          id={"#{@id}-#{j}"}
          name={"#{@name}[]"}
          value={to_string(opt.value)}
          checked={opt.checked}
          disabled={opt[:disabled]}
        />
        <label class="su-tile" for={"#{@id}-#{j}"}>
          <span class="su-tile-r">
            <span class="su-gly"><.r3_icon name={opt.icon} class="ico" /></span>
            <span :if={!opt[:disabled]} class="su-tick" aria-hidden="true">
              <.r3_icon name="i-check" class="ico s14" />
            </span>
          </span>
          <b>{opt.label}</b>
          <span :if={opt[:sub]}>{opt.sub}</span>
        </label>
      <% end %>
    </fieldset>
    """
  end

  ## ── Read-only ─────────────────────────────────────────────────

  attr :icon, :string, default: "i-info"
  attr :warn, :boolean, default: false
  slot :inner_block, required: true

  @doc "A quiet note in place of a control (\"Cympho passes no effort …\")."
  def quiet(assigns) do
    ~H"""
    <div class={["su-quiet", @warn && "is-warn"]}>
      <.r3_icon name={@icon} class="ico s16" /><span>{render_slot(@inner_block)}</span>
    </div>
    """
  end

  attr :value, :string, required: true, doc: "shown as code: \"not set\", \"6\""
  attr :icon, :string, default: "i-lock", doc: "nil drops the icon"
  slot :inner_block, doc: "the note and any link after the value"

  @doc "A read-only value with a note (the Agrenting remote agent ID, recent messages kept)."
  def ro(assigns) do
    ~H"""
    <div class="su-ro">
      <.r3_icon :if={@icon} name={@icon} class="ico s14" /><code>{@value}</code>{render_slot(
        @inner_block
      )}
    </div>
    """
  end

  attr :status, :atom, default: :none, values: [:ok, :miss, :none]
  attr :key, :string, default: nil, doc: "the key name, shown as code"
  slot :inner_block, required: true

  @doc "Key status: `:ok` (found in Secrets), `:miss` (missing) or `:none` (a note)."
  def key_chip(assigns) do
    ~H"""
    <span class={["su-kc", status_class(@status)]}>
      <.r3_icon name={key_icon(@status)} class="ico s14" /><code :if={@key}>{@key}</code><span>{render_slot(@inner_block)}</span>
    </span>
    """
  end

  ## ── Helpers ───────────────────────────────────────────────────

  defp status_class(:ok), do: "is-ok"
  defp status_class(:warn), do: "is-warn"
  defp status_class(:err), do: "is-err"
  defp status_class(:miss), do: "is-miss"
  defp status_class(_), do: nil

  defp status_icon(:ok), do: "i-ok"
  defp status_icon(_), do: "i-alert"

  defp key_icon(:ok), do: "i-ok"
  defp key_icon(:miss), do: "i-alert"
  defp key_icon(:none), do: "i-key"

  defp dom_id(name), do: name |> String.replace(~r/[^A-Za-z0-9]+/, "_") |> String.trim("_")

  defp num(n) when is_number(n), do: n

  defp num(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp num(_), do: nil

  # The share of the bar above the cap, 0–1; 0 without a cap.
  defp above(%{cap: nil}), do: 0

  defp above(%{cap: cap, min: min, max: max}) do
    case {num(cap), num(min), num(max)} do
      {c, lo, hi} when is_number(c) and is_number(lo) and is_number(hi) and hi > lo ->
        fraction((hi - c) / (hi - lo))

      _ ->
        0
    end
  end

  # Where value sits between min and max, 0–1 (linear).
  defp share(value, min, max) do
    case num(value) do
      v when is_number(v) and is_number(min) and is_number(max) and max > min ->
        fraction((v - min) / (max - min))

      _ ->
        0
    end
  end

  # The same on a log scale (the context window spans 50k–2M).
  defp log_share(value, min, max) do
    case num(value) do
      v when is_number(v) and v > 0 and min > 0 and max > min ->
        fraction(:math.log(v / min) / :math.log(max / min))

      _ ->
        0
    end
  end

  defp fraction(p), do: p |> max(0.0) |> min(1.0) |> Float.round(4)
end
