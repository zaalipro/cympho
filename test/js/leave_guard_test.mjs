// Run with: node --test test/js/leave_guard_test.mjs
//
// The agent page's LeaveGuard hook (#agent-leave-guard, spec 03 R21): while Setup has
// unsaved changes (data-dirty="true"), a link that leaves the page asks first, and
// reload, close or a typed URL gets the browser's beforeunload prompt. Patches, hash
// links, new-tab clicks and quick create stay on the page and never ask.
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const source = await readFile(new URL("../../assets/js/app.js", import.meta.url), "utf8");

const hookStart = source.indexOf("const LeaveGuard = {");
const hookEnd = source.indexOf("\n};\n", hookStart) + 4;
assert.ok(hookStart >= 0 && hookEnd > hookStart, "the LeaveGuard hook is in app.js");
assert.match(source, /hooks: \{[^}]*\bLeaveGuard\b[^}]*\}/, "LeaveGuard is registered");

const QUESTION = "Leave without saving your Setup changes?";

// A listener target that keeps {fn, capture} per event type, like the DOM's.
function target() {
  const listeners = {};
  return {
    listeners,
    addEventListener(type, fn, capture) {
      (listeners[type] ||= []).push({fn, capture: !!capture});
    },
    removeEventListener(type, fn, capture) {
      listeners[type] = (listeners[type] || []).filter((l) => l.fn !== fn || l.capture !== !!capture);
    }
  };
}

// Mounts the hook on a fake guard element; `answer` is what confirm() returns.
function mount(dirty, answer = false) {
  const document = target();
  const window = target();
  const state = {answer, asked: []};
  const ctx = {
    document,
    window,
    confirm(message) {
      state.asked.push(message);
      return state.answer;
    }
  };
  vm.runInNewContext(`${source.slice(hookStart, hookEnd)}\nthis.hook = LeaveGuard;`, ctx);
  const el = {dataset: {dirty: String(dirty)}};
  const hook = Object.assign(Object.create(ctx.hook), {el});
  hook.mounted();
  return {hook, el, document, window, state};
}

function link(attrs) {
  const a = {
    getAttribute: (name) => (name in attrs ? attrs[name] : null),
    hasAttribute: (name) => name in attrs,
    closest: (selector) => (selector === "a[href]" && "href" in attrs ? a : null)
  };
  return a;
}

// Runs the document capture listeners, as the browser does before any window listener.
function click(guard, el, extra = {}) {
  const event = {
    target: el,
    button: 0,
    defaultPrevented: false,
    stopped: false,
    preventDefault() {
      this.defaultPrevented = true;
    },
    stopPropagation() {
      this.stopped = true;
    },
    ...extra
  };
  (guard.document.listeners.click || []).filter((l) => l.capture).forEach((l) => l.fn(event));
  return event;
}

function beforeunload(guard) {
  const event = {
    defaultPrevented: false,
    returnValue: undefined,
    preventDefault() {
      this.defaultPrevented = true;
    }
  };
  (guard.window.listeners.beforeunload || []).forEach((l) => l.fn(event));
  return event;
}

const team = () => link({href: "/agents", "data-phx-link": "redirect", "data-phx-link-state": "push"});
const settings = () => link({href: "/settings"});

test("listens on the document in the capture phase, before LiveView's window listeners", () => {
  const guard = mount(false);
  assert.equal(guard.document.listeners.click.length, 1);
  assert.equal(guard.document.listeners.click[0].capture, true);
  assert.equal(guard.window.listeners.beforeunload.length, 1);
});

test("a clean page leaves without a prompt", () => {
  const guard = mount(false);
  for (const el of [team(), settings()]) {
    const event = click(guard, el);
    assert.equal(event.defaultPrevented, false);
    assert.equal(event.stopped, false);
  }
  assert.deepEqual(guard.state.asked, []);
});

test("dirty: a live link asks, and Cancel stops it before LiveView sees it", () => {
  const guard = mount(true, false);
  const event = click(guard, team());
  assert.deepEqual(guard.state.asked, [QUESTION]);
  assert.equal(event.defaultPrevented, true);
  assert.equal(event.stopped, true);
});

test("dirty: a plain href asks, and Cancel keeps the page", () => {
  const guard = mount(true, false);
  const event = click(guard, settings());
  assert.deepEqual(guard.state.asked, [QUESTION]);
  assert.equal(event.defaultPrevented, true);
  assert.equal(event.stopped, true);
});

test("dirty: OK leaves, and the unload that follows asks no second time", () => {
  const guard = mount(true, true);
  const event = click(guard, settings());
  assert.deepEqual(guard.state.asked, [QUESTION]);
  assert.equal(event.defaultPrevented, false);
  assert.equal(event.stopped, false);
  const unload = beforeunload(guard);
  assert.equal(unload.defaultPrevented, false);
  assert.equal(unload.returnValue, undefined);
});

test("dirty: a click on the icon inside a link still asks", () => {
  const guard = mount(true, false);
  const a = team();
  const icon = {closest: (selector) => (selector === "a[href]" ? a : null)};
  assert.equal(click(guard, icon).defaultPrevented, true);
  assert.deepEqual(guard.state.asked, [QUESTION]);
});

test("dirty: patches, hash links, new tabs, downloads and quick create never ask", () => {
  const guard = mount(true, false);
  const cases = [
    [link({href: "/agents/a1?tab=configuration", "data-phx-link": "patch"})],
    [link({href: "#agent-runtime-profile"})],
    [link({href: "/agents", target: "_blank"})],
    [link({href: "/export.json", download: ""})],
    [link({href: "/issues/new", "data-quick-create-trigger": ""})],
    [team(), {metaKey: true}],
    [team(), {ctrlKey: true}],
    [team(), {shiftKey: true}],
    [team(), {button: 1}]
  ];
  for (const [el, extra] of cases) {
    const event = click(guard, el, extra);
    assert.equal(event.defaultPrevented, false);
    assert.equal(event.stopped, false);
  }
  assert.deepEqual(guard.state.asked, []);
});

test("dirty: clicks outside links are left alone", () => {
  const guard = mount(true, false);
  assert.doesNotThrow(() => {
    click(guard, {closest: () => null});
    click(guard, {});
  });
  assert.deepEqual(guard.state.asked, []);
});

test("the dirty flag is read at click time, so Save and Discard turn the prompt off", () => {
  const guard = mount(false, false);
  guard.el.dataset.dirty = "true";
  assert.equal(click(guard, team()).defaultPrevented, true);
  guard.el.dataset.dirty = "false";
  assert.equal(click(guard, team()).defaultPrevented, false);
  assert.deepEqual(guard.state.asked, [QUESTION]);
});

test("beforeunload sets returnValue only when dirty", () => {
  const clean = beforeunload(mount(false));
  assert.equal(clean.defaultPrevented, false);
  assert.equal(clean.returnValue, undefined);

  const dirty = beforeunload(mount(true));
  assert.equal(dirty.defaultPrevented, true);
  assert.equal(dirty.returnValue, "");
});

test("destroyed removes both listeners", () => {
  const guard = mount(true);
  guard.hook.destroyed();
  assert.deepEqual(guard.document.listeners.click, []);
  assert.deepEqual(guard.window.listeners.beforeunload, []);
});
