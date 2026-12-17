defmodule CymphoWeb.Components.Rooms do
  @moduledoc """
  Shared primitives of the Rooms redesign: the task sheet (`/issues/:id`) and
  the Room, the private chat on an agent's page (`/agents/:id`).

  Markup and class names follow the approved mockup
  (`.superpowers/issue-redesign/v3/options/1/index.html`); `rooms.css` styles
  them and `rooms.js` drives the hooks named here (ScopedComposer,
  PrivateChatReturn). Pure: no database access and no assigns beyond the attrs.
  Not imported by `CymphoWeb.html_helpers`; callers `import` this module.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS

  import CymphoWeb.Components.R3, only: [r3_icon: 1, status_glyph: 1]

  ## ── Words, paths and keys ─────────────────────────────────────

  @doc """
  The stage of a task status: the glyph kind and the owner's word.
  `:progress` is the still half disc, never the spinning run glyph.
  """
  def stage(:backlog), do: %{kind: :idle, word: "Later"}
  def stage(:todo), do: %{kind: :idle, word: "To do"}
  def stage(:in_progress), do: %{kind: :progress, word: "In progress"}
  def stage(:in_review), do: %{kind: :waiting, word: "In review"}
  def stage(:blocked), do: %{kind: :stopped, word: "Blocked"}
  def stage(:done), do: %{kind: :done, word: "Done"}
  def stage(:cancelled), do: %{kind: :idle, word: "Cancelled"}

  @doc "Tile initials: two or more words give their first letters (ZK, E1); one word its first two (CE)."
  def initials(name) when is_binary(name) do
    case String.split(name, ~r/\s+/, trim: true) do
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      [first, second | _] -> String.upcase(String.first(first) <> String.first(second))
      [] -> "?"
    end
  end

  def initials(_name), do: "?"

  @doc """
  The `@handle` the wake mention parser accepts for a name ("Engineer 1" →
  "engineer-1"): lowercase, runs of non-alphanumerics become "-", trimmed of "-".
  """
  def mention_handle(name) do
    name
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  @doc "The Room of an agent; with a task, its back link returns to that task."
  def room_path(agent_id, issue_id \\ nil)
  def room_path(agent_id, nil), do: "/agents/#{agent_id}"
  def room_path(agent_id, issue_id), do: "/agents/#{agent_id}?task=#{issue_id}"

  @doc "The sessionStorage key of a composer draft, per company, user and scope."
  def draft_key(company_id, user_id, scope), do: "cy-draft:#{company_id}:#{user_id}:#{scope}"

  ## ── Inline text and tiles ─────────────────────────────────────

  attr :segs, :list,
    required: true,
    doc: "[{:text, s} | {:mono, s} | {:link, label, path}], rendered with no space between"

  @doc "Inline segments: plain text, a mono span, or an underlined navigate link."
  def segs(assigns) do
    ~H"""
    <.seg :for={seg <- @segs} seg={seg} />
    """
  end

  defp seg(%{seg: {:text, text}} = assigns) do
    assigns = assign(assigns, :text, text)
    ~H"{@text}"
  end

  defp seg(%{seg: {:mono, text}} = assigns) do
    assigns = assign(assigns, :text, text)
    ~H|<span class="mono">{@text}</span>|
  end

  defp seg(%{seg: {:link, label, path}} = assigns) do
    assigns = assign(assigns, label: label, path: path)
    ~H|<.link navigate={@path} class="ul">{@label}</.link>|
  end

  attr :status, :atom, required: true, doc: "the task status (Issue.status)"
  attr :class, :any, default: nil

  @doc "The stage glyph of a task status (`stage/1`); it never spins."
  def stage_glyph(assigns) do
    ~H"""
    <.status_glyph kind={stage(@status).kind} class={@class} />
    """
  end

  attr :name, :string, default: nil, doc: "the agent's name; the tile shows its initials"
  attr :size, :atom, default: :md, values: [:sm, :md, :xl]
  attr :ring, :boolean, default: false, doc: "the presence ring"
  attr :live, :boolean, default: false, doc: "the ring breathes (only while a run is running)"
  attr :none, :boolean, default: false, doc: "nobody: a dashed tile with no letters"
  attr :pause, :boolean, default: false, doc: "a pause icon instead of the letters"
  attr :class, :any, default: nil

  @doc "The monogram tile of an agent, with an optional presence ring. Decoration only."
  def tav(assigns) do
    ~H"""
    <span
      class={["tav", @size == :sm && "sm", @size == :xl && "xl", @none && "none", @class]}
      data-live={@live}
      data-i={!@none && !@pause && initials(@name)}
      aria-hidden="true"
    >
      <.r3_icon :if={@pause} name="i-pause" class="ico s16" /><i :if={@ring} class="tav-ring"></i>
    </span>
    """
  end

  attr :id, :string, default: "plate"
  attr :name, :string, default: nil, doc: "the tile's agent name"
  attr :tile, :atom, default: :agent, values: [:agent, :pause, :none]
  attr :live, :boolean, default: false, doc: "a run is running: the ring breathes"
  slot :line, required: true, doc: "the plate's one line (`p.pt`): `b` lead, then the rest"
  slot :tail, doc: "after the line: one Why? and pills"

  @doc """
  The execution plate (S6): the owner's tile with its presence ring, one line
  and the tail. A `:none` tile (nobody owns the task) has no ring.
  """
  def exec_plate(assigns) do
    ~H"""
    <div class="plate" id={@id}>
      <.tav
        name={@name}
        ring={@tile != :none}
        live={@live}
        none={@tile == :none}
        pause={@tile == :pause}
      />
      <p class="pt">{render_slot(@line)}</p>
      {render_slot(@tail)}
    </div>
    """
  end

  ## ── Why? ──────────────────────────────────────────────────────

  attr :controls, :string, required: true, doc: "the id of its `why_well/1`"

  attr :lines, :list,
    default: [],
    doc: "the well's lines; their modes decide the button's Simple/Advanced class"

  attr :variant, :atom,
    default: :plate,
    values: [:plate, :ticket],
    doc: ":plate draws `.why-b`, :ticket (a delivery ticket) draws `.dt-b`"

  @doc """
  The one "Why?" of a surface: toggles its well and its own `aria-expanded`.
  Renders nothing without lines; hidden in Simple when only Advanced lines
  exist, and in Advanced when only Simple lines exist.
  """
  def why_button(assigns) do
    assigns = assign(assigns, :mode_class, why_mode_class(assigns.lines))

    ~H"""
    <button
      :if={@lines != []}
      type="button"
      class={[(@variant == :ticket && "dt-b") || "why-b", @mode_class]}
      aria-controls={@controls}
      aria-expanded="false"
      phx-click={
        JS.toggle_attribute({"hidden", "hidden"}, to: "#" <> @controls)
        |> JS.toggle_attribute({"aria-expanded", "true", "false"})
      }
    >
      Why?<.r3_icon name="i-chev-down" class="ico" />
    </button>
    """
  end

  defp why_mode_class(lines) do
    modes = Enum.map(lines, & &1.mode)

    cond do
      Enum.any?(modes, &(&1 in [:both, :simple])) and
          Enum.any?(modes, &(&1 in [:both, :advanced])) ->
        nil

      Enum.any?(modes, &(&1 in [:both, :simple])) ->
        "ui-simple-only"

      true ->
        "ui-advanced-only"
    end
  end

  attr :id, :string, required: true

  attr :lines, :list,
    required: true,
    doc:
      "[%{segs: [seg], mode: :both | :simple | :advanced}] plus an optional `class` (e.g. \"pk\")"

  @doc "The recessed well a Why? opens: one list, each line classed by its mode. Nothing when empty."
  def why_well(assigns) do
    ~H"""
    <div :if={@lines != []} class="why" id={@id} hidden>
      <ul>
        <li :for={line <- @lines} class={[mode_class(line.mode), Map.get(line, :class)]}>
          <.segs segs={line.segs} />
        </li>
      </ul>
    </div>
    """
  end

  defp mode_class(:simple), do: "ui-simple-only"
  defp mode_class(:advanced), do: "ui-advanced-only"
  defp mode_class(:both), do: nil

  ## ── Inline confirm and popovers ───────────────────────────────

  attr :id, :string, required: true, doc: "the wrapper; the trigger is <id>-t, the group <id>-c"
  attr :label, :string, required: true, doc: "the trigger's word (Withdraw, Delete, Pause task)"
  attr :question, :string, required: true, doc: "the group's question (Withdraw?)"

  attr :confirm, JS,
    required: true,
    doc: "what Yes runs (a JS.push); nothing reaches the server before"

  attr :trigger_class, :string, default: "pd"
  attr :yes, :string, default: "Yes"
  attr :icon, :string, default: nil, doc: "a sprite icon before the trigger's label (i-pause)"

  @doc """
  Inline confirm (S10): the control turns into "{question} Yes · No" in place.
  JS commands only (never `window.confirm` or `data-confirm`). Yes runs
  `confirm` and restores the trigger; No restores it and focuses it. Escape
  inside the group presses No (rooms.js).
  """
  def inline_confirm(assigns) do
    ~H"""
    <span class="icw" id={@id}>
      <button
        type="button"
        id={@id <> "-t"}
        class={@trigger_class}
        phx-click={
          JS.set_attribute({"hidden", "hidden"})
          |> JS.remove_attribute("hidden", to: "#" <> @id <> "-c")
          |> JS.focus(to: "#" <> @id <> "-n")
        }
      >
        <.r3_icon :if={@icon} name={@icon} />{@label}
      </button>
      <span class="ic" id={@id <> "-c"} role="group" aria-label={@question} hidden>
        <b>{@question}</b>
        <button type="button" class="ic-y" phx-click={JS.concat(@confirm, restore_confirm(@id))}>
          {@yes}
        </button>
        <button
          type="button"
          class="ic-n"
          id={@id <> "-n"}
          phx-click={restore_confirm(@id) |> JS.focus(to: "#" <> @id <> "-t")}
        >
          No
        </button>
      </span>
    </span>
    """
  end

  defp restore_confirm(id) do
    JS.set_attribute({"hidden", "hidden"}, to: "#" <> id <> "-c")
    |> JS.remove_attribute("hidden", to: "#" <> id <> "-t")
  end

  attr :id, :string, required: true
  attr :label, :string, required: true, doc: "the popover's accessible name"
  attr :role, :string, default: "dialog", values: ~w(dialog menu listbox)

  attr :align, :atom,
    default: :start,
    values: [:start, :end],
    doc: "which trigger edge it hangs from"

  attr :open, :boolean, default: false, doc: "server-opened (driven by assigns)"

  attr :on_close, JS,
    default: nil,
    doc: "click-away and Escape; default `close_pop(id)` on Escape, `hide_pop(id)` on click-away"

  attr :trigger, :string,
    default: nil,
    doc: "the trigger's id: renders `data-open`, the encoded `open_pop(id, trigger)`"

  attr :class, :any, default: nil
  slot :inner_block, required: true

  @doc """
  The popover shell (S5, S9). It sits in a `.popw` beside its trigger, whose
  `aria-controls` names it. Client-opened pops use `open_pop/2`; server-opened
  ones pass `open` and an `on_close` that tells the server.

  With `trigger`, the pop carries `data-open`: the JS its trigger runs. A pop
  the server opens later (the `"rooms:open"` push, `%{id: pop_id}`) runs it
  through `liveSocket.execJS` in rooms.js, since a patch keeps JS-set `hidden`.

  By default Escape returns focus to the trigger (`close_pop/2`); a click away
  leaves focus where the click put it (`hide_pop/2`).
  """
  def pop(assigns) do
    assigns =
      assign(assigns,
        escape: assigns.on_close || close_pop(assigns.id),
        click_away: assigns.on_close || hide_pop(assigns.id)
      )

    ~H"""
    <div
      id={@id}
      class={["pop", @class]}
      role={@role}
      aria-label={@label}
      data-align={Atom.to_string(@align)}
      hidden={!@open}
      data-open={@trigger && open_pop(@id, @trigger)}
      phx-click-away={@click_away}
      phx-window-keydown={@escape}
      phx-key="Escape"
      phx-mounted={@open && JS.focus_first()}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  Opens the popover `id` from the trigger `trigger_id`: shows it, marks the
  trigger expanded and focuses its first control (a `.po` or the search input).
  """
  def open_pop(js \\ %JS{}, id, trigger_id) do
    js
    |> JS.remove_attribute("hidden", to: "#" <> id)
    |> JS.set_attribute({"aria-expanded", "true"}, to: "#" <> trigger_id)
    |> JS.focus_first(to: "#" <> id)
  end

  @doc """
  Closes the popover `id` and returns focus to its open trigger (the one still
  `aria-expanded="true"`), then hides it like `hide_pop/2`. A selector, not the
  focus stack: every pop's window Escape runs on every Escape, and a hidden
  pop's trigger is collapsed, so only the open pop moves focus.
  """
  def close_pop(js \\ %JS{}, id) do
    js
    |> JS.focus(to: ~s([aria-controls="#{id}"][aria-expanded="true"]))
    |> hide_pop(id)
  end

  @doc "Hides the popover `id` and marks every trigger that controls it collapsed; focus stays."
  def hide_pop(js \\ %JS{}, id) do
    js
    |> JS.set_attribute({"hidden", "hidden"}, to: "#" <> id)
    |> JS.set_attribute({"aria-expanded", "false"}, to: ~s([aria-controls="#{id}"]))
  end

  ## ── Composer, task reference, private chat pill ───────────────

  attr :id, :string, required: true, doc: "the form's id"
  attr :scope, :string, required: true, doc: "\"task:<uuid>\" | \"chat:<uuid>\""
  attr :draft_key, :string, required: true, doc: "`draft_key/3`: where the hook keeps the draft"
  attr :event, :string, required: true, doc: "phx-submit"
  attr :name, :string, default: "body", doc: "the textarea's field name"
  attr :textarea_id, :string, default: nil, doc: "default <id>-i"

  attr :badge, :map,
    required: true,
    doc: "%{kind: :task, text: \"LLM-7\"} (mono id) | %{kind: :agent, name: \"CEO\"} (tile)"

  attr :placeholder, :string, default: nil
  attr :label, :string, required: true, doc: "the textarea's aria-label"
  attr :verb, :string, required: true, doc: "the send button (Post, Send)"
  attr :hint, :string, default: nil, doc: "the line under the box: who sees it, what it does"
  attr :lock, :boolean, default: false, doc: "a lock icon before the hint (private chat)"
  attr :shortcut, :boolean, default: false, doc: "the `m` key focuses the textarea"
  attr :mentions, :list, default: [], doc: "[%{handle, name, initials}] for the @ picker"
  attr :rest, :global
  slot :extra, doc: "after the ⌘↵ hint (a Templates pill)"

  @doc """
  The scoped composer (S1). The ScopedComposer hook grows the box, keeps the
  draft under `draft_key`, submits on ⌘↵ and clears on `composer:sent` for its
  scope. The server never renders the textarea's value (`phx-update="ignore"`).
  """
  def scoped_composer(assigns) do
    assigns = assign(assigns, :textarea_id, assigns.textarea_id || assigns.id <> "-i")

    ~H"""
    <form
      id={@id}
      class="cmp"
      data-composer
      data-scope={@scope}
      data-draft-key={@draft_key}
      data-mentions={@mentions != [] && Jason.encode!(@mentions)}
      phx-submit={@event}
      phx-hook="ScopedComposer"
      phx-mounted={JS.ignore_attributes(["data-has-text"])}
      {@rest}
    >
      <div class="cmp-b">
        <span :if={@badge.kind == :task} class="sc mono" aria-hidden="true">{@badge.text}</span>
        <span
          :if={@badge.kind == :agent}
          class="sc tav"
          data-i={initials(@badge.name)}
          aria-hidden="true"
        >
        </span>
        <textarea
          id={@textarea_id}
          name={@name}
          rows="1"
          phx-update="ignore"
          aria-label={@label}
          placeholder={@placeholder}
          data-room-shortcut={@shortcut}
        ></textarea>
        <button type="submit" class="snd">{@verb}</button>
      </div>
      <p class="cmp-h">
        <.r3_icon :if={@lock} name="i-lock" class="ico" />
        <span :if={@hint}>{@hint}</span>
        <kbd>⌘↵</kbd>
        {render_slot(@extra)}
      </p>
    </form>
    """
  end

  attr :ref, :map,
    required: true,
    doc:
      "%{identifier, title, status, href} plus optional next (string | :priority | nil), for_you (integer), priority (atom), extra (Advanced line)"

  attr :class, :any, default: nil

  @doc """
  A live task reference (S4): a stub (id, stage) torn from the body (title,
  next). The next line is the "N for you" chip, else the priority bars and
  word (`next: :priority`), else the text. Desk tickets and sub-task rows.
  """
  def task_ref(assigns) do
    ref = assigns.ref

    assigns =
      assign(assigns,
        stage: stage(ref.status),
        next: Map.get(ref, :next),
        for_you: Map.get(ref, :for_you) || 0,
        priority: Map.get(ref, :priority),
        extra: Map.get(ref, :extra)
      )

    ~H"""
    <.link navigate={@ref.href} class={["tkt", @class]} data-t={@ref.identifier}>
      <span class="tk-s">
        <span class="tk-id mono">{@ref.identifier}</span>
        <span class="tk-st"><.stage_glyph status={@ref.status} />{@stage.word}</span>
      </span>
      <span class="tk-b">
        <span class="tk-t">{@ref.title}</span>
        <span :if={@for_you > 0} class="tk-n"><span class="fy">{@for_you} for you</span></span>
        <span :if={@for_you <= 0 && @next == :priority && @priority} class="tk-n">
          <span class="pri" aria-hidden="true"><i
              :for={n <- 1..4}
              class={n <= priority_bars(@priority) && "on"}
            ></i></span>{priority_word(@priority)}
        </span>
        <span :if={@for_you <= 0 && is_binary(@next)} class="tk-n">{@next}</span>
        <span :if={@extra} class="tk-x mono ui-advanced-only">{@extra}</span>
      </span>
    </.link>
    """
  end

  defp priority_bars(:critical), do: 4
  defp priority_bars(:high), do: 3
  defp priority_bars(:medium), do: 2
  defp priority_bars(_priority), do: 1

  defp priority_word(priority), do: priority |> to_string() |> String.capitalize()

  attr :agent, :map, required: true, doc: "%{id, name}: the task's owner agent"
  attr :issue, :map, required: true, doc: "%{id}: the task"

  @doc """
  The task inspector's "Private chat" pill: opens the owner's Room for this
  task. `m` follows it; PrivateChatReturn restores scroll and focus on return.
  """
  def private_chat_pill(assigns) do
    ~H"""
    <.link
      navigate={room_path(@agent.id, @issue.id)}
      id="ow-chat"
      class="msgb"
      data-room-shortcut
      data-issue-id={@issue.id}
      aria-keyshortcuts="m"
      title={"Only you and #{@agent.name} (m)"}
      phx-hook="PrivateChatReturn"
    >
      <.r3_icon name="i-lock" class="ico" />Private chat
    </.link>
    """
  end
end
