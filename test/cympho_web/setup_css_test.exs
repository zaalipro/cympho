defmodule CymphoWeb.SetupCssTest do
  @moduledoc """
  The Agent Setup page CSS (`r3-pages/setup.css`, spec 02 §2.5, R41): scoped to
  the Setup and Hire pages, tokens only, every local custom property defaulted,
  and the class contract the Setup components rely on.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]

  @setup_css "assets/css/r3-pages/setup.css"
  @scope ~s{.cy-r3 :is([data-page="agent"],[data-page="hire"])}
  @locals ~w(--i --n --p --w --k)

  @contract ~w(su-hz su-hcard su-flag su-gly su-hn su-hd su-hm su-more su-mcard su-cls su-cfg-h su-bz
               su-bz-h su-adv su-blk su-blk-t su-rw su-rw-l su-rw-c su-hint su-seg su-pick su-chips su-chip
               su-av su-sw su-stp su-sld su-marks su-tf su-vm su-kv su-kv-r su-tok su-tk su-tiles su-tile su-pz
               su-quiet su-ro su-kc su-fx su-rate su-lks su-lk su-am su-ikv su-mem su-big su-bars su-diff
               su-ready su-stt su-rd su-tile-r su-tick is-ok is-warn is-err is-on is-miss)

  # Same pattern as r3_css_contract_test.exs (the mockups' check.py COLOUR).
  @colour ~r/#[0-9a-fA-F]{3,8}\b|\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color-mix)\(|(?<![-\w])(?:white|black|red|green|blue|gray|grey|orange|silver)(?![-\w])/

  defp css, do: @setup_css |> File.read!() |> String.replace(~r{/\*.*?\*/}s, "")

  # Splits a selector list on the commas outside parentheses.
  defp selectors(text) do
    {parts, current, _depth} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], "", 0}, fn
        "(", {parts, cur, d} -> {parts, cur <> "(", d + 1}
        ")", {parts, cur, d} -> {parts, cur <> ")", d - 1}
        ",", {parts, cur, 0} -> {[cur | parts], "", 0}
        c, {parts, cur, d} -> {parts, cur <> c, d}
      end)

    [current | parts] |> Enum.reverse() |> Enum.map(&String.trim/1)
  end

  test "app.css imports setup.css right after native.css" do
    assert File.read!("assets/css/app.css") =~
             ~s|@import "r3-pages/native.css";\n@import "r3-pages/setup.css";|
  end

  test "every selector starts with the Setup/Hire page scope" do
    rules =
      ~r/([^{}]+)\{/
      |> Regex.scan(css(), capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&String.starts_with?(&1, "@"))

    assert length(rules) > 100

    for rule <- rules, selector <- selectors(rule) do
      assert String.starts_with?(selector, @scope), "unscoped selector #{selector}"
    end
  end

  test "no colour literal" do
    assert @colour |> Regex.scan(css()) |> List.flatten() |> Enum.uniq() == []
  end

  test "every local custom property is used and has a default in setup.css" do
    declared = ~r/(--[\w-]+)\s*:/ |> Regex.scan(css(), capture: :all_but_first) |> List.flatten()

    for name <- @locals do
      assert name in declared, "#{name} has no default"
      assert css() =~ "var(#{name})", "#{name} is never read"
    end

    assert Enum.uniq(declared) -- @locals == [],
           "setup.css declares tokens; it must only use them"

    # each default sits on the element that reads it (spec 2.5)
    for own <- [
          ".su-seg{--i:0;--n:",
          ".su-sld{--p:0;--w:0;",
          ".su-marks{--p:0;",
          ".su-bars li{--w:0;",
          ".su-bz{--k:0;"
        ] do
      assert css() =~ own, "no default at #{own}"
    end
  end

  test "every var() without a fallback names a declared token or a local default" do
    declared =
      ["assets/css/app.css", "assets/css/themes.css", "assets/css/r3.css", @setup_css]
      |> Enum.flat_map(fn path ->
        Regex.scan(~r/(--[\w-]+)\s*:/, File.read!(path), capture: :all_but_first)
      end)
      |> List.flatten()
      |> MapSet.new()

    undefined =
      ~r/var\(\s*(--[\w-]+)\s*\)/
      |> Regex.scan(css(), capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(declared, &1))

    assert undefined == []
  end

  test "the 2.5 class contract is styled" do
    for class <- @contract do
      assert css() =~ ~r/\.#{class}(?![\w-])/, "no rule for .#{class}"
    end
  end

  test "the phone foot sticks above the tab bar" do
    [phone] =
      Regex.run(~r/@media \(max-width:640px\)\{(.*?)\n\}/s, css(), capture: :all_but_first)

    assert phone =~ ".fpair:has(.su-bz)>.ink .ink-f{left:8px;right:8px;bottom:calc(84px"

    [stacked] =
      Regex.run(~r/@media \(max-width:1180px\)\{(.*?)\n\}/s, css(), capture: :all_but_first)

    assert stacked =~ ".fpair:has(.su-bz)>.ink .ink-f{position:fixed;"
  end

  test "one state pattern: a hidden input followed by its label" do
    refute css() =~ ":has(>input", "use input:checked+label, not label:has(>input)"
    refute css() =~ ~r/\.su-(chip|tile)\.is-on/, "chips and tiles take their state from the input"
    refute css() =~ "label.su-pz"
  end

  test "focus rings come last, so pressed and checked shadows cannot hide them" do
    rules = String.split(css(), "\n")
    ring = Enum.find_index(rules, &(&1 =~ "input:focus-visible+label"))
    assert ring, "no focus rule for the radio and checkbox labels"

    last_state =
      rules
      |> Enum.with_index()
      |> Enum.filter(fn {r, _} ->
        r =~ ~r/input:checked\+|\[aria-pressed="true"\]|button\.is-on/
      end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.max()

    assert ring > last_state

    for sel <- [".su-hcard", ".su-mcard", ".su-marks button", ".su-lk"] do
      assert Enum.at(rules, ring) =~ sel, "#{sel} has no focus ring"
    end

    assert Enum.at(rules, ring) =~ ":focus-visible{box-shadow:0 0 0 2px var(--focus-gap)"
  end

  test "the slider hatches the zone past the cap from --w, and shows its ticks" do
    refute css() =~ ".su-sld.is-warn",
           "the range max is the cap (R9): never hatch reachable values"

    assert css() =~
             ~r/\.su-sld::before\{[^}]*width:calc\(var\(--w\) \* 100%\);[^}]*repeating-linear-gradient/

    assert css() =~
             ~r/\.su-sld input\[type=range\]\{[^}]*width:calc\(\(1 - var\(--w\)\) \* 100%\)/

    assert css() =~ ".su-sld datalist{grid-column:1;display:flex;justify-content:space-between}"
  end

  test "the flag stays on one line; the picked No manager avatar stays unfilled" do
    assert css() =~ ~r/\.su-flag\{[^}]*white-space:nowrap/

    assert css() =~
             "input:checked+.su-chip .su-av.is-miss{background:none;box-shadow:inset 0 0 0 1px var(--count-ink)}"
  end

  test "selection markers: a tick on checked tiles, a dot on the pressed harness card" do
    assert css() =~ "input:checked+.su-tile .su-tick{background:var(--ink-hi)"

    assert css() =~
             ~s|.su-hcard[aria-pressed="true"] .su-rd{box-shadow:inset 0 0 0 5.5px var(--ink-hi)}|

    assert css() =~ ~r/input:disabled\+\.su-tile\{[^}]*dashed/
  end

  test "a Same as button wraps its long label inside the row" do
    assert css() =~
             "button.su-chip{max-width:100%;padding-top:7px;padding-bottom:7px;white-space:normal;overflow-wrap:anywhere;text-align:left}"
  end

  test "the marks spread across the fill bar" do
    assert css() =~ ~r/\.su-marks\{[^}]*justify-content:space-between/
    refute css() =~ ~r/\.su-marks\{[^}]*flex-wrap:wrap/
  end

  test "cards keep no transform after the entrance (fixed popovers stay unoffset)" do
    assert css() =~ ~r/\.su-bz\{[^}]*animation:stagger-in [^;}]* backwards/
  end

  test "no rule repeats what r3.css already does" do
    refute css() =~ ".su-more[hidden]"
    refute css() =~ ".pd:disabled"
    refute css() =~ ".ink-f .kh"
    refute css() =~ ".pw .nub"
  end

  test "the sprite has every icon the Setup cards use" do
    sprite =
      render_component(&CymphoWeb.Components.R3.r3_sprite/1, %{})

    for id <-
          ~w(i-minus i-ok i-info i-bolt i-orbit i-spark i-layers i-tool i-gauge i-coin i-key i-env i-id i-doc
             i-star i-file i-globe i-plug i-cursor i-hub i-chat i-cmd i-send i-store i-lock i-play i-sliders
             i-refresh i-flask i-ext i-grid i-chev-down i-arrow-right i-chev-updown) do
      assert sprite =~ ~s(<symbol id="#{id}"), "missing symbol #{id}"
    end

    ids = Regex.scan(~r/<symbol id="([^"]+)"/, sprite, capture: :all_but_first)
    assert ids == Enum.uniq(ids), "duplicate symbol ids"
  end
end
