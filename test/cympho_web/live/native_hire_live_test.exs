defmodule CymphoWeb.NativeHireLiveTest do
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest
  import CymphoWeb.R3PageHelpers

  alias Cympho.Agents.Agent
  alias Cympho.Repo
  alias Cympho.RuntimeProfiles
  alias Cympho.Secrets

  @panel "[data-adapter-panel=native]"
  @gate ~s([data-testid="new-agent-hire-gate"])
  @key_gate "Add ANTHROPIC_API_KEY before hiring. Without it this agent cannot run, even though the role defaults look complete."
  @config_gate "Native agent requires a model and provider endpoint in its runtime profile."
  @https_gate "Native agent requires an HTTPS endpoint."
  @host_gate "Native agent sends company API keys only to known provider hosts; save this endpoint as OPENAI_BASE_URL in Settings > Secrets first."
  @llmotions "https://cli.llmotions.com/v1/chat/completions"
  @page_scope ~s{.cy-r3 :is([data-page="hire"],[data-page="agent"])}
  @task_scope ~s{.cy-r3 [data-page="task"]}

  defp put_secret(company, key, attrs \\ %{}) do
    {:ok, secret} =
      Secrets.create_secret(
        Map.merge(%{company_id: company.id, scope: "company", key: key, value: "sk"}, attrs)
      )

    secret
  end

  defp pick(view, harness), do: render_click(view, "pick_harness", %{"harness" => harness})

  defp profile(view, id),
    do: render_hook(view, "select_runtime_profile", %{"profile_id" => id})

  defp validate(view, params), do: render_change(view, "validate", %{"agent" => params})

  defp compatible(view, endpoint, model) do
    profile(view, "native-compatible-custom")

    validate(view, %{
      "adapter" => "native",
      "runtime_profile_id" => "native-compatible-custom",
      "native" => %{"endpoint" => endpoint, "model" => model}
    })
  end

  defp selected(doc, select), do: Floki.attribute(doc, "#{select} option[selected]", "value")

  defp attr(doc, selector, name), do: Floki.attribute(doc, selector, name)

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
    test "the Native panel is hidden and disabled before any event", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert [panel] = Floki.find(doc, @panel)
      assert attr(panel, @panel, "hidden") != []
      assert attr(panel, @panel, "class") == []

      controls = Floki.find(panel, "input, select, textarea, button")
      assert controls != []
      assert Enum.all?(controls, &(Floki.attribute(&1, "disabled") != []))
    end

    test "a Native profile in the URL shows the panel, the summary and the key gate", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=native-claude-sonnet")
      doc = main_doc(view)

      assert attr(doc, @panel, "hidden") == []
      assert selected(doc, "#native-runtime-profile") == ["native-claude-sonnet"]
      assert Floki.find(doc, ~s(.ink [data-testid="native-summary"])) != []
      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
    end
  end

  describe "harness cards" do
    test "four cards with their meta lines; picking Native and Codex sets the profile", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      cards = texts(doc, "button[data-harness]")
      assert length(cards) == 4

      for {title, meta} <- [
            {"Claude Code", "187 MB per running agent"},
            {"Codex", "467 MB per running agent"},
            {"Antigravity", "CLI not measured yet"},
            {"Native agent", "About 2 MB per running agent (estimate)"}
          ] do
        assert Enum.any?(cards, &(&1 =~ title and &1 =~ meta)), "no card #{title} / #{meta}"
      end

      doc = view |> pick("native") |> main_doc()
      assert attr(doc, @panel, "hidden") == []
      assert selected(doc, "#native-runtime-profile") == ["native-claude-sonnet"]

      doc = view |> pick("codex") |> main_doc()
      assert selected(doc, "#new-agent-runtime-profile-select") == ["custom"]
    end

    test "Antigravity replaces a typed Process draft and saves agy", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "GOOGLE_API_KEY")
      put_secret(company, "GEMINI_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      validate(view, %{
        "name" => "Agy",
        "role" => "engineer",
        "parent_id" => "",
        "adapter" => "process",
        "runtime_profile_id" => "custom",
        "process_preset" => "codex",
        "model" => "gpt-typed-model",
        "process_args" => "--typed-arg"
      })

      doc = view |> pick("antigravity") |> main_doc()

      assert selected(doc, ~s(select[name="agent[adapter]"])) == ["process"]

      assert attr(
               doc,
               ~s(input[name="agent[runtime_command]"]#new-agent-process-command),
               "value"
             ) == ["agy"]

      assert selected(doc, "#new-agent-process-provider") == ["google"]
      assert selected(doc, "#new-agent-process-model") == ["auto"]

      assert Floki.find(doc, ~s([name="agent[process_args]"]))
             |> Enum.all?(&(Floki.attribute(&1, "value") in [[], [""]]))

      submit(view, %{"name" => "Agy", "role" => "engineer", "parent_id" => ""})

      agent = agent_named(company, "Agy")
      assert agent.config["command"] == "agy"
      assert agent.config["process_preset"] == "antigravity"
      assert agent.config["provider"] == "google"
      refute agent.config["model"] == "gpt-typed-model"
      refute "--typed-arg" in List.wrap(agent.config["args"])
    end

    test "Claude Code from the cz wrapper profile saves the custom profile", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=claude-cz")

      pick(view, "claude_code")
      submit(view, %{"name" => "Plain Claude", "role" => "engineer", "parent_id" => ""})

      agent = agent_named(company, "Plain Claude")
      assert agent.runtime_config["profile_id"] == "custom"
    end

    test "Claude Code after the DashScope profile drops the profile's env", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      profile(view, "claude-qwen-dashscope")
      pick(view, "claude_code")
      submit(view, %{"name" => "No Qwen", "role" => "engineer", "parent_id" => ""})

      env = agent_named(company, "No Qwen").runtime_config["env"] || %{}
      refute Map.has_key?(env, "ANTHROPIC_BASE_URL")
      refute Map.has_key?(env, "ANTHROPIC_MODEL")
    end

    test "Claude Code after DashScope via the adapter dropdown drops the profile's env", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      profile(view, "claude-qwen-dashscope")

      text =
        RuntimeProfiles.runtime_config("claude-qwen-dashscope")["env"]
        |> Enum.sort()
        |> Enum.map_join("\n", fn {k, v} -> "#{k}=#{v}" end)

      validate(view, %{
        "adapter" => "native",
        "runtime_profile_id" => "claude-qwen-dashscope",
        "env_text" => text
      })

      pick(view, "claude_code")
      submit(view, %{"name" => "No Qwen Dropdown", "role" => "engineer", "parent_id" => ""})

      env = agent_named(company, "No Qwen Dropdown").runtime_config["env"] || %{}
      refute Map.has_key?(env, "ANTHROPIC_BASE_URL")
      refute Map.has_key?(env, "ANTHROPIC_MODEL")
    end

    test "Claude Code keeps env text the owner edited after a profile", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      profile(view, "claude-qwen-dashscope")

      validate(view, %{
        "adapter" => "claude_code",
        "runtime_profile_id" => "claude-qwen-dashscope",
        "env_text" => "ANTHROPIC_MODEL=typed-model"
      })

      pick(view, "claude_code")
      submit(view, %{"name" => "Typed Env", "role" => "engineer", "parent_id" => ""})

      env = agent_named(company, "Typed Env").runtime_config["env"]
      assert env["ANTHROPIC_MODEL"] == "typed-model"
    end

    test "Claude Code after Antigravity needs the Anthropic key", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")

      pick(view, "antigravity")
      doc = view |> pick("claude_code") |> main_doc()

      assert Floki.find(doc, ~s([data-testid="new-agent-add-key"])) != []
      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
    end

    test "Claude Code after Antigravity and a Claude profile needs the Anthropic key", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")

      pick(view, "antigravity")
      profile(view, "claude-cz")
      doc = view |> pick("claude_code") |> main_doc()

      assert Floki.find(doc, ~s([data-testid="new-agent-add-key"])) != []
      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
    end

    test "the adapter select and the process presets are unchanged", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      adapters = texts(doc, ~s(select[name="agent[adapter]"] option))

      for label <- [
            "Claude Code",
            "Codex",
            "Cursor",
            "HTTP",
            "OpenAI Chat",
            "OpenClaw",
            "Process",
            "Agrenting",
            "Native agent"
          ] do
        assert label in adapters, "adapter #{label} missing from #{inspect(adapters)}"
      end

      presets = attr(doc, "#new-agent-process-preset option", "value")

      for {_label, value} <- Cympho.Adapters.RuntimeOptions.process_preset_options() do
        assert value in presets
      end

      assert Floki.find(doc, "#new-agent-process-preset option[disabled]") == []
    end
  end

  describe "profile event and panel" do
    test "select_runtime_profile switches the Native profile", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      doc = view |> profile("native-claude-opus") |> main_doc()
      assert selected(doc, "#native-runtime-profile") == ["native-claude-opus"]
    end

    test "a typed endpoint and model are cleared when another profile is selected", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      doc = view |> compatible(@llmotions, "my-model") |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][endpoint]"]), "value") == [@llmotions]
      assert attr(doc, ~s(input[name="agent[native][model]"]), "value") == ["my-model"]

      profile(view, "native-claude-sonnet")
      # The draft itself drops them, not only the re-selected profile.
      draft = :sys.get_state(view.pid).socket.assigns.agent_params["native"] || %{}
      refute Map.has_key?(draft, "endpoint") or Map.has_key?(draft, "model")

      doc = view |> profile("native-compatible-custom") |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][endpoint]"]), "value") in [[], [""]]
      assert attr(doc, ~s(input[name="agent[native][model]"]), "value") in [[], [""]]
    end

    test "panel controls, links, key row, Off note and slider max", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      enabled =
        doc
        |> Floki.find(~s([name="agent[runtime_profile_id]"]))
        |> Enum.reject(&(Floki.attribute(&1, "disabled") != []))

      assert length(enabled) == 1

      [mcp] =
        doc
        |> Floki.find("#{@panel} .nat-tile")
        |> Enum.filter(&(Floki.text(&1) =~ "MCP servers"))

      assert Floki.text(mcp) =~ "Coming soon"
      assert [box] = Floki.find(mcp, "input[type=checkbox]")
      assert Floki.attribute(box, "name") == []
      assert Floki.attribute(box, "disabled") != []
      assert Floki.attribute(box, "data-keep-disabled") != []

      links =
        doc
        |> Floki.find("#{@panel} .nat-links a")
        |> Map.new(&{&1 |> Floki.text() |> String.trim(), Floki.attribute(&1, "href")})

      assert links == %{
               "Instructions" => ["#hr-guide-t"],
               "Skills" => ["/skills"],
               "Budget" => ["/budgets"],
               "Approval rules" => ["/settings/policies"],
               "API keys" => ["/settings/secrets"],
               "Native agent defaults" => ["/settings/adapters/native"]
             }

      assert text(doc, @panel) =~ "Add ANTHROPIC_API_KEY in Settings > Secrets"

      doc =
        view
        |> profile("native-claude-opus")
        |> then(fn _ ->
          validate(view, %{
            "adapter" => "native",
            "runtime_profile_id" => "native-claude-opus",
            "native" => %{"thinking" => "off"}
          })
        end)
        |> main_doc()

      assert attr(doc, ~s(#{@panel} input[name="agent[native][thinking]"][checked]), "value") ==
               ["off"]

      assert text(doc, @panel) =~
               "This model cannot turn thinking off; Off uses its lowest setting."

      doc = view |> profile("native-openai-responses") |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][summarize_at]"]), "max") == ["400000"]

      put_secret(company, "ANTHROPIC_API_KEY")
      doc = view |> profile("native-claude-sonnet") |> main_doc()
      assert text(doc, @panel) =~ "ANTHROPIC_API_KEY in Secrets"
      refute text(doc, @panel) =~ "Add ANTHROPIC_API_KEY in Settings"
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

  describe "summary, Reset and the hook" do
    test "the gate and the summary show together without a key", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."

      assert text(doc, ~s([data-testid="native-summary"])) =~
               "Estimates from a loop benchmark with a 200k-token conversation; Native agents are not measured yet."
    end

    test "Reset to Recommended restores helpers and tools and keeps the profile", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      profile(view, "native-claude-opus")

      validate(view, %{
        "adapter" => "native",
        "runtime_profile_id" => "native-claude-opus",
        "native" => %{"helpers" => "1", "tools" => ["", "files"]}
      })

      doc = main_doc(view)
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["1"]
      assert text(doc, ~s([data-testid="native-summary"] button)) == "Reset to Recommended"

      doc = view |> render_click("reset_native_options", %{}) |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["3"]

      assert attr(doc, ~s(input[name="agent[native][tools][]"][type=checkbox][checked]), "value") ==
               ["files", "commands", "web"]

      assert selected(doc, "#native-runtime-profile") == ["native-claude-opus"]
    end

    test "a profile change keeps a picked Low cost preset through the save", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      validate(view, %{
        "adapter" => "native",
        "runtime_profile_id" => "native-claude-sonnet",
        "native" => %{"preset" => "low_cost"}
      })

      profile(view, "native-claude-opus")
      submit(view, %{"name" => "Cheap", "role" => "engineer", "parent_id" => ""})

      native = agent_named(company, "Cheap").config["native"]
      assert native["preset"] == "low_cost"
      assert {native["summarize_at"], native["helpers"], native["max_steps"]} == {100_000, 1, 120}
    end

    test "Reset to Low cost keeps a typed endpoint and model", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      profile(view, "native-compatible-custom")

      # Select Low cost first, then change helpers in a second edit with the same preset.
      validate(view, %{
        "adapter" => "native",
        "runtime_profile_id" => "native-compatible-custom",
        "native" => %{"endpoint" => @llmotions, "model" => "my-model", "preset" => "low_cost"}
      })

      validate(view, %{
        "adapter" => "native",
        "runtime_profile_id" => "native-compatible-custom",
        "native" => %{
          "endpoint" => @llmotions,
          "model" => "my-model",
          "preset" => "low_cost",
          "helpers" => "4"
        }
      })

      doc = main_doc(view)
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["4"]
      assert text(doc, ~s([data-testid="native-summary"] button)) == "Reset to Low cost"

      doc = view |> render_click("reset_native_options", %{}) |> main_doc()
      assert attr(doc, ~s(input[name="agent[native][endpoint]"]), "value") == [@llmotions]
      assert attr(doc, ~s(input[name="agent[native][model]"]), "value") == ["my-model"]
      assert attr(doc, ~s(input[name="agent[native][helpers]"]), "value") == ["1"]
    end

    test "the cards and the Reset buttons carry data-runtime-preset; the hook keeps its rules",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert Floki.find(doc, "button[data-harness]:not([data-runtime-preset])") == []

      resets =
        doc
        |> Floki.find("button")
        |> Enum.filter(&(&1 |> Floki.text() |> String.trim() |> String.starts_with?("Reset to")))

      assert resets != []
      assert Enum.all?(resets, &(Floki.attribute(&1, "data-runtime-preset") != []))

      js = File.read!("assets/js/app.js")
      assert js =~ "control.hasAttribute('data-keep-disabled')"
      assert js =~ "if (target.type === 'hidden') return;"
      assert js =~ "control.checked = control.value === value;"
      assert js =~ "this.pendingPanelFields.delete('native:agent[native][endpoint]');"
    end
  end

  describe "structure and gates" do
    test "Native keeps the page structure and the adapter option", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert texts(doc, "#new-agent-form .fp-main .card-h .h2") == [
               "Who",
               "Defaults",
               "How it runs",
               "Instructions"
             ]

      assert_r3_page(doc, page: "hire", h1: "Hire", kind: :deep, parent: "Team", primaries: 1)

      assert [option] = Floki.find(doc, ~s(select[name="agent[adapter]"] option[value=native]))
      assert option |> Floki.text() |> String.trim() == "Native agent"
    end

    test "only a company secret clears the key gate", %{conn: conn, current_company: company} do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()
      assert text(doc, @gate) == @key_gate

      doc =
        view
        |> validate(%{
          "adapter" => "native",
          "runtime_profile_id" => "native-claude-sonnet",
          "env_text" => "ANTHROPIC_API_KEY=sk-env"
        })
        |> main_doc()

      assert text(doc, @gate) == @key_gate

      {:ok, other} =
        Cympho.Agents.create_agent(%{
          company_id: company.id,
          name: "Other",
          role: "engineer",
          adapter: "claude_code"
        })

      put_secret(company, "ANTHROPIC_API_KEY", %{scope: "agent", scope_id: other.id})

      doc =
        view
        |> validate(%{"adapter" => "native", "runtime_profile_id" => "native-claude-sonnet"})
        |> main_doc()

      assert text(doc, @gate) == @key_gate

      put_secret(company, "ANTHROPIC_API_KEY")

      doc =
        view
        |> validate(%{"adapter" => "native", "runtime_profile_id" => "native-claude-sonnet"})
        |> main_doc()

      assert Floki.find(doc, @gate) == []
    end

    test "the compatible profile gates on endpoint and model", %{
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
        "agent" => %{
          "name" => "Gated",
          "role" => "engineer",
          "parent_id" => "",
          "adapter" => "native",
          "runtime_profile_id" => "native-compatible-custom",
          "native" => %{"endpoint" => "", "model" => ""}
        }
      })

      assert agent_named(company, "Gated") == nil

      doc = view |> compatible("http://x", "my-model") |> main_doc()
      assert text(doc, @gate) == @https_gate

      doc = view |> compatible("https://evil.example/v1", "my-model") |> main_doc()
      assert text(doc, @gate) == @host_gate

      doc = view |> compatible(@llmotions, "my-model") |> main_doc()
      assert Floki.find(doc, @gate) == []
      assert text(doc, @panel) =~ "LLMOTIONS_API_KEY in Secrets"
    end
  end

  describe "save" do
    test "Native saves its options", %{conn: conn, current_company: company} do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      render_click(view, "pick_harness", %{"harness" => "native"})

      params = %{
        "name" => "Nat",
        "role" => "engineer",
        "parent_id" => "",
        "adapter" => "native",
        "runtime_profile_id" => "native-claude-sonnet",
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
      }

      view |> form("#new-agent-form", %{"agent" => params}) |> render_submit()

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
        "native" => %{"endpoint" => @llmotions, "model" => "my-model"}
      })

      agent = Repo.get_by!(Agent, company_id: company.id, name: "Compat")
      assert agent.config["endpoint"] == @llmotions
      assert agent.config["model"] == "my-model"
    end
  end
end
