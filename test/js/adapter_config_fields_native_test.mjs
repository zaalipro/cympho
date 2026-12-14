// Run with: node --test test/js/adapter_config_fields_native_test.mjs
//
// The AdapterConfigFields hook (assets/js/app.js) remembers what the owner typed in
// an adapter panel and puts it back after a LiveView patch. The Native panel uses
// radios, checkboxes, hidden sentinels and a forced-disabled placeholder, and the
// server rewrites some fields itself (preset, profile, harness cards, Reset).
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import vm from "node:vm";

const source = await readFile(new URL("../../assets/js/app.js", import.meta.url), "utf8");
const start = source.indexOf("const AdapterConfigFields = {");
const end = source.indexOf("\n};\n", start);
assert.ok(start >= 0 && end > start, "the AdapterConfigFields hook is in app.js");

const context = {};
vm.runInNewContext(source.slice(start, end + 3) + "\nthis.hook = AdapterConfigFields;", context);

function classList() {
  const names = new Set();
  return {
    contains: (name) => names.has(name),
    toggle: (name, on) => (on ? names.add(name) : names.delete(name))
  };
}

function control({tagName = "INPUT", name, type, value = "", checked = false, attrs = {}, options}) {
  const node = {
    tagName,
    name,
    type,
    value,
    checked,
    disabled: false,
    dataset: {},
    attrs,
    parent: null,
    hasAttribute: (attr) => attr in attrs,
    addEventListener() {},
    removeEventListener() {},
    closest(selector) {
      if (selector === "[data-runtime-preset]") return "data-runtime-preset" in attrs ? node : null;
      if (selector === "[data-adapter-panel]") return node.parent;
      return null;
    }
  };
  if (options) node.options = options.map((optionValue) => ({value: optionValue, dataset: {}}));
  return node;
}

function panel(adapter, controls) {
  const node = {
    hidden: false,
    classList: classList(),
    dataset: {adapterPanel: adapter},
    controls,
    querySelector: (selector) => controls.find((c) => selector.includes(`name="${c.name}"`)) || null,
    querySelectorAll: (selector) =>
      selector.includes("[name]") ? controls.filter((c) => c.name) : controls
  };
  controls.forEach((c) => (c.parent = node));
  return node;
}

function fixture() {
  const adapterSelect = control({
    tagName: "SELECT",
    name: "agent[adapter]",
    value: "native",
    options: ["claude_code", "codex", "native"]
  });
  const profileSelect = control({tagName: "SELECT", name: "agent[runtime_profile_id]", value: ""});
  const card = control({tagName: "BUTTON", attrs: {"data-runtime-preset": ""}});

  const n = {
    endpoint: control({name: "agent[native][endpoint]", type: "text"}),
    model: control({name: "agent[native][model]", type: "text"}),
    helpers: control({name: "agent[native][helpers]", type: "number", value: "3"}),
    recommended: control({name: "agent[native][preset]", type: "radio", value: "recommended", checked: true}),
    lowCost: control({name: "agent[native][preset]", type: "radio", value: "low_cost"}),
    toolsSentinel: control({name: "agent[native][tools][]", type: "hidden", value: ""}),
    web: control({name: "agent[native][tools][]", type: "checkbox", value: "web", checked: true}),
    mcp: control({name: "agent[native][mcp]", type: "checkbox", value: "true", attrs: {"data-keep-disabled": ""}}),
    reset: control({tagName: "BUTTON", attrs: {"data-runtime-preset": ""}})
  };

  const panels = [
    panel("claude_code", [control({name: "agent[command]", type: "text"})]),
    panel("codex", [
      control({name: "agent[codex_model]", type: "text"}),
      control({tagName: "SELECT", name: "agent[model]", value: "gpt-5.4-mini", options: ["gpt-5.5", "gpt-5.4-mini"]})
    ]),
    panel("native", Object.values(n))
  ];

  const el = {
    addEventListener() {},
    removeEventListener() {},
    querySelector(selector) {
      if (selector === 'select[name="agent[adapter]"]') return adapterSelect;
      if (selector === 'select[name="agent[runtime_profile_id]"]') return profileSelect;
      return panels.find((p) => selector === `[data-adapter-panel="${p.dataset.adapterPanel}"]`) || null;
    },
    querySelectorAll: (selector) => (selector === "[data-adapter-panel]" ? panels : [])
  };

  const pushed = [];
  const hook = {el, pushEvent: (name, payload) => pushed.push([name, payload]), ...context.hook};
  hook.mounted();

  const change = (target, value) => {
    if (value !== undefined) target.value = value;
    hook.rememberPanelField({target});
  };

  return {hook, pushed, adapterSelect, profileSelect, card, n, panels, change};
}

test("(a) a harness card click forgets the typed adapter, so the server's native survives", () => {
  const {hook, adapterSelect, card, panels} = fixture();

  adapterSelect.value = "codex";
  hook.rememberAdapter();
  hook.clearPendingRuntimePreset({target: card});

  adapterSelect.value = "native";
  hook.updated();

  assert.equal(adapterSelect.value, "native");
  assert.equal(panels[2].hidden, false);
  assert.equal(panels[1].hidden, true);
});

test("(b) Reset to Recommended forgets the typed helpers, so the server's value survives", () => {
  const {hook, n, change} = fixture();

  change(n.helpers, "1");
  hook.clearPendingRuntimePreset({target: n.reset});

  n.helpers.value = "3";
  hook.updated();

  assert.equal(n.helpers.value, "3");
});

test("(c) a preset change keeps the server's preset values; a profile change drops endpoint and model", () => {
  const {hook, pushed, profileSelect, n, change} = fixture();

  change(n.helpers, "2");
  n.recommended.checked = false;
  n.lowCost.checked = true;
  change(n.lowCost);

  n.helpers.value = "1";
  hook.updated();
  assert.equal(n.helpers.value, "1");
  assert.equal(n.lowCost.checked, true);
  assert.equal(n.recommended.checked, false);

  change(n.endpoint, "http://typed.example/v1/chat/completions");
  change(n.model, "typed-model");

  profileSelect.value = "profile-1";
  profileSelect.selectedOptions = [{dataset: {adapter: "native"}}];
  // A select fires input then change; the selection is pushed once.
  hook.rememberProfile({type: "input", stopPropagation() {}});
  hook.rememberProfile({type: "change", stopPropagation() {}});

  assert.equal(pushed.length, 1);
  assert.equal(pushed[0][0], "select_runtime_profile");
  assert.equal(pushed[0][1].profile_id, "profile-1");

  n.endpoint.value = "";
  n.model.value = "";
  hook.updated();

  assert.equal(n.endpoint.value, "");
  assert.equal(n.model.value, "");
});

test("(d) checkboxes, radios, hidden sentinels and forced-disabled controls are restored correctly", () => {
  const {hook, n, change} = fixture();

  n.web.checked = false;
  change(n.web);

  n.recommended.checked = false;
  n.lowCost.checked = true;
  change(n.lowCost);

  change(n.toolsSentinel, "changed");
  n.toolsSentinel.value = "";

  n.web.checked = true;
  n.recommended.checked = true;
  n.lowCost.checked = false;
  hook.updated();

  assert.equal(n.web.checked, false);
  assert.equal(n.web.value, "web");
  assert.equal(n.lowCost.checked, true);
  assert.equal(n.recommended.checked, false);
  assert.equal(n.lowCost.value, "low_cost");
  assert.equal(n.toolsSentinel.value, "");

  hook.sync();
  assert.equal(n.mcp.disabled, true);
  assert.equal(n.web.disabled, false);
  assert.equal(n.helpers.disabled, false);
});

test("(e) a named Codex profile drops the Custom model edit, so the profile's model shows", () => {
  const {hook, adapterSelect, profileSelect, panels, change} = fixture();
  const model = panels[1].controls[1];

  adapterSelect.value = "codex";
  hook.rememberAdapter();
  change(model, "gpt-5.5");

  profileSelect.value = "codex-mini";
  profileSelect.selectedOptions = [{dataset: {adapter: "codex"}}];
  hook.rememberProfile({type: "change", stopPropagation() {}});

  model.value = "gpt-5.4-mini";
  hook.updated();

  assert.equal(model.value, "gpt-5.4-mini");
});
