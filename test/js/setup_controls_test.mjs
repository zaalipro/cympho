// Run with: node --test test/js/setup_controls_test.mjs
//
// Agent Setup and Hire controls (CymphoWeb.SetupControls): stepper −/+ buttons and
// context-window marks change their input and fire a bubbling input event (R13);
// Enter in a token input adds a token without submitting the form (R12).
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const source = await readFile(new URL("../../assets/js/app.js", import.meta.url), "utf8");

const clickStart = source.indexOf("function setupControlClick(");
const clickMarker = "document.addEventListener('click', setupControlClick);";
const clickEnd = source.indexOf(clickMarker, clickStart);
assert.ok(clickStart >= 0 && clickEnd > clickStart, "the setup control click listener is in app.js");

const hookStart = source.indexOf("const SetupTokenInput = {");
const hookEnd = source.indexOf("\n};\n", hookStart) + 4;
assert.ok(hookStart >= 0 && hookEnd > hookStart, "the SetupTokenInput hook is in app.js");
assert.match(source, /hooks: \{[^}]*\bSetupTokenInput\b[^}]*\}/, "SetupTokenInput is registered");

class Event {
  constructor(type, init = {}) {
    this.type = type;
    this.bubbles = !!init.bubbles;
  }
}

const listeners = {};
const byId = {};
const context = {
  Event,
  document: {
    addEventListener(name, handler) {
      (listeners[name] ||= []).push(handler);
    },
    getElementById: (id) => byId[id] || null
  }
};
vm.runInNewContext(source.slice(clickStart, clickEnd + clickMarker.length), context);

// A number input that steps and clamps like the browser's stepUp/stepDown.
function numberInput({value, min, max, step, disabled = false}) {
  return {
    value: String(value),
    disabled,
    events: [],
    move(dir) {
      const next = Number(this.value || 0) + dir * step;
      this.value = String(Math.min(max, Math.max(min, next)));
    },
    stepUp() { this.move(1); },
    stepDown() { this.move(-1); },
    dispatchEvent(event) { this.events.push(event); }
  };
}

function button(data, {wrapper = null} = {}) {
  const attrs = {"data-su-step": data.suStep, "data-su-set": data.suSet};
  const el = {
    dataset: data,
    hasAttribute: (name) => attrs[name] !== undefined,
    closest(selector) {
      if (selector === ".su-stp") return wrapper;
      return selector.includes("data-su-") ? el : null;
    }
  };
  return el;
}

function click(target) {
  const event = {target, prevented: false, preventDefault() { this.prevented = true; }};
  (listeners.click || []).forEach((handler) => handler(event));
  return event;
}

function stepper(opts) {
  const input = numberInput(opts);
  const wrapper = {querySelector: (selector) => (selector === "input" ? input : null)};
  return {
    input,
    minus: button({suStep: "-1"}, {wrapper}),
    plus: button({suStep: "1"}, {wrapper})
  };
}

test("listens on the document, so every page's controls are covered without a hook", () => {
  assert.equal(listeners.click?.length, 1);
});

test("+ steps the input up by its step and fires a bubbling input event", () => {
  const {input, plus} = stepper({value: 600, min: 60, max: 7200, step: 60});
  const event = click(plus);
  assert.equal(input.value, "660");
  assert.equal(input.events.length, 1);
  assert.equal(input.events[0].type, "input");
  assert.equal(input.events[0].bubbles, true);
  assert.equal(event.prevented, true, "a button inside the form never submits it");
});

test("− steps down and stays within min", () => {
  const {input, minus} = stepper({value: 1, min: 0, max: 8, step: 1});
  click(minus);
  assert.equal(input.value, "0");
  click(minus);
  assert.equal(input.value, "0");
  assert.equal(input.events.length, 2);
});

test("+ stays within max", () => {
  const {input, plus} = stepper({value: 500, min: 20, max: 500, step: 10});
  click(plus);
  assert.equal(input.value, "500");
});

test("a disabled stepper input is left alone", () => {
  const {input, plus} = stepper({value: 3, min: 1, max: 10, step: 1, disabled: true});
  click(plus);
  assert.equal(input.value, "3");
  assert.equal(input.events.length, 0);
});

test("a context-window mark writes its value into the input named by data-su-for (id)", () => {
  const input = numberInput({value: 200000, min: 50000, max: 2000000, step: 1});
  byId["agent-native-context-window"] = input;
  click(button({suSet: "128000", suFor: "agent-native-context-window"}));
  assert.equal(input.value, "128000");
  assert.equal(input.events.length, 1);
  assert.equal(input.events[0].type, "input");
  assert.equal(input.events[0].bubbles, true);
});

test("a click on the icon inside a stepper button still steps", () => {
  const {input, plus} = stepper({value: 2, min: 1, max: 10, step: 1});
  const icon = {closest: (selector) => (selector.includes("data-su-") ? plus : null)};
  click(icon);
  assert.equal(input.value, "3");
  assert.equal(input.events.length, 1);
  assert.equal(input.events[0].bubbles, true);
});

test("a mark only looks its input up by id", () => {
  const input = numberInput({value: 200000, min: 50000, max: 2000000, step: 1});
  byId["agent-native-context-window"] = input;
  assert.doesNotThrow(() => click(button({suSet: "1000000", suFor: "agent[native][context_window]"})));
  assert.equal(input.value, "200000");
  assert.equal(input.events.length, 0);
});

test("other clicks are ignored", () => {
  assert.doesNotThrow(() => {
    click({closest: () => null});
    click({});
    click(button({suSet: "64000", suFor: "missing"}));
  });
});

// The token hook, mounted on a fake input.
function mountToken(value) {
  const ctx = {};
  vm.runInNewContext(`${source.slice(hookStart, hookEnd)}\nthis.hook = SetupTokenInput;`, ctx);
  const keydown = [];
  const el = {
    value,
    dataset: {field: "args"},
    addEventListener(type, fn) {
      if (type === "keydown") keydown.push(fn);
    }
  };
  const pushed = [];
  const hook = Object.assign(Object.create(ctx.hook), {el, pushEvent: (name, payload) => pushed.push({name, payload: {...payload}})});
  hook.mounted();
  const press = (key, extra = {}) => {
    const event = {key, prevented: false, preventDefault() { this.prevented = true; }, ...extra};
    keydown.forEach((fn) => fn(event));
    return event;
  };
  return {el, pushed, press};
}

test("Enter adds a token, clears the input and does not submit the form", () => {
  const {el, pushed, press} = mountToken("  --verbose ");
  const event = press("Enter");
  assert.equal(event.prevented, true);
  assert.deepEqual(pushed, [{name: "tok_add", payload: {field: "args", value: "--verbose"}}]);
  assert.ok(!pushed.some(({name}) => name === "config_save" || name === "save"));
  assert.equal(el.value, "");
});

test("Enter on a blank input adds nothing and still does not submit", () => {
  const {pushed, press} = mountToken("   ");
  assert.equal(press("Enter").prevented, true);
  assert.deepEqual(pushed, []);
});

test("other keys and IME composition are left to the input", () => {
  const {el, pushed, press} = mountToken("ab");
  assert.equal(press("a").prevented, false);
  assert.equal(press("Enter", {isComposing: true}).prevented, false);
  assert.deepEqual(pushed, []);
  assert.equal(el.value, "ab");
});

test("Cmd/Ctrl+Enter is left to the page's save shortcut", () => {
  const {el, pushed, press} = mountToken("--verbose");
  assert.equal(press("Enter", {metaKey: true}).prevented, false);
  assert.equal(press("Enter", {ctrlKey: true}).prevented, false);
  assert.deepEqual(pushed, []);
  assert.equal(el.value, "--verbose");
});
