defmodule CymphoWeb.HarnessSetupComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import CymphoWeb.HarnessSetupComponents

  alias Cympho.Agents.HarnessSetup

  @harnesses ~w(claude_code codex antigravity native cursor openclaw openai_chat process http agrenting)

  defp doc(rendered), do: rendered |> rendered_to_string() |> Floki.parse_fragment!()
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  defp classes(node), do: (attr_of(node, "class") || "") |> String.split()
  defp text(node), do: node |> Floki.text() |> String.split() |> Enum.join(" ")

  # Text with a space between elements: the parser drops whitespace-only text
  # nodes between tags (the browser keeps them; these blocks are flex or grid).
  defp words(node), do: node |> Floki.text(sep: " ") |> String.split() |> Enum.join(" ")

  defp draft(harness, h \\ %{}) do
    draft = HarnessSetup.blank(harness)
    update_in(draft, ["h", harness], &Map.merge(&1, h))
  end

  defp cards(draft, opts \\ []) do
    assigns = %{
      draft: draft,
      page: Keyword.get(opts, :page, :setup),
      errors: Keyword.get(opts, :errors, %{}),
      secret_keys: Keyword.get(opts, :secret_keys, []),
      native_keys: Keyword.get(opts, :native_keys),
      new_key: Keyword.get(opts, :new_key),
      connections: Keyword.get(opts, :connections, [])
    }

    doc(~H"""
    <.harness_cards
      draft={@draft}
      page={@page}
      errors={@errors}
      secret_keys={@secret_keys}
      native_keys={@native_keys}
      new_key={@new_key}
      connections={@connections}
    />
    """)
  end

  # The row whose label (its own text, not the sub line) is `label`.
  defp row(html, label) do
    [row] =
      html
      |> Floki.find(".su-rw")
      |> Enum.filter(
        &(&1 |> Floki.find(".su-rw-l") |> Floki.text(deep: false) |> String.trim() == label)
      )

    row
  end

  # The row's first hint line (a text field's prefix is a .su-hint span, not a line).
  defp row_hint(html, label), do: html |> row(label) |> Floki.find("p.su-hint") |> hd() |> text()

  defp seg_labels(html, id), do: html |> Floki.find("##{id} label") |> Enum.map(&text/1)

  defp checked_value(html, name) do
    html
    |> Floki.find(~s(input[type=radio][name="#{name}"]))
    |> Enum.filter(&(attr_of(&1, "checked") != nil))
    |> Enum.map(&attr_of(&1, "value"))
    |> case do
      [value] -> value
      other -> other
    end
  end

  # API key chips as {value, label, checked?}.
  defp key_chips(html) do
    html
    |> Floki.find(~s(input[type=radio][name="agent[h][api_key_secret]"]))
    |> Enum.map(fn input ->
      label = html |> Floki.find(~s(label[for="#{attr_of(input, "id")}"])) |> text()
      {attr_of(input, "value"), label, attr_of(input, "checked") != nil}
    end)
  end

  defp switcher(selected, more_open \\ false) do
    assigns = %{selected: selected, more_open: more_open}
    doc(~H"<.harness_switcher selected={@selected} more_open={@more_open} />")
  end

  # The Setup tab's whole card column for one draft.
  defp setup_column(draft) do
    assigns = %{draft: draft}

    doc(~H"""
    <.harness_cards draft={@draft} />
    <.env_card draft={@draft} />
    <.permissions_card permissions={%{}} />
    """)
  end

  defp memory(draft) do
    assigns = %{draft: draft}
    doc(~H"<.ink_memory draft={@draft} />")
  end

  defp with_backup(draft, backup) do
    defaults = %{
      "adapter" => "codex",
      "model" => "",
      "endpoint" => "",
      "provider" => "anthropic",
      "command" => "",
      "rates" => %{}
    }

    Map.put(draft, "backup", Map.merge(defaults, backup))
  end

  # The .su-tf wrapper around the input with this id.
  defp tf_of(html, id),
    do: html |> Floki.find(".su-tf") |> Enum.find(&(Floki.find(&1, "##{id}") != []))

  # R14: an input is named by aria-label or by a <label for=its id>.
  defp named?(html, input) do
    case attr_of(input, "aria-label") do
      label when is_binary(label) and label != "" ->
        true

      _ ->
        id = attr_of(input, "id")
        html |> Floki.find(~s(label[for="#{id}"])) |> Floki.text() |> String.trim() != ""
    end
  end

  describe "harness_switcher (R1–R3)" do
    test "R1: Claude Code, Codex, Antigravity, Native agent, More; only the selected one is pressed" do
      html = switcher("codex")

      assert [wrap] = Floki.find(html, "#agent-runtime-profile")
      top = Floki.find(wrap, ".su-hz > button")

      assert Enum.map(top, &attr_of(&1, "data-harness")) ==
               ~w(claude_code codex antigravity native more)

      assert Enum.all?(top, &(attr_of(&1, "type") == "button"))

      assert Enum.map(top, &attr_of(&1, "aria-pressed")) ==
               ~w(false true false false false)

      assert Enum.map(Enum.take(top, 4), &text(Floki.find(&1, ".su-hn"))) ==
               ["Claude Code", "Codex", "Antigravity", "Native agent"]

      # Each harness card has a radio dot (CSS fills the pressed one).
      assert Enum.map(top, &length(Floki.find(&1, ".su-rd[aria-hidden=true]"))) ==
               [1, 1, 1, 1, 0]

      assert attr_of(hd(top), "phx-click") == "pick_harness"
      assert attr_of(List.last(top), "phx-click") == "toggle_more_harnesses"

      # Spec 03 R1: no "Setting up <harness>" line once a harness is picked.
      assert Floki.find(html, ".su-cfg-h") == []
      refute text(html) =~ "Setting up"
      assert Floki.find(switcher("http"), ".su-cfg-h") == []
    end

    test "R1: with no harness nothing is pressed, and the pick hint shows" do
      html = switcher(nil)

      assert html
             |> Floki.find(".su-hz > button")
             |> Enum.all?(&(attr_of(&1, "aria-pressed") == "false"))

      assert Floki.find(html, ".su-more") == []

      assert text(Floki.find(html, ".su-cfg-h")) ==
               "Pick a harness. Until you do, this agent keeps the runtime it has."
    end

    test "R2: every one of the 10 harness cards has the MB line of the 2.2 table" do
      html = switcher(nil, true)

      expected = %{
        "claude_code" => "187 MB per running agent (measured)",
        "codex" => "467 MB per running agent (measured)",
        "antigravity" => "125–300 MB per running agent (reported)",
        "native" => "≈2 MB per running agent (estimate)",
        "cursor" => "100–500 MB per running agent (rough)",
        "openclaw" => "under 1 MB in Cympho · no local process (estimate)",
        "openai_chat" => "under 1 MB in Cympho · no local process (estimate)",
        "process" => "Depends on your command",
        "http" => "under 1 MB in Cympho · no local process (estimate)",
        "agrenting" => "under 1 MB in Cympho · no local process (estimate)"
      }

      for harness <- @harnesses do
        assert [card] = Floki.find(html, ~s(button[data-harness="#{harness}"]))
        line = words(Floki.find(card, ".su-hm"))
        assert line != ""
        assert line == expected[harness], "#{harness}: #{line}"
      end

      assert text(Floki.find(html, ~s(button[data-harness="native"] .su-flag))) ==
               "Best for small servers"

      assert words(Floki.find(html, ~s(button[data-harness="more"] .su-hm))) ==
               "6 more ways to run"
    end

    test "R3: More opens the six cards; aria-expanded follows" do
      closed = switcher("native")
      assert [more] = Floki.find(closed, ~s(button[data-harness="more"]))
      assert attr_of(more, "aria-expanded") == "false"
      assert attr_of(more, "aria-controls") == nil
      assert Floki.find(closed, ".su-more") == []

      open = switcher("native", true)
      assert [more] = Floki.find(open, ~s(button[data-harness="more"]))
      assert attr_of(more, "aria-expanded") == "true"
      assert attr_of(more, "aria-controls") == "agent-runtime-profile-more"
      assert [row] = Floki.find(open, "#agent-runtime-profile-more.su-more")
      cards = Floki.find(row, "button.su-mcard")

      assert Enum.map(cards, &attr_of(&1, "data-harness")) ==
               ~w(cursor openclaw openai_chat process http agrenting)

      assert text(Floki.find(hd(cards), ".su-hn")) == "Grok Build"
      assert Enum.all?(cards, &(attr_of(&1, "aria-pressed") == "false"))
    end

    test "R3: a selected More harness opens the row and names the More card" do
      html = switcher("http")

      assert [more] = Floki.find(html, ~s(button[data-harness="more"]))
      assert attr_of(more, "aria-expanded") == "true"
      assert attr_of(more, "aria-pressed") == "true"
      assert text(Floki.find(more, ".su-hn")) == "HTTP"
      assert [http] = Floki.find(html, ~s(.su-more button[data-harness="http"]))
      assert attr_of(http, "aria-pressed") == "true"

      assert html
             |> Floki.find(".su-hz > button")
             |> Enum.take(4)
             |> Enum.all?(&(attr_of(&1, "aria-pressed") == "false"))
    end
  end

  describe "ink_memory (R4)" do
    test "Native shows ≈2×(1+helpers) MB and (estimate), with the bars" do
      draft = put_in(HarnessSetup.blank("native"), ["native", :helpers], 3)
      html = memory(draft)

      assert words(Floki.find(html, ".su-mem .su-big")) == "≈8 MB"
      assert text(html) =~ "about 8 MB (estimate)"
      assert text(html) =~ "Cympho bench, 2026-12-13"

      bars = Floki.find(html, ".su-bars li")

      assert Enum.map(bars, &text(Floki.find(&1, "span"))) == [
               "Native agent",
               "Claude Code",
               "Codex"
             ]

      assert [native | _] = bars
      assert "is-on" in classes(native)
      assert attr_of(native, "style") =~ ~r/^--w:0\.0\d+$/
      assert attr_of(List.last(bars), "style") == "--w:1.0"
    end

    test "Custom command shows its template's figure, or Depends on your command" do
      codex = memory(draft("process", %{"template" => "codex"}))
      assert words(Floki.find(codex, ".su-big")) == "467 MB"
      assert text(codex) =~ "per running agent (measured)"

      custom = memory(draft("process", %{"template" => "custom"}))
      assert text(Floki.find(custom, ".su-big")) == "Depends on your command"
    end

    test "a selected harness with a bar adds it and marks it" do
      html = memory(draft("antigravity"))

      assert words(Floki.find(html, ".su-big")) == "125–300 MB"
      assert [_, _, _, agy] = Floki.find(html, ".su-bars li")
      assert text(Floki.find(agy, "span")) == "Antigravity"
      assert "is-on" in classes(agy)
    end

    test "no harness renders no memory block" do
      assert memory(HarnessSetup.blank(nil)) == []
    end
  end

  describe "harness_cards (R6–R8, R11)" do
    test "R6: only the selected harness's fields render, with no <select> and no hidden panels" do
      for harness <- @harnesses do
        html = cards(draft(harness))
        fields = Enum.map(HarnessSetup.fields(harness), &elem(&1, 0))

        assert Floki.find(html, "select") == [], harness
        assert Floki.find(html, "[data-adapter-panel]") == [], harness

        assert [hidden] = Floki.find(html, ~s(input[name="agent[harness]"]))
        assert attr_of(hidden, "value") == harness

        names =
          html
          |> Floki.find("[name]")
          |> Enum.map(&attr_of(&1, "name"))
          |> Enum.filter(&String.starts_with?(&1, "agent[h]["))
          |> Enum.map(&(Regex.run(~r/^agent\[h\]\[([a-z_]+)\]/, &1) |> List.last()))
          |> Enum.uniq()

        assert names -- fields == [], "#{harness}: #{inspect(names -- fields)}"
      end
    end

    test "R7: no profile picker or preset; every model field is a text input without a list" do
      for harness <- @harnesses do
        html = cards(draft(harness))

        assert Floki.find(html, "[data-runtime-preset]") == []

        refute html
               |> Floki.find("[name]")
               |> Enum.any?(&(attr_of(&1, "name") =~ "profile")),
               harness

        models = Floki.find(html, ~s([name="agent[h][model]"]))
        assert models == Floki.find(html, ~s(input[type=text][name="agent[h][model]"])), harness
        assert Enum.all?(models, &(attr_of(&1, "list") == nil)), harness
      end

      # Every harness that has a model field shows it as typed text.
      for harness <- ~w(native claude_code codex cursor openai_chat openclaw process) do
        assert [_] =
                 Floki.find(cards(draft(harness)), ~s(input[type=text][name="agent[h][model]"])),
               harness
      end
    end

    test "R8: only Native has a context window field" do
      for harness <- @harnesses do
        html = cards(draft(harness))
        has_field = Floki.find(html, "#agent-native-context-window") != []

        assert has_field == (harness == "native"), harness

        if harness != "native",
          do: refute(text(html) =~ "Context window")
      end

      html = cards(draft("native", %{"context_window" => "200000"}))
      assert [field] = Floki.find(html, "input#agent-native-context-window")
      assert attr_of(field, "name") == "agent[h][context_window]"
      assert attr_of(field, "value") == "200000"

      assert [on] =
               Floki.find(
                 html,
                 ~s(.su-marks button[data-su-for="agent-native-context-window"].is-on)
               )

      assert attr_of(on, "data-su-set") == "200000"
    end

    test "R3: the window marks include 256k, which is on at 256000" do
      html = cards(draft("native", %{"context_window" => "256000"}))
      marks = Floki.find(html, ~s(.su-marks button[data-su-for="agent-native-context-window"]))

      assert Enum.map(marks, &attr_of(&1, "data-su-set")) ==
               ~w(64000 128000 200000 256000 400000 1000000 2000000)

      assert Enum.map(marks, &text/1) == ~w(64k 128k 200k 256k 400k 1M 2M)
      assert [on] = Enum.filter(marks, &("is-on" in classes(&1)))
      assert text(on) == "256k"

      # R4: a 256k window caps Summarise at 250k.
      assert attr_of(hd(Floki.find(html, "input#agent-native-summarize-at")), "max") == "250000"
    end

    test "R9: the Summarise slider stops at the window's cap" do
      html = cards(draft("native", %{"context_window" => "200000"}))
      assert [range] = Floki.find(html, "input#agent-native-summarize-at")
      assert attr_of(range, "max") == "200000"
      assert attr_of(range, "min") == "50000"
      assert attr_of(range, "step") == "10000"

      wide = cards(draft("native", %{"context_window" => "2000000"}))
      assert attr_of(hd(Floki.find(wide, "input#agent-native-summarize-at")), "max") == "1000000"

      # A window the save refuses does not drag the slider below its minimum:
      # it caps as no window does, at the 256k default's 250k (spec 03 D9).
      tiny = cards(draft("native", %{"context_window" => "30000"}))
      assert attr_of(hd(Floki.find(tiny, "input#agent-native-summarize-at")), "max") == "250000"
    end

    test "R27: Native thinking is one seg per provider; Off only on Anthropic" do
      html = cards(draft("native", %{"provider" => "anthropic"}))
      radios = Floki.find(html, ~s(#agent-native-thinking input[type=radio]))
      assert Enum.map(radios, &attr_of(&1, "value")) == ~w(auto off low medium high)
      assert Enum.all?(radios, &(attr_of(&1, "name") == "agent[native][thinking]"))

      assert seg_labels(html, "agent-native-thinking") == [
               "Provider default",
               "Off",
               "Low",
               "Medium",
               "High"
             ]

      # Compatible and Google get the seg too, on Provider default, with no quiet note.
      for provider <- ~w(openai_compatible google) do
        html =
          draft("native", %{"provider" => provider})
          |> put_in(["native", :thinking], "auto")
          |> cards()

        radios = Floki.find(html, ~s(#agent-native-thinking input[type=radio]))
        assert Enum.map(radios, &attr_of(&1, "value")) == ~w(auto low medium high), provider
        assert checked_value(html, "agent[native][thinking]") == "auto", provider
        refute text(html) =~ "controls thinking", provider
        refute text(html) =~ "Provider decides", provider
      end
    end

    test "R28: the Native thinking hint names what is sent" do
      hint = fn provider, thinking ->
        draft("native", %{"provider" => provider, "model" => "m"})
        |> put_in(["native", :thinking], thinking)
        |> cards()
        |> row_hint("Thinking")
      end

      assert hint.("anthropic", "medium") ==
               "Sent as thinking and output_config.effort. Best trade-off for multi-step coding."

      assert hint.("openai", "high") ==
               "Sent as reasoning.effort. Deep reasoning; slower and costs more."

      assert hint.("openai_compatible", "low") ==
               "Sent as reasoning_effort. Some services ignore it; one that rejects it fails the run."

      assert hint.("google", "medium") ==
               "Sent as generationConfig.thinkingConfig.thinkingLevel. Levels vary by model; Gemini 2.5 models take a budget and reject one."

      assert hint.("google", "auto") ==
               "Sent as generationConfig.thinkingConfig.thinkingLevel. Sends no level; the provider decides."

      # The Off note for models that cannot turn thinking off stays.
      off =
        draft("native", %{"provider" => "anthropic", "model" => "claude-opus-5-5"})
        |> put_in(["native", :thinking], "off")
        |> cards()

      assert row_hint(off, "Thinking") =~ "Off uses its lowest setting."
    end

    test "R27: Claude Code and Codex effort is a seg from CLI default to Max" do
      for harness <- ~w(claude_code codex) do
        html = cards(draft(harness))
        id = "agent-#{String.replace(harness, "_", "-")}-effort"

        radios = Floki.find(html, ~s(##{id} input[type=radio]))

        assert Enum.map(radios, &attr_of(&1, "value")) == [
                 "",
                 "low",
                 "medium",
                 "high",
                 "xhigh",
                 "max"
               ]

        assert Enum.all?(radios, &(attr_of(&1, "name") == "agent[h][effort]"))
        assert seg_labels(html, id) == ["CLI default", "Low", "Medium", "High", "Xhigh", "Max"]
        assert checked_value(html, "agent[h][effort]") == ""
        assert Floki.find(html, "#agent-model .su-quiet") == [], harness

        high = cards(draft(harness, %{"effort" => "high"}))
        assert checked_value(high, "agent[h][effort]") == "high"
      end

      assert row_hint(cards(draft("claude_code")), "Effort") ==
               "Sent as CLAUDE_CODE_EFFORT_LEVEL. Sends no level; the provider decides."

      assert row_hint(cards(draft("claude_code", %{"effort" => "max"})), "Effort") ==
               "Sent as CLAUDE_CODE_EFFORT_LEVEL. A level the model lacks runs at the nearest lower one."

      assert row_hint(cards(draft("codex", %{"effort" => "xhigh"})), "Effort") ==
               ~s(Sent as -c model_reasoning_effort="<level>". A level the model doesn't offer can fail the run.)
    end

    test "R28: the Claude Code gateway hint shows only with a Base URL" do
      refute text(cards(draft("claude_code"))) =~ "CLAUDE_CODE_ALWAYS_ENABLE_EFFORT"

      html = cards(draft("claude_code", %{"base_url" => "https://gw.example.com"}))

      assert text(html) =~
               "Through a gateway, add CLAUDE_CODE_ALWAYS_ENABLE_EFFORT=1 under Environment if the level does not arrive."
    end

    test "R27: OpenAI Chat has an Effort block outside Advanced" do
      html = cards(draft("openai_chat"))

      assert [blk] =
               html
               |> Floki.find("#agent-model .su-blk")
               |> Enum.filter(&(text(Floki.find(&1, ".su-blk-t")) == "Effort"))

      refute "ui-advanced-only" in classes(blk)

      radios = Floki.find(blk, ~s(input[type=radio][name="agent[h][effort]"]))
      assert Enum.map(radios, &attr_of(&1, "value")) == ["", "low", "medium", "high"]

      assert seg_labels(html, "agent-openai-chat-effort") == [
               "Provider default",
               "Low",
               "Medium",
               "High"
             ]

      assert row_hint(cards(draft("openai_chat", %{"effort" => "low"})), "Effort") ==
               "Sent as reasoning_effort. Some services ignore it; one that rejects it fails the run."
    end

    test "R30: an effort error shows under the seg; agy's Extra args name --effort" do
      for harness <- ~w(claude_code codex openai_chat) do
        html = cards(draft(harness), errors: %{"h.effort" => "Pick one of the levels shown."})
        assert text(Floki.find(html, "#agent-model")) =~ "Pick one of the levels shown.", harness
      end

      assert row_hint(cards(draft("antigravity")), "Extra args") ==
               "agy takes --effort (none to max)."
    end

    test "Native: the endpoint shows only for the compatible provider" do
      assert Floki.find(cards(draft("native")), "#agent-native-endpoint") == []

      html =
        cards(
          draft("native", %{"provider" => "openai_compatible", "endpoint" => "https://x.test/v1"})
        )

      assert [_] = Floki.find(html, "input#agent-native-endpoint")
      assert text(html) =~ "Sends to x.test"
    end

    test "Native: the preset cards, the change line and Reset" do
      clean = cards(draft("native"))

      radios = Floki.find(clean, ~s(#agent-native-preset.su-pz input[type=radio]))
      assert Enum.map(radios, &attr_of(&1, "value")) == ~w(recommended low_cost max_quality)
      assert Enum.all?(radios, &(attr_of(&1, "name") == "agent[native][preset]"))
      assert text(clean) =~ "No changes from Recommended."
      assert Floki.find(clean, ~s(button[phx-click="reset_native_options"])) == []

      changed = put_in(draft("native"), ["native", :helpers], 1)
      html = cards(changed)
      assert text(html) =~ "1 change from Recommended:"
      assert [_] = Floki.find(html, ~s(button[phx-click="reset_native_options"]))
    end

    test "the anchor ids of 3.6 stay on their fields" do
      anchors = %{
        "native" => ~w(agent-native-model agent-native-context-window),
        "claude_code" => ~w(agent-claude-code-model),
        "codex" => ~w(agent-codex-model),
        "cursor" => ~w(agent-cursor-command agent-cursor-model),
        "openclaw" => ~w(agent-openclaw-model agent-openclaw-endpoint),
        "openai_chat" => ~w(agent-openai-chat-model agent-openai-chat-endpoint),
        "process" => ~w(agent-process-command agent-process-model)
      }

      for {harness, ids} <- anchors, id <- ids do
        assert [_] = Floki.find(cards(draft(harness)), "##{id}"), "#{harness}: #{id}"
      end

      html = cards(draft("native", %{"provider" => "openai_compatible"}))
      assert [_] = Floki.find(html, "#agent-native-endpoint")
      assert [_] = Floki.find(cards(draft("codex")), "#agent-billing")
    end

    test "a field error marks the field and links its message" do
      html =
        cards(draft("codex", %{"model" => "claude-x"}), errors: %{"h.model" => "Not for Codex."})

      assert "is-err" in classes(tf_of(html, "agent-codex-model"))
      assert text(Floki.find(html, "#agent-codex-model-m")) == "Not for Codex."

      assert attr_of(hd(Floki.find(html, "#agent-codex-model")), "aria-describedby") ==
               "agent-codex-model-m"
    end

    test "a blank required field is a warning, not an error" do
      html = cards(draft("openai_chat"))

      assert "is-warn" in classes(tf_of(html, "agent-openai-chat-endpoint"))

      assert text(Floki.find(html, "#agent-openai-chat-endpoint-m")) ==
               "Required before it can run."
    end

    test "OpenClaw's runtime may be left to the gateway" do
      html = cards(draft("openclaw"))
      radios = Floki.find(html, ~s(input[name="agent[h][agent_runtime]"]))

      assert Enum.map(radios, &attr_of(&1, "value")) == ["", "subagent", "acp"]
      assert attr_of(hd(radios), "checked") != nil

      assert text(Floki.find(html, ~s(label[for="#{attr_of(hd(radios), "id")}"]))) ==
               "Gateway default"
    end

    test "Custom command lists the 10 templates with their command and MB" do
      html = cards(draft("process"))
      radios = Floki.find(html, ~s(#agent-process-template input[type=radio]))

      assert length(radios) == 10
      refute Enum.any?(radios, &(attr_of(&1, "value") == "antigravity"))
      assert text(html) =~ "codex · 467 MB"
      assert text(html) =~ "your own command · Depends on your command"
    end

    test "token inputs use the hook with their field and post a list" do
      html = cards(draft("process", %{"args" => ["--json"]}))

      assert [input] = Floki.find(html, "#agent-process-args")
      assert attr_of(input, "phx-hook") == "SetupTokenInput"
      assert attr_of(input, "data-field") == "args"
      assert [hidden] = Floki.find(html, ~s(input[type=hidden][name="agent[h][args][]"]))
      assert attr_of(hidden, "value") == "--json"
    end

    test "HTTP headers post key/value rows for kv_add/kv_remove" do
      html = cards(draft("http", %{"headers" => [["x-a", "1"]]}))

      assert [_] = Floki.find(html, ~s(input[name="agent[h][headers][0][key]"][value="x-a"]))
      assert [_] = Floki.find(html, ~s(input[name="agent[h][headers][0][value]"][value="1"]))
      assert [add] = Floki.find(html, ~s(#agent-http-headers button[phx-click="kv_add"]))
      assert attr_of(add, "phx-value-field") == "headers"
      assert [_] = Floki.find(html, ~s(input#agent-http-auth-token[type=password]))
    end

    test "stored secrets never reach the HTML; the token gets a Remove switch" do
      h = %{
        "auth_token" => "s3cret",
        "headers" => [["Authorization", "Bearer s3cret"], ["x-team", "core"]]
      }

      draft = draft("http", h)
      html = setup_column(draft)
      assigns = %{draft: draft}
      raw = rendered_to_string(~H"<.harness_cards draft={@draft} page={:setup} />")

      refute raw =~ "s3cret"
      assert [token] = Floki.find(html, "input#agent-http-auth-token[type=password]")
      assert attr_of(token, "value") in [nil, ""]
      assert attr_of(token, "placeholder") == "Saved. Type to replace"
      assert [_] = Floki.find(html, ~s(input[type=checkbox][name="agent[h][auth_token_clear]"]))
      assert [_] = Floki.find(html, ~s(input[name="agent[h][headers][0][value]"][value=""]))
      assert [_] = Floki.find(html, ~s(input[name="agent[h][headers][1][value]"][value="core"]))
      assert text(Floki.find(html, "#agent-model")) =~ "Saved. Type to replace"

      empty = cards(draft("http"))
      assert Floki.find(empty, ~s(input[name="agent[h][auth_token_clear]"])) == []
    end

    test "secret-like OpenClaw context and env values render empty" do
      draft =
        draft("openclaw", %{"context" => [["api_key", "s3cret"]]})
        |> Map.put("env", %{"GITHUB_TOKEN" => "s3cret", "FOO" => "1"})

      assigns = %{draft: draft}

      raw =
        rendered_to_string(~H"""
        <.harness_cards draft={@draft} page={:setup} />
        <.env_card draft={@draft} />
        <.ink_summary draft={@draft} />
        """)

      refute raw =~ "s3cret"
      assert raw =~ ~s(value="1")
    end

    test "steppers and the temperature slider accept every value errors/1 accepts" do
      html = cards(draft("agrenting", %{"poll_sec" => "1.2", "timeout_sec" => "90000"}))
      poll = hd(Floki.find(html, "#agent-agrenting-poll-sec"))
      assert attr_of(poll, "max") == nil
      assert attr_of(poll, "step") == "0.001"
      assert attr_of(poll, "min") == "0.001"
      assert attr_of(hd(Floki.find(html, "#agent-agrenting-timeout-sec")), "max") == nil

      html = cards(draft("openai_chat", %{"temperature" => "0.25"}))
      assert attr_of(hd(Floki.find(html, "#agent-openai-chat-temperature")), "step") == "any"

      # The Claude Code adapter refuses a stall timeout over 1 hour.
      html = cards(draft("claude_code"))
      assert attr_of(hd(Floki.find(html, "#agent-claude-code-stall-sec")), "max") == "3600"
      assert attr_of(hd(Floki.find(html, "#agent-claude-code-max-run-sec")), "max") == nil
    end

    test "a stored timeout that is not whole seconds shows how it is stored" do
      h = %{
        "timeout_sec" => "2",
        "stored_timeout" => %{"key" => "timeout_ms", "value" => 1500, "shown" => "2"}
      }

      html = cards(draft("codex", h))

      assert text(Floki.find(html, "#agent-run-limits")) =~ "Stored as 1500 ms."
    end

    test "R14: every radio, checkbox and range has an accessible name; radio groups share one name" do
      for harness <- @harnesses do
        html = setup_column(draft(harness))

        for input <-
              Floki.find(html, "input[type=radio], input[type=checkbox], input[type=range]") do
          assert named?(html, input), "#{harness}: #{inspect(input)}"
        end

        for group <- Floki.find(html, "fieldset") do
          names =
            group
            |> Floki.find("input[type=radio]")
            |> Enum.map(&attr_of(&1, "name"))
            |> Enum.uniq()

          assert length(names) <= 1, "#{harness}: #{inspect(names)}"
        end
      end
    end

    test "R21: a draft without a harness renders no card" do
      html = cards(HarnessSetup.blank(nil))

      assert Floki.find(html, ".su-bz") == []
      assert Floki.find(html, ~s(input[name="agent[harness]"])) == []
    end
  end

  describe "API key row (spec 03 R7, R9, R10)" do
    test "the four harnesses show chips under Model, Default first and pre-selected" do
      cases = [
        {"native", %{"provider" => "anthropic"}, [native_keys: ["ANTHROPIC_API_KEY"]],
         "ANTHROPIC_API_KEY (default)"},
        {"claude_code", %{}, [secret_keys: ["ANTHROPIC_API_KEY"]], "ANTHROPIC_API_KEY (default)"},
        {"codex", %{}, [secret_keys: ["CODEX_API_KEY"]], "CODEX_API_KEY (default)"},
        {"openai_chat", %{"endpoint" => "https://cli.llmotions.com/v1"},
         [secret_keys: ["OPENAI_API_KEY", "LLMOTIONS_API_KEY"]], "LLMOTIONS_API_KEY (default)"}
      ]

      for {harness, h, opts, default} <- cases do
        html = cards(draft(harness, h), opts)
        row = row(html, "API key")

        assert [{"", ^default, true} | _] = key_chips(html), harness
        assert List.last(key_chips(html)) == {"+new", "+ New key", false}, harness
        assert Floki.find(row, "fieldset.su-chips.mono") != [], harness
        assert Floki.find(row, "a") == [], "#{harness}: no link leaves the page"
        refute text(Floki.find(html, "#agent-model")) =~ "Settings › Secrets", harness

        # The row sits right under Model.
        labels =
          html
          |> Floki.find("#agent-model .su-rw-l")
          |> Enum.map(&(&1 |> Floki.text(deep: false) |> String.trim()))

        assert Enum.at(labels, Enum.find_index(labels, &(&1 == "Model")) + 1) == "API key",
               harness
      end

      # OpenAI Chat: the other found names are choices.
      html =
        cards(draft("openai_chat", %{"endpoint" => "https://cli.llmotions.com/v1"}),
          secret_keys: ["OPENAI_API_KEY", "LLMOTIONS_API_KEY"]
        )

      assert Enum.map(key_chips(html), &elem(&1, 0)) == ["", "OPENAI_API_KEY", "+new"]
    end

    test "nothing found: the first expected name is missing; Claude Code falls back to the CLI" do
      assert [{"", "OPENAI_API_KEY (missing)", true} | _] = key_chips(cards(draft("codex")))

      assert [{"", "CLI login or wrapper (default)", true} | _] =
               key_chips(cards(draft("claude_code")))
    end

    test "choices are key-like names only, sorted, without the found default" do
      html =
        cards(draft("codex"),
          secret_keys: ["ZED_API_KEY", "GITHUB_TOKEN", "OPENAI_API_KEY", "REPO_URL", "A_KEY"]
        )

      assert Enum.map(key_chips(html), &elem(&1, 0)) ==
               ["", "A_KEY", "GITHUB_TOKEN", "ZED_API_KEY", "+new"]
    end

    test "Native counts only native_keys (company keys with a value)" do
      html =
        cards(draft("native", %{"provider" => "anthropic"}),
          secret_keys: ["ANTHROPIC_API_KEY", "AGENT_API_KEY"],
          native_keys: ["LLMOTIONS_API_KEY"]
        )

      assert Enum.map(key_chips(html), &elem(&1, 1)) ==
               ["ANTHROPIC_API_KEY (missing)", "LLMOTIONS_API_KEY", "+ New key"]

      # Without native_keys, secret_keys stand in.
      html =
        cards(draft("native", %{"provider" => "anthropic"}), secret_keys: ["ANTHROPIC_API_KEY"])

      assert [{"", "ANTHROPIC_API_KEY (default)", true} | _] = key_chips(html)
    end

    test "a picked name is checked; one that has gone shows missing" do
      html =
        cards(draft("codex", %{"api_key_secret" => "TEAM_API_KEY"}),
          secret_keys: ["TEAM_API_KEY", "OPENAI_API_KEY"]
        )

      assert {"TEAM_API_KEY", "TEAM_API_KEY", true} in key_chips(html)
      assert {"", "OPENAI_API_KEY (default)", false} in key_chips(html)

      gone = cards(draft("codex", %{"api_key_secret" => "GONE_API_KEY"}))
      assert {"GONE_API_KEY", "GONE_API_KEY (missing)", true} in key_chips(gone)

      # Pinning the name the default finds keeps both chips.
      pinned =
        cards(
          draft("native", %{"provider" => "anthropic", "api_key_secret" => "ANTHROPIC_API_KEY"}),
          native_keys: ["ANTHROPIC_API_KEY"]
        )

      assert Enum.map(key_chips(pinned), &{elem(&1, 0), elem(&1, 2)}) ==
               [{"", false}, {"ANTHROPIC_API_KEY", true}, {"+new", false}]
    end

    test "a named key drives the summary and the env card's key lookup" do
      draft = draft("claude_code", %{"api_key_secret" => "TEAM_API_KEY"})
      assigns = %{draft: draft}

      html =
        doc(~H"""
        <.ink_summary draft={@draft} secret_keys={[]} />
        <.env_card draft={@draft} secret_keys={[]} />
        """)

      assert text(html) =~ "TEAM_API_KEY missing"

      assert html |> Floki.find("#agent-env-vars .su-kc code") |> Enum.map(&text/1) == [
               "TEAM_API_KEY"
             ]

      # A Claude Code agent without a name still shows no key (a wrapper brings its own).
      assigns = %{draft: draft("claude_code")}
      plain = doc(~H"<.ink_summary draft={@draft} secret_keys={[]} />")
      refute "Key" in Enum.map(Floki.find(plain, ".su-ikv dt"), &text/1)
    end

    test "a named key counts only from Secrets, never an env row of that name (R14)" do
      named =
        draft("codex", %{"api_key_secret" => "TEAM_API_KEY"})
        |> Map.put("env", %{"TEAM_API_KEY" => ""})

      assigns = %{draft: named}

      html =
        doc(~H"""
        <.ink_summary draft={@draft} secret_keys={[]} />
        <.env_card draft={@draft} secret_keys={[]} />
        """)

      assert text(html) =~ "TEAM_API_KEY missing"
      assert words(Floki.find(html, "#agent-env-vars .su-kc")) =~ "TEAM_API_KEY not in Secrets"

      # In Secrets it is found; the automatic lookup still counts env rows.
      assigns = %{draft: named, auto: Map.put(draft("codex"), "env", %{"OPENAI_API_KEY" => "k"})}

      found =
        doc(~H"""
        <.ink_summary draft={@draft} secret_keys={["TEAM_API_KEY"]} />
        <.env_card draft={@auto} secret_keys={[]} />
        """)

      refute text(found) =~ "missing"
      assert words(Floki.find(found, "#agent-env-vars .su-kc")) =~ "OPENAI_API_KEY in Secrets"
    end

    test "a pending new key: its chip checked, a name and an always-empty password field" do
      for ready? <- [false, true] do
        new_key = %{name: "LLMOTIONS_API_KEY_2", ready?: ready?, error: nil}

        html =
          cards(
            draft("native", %{
              "provider" => "anthropic",
              "api_key_secret" => "LLMOTIONS_API_KEY_2"
            }),
            native_keys: ["LLMOTIONS_API_KEY"],
            new_key: new_key
          )

        assert Enum.map(key_chips(html), &elem(&1, 1)) == [
                 "ANTHROPIC_API_KEY (missing)",
                 "LLMOTIONS_API_KEY",
                 "LLMOTIONS_API_KEY_2 (new)",
                 "+ New key"
               ]

        assert {"LLMOTIONS_API_KEY_2", "LLMOTIONS_API_KEY_2 (new)", true} in key_chips(html)

        assert [name] = Floki.find(html, ~s(input[type=text][name="agent[new_api_key][name]"]))
        assert attr_of(name, "value") == "LLMOTIONS_API_KEY_2"

        assert [key] = Floki.find(html, ~s(input[name="agent[new_api_key][value]"]))
        assert attr_of(key, "type") == "password"
        assert attr_of(key, "value") == ""
        assert attr_of(key, "autocomplete") == "new-password"

        assert attr_of(key, "placeholder") ==
                 if(ready?, do: "Key ready (hidden)", else: "Paste the key")

        assert text(html) =~ "LLMOTIONS_API_KEY_2 · key ready" == ready?

        assert row_hint(html, "API key") ==
                 "Saved to Settings › Secrets as LLMOTIONS_API_KEY_2 when you click Save changes. Cympho never shows it again."
      end

      hire =
        cards(draft("codex", %{"api_key_secret" => "OPENAI_API_KEY"}),
          page: :hire,
          new_key: %{name: "OPENAI_API_KEY", ready?: false, error: nil}
        )

      assert row_hint(hire, "API key") =~ "when you click Hire."
      assert Floki.find(cards(draft("codex")), ~s([name^="agent[new_api_key]"])) == []
    end

    test "name errors show under the name field, or under the chips" do
      taken = "LLMOTIONS_API_KEY already exists. Pick it above, or choose another name."

      html =
        cards(draft("openai_chat", %{"api_key_secret" => "LLMOTIONS_API_KEY"}),
          new_key: %{name: "LLMOTIONS_API_KEY", ready?: true, error: taken}
        )

      assert "is-err" in classes(tf_of(html, "agent-new-api-key-name"))
      assert text(Floki.find(html, "#agent-new-api-key-name-m")) == taken

      bad = "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."

      html =
        cards(draft("codex", %{"api_key_secret" => "bad name"}),
          errors: %{"h.api_key_secret" => bad}
        )

      assert text(row(html, "API key")) =~ bad
    end

    test "a refused name keeps + New key checked and the saved key of that name a chip" do
      taken = "R2_SMOKE_KEY already exists. Pick it above, or choose another name."

      html =
        cards(draft("native", %{"provider" => "anthropic", "api_key_secret" => "R2_SMOKE_KEY"}),
          native_keys: ["R2_SMOKE_KEY"],
          new_key: %{name: "R2_SMOKE_KEY", ready?: true, error: taken}
        )

      assert key_chips(html) == [
               {"", "ANTHROPIC_API_KEY (missing)", false},
               {"R2_SMOKE_KEY", "R2_SMOKE_KEY", false},
               {"+new", "+ New key", true}
             ]

      assert text(Floki.find(html, "#agent-new-api-key-name-m")) == taken
      refute text(row(html, "API key")) =~ "Saved to Settings"

      # A badly formed name is no chip at all, not even a missing one.
      bad = "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."

      html =
        cards(draft("codex", %{"api_key_secret" => "BAD-NAME"}),
          errors: %{"h.api_key_secret" => bad},
          new_key: %{name: "BAD-NAME", ready?: false, error: nil}
        )

      assert key_chips(html) == [
               {"", "OPENAI_API_KEY (missing)", false},
               {"+new", "+ New key", true}
             ]

      refute text(row(html, "API key")) =~ "Saved to Settings"
    end

    test "Native's summary and env card find a named key in native_keys only" do
      draft = draft("native", %{"provider" => "anthropic", "api_key_secret" => "TEAM_API_KEY"})
      assigns = %{draft: draft}

      # An instance or agent secret, or a blank one, is not in native_keys: the run refuses it.
      html =
        doc(~H"""
        <.ink_summary draft={@draft} secret_keys={["TEAM_API_KEY"]} native_keys={[]} />
        <.env_card draft={@draft} secret_keys={["TEAM_API_KEY"]} native_keys={[]} />
        """)

      assert text(html) =~ "TEAM_API_KEY missing"
      assert words(Floki.find(html, "#agent-env-vars .su-kc")) =~ "TEAM_API_KEY not in Secrets"

      found =
        doc(~H"""
        <.ink_summary draft={@draft} secret_keys={[]} native_keys={["TEAM_API_KEY"]} />
        <.env_card draft={@draft} secret_keys={[]} native_keys={["TEAM_API_KEY"]} />
        """)

      refute text(found) =~ "missing"
      assert words(Floki.find(found, "#agent-env-vars .su-kc")) =~ "TEAM_API_KEY in Secrets"
    end

    test "OpenClaw and Agrenting keep their key chip; the others show no key row" do
      openclaw = cards(draft("openclaw"))
      assert Floki.find(openclaw, ~s([name="agent[h][api_key_secret]"])) == []
      assert text(Floki.find(openclaw, "#agent-model .su-kc")) =~ "OPENCLAW_API_KEY"

      agrenting = cards(draft("agrenting"))
      assert text(Floki.find(agrenting, "#agent-model .su-kc")) =~ "AGRENTING_API_KEY"

      for harness <- ~w(antigravity cursor process http) do
        assert Floki.find(cards(draft(harness)), ~s([name="agent[h][api_key_secret]"])) == [],
               harness
      end
    end
  end

  describe "Same as (spec 03 R22, R24)" do
    @native_conn %{
      id: "c1",
      harness: "native",
      fields: %{
        "provider" => "openai_compatible",
        "endpoint" => "https://cli.llmotions.com/v1/chat/completions",
        "model" => "muse-1",
        "context_window" => "400000",
        "api_key_secret" => "LLMOTIONS_API_KEY"
      },
      agents: ["CEO", "CTO"],
      label: "cli.llmotions.com · muse-1 · LLMOTIONS_API_KEY"
    }

    @other_conn %{
      @native_conn
      | id: "c2",
        fields: %{@native_conn.fields | "model" => "muse-2"},
        agents: ["Jun"],
        label: "cli.llmotions.com · muse-2 · LLMOTIONS_API_KEY"
    }

    @codex_conn %{
      id: "c3",
      harness: "codex",
      fields: %{"model" => "gpt-x", "base_url" => "", "api_key_secret" => ""},
      agents: ["Ada"],
      label: "gpt-x"
    }

    @conns [@native_conn, @other_conn, @codex_conn]

    test "one button per connection of the card's harness, first in the Model card" do
      html = cards(draft("native"), connections: @conns)
      buttons = Floki.find(html, "#agent-model button.su-chip")

      assert Enum.map(buttons, &attr_of(&1, "phx-value-id")) == ["c1", "c2"]
      assert Enum.all?(buttons, &(attr_of(&1, "phx-click") == "use_connection"))
      assert Enum.all?(buttons, &(attr_of(&1, "type") == "button"))

      assert Enum.map(buttons, &text/1) == [
               "CEO +1 · cli.llmotions.com · muse-1 · LLMOTIONS_API_KEY",
               "Jun · cli.llmotions.com · muse-2 · LLMOTIONS_API_KEY"
             ]

      assert attr_of(hd(buttons), "title") == "CEO, CTO"

      [first | _] = Floki.find(html, "#agent-model .su-rw")

      assert first |> Floki.find(".su-rw-l") |> Floki.text(deep: false) |> String.trim() ==
               "Same as"

      codex = cards(draft("codex"), connections: @conns)

      assert codex
             |> Floki.find("#agent-model button.su-chip")
             |> Enum.map(&attr_of(&1, "phx-value-id")) == ["c3"]
    end

    test "first row of the first block on each of the four harnesses" do
      conns =
        for harness <- ~w(native claude_code codex openai_chat),
            do: %{@codex_conn | id: harness, harness: harness}

      for harness <- ~w(native claude_code codex openai_chat) do
        html = cards(draft(harness), connections: conns)
        [blk | _] = Floki.find(html, "#agent-model .su-blk")
        [first | _] = Floki.find(blk, ".su-rw")

        assert first |> Floki.find(".su-rw-l") |> Floki.text(deep: false) |> String.trim() ==
                 "Same as"

        assert [button] = Floki.find(first, "button.su-chip")
        assert attr_of(button, "phx-value-id") == harness
      end
    end

    test "no row without connections for the harness" do
      for conns <- [[], [@codex_conn]] do
        html = cards(draft("native"), connections: conns)
        assert Floki.find(html, ~s(button[phx-click="use_connection"])) == []
        refute text(html) =~ "Same as"
      end

      assert Floki.find(cards(draft("openclaw"), connections: @conns), "button.su-chip") == []
    end

    test "the button matching the draft is pressed, whatever the window" do
      h = Map.put(@native_conn.fields, "context_window", "256000")
      html = cards(draft("native", h), connections: @conns)

      assert html
             |> Floki.find("#agent-model button.su-chip")
             |> Enum.map(&attr_of(&1, "aria-pressed")) == ["true", "false"]

      typed = cards(draft("native", %{h | "model" => "typed"}), connections: @conns)

      assert typed
             |> Floki.find("#agent-model button.su-chip")
             |> Enum.all?(&(attr_of(&1, "aria-pressed") == "false"))
    end

    test "off OpenAI-compatible a stale endpoint left in the draft is ignored" do
      anthropic = %{
        @native_conn
        | fields: %{@native_conn.fields | "provider" => "anthropic", "endpoint" => ""}
      }

      h =
        Map.put(anthropic.fields, "endpoint", "https://cli.llmotions.com/v1/chat/completions")

      html = cards(draft("native", h), connections: [anthropic])

      assert html
             |> Floki.find("#agent-model button.su-chip")
             |> Enum.map(&attr_of(&1, "aria-pressed")) == ["true"]
    end
  end

  describe "Agrenting on Hire (R28)" do
    test "the card links to the marketplace and says Hire is done there" do
      html = cards(draft("agrenting"), page: :hire)

      assert Floki.find(html, ~s(#agent-model a[href="/agents/remote"])) != []
      assert text(html) =~ "Hire Agrenting agents from the marketplace."
    end

    test "on Setup the remote agent ID links to a remote hire" do
      html = cards(draft("agrenting"))

      refute text(html) =~ "Hire Agrenting agents from the marketplace."
      assert Floki.find(html, ~s(#agent-model a[href="/agents/remote"])) != []
      assert text(html) =~ "not set"
    end
  end

  describe "Billing (R30)" do
    test ":tokens harnesses show the three rate fields for the current model" do
      html = cards(draft("codex", %{"model" => "gpt-5.4-mini"}))

      assert [card] = Floki.find(html, "#agent-billing")
      refute "ui-advanced-only" in classes(card)

      names =
        card |> Floki.find("input[name^='agent[pricing]']") |> Enum.map(&attr_of(&1, "name"))

      assert names == [
               "agent[pricing][input_usd_per_mtok]",
               "agent[pricing][output_usd_per_mtok]",
               "agent[pricing][cached_input_usd_per_mtok]"
             ]

      assert text(card) =~ "Rates for gpt-5.4-mini."
      assert text(card) =~ "Cost shows as Unknown until both rates are set."
      assert text(card) =~ "Codex reports tokens only."
    end

    test "both rates give an estimate; Flat rate counts as zero" do
      draft =
        draft("codex", %{"model" => "m"})
        |> Map.put("rates", %{
          "input_usd_per_mtok" => "1",
          "output_usd_per_mtok" => "4",
          "cached_input_usd_per_mtok" => ""
        })

      assert text(cards(draft)) =~ "costs about $1.40."

      assert text(cards(Map.put(draft, "billing_mode", "flat_rate"))) =~
               "Counts as $0.00 in Spending."
    end

    test "a billing error marks the rate fields" do
      html =
        cards(draft("codex", %{"model" => "m"}),
          errors: %{"rates" => "Billing needs both an input and an output rate."}
        )

      assert text(Floki.find(html, "#agent-billing-rates-m")) =~ "Billing needs both"

      assert html
             |> Floki.find("#agent-billing .su-rate .su-tf")
             |> Enum.all?(&("is-err" in classes(&1)))
    end

    test ":tokens without a model asks for one first" do
      html = cards(draft("codex"))

      assert Floki.find(html, "input[name^='agent[pricing]']") == []
      assert text(html) =~ "Set a model first."
    end

    test ":cost and :none harnesses show the quiet line and no rate field" do
      claude = cards(draft("claude_code", %{"model" => "claude-sonnet-5-5"}))
      assert Floki.find(claude, "input[name^='agent[pricing]']") == []
      assert text(Floki.find(claude, "#agent-billing")) =~ "Claude Code reports its cost itself."

      for harness <- ~w(cursor http openclaw agrenting) do
        html = cards(draft(harness, %{"model" => "m"}))
        assert Floki.find(html, "input[name^='agent[pricing]']") == [], harness

        assert text(Floki.find(html, "#agent-billing")) =~
                 "This harness reports no usage. Only Flat rate makes it priceable."
      end
    end

    test "the billing mode is a segmented control, never a select" do
      html = cards(draft("native"))

      radios = Floki.find(html, ~s(#agent-billing-mode input[type=radio]))
      assert Enum.map(radios, &attr_of(&1, "value")) == ~w(metered flat_rate)
      assert Enum.all?(radios, &(attr_of(&1, "name") == "agent[billing_mode]"))
    end
  end

  describe "Backup runtime (R34)" do
    test "off by default: only the switch posts" do
      html = cards(draft("native"))

      assert [card] = Floki.find(html, "#agent-backup")
      assert "ui-advanced-only" in classes(card)

      assert [_] =
               Floki.find(card, ~s(input[type=hidden][name="agent[backup][on]"][value="false"]))

      assert [switch] = Floki.find(card, ~s(input[role=switch][name="agent[backup][on]"]))
      assert attr_of(switch, "checked") == nil
      assert Floki.find(card, ~s(input[name="agent[backup][model]"])) == []
      assert text(card) =~ "(429, quota)"
    end

    test "on: harness chips, model, and the harness's own fields" do
      html =
        cards(
          with_backup(draft("native", %{"model" => "m1"}), %{
            "adapter" => "openai_chat",
            "model" => "m2"
          })
        )

      assert [card] = Floki.find(html, "#agent-backup")
      assert attr_of(hd(Floki.find(card, "input[role=switch]")), "checked") != nil

      chips = Floki.find(card, ~s(input[type=radio][name="agent[backup][adapter]"]))
      assert Enum.map(chips, &attr_of(&1, "value")) == ~w(claude_code codex native openai_chat)
      assert [_] = Floki.find(card, ~s(input[name="agent[backup][model]"][value="m2"]))
      assert [_] = Floki.find(card, ~s(input[name="agent[backup][endpoint]"]))
      assert Floki.find(card, ~s(input[name="agent[backup][command]"])) == []

      # Its own model: its own rate fields.
      assert length(Floki.find(card, "input[name^='agent[backup][rates]']")) == 3
    end

    test "R34: a backup on the main model shows no rate fields, only the shared-rates line" do
      html =
        cards(
          with_backup(draft("native", %{"model" => "m1"}), %{
            "adapter" => "codex",
            "model" => "m1"
          })
        )

      assert [card] = Floki.find(html, "#agent-backup")
      assert Floki.find(card, "input[name^='agent[backup][rates]']") == []
      assert text(card) =~ "Uses the rates for m1 above."
    end

    test "Claude Code backup: optional command and base URL, no rate fields" do
      html =
        cards(
          with_backup(draft("codex", %{"model" => "m1"}), %{
            "adapter" => "claude_code",
            "model" => "claude-sonnet-5-5"
          })
        )

      assert [card] = Floki.find(html, "#agent-backup")
      assert [_] = Floki.find(card, ~s(input[name="agent[backup][command]"]))
      assert text(card) =~ "Base URL"
      assert Floki.find(card, "input[name^='agent[backup][rates]']") == []
    end

    test "Native backup: the provider pick, and the endpoint only for the compatible provider" do
      html =
        cards(with_backup(draft("codex"), %{"adapter" => "native", "provider" => "anthropic"}))

      assert [_ | _] = Floki.find(html, ~s(input[type=radio][name="agent[backup][provider]"]))
      assert Floki.find(html, ~s(input[name="agent[backup][endpoint]"])) == []

      compat =
        cards(
          with_backup(draft("codex"), %{"adapter" => "native", "provider" => "openai_compatible"})
        )

      assert [_] = Floki.find(compat, ~s(input[name="agent[backup][endpoint]"]))
    end

    test "the equal-runtime error shows under the harness" do
      html =
        cards(with_backup(draft("codex"), %{"adapter" => "codex"}),
          errors: %{"backup" => "The backup must differ from the main runtime."}
        )

      assert text(Floki.find(html, "#agent-backup")) =~
               "The backup must differ from the main runtime."
    end

    test "a legacy fallback list is named, with what turning on a backup does" do
      assigns = %{draft: draft("codex")}

      html =
        doc(~H"""
        <.harness_cards draft={@draft} legacy_fallback={["claude-sonnet", "native-x"]} />
        """)

      assert text(Floki.find(html, "#agent-backup")) =~
               "legacy fallback list: claude-sonnet, native-x. Turning on a backup replaces it."
    end
  end

  describe "Simple and Advanced (R40)" do
    test "Backup, Run limits, Environment, Permissions and Readiness are Advanced only" do
      html = setup_column(draft("codex"))

      for id <- ~w(agent-backup agent-run-limits agent-env-vars agent-permissions) do
        assert [card] = Floki.find(html, "##{id}")
        assert "ui-advanced-only" in classes(card), id
      end

      # Hidden in Simple, but their inputs still submit.
      assert Floki.find(html, "#agent-run-limits input[name='agent[max_concurrent_jobs]']") != []
      assert Floki.find(html, "#agent-run-limits input[disabled]") == []

      assigns = %{}

      ready =
        doc(~H"""
        <.ink_ready items={[%{status: :ok, label: "Selected adapter", detail: "Codex"}]} />
        """)

      assert [section] = Floki.find(ready, "section.su-ready")
      assert "ui-advanced-only" in classes(section)
    end

    test "Billing and the model card stay in both modes" do
      html = setup_column(draft("codex"))

      for id <- ~w(agent-model agent-tools agent-billing) do
        refute "ui-advanced-only" in classes(hd(Floki.find(html, "##{id}"))), id
      end
    end

    test "The rest lives in Advanced is Simple only and turns Advanced on" do
      assigns = %{draft: draft("codex")}

      html =
        doc(~H"""
        <.advanced_more draft={@draft} />
        """)

      assert [section] = Floki.find(html, "section.su-bz")
      assert "ui-simple-only" in classes(section)
      assert [button] = Floki.find(section, "button[data-ui-mode-option]")
      assert attr_of(button, "data-ui-mode-option") == "advanced"

      assert text(section) =~
               "Advanced adds 9 more settings: Run limits, Backup runtime, Environment and keys, Permissions, and 1 more row in the cards above."
    end

    test "advanced_rows/2 counts what the cards render, for every harness, page and backup" do
      backups = [
        nil,
        %{
          "adapter" => "codex",
          "model" => "x1",
          "endpoint" => "",
          "provider" => "anthropic",
          "command" => "",
          "rates" => %{}
        },
        %{
          "adapter" => "native",
          "model" => "",
          "endpoint" => "",
          "provider" => "openai_compatible",
          "command" => "",
          "rates" => %{}
        },
        %{
          "adapter" => "claude_code",
          "model" => "m",
          "endpoint" => "",
          "provider" => "anthropic",
          "command" => "",
          "rates" => %{}
        }
      ]

      drafts =
        for(
          harness <- @harnesses,
          backup <- backups,
          do: harness |> draft(%{"model" => "m"}) |> Map.put("backup", backup)
        ) ++ [HarnessSetup.blank(nil)]

      for draft <- drafts, page <- [:setup, :hire] do
        {harness, backup} = {draft["harness"], draft["backup"]}
        assigns = %{draft: draft, page: page}

        html =
          if page == :setup,
            do: setup_column(draft),
            else: doc(~H"<.harness_cards draft={@draft} page={@page} />")

        {cards, inline} = advanced_rows(draft, page)
        bezels = Floki.find(html, ".su-bz")
        {adv, plain} = Enum.split_with(bezels, &("ui-advanced-only" in classes(&1)))

        adv_counts =
          Enum.map(adv, fn card ->
            {card |> Floki.find(".su-bz-h h3") |> Floki.text(deep: false) |> String.trim(),
             length(Floki.find(card, ".su-rw"))}
          end)

        plain_rows =
          Enum.sum(
            for card <- plain,
                blk <- Floki.find(card, ".su-blk"),
                row <- Floki.find(blk, ".su-rw") do
              if "ui-advanced-only" in classes(blk) or "ui-advanced-only" in classes(row),
                do: 1,
                else: 0
            end
          )

        assert Enum.sort(adv_counts) == Enum.sort(cards), "#{harness} #{page} #{inspect(backup)}"
        assert plain_rows == inline, "#{harness} #{page} #{inspect(backup)}"
      end
    end
  end

  describe "Setup-only cards" do
    test "env rows use the existing events; Claude Code locks its two env rows" do
      draft = draft("claude_code", %{"model" => "claude-sonnet-5-5", "base_url" => ""})
      assigns = %{draft: draft, rows: [%{key: "FOO", value: "1"}]}

      html =
        doc(~H"""
        <.env_card draft={@draft} rows={@rows} secret_keys={["X"]} errors={%{"env" => "Bad."}} />
        """)

      assert [card] = Floki.find(html, "#agent-env-vars")
      assert "ui-advanced-only" in classes(card)
      assert [_] = Floki.find(card, ~s(input[name="env_keys[0]"][value="FOO"]))
      assert [_] = Floki.find(card, ~s(input[name="env_values[0]"][value="1"]))
      assert [_] = Floki.find(card, ~s(button[phx-click="add_env_row"]))
      assert [_] = Floki.find(card, ~s(button[phx-click="remove_env_row"]))

      locked = Floki.find(card, "input[readonly]")
      assert Enum.map(locked, &attr_of(&1, "value")) == ["ANTHROPIC_MODEL", "claude-sonnet-5-5"]
      assert Enum.all?(locked, &(attr_of(&1, "name") == nil))
      assert text(card) =~ "1 encrypted secret available"
      assert text(Floki.find(card, "#agent-env-rows-m")) == "Bad."
    end

    test "env key lookup lists the key order and marks the found key" do
      assigns = %{draft: draft("codex")}

      html =
        doc(~H"""
        <.env_card draft={@draft} secret_keys={["CODEX_API_KEY"]} />
        """)

      chips = Floki.find(html, ".su-kc")
      assert Enum.map(chips, &text(Floki.find(&1, "code"))) == ["OPENAI_API_KEY", "CODEX_API_KEY"]
      assert "is-ok" in classes(List.last(chips))
      assert text(html) =~ "do not reach the Codex CLI"
    end

    test "permissions are three switches with false sentinels" do
      assigns = %{}

      html =
        doc(~H"""
        <.permissions_card permissions={%{"can_assign_tasks" => true}} />
        """)

      for key <- ~w(can_create_agents can_assign_tasks can_approve) do
        assert [_] =
                 Floki.find(
                   html,
                   ~s(input[type=hidden][name="permissions[#{key}]"][value="false"])
                 )

        assert [_] =
                 Floki.find(
                   html,
                   ~s(input[role=switch][name="permissions[#{key}]"][value="true"])
                 )
      end

      assert attr_of(hd(Floki.find(html, "#agent-perm-can-assign-tasks")), "checked") != nil
      assert attr_of(hd(Floki.find(html, "#agent-perm-can-approve")), "checked") == nil
      assert text(html) =~ "Only Assign tasks is checked when this agent acts."
    end

    test "identity: name and title fields, role and reports-to chips" do
      form =
        to_form(%{"name" => "CEO", "title" => "", "role" => "ceo", "parent_id" => ""}, as: :agent)

      assigns = %{form: form}

      html =
        doc(~H"""
        <.identity_card
          form={@form}
          reports_to={[{"— No manager —", ""}, {"Jun · Engineer", "a1"}]}
          saved_role="cto"
        />
        """)

      assert [_] = Floki.find(html, ~s(input#agent-name[name="agent[name]"][value="CEO"]))
      assert [_] = Floki.find(html, ~s(input#agent-title[name="agent[title]"]))

      roles = Floki.find(html, ~s(input[type=radio][name="agent[role]"]))
      assert "ceo" in Enum.map(roles, &attr_of(&1, "value"))
      assert attr_of(Enum.find(roles, &(attr_of(&1, "value") == "ceo")), "checked") != nil

      parents = Floki.find(html, ~s(input[type=radio][name="agent[parent_id]"]))
      assert Enum.map(parents, &attr_of(&1, "value")) == ["", "a1"]
      assert attr_of(hd(parents), "checked") != nil
      assert text(Floki.find(html, "#agent-parent-id")) =~ "No manager"
      assert html |> Floki.find("#agent-parent-id .su-av") |> Enum.map(&text/1) == ["", "JU"]
      assert text(html) =~ "saving asks the board first"
      assert Floki.find(html, "select") == []
    end

    test "links: Instructions and Skills switch tabs; Native adds its defaults" do
      assigns = %{draft: draft("native")}

      html =
        doc(~H"""
        <.links_card draft={@draft} />
        """)

      assert [_] =
               Floki.find(
                 html,
                 ~s(button.su-lk[phx-click="set_tab"][phx-value-tab="instructions"])
               )

      assert [_] = Floki.find(html, ~s(button.su-lk[phx-click="set_tab"][phx-value-tab="skills"]))

      # R20: the same words in Simple and Advanced.
      assert html |> Floki.find("button.su-lk em") |> Enum.map(&text/1) ==
               ["Open Instructions", "Open Skills"]

      assert html |> Floki.find("button.su-lk em") |> Enum.all?(&(classes(&1) == []))
      refute text(html) =~ "In Advanced"

      assert [_] = Floki.find(html, ~s(a.su-lk[href="/settings/adapters/native"]))
      assert [_] = Floki.find(html, ~s(a.su-lk[href="/settings/secrets"]))

      assigns = %{draft: draft("codex")}

      codex =
        doc(~H"""
        <.links_card draft={@draft} />
        """)

      assert Floki.find(codex, ~s(a.su-lk[href="/settings/adapters/native"])) == []
    end
  end

  describe "ink blocks" do
    test "summary: status pill, model line, and Unknown cost without rates" do
      assigns = %{
        draft:
          draft("native", %{
            "provider" => "anthropic",
            "model" => "claude-x",
            "context_window" => "200000"
          })
      }

      html =
        doc(~H"""
        <.ink_summary draft={@draft} status={{:warn, "Needs a key"}} secret_keys={[]} />
        """)

      assert [pill] = Floki.find(html, ".su-stt")
      assert "is-warn" in classes(pill)
      assert text(pill) == "Needs a key"
      assert text(html) =~ "claude-x"

      rows =
        html
        |> Floki.find(".su-ikv dt")
        |> Enum.map(&text/1)
        |> Enum.zip(Enum.map(Floki.find(html, ".su-ikv dd"), &text/1))
        |> Map.new()

      assert rows["Provider"] == "Anthropic"
      assert rows["Key"] == "ANTHROPIC_API_KEY missing"
      assert rows["Context"] == "200k · summarise 170k"
      assert rows["Cost"] == "Unknown"
      assert rows["Slots"] == "3 at once"
    end

    test "summary: a window the save refuses shows no summarise point" do
      for {typed, shown} <- [{"40000", "40k"}, {"", "—"}] do
        assigns = %{
          draft:
            draft("native", %{
              "provider" => "anthropic",
              "model" => "claude-x",
              "context_window" => typed
            })
        }

        html =
          doc(~H"""
          <.ink_summary draft={@draft} status={{:warn, "Needs setup"}} secret_keys={[]} />
          """)

        [context] =
          html
          |> Floki.find(".su-ikv dt")
          |> Enum.zip(Floki.find(html, ".su-ikv dd"))
          |> Enum.filter(fn {dt, _dd} -> text(dt) == "Context" end)
          |> Enum.map(&elem(&1, 1))

        assert text(context) == "#{shown} · fix the window"
        refute text(html) =~ "summarise"
      end
    end

    test "summary: Claude Code's cost is reported by the CLI; a backup is listed" do
      draft =
        draft("claude_code")
        |> Map.put("backup", %{"adapter" => "codex", "model" => "gpt-5.4-mini"})

      assigns = %{draft: draft}

      html =
        doc(~H"""
        <.ink_summary draft={@draft} />
        """)

      assert text(html) =~ "CLI default model"
      assert text(html) =~ "Reported by the CLI"
      assert text(html) =~ "Codex · gpt-5.4-mini"
    end

    test "summary and cards: an env key counts, except on Native" do
      codex = Map.put(draft("codex"), "env", %{"OPENAI_API_KEY" => "k"})
      assigns = %{codex: codex}

      html =
        doc(~H"""
        <.ink_summary draft={@codex} secret_keys={[]} />
        """)

      assert text(html) =~ "OPENAI_API_KEY"
      refute text(html) =~ "OPENAI_API_KEY missing"
      refute text(cards(codex)) =~ "missing"

      native =
        draft("native", %{"provider" => "anthropic"})
        |> Map.put("env", %{"ANTHROPIC_API_KEY" => "k"})

      assigns = %{native: native}

      html =
        doc(~H"""
        <.ink_summary draft={@native} secret_keys={[]} />
        """)

      assert text(html) =~ "ANTHROPIC_API_KEY missing"
    end

    test "diff: one line per change, or Everything is saved." do
      assigns = %{changes: [%{label: "Model", from: "a", to: "b"}]}

      html =
        doc(~H"""
        <.ink_diff changes={@changes} notes={["Its next run starts on Codex."]} />
        """)

      assert [li] = Floki.find(html, ".su-diff li")
      assert words(li) == "Model a → b"
      assert words(Floki.find(html, ".su-diff h4")) == "Unsaved changes 1"
      assert text(html) =~ "Its next run starts on Codex."

      assigns = %{}

      clean =
        doc(~H"""
        <.ink_diff changes={[]} />
        """)

      assert text(clean) == "Everything is saved."
      assert Floki.find(clean, "li") == []
    end

    test "readiness: items with their state and anchor, and Test adapter" do
      items = [
        %{status: :ok, label: "Selected adapter", detail: "Codex"},
        %{
          status: :attention,
          label: "Codex model",
          detail: "Type a model.",
          target_id: "agent-codex-model",
          target_label: "Choose model"
        },
        %{status: :blocked, label: "CLI command", detail: "codex not found."}
      ]

      assigns = %{items: items}

      html =
        doc(~H"""
        <.ink_ready items={@items} />
        """)

      assert Enum.map(Floki.find(html, ".su-ready li"), &classes/1) == [
               ["is-ok"],
               ["is-warn"],
               ["is-err"]
             ]

      assert [link] = Floki.find(html, ~s(.su-ready a[href="#agent-codex-model"]))
      assert text(link) == "Choose model"
      assert [_] = Floki.find(html, ~s(button[phx-click="test_adapter"]))
    end
  end
end
