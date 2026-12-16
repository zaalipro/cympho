defmodule CymphoWeb.NativeHireLiveTest do
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest
  import CymphoWeb.R3PageHelpers

  alias Cympho.Agents.Agent
  alias Cympho.Repo
  alias Cympho.Secrets

  @gate ~s([data-testid="new-agent-hire-gate"])
  @key_gate "Add ANTHROPIC_API_KEY before hiring. Without it this agent cannot run, even though the role defaults look complete."
  @config_gate "Type a model for the Native agent."
  @endpoint_gate "Type the endpoint for the Native agent."
  @window_gate "Context window: Type the window in tokens."
  @https_gate "Native agent requires an HTTPS endpoint."
  @host_gate "Native agent sends company API keys only to known provider hosts; save this endpoint as OPENAI_BASE_URL in Settings > Secrets first."
  @llmotions "https://cli.llmotions.com/v1/chat/completions"
  @page_scope ~s{.cy-r3 :is([data-page="hire"],[data-page="agent"])}
  @task_scope ~s{.cy-r3 [data-page="task"]}
  @model_card "#agent-model"

  defp put_secret(company, key, attrs \\ %{}) do
    {:ok, secret} =
      Secrets.create_secret(
        Map.merge(%{company_id: company.id, scope: "company", key: key, value: "sk"}, attrs)
      )

    secret
  end

  defp pick(view, harness), do: render_click(view, "pick_harness", %{"harness" => harness})

  defp validate(view, params), do: render_change(view, "validate", %{"agent" => params})

  defp compatible(view, endpoint, model) do
    validate(view, %{
      "h" => %{"provider" => "openai_compatible", "endpoint" => endpoint, "model" => model}
    })
  end

  defp attr(doc, selector, name), do: Floki.attribute(doc, selector, name)

  defp pressed(doc),
    do: attr(doc, ~s(#agent-runtime-profile [aria-pressed="true"]), "data-harness")

  # API key chips as {value, label, checked?}.
  defp key_chips(doc) do
    doc
    |> Floki.find(~s(input[type=radio][name="agent[h][api_key_secret]"]))
    |> Enum.map(fn input ->
      [id] = Floki.attribute(input, "id")

      {hd(Floki.attribute(input, "value")), text(doc, ~s(label[for="#{id}"])),
       Floki.attribute(input, "checked") != []}
    end)
  end

  defp submit(view, params) do
    view |> form("#new-agent-form", %{"agent" => params}) |> render_submit()
  end

  defp agent_named(company, name), do: Repo.get_by(Agent, company_id: company.id, name: name)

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

  describe "first render" do
    test "no Native card renders before Native is picked", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert pressed(doc) == ["claude_code"]
      assert Floki.find(doc, "#agent-native-model") == []
      assert Floki.find(doc, ~s([name^="agent[native]"])) == []
      refute render(view) =~ ~s(phx-hook="AdapterConfigFields")
    end

    test "a Native profile in the URL shows its cards, the memory and the key gate", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=native-claude-sonnet")
      doc = main_doc(view)

      assert pressed(doc) == ["native"]
      assert attr(doc, "#agent-native-model", "value") == ["claude-sonnet-5-5"]
      assert attr(doc, "#agent-native-context-window", "value") == ["1000000"]
      assert text(doc, ".ink .su-mem") =~ "≈8 MB"
      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
    end
  end

  describe "harness cards" do
    test "four cards and More with their MB lines; picking Native and Codex shows their cards",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      cards =
        doc
        |> Floki.find("#agent-runtime-profile .su-hz > button")
        |> Enum.map(&{text(&1, ".su-hn"), text(&1, ".su-hm b"), text(&1, ".su-hm span")})

      assert cards == [
               {"Claude Code", "187 MB", "per running agent (measured)"},
               {"Codex", "467 MB", "per running agent (measured)"},
               {"Antigravity", "125–300 MB", "per running agent (reported)"},
               {"Native agent", "≈2 MB", "per running agent (estimate)"},
               {"More harnesses", "6", "more ways to run"}
             ]

      doc = view |> pick("native") |> main_doc()
      assert pressed(doc) == ["native"]
      assert Floki.find(doc, "#agent-native-model") != []

      doc = view |> pick("codex") |> main_doc()
      assert pressed(doc) == ["codex"]
      assert Floki.find(doc, "#agent-codex-model") != []
      assert Floki.find(doc, "#agent-native-model") == []
    end

    test "Antigravity leaves a typed Custom command draft behind and saves agy", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "process")

      validate(view, %{
        "h" => %{"template" => "codex", "model" => "gpt-typed-model", "command" => "codex"}
      })

      render_hook(view, "tok_add", %{"field" => "args", "value" => "--typed-arg"})

      doc = view |> pick("antigravity") |> main_doc()

      assert attr(doc, ~s(input[name="agent[harness]"]), "value") == ["antigravity"]
      assert attr(doc, "#agent-antigravity-command", "value") == ["agy"]
      assert attr(doc, ~s(input[name="agent[h][args][]"]), "value") == []
      assert text(doc, @model_card) =~ "agy picks its own model"

      submit(view, %{"name" => "Agy", "role" => "engineer"})

      agent = agent_named(company, "Agy")
      assert agent.adapter == :process
      assert agent.config["command"] == "agy"
      assert agent.config["process_preset"] == "antigravity"
      assert agent.config["provider"] == "google"
      refute agent.config["model"] == "gpt-typed-model"
      refute "--typed-arg" in List.wrap(agent.config["args"])
    end

    test "the cz deep link prefills the wrapper and saves no profile id", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=claude-cz")
      doc = main_doc(view)

      assert pressed(doc) == ["claude_code"]
      assert attr(doc, "#agent-claude-code-command", "value") == ["cz"]
      # A wrapper sources its own credentials: no key gate.
      assert Floki.find(doc, @gate) == []

      submit(view, %{"name" => "Plain Claude", "role" => "engineer"})

      agent = agent_named(company, "Plain Claude")
      assert agent.config["command"] == "cz"
      refute Map.has_key?(agent.runtime_config, "profile_id")
    end

    test "Claude Code after Antigravity needs the Anthropic key", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")

      pick(view, "antigravity")
      doc = view |> pick("claude_code") |> main_doc()

      assert Floki.find(doc, ~s([data-testid="new-agent-add-key"])) != []
      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
    end

    test "Claude Code after a cz deep link and Antigravity keeps cz and needs no key", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=claude-cz")

      pick(view, "antigravity")
      doc = view |> pick("claude_code") |> main_doc()

      assert attr(doc, "#agent-claude-code-command", "value") == ["cz"]
      assert Floki.find(doc, @gate) == []
    end

    test "every harness is a card, and the Custom command templates are all offered", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> render_click("toggle_more_harnesses", %{}) |> main_doc()

      titles = texts(doc, "#agent-runtime-profile .su-hn")

      for title <- [
            "Claude Code",
            "Codex",
            "Antigravity",
            "Native agent",
            "Grok Build",
            "OpenClaw",
            "OpenAI Chat",
            "Custom command",
            "HTTP",
            "Agrenting"
          ] do
        assert title in titles, "harness #{title} missing from #{inspect(titles)}"
      end

      doc = view |> pick("process") |> main_doc()
      templates = attr(doc, "#agent-process-template input[type=radio]", "value")

      assert templates ==
               ~w(custom codex claude_code cursor openclaw kimi_code cline gemini aider opencode)

      assert Floki.find(doc, "#agent-process-template input[disabled]") == []
      assert Floki.find(doc, "#new-agent-form select") == []
    end
  end

  describe "Native cards" do
    test "controls, key row, Off note and slider max", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      [mcp] =
        doc
        |> Floki.find("#agent-native-tools .su-tile")
        |> Enum.filter(&(Floki.text(&1) =~ "MCP servers"))

      assert Floki.text(mcp) =~ "Coming soon"
      [mcp_for] = Floki.attribute(mcp, "for")
      assert attr(doc, "##{mcp_for}", "disabled") != []

      # The API key row (spec 03 R7): Default names the missing key, and no link leaves the page.
      assert {"", "ANTHROPIC_API_KEY (missing)", true} in key_chips(doc)
      assert Floki.find(doc, ~s(#{@model_card} a[href^="/settings/secrets"])) == []

      doc =
        view
        |> validate(%{
          "h" => %{"model" => "claude-opus-5-5", "context_window" => "400000"},
          "native" => %{"thinking" => "off"}
        })
        |> main_doc()

      assert attr(doc, ~s(input[name="agent[native][thinking]"][checked]), "value") == ["off"]

      assert text(doc, @model_card) =~
               "This model cannot turn thinking off; Off uses its lowest setting."

      assert attr(doc, ~s(input[name="agent[native][summarize_at]"]), "max") == ["400000"]

      put_secret(company, "ANTHROPIC_API_KEY")
      doc = view |> validate(%{"h" => %{"model" => "claude-sonnet-5-5"}}) |> main_doc()
      assert {"", "ANTHROPIC_API_KEY (default)", true} in key_chips(doc)
      refute text(doc, @model_card) =~ "(missing)"
    end

    test "an OpenAI-compatible provider gets the thinking seg and keeps the level (R27, R29)", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      doc = view |> compatible(@llmotions, "my-model") |> main_doc()

      refute text(doc, @model_card) =~ "This provider controls thinking."

      assert texts(doc, "#agent-native-thinking label") ==
               ["Provider default", "Low", "Medium", "High"]

      assert attr(doc, ~s(input[name="agent[native][thinking]"][checked]), "value") == ["medium"]
    end

    test "a new Native draft starts at a 256k window (spec 03 R2)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert attr(doc, "#agent-native-context-window", "value") == ["256000"]
      assert text(doc, ".su-marks button.is-on") == "256k"
      assert text(doc, ".ink .su-ikv") =~ "256k · summarise 170k"
    end

    test "native.css stays scoped to the Native pages" do
      css =
        "assets/css/r3-pages/native.css"
        |> File.read!()
        |> String.replace(~r{/\*.*?\*/}s, "")

      refute css =~ "data-adapter-panel"

      prelude = Regex.scan(~r/([^{}]+)\{/, css, capture: :all_but_first)
      rules = prelude |> List.flatten() |> Enum.map(&String.trim/1)
      rules = Enum.reject(rules, &String.starts_with?(&1, "@"))
      assert rules != []

      for rule <- rules, selector <- selectors(rule) do
        assert String.starts_with?(selector, [@page_scope, @task_scope]),
               "unscoped selector #{selector}"
      end
    end
  end

  describe "ink, Reset and presets" do
    test "the gate and the memory show together without a key", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      doc =
        view
        |> validate(%{"h" => %{"model" => "claude-sonnet-5-5", "context_window" => "200000"}})
        |> main_doc()

      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."

      assert text(doc, ".ink .su-mem") =~
               "With 3 helpers this agent may use about 8 MB (estimate)."
    end

    test "Reset to Recommended restores helpers and tools", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      validate(view, %{"native" => %{"helpers" => "1", "tools" => ["", "files"]}})

      doc = main_doc(view)
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["1"]

      assert text(doc, ~s(#agent-model button[phx-click="reset_native_options"])) ==
               "Reset to Recommended"

      doc = view |> render_click("reset_native_options", %{}) |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["3"]

      assert attr(doc, ~s(input[name="agent[native][tools][]"][type=checkbox][checked]), "value") ==
               ["files", "commands", "web"]

      assert pressed(doc) == ["native"]
    end

    test "a harness switch keeps a picked Low cost preset through the save", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      validate(view, %{
        "h" => %{"model" => "claude-sonnet-5-5", "context_window" => "200000"},
        "native" => %{"preset" => "low_cost"}
      })

      pick(view, "codex")
      pick(view, "native")
      submit(view, %{"name" => "Cheap", "role" => "engineer"})

      native = agent_named(company, "Cheap").config["native"]
      assert native["preset"] == "low_cost"
      assert {native["summarize_at"], native["helpers"], native["max_steps"]} == {100_000, 1, 120}
    end

    test "Reset to Low cost keeps a typed endpoint and model", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      compatible(view, @llmotions, "my-model")

      # Select Low cost first, then change helpers in a second edit with the same preset.
      validate(view, %{"native" => %{"preset" => "low_cost"}})
      validate(view, %{"native" => %{"preset" => "low_cost", "helpers" => "4"}})

      doc = main_doc(view)
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["4"]

      assert text(doc, ~s(#agent-model button[phx-click="reset_native_options"])) ==
               "Reset to Low cost"

      doc = view |> render_click("reset_native_options", %{}) |> main_doc()
      assert attr(doc, "#agent-native-endpoint", "value") == [@llmotions]
      assert attr(doc, "#agent-native-model", "value") == ["my-model"]
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["1"]
    end

    test "no card or button carries data-runtime-preset", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert Floki.find(doc, "[data-runtime-preset]") == []
      assert Floki.find(doc, "[data-adapter-panel]") == []
    end
  end

  describe "structure and gates" do
    test "Native keeps the page structure", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert texts(doc, "#new-agent-form .fp-main .card-h .h2") == [
               "Who",
               "Defaults",
               "Instructions"
             ]

      cards =
        doc
        |> texts("#new-agent-form .fp-main .su-bz-h h3")
        |> Enum.map(&String.replace(&1, ~r/\s*Adv$/, ""))

      assert cards == [
               "Model and effort",
               "Context and memory",
               "Tools",
               "Run limits",
               "Backup runtime",
               "Billing"
             ]

      assert_r3_page(doc, page: "hire", h1: "Hire", kind: :deep, parent: "Team", primaries: 1)
    end

    test "a blank Native model gates on the config, then only a company secret clears the key gate",
         %{conn: conn, current_company: company} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()
      assert text(doc, @gate) == @config_gate
      assert attr(doc, ~s([data-testid="new-agent-hire-button"]), "title") == [@config_gate]
      assert text(doc, ~s([data-testid="new-agent-hire-button"] .sr)) =~ @config_gate

      html =
        render_submit(view, "save", %{
          "agent" => %{"name" => "Blank", "role" => "engineer", "parent_id" => ""}
        })

      assert html =~ @config_gate
      refute html =~ ~r/runtime profile/i

      # A cleared context window holds Hire too (HarnessSetup.errors/1), before the key.
      doc =
        view
        |> validate(%{"h" => %{"model" => "claude-sonnet-5-5", "context_window" => ""}})
        |> main_doc()

      assert text(doc, @gate) == @window_gate
      assert Floki.find(doc, ~s([data-testid="new-agent-hire-button"][disabled])) != []

      doc = view |> validate(%{"h" => %{"context_window" => "1000"}}) |> main_doc()

      assert text(doc, @gate) ==
               "Context window: At least 50,000 tokens: Summarise at starts there."

      doc = view |> validate(%{"h" => %{"context_window" => "200000"}}) |> main_doc()
      assert text(doc, @gate) == @key_gate

      doc = view |> validate(%{"env_text" => "ANTHROPIC_API_KEY=sk-env"}) |> main_doc()
      assert text(doc, @gate) == @key_gate

      {:ok, other} =
        Cympho.Agents.create_agent(%{
          company_id: company.id,
          name: "Other",
          role: "engineer",
          adapter: "claude_code"
        })

      put_secret(company, "ANTHROPIC_API_KEY", %{scope: "agent", scope_id: other.id})

      doc = view |> validate(%{"env_text" => ""}) |> main_doc()
      assert text(doc, @gate) == @key_gate

      put_secret(company, "ANTHROPIC_API_KEY")

      doc = view |> validate(%{"env_text" => ""}) |> main_doc()
      assert Floki.find(doc, @gate) == []
    end

    test "the compatible provider gates on endpoint and model", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      doc = view |> compatible("", "") |> main_doc()
      assert text(doc, @gate) == @config_gate
      assert Floki.find(doc, ~s([data-testid="new-agent-hire-button"][disabled])) != []

      render_submit(view, "save", %{
        "agent" => %{"name" => "Gated", "role" => "engineer", "parent_id" => ""}
      })

      assert agent_named(company, "Gated") == nil

      doc = view |> compatible("", "my-model") |> main_doc()
      assert text(doc, @gate) == @endpoint_gate

      doc = view |> compatible("http://x", "my-model") |> main_doc()
      assert text(doc, @gate) == @https_gate

      doc = view |> compatible("https://evil.example/v1", "my-model") |> main_doc()
      assert text(doc, @gate) == @host_gate

      # With the key in Secrets, a cleared context window is what still holds Hire.
      doc =
        view
        |> validate(%{
          "h" => %{
            "provider" => "openai_compatible",
            "endpoint" => @llmotions,
            "model" => "my-model",
            "context_window" => ""
          }
        })
        |> main_doc()

      assert text(doc, @gate) == @window_gate

      doc = view |> validate(%{"h" => %{"context_window" => "128000"}}) |> main_doc()
      assert Floki.find(doc, @gate) == []
      assert {"", "LLMOTIONS_API_KEY (default)", true} in key_chips(doc)
    end
  end

  describe "save" do
    test "Native saves its options", %{conn: conn, current_company: company} do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      submit(view, %{
        "name" => "Nat",
        "role" => "engineer",
        "parent_id" => "",
        "h" => %{"model" => "claude-sonnet-5-5", "context_window" => "200000"},
        "native" => %{
          "preset" => "low_cost",
          "tools" => ["", "files"],
          "resume" => "true",
          "todos" => "false",
          "helpers" => "1",
          "max_steps" => "120",
          "summarize_at" => "100000",
          "notebook" => "off",
          "thinking" => "low"
        }
      })

      agent = Repo.get_by!(Agent, company_id: company.id, name: "Nat")
      assert agent.adapter == :native

      assert agent.config["native"] == %{
               "preset" => "low_cost",
               "thinking" => "low",
               "tools" => ["files"],
               "summarize_at" => 100_000,
               "notebook" => "off",
               "resume" => true,
               "todos" => false,
               "helpers" => 1,
               "max_steps" => 120
             }
    end

    test "a compatible save stores the endpoint and model", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      compatible(view, @llmotions, "my-model")

      submit(view, %{
        "name" => "Compat",
        "role" => "engineer",
        "parent_id" => "",
        "h" => %{"context_window" => "128000"}
      })

      agent = Repo.get_by!(Agent, company_id: company.id, name: "Compat")
      assert agent.config["provider"] == "openai_compatible"
      assert agent.config["endpoint"] == @llmotions
      assert agent.config["model"] == "my-model"
      assert agent.config["context_window"] == 128_000
    end
  end
end
