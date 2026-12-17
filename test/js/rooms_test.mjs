// Run with: node --test test/js/rooms_test.mjs
//
// Rooms client behaviour (assets/js/rooms.js, spec 04 §S4): the scoped composer,
// the question picker, the return from a room to its task, the room's scroll,
// mention lights and the inline confirm's Escape; plus the app.js shell pieces
// (⌘↵ only for the owning form, the m key, the Team dot, the current mate).
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const roomsSource = await readFile(new URL("../../assets/js/rooms.js", import.meta.url), "utf8");
const appSource = await readFile(new URL("../../assets/js/app.js", import.meta.url), "utf8");

// ---------------------------------------------------------------------------
// Fakes: just the DOM surface rooms.js touches.

function makeEl(tagName = "DIV", props = {}) {
  const attrs = new Map();
  const classes = new Set();
  const listeners = {};
  const el = {
    tagName,
    dataset: {},
    hidden: false,
    style: {},
    children: [],
    inserted: [],
    isConnected: true,
    focusCalls: [],
    clicks: 0,
    listeners,
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
      toggle(c, force) {
        const on = force === undefined ? !classes.has(c) : !!force;
        if (on) classes.add(c);
        else classes.delete(c);
        return on;
      }
    },
    get className() {
      return [...classes].join(" ");
    },
    set className(value) {
      classes.clear();
      String(value).split(/\s+/).filter(Boolean).forEach((c) => classes.add(c));
    },
    setAttribute: (name, value) => attrs.set(name, String(value)),
    getAttribute: (name) => (attrs.has(name) ? attrs.get(name) : null),
    hasAttribute: (name) => attrs.has(name),
    removeAttribute: (name) => attrs.delete(name),
    toggleAttribute(name, force) {
      const on = force === undefined ? !attrs.has(name) : !!force;
      if (on) attrs.set(name, "");
      else attrs.delete(name);
      return on;
    },
    addEventListener(type, fn, capture) {
      (listeners[type] ||= []).push({fn, capture: !!capture});
    },
    getClientRects: () => (el.hidden ? [] : [{}]),
    focus(opts) {
      el.focusCalls.push(opts || null);
    },
    click() {
      el.clicks += 1;
    },
    append(...nodes) {
      el.children.push(...nodes);
    },
    replaceChildren(...nodes) {
      el.children = nodes;
    },
    after(node) {
      el.inserted.push(node);
      node.isConnected = true;
    },
    remove() {
      el.isConnected = false;
    },
    closest: () => null,
    querySelector: () => null,
    querySelectorAll: () => []
  };
  return Object.assign(el, props);
}

function fire(el, type, props = {}) {
  const event = {
    type,
    target: el,
    defaultPrevented: false,
    propagationStopped: false,
    preventDefault() {
      this.defaultPrevented = true;
    },
    stopPropagation() {
      this.propagationStopped = true;
    },
    ...props
  };
  // Capture listeners first, as the DOM does at the target.
  const all = el.listeners[type] || [];
  [...all.filter((l) => l.capture), ...all.filter((l) => !l.capture)].forEach(({fn}) => fn(event));
  return event;
}

function fakeStorage() {
  const map = new Map();
  return {
    map,
    getItem: (key) => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => map.set(key, String(value)),
    removeItem: (key) => map.delete(key)
  };
}

const timers = [];
const ctx = {
  document: null,
  window: null,
  sessionStorage: fakeStorage(),
  setTimeout(fn, ms) {
    timers.push({fn, ms, live: true});
    return timers.length;
  },
  clearTimeout(id) {
    if (timers[id - 1]) timers[id - 1].live = false;
  }
};
vm.createContext(ctx);
vm.runInContext(
  `${roomsSource.replace(/^export /gm, "")}\nthis.__rooms = {RoomsHooks, installRooms};`,
  ctx
);
const {RoomsHooks, installRooms} = ctx.__rooms;

function runTimers() {
  timers.splice(0).filter((t) => t.live).forEach((t) => t.fn());
}

function documentWith(extra = {}) {
  return {
    createElement: (tag) => makeEl(tag.toUpperCase(), {isConnected: false}),
    getElementById: () => null,
    querySelectorAll: () => [],
    ...extra
  };
}

function hookOn(name, el) {
  const handlers = {};
  const hook = Object.assign(Object.create(RoomsHooks[name]), {
    el,
    handleEvent: (event, callback) => {
      handlers[event] = callback;
    }
  });
  hook.mounted();
  return {hook, handlers};
}

// ---------------------------------------------------------------------------
// ScopedComposer

const KEY_CHAT = "cy-draft:c1:u1:chat:a1";
const KEY_TASK = "cy-draft:c1:u1:task:i1";

function composer({scope = "chat:a1", key = KEY_CHAT, value = "", mentions = null} = {}) {
  ctx.document = documentWith();
  const field = makeEl("TEXTAREA", {value, selectionStart: value.length, selectionEnd: value.length, scrollHeight: 100});
  field.setSelectionRange = (start, end) => {
    field.selectionStart = start;
    field.selectionEnd = end;
  };
  const box = makeEl("DIV");
  box.className = "cmp-b";
  const form = makeEl("FORM");
  form.dataset.scope = scope;
  form.dataset.draftKey = key;
  if (mentions) form.dataset.mentions = JSON.stringify(mentions);
  form.querySelector = (selector) => ({textarea: field, ".cmp-b": box})[selector] || null;
  form.submits = [];
  form.requestSubmit = () => form.submits.push(fire(form, "submit"));
  const {hook, handlers} = hookOn("ScopedComposer", form);
  return {hook, handlers, form, field, box};
}

function type(field, value) {
  field.value = value;
  field.selectionStart = field.selectionEnd = value.length;
  fire(field, "input");
}

function key(target, keyName, mods = {}) {
  return fire(target, "keydown", {key: keyName, metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, ...mods});
}

test("ScopedComposer keeps one draft per scope and restores it after a remount", () => {
  ctx.sessionStorage = fakeStorage();
  const chat = composer();
  type(chat.field, "how much did you do today?");
  assert.equal(ctx.sessionStorage.getItem(KEY_CHAT), "how much did you do today?");

  const task = composer({scope: "task:i1", key: KEY_TASK});
  assert.equal(task.field.value, "", "another scope starts empty");
  type(task.field, "task note");

  const again = composer();
  assert.equal(again.field.value, "how much did you do today?");
  assert.equal(composer({scope: "task:i1", key: KEY_TASK}).field.value, "task note");

  type(again.field, "   ");
  assert.equal(ctx.sessionStorage.getItem(KEY_CHAT), null, "a blank field keeps no draft");
});

test("ScopedComposer leaves a field that already holds text as it is", () => {
  ctx.sessionStorage = fakeStorage();
  ctx.sessionStorage.setItem(KEY_CHAT, "old draft");
  assert.equal(composer({value: "typed"}).field.value, "typed");
});

test("ScopedComposer toggles data-has-text and grows to at most 240 px", () => {
  ctx.sessionStorage = fakeStorage();
  const {form, field, hook} = composer();
  assert.equal(form.hasAttribute("data-has-text"), false);
  assert.equal(field.style.height, "102px");

  type(field, "hi");
  assert.equal(form.hasAttribute("data-has-text"), true);

  field.scrollHeight = 900;
  type(field, "");
  assert.equal(form.hasAttribute("data-has-text"), false);
  assert.equal(field.style.height, "240px");

  // A patch strips nothing the hook owns: updated() re-applies it.
  field.value = "kept";
  form.removeAttribute("data-has-text");
  hook.updated();
  assert.equal(form.hasAttribute("data-has-text"), true);
});

test("composer:sent clears only its own scope, with its draft", () => {
  ctx.sessionStorage = fakeStorage();
  const {handlers, field, form} = composer();
  type(field, "sent text");

  handlers["composer:sent"]({scope: "task:i1"});
  assert.equal(field.value, "sent text");
  assert.equal(ctx.sessionStorage.getItem(KEY_CHAT), "sent text");

  handlers["composer:sent"]({scope: "chat:a1"});
  assert.equal(field.value, "");
  assert.equal(ctx.sessionStorage.getItem(KEY_CHAT), null);
  assert.equal(form.hasAttribute("data-has-text"), false);
});

test("composer:fill sets the text, keeps it as the draft and puts the caret at the end", () => {
  ctx.sessionStorage = fakeStorage();
  const {handlers, field, form} = composer({scope: "task:i1", key: KEY_TASK});

  handlers["composer:fill"]({scope: "chat:a1", text: "not mine"});
  assert.equal(field.value, "");

  handlers["composer:fill"]({scope: "task:i1", text: "Update for you: "});
  assert.equal(field.value, "Update for you: ");
  assert.equal(ctx.sessionStorage.getItem(KEY_TASK), "Update for you: ");
  assert.equal(form.hasAttribute("data-has-text"), true);
  assert.equal(field.focusCalls.length, 1);
  assert.equal(field.selectionStart, 16);
  assert.equal(field.selectionEnd, 16);
});

test("a blank send is stopped before LiveView and focuses the field; text goes through", () => {
  ctx.sessionStorage = fakeStorage();
  const {form, field} = composer();

  const blank = fire(form, "submit");
  assert.equal(blank.defaultPrevented, true);
  assert.equal(blank.propagationStopped, true);
  assert.equal(field.focusCalls.length, 1);

  type(field, "hello");
  const sent = fire(form, "submit");
  assert.equal(sent.defaultPrevented, false);
  assert.equal(sent.propagationStopped, false);
});

test("Cmd/Ctrl+Enter submits only its own form and stops there; plain Enter types a newline", () => {
  ctx.sessionStorage = fakeStorage();
  const {form, field} = composer();
  type(field, "ship it");

  for (const mods of [{metaKey: true}, {ctrlKey: true}]) {
    const e = key(field, "Enter", mods);
    assert.equal(e.defaultPrevented, true);
    assert.equal(e.propagationStopped, true, "the page's ⌘↵ never sees it");
  }
  assert.equal(form.submits.length, 2);

  const plain = key(field, "Enter");
  assert.equal(plain.defaultPrevented, false);
  assert.equal(form.submits.length, 2);
});

const TEAM = [
  {handle: "ceo", name: "CEO", initials: "CE"},
  {handle: "engineer-1", name: "Engineer 1", initials: "E1"},
  {handle: "engineer-2", name: "Engineer 2", initials: "E2"},
  {handle: "pm", name: "PM", initials: "PM"},
  {handle: "cto", name: "CTO", initials: "CT"},
  {handle: "designer", name: "Designer", initials: "DE"},
  {handle: "qa", name: "QA", initials: "QA"}
];

function optionHandles(list) {
  return list.children.map((o) => o.dataset.handle);
}

test("@ lists at most 6 teammates under the box, filtered by name or handle", () => {
  ctx.sessionStorage = fakeStorage();
  const {field, box, hook} = composer({mentions: TEAM});

  type(field, "ask @");
  const list = box.inserted[0];
  assert.ok(list, "the list is placed right after .cmp-b");
  assert.equal(list.className, "pop mn");
  assert.equal(list.getAttribute("role"), "listbox");
  assert.equal(list.children.length, 6);

  type(field, "ask @eng");
  assert.deepEqual(optionHandles(hook.mentionList), ["engineer-1", "engineer-2"]);
  const [first] = hook.mentionList.children;
  assert.equal(first.getAttribute("role"), "option");
  assert.equal(first.getAttribute("aria-selected"), "true");
  assert.equal(first.className, "po");

  type(field, "ask @zz");
  assert.equal(hook.mentionList, null, "no match closes the list");

  type(field, "mail me at a@c");
  assert.equal(hook.mentionList, null, "an email address is not a mention");
});

test("arrows move the pick, Enter and Tab insert @handle and a space, Escape closes", () => {
  ctx.sessionStorage = fakeStorage();
  const {field, form, hook} = composer({mentions: TEAM});

  type(field, "ping @eng please");
  // the caret sits right after "@eng"
  field.selectionStart = field.selectionEnd = "ping @eng".length;
  fire(field, "input");
  key(field, "ArrowDown");
  assert.equal(hook.mentionList.children[1].getAttribute("aria-selected"), "true");

  const enter = key(field, "Enter");
  assert.equal(enter.defaultPrevented, true);
  assert.equal(field.value, "ping @engineer-2  please");
  assert.equal(field.selectionStart, "ping @engineer-2 ".length);
  assert.equal(hook.mentionList, null);
  assert.equal(form.submits.length, 0, "Enter in the list never sends");
  assert.equal(ctx.sessionStorage.getItem(KEY_CHAT), "ping @engineer-2  please");

  type(field, "and @c");
  key(field, "Tab");
  assert.equal(field.value, "and @ceo ");

  type(field, "and @p");
  const esc = key(field, "Escape");
  assert.equal(esc.propagationStopped, true, "Escape closes the list only");
  assert.equal(hook.mentionList, null);
  assert.equal(field.value, "and @p");
});

test("the mention list comes back after a patch removed it", () => {
  ctx.sessionStorage = fakeStorage();
  const {field, box, hook} = composer({mentions: TEAM});
  type(field, "@p");
  const list = hook.mentionList;
  list.isConnected = false; // a LiveView patch dropped the client-made node
  hook.updated();
  assert.equal(box.inserted.length, 2);
  assert.equal(list.isConnected, true);
});

test("without data-mentions an @ shows nothing", () => {
  ctx.sessionStorage = fakeStorage();
  const {field, box} = composer();
  type(field, "@ceo");
  assert.equal(box.inserted.length, 0);
});

// ---------------------------------------------------------------------------
// AutoGrow

test("AutoGrow grows its textarea on mount and on input", () => {
  const area = makeEl("TEXTAREA", {scrollHeight: 50});
  hookOn("AutoGrow", area);
  assert.equal(area.style.height, "52px");
  area.scrollHeight = 500;
  fire(area, "input");
  assert.equal(area.style.height, "240px");
});

// ---------------------------------------------------------------------------
// QuestionPicker

function radio(step, value) {
  const r = makeEl("INPUT", {type: "radio", value, checked: false, disabled: false});
  r.closest = (selector) => (selector === ".qstep" ? step : null);
  return r;
}

// Three questions: two with options (the first has "Your own answer"), one free text.
function picker(iid = "int-1") {
  const count = makeEl("SPAN");
  ctx.document = documentWith({getElementById: (id) => (id === "q-n" ? count : null)});

  const steps = [0, 1, 2].map(() => makeEl("FIELDSET"));
  steps.forEach((s, i) => {
    s.hidden = i > 0;
  });
  const own = makeEl("INPUT", {type: "text", value: ""});
  own.classList.add("own-i");
  const free = makeEl("TEXTAREA", {value: ""});
  const radios = [
    ["Global", "United States", "own"].map((v) => radio(steps[0], v)),
    ["Same list", "Separate EV list"].map((v) => radio(steps[1], v)),
    []
  ];
  steps.forEach((s, i) => {
    s.querySelectorAll = (selector) =>
      selector === 'input[type="radio"]'
        ? radios[i]
        : selector === ".own-i, textarea"
          ? [i === 0 && own, i === 2 && free].filter(Boolean)
          : [];
    s.querySelector = (selector) =>
      (selector === ".own-i" && i === 0 && own) || (selector === "textarea" && i === 2 && free) || null;
  });

  const back = makeEl("BUTTON");
  back.hidden = true;
  back.closest = (selector) => (selector === "#q-back" ? back : null);
  const err = makeEl("P");
  err.hidden = true;
  const form = makeEl("FORM");
  form.dataset.iid = iid;
  form.querySelectorAll = (selector) => (selector === "fieldset.qstep" ? steps : []);
  form.querySelector = (selector) => ({"#q-back": back, ".q-err": err})[selector] || null;
  form.submits = [];
  form.requestSubmit = () => form.submits.push(fire(form, "submit"));

  const {hook} = hookOn("QuestionPicker", form);
  return {hook, form, steps, radios, own, free, back, err, count};
}

const visible = (steps) => steps.map((s) => !s.hidden);

// Events reach the hook's listeners on the form (they bubble there in the DOM).
function keyIn(form, target, keyName, mods = {}) {
  return fire(form, "keydown", {target, key: keyName, metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, ...mods});
}

test("QuestionPicker starts on step 1 of n with Back hidden", () => {
  const {form, steps, back, count} = picker();
  assert.deepEqual(visible(steps), [true, false, false]);
  assert.equal(back.hidden, true);
  assert.equal(count.textContent, "1 of 3");
  assert.equal(form.hasAttribute("data-last"), false);
});

test("Next before an answer is stopped and says so; with an answer it moves on", () => {
  const {form, steps, radios, err, back, count} = picker();

  const empty = fire(form, "submit");
  assert.equal(empty.defaultPrevented, true);
  assert.equal(empty.propagationStopped, true, "LiveView never sees an early submit");
  assert.equal(err.hidden, false);
  assert.equal(radios[0][0].focusCalls.length, 1, "the first tile takes focus");

  radios[0][1].checked = true;
  fire(form, "change", {target: radios[0][1]});
  assert.equal(err.hidden, true);

  const next = fire(form, "submit");
  assert.equal(next.defaultPrevented, true);
  assert.equal(next.propagationStopped, true);
  assert.deepEqual(visible(steps), [false, true, false]);
  assert.equal(back.hidden, false);
  assert.equal(count.textContent, "2 of 3");
});

test("Back keeps the answers; the last step sets data-last and its submit goes through", () => {
  const {form, steps, radios, free, back} = picker();
  radios[0][0].checked = true;
  fire(form, "submit");
  radios[1][1].checked = true;
  fire(form, "submit");
  assert.deepEqual(visible(steps), [false, false, true]);
  assert.equal(form.hasAttribute("data-last"), true);

  fire(form, "click", {target: back});
  assert.deepEqual(visible(steps), [false, true, false]);
  assert.equal(form.hasAttribute("data-last"), false);
  assert.equal(radios[1][1].checked, true, "the answer is still picked");
  assert.equal(radios[1][1].focusCalls.length, 1, "focus returns to the picked tile");

  fire(form, "submit");
  const focused = free.focusCalls.length;
  const blankFree = fire(form, "submit");
  assert.equal(blankFree.defaultPrevented, true, "an empty free-text answer is refused");
  assert.equal(free.focusCalls.length, focused + 1, "the free-text field takes focus");

  free.value = "Use last year's list";
  const send = fire(form, "submit");
  assert.equal(send.defaultPrevented, false);
  assert.equal(send.propagationStopped, false);
});

test("keys 1-9 pick the n-th tile, but not while typing the own answer", () => {
  const {form, radios, own} = picker();

  const two = keyIn(form, radios[0][0], "2");
  assert.equal(two.defaultPrevented, true);
  assert.equal(radios[0][1].checked, true);
  assert.equal(radios[0][1].focusCalls.length, 1);

  assert.equal(keyIn(form, radios[0][0], "9").defaultPrevented, false, "no ninth tile");

  keyIn(form, radios[0][0], "3");
  assert.equal(radios[0][2].checked, true);
  runTimers();
  assert.equal(own.focusCalls.length, 1, "the own tile moves the caret into its field");

  radios[0][0].checked = false;
  const typing = keyIn(form, own, "1");
  assert.equal(typing.defaultPrevented, false);
  assert.equal(radios[0][0].checked, false);

  assert.equal(keyIn(form, radios[0][0], "1", {metaKey: true}).defaultPrevented, false);
  assert.equal(form.submits.length, 0);
});

test("the own answer needs its text; Enter on a tile or in the own field is Next", () => {
  const {form, steps, radios, own, err} = picker();
  radios[0][2].checked = true;
  fire(form, "change", {target: radios[0][2]});
  runTimers();

  keyIn(form, radios[0][2], "Enter");
  assert.equal(form.submits.length, 1);
  assert.equal(form.submits[0].defaultPrevented, true);
  assert.equal(err.hidden, false);
  assert.ok(own.focusCalls.length >= 2, "the empty own field takes focus");

  own.value = "Asia";
  const enter = keyIn(form, own, "Enter");
  assert.equal(enter.defaultPrevented, true);
  assert.equal(form.submits.length, 2);
  assert.deepEqual(visible(steps), [false, true, false]);
});

test("another interaction starts the picker over at step 1 with no answers", () => {
  const {hook, form, steps, radios, own, back, count} = picker("int-1");
  radios[0][2].checked = true;
  own.value = "Asia";
  fire(form, "submit");
  assert.deepEqual(visible(steps), [false, true, false]);

  // A patch for the same interaction keeps the step.
  steps[1].hidden = true; // the server's render
  hook.updated();
  assert.deepEqual(visible(steps), [false, true, false]);

  form.dataset.iid = "int-2";
  hook.updated();
  assert.deepEqual(visible(steps), [true, false, false]);
  assert.equal(back.hidden, true);
  assert.equal(count.textContent, "1 of 3");
  assert.equal(radios[0][2].checked, false);
  assert.equal(own.value, "");
});

// ---------------------------------------------------------------------------
// PrivateChatReturn

function chatPill(issueId = "i1") {
  const main = makeEl("MAIN", {scrollTop: 640});
  const scrolled = [];
  ctx.document = documentWith({getElementById: (id) => (id === "main-content" ? main : null)});
  ctx.window = {scrollY: 12, scrollTo: (x, y) => scrolled.push([x, y])};
  const pill = makeEl("A");
  pill.dataset.issueId = issueId;
  const {hook} = hookOn("PrivateChatReturn", pill);
  return {hook, pill, main, scrolled};
}

test("PrivateChatReturn keeps the task's place on click and restores it on return", () => {
  ctx.sessionStorage = fakeStorage();
  ctx.Date = {now: () => 1_000_000};
  const first = chatPill();
  fire(first.pill, "click", {metaKey: false, ctrlKey: false, shiftKey: false, altKey: false});
  const stored = JSON.parse(ctx.sessionStorage.getItem("cy-ret:i1"));
  assert.equal(stored.m, 640);
  assert.equal(stored.y, 12);
  assert.equal(stored.t, 1_000_000);

  ctx.Date = {now: () => 1_000_000 + 29 * 60 * 1000};
  const back = chatPill();
  assert.equal(back.main.scrollTop, 640);
  assert.deepEqual(back.scrolled[0], [0, 12]);
  assert.equal(back.pill.focusCalls.length, 1);
  assert.equal(back.pill.focusCalls[0].preventScroll, true);
  assert.equal(ctx.sessionStorage.getItem("cy-ret:i1"), null, "the entry is used once");
});

test("an entry older than 30 minutes, or for another task, restores nothing", () => {
  ctx.sessionStorage = fakeStorage();
  ctx.sessionStorage.setItem("cy-ret:i1", JSON.stringify({m: 400, y: 0, t: 0}));
  ctx.Date = {now: () => 31 * 60 * 1000};
  const stale = chatPill();
  assert.equal(stale.pill.focusCalls.length, 0);
  assert.equal(stale.scrolled.length, 0);
  assert.equal(ctx.sessionStorage.getItem("cy-ret:i1"), null);

  ctx.sessionStorage.setItem("cy-ret:i2", JSON.stringify({m: 400, y: 0, t: 31 * 60 * 1000}));
  const other = chatPill("i1");
  assert.equal(other.pill.focusCalls.length, 0);

  fire(other.pill, "click", {metaKey: true});
  assert.equal(ctx.sessionStorage.getItem("cy-ret:i1"), null, "a new-tab click keeps nothing");
});

// ---------------------------------------------------------------------------
// RoomScroll

test("RoomScroll shows the newest message, never the page's foot, and follows only a reader at the end", () => {
  const main = makeEl("MAIN", {scrollTop: 0, scrollHeight: 2000, clientHeight: 800});
  ctx.document = documentWith({getElementById: (id) => (id === "main-content" ? main : null)});
  ctx.window = {matchMedia: () => ({matches: false})};
  const scrolls = [];
  let newest = makeEl("LI", {scrollIntoView: (opts) => scrolls.push({li: newest, opts})});
  const conv = makeEl("SECTION", {
    querySelector: (selector) => (selector === ".cl > li:last-child" ? newest : null)
  });
  const {hook} = hookOn("RoomScroll", conv);
  assert.equal(scrolls.length, 1);
  assert.equal(JSON.stringify(scrolls[0].opts), JSON.stringify({block: "nearest"}));
  assert.equal(main.scrollTop, 0, "the page itself is not sent to its foot");

  const first = newest;
  main.scrollTop = 1100; // 100 px from the end
  hook.beforeUpdate();
  newest = makeEl("LI", {scrollIntoView: (opts) => scrolls.push({li: newest, opts})});
  main.scrollHeight = 2300;
  hook.updated();
  assert.equal(scrolls.length, 2);
  assert.notEqual(scrolls[1].li, first, "the new newest message is shown");

  main.scrollTop = 500; // reading back
  hook.beforeUpdate();
  main.scrollHeight = 2600;
  hook.updated();
  assert.equal(scrolls.length, 2);
  assert.equal(main.scrollTop, 500);
});

test("RoomScroll on an empty room scrolls nothing", () => {
  const main = makeEl("MAIN", {scrollTop: 0, scrollHeight: 900, clientHeight: 800});
  ctx.document = documentWith({getElementById: (id) => (id === "main-content" ? main : null)});
  hookOn("RoomScroll", makeEl("SECTION"));
  assert.equal(main.scrollTop, 0);
});

// A phone room (F2): the sticky crumb band ends at 64 px; at scrollTop 0 the
// header starts at 72 and its segments at 156. Showing the newest message
// scrolls the page to `nearest` (capped by the page's own length).
function phoneRoom({overflow, nearest, phone = true}) {
  const media = [];
  ctx.window = {
    matchMedia: (query) => {
      media.push(query);
      return {matches: phone};
    }
  };
  const main = makeEl("MAIN", {scrollTop: 0, clientHeight: 844, scrollHeight: 844 + overflow});
  const rect = (top) => () => ({top: top - main.scrollTop, bottom: top + 72 - main.scrollTop});
  const band = makeEl("HEADER", {getBoundingClientRect: () => ({top: 6, bottom: 64})});
  const seg = makeEl("NAV", {getBoundingClientRect: rect(156)});
  const head = makeEl("HEADER", {
    getBoundingClientRect: rect(72),
    querySelector: (selector) => (selector === ".rseg" ? seg : null)
  });
  main.querySelector = (selector) => ({".ctx": band, ".rhd": head})[selector] || null;
  ctx.document = documentWith({getElementById: (id) => (id === "main-content" ? main : null)});
  const newest = makeEl("LI", {
    scrollIntoView: () => {
      main.scrollTop = Math.min(nearest, overflow);
    }
  });
  const conv = makeEl("SECTION", {
    querySelector: (selector) => (selector === ".cl > li:last-child" ? newest : null)
  });
  hookOn("RoomScroll", conv);
  return {main, seg, media};
}

test("RoomScroll on a phone never leaves the header cut: it scrolls on until the segments sit under the band", () => {
  const {main, seg, media} = phoneRoom({overflow: 200, nearest: 58});
  assert.deepEqual(media, ["(max-width: 640px)"]);
  assert.equal(main.scrollTop, 84);
  assert.equal(seg.getBoundingClientRect().top, 72, "the segments sit 8 px under the band");
});

test("RoomScroll on a phone goes back to the top when the page cannot hide the header", () => {
  // The Simple room of the smoke: 58 px of page past the screen, less than the header.
  const {main} = phoneRoom({overflow: 58, nearest: 58});
  assert.equal(main.scrollTop, 0, "the header is whole rather than cut");
});

test("RoomScroll on a phone leaves a whole or a fully hidden header alone, and a wide room as it is", () => {
  assert.equal(phoneRoom({overflow: 0, nearest: 0}).main.scrollTop, 0);
  assert.equal(phoneRoom({overflow: 400, nearest: 150}).main.scrollTop, 150);
  assert.equal(phoneRoom({overflow: 58, nearest: 58, phone: false}).main.scrollTop, 58);
});

// ---------------------------------------------------------------------------
// installRooms: mention lights and the inline confirm's Escape

function installed(tickets, byId = {}) {
  const listeners = {};
  ctx.window = {
    liveSocket: {calls: [], execJS(el, js) { this.calls.push([el, js]); }},
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn)
  };
  ctx.document = documentWith({
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn),
    querySelector: () => null,
    querySelectorAll: (selector) => (selector === ".tkt[data-t]" ? tickets : []),
    getElementById: (id) => byId[id] || null
  });
  installRooms();
  return (type, event) => (listeners[type] || []).forEach((fn) => fn(event));
}

function ticket(id, shown = true) {
  const t = makeEl("A", {offsetWidth: 300});
  t.dataset.t = id;
  t.hidden = !shown;
  return t;
}

test("a mention chip lights its visible Desk ticket for 600 ms", () => {
  timers.length = 0;
  const lit = ticket("LLM-7");
  const other = ticket("LLM-8");
  const phoneHidden = ticket("LLM-7", false);
  const dispatch = installed([lit, other, phoneHidden]);
  const chip = makeEl("A");
  chip.dataset.t = "LLM-7";
  chip.contains = () => false;
  const inner = {closest: (selector) => (selector === ".mch" ? chip : null)};

  dispatch("focusin", {type: "focusin", target: inner});
  assert.equal(lit.classList.contains("is-lit"), true);
  assert.equal(other.classList.contains("is-lit"), false);
  assert.equal(phoneHidden.classList.contains("is-lit"), false);
  assert.equal(timers.at(-1).ms, 600);

  runTimers();
  assert.equal(lit.classList.contains("is-lit"), false);

  dispatch("pointerover", {type: "pointerover", target: inner, relatedTarget: null});
  assert.equal(lit.classList.contains("is-lit"), true);
  runTimers();

  // Moving between the chip's own children does not light it again.
  chip.contains = () => true;
  dispatch("pointerover", {type: "pointerover", target: inner, relatedTarget: {}});
  assert.equal(lit.classList.contains("is-lit"), false);
});

test("Escape inside an inline confirm presses its No without swallowing the event", () => {
  const dispatch = installed([]);
  const no = makeEl("BUTTON");
  const confirm = makeEl("SPAN");
  confirm.querySelector = (selector) => (selector === ".ic-n" ? no : null);
  const yes = {closest: (selector) => (selector === ".ic" ? confirm : null)};

  const event = {
    key: "Escape",
    target: yes,
    prevented: false,
    stopped: false,
    preventDefault() {
      this.prevented = true;
    },
    stopPropagation() {
      this.stopped = true;
    }
  };
  dispatch("keydown", event);
  assert.equal(no.clicks, 1);
  assert.equal(event.stopped, false);
  assert.equal(event.prevented, false);

  const outside = {...event, target: {closest: () => null}};
  dispatch("keydown", outside);
  assert.equal(no.clicks, 1);
});

test("Escape closes an open popover or sheet first, not the inline confirm in it", () => {
  const dispatch = installed([]);
  const no = makeEl("BUTTON");
  const confirm = makeEl("SPAN");
  confirm.querySelector = (selector) => (selector === ".ic-n" ? no : null);
  const target = {closest: (selector) => (selector === ".ic" ? confirm : null)};
  let open = true;
  ctx.document.querySelector = (selector) =>
    open && selector === ".pop:not([hidden]), #insp.is-sheet" ? {} : null;

  const event = {key: "Escape", target, stopped: false, stopPropagation() { this.stopped = true; }};
  dispatch("keydown", event);
  assert.equal(no.clicks || 0, 0, "the popover's own Escape runs first");
  assert.equal(event.stopped, false);

  open = false;
  dispatch("keydown", {...event});
  assert.equal(no.clicks, 1, "the next Escape backs out of the confirm");
});

test("rooms:open runs the element's data-open JS; a missing element or attribute does nothing", () => {
  const panel = makeEl("DIV");
  panel.setAttribute("data-open", '[["show",{}]]');
  const bare = makeEl("DIV");
  const dispatch = installed([], {panel, bare});
  const calls = ctx.window.liveSocket.calls;

  dispatch("phx:rooms:open", {detail: {id: "panel"}});
  assert.equal(calls.length, 1);
  assert.equal(calls[0][0], panel);
  assert.equal(calls[0][1], '[["show",{}]]');

  dispatch("phx:rooms:open", {detail: {id: "bare"}});
  dispatch("phx:rooms:open", {detail: {id: "gone"}});
  dispatch("phx:rooms:open", {detail: {}});
  assert.equal(calls.length, 1);
});

test("Space on the brief clicks it without scrolling; other keys and elements are left alone", () => {
  const dispatch = installed([]);
  const brief = makeEl("P");
  brief.matches = (selector) => selector === '.brf-t[role="button"]';
  const other = makeEl("P");
  other.matches = () => false;
  const ev = (target, k, extra = {}) => ({
    key: k,
    target,
    prevented: false,
    preventDefault() {
      this.prevented = true;
    },
    ...extra
  });

  const space = ev(brief, " ");
  dispatch("keydown", space);
  assert.equal(brief.clicks, 1);
  assert.equal(space.prevented, true);

  const held = ev(brief, " ", {repeat: true});
  dispatch("keydown", held);
  assert.equal(brief.clicks, 1, "a held Space clicks once");
  assert.equal(held.prevented, true);

  // Enter goes to the server through phx-keydown, so no second click here.
  const enter = ev(brief, "Enter");
  dispatch("keydown", enter);
  assert.equal(brief.clicks, 1);
  assert.equal(enter.prevented, false);

  const elsewhere = ev(other, " ");
  dispatch("keydown", elsewhere);
  assert.equal(other.clicks, 0);
  assert.equal(elsewhere.prevented, false);
});

// ---------------------------------------------------------------------------
// app.js shell pieces

function slice(source, startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert.ok(start >= 0 && end > start, `${startMarker} … ${endMarker} is in app.js`);
  return source.slice(start, end);
}

const keySource =
  slice(appSource, "function shortcutTargetIsTextInput(", "function toggleDensityView(") +
  slice(appSource, "// Keyboard shortcuts\nconst GOTO_KEYS", "// Company switcher");

function shell({primaries = [], shortcut = null} = {}) {
  const queried = [];
  const context = {
    document: {
      querySelectorAll(selector) {
        queried.push(selector);
        return selector === "#main-content :is(.next .ink, .dc) .pw:not([disabled])" ? primaries : [];
      },
      querySelector: (selector) => (selector === "[data-room-shortcut]" ? shortcut : null),
      getElementById: () => null
    },
    setTimeout: () => 0,
    clearTimeout: () => {},
    toggleDensityView: () => false,
    toggleUIMode: () => {},
    currentUIMode: () => "simple"
  };
  vm.runInNewContext(`${keySource}\nthis.handleKeydown = handleKeydown;`, context);
  return {handleKeydown: context.handleKeydown, queried};
}

function press(handleKeydown, target, keyName, mods = {}) {
  const event = {
    key: keyName,
    target,
    metaKey: false,
    ctrlKey: false,
    altKey: false,
    shiftKey: false,
    defaultPrevented: false,
    preventDefault() {
      this.defaultPrevented = true;
    },
    ...mods
  };
  handleKeydown(event);
  return event;
}

function field(tagName, form) {
  return {tagName, closest: (selector) => (selector === "form" ? form : null)};
}

test("Cmd/Ctrl+Enter presses the one primary from outside a field or from its own form only", () => {
  const pw = makeEl("BUTTON");
  const card = {contains: (node) => node === pw};
  const other = {contains: () => false};
  const {handleKeydown, queried} = shell({primaries: [pw]});

  assert.equal(press(handleKeydown, field("DIV", null), "Enter", {metaKey: true}).defaultPrevented, true);
  assert.equal(pw.clicks, 1);
  assert.ok(queried.includes("#main-content :is(.next .ink, .dc) .pw:not([disabled])"));

  press(handleKeydown, field("INPUT", card), "Enter", {ctrlKey: true});
  assert.equal(pw.clicks, 2, "the card's own answer field presses its primary");

  press(handleKeydown, field("TEXTAREA", null), "Enter", {metaKey: true});
  assert.equal(pw.clicks, 3, "a field in no form still presses it");

  const unrelated = press(handleKeydown, field("TEXTAREA", other), "Enter", {metaKey: true});
  assert.equal(unrelated.defaultPrevented, false);
  assert.equal(pw.clicks, 3, "a field of another form keeps ⌘↵");

  const two = shell({primaries: [pw, makeEl("BUTTON")]});
  press(two.handleKeydown, field("DIV", null), "Enter", {metaKey: true});
  assert.equal(pw.clicks, 3, "two primaries: nothing is pressed");
});

test("m follows the private chat link or focuses the room composer, never while typing", () => {
  const link = makeEl("A");
  const linkShell = shell({shortcut: link});
  const e = press(linkShell.handleKeydown, field("DIV", null), "m");
  assert.equal(e.defaultPrevented, true);
  assert.equal(link.clicks, 1);

  press(linkShell.handleKeydown, field("TEXTAREA", null), "m");
  press(linkShell.handleKeydown, field("DIV", null), "m", {metaKey: true});
  assert.equal(link.clicks, 1);

  const box = makeEl("TEXTAREA");
  const roomShell = shell({shortcut: box});
  press(roomShell.handleKeydown, field("DIV", null), "M");
  assert.equal(box.focusCalls.length, 1);
  assert.equal(box.clicks, 0);

  const none = press(shell().handleKeydown, field("DIV", null), "m");
  assert.equal(none.defaultPrevented, false);
});

const navSource = slice(appSource, "function navMatch(", "// Command palette search filter");

function mate(href) {
  const a = makeEl("A");
  a.setAttribute("href", href);
  return a;
}

test("live navigation marks the rail's row of the room you are in", () => {
  const mates = [mate("/agents/a1"), mate("/agents/a2")];
  const context = {
    window: {location: {pathname: "/agents/a2"}},
    document: {querySelectorAll: (selector) => (selector === ".roster a.mate" ? mates : [])}
  };
  vm.runInNewContext(`${navSource}\nhighlightActiveNav();`, context);
  assert.deepEqual(mates.map((a) => a.getAttribute("aria-current")), [null, "page"]);

  context.window.location.pathname = "/issues";
  vm.runInContext("highlightActiveNav();", context);
  assert.deepEqual(mates.map((a) => a.getAttribute("aria-current")), [null, null]);
});

test("team_dot shows the phone Team dot while a reply is unread and re-marks the row", () => {
  const dot = makeEl("SPAN");
  dot.classList.add("hidden");
  const mates = [mate("/agents/a1")];
  const listeners = {};
  const context = {
    window: {
      location: {pathname: "/agents/a1"},
      addEventListener: (type, fn) => {
        listeners[type] = fn;
      }
    },
    document: {
      querySelectorAll: (selector) =>
        ({'[data-nav-badge="team"]': [dot], ".roster a.mate": mates})[selector] || []
    }
  };
  const listener = slice(appSource, "window.addEventListener('phx:team_dot'", "\n});\n") + "\n});\n";
  vm.runInNewContext(`${navSource}\n${listener}`, context);

  listeners["phx:team_dot"]({detail: {on: true}});
  assert.equal(dot.classList.contains("hidden"), false);
  assert.equal(mates[0].getAttribute("aria-current"), "page");

  listeners["phx:team_dot"]({detail: {on: false}});
  assert.equal(dot.classList.contains("hidden"), true);
});
