defmodule CymphoWeb.Components.R3 do
  @moduledoc """
  Shared function components of the r3 "Paper & Ink" design.

  Markup and class names reproduce the approved mockups' builders
  (`ui-redesign/v5/notes/r3-src/build.py`), so `assets/css/r3.css` styles them
  unchanged. Copy is always passed in, never written here, except the fixed
  words of the shell tools (Search, New task, Settings) and the own-answer row.

  The page's one primary (`primary_pill/1`) lives only on the resolution card
  (`ink_card/1`), inside `ink_foot/1`.
  """
  use Phoenix.Component

  # The icon sprite (build.py `_SYMBOLS` and `_EXTRA`): rendered once by the root layout.
  @symbols ~S|<symbol id="i-home" viewBox="0 0 20 20"><path d="M3.5 8.75 10 3.5l6.5 5.25v6.75a1 1 0 0 1-1 1H12v-4.25H8v4.25H4.5a1 1 0 0 1-1-1z"/></symbol>
<symbol id="i-inbox" viewBox="0 0 20 20"><path d="M3.25 11.25 5.1 4.6a1 1 0 0 1 .96-.73h7.88a1 1 0 0 1 .96.73l1.85 6.65v3.9a1 1 0 0 1-1 1H4.25a1 1 0 0 1-1-1z"/><path d="M3.25 11.25h3.6l.9 1.9h4.5l.9-1.9h3.6"/></symbol>
<symbol id="i-tasks" viewBox="0 0 20 20"><rect x="3.5" y="3.5" width="13" height="13" rx="3.25"/><path d="m7 10.1 2.1 2.1L13.2 8"/></symbol>
<symbol id="i-team" viewBox="0 0 20 20"><circle cx="8" cy="7" r="2.75"/><path d="M3.1 16c.6-2.5 2.5-3.9 4.9-3.9s4.3 1.4 4.9 3.9"/><path d="M13.4 4.5a2.6 2.6 0 0 1 0 5M15 12.5c1.15.55 1.95 1.6 2.3 3.2"/></symbol>
<symbol id="i-spend" viewBox="0 0 20 20"><ellipse cx="10" cy="5.75" rx="5.75" ry="2.5"/><path d="M4.25 5.75v4.25c0 1.4 2.6 2.5 5.75 2.5s5.75-1.1 5.75-2.5V5.75"/><path d="M4.25 10v4.25c0 1.4 2.6 2.5 5.75 2.5s5.75-1.1 5.75-2.5V10"/></symbol>
<symbol id="i-settings" viewBox="0 0 20 20"><path d="M3.5 6.25h7.25M14.75 6.25h1.75M3.5 13.75h1.75M9.25 13.75h7.25"/><circle cx="12.75" cy="6.25" r="2"/><circle cx="7.25" cy="13.75" r="2"/></symbol>
<symbol id="i-search" viewBox="0 0 20 20"><circle cx="9" cy="9" r="5.25"/><path d="m13 13 3.5 3.5"/></symbol>
<symbol id="i-plus" viewBox="0 0 20 20"><path d="M10 4.75v10.5M4.75 10h10.5"/></symbol>
<symbol id="i-chev-down" viewBox="0 0 20 20"><path d="m6 8 4 4 4-4"/></symbol>
<symbol id="i-chev-left" viewBox="0 0 20 20"><path d="m12 5-5 5 5 5"/></symbol>
<symbol id="i-chev-updown" viewBox="0 0 20 20"><path d="m7 7.75 3-3 3 3M7 12.25l3 3 3-3"/></symbol>
<symbol id="i-arrow-right" viewBox="0 0 20 20"><path d="M4.75 10h10.5M10.75 5.5 15.25 10l-4.5 4.5"/></symbol>
<symbol id="i-arrow-left" viewBox="0 0 20 20"><path d="M15.25 10H4.75M9.25 5.5 4.75 10l4.5 4.5"/></symbol>
<symbol id="i-external" viewBox="0 0 20 20"><path d="M7 13 13.25 6.75M8 6.75h5.25V12"/></symbol>
<symbol id="i-question" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7"/><path d="M8 8.1a2 2 0 1 1 2.85 1.8c-.55.27-.85.75-.85 1.35v.3"/><path d="M10 14h.01" stroke-width="2"/></symbol>
<symbol id="i-doc-check" viewBox="0 0 20 20"><path d="M5.5 3.25h5.75l3.25 3.25v10.25h-9z"/><path d="M11.25 3.25V6.5h3.25"/><path d="m7.75 12 1.6 1.6 2.9-3.1"/></symbol>
<symbol id="i-shield" viewBox="0 0 20 20"><path d="M10 2.75 4.25 5v4.4c0 3.5 2.45 6.2 5.75 7.6 3.3-1.4 5.75-4.1 5.75-7.6V5z"/><path d="m7.6 10 1.65 1.65 3.15-3.4"/></symbol>
<symbol id="i-pencil" viewBox="0 0 20 20"><path d="M12.6 4.6a1.6 1.6 0 0 1 2.3 2.3l-8 8-3.15.85.85-3.15z"/><path d="m11.4 5.8 2.3 2.3"/></symbol>
<symbol id="i-check" viewBox="0 0 20 20"><path d="m5.75 10.25 2.75 2.75 5.75-6"/></symbol>
<symbol id="g-work" viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.5" stroke-opacity=".28"/><path d="M6 1.5A4.5 4.5 0 0 1 10.5 6"/></symbol>
<symbol id="g-half" viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.5"/><path d="M6 1.5a4.5 4.5 0 0 1 0 9z" fill="currentColor" stroke="none"/></symbol>
<symbol id="g-wait" viewBox="0 0 12 12"><circle cx="6" cy="6" r="3.75" fill="currentColor" stroke="none"/></symbol>
<symbol id="g-stop" viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.5"/><path d="m4.3 4.3 3.4 3.4M7.7 4.3 4.3 7.7"/></symbol>
<symbol id="g-done" viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.5"/><path d="m4.1 6.1 1.35 1.35L8 4.8"/></symbol>
<symbol id="g-idle" viewBox="0 0 12 12"><circle cx="6" cy="6" r="4.5"/></symbol>
<symbol id="i-stop" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7"/><path d="m7.5 7.5 5 5M12.5 7.5l-5 5"/></symbol>
<symbol id="i-halt" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7"/><rect x="7.6" y="7.6" width="4.8" height="4.8" rx="1"/></symbol>
<symbol id="i-filter" viewBox="0 0 20 20"><path d="M3.75 6h12.5M6 10h8M8.25 14h3.5"/></symbol>
<symbol id="i-low" viewBox="0 0 20 20"><rect x="2.75" y="6.25" width="12.5" height="7.5" rx="2"/><path d="M17.25 8.75v2.5M6 8.9v2.2"/></symbol>
<symbol id="i-pause" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7"/><path d="M8.25 7.6v4.8M11.75 7.6v4.8"/></symbol>
<symbol id="i-alert" viewBox="0 0 20 20"><circle cx="10" cy="10" r="7"/><path d="M10 6.6v4.1"/><path d="M10 13.4h.01" stroke-width="2"/></symbol>
<symbol id="i-term" viewBox="0 0 20 20"><rect x="3" y="4.25" width="14" height="11.5" rx="2.5"/><path d="m6.6 8.4 1.9 1.7-1.9 1.7M10.6 11.9h3"/></symbol>
<symbol id="i-chev-right" viewBox="0 0 20 20"><path d="m8 5 5 5-5 5"/></symbol>
<symbol id="i-x" viewBox="0 0 20 20"><path d="m5.75 5.75 8.5 8.5M14.25 5.75l-8.5 8.5"/></symbol>
<symbol id="i-more" viewBox="0 0 20 20"><path d="M5 10h.01M10 10h.01M15 10h.01" stroke-width="2.5"/></symbol>
<symbol id="i-minus" viewBox="0 0 20 20"><path d="M4.75 10h10.5"/></symbol>
<symbol id="i-ok" viewBox="0 0 20 20"><circle cx="10" cy="10" r="6.75"/><path d="m7.4 10.1 1.8 1.8 3.5-3.7"/></symbol>
<symbol id="i-info" viewBox="0 0 20 20"><circle cx="10" cy="10" r="6.75"/><path d="M10 9.25v4"/><path d="M10 6.75h.01" stroke-width="2"/></symbol>
<symbol id="i-bolt" viewBox="0 0 20 20"><path d="M11.25 2.75 4.75 11h5l-1 6.25L15.25 9h-5z"/></symbol>
<symbol id="i-orbit" viewBox="0 0 20 20"><circle cx="10" cy="10" r="2"/><ellipse cx="10" cy="10" rx="7.5" ry="3.3" transform="rotate(-30 10 10)"/></symbol>
<symbol id="i-spark" viewBox="0 0 20 20"><path d="M10 3.25 11.6 8.4l5.15 1.6-5.15 1.6L10 16.75 8.4 11.6 3.25 10 8.4 8.4z"/></symbol>
<symbol id="i-layers" viewBox="0 0 20 20"><path d="M10 3.5 3.5 7 10 10.5 16.5 7z"/><path d="m3.5 10.25 6.5 3.5 6.5-3.5"/><path d="m3.5 13.5 6.5 3.5 6.5-3.5"/></symbol>
<symbol id="i-tool" viewBox="0 0 20 20"><path d="M13.25 3.5a3.5 3.5 0 0 0-3.3 4.65L3.9 14.2a1.5 1.5 0 0 0 2.12 2.12l6.05-6.05a3.5 3.5 0 0 0 4.43-4.42l-2 2-1.85-.35-.35-1.85z"/></symbol>
<symbol id="i-gauge" viewBox="0 0 20 20"><path d="M3.75 14a6.25 6.25 0 1 1 12.5 0"/><path d="m10 14 3-4"/><path d="M10 14h.01" stroke-width="2.4"/></symbol>
<symbol id="i-coin" viewBox="0 0 20 20"><circle cx="10" cy="10" r="6.75"/><path d="M12.1 7.9c-.4-.8-1.2-1.15-2.1-1.15-1.2 0-2.1.65-2.1 1.6s.9 1.35 2.1 1.6 2.1.65 2.1 1.6-.9 1.7-2.1 1.7c-.9 0-1.75-.4-2.1-1.2M10 5.5v1.25M10 13.25v1.25"/></symbol>
<symbol id="i-key" viewBox="0 0 20 20"><circle cx="7" cy="12.75" r="3.25"/><path d="m9.4 10.35 6.35-6.35M13.5 6.25l2 2"/></symbol>
<symbol id="i-env" viewBox="0 0 20 20"><path d="M7 4.25C5.5 4.25 5.5 5.75 5.5 7s-.75 2.5-1.75 3c1 .5 1.75 1.75 1.75 3s0 2.75 1.5 2.75M13 4.25c1.5 0 1.5 1.5 1.5 2.75s.75 2.5 1.75 3c-1 .5-1.75 1.75-1.75 3s0 2.75-1.5 2.75"/></symbol>
<symbol id="i-id" viewBox="0 0 20 20"><rect x="3" y="4.5" width="14" height="11" rx="2.5"/><circle cx="7.75" cy="9.25" r="1.75"/><path d="M5.25 13.25c.45-1.2 1.4-1.85 2.5-1.85s2.05.65 2.5 1.85M12 8.5h2.5M12 11.25h2.5"/></symbol>
<symbol id="i-doc" viewBox="0 0 20 20"><path d="M5.5 3.25h5.75l3.25 3.25v10.25h-9z"/><path d="M11.25 3.25V6.5h3.25M7.75 10h4.5M7.75 12.75h3"/></symbol>
<symbol id="i-star" viewBox="0 0 20 20"><path d="m10 3.5 1.95 4.05 4.45.55-3.25 3.05.85 4.4L10 13.4l-4 2.15.85-4.4L3.6 8.1l4.45-.55z"/></symbol>
<symbol id="i-file" viewBox="0 0 20 20"><path d="M5.5 3.25h5.75l3.25 3.25v10.25h-9z"/><path d="M11.25 3.25V6.5h3.25"/></symbol>
<symbol id="i-globe" viewBox="0 0 20 20"><circle cx="10" cy="10" r="6.75"/><path d="M3.25 10h13.5M10 3.25c2.1 2.2 2.1 11.3 0 13.5M10 3.25c-2.1 2.2-2.1 11.3 0 13.5"/></symbol>
<symbol id="i-plug" viewBox="0 0 20 20"><path d="M7.25 3.25v3.5M12.75 3.25v3.5M5.25 6.75h9.5v2.5a4.75 4.75 0 0 1-9.5 0z"/><path d="M10 14v2.75"/></symbol>
<symbol id="i-cursor" viewBox="0 0 20 20"><path d="m5 3.75 10.25 5.5-4.5 1.25-1.75 4.5z"/><path d="m10.75 10.5 4 4"/></symbol>
<symbol id="i-hub" viewBox="0 0 20 20"><circle cx="10" cy="10" r="2"/><circle cx="4.5" cy="5" r="1.5"/><circle cx="15.5" cy="5" r="1.5"/><circle cx="10" cy="16.25" r="1.5"/><path d="m5.75 6.1 2.85 2.6M14.25 6.1l-2.85 2.6M10 12v2.75"/></symbol>
<symbol id="i-chat" viewBox="0 0 20 20"><path d="M4 5.25a1.5 1.5 0 0 1 1.5-1.5h9a1.5 1.5 0 0 1 1.5 1.5v6.5a1.5 1.5 0 0 1-1.5 1.5H9l-3.5 3v-3h0A1.5 1.5 0 0 1 4 11.75z"/></symbol>
<symbol id="i-cmd" viewBox="0 0 20 20"><path d="m4.5 6 4 4-4 4M10.5 14.5h5"/></symbol>
<symbol id="i-send" viewBox="0 0 20 20"><path d="M3.5 10h8.5M8.75 6.5 12.25 10l-3.5 3.5"/><rect x="13.5" y="4.75" width="3" height="10.5" rx="1.5"/></symbol>
<symbol id="i-store" viewBox="0 0 20 20"><path d="M3.75 7.5 5 3.75h10l1.25 3.75"/><path d="M3.75 7.5h12.5v1a2.1 2.1 0 0 1-4.15 0 2.1 2.1 0 0 1-4.2 0 2.1 2.1 0 0 1-4.15 0z"/><path d="M5 10.25v6h10v-6"/></symbol>
<symbol id="i-lock" viewBox="0 0 20 20"><rect x="5" y="9" width="10" height="7.5" rx="2"/><path d="M7 9V6.75a3 3 0 0 1 6 0V9"/></symbol>
<symbol id="i-play" viewBox="0 0 20 20"><path d="M7 5v10l8-5z"/></symbol>
<symbol id="i-sliders" viewBox="0 0 20 20"><path d="M4 6h7M15 6h1M4 14h1M9 14h7"/><circle cx="13" cy="6" r="2"/><circle cx="7" cy="14" r="2"/></symbol>
<symbol id="i-refresh" viewBox="0 0 20 20"><path d="M4.5 9.5a5.5 5.5 0 0 1 10.1-3.1M15.5 10.5a5.5 5.5 0 0 1-10.1 3.1"/><path d="M14.75 3.5v3h-3M5.25 16.5v-3h3"/></symbol>
<symbol id="i-flask" viewBox="0 0 20 20"><path d="M8 3.5h4M8.75 3.5v4.25L4.6 14.6a1.3 1.3 0 0 0 1.1 1.9h8.6a1.3 1.3 0 0 0 1.1-1.9l-4.15-6.85V3.5"/><path d="M6.4 12.25h7.2"/></symbol>
<symbol id="i-ext" viewBox="0 0 20 20"><path d="M7 13 13.25 6.75M8 6.75h5.25V12"/></symbol>
<symbol id="i-grid" viewBox="0 0 20 20"><rect x="3.5" y="3.5" width="5" height="5" rx="1.4"/><rect x="11.5" y="3.5" width="5" height="5" rx="1.4"/><rect x="3.5" y="11.5" width="5" height="5" rx="1.4"/><rect x="11.5" y="11.5" width="5" height="5" rx="1.4"/></symbol>|

  # File glyphs are inlined, not <use>d: their token colours come from .cy-r3 selectors,
  # which cannot reach a <use> shadow tree (build.py F_DOC / F_CODE).
  @file_doc ~S|<svg class="file" viewBox="0 0 34 42" aria-hidden="true"><path class="fp" d="M4 1.5h17.5L31.5 11.5V38a2.5 2.5 0 0 1-2.5 2.5H4A2.5 2.5 0 0 1 1.5 38V4A2.5 2.5 0 0 1 4 1.5z" stroke-width="1.2"/><path class="ff" d="M21.5 1.5v7.5a2.5 2.5 0 0 0 2.5 2.5h7.5" stroke-width="1.2"/><path class="fm" d="M8 19h12M8 24h17M8 29h14" stroke-width="2" stroke-linecap="round"/></svg>|
  @file_code ~S|<svg class="file" viewBox="0 0 34 42" aria-hidden="true"><path class="fp" d="M4 1.5h17.5L31.5 11.5V38a2.5 2.5 0 0 1-2.5 2.5H4A2.5 2.5 0 0 1 1.5 38V4A2.5 2.5 0 0 1 4 1.5z" stroke-width="1.2"/><path class="ff" d="M21.5 1.5v7.5a2.5 2.5 0 0 0 2.5 2.5h7.5" stroke-width="1.2"/><path class="fm" d="m12.5 21-4 4 4 4M20.5 21l4 4-4 4M17.75 19.5l-2 11" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>|

  @status %{
    working: {"g-work", "c-work"},
    progress: {"g-half", "c-work"},
    waiting: {"g-wait", "c-wait"},
    stopped: {"g-stop", "c-stop"},
    done: {"g-done", "c-done"},
    idle: {"g-idle", "c-idle"}
  }

  @ticks 60

  ## ── Icons and status ──────────────────────────────────────────

  @doc "The inline icon sprite every `r3_icon/1` and `status_glyph/1` points at."
  def r3_sprite(assigns) do
    assigns = assign(assigns, :symbols, Phoenix.HTML.raw(@symbols))

    ~H"""
    <svg class="sprite" aria-hidden="true" focusable="false">{@symbols}</svg>
    """
  end

  attr :name, :string, required: true
  attr :class, :string, default: "ico s16"

  def r3_icon(assigns) do
    ~H"""
    <svg class={@class} aria-hidden="true"><use href={"#" <> @name} /></svg>
    """
  end

  attr :kind, :atom,
    required: true,
    values: [:working, :progress, :waiting, :stopped, :done, :idle],
    doc: ":progress is the still half disc of an In progress stage (g-half)"

  attr :big, :boolean, default: false
  attr :color, :boolean, default: true, doc: "false leaves the colour to the container"
  attr :class, :any, default: nil, doc: "extra classes on the svg"

  @doc "Status shape (spec §1.5). Working spins; every other state is still."
  def status_glyph(assigns) do
    {symbol, colour} = Map.fetch!(@status, assigns.kind)
    assigns = assign(assigns, symbol: symbol, colour: colour)

    ~H"""
    <svg
      class={["g", @big && "lg", @color && @colour, @kind == :working && "spin", @class]}
      viewBox="0 0 12 12"
      aria-hidden="true"
    >
      <use href={"#" <> @symbol} />
    </svg>
    """
  end

  attr :kind, :atom,
    required: true,
    values: [:working, :progress, :waiting, :stopped, :done, :idle]

  attr :word, :string, required: true
  attr :big, :boolean, default: false

  @doc "Glyph + word; the word takes its colour from the container."
  def status_word(assigns) do
    ~H"""
    <.status_glyph kind={@kind} big={@big} />{@word}
    """
  end

  ## ── Page frame ────────────────────────────────────────────────

  attr :page, :string, required: true, doc: "data-page, the hook for page CSS"
  attr :kind, :atom, default: :root, values: [:root, :deep]
  attr :title, :string, default: nil, doc: "root pages: the H1"
  attr :parent, :any, default: nil, doc: "deep pages: {href, label} of the breadcrumb parent"

  attr :parent_mono, :boolean,
    default: false,
    doc: "deep pages: the parent label in mono (a task id)"

  attr :current, :string, default: nil, doc: "deep pages: the last breadcrumb item"
  attr :current_mono, :boolean, default: false
  attr :from, :any, default: nil, doc: "{path, label} from CymphoWeb.UserAuth.safe_from/1"
  attr :tray, :boolean, default: true, doc: "false renders the body straight in the frame"
  attr :tray_class, :string, default: nil
  attr :rest, :global

  slot :aside, doc: "root pages: the two-tone aside after the H1"

  slot :header_end,
    doc:
      "controls at the header's end: a view switch or a Hire pill (root), a task menu (deep, before the phone tools)"

  slot :head, doc: "deep pages: the page's own header block (H1, chips) above the tray"
  slot :inner_block, required: true

  @doc """
  The page frame: a sticky context header and the tray. A root page's header is
  its H1; a deep page's header is the breadcrumb, "Back to …" when it was opened
  from somewhere other than its parent (N5), and the phone tools.
  """
  def page_frame(assigns) do
    assigns = assign(assigns, :back, back_link(assigns.from, assigns.parent))

    ~H"""
    <div class="frame" data-page={@page} {@rest}>
      <header :if={@kind == :root} class="ctx" data-ctx="root">
        <div class="ctx-title">
          <h1 class="h1">{@title}</h1>
          <p :if={@aside != []} class="h1-aside">{render_slot(@aside)}</p>
        </div>
        <div :if={@header_end != []} class="ctx-end">{render_slot(@header_end)}</div>
      </header>
      <header :if={@kind == :deep} class="ctx" data-ctx="deep">
        <.link :if={@back} class="from" navigate={elem(@back, 0)}>
          <.r3_icon name="i-chev-left" />{elem(@back, 1)}
        </.link>
        <nav class="crumb" aria-label="Breadcrumb">
          <ol>
            <li>
              <.link class="back" navigate={elem(@parent, 0)} phx-no-format>
                <.r3_icon name="i-chev-left" /><span :if={@parent_mono} class="mono">{elem(@parent, 1)}</span>{if !@parent_mono, do: elem(@parent, 1)}
              </.link>
              <span class="sep" aria-hidden="true">›</span>
            </li>
            <li><span class={@current_mono && "mono"} aria-current="page">{@current}</span></li>
          </ol>
        </nav>
        <.link :if={@back} class="ret" navigate={elem(@back, 0)}>
          <.r3_icon name="i-arrow-left" /><span>Back to {elem(@back, 1)}</span>
        </.link>
        <div :if={@header_end != []} class="ctx-end">{render_slot(@header_end)}</div>
        <.ctx_tools />
      </header>
      {render_slot(@head)}
      <%= if @tray do %>
        <div class={["tray", @tray_class]}>{render_slot(@inner_block)}</div>
      <% else %>
        {render_slot(@inner_block)}
      <% end %>
    </div>
    """
  end

  defp back_link({path, _label} = from, {parent_path, _}) when path != parent_path, do: from
  defp back_link({_path, _label} = from, nil), do: from
  defp back_link(_from, _parent), do: nil

  # Deep pages have no phone top bar, so their header keeps Search, New task and Settings.
  defp ctx_tools(assigns) do
    ~H"""
    <div class="ctx-tools">
      <.link class="ib" navigate="/search" aria-label="Search">
        <.r3_icon name="i-search" class="ico" />
      </.link>
      <a class="ib new" href="/issues/new" data-quick-create-trigger aria-label="New task">
        <.r3_icon name="i-plus" class="ico" />
      </a>
      <a class="ib" href="/settings" aria-label="Settings">
        <.r3_icon name="i-settings" class="ico" />
      </a>
    </div>
    """
  end

  ## ── The Next step pair ────────────────────────────────────────

  attr :id, :string, default: "ns-", doc: "id prefix; the problem card's title id is <id>t"
  attr :rest, :global, doc: "data-testid, aria-* on the section"
  slot :problem, required: true
  slot :resolution

  @doc "The Next step: the problem card and its resolution card. A lone problem spans both columns."
  def next_step(assigns) do
    ~H"""
    <section class="next" aria-labelledby={@id <> "t"} {@rest}>
      {render_slot(@problem)}{render_slot(@resolution)}
    </section>
    """
  end

  attr :title, :string, required: true
  attr :title_id, :string, default: "ns-t"
  attr :class, :any, default: nil
  slot :eyebrow, required: true
  slot :inner_block
  slot :foot, doc: "the card's footer line (.pf): the object link and its context"

  def problem_card(assigns) do
    ~H"""
    <article class={["paper", @class]}>
      <p class="eyebrow">{render_slot(@eyebrow)}</p>
      <h2 class="nt" id={@title_id}>{@title}</h2>
      {render_slot(@inner_block)}
      <div :if={@foot != []} class="pf">{render_slot(@foot)}</div>
    </article>
    """
  end

  attr :heading, :string, default: nil
  attr :heading_id, :string, default: "ns-i"

  attr :form, :string,
    default: nil,
    doc: "renders the card as this form (its aria-label), without a heading"

  attr :rest, :global, include: ~w(action method)
  slot :inner_block, required: true

  @doc "The resolution card: the inverse surface holding what the one primary does."
  def ink_card(%{form: form} = assigns) when is_binary(form) do
    ~H"""
    <form class="ink" aria-label={@form} {@rest}>
      {render_slot(@inner_block)}
    </form>
    """
  end

  def ink_card(assigns) do
    ~H"""
    <article class="ink" aria-labelledby={@heading && @heading_id} {@rest}>
      <h3 :if={@heading} class="ink-h" id={@heading_id}>{@heading}</h3>
      {render_slot(@inner_block)}
    </article>
    """
  end

  attr :rows, :list, required: true, doc: "[{status kind, text}], one per effect"

  def consequences(assigns) do
    ~H"""
    <ul class="conseq">
      <li :for={{kind, text} <- @rows}>
        <.status_glyph kind={kind} big color={false} /><span>{text}</span>
      </li>
    </ul>
    """
  end

  slot :inner_block, required: true

  def ink_note(assigns) do
    ~H"""
    <p class="ink-note">{render_slot(@inner_block)}</p>
    """
  end

  attr :verb, :string, default: nil, doc: "the ⌘↵ hint's verb; nil hides the hint"
  slot :secondary
  slot :primary, required: true

  @doc "The resolution card's footer: the ⌘↵ hint, one secondary, then the primary."
  def ink_foot(assigns) do
    ~H"""
    <div class="ink-f">
      <span :if={@verb} class="kh"><kbd>⌘</kbd><kbd>↵</kbd><span>to {@verb}</span></span>
      {render_slot(@secondary)}{render_slot(@primary)}
    </div>
    """
  end

  ## ── Buttons and links ─────────────────────────────────────────

  attr :type, :string, default: "button"
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :rest, :global, include: ~w(disabled form name value method)
  slot :inner_block, required: true

  @doc "The page's one primary (S2): a pill with a nested arrow nub. With a link it navigates (S7)."
  def primary_pill(assigns) do
    # phx-disable-with swaps the button's text and drops the arrow nub, so it is
    # ignored here. LiveView's in-flight lock (and form disable) still blocks a
    # second click; the .pw busy rule in r3.css shows it.
    assigns = update(assigns, :rest, &Map.delete(&1, :"phx-disable-with"))

    ~H"""
    <%= if link?(assigns) do %>
      <.link class="pw" navigate={@navigate} patch={@patch} href={@href} {@rest}>
        {render_slot(@inner_block)}<span class="nub"><.r3_icon name="i-arrow-right" /></span>
      </.link>
    <% else %>
      <button class="pw" type={@type} {@rest}>
        {render_slot(@inner_block)}<span class="nub"><.r3_icon name="i-arrow-right" /></span>
      </button>
    <% end %>
    """
  end

  attr :type, :string, default: "button"
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :rest, :global, include: ~w(disabled form name value method)
  slot :inner_block, required: true

  @doc "Secondary pill: every action that is not the page's one primary."
  def pill(assigns) do
    ~H"""
    <%= if link?(assigns) do %>
      <.link class="pl" navigate={@navigate} patch={@patch} href={@href} {@rest}>
        {render_slot(@inner_block)}
      </.link>
    <% else %>
      <button class="pl" type={@type} {@rest}>{render_slot(@inner_block)}</button>
    <% end %>
    """
  end

  attr :type, :string, default: "button"
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :rest, :global, include: ~w(disabled form name value method)
  slot :inner_block, required: true

  @doc "Secondary action on the resolution card."
  def ghost_pill(assigns) do
    ~H"""
    <%= if link?(assigns) do %>
      <.link class="pd" navigate={@navigate} patch={@patch} href={@href} {@rest}>
        {render_slot(@inner_block)}
      </.link>
    <% else %>
      <button class="pd" type={@type} {@rest}>{render_slot(@inner_block)}</button>
    <% end %>
    """
  end

  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :arrow, :boolean, default: true
  attr :rest, :global
  slot :inner_block, required: true

  @doc "Tertiary text link (\"Open Inbox →\")."
  def text_link(assigns) do
    ~H"""
    <.link class="lnk" navigate={@navigate} patch={@patch} href={@href} {@rest}>
      {render_slot(@inner_block)}<.r3_icon :if={@arrow} name="i-arrow-right" />
    </.link>
    """
  end

  defp link?(assigns), do: Enum.any?([assigns.navigate, assigns.patch, assigns.href])

  attr :tone, :string,
    default: nil,
    doc: "\"st-wait\" tints it Waiting; \"ghost\" makes it a quiet disclosure"

  attr :rest, :global
  slot :inner_block, required: true

  def chip(assigns) do
    ~H"""
    <button class={["chip", @tone]} type="button" {@rest}>{render_slot(@inner_block)}</button>
    """
  end

  @doc "The quotation mark that opens an agent's question (133)."
  def quote_mark(assigns) do
    ~H"""
    <svg class="qm" viewBox="0 0 32 24" aria-hidden="true">
      <path d="M1 24V14.5C1 6.9 5.2 1.7 12.6 0l1.7 3.3C10.2 5 8.2 8 7.9 12H13.5v12zM18 24V14.5C18 6.9 22.2 1.7 29.6 0l1.7 3.3C27.2 5 25.2 8 24.9 12h5.6v12z" />
    </svg>
    """
  end

  ## ── Answer options ────────────────────────────────────────────

  attr :name, :string, required: true
  attr :legend, :string, required: true
  attr :items, :list, required: true, doc: "[%{value, label, sub?, disabled?}], 2–4 options"
  attr :checked, :any, default: nil
  attr :own, :boolean, default: true, doc: "adds the \"Or write your own answer\" row"
  attr :describedby, :string, default: nil
  attr :class, :any, default: nil

  @doc """
  Numbered answer options as a native radio fieldset. Each radio sits right
  before its label, so the chosen row is styled with `:checked + .opt` (no
  `:has()`); the own-answer row reveals its text box (`own_response`) the same way.
  """
  def option_rows(assigns) do
    assigns = assign(assigns, :numbered, Enum.with_index(assigns.items, 1))

    ~H"""
    <fieldset class={["opts", @class]} aria-describedby={@describedby}>
      <legend>{@legend}</legend>
      <div :for={{item, n} <- @numbered} class="opt-w">
        <input
          class="opt-in"
          type="radio"
          id={"#{@name}-#{n}"}
          name={@name}
          value={item.value}
          checked={to_string(item.value) == to_string(@checked)}
          disabled={Map.get(item, :disabled, false)}
        />
        <label class="opt" for={"#{@name}-#{n}"}>
          <span class="on" aria-hidden="true">{n}</span><span class="ot"><%= if Map.get(item, :sub) do %><span class="ot-n">{item.label}</span><span class="ot-s">{item.sub}</span><% else %>{item.label}<% end %></span><span
            class="radio"
            aria-hidden="true"
          ></span>
        </label>
      </div>
      <div :if={@own} class="opt-w">
        <input
          class="opt-in"
          type="radio"
          id={"#{@name}-o"}
          name={@name}
          value="own"
          checked={@checked == "own"}
        />
        <label class="opt own" for={"#{@name}-o"}>
          <span class="on" aria-hidden="true"><.r3_icon name="i-pencil" /></span><span class="ot">Or write your own answer</span><span
            class="radio"
            aria-hidden="true"
          ></span>
        </label>
        <div class="own-box">
          <label class="sr" for={"#{@name}-own"}>Your own answer</label>
          <textarea id={"#{@name}-own"} name="own_response" rows="2"></textarea>
        </div>
      </div>
    </fieldset>
    """
  end

  ## ── Meters and runs ───────────────────────────────────────────

  attr :percent, :any, required: true, doc: "spend as a share of the limit, 0–100 (clamped)"
  attr :warn_percent, :integer, default: 80
  attr :class, :string, default: nil, doc: "\"ruler\", \"full\" …"
  slot :legend, doc: "replaces the default \"80%\" legend"

  @doc """
  The 60-tick meter: filled ticks for spend and the amber warning mark. It is
  decoration (aria-hidden); its value is text next to it.
  """
  def tick_meter(assigns) do
    fill = assigns.percent |> to_number() |> max(0) |> min(100)

    assigns =
      assigns
      |> assign(:ticks, @ticks)
      |> assign(:fill_style, fill_style(fill))

    ~H"""
    <div class={["tk", @class]} aria-hidden="true" data-ticks={@ticks}>
      <span
        class="tk-fill"
        style={@fill_style}
      >
      </span><span class="tk-warn" style={"left:#{@warn_percent}%"}></span>
    </div>
    <div class="tk-legend mono" aria-hidden="true">
      <%= if @legend != [] do %>
        {render_slot(@legend)}
      <% else %>
        <span class="w" style={"left:#{@warn_percent}%"}>{@warn_percent}%</span>
      <% end %>
    </div>
    """
  end

  # The fill's tick spacing is 100% / (60 × fill), which keeps one tick per sixtieth of the limit.
  defp fill_style(fill) when fill == 0, do: "width:0%"

  defp fill_style(fill) do
    "width:#{fmt(fill)}%;background-size:calc(100% / #{fmt(@ticks * fill / 100)}) 100%"
  end

  attr :runs, :list, required: true, doc: "[%{started_at, completed_at, status}]"
  attr :label, :string, required: true, doc: "the figure's accessible name"

  attr :axis_min, :integer,
    default: nil,
    doc: "minutes; the axis is at least the longest run shown"

  @doc "Runs as bars on one shared minute axis; failed and timed-out runs are hatched."
  def run_bars(assigns) do
    bars = Enum.map(assigns.runs, &run_bar/1)
    axis = Enum.max([assigns.axis_min || 0 | Enum.map(bars, & &1.minutes)])
    bars = Enum.map(bars, &Map.put(&1, :width, fmt(&1.minutes * 100 / max(axis, 1))))

    assigns = assign(assigns, bars: bars, axis: axis, half: fmt(axis / 2))

    ~H"""
    <figure class="rb" aria-label={@label}>
      <%= for bar <- @bars do %>
        <span class="rb-t mono">{bar.start}</span><span class="rb-track"><span
          class={["rb-bar", (bar.failed? && "hatch") || "solid"]}
          style={"width:#{bar.width}%;min-width:10px"}
        ></span></span><span class={["rb-v", !bar.failed? && "ok"]}>{bar.word}<span aria-hidden="true"> · </span><span class="mono">{bar.minutes} min</span></span>
      <% end %>
      <span></span><span class="rb-axis mono" aria-hidden="true"><span>0</span><span>{@half}</span><span>{@axis} min</span></span><span></span>
    </figure>
    """
  end

  defp run_bar(run) do
    started = Map.get(run, :started_at)
    ended = Map.get(run, :completed_at) || DateTime.utc_now()
    seconds = if started, do: max(DateTime.diff(ended, started), 0), else: 0
    status = run |> Map.get(:status) |> to_string()

    %{
      start: if(started, do: Calendar.strftime(started, "%H:%M"), else: ""),
      minutes: max(div(seconds + 59, 60), 1),
      failed?: status in ~w(failed timed_out),
      word: run_word(status)
    }
  end

  defp run_word("failed"), do: "Failed"
  defp run_word("timed_out"), do: "Timed out"
  defp run_word("completed"), do: "Finished"
  defp run_word("running"), do: "Working"
  defp run_word("cancelled"), do: "Cancelled"
  defp run_word(other), do: other |> String.replace("_", " ") |> String.capitalize()

  attr :state, :atom, default: :waiting, values: [:working, :waiting, :idle]
  slot :inner_block, required: true
  slot :sub

  @doc "The Now capsule: a dot field per state; only Working loops."
  def now_capsule(assigns) do
    ~H"""
    <div class={["now", to_string(@state)]}>
      <span class="dots" aria-hidden="true"></span>
      <p class="now-t">
        <span>{render_slot(@inner_block)}</span><small :if={@sub != []}>{render_slot(@sub)}</small>
      </p>
    </div>
    """
  end

  ## ── Objects, lists and cards ──────────────────────────────────

  attr :kind, :atom, default: :doc, values: [:doc, :code]
  attr :title, :string, required: true
  attr :href, :string, required: true
  attr :sub, :string, default: nil
  attr :go, :string, default: "Open"
  attr :external, :boolean, default: false
  slot :sub_line, doc: "replaces `sub` when it needs markup"

  def object_tile(assigns) do
    assigns =
      assign(
        assigns,
        :file,
        Phoenix.HTML.raw(if(assigns.kind == :code, do: @file_code, else: @file_doc))
      )

    ~H"""
    <div class="objt">
      {@file}
      <div class="objt-m">
        <.link class="objt-t" href={@href}>{@title}</.link>
        <span :if={@sub_line != []} class="objt-s">{render_slot(@sub_line)}</span>
        <span :if={@sub_line == [] && @sub} class="objt-s">{@sub}</span>
      </div>
      <span class="go" aria-hidden="true">
        {@go}<.r3_icon :if={@external} name="i-external" class="ico s14" />
      </span>
    </div>
    """
  end

  attr :tight, :boolean, default: false
  attr :class, :any, default: nil

  slot :item, required: true do
    attr :term, :string, required: true
  end

  @doc "Property list (term, value)."
  def kv_list(assigns) do
    ~H"""
    <dl class={["kv", @tight && "tight", @class]}>
      <%= for item <- @item do %>
        <dt>{item.term}</dt>
        <dd>{render_slot(item)}</dd>
      <% end %>
    </dl>
    """
  end

  attr :label, :string, required: true
  attr :class, :any, default: nil

  slot :item, required: true do
    attr :patch, :string
    attr :navigate, :string
    attr :href, :string
    attr :current, :boolean
    attr :shortcut, :boolean, doc: "the `m` key follows this item (data-room-shortcut)"
  end

  @doc "Segmented links (tabs, filters): the current one is lifted and carries the orange dot."
  def segmented(assigns) do
    ~H"""
    <nav class={["seg", @class]} aria-label={@label}>
      <.link
        :for={item <- @item}
        patch={item[:patch]}
        navigate={item[:navigate]}
        href={item[:href]}
        aria-current={item[:current] && "page"}
        data-room-shortcut={item[:shortcut]}
      >
        {render_slot(item)}
      </.link>
    </nav>
    """
  end

  attr :id, :string, required: true, doc: "the heading's id; labels the section"
  attr :title, :string, required: true
  attr :band, :boolean, default: true, doc: "the filled header row"
  attr :class, :any, default: nil
  attr :section_id, :string, default: nil, doc: "the section's own id (anchors, tests)"
  attr :rest, :global, doc: "data-testid, aria-* on the section"
  slot :header_end
  slot :inner_block

  def band_card(assigns) do
    ~H"""
    <section id={@section_id} class={["card", @class]} aria-labelledby={@id} {@rest}>
      <div class={["card-h", @band && "band"]}>
        <h2 class="h2" id={@id}>{@title}</h2>
        {render_slot(@header_end)}
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :id, :string, required: true, doc: "the title's id; the meta line is <id>m"
  attr :kind, :atom, default: :neutral, values: [:question, :problem, :neutral]
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :verb, :string, required: true
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil, doc: "opens the decision in place (Inbox `?item=`)"
  attr :href, :string, default: nil
  slot :inner_block, doc: "the meta line: at most 4 parts"

  @doc "Decision row: kind tile · title · meta · one secondary verb that covers the row."
  def needs_row(assigns) do
    ~H"""
    <li class="row">
      <span class={["kt", row_kind(@kind)]}><.r3_icon name={@icon} /></span>
      <span class="row-main">
        <span class="rt" id={@id}>{@title}</span>
        <span class="rm" id={@id <> "m"}>{render_slot(@inner_block)}</span>
      </span>
      <.link
        class="pl go"
        navigate={@navigate}
        patch={@patch}
        href={@href}
        aria-describedby={"#{@id} #{@id}m"}
      >
        {@verb}
      </.link>
    </li>
    """
  end

  defp row_kind(:question), do: "q"
  defp row_kind(:problem), do: "p"
  defp row_kind(:neutral), do: nil

  attr :name, :string, required: true
  attr :href, :string, required: true
  attr :kind, :atom, required: true, values: [:working, :waiting, :stopped, :done, :idle]
  attr :word, :string, required: true
  attr :for_you, :integer, default: 0
  attr :detail, :string, default: nil, doc: "phone only: what a Working agent is doing"
  attr :pin, :boolean, default: false, doc: "stays when the team list is closed"
  attr :unread, :boolean, default: false, doc: "a private chat reply you have not opened yet"

  @doc """
  One teammate in a team list: glyph, name (with the unread-reply dot), status
  word and the \"N for you\" chip. The client marks the open room's row
  `aria-current`; rail patches keep that mark.
  """
  def team_row(assigns) do
    {_symbol, colour} = Map.fetch!(@status, assigns.kind)
    assigns = assign(assigns, :word_class, assigns.kind in [:working, :stopped] && colour)

    ~H"""
    <li class={@pin && "pin"}>
      <.link
        class="mate"
        navigate={@href}
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["aria-current"])}
        phx-no-format
      >
        <.status_glyph kind={@kind} /><span class="m-name">{@name}<span :if={@unread} class="m-dot" aria-label="new reply"></span></span><span class={[
          "m-word",
          @word_class
        ]}>{@word}<span :if={@detail}><span aria-hidden="true"> · </span>{@detail}</span></span><span
          :if={@for_you > 0}
          class="fy"
          title={"#{@for_you} for you"}
        >{@for_you}<span class="fy-t"> for you</span></span><span :if={@for_you <= 0}></span>
      </.link>
    </li>
    """
  end

  ## ── Inputs and quiet states ───────────────────────────────────

  attr :label, :string, required: true, doc: "visually hidden label"
  attr :placeholder, :string, default: "Search"
  attr :name, :string, default: "q"
  attr :value, :string, default: nil
  attr :kbd, :string, default: nil
  attr :rest, :global

  @doc "Search capsule: icon, hidden label, input, optional kbd chip."
  def search_capsule(assigns) do
    ~H"""
    <label class="search">
      <.r3_icon name="i-search" /><span class="sr">{@label}</span>
      <input
        type="search"
        name={@name}
        value={@value}
        placeholder={@placeholder}
        autocomplete="off"
        {@rest}
      />
      <kbd :if={@kbd}>{@kbd}</kbd>
    </label>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true, doc: "what sending does"
  attr :button, :string, required: true
  attr :name, :string, default: "body"
  attr :rest, :global

  @doc "Labelled reply field with its effect line and a secondary send."
  def composer(assigns) do
    ~H"""
    <form class="composer" {@rest}>
      <label for={@id}>{@label}</label>
      <textarea id={@id} name={@name} rows="2"></textarea>
      <div class="comp-f">
        <p class="help">{@help}</p>
        <button class="pl" type="submit">{@button}</button>
      </div>
    </form>
    """
  end

  attr :title, :string, required: true
  attr :heading, :string, default: nil
  attr :rest, :global, doc: "data-testid, aria-* on the root"
  slot :inner_block, doc: "one line of context"
  slot :action

  @doc "Quiet section: small heading, one plain line, one line of context, one action. No illustration."
  def quiet_empty(assigns) do
    ~H"""
    <div class="gl-sec" {@rest}>
      <h2 :if={@heading} class="gl-h">{@heading}</h2>
      <p class="gl-big">{@title}</p>
      <p :if={@inner_block != []} class="gl-sub">{render_slot(@inner_block)}</p>
      {render_slot(@action)}
    </div>
    """
  end

  ## ── Forms, rows, filters, flash (v7 §3.1 A1–A4) ──────────────

  attr :for, :any, default: %{}, doc: "the Phoenix form (to_form/1); %{} for name-only fields"
  attr :id, :string, required: true
  attr :heading, :string, required: true, doc: "the ink card's heading: \"After you create it\""
  attr :verb, :string, default: nil, doc: "⌘↵ hint verb (\"create\", \"save\"); nil hides it"

  attr :rest, :global,
    include: ~w(phx-change phx-submit phx-target action method multipart autocomplete novalidate)

  slot :inner_block, required: true, doc: "the field cards (band_card with .flds)"
  slot :effect, doc: "consequences/1 or one ink_note/1: what pressing the primary does"
  slot :secondary, doc: "one ghost_pill (Cancel)"
  slot :primary, required: true, doc: "one primary_pill type=\"submit\""

  @doc """
  A create/edit form as a Next step pair: the field cards on paper, and the ink
  card that says what submitting does and holds the page's one primary. The form
  carries `next`, so ⌘↵ presses that primary (app.js `nextStepPrimary/0`).
  """
  def form_pair(assigns) do
    ~H"""
    <.form for={@for} id={@id} class="next fpair" {@rest}>
      <div class="fp-main">{render_slot(@inner_block)}</div>
      <.ink_card heading={@heading} heading_id={@id <> "-h"}>
        {render_slot(@effect)}
        <.ink_foot verb={@verb}>
          <:secondary>{render_slot(@secondary)}</:secondary>
          <:primary>{render_slot(@primary)}</:primary>
        </.ink_foot>
      </.ink_card>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :navigate, :string, default: nil
  attr :patch, :string, default: nil
  attr :href, :string, default: nil
  attr :icon, :string, default: nil, doc: "sprite id for the leading .kt tile"

  attr :kind, :atom,
    default: :neutral,
    values: [:neutral, :problem, :question],
    doc: "tile tone (.kt.p / .kt.q)"

  attr :status, :any, default: nil, doc: "{kind, word} for status_word at the end"
  attr :tag, :string, default: "li", values: ~w(li div)
  attr :rest, :global, doc: "data-testid, aria-*; not class"
  slot :meta, doc: "the meta line: at most 4 parts"
  slot :trail, doc: "a quiet value at the end (a %, an amount)"
  slot :actions, doc: "pills or an overflow_menu; they sit above the title's row link"

  slot :below,
    doc:
      "a block under the row on its own line: payload/linked-work disclosure, a packet, an inline form"

  @doc """
  A list row: optional kind tile · title (a link that covers the row) over its
  meta line · status word · trail · actions, and an optional block below. Only
  `actions` and `below` take interactive children: they sit above the row link.
  """
  def list_row(assigns) do
    assigns = assign(assigns, :link?, link?(assigns))

    ~H"""
    <.dynamic_tag tag_name={@tag} id={@id} class="row lrow" {@rest}>
      <span :if={@icon} class={["kt", row_kind(@kind)]}><.r3_icon name={@icon} /></span>
      <span class="row-main">
        <.link :if={@link?} class="rt2" navigate={@navigate} patch={@patch} href={@href}>
          {@title}
        </.link>
        <span :if={!@link?} class="rt">{@title}</span>
        <span :if={@meta != []} class="rm">{render_slot(@meta)}</span>
      </span>
      <span :if={@status} class="lr-st">
        <.status_word kind={elem(@status, 0)} word={elem(@status, 1)} />
      </span>
      <span :if={@trail != []} class="lr-tr">{render_slot(@trail)}</span>
      <span :if={@actions != []} class="lr-acts">{render_slot(@actions)}</span>
      <div :if={@below != []} class="lr-below">{render_slot(@below)}</div>
    </.dynamic_tag>
    """
  end

  attr :id, :string, required: true
  attr :active, :integer, default: 0, doc: "how many filters are set"
  attr :label, :string, default: "Filter"
  slot :inner_block, required: true, doc: "the filter controls"

  @doc "Tasks' Filter disclosure (`issue_live/tasks.ex`): a chip with the active count over a panel."
  def filter_menu(assigns) do
    ~H"""
    <details id={@id} class="flt-d" phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}>
      <summary class="chip flt">
        <.r3_icon name="i-filter" /><span class="fl-t">{@label}</span><span
          :if={@active > 0}
          class="mono"
        >{@active}</span>
      </summary>
      <div class="flt-p">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr :flash, :map, required: true

  @doc "The page's flash, under its header: the info line and the error line."
  def flash_line(assigns) do
    assigns =
      assign(assigns,
        info: Phoenix.Flash.get(assigns.flash, :info),
        error: Phoenix.Flash.get(assigns.flash, :error)
      )

    ~H"""
    <div :if={@info || @error} class="flash-line">
      <p :if={@info} class="flash-msg" role="status">{@info}</p>
      <p :if={@error} class="flash-msg err" role="alert">{@error}</p>
    </div>
    """
  end

  ## ── Helpers ───────────────────────────────────────────────────

  # Decimal.to_float/1 raises below the smallest float; a share that small draws as zero.
  defp to_number(%Decimal{} = d) do
    if Decimal.lt?(d, Decimal.new("0.0001")), do: 0, else: Decimal.to_float(d)
  end

  defp to_number(n) when is_number(n), do: n
  defp to_number(_), do: 0

  # 62 → "62", 6.6666 → "6.67", 37.2 → "37.2"
  defp fmt(n) when is_integer(n), do: Integer.to_string(n)

  defp fmt(n) when is_float(n) do
    rounded = Float.round(n, 2)

    if rounded == trunc(rounded),
      do: Integer.to_string(trunc(rounded)),
      else: :erlang.float_to_binary(rounded, [:compact, decimals: 2])
  end
end
