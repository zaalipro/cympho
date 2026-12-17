// Rooms client behaviour, shared by the task sheet (/issues/:id) and the private
// chat room (/agents/:id): composer drafts and keys, the question picker, the
// return from a room to its task, the room's scroll, mention lights and the
// inline confirm's Escape. Top-level named pieces with no imports, so
// test/js/rooms_test.mjs can run this file in node:vm.

const GROW_MAX = 240;
const RETURN_TTL_MS = 30 * 60 * 1000;
const LIT_MS = 600;
const NEAR_END_PX = 120;
const MENTION_MAX = 6;
// "@" and up to 20 word characters right before the caret; a word character
// before the "@" (an email address) is not a mention.
const MENTION_AT = /(?:^|[^\w@])@(\w{0,20})$/;

// sessionStorage throws when storage is disabled: then nothing is kept.
function storeGet(key) {
  try {
    return sessionStorage.getItem(key);
  } catch (_e) {
    return null;
  }
}

function storeSet(key, value) {
  try {
    if (value == null) sessionStorage.removeItem(key);
    else sessionStorage.setItem(key, value);
  } catch (_e) {
    /* storage disabled */
  }
}

// A hidden field has no layout to measure; it grows when it is shown and typed in.
function growField(field) {
  if (!field.getClientRects().length) return;
  field.style.height = 'auto';
  field.style.height = `${Math.min(field.scrollHeight + 2, GROW_MAX)}px`;
}

function mentionQuery(value, caret) {
  const match = MENTION_AT.exec(value.slice(0, caret));
  return match ? {query: match[1], start: caret - match[1].length - 1} : null;
}

function parseMentions(raw) {
  try {
    const list = JSON.parse(raw || '[]');
    return Array.isArray(list) ? list : [];
  } catch (_e) {
    return [];
  }
}

// Teammates whose handle, or a word of whose name, starts with the query.
function mentionMatches(list, query) {
  const q = query.toLowerCase();
  return list
    .filter((m) => !q || String(m.handle).startsWith(q) ||
      String(m.name).toLowerCase().split(/\s+/).some((word) => word.startsWith(q)))
    .slice(0, MENTION_MAX);
}

function mentionOption(mate, active) {
  const option = document.createElement('button');
  option.type = 'button';
  option.className = 'po';
  option.tabIndex = -1;
  option.setAttribute('role', 'option');
  option.setAttribute('aria-selected', active ? 'true' : 'false');
  option.dataset.handle = mate.handle;
  const tile = document.createElement('span');
  tile.className = 'tav sm';
  tile.dataset.i = mate.initials || '';
  tile.setAttribute('aria-hidden', 'true');
  const handle = document.createElement('small');
  handle.className = 'mono';
  handle.textContent = `@${mate.handle}`;
  option.append(tile, String(mate.name), handle);
  return option;
}

// S1 composer (form.cmp[data-composer]): one draft per scope in sessionStorage
// (data-draft-key), the Send fill while it holds text (data-has-text), ⌘↵ submits
// only this form, a blank send is stopped, and @ lists teammates (data-mentions).
// The server never renders the textarea's value (phx-update="ignore"): it pushes
// composer:sent to clear it and composer:fill to fill it (§S6).
const ScopedComposer = {
  mounted() {
    this.field = this.el.querySelector('textarea');
    if (!this.field) return;
    this.mentionList = null;
    this.mentionItems = [];
    this.mentionActive = 0;

    const key = this.el.dataset.draftKey;
    if (key && !this.field.value) this.field.value = storeGet(key) || '';
    this.refresh();

    this.field.addEventListener('input', () => {
      this.saveDraft();
      this.refresh();
      this.syncMentions(false);
    });
    this.field.addEventListener('keydown', (e) => this.onComposerKey(e));
    this.field.addEventListener('blur', () => this.closeMentions());
    this.el.addEventListener('submit', (e) => {
      if (this.field.value.trim()) return;
      e.preventDefault();
      e.stopPropagation();
      this.field.focus();
    }, true);

    this.handleEvent('composer:sent', ({scope}) => {
      if (scope !== this.el.dataset.scope) return;
      this.field.value = '';
      this.saveDraft();
      this.closeMentions();
      this.refresh();
    });
    this.handleEvent('composer:fill', ({scope, text}) => {
      if (scope !== this.el.dataset.scope) return;
      this.field.value = text || '';
      this.saveDraft();
      this.refresh();
      this.field.focus();
      const end = this.field.value.length;
      this.field.setSelectionRange(end, end);
    });
  },

  updated() {
    if (!this.field) return;
    this.refresh();
    // A patch drops the client-made list from the form; draw it again.
    if (this.mentionList) this.syncMentions(true);
  },

  refresh() {
    growField(this.field);
    this.el.toggleAttribute('data-has-text', !!this.field.value.trim());
  },

  saveDraft() {
    const key = this.el.dataset.draftKey;
    if (key) storeSet(key, this.field.value.trim() ? this.field.value : null);
  },

  onComposerKey(e) {
    if (e.isComposing) return;
    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
      e.preventDefault();
      e.stopPropagation();
      this.closeMentions();
      this.el.requestSubmit();
      return;
    }
    if (!this.mentionList) return;
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      const n = this.mentionItems.length;
      this.mentionActive = (this.mentionActive + (e.key === 'ArrowDown' ? 1 : -1) + n) % n;
      this.drawMentions();
    } else if ((e.key === 'Enter' || e.key === 'Tab') && !e.shiftKey && !e.altKey) {
      e.preventDefault();
      this.insertMention(this.mentionItems[this.mentionActive].handle);
    } else if (e.key === 'Escape') {
      e.preventDefault();
      e.stopPropagation();
      this.closeMentions();
    }
  },

  syncMentions(keepActive) {
    const raw = this.el.dataset.mentions;
    const {selectionStart, selectionEnd, value} = this.field;
    const at = raw && selectionStart === selectionEnd ? mentionQuery(value, selectionStart) : null;
    const items = at ? mentionMatches(parseMentions(raw), at.query) : [];
    if (!items.length) {
      this.closeMentions();
      return;
    }
    this.mentionItems = items;
    this.mentionActive = keepActive ? Math.min(this.mentionActive, items.length - 1) : 0;
    this.drawMentions();
  },

  drawMentions() {
    if (!this.mentionList) {
      const list = document.createElement('div');
      list.className = 'pop mn';
      list.setAttribute('role', 'listbox');
      list.setAttribute('aria-label', 'Mention a teammate');
      // Keep the caret in the box while an option is pressed.
      list.addEventListener('mousedown', (e) => e.preventDefault());
      list.addEventListener('click', (e) => {
        const option = e.target.closest?.('[data-handle]');
        if (option) this.insertMention(option.dataset.handle);
      });
      this.mentionList = list;
    }
    if (!this.mentionList.isConnected) {
      (this.el.querySelector('.cmp-b') || this.field).after(this.mentionList);
    }
    this.mentionList.replaceChildren(
      ...this.mentionItems.map((mate, i) => mentionOption(mate, i === this.mentionActive))
    );
  },

  insertMention(handle) {
    const field = this.field;
    const caret = field.selectionStart;
    const at = mentionQuery(field.value, caret);
    this.closeMentions();
    if (!at) return;
    const text = `@${handle} `;
    field.value = field.value.slice(0, at.start) + text + field.value.slice(caret);
    const end = at.start + text.length;
    field.focus();
    field.setSelectionRange(end, end);
    this.saveDraft();
    this.refresh();
  },

  closeMentions() {
    if (this.mentionList) this.mentionList.remove();
    this.mentionList = null;
    this.mentionItems = [];
    this.mentionActive = 0;
  }
};

// Editor textareas (brief, title): grow with their text.
const AutoGrow = {
  mounted() {
    growField(this.el);
    this.el.addEventListener('input', () => growField(this.el));
  }
};

function stepRadios(step) {
  return Array.from(step.querySelectorAll('input[type="radio"]'));
}

// A step is answered by a picked option, the own answer's text when "own" is
// picked, or, for a question without options, its free-text field.
function stepAnswered(step) {
  const radios = stepRadios(step);
  if (!radios.length) {
    const field = step.querySelector('textarea');
    return !!field && field.value.trim() !== '';
  }
  const picked = radios.find((r) => r.checked);
  if (!picked) return false;
  if (picked.value !== 'own') return true;
  const own = step.querySelector('.own-i');
  return !!own && own.value.trim() !== '';
}

function isTyping(target) {
  return target.tagName === 'TEXTAREA' || (target.tagName === 'INPUT' && target.type === 'text');
}

// S7 question card (form#ns-answer[data-iid]): one fieldset.qstep at a time,
// #q-n "i of n", data-last on the form at the last step (the .pw reads Send
// answer), Back (#q-back) keeps the answers, Next is the form's submit and is
// stopped until the last step, keys 1-9 pick a tile. A new interaction id
// (another pending request opened) starts over at step 1 with no answers.
const QuestionPicker = {
  mounted() {
    this.iid = this.el.dataset.iid;
    this.step = 0;
    this.showStep(0, false);
    this.el.addEventListener('submit', (e) => this.onAnswerSubmit(e), true);
    this.el.addEventListener('change', (e) => this.onPick(e.target));
    this.el.addEventListener('keydown', (e) => this.onAnswerKey(e));
    this.el.addEventListener('click', (e) => {
      if (!e.target.closest?.('#q-back')) return;
      e.preventDefault();
      this.showStep(this.step - 1, true);
    });
  },

  updated() {
    if (this.el.dataset.iid !== this.iid) {
      this.iid = this.el.dataset.iid;
      this.clearAnswers();
      this.showStep(0, false);
    } else {
      this.showStep(this.step, false);
    }
  },

  steps() {
    return Array.from(this.el.querySelectorAll('fieldset.qstep'));
  },

  showStep(index, focus) {
    const steps = this.steps();
    if (!steps.length) return;
    const n = steps.length;
    this.step = Math.max(0, Math.min(index, n - 1));
    steps.forEach((s, k) => { s.hidden = k !== this.step; });
    this.el.toggleAttribute('data-last', this.step === n - 1);
    const back = this.el.querySelector('#q-back');
    if (back) back.hidden = this.step === 0;
    const count = document.getElementById('q-n');
    if (count) count.textContent = `${this.step + 1} of ${n}`;
    if (!focus) return;
    this.setError(false);
    const step = steps[this.step];
    const radios = stepRadios(step);
    const first = radios.find((r) => r.checked) || radios[0] || step.querySelector('textarea');
    if (first) first.focus({preventScroll: true});
  },

  setError(on) {
    const err = this.el.querySelector('.q-err');
    if (err) err.hidden = !on;
  },

  onAnswerSubmit(e) {
    const steps = this.steps();
    const step = steps[this.step];
    if (!step) return;
    if (!stepAnswered(step)) {
      e.preventDefault();
      e.stopPropagation();
      this.setError(true);
      const radios = stepRadios(step);
      const picked = radios.find((r) => r.checked);
      const target = picked && picked.value === 'own'
        ? step.querySelector('.own-i')
        : radios[0] || step.querySelector('textarea');
      if (target) target.focus();
      return;
    }
    if (this.step < steps.length - 1) {
      e.preventDefault();
      e.stopPropagation();
      this.showStep(this.step + 1, true);
    }
  },

  onPick(radio) {
    if (radio.type !== 'radio') return;
    this.setError(false);
    if (radio.value !== 'own') return;
    const own = radio.closest('.qstep')?.querySelector('.own-i');
    // After the click that picked it has settled focus on the radio.
    if (own) setTimeout(() => own.focus(), 0);
  },

  onAnswerKey(e) {
    if (e.metaKey || e.ctrlKey || e.altKey || e.isComposing) return;
    const target = e.target;
    if (isTyping(target)) {
      if (e.key === 'Enter' && target.classList.contains('own-i')) {
        e.preventDefault();
        this.el.requestSubmit();
      }
      return;
    }
    if (/^[1-9]$/.test(e.key)) {
      const step = this.steps()[this.step];
      const radio = step && stepRadios(step)[Number(e.key) - 1];
      if (!radio || radio.disabled) return;
      e.preventDefault();
      radio.checked = true;
      this.onPick(radio);
      if (radio.value !== 'own') radio.focus();
      return;
    }
    if (e.key === 'Enter' && target.type === 'radio') {
      e.preventDefault();
      this.el.requestSubmit();
    }
  },

  clearAnswers() {
    this.steps().forEach((step) => {
      stepRadios(step).forEach((r) => { r.checked = false; });
      step.querySelectorAll('.own-i, textarea').forEach((field) => { field.value = ''; });
    });
    this.setError(false);
  }
};

// The task inspector's Private chat pill (#ow-chat): the click keeps where the
// task page was; coming back within 30 minutes restores it and puts focus back
// on the pill.
const PrivateChatReturn = {
  mounted() {
    const key = `cy-ret:${this.el.dataset.issueId}`;
    this.el.addEventListener('click', (e) => {
      if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
      const main = document.getElementById('main-content');
      storeSet(key, JSON.stringify({m: main ? main.scrollTop : 0, y: window.scrollY, t: Date.now()}));
    });

    const raw = storeGet(key);
    if (!raw) return;
    storeSet(key, null);
    let spot = null;
    try {
      spot = JSON.parse(raw);
    } catch (_e) {
      return;
    }
    if (!spot || !(Date.now() - Number(spot.t) < RETURN_TTL_MS)) return;
    const main = document.getElementById('main-content');
    if (main) main.scrollTop = Number(spot.m) || 0;
    window.scrollTo(0, Number(spot.y) || 0);
    this.el.focus({preventScroll: true});
  }
};

function mainScroller() {
  return document.getElementById('main-content');
}

// Scrolls only as far as the newest message needs to be in view (the page's
// scroll-padding keeps the composer under it), never to the page's foot, so
// the room's header stays when it fits.
function showNewest(conv) {
  const newest = conv.querySelector('.cl > li:last-child');
  if (!newest) return;
  newest.scrollIntoView({block: 'nearest'});
  settleHeader(mainScroller());
}

// Phones: the sticky crumb band never leaves the room's header cut in half.
// Scroll on until the segments sit 8 px under the band (the header hidden), or
// back to the top when the page cannot scroll that far (the header whole).
function settleHeader(main) {
  if (!main || !window.matchMedia('(max-width: 640px)').matches) return;
  const band = main.querySelector('.ctx');
  const head = main.querySelector('.rhd');
  const seg = head?.querySelector('.rseg');
  if (!band || !seg) return;
  const edge = band.getBoundingClientRect().bottom;
  const left = seg.getBoundingClientRect().top - edge - 8;
  if (head.getBoundingClientRect().top >= edge || left <= 0) return;
  const room = main.scrollHeight - main.clientHeight - main.scrollTop;
  main.scrollTop = left <= room ? main.scrollTop + left : 0;
}

// The room's conversation (#conv): open at the newest message, and follow new
// ones only while the reader is at the end (not while reading back).
const RoomScroll = {
  mounted() {
    showNewest(this.el);
  },
  beforeUpdate() {
    const main = mainScroller();
    this.atEnd = !main || main.scrollHeight - main.scrollTop - main.clientHeight <= NEAR_END_PX;
  },
  updated() {
    if (this.atEnd) showNewest(this.el);
  }
};

const litTimers = new WeakMap();

// A mention chip (.mch[data-t]) lights its ticket on the Desk for 600 ms.
function lightTicket(id) {
  if (!id) return;
  document.querySelectorAll('.tkt[data-t]').forEach((ticket) => {
    if (ticket.dataset.t !== id || !ticket.getClientRects().length) return;
    ticket.classList.remove('is-lit');
    void ticket.offsetWidth;
    ticket.classList.add('is-lit');
    clearTimeout(litTimers.get(ticket));
    litTimers.set(ticket, setTimeout(() => ticket.classList.remove('is-lit'), LIT_MS));
  });
}

function onMentionChip(e) {
  const chip = e.target.closest?.('.mch');
  if (!chip) return;
  if (e.type === 'pointerover' && chip.contains(e.relatedTarget)) return;
  lightTicket(chip.dataset.t);
}

// Escape inside an open inline confirm (.ic) is its No (MK:2244-2246). An open
// popover or inspector sheet closes first, through its own Escape handler, so
// the event is never swallowed here.
function onConfirmEscape(e) {
  if (e.key !== 'Escape') return;
  const no = e.target.closest?.('.ic')?.querySelector('.ic-n');
  if (!no || document.querySelector('.pop:not([hidden]), #insp.is-sheet')) return;
  no.click();
}

// Space on the brief (.brf-t[role=button]) opens its editor like a click, and
// does not scroll the page. Enter already reaches the server via phx-keydown.
function onBriefSpace(e) {
  if (e.key !== ' ' || !e.target.matches?.('.brf-t[role="button"]')) return;
  e.preventDefault();
  if (!e.repeat) e.target.click();
}

// The server's push_event("rooms:open", %{id}) runs the element's data-open JS.
function onRoomsOpen(e) {
  const el = e.detail?.id && document.getElementById(e.detail.id);
  const js = el?.getAttribute('data-open');
  if (js && window.liveSocket) window.liveSocket.execJS(el, js);
}

export const RoomsHooks = {ScopedComposer, AutoGrow, QuestionPicker, PrivateChatReturn, RoomScroll};

export function installRooms() {
  document.addEventListener('focusin', onMentionChip);
  document.addEventListener('pointerover', onMentionChip);
  document.addEventListener('keydown', onConfirmEscape);
  document.addEventListener('keydown', onBriefSpace);
  window.addEventListener('phx:rooms:open', onRoomsOpen);
}
