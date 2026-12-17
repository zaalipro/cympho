// Home interaction layer. One hook on the page frame (#home-tray on .frame)
// enhances three native, server-rendered surfaces; every surface works with
// JS disabled, and no subtree is phx-update="ignore", so live patches keep
// flowing:
//
// - Operations tray: the server renders Issues selected and every panel
//   reachable (a noscript style un-gates the card from the root Simple
//   default). The hook only moves that selection (click/pointer, Left/Right
//   wrapping, Home/End, roving tabindex) and hides the inactive panels.
//   Tab lookups are scoped to #home-operations — the single tablist.
// - Progressive help: the labelled native <details class="home-help"> rows.
//   Pointer hover and keyboard focus open them transiently; press/tap pins
//   them (handled by hand, so a hover-open followed by the native summary
//   click cannot double-toggle); leaving, an outside press, or Escape closes
//   an unpinned one. Escape suppresses reopening until the pointer or focus
//   leaves, and never moves focus. The server ignores `open` on patch, so
//   the state survives LiveView re-renders; app.js closes .help-pop details
//   on outside click, Escape and navigation, and the `toggle` listener here
//   drops the matching pin when that happens.
// - Question drafts: the keyed #ns-answer-{interaction_id} controls on Home.
//   Choosing an option or typing a free answer is remembered in hook memory
//   for that interaction id only (never persisted outside this view) and
//   restored after a patch, so a refresh cannot wipe a same-question draft;
//   a new question id drops it, so nothing leaks between decisions. Mode
//   switches hide Advanced-only content: app.js applyUIMode restores visible
//   focus to a mode control when the focused element is hidden; this hook
//   never moves focus in `updated`.
//
// Listeners are removed in `destroyed`.
export const Home = {
  mounted() {
    this._selectedId = "home-tab-issues";
    this._pinned = new Set();
    this._suppressed = new Set();
    this._draft = null;

    this._onClick = (event) => {
      const tab = event.target.closest('[role="tab"]');
      if (tab && this._operations()?.contains(tab)) {
        this._select(tab.id, false);
        return;
      }
      this._helpClick(event);
    };
    this._onKeydown = (event) => {
      if (event.key === "Escape") {
        this._helpEscape(event);
        return;
      }
      const tab = event.target.closest('[role="tab"]');
      if (!tab || !this._operations()?.contains(tab)) return;
      const tabs = this._tabs();
      const index = tabs.indexOf(tab);
      if (index < 0) return;
      let next = null;
      if (event.key === "ArrowRight") next = tabs[(index + 1) % tabs.length];
      else if (event.key === "ArrowLeft") next = tabs[(index - 1 + tabs.length) % tabs.length];
      else if (event.key === "Home") next = tabs[0];
      else if (event.key === "End") next = tabs[tabs.length - 1];
      if (!next) return;
      event.preventDefault();
      this._select(next.id, true);
    };
    this._onPointerOver = (event) => {
      const help = event.target.closest("details.home-help");
      if (!help || !this.el.contains(help)) return;
      if (event.pointerType && event.pointerType !== "mouse") return;
      if (this._suppressed.has(help.id)) return;
      help.open = true;
    };
    this._onPointerOut = (event) => {
      const help = event.target.closest("details.home-help");
      if (!help || !this.el.contains(help)) return;
      if (event.relatedTarget instanceof Node && help.contains(event.relatedTarget)) return;
      this._onLeave(help);
    };
    this._onFocusIn = (event) => {
      const help = event.target.closest("details.home-help");
      if (!help || !this.el.contains(help)) return;
      if (this._suppressed.has(help.id)) return;
      help.open = true;
    };
    this._onFocusOut = (event) => {
      const help = event.target.closest("details.home-help");
      if (!help || !this.el.contains(help)) return;
      if (event.relatedTarget instanceof Node && help.contains(event.relatedTarget)) return;
      this._onLeave(help);
    };
    this._onPointerDown = (event) => {
      this._helps().forEach((help) => {
        if (!help.contains(event.target)) {
          help.open = false;
          this._pinned.delete(help.id);
        }
      });
    };
    this._onToggle = (event) => {
      const help = event.target;
      if (help instanceof HTMLDetailsElement && !help.open) {
        this._pinned.delete(help.id);
      }
    };
    this._onInput = (event) => this._captureDraft(event);
    this._onChange = (event) => this._captureDraft(event);

    this.el.addEventListener("click", this._onClick);
    this.el.addEventListener("keydown", this._onKeydown);
    this.el.addEventListener("pointerover", this._onPointerOver);
    this.el.addEventListener("pointerout", this._onPointerOut);
    this.el.addEventListener("focusin", this._onFocusIn);
    this.el.addEventListener("focusout", this._onFocusOut);
    this.el.addEventListener("pointerdown", this._onPointerDown);
    this.el.addEventListener("toggle", this._onToggle, true);
    this.el.addEventListener("input", this._onInput);
    this.el.addEventListener("change", this._onChange);

    this._select(this._selectedId, false);
  },

  updated() {
    this._select(this._selectedId, false);
    this._restoreDraft();
    const live = new Set(this._helps().map((help) => help.id));
    this._pinned = new Set([...this._pinned].filter((id) => live.has(id)));
    this._suppressed = new Set([...this._suppressed].filter((id) => live.has(id)));
  },

  destroyed() {
    this.el.removeEventListener("click", this._onClick);
    this.el.removeEventListener("keydown", this._onKeydown);
    this.el.removeEventListener("pointerover", this._onPointerOver);
    this.el.removeEventListener("pointerout", this._onPointerOut);
    this.el.removeEventListener("focusin", this._onFocusIn);
    this.el.removeEventListener("focusout", this._onFocusOut);
    this.el.removeEventListener("pointerdown", this._onPointerDown);
    this.el.removeEventListener("toggle", this._onToggle, true);
    this.el.removeEventListener("input", this._onInput);
    this.el.removeEventListener("change", this._onChange);
  },

  _operations() {
    return this.el.querySelector("#home-operations");
  },

  _tabs() {
    const ops = this._operations();
    return ops ? [...ops.querySelectorAll('[role="tab"]')] : [];
  },

  _select(id, focus) {
    const tabs = this._tabs();
    if (tabs.length === 0) return;
    const selected = tabs.find((tab) => tab.id === id) || tabs[0];
    this._selectedId = selected.id;
    const ops = this._operations();
    tabs.forEach((tab) => {
      const isSelected = tab === selected;
      tab.setAttribute("aria-selected", isSelected ? "true" : "false");
      tab.tabIndex = isSelected ? 0 : -1;
      const panelId = tab.getAttribute("aria-controls");
      const panel = panelId && ops ? ops.querySelector(`#${CSS.escape(panelId)}`) : null;
      if (panel) {
        if (isSelected) panel.removeAttribute("hidden");
        else panel.setAttribute("hidden", "");
      }
    });
    if (focus) selected.focus();
  },

  // ── Progressive help ────────────────────────────────────────

  _helps() {
    return [...this.el.querySelectorAll("details.home-help")];
  },

  _onLeave(help) {
    this._suppressed.delete(help.id);
    if (!this._pinned.has(help.id) && !help.contains(document.activeElement)) {
      help.open = false;
    }
  },

  // Press/tap — and keyboard activation, which arrives as the same click —
  // toggles by hand: a hover- or focus-opened help is already `open`, so
  // letting the native summary click run would close it instead of pinning
  // it. preventDefault stops that native toggle; an unpinned open help pins
  // and stays, a pinned one closes.
  _helpClick(event) {
    const summary = event.target.closest(".home-help > summary");
    if (!summary) return;
    const help = summary.closest("details.home-help");
    if (!help || !this.el.contains(help)) return;
    event.preventDefault();
    this._suppressed.delete(help.id);
    if (this._pinned.has(help.id)) {
      this._pinned.delete(help.id);
      help.open = false;
    } else {
      this._pinned.add(help.id);
      help.open = true;
    }
  },

  // Escape inside a help closes it and keeps it closed until the pointer or
  // focus leaves, without moving focus. The global app.js handler closes
  // .help-pop details too; suppressing here stops the hover or focus still
  // on the summary from reopening it at once. A fresh press pins it open.
  _helpEscape(event) {
    const help = event.target.closest("details.home-help");
    if (!help || !this.el.contains(help)) return;
    help.open = false;
    this._pinned.delete(help.id);
    this._suppressed.add(help.id);
  },

  // ── Same-question drafts (Home keyed controls only) ─────────

  _keyedControls() {
    return this.el.querySelector("[data-interaction-id]");
  },

  _captureDraft(event) {
    const keyed = event.target.closest?.("[data-interaction-id]");
    if (!keyed || !this.el.contains(keyed)) return;
    const radio = keyed.querySelector('input[type="radio"]:checked');
    const own = keyed.querySelector("textarea");
    this._draft = {
      id: keyed.getAttribute("data-interaction-id"),
      choice: radio ? radio.value : null,
      text: own ? own.value : "",
    };
  },

  _restoreDraft() {
    const keyed = this._keyedControls();
    if (!keyed) {
      this._draft = null;
      return;
    }
    const id = keyed.getAttribute("data-interaction-id");
    if (!this._draft || this._draft.id !== id) {
      this._draft = null;
      return;
    }
    if (this._draft.choice != null) {
      const radio = keyed.querySelector(
        `input[type="radio"][value="${CSS.escape(this._draft.choice)}"]`
      );
      if (radio && !radio.checked) radio.checked = true;
    }
    const own = keyed.querySelector("textarea");
    if (own && document.activeElement !== own && own.value !== this._draft.text) {
      own.value = this._draft.text;
    }
  },
};
