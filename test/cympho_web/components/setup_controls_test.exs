defmodule CymphoWeb.SetupControlsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import CymphoWeb.SetupControls

  defp doc(rendered), do: rendered |> rendered_to_string() |> Floki.parse_fragment!()
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  defp classes(node), do: (attr_of(node, "class") || "") |> String.split()

  # R14: an input is named by aria-label or by a <label for=its id>.
  defp accessible_name(html, input) do
    case attr_of(input, "aria-label") do
      label when is_binary(label) and label != "" ->
        label

      _ ->
        id = attr_of(input, "id")
        html |> Floki.find(~s(label[for="#{id}"])) |> Floki.text() |> String.trim()
    end
  end

  describe "bezel and row" do
    test "the card is labelled by its title; Advanced cards and blocks carry the gate" do
      assigns = %{}

      html =
        doc(~H"""
        <.bezel id="c-lim" icon="i-gauge" title="Run limits" sub="How long and how wide" adv index={3}>
          <:block>
            <.row label="Stall timeout" sub="Silence before it is stopped">
              x<:hint>Capped by the server.</:hint>
            </.row>
          </:block>
          <:block title="Company defaults" adv>
            <.row label="Debug log" adv>y</.row>
            <.row label="Show Advanced" simple_only>z</.row>
          </:block>
        </.bezel>
        """)

      assert [section] = Floki.find(html, "section#c-lim")
      assert "su-bz" in classes(section)
      assert "ui-advanced-only" in classes(section)
      assert attr_of(section, "aria-labelledby") == "c-lim-h"
      assert attr_of(section, "style") == "--k:3"
      assert [h3] = Floki.find(html, ".su-bz-h h3#c-lim-h")
      assert Floki.text(h3) =~ "Run limits"
      assert Floki.text(Floki.find(h3, ".su-adv")) == "Adv"
      assert Floki.text(Floki.find(html, ".su-bz-h p")) == "How long and how wide"

      assert [plain, adv] = Floki.find(html, ".su-blk")
      refute "ui-advanced-only" in classes(plain)
      assert "ui-advanced-only" in classes(adv)
      assert Floki.text(Floki.find(adv, ".su-blk-t")) =~ "Company defaults"

      assert [stall, debug, simple] = Floki.find(html, ".su-rw")
      assert Floki.text(Floki.find(stall, ".su-rw-l small")) == "Silence before it is stopped"
      assert Floki.text(Floki.find(stall, ".su-rw-c .su-hint")) == "Capped by the server."
      assert "ui-advanced-only" in classes(debug)
      assert Floki.find(debug, ".su-rw-l .su-adv") != []
      assert "ui-simple-only" in classes(simple)
    end

    test "a plain card has no Adv tag and no gate" do
      assigns = %{}

      html =
        doc(~H"""
        <.bezel id="c-bill" icon="i-coin" title="Billing">
          <:block>b</:block>
        </.bezel>
        """)

      assert [section] = Floki.find(html, "section#c-bill")
      refute "ui-advanced-only" in classes(section)
      refute (attr_of(section, "style") || "") =~ "--k"
      assert Floki.find(html, ".su-adv") == []
      assert Floki.find(html, ".su-bz-h p") == []
    end
  end

  describe "radio groups (seg, pick, chips)" do
    test "seg: native radios share one name, each has a label, the thumb follows the value" do
      assigns = %{}

      html =
        doc(~H"""
        <.seg
          name="agent[native][thinking]"
          value="medium"
          label="Thinking"
          options={[{"off", "Off"}, {"low", "Low"}, {"medium", "Medium"}, {"high", "High"}]}
        />
        """)

      assert [fieldset] = Floki.find(html, "fieldset.su-seg")
      assert attr_of(fieldset, "style") == "--n:4;--i:2"
      assert Floki.text(Floki.find(fieldset, "legend")) == "Thinking"

      radios = Floki.find(html, "input[type=radio]")
      assert length(radios) == 4

      assert radios |> Enum.map(&attr_of(&1, "name")) |> Enum.uniq() == [
               "agent[native][thinking]"
             ]

      assert Enum.map(radios, &accessible_name(html, &1)) == ["Off", "Low", "Medium", "High"]
      assert [checked] = Floki.find(html, "input[type=radio][checked]")
      assert attr_of(checked, "value") == "medium"
    end

    test "seg: a nil value checks the blank option, and the thumb sits on it" do
      assigns = %{}

      html =
        doc(~H"""
        <.seg
          name="agent[h][mode]"
          value={nil}
          label="Grok Build mode"
          options={[{"", "Agent"}, {"ask", "Ask"}, {"plan", "Plan"}]}
        />
        """)

      assert [checked] = Floki.find(html, "input[type=radio][checked]")
      assert attr_of(checked, "value") == ""
      assert attr_of(hd(Floki.find(html, "fieldset")), "style") == "--n:3;--i:0"
    end

    test "seg: a value that matches no option checks nothing and hides the thumb" do
      assigns = %{}

      html =
        doc(~H"""
        <.seg
          name="agent[h][agent_runtime]"
          value="custom"
          label="Runtime"
          options={[{"subagent", "Subagent"}, {"acp", "ACP"}]}
        />
        """)

      assert Floki.find(html, "input[type=radio][checked]") == []
      assert [fieldset] = Floki.find(html, "fieldset.su-seg")
      assert "is-miss" in classes(fieldset)
      assert attr_of(fieldset, "style") == "--n:2"
    end

    test "a nil option value posts \"\", not the browser default \"on\"" do
      assigns = %{}

      html =
        doc(~H"""
        <.chips
          name="agent[parent_id]"
          value={nil}
          label="Reports to"
          people
          options={[{nil, "No manager"}, {"a1", "Ada Lovelace"}]}
        />
        <.tiles
          name="t"
          label="T"
          options={[%{value: nil, label: "None", icon: "i-x"}]}
        />
        """)

      assert [checked] = Floki.find(html, "input[type=radio][checked]")
      assert attr_of(checked, "value") == ""
      assert [box] = Floki.find(html, "input[type=checkbox]")
      assert attr_of(box, "value") == ""
    end

    test "pick: option cards with a dot and a sub line; integer values match strings" do
      assigns = %{}

      html =
        doc(~H"""
        <.pick
          name="agent[native][provider]"
          value="openai"
          label="Provider"
          options={[
            %{value: "anthropic", label: "Anthropic", sub: "Claude models"},
            %{value: "openai", label: "OpenAI", sub: "Responses API"},
            %{value: "google", label: "Google", sub: "Gemini", disabled: true}
          ]}
        />
        """)

      assert [_] = Floki.find(html, "fieldset.su-pick")
      radios = Floki.find(html, "input[type=radio]")

      assert radios |> Enum.map(&attr_of(&1, "name")) |> Enum.uniq() == [
               "agent[native][provider]"
             ]

      assert [checked] = Floki.find(html, "input[type=radio][checked]")
      assert attr_of(checked, "value") == "openai"
      assert [disabled] = Floki.find(html, "input[type=radio][disabled]")
      assert attr_of(disabled, "value") == "google"
      assert length(Floki.find(html, "label b .dot")) == 3
      assert accessible_name(html, checked) =~ "OpenAI"
      assert accessible_name(html, checked) =~ "Responses API"
    end

    test "chips: pill labels share one name; people adds initials and an empty No manager avatar" do
      assigns = %{}

      html =
        doc(~H"""
        <.chips
          name="agent[parent_id]"
          value=""
          label="Reports to"
          people
          options={[{"", "No manager"}, {"a1", "Mira Chen"}, {"a2", "Ops"}]}
        />
        """)

      assert [_] = Floki.find(html, "fieldset.su-chips")
      radios = Floki.find(html, "input[type=radio]")
      assert radios |> Enum.map(&attr_of(&1, "name")) |> Enum.uniq() == ["agent[parent_id]"]
      assert [checked] = Floki.find(html, "input[type=radio][checked]")
      assert attr_of(checked, "value") == ""

      assert Enum.map(Floki.find(html, "label.su-chip .su-av"), &String.trim(Floki.text(&1))) ==
               ["", "MC", "OP"]

      assert [none] = Floki.find(html, ".su-av.is-miss")
      assert Floki.text(none) == ""
      assert Floki.find(html, ".su-chip .dot") == []
      assert accessible_name(html, checked) == "No manager"
    end

    test "chips: the plain variant has dots and an optional mono face" do
      assigns = %{}

      html =
        doc(~H"""
        <.chips
          name="agent[h][provider]"
          value="anthropic"
          label="Provider"
          mono
          options={[{"openai", "openai"}, {"anthropic", "anthropic"}]}
        />
        """)

      assert [fieldset] = Floki.find(html, "fieldset")
      assert "mono" in classes(fieldset)
      assert length(Floki.find(html, ".su-chip .dot")) == 2
      assert Floki.find(html, ".su-av") == []
    end
  end

  describe "switch" do
    test "a hidden false sentinel comes before a role=switch checkbox posting true" do
      assigns = %{}

      html =
        doc(~H"""
        <.switch name="agent[native][resume]" checked="true" label="Resume runs">
          The next run continues the saved conversation.
        </.switch>
        """)

      assert [label] = Floki.find(html, "label")
      assert [hidden, box] = Floki.find(label, "input")
      assert attr_of(hidden, "type") == "hidden"
      assert attr_of(hidden, "value") == "false"
      assert attr_of(hidden, "name") == "agent[native][resume]"
      assert attr_of(box, "type") == "checkbox"
      assert attr_of(box, "role") == "switch"
      assert attr_of(box, "name") == "agent[native][resume]"
      assert attr_of(box, "value") == "true"
      assert attr_of(box, "aria-label") == "Resume runs"
      assert attr_of(box, "checked") != nil
      assert "su-sw" in classes(box)

      hint_id = attr_of(box, "aria-describedby")
      assert hint_id == "agent_native_resume-h"
      assert Floki.text(Floki.find(html, "##{hint_id}")) =~ "continues the saved conversation"
    end

    test "an off switch is unchecked and has no description without a hint" do
      assigns = %{}

      html =
        doc(~H"""
        <.switch name="permissions[can_create_agents]" checked={false} label="Can create new agents" />
        """)

      assert [box] = Floki.find(html, "input[type=checkbox]")
      assert attr_of(box, "checked") == nil
      assert attr_of(box, "aria-describedby") == nil
      assert Floki.find(html, "input[type=hidden][value=false]") != []
    end
  end

  describe "stepper" do
    test "a number input between −/+ buttons carrying data-su-step" do
      assigns = %{}

      html =
        doc(~H"""
        <.stepper
          id="agent-native-steps"
          name="agent[native][max_steps]"
          value={60}
          label="Steps per run"
          min={20}
          max={500}
          step={10}
          unit="calls"
        />
        """)

      assert [stp] = Floki.find(html, ".su-stp")
      assert [less, more] = Floki.find(stp, "button")
      assert attr_of(less, "data-su-step") == "-1"
      assert attr_of(more, "data-su-step") == "1"
      assert attr_of(less, "type") == "button"
      assert attr_of(more, "type") == "button"
      assert attr_of(less, "aria-label") == "Less: Steps per run"
      assert attr_of(more, "aria-label") == "More: Steps per run"
      assert attr_of(less, "disabled") == nil
      assert attr_of(more, "disabled") == nil

      assert [input] = Floki.find(stp, "input")
      assert attr_of(input, "type") == "number"
      assert attr_of(input, "inputmode") == "numeric"
      assert attr_of(input, "name") == "agent[native][max_steps]"
      assert attr_of(input, "value") == "60"

      assert {attr_of(input, "min"), attr_of(input, "max"), attr_of(input, "step")} ==
               {"20", "500", "10"}

      assert attr_of(input, "aria-label") == "Steps per run"
      assert attr_of(input, "aria-describedby") == "agent-native-steps-m"
      assert [_] = Floki.find(html, "p.su-vm#agent-native-steps-m")
      assert Floki.text(Floki.find(stp, "small")) == "calls"
    end

    test "a button at its bound is disabled; an error marks the field and fills the message" do
      assigns = %{}

      html =
        doc(~H"""
        <.stepper
          id="h-poll"
          name="agent[h][poll_interval]"
          value="0.5"
          label="Poll interval"
          min={0.5}
          max={30}
          step={0.5}
          status={:err}
          message="Use 0.5 to 30 seconds."
        />
        """)

      assert [less, more] = Floki.find(html, ".su-stp button")
      assert attr_of(less, "disabled") != nil
      assert attr_of(more, "disabled") == nil
      assert [input] = Floki.find(html, ".su-stp input")
      assert attr_of(input, "inputmode") == "decimal"
      assert attr_of(input, "aria-invalid") == "true"
      assert "is-err" in classes(hd(Floki.find(html, ".su-stp")))
      assert [msg] = Floki.find(html, "p.su-vm#h-poll-m")
      assert "is-err" in classes(msg)
      assert Floki.text(msg) == "Use 0.5 to 30 seconds."
    end
  end

  describe "slider and marks" do
    test "a range input with an accessible name, a server output and the fill --p" do
      assigns = %{}

      html =
        doc(~H"""
        <.slider
          id="agent-max-concurrent-jobs"
          name="agent[max_concurrent_jobs]"
          value={3}
          label="Max concurrent jobs"
          min={1}
          max={10}
          output="3 slots"
          ticks={for n <- 1..10, do: {n, to_string(n)}}
        />
        """)

      assert [sld] = Floki.find(html, ".su-sld")
      assert attr_of(sld, "style") == "--p:0.2222;--w:0"
      assert [range] = Floki.find(sld, "input[type=range]")
      assert attr_of(range, "aria-label") == "Max concurrent jobs"
      assert attr_of(range, "aria-valuetext") == "3 slots"

      assert {attr_of(range, "min"), attr_of(range, "max"), attr_of(range, "value")} ==
               {"1", "10", "3"}

      assert [output] = Floki.find(sld, "output")
      assert attr_of(output, "for") == "agent-max-concurrent-jobs"
      assert Floki.text(output) == "3 slots"
      assert attr_of(range, "list") == "agent-max-concurrent-jobs-ticks"
      assert length(Floki.find(html, "datalist#agent-max-concurrent-jobs-ticks option")) == 10
    end

    test "the fill clamps to 0–1, the output defaults to the value, and --w is the share above the cap" do
      assigns = %{}

      html =
        doc(~H"""
        <.slider
          id="sum"
          name="agent[native][summarize_at]"
          value={2_000_000}
          label="Summarise at"
          min={50_000}
          max={1_000_000}
          step={10_000}
          cap={810_000}
        />
        """)

      assert [sld] = Floki.find(html, ".su-sld")
      assert attr_of(sld, "style") == "--p:1.0;--w:0.2"
      refute "is-warn" in classes(sld)
      assert Floki.text(Floki.find(sld, "output")) == "2000000"
      assert attr_of(hd(Floki.find(sld, "input")), "list") == nil
      assert Floki.find(html, "datalist") == []
    end

    test "context-window marks write into the field by id over a log-scaled fill" do
      assigns = %{}

      html =
        doc(~H"""
        <.marks
          for="agent-native-context-window"
          value="200000"
          label="Context window"
          min={50_000}
          max={2_000_000}
          marks={[{64_000, "64k"}, {128_000, "128k"}, {200_000, "200k"}, {2_000_000, "2M"}]}
        />
        """)

      assert [bar] = Floki.find(html, ".su-marks")
      # log(200k/50k) / log(2M/50k) = log 4 / log 40
      assert attr_of(bar, "style") == "--p:#{Float.round(:math.log(4) / :math.log(40), 4)}"

      buttons = Floki.find(bar, "button")

      assert Enum.map(buttons, &attr_of(&1, "data-su-set")) == [
               "64000",
               "128000",
               "200000",
               "2000000"
             ]

      assert Enum.all?(buttons, &(attr_of(&1, "data-su-for") == "agent-native-context-window"))
      assert Enum.all?(buttons, &(attr_of(&1, "type") == "button"))
      assert attr_of(hd(buttons), "aria-label") == "Context window 64k"
      assert [on] = Floki.find(bar, "button.is-on")
      assert attr_of(on, "data-su-set") == "200000"
    end

    test "a blank context window has an empty fill and no mark on" do
      assigns = %{}

      html =
        doc(~H"""
        <.marks
          for="cw"
          value=""
          label="Context window"
          min={50_000}
          max={2_000_000}
          marks={[{64_000, "64k"}]}
        />
        """)

      assert attr_of(hd(Floki.find(html, ".su-marks")), "style") == "--p:0"
      assert Floki.find(html, "button.is-on") == []
    end
  end

  describe "text_field" do
    test "the input is named, described by its message, and typed text without a list" do
      assigns = %{}

      html =
        doc(~H"""
        <.text_field
          id="agent-native-model"
          name="agent[h][model]"
          value="claude-sonnet-4-5"
          label="Model"
          placeholder="model id"
          mono
        />
        """)

      assert [tf] = Floki.find(html, ".su-tf")
      assert "mono" in classes(tf)
      refute Enum.any?(classes(tf), &(&1 in ~w(is-ok is-warn is-err)))
      assert [input] = Floki.find(tf, "input#agent-native-model")
      assert attr_of(input, "type") == "text"
      assert attr_of(input, "list") == nil
      assert attr_of(input, "name") == "agent[h][model]"
      assert attr_of(input, "value") == "claude-sonnet-4-5"
      assert attr_of(input, "aria-label") == "Model"
      assert attr_of(input, "phx-debounce") == "300"
      assert attr_of(input, "aria-describedby") == "agent-native-model-m"
      assert [msg] = Floki.find(html, "p.su-vm#agent-native-model-m")
      assert Floki.text(msg) == ""
      assert Floki.find(tf, "svg") == []
    end

    test "a server error sets the status class, the glyph, aria-invalid and the message" do
      assigns = %{}

      html =
        doc(~H"""
        <.text_field
          id="agent-native-endpoint"
          name="agent[h][endpoint]"
          value="http://x"
          label="Endpoint"
          status={:err}
          message="Use an HTTPS URL."
        />
        """)

      assert [tf] = Floki.find(html, ".su-tf")
      assert "is-err" in classes(tf)
      assert [use] = Floki.find(tf, "svg use")
      assert attr_of(use, "href") == "#i-alert"
      assert attr_of(hd(Floki.find(tf, "input")), "aria-invalid") == "true"
      assert [msg] = Floki.find(html, "#agent-native-endpoint-m")
      assert "is-err" in classes(msg)
      assert Floki.text(msg) == "Use an HTTPS URL."
    end

    test "ok and warn statuses, prefix and suffix, password and textarea variants" do
      assigns = %{}

      html =
        doc(~H"""
        <.text_field
          id="rate-in"
          name="agent[pricing][input_usd_per_mtok]"
          value="3"
          label="Input, USD per 1M tokens"
          prefix="$"
          suffix="/ 1M"
          status={:ok}
          inputmode="decimal"
        />
        <.text_field
          id="tok"
          name="agent[h][auth_token]"
          type="password"
          label="Bearer token"
          status={:warn}
        />
        <.text_field
          id="payload"
          name="agent[h][payload_template]"
          type="textarea"
          value="{}"
          label="Payload template"
          rows={4}
        />
        """)

      assert [rate, token, payload] = Floki.find(html, ".su-tf")
      assert "is-ok" in classes(rate)
      assert attr_of(hd(Floki.find(rate, "svg use")), "href") == "#i-ok"
      assert Enum.map(Floki.find(rate, "span.su-hint"), &Floki.text/1) == ["$", "/ 1M"]
      assert attr_of(hd(Floki.find(rate, "input")), "inputmode") == "decimal"
      assert "is-warn" in classes(token)
      assert attr_of(hd(Floki.find(token, "input")), "type") == "password"
      assert attr_of(hd(Floki.find(token, "input")), "autocomplete") == "new-password"
      assert attr_of(hd(Floki.find(rate, "input")), "autocomplete") == "off"
      assert [textarea] = Floki.find(payload, "textarea#payload")
      assert attr_of(textarea, "rows") == "4"
      assert attr_of(textarea, "aria-describedby") == "payload-m"
      assert Floki.text(textarea) == "\n{}"
      assert Floki.find(payload, "input") == []
    end
  end

  describe "kv_rows" do
    test "env rows post env_keys[i]/env_values[i] and use the existing add/remove events" do
      assigns = %{}

      html =
        doc(~H"""
        <.kv_rows
          id="agent-env-rows"
          rows={[%{key: "FOO", value: "1"}, %{key: "BAR", value: "2"}]}
          keys_name="env_keys"
          values_name="env_values"
          add_event="add_env_row"
          remove_event="remove_env_row"
          label="Environment variables"
          add_label="Add variable"
          locked={[{"ANTHROPIC_MODEL", "claude-opus-4"}]}
        />
        """)

      assert [group] = Floki.find(html, "#agent-env-rows")
      assert attr_of(group, "role") == "group"
      assert attr_of(group, "aria-label") == "Environment variables"
      assert attr_of(group, "aria-describedby") == "agent-env-rows-m"
      assert [_] = Floki.find(html, "p.su-vm#agent-env-rows-m")

      assert [locked, foo, bar] = Floki.find(html, ".su-kv-r")
      assert Enum.all?(Floki.find(locked, "input"), &(attr_of(&1, "readonly") != nil))
      assert Enum.all?(Floki.find(locked, "input"), &(attr_of(&1, "name") == nil))
      assert Floki.find(locked, "button") == []

      assert Enum.map(Floki.find(foo, "input"), &attr_of(&1, "name")) == [
               "env_keys[0]",
               "env_values[0]"
             ]

      assert Enum.map(Floki.find(bar, "input"), &attr_of(&1, "value")) == ["BAR", "2"]
      assert [remove] = Floki.find(bar, "button")
      assert attr_of(remove, "phx-click") == "remove_env_row"
      assert attr_of(remove, "phx-value-index") == "1"
      assert attr_of(remove, "phx-value-field") == nil
      assert attr_of(remove, "aria-label") == "Remove row 2"

      assert [add] = Floki.find(html, "button.pl")
      assert attr_of(add, "phx-click") == "add_env_row"
      assert attr_of(add, "type") == "button"
      assert Floki.text(add) =~ "Add variable"

      for input <- Floki.find(html, ".su-kv-r input") do
        assert accessible_name(html, input) != ""
      end
    end

    test "headers use kv_add/kv_remove with the field, and an empty list shows its note" do
      assigns = %{}

      html =
        doc(~H"""
        <.kv_rows
          id="h-headers"
          rows={[]}
          name="agent[h][headers]"
          add_event="kv_add"
          remove_event="kv_remove"
          field="headers"
          label="Headers"
          empty="No extra headers."
        />
        """)

      assert Floki.find(html, ".su-kv-r") == []
      assert Floki.text(Floki.find(html, ".su-kv .su-hint")) == "No extra headers."
      assert [add] = Floki.find(html, "button.pl")
      assert attr_of(add, "phx-click") == "kv_add"
      assert attr_of(add, "phx-value-field") == "headers"
    end

    test "with name, draft [name, value] rows post <name>[i][key] and <name>[i][value]" do
      assigns = %{}

      html =
        doc(~H"""
        <.kv_rows
          id="h-headers"
          rows={[["X-Team", "core"], ["X-Env", "dev"]]}
          name="agent[h][headers]"
          add_event="kv_add"
          remove_event="kv_remove"
          field="headers"
          label="Headers"
        />
        """)

      assert html
             |> Floki.find(".su-kv-r input")
             |> Enum.map(&{attr_of(&1, "name"), attr_of(&1, "value")}) == [
               {"agent[h][headers][0][key]", "X-Team"},
               {"agent[h][headers][0][value]", "core"},
               {"agent[h][headers][1][key]", "X-Env"},
               {"agent[h][headers][1][value]", "dev"}
             ]
    end
  end

  describe "tokens" do
    test "chips post name[] and remove by index; Enter goes through the hook, not a submit" do
      assigns = %{}

      html =
        doc(~H"""
        <.tokens
          id="h-args"
          name="agent[h][args]"
          field="args"
          tokens={["--yes", "-p"]}
          label="Extra args"
          placeholder="Add an argument, then Enter"
        />
        """)

      hidden = Floki.find(html, ".su-tk input[type=hidden]")
      assert Enum.map(hidden, &attr_of(&1, "name")) == ["agent[h][args][]", "agent[h][args][]"]
      assert Enum.map(hidden, &attr_of(&1, "value")) == ["--yes", "-p"]

      assert [_, remove] = Floki.find(html, ".su-tk button")
      assert attr_of(remove, "phx-click") == "tok_remove"
      assert attr_of(remove, "phx-value-field") == "args"
      assert attr_of(remove, "phx-value-index") == "1"
      assert attr_of(remove, "type") == "button"
      assert attr_of(remove, "aria-label") == "Remove -p"

      assert [typed] = Floki.find(html, "input#h-args")
      assert attr_of(typed, "phx-hook") == "SetupTokenInput"
      assert attr_of(typed, "data-field") == "args"
      # Removing a chip patches the list; the half-typed text must survive.
      assert attr_of(typed, "phx-update") == "ignore"
      assert attr_of(typed, "name") == nil
      assert attr_of(typed, "aria-label") == "Extra args"
    end
  end

  describe "tiles" do
    test "visually hidden checkboxes share name[] after a blank sentinel; disabled tiles never post" do
      assigns = %{}

      html =
        doc(~H"""
        <.tiles
          name="agent[native][tools]"
          label="Tools"
          selected={["files", "web"]}
          options={[
            %{value: "files", label: "Files", sub: "Read and write", icon: "i-file"},
            %{value: "commands", label: "Commands", sub: "Tests, git", icon: "i-term"},
            %{value: "web", label: "Web", sub: "Public pages", icon: "i-globe"},
            %{value: "mcp", label: "MCP servers", sub: "Coming soon", icon: "i-plug", disabled: true}
          ]}
        />
        """)

      assert [fieldset] = Floki.find(html, "fieldset.su-tiles")
      assert Floki.text(Floki.find(fieldset, "legend")) == "Tools"
      assert [first | _] = Floki.find(fieldset, "input")
      assert attr_of(first, "type") == "hidden"
      assert attr_of(first, "name") == "agent[native][tools][]"
      assert attr_of(first, "value") == ""

      boxes = Floki.find(html, "input[type=checkbox]")
      assert length(boxes) == 4
      assert boxes |> Enum.map(&attr_of(&1, "name")) |> Enum.uniq() == ["agent[native][tools][]"]

      assert html
             |> Floki.find("input[type=checkbox][checked]")
             |> Enum.map(&attr_of(&1, "value")) == ["files", "web"]

      assert [mcp] = Floki.find(html, "input[type=checkbox][disabled]")
      assert attr_of(mcp, "value") == "mcp"
      assert Enum.map(boxes, &accessible_name(html, &1)) |> Enum.all?(&(&1 != ""))
      assert accessible_name(html, mcp) =~ "Coming soon"

      # A tick marks each selectable tile (CSS fills it when checked); a
      # disabled tile has none, so it never reads as merely off.
      assert length(Floki.find(html, ".su-tile .su-tick")) == 3
      assert Floki.find(html, "input[disabled] + .su-tile .su-tick") == []
    end
  end

  describe "read-only parts" do
    test "quiet, ro and key_chip" do
      assigns = %{}

      html =
        doc(~H"""
        <.quiet>Cympho passes no effort or thinking flag to Claude Code.</.quiet>
        <.quiet icon="i-alert" warn>These rows do not reach the Codex CLI.</.quiet>
        <.ro value="not set">Set when you hire from the marketplace.</.ro>
        <.key_chip status={:ok} key="OPENAI_API_KEY">in Secrets</.key_chip>
        <.key_chip status={:miss} key="ANTHROPIC_API_KEY">missing</.key_chip>
        <.key_chip>Cympho checks no provider key for agy.</.key_chip>
        """)

      assert [plain, warn] = Floki.find(html, ".su-quiet")
      refute "is-warn" in classes(plain)
      assert "is-warn" in classes(warn)
      assert Floki.text(plain) =~ "no effort or thinking flag"

      assert [ro] = Floki.find(html, ".su-ro")
      assert Floki.text(Floki.find(ro, "code")) == "not set"
      assert attr_of(hd(Floki.find(ro, "svg use")), "href") == "#i-lock"

      assert [ok, miss, none] = Floki.find(html, ".su-kc")
      assert "is-ok" in classes(ok)
      assert Floki.text(Floki.find(ok, "code")) == "OPENAI_API_KEY"
      assert "is-miss" in classes(miss)
      assert attr_of(hd(Floki.find(miss, "svg use")), "href") == "#i-alert"
      assert Floki.find(none, "code") == []
      assert attr_of(hd(Floki.find(none, "svg use")), "href") == "#i-key"
    end
  end

  # R6/R14 across every control at once: no <select>; every radio, checkbox and
  # range input has an accessible name; every described input points at a node.
  test "all controls together: no select, every choice input is named" do
    assigns = %{}

    html =
      doc(~H"""
      <form>
        <.seg name="a" value="x" label="A" options={[{"x", "X"}, {"y", "Y"}]} />
        <.pick name="b" value="p" label="B" options={[%{value: "p", label: "P", sub: "p"}]} />
        <.chips name="c" value="" label="C" people options={[{"", "No manager"}]} />
        <.switch name="d" label="D" />
        <.stepper id="e" name="e" value={1} label="E" min={0} max={8} />
        <.slider id="f" name="f" value={1} label="F" min={1} max={10} />
        <.marks for="g" value={64_000} label="G" min={50_000} max={2_000_000} marks={[{64_000, "64k"}]} />
        <.text_field id="g" name="g" label="G" />
        <.kv_rows
          id="h"
          rows={[{"K", "V"}]}
          keys_name="hk"
          values_name="hv"
          add_event="kv_add"
          remove_event="kv_remove"
          label="H"
        />
        <.tokens id="i" name="i" field="i" tokens={["t"]} label="I" />
        <.tiles name="j" label="J" options={[%{value: "files", label: "Files", icon: "i-file"}]} />
      </form>
      """)

    assert Floki.find(html, "select") == []

    choice_inputs = Floki.find(html, "input[type=radio], input[type=checkbox], input[type=range]")
    assert length(choice_inputs) == 7

    for input <- choice_inputs do
      assert accessible_name(html, input) != "", "unnamed: #{Floki.raw_html(input)}"
    end

    for input <- Floki.find(html, "input:not([type=hidden]), textarea") do
      assert accessible_name(html, input) != "", "unnamed: #{Floki.raw_html(input)}"
    end

    for node <- Floki.find(html, "[aria-describedby]") do
      id = attr_of(node, "aria-describedby")
      assert Floki.find(html, "##{id}") != [], "aria-describedby #{id} points nowhere"
    end

    for button <- Floki.find(html, "button") do
      assert attr_of(button, "type") == "button", "a control button would submit the form"
    end
  end
end
