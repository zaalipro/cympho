defmodule CymphoWeb.HireHowItRunsLiveTest do
  @moduledoc """
  Hire's "How it runs" on the Direction A components (spec 02, T8): the
  harness switcher and cards, the deep-link prefill, what a hire stores
  (3.2) and the readiness gate.
  """
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest
  import CymphoWeb.R3PageHelpers

  alias Cympho.Agents.Agent
  alias Cympho.Agents.HarnessSetup
  alias Cympho.BoardApprovals.BoardApproval
  alias Cympho.Repo
  alias Cympho.Secrets

  @gate ~s([data-testid="new-agent-hire-gate"])
  @hire ~s([data-testid="new-agent-hire-button"])
  @add_key ~s([data-testid="new-agent-add-key"])

  defp put_secret(company, key, value \\ "sk") do
    {:ok, secret} =
      Secrets.create_secret(%{company_id: company.id, scope: "company", key: key, value: value})

    secret
  end

  defp pick(view, harness), do: render_click(view, "pick_harness", %{"harness" => harness})
  defp validate(view, params), do: render_change(view, "validate", %{"agent" => params})

  defp submit(view, params),
    do: view |> form("#new-agent-form", %{"agent" => params}) |> render_submit()

  defp agent_named(company, name), do: Repo.get_by(Agent, company_id: company.id, name: name)
  defp attr(doc, selector, name), do: Floki.attribute(doc, selector, name)

  defp return_to(href), do: URI.decode_query(URI.parse(href).query)["return_to"]

  defp ink_rows(doc) do
    dts = texts(doc, ".ink .su-ikv dt")
    dds = texts(doc, ".ink .su-ikv dd")
    Map.new(Enum.zip(dts, dds))
  end

  defp pressed(doc),
    do: attr(doc, ~s(#agent-runtime-profile [aria-pressed="true"]), "data-harness")

  @key_value "sk-test-round2-VALUE"
  @llmotions "https://cli.llmotions.com/v1/chat/completions"
  @new_key_fields ~s([name^="agent[new_api_key]"])
  @same_as ~s(button[phx-click="use_connection"])

  # One form change that types the key, as the browser posts it (spec 03 R10).
  defp paste(view, name, value) do
    render_change(view, "validate", %{
      "agent" => %{
        "h" => %{"api_key_secret" => name},
        "new_api_key" => %{"name" => name, "value" => value}
      },
      "_target" => ["agent", "new_api_key", "value"]
    })
  end

  # Types another name over the pending one, then the key (the chip still posts the old name).
  defp rename_and_paste(view, pending, name) do
    render_change(view, "validate", %{
      "agent" => %{
        "h" => %{"api_key_secret" => pending},
        "new_api_key" => %{"name" => name, "value" => @key_value}
      },
      "_target" => ["agent", "new_api_key", "value"]
    })
  end

  defp agent!(company, name, adapter, config) do
    {:ok, agent} =
      Cympho.Agents.create_agent(%{
        company_id: company.id,
        name: name,
        role: "engineer",
        adapter: adapter,
        config: config
      })

    agent
  end

  # Another agent's Native setup on the LLMotions gateway (spec 03 E).
  defp llmotions_agent!(company, name \\ "CEO") do
    agent!(company, name, "native", %{
      "provider" => "openai_compatible",
      "endpoint" => @llmotions,
      "model" => "muse-ember-1.1",
      "context_window" => 400_000,
      "api_key_secret" => "LLMOTIONS_API_KEY"
    })
  end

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

  defp company_secrets(company, key),
    do: company.id |> Secrets.list_secrets() |> Enum.filter(&(&1.key == key))

  describe "switcher and cards" do
    test "the switcher, only the selected harness's cards, no select and typed models", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert attr(doc, "#agent-runtime-profile .su-hz > button", "data-harness") ==
               ~w(claude_code codex antigravity native more)

      assert attr(doc, "#agent-runtime-profile .su-hz > button", "type") |> Enum.uniq() == [
               "button"
             ]

      assert pressed(doc) == ["claude_code"]
      assert Floki.find(doc, "#agent-claude-code-model") != []
      assert Floki.find(doc, ~s([name^="agent[native]"])) == []

      for harness <- Enum.map(HarnessSetup.catalog(), & &1.id) do
        doc = view |> pick(harness) |> main_doc()

        assert Floki.find(doc, "#new-agent-form select") == [], "a <select> on #{harness}"
        assert attr(doc, ~s(input[name="agent[harness]"]), "value") == [harness]

        for model <- Floki.find(doc, ~s(input[name="agent[h][model]"])) do
          assert Floki.attribute(model, "type") == ["text"]
          assert Floki.attribute(model, "list") == []
        end

        # Only Native has a context window (R8).
        window? = Floki.find(doc, "#agent-native-context-window") != []
        assert window? == (harness == "native")

        html = render(view)
        refute html =~ ~r/runtime profile/i, "profile wording on #{harness}"
        refute html =~ "data-runtime-preset"
      end
    end

    test "More harnesses opens the other six, and a More pick keeps the row open", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> render_click("toggle_more_harnesses", %{}) |> main_doc()

      assert attr(doc, ~s(button[data-harness="more"]), "aria-expanded") == ["true"]

      assert attr(doc, "#agent-runtime-profile-more button", "data-harness") ==
               ~w(cursor openclaw openai_chat process http agrenting)

      render_click(view, "toggle_more_harnesses", %{})
      doc = view |> pick("http") |> main_doc()
      assert pressed(doc) == ["more", "http"]
      assert attr(doc, ~s(button[data-harness="more"]), "aria-expanded") == ["true"]
      assert text(doc, ~s(button[data-harness="more"] .su-hn)) == "HTTP"
    end

    test "switching A to B to A brings A's typed values back (R5)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-typed"}})

      pick(view, "claude_code")
      doc = view |> pick("codex") |> main_doc()

      assert attr(doc, "#agent-codex-model", "value") == ["gpt-typed"]
    end

    test "tokens and name/value rows edit the selected harness", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "process")

      render_hook(view, "tok_add", %{"field" => "args", "value" => " --json "})

      doc =
        view |> render_hook("tok_add", %{"field" => "args", "value" => "--quiet"}) |> main_doc()

      assert attr(doc, ~s(input[name="agent[h][args][]"]), "value") == ["--json", "--quiet"]

      doc = view |> render_click("tok_remove", %{"field" => "args", "index" => "0"}) |> main_doc()
      assert attr(doc, ~s(input[name="agent[h][args][]"]), "value") == ["--quiet"]

      # A field the harness does not hold is ignored.
      render_click(view, "kv_add", %{"field" => "headers"})

      assert get_in(:sys.get_state(view.pid).socket.assigns.draft, ["h", "process", "headers"]) ==
               nil

      pick(view, "http")
      doc = view |> render_click("kv_add", %{"field" => "headers"}) |> main_doc()
      assert Floki.find(doc, ~s(input[name="agent[h][headers][0][key]"])) != []

      doc =
        view |> render_click("kv_remove", %{"field" => "headers", "index" => "0"}) |> main_doc()

      assert Floki.find(doc, ~s(input[name="agent[h][headers][0][key]"])) == []
    end

    test "Who uses role and reports-to chips, and the primary follows the role", %{
      conn: conn,
      current_company: company
    } do
      {:ok, _boss} =
        Cympho.Agents.create_agent(%{
          company_id: company.id,
          name: "Jun",
          role: "cto",
          adapter: "claude_code"
        })

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert attr(doc, ~s(#new-agent-role input[type=radio][checked]), "value") == ["engineer"]
      assert text(doc, "#new-agent-parent-id") =~ "No manager"
      assert text(doc, "#new-agent-parent-id") =~ "Jun"
      assert attr(doc, ~s(#new-agent-parent-id input[checked]), "value") == [""]

      doc = view |> validate(%{"role" => "cto"}) |> main_doc()
      assert text(doc, @hire) =~ "Hire CTO"
    end

    test "Simple keeps the defaults and points at Advanced; the page has one primary", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert Floki.find(doc, "#agent-run-limits.ui-advanced-only") != []
      assert Floki.find(doc, "#agent-backup.ui-advanced-only") != []
      assert Floki.find(doc, "#agent-billing") != []
      assert text(doc, ".su-bz.ui-simple-only") =~ "The rest lives in Advanced"
      assert text(doc, ".su-bz.ui-simple-only") =~ "Instructions"

      # Hire has no Environment, Permissions, Identity or links card (2.1).
      for id <- ~w(agent-env-vars agent-permissions agent-identity agent-links) do
        assert Floki.find(doc, "##{id}") == []
      end

      # The LiveView renders inside the layout's #main-content (R42).
      assert length(Floki.find(doc, ".next .ink .pw")) == 1
      assert text(doc, "#new-agent-form .ink") =~ "After you hire"
    end
  end

  describe "deep links" do
    test "process-codex selects Custom command with the Codex template (R26)", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=process-codex")
      doc = main_doc(view)

      assert pressed(doc) == ["more", "process"]
      assert attr(doc, ~s(#agent-process-template input[checked]), "value") == ["codex"]
      assert attr(doc, "#agent-process-command", "value") == ["codex"]
      assert attr(doc, "#agent-process-model", "value") == ["gpt-5.4-mini"]

      # The add-key return path keeps the link while its harness is selected.
      [href] = attr(doc, @add_key, "href")
      assert return_to(href) =~ "runtime_profile_id=process-codex"

      pick(view, "native")

      [href] =
        view
        |> validate(%{"h" => %{"model" => "claude-sonnet-5-5", "context_window" => "200000"}})
        |> main_doc()
        |> attr(@add_key, "href")

      refute return_to(href) =~ "runtime_profile_id"

      pick(view, "process")
      put_secret(company, "OPENAI_API_KEY")
      submit(view, %{"name" => "Proc", "role" => "engineer"})

      agent = agent_named(company, "Proc")
      assert agent.adapter == :process
      assert agent.config["process_preset"] == "codex"
      assert agent.config["command"] == "codex"
      assert agent.config["model"] == "gpt-5.4-mini"
      refute Map.has_key?(agent.config, "pricing")
      refute Map.has_key?(agent.runtime_config, "profile_id")
      refute Map.has_key?(agent.config, "runtime_profile_id")
      assert agent.max_concurrent_jobs == 3
    end

    test "an unknown or custom profile id gives the default draft", %{conn: conn} do
      for id <- ["nope", "custom", ""] do
        {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=#{id}")
        assert pressed(main_doc(view)) == ["claude_code"]
      end
    end

    test "a company with OpenAI Chat secrets starts on OpenAI Chat with them", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "OPENAI_CHAT_ENDPOINT", "https://cli.llmotions.com/v1")
      put_secret(company, "OPENAI_CHAT_MODEL", "gemma-4-31b")
      put_secret(company, "LLMOTIONS_API_KEY")

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert pressed(doc) == ["more", "openai_chat"]
      assert attr(doc, "#agent-openai-chat-endpoint", "value") == ["https://cli.llmotions.com/v1"]
      assert attr(doc, "#agent-openai-chat-model", "value") == ["gemma-4-31b"]
      assert Floki.find(doc, @gate) == []
    end
  end

  describe "hire" do
    test "stores 3.2's keys and the slider's jobs (R27)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "OPENAI_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")

      submit(view, %{
        "name" => "Codex Hire",
        "role" => "engineer",
        "h" => %{"model" => "gpt-5.4-mini"},
        "max_concurrent_jobs" => "5",
        "env_text" => "FOO=bar"
      })

      agent = agent_named(company, "Codex Hire")
      assert agent.adapter == :codex
      assert agent.config == %{"model" => "gpt-5.4-mini"}
      assert agent.runtime_config == %{"env" => %{"FOO" => "bar"}}
      assert agent.max_concurrent_jobs == 5
    end

    test "Billing rates and a backup runtime go to runtime_config (3.2, 3.5)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "OPENAI_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini"}})

      validate(view, %{
        "pricing" => %{"input_usd_per_mtok" => "1", "output_usd_per_mtok" => "2"},
        "backup" => %{"on" => "true"}
      })

      validate(view, %{"backup" => %{"adapter" => "claude_code", "model" => "claude-sonnet-5-5"}})
      submit(view, %{"name" => "Billed", "role" => "engineer"})

      agent = agent_named(company, "Billed")
      refute Map.has_key?(agent.config, "pricing")

      assert agent.runtime_config["pricing"]["gpt-5.4-mini"] == %{
               "input_usd_per_mtok" => "1",
               "output_usd_per_mtok" => "2"
             }

      assert %{"adapter" => "claude_code", "model" => "claude-sonnet-5-5"} =
               agent.runtime_config["backup"]
    end

    test "Claude Code's model goes to the env, never config.model", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      submit(view, %{
        "name" => "Claude Hire",
        "role" => "engineer",
        "h" => %{"model" => "claude-sonnet-5-5"}
      })

      agent = agent_named(company, "Claude Hire")
      assert agent.adapter == :claude_code
      refute Map.has_key?(agent.config, "model")
      assert agent.runtime_config["env"] == %{"ANTHROPIC_MODEL" => "claude-sonnet-5-5"}
      assert agent.max_concurrent_jobs == 3
    end

    test "a format fault refuses the hire and marks the field", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")

      html =
        submit(view, %{
          "name" => "Env Clash",
          "role" => "engineer",
          "env_text" => "ANTHROPIC_MODEL=x"
        })

      assert html =~ "Fix the marked fields, then click Hire again."

      assert text(main_doc(html), "#new-agent-env-text-err") =~
               "ANTHROPIC_MODEL comes from the Model card"

      assert agent_named(company, "Env Clash") == nil
    end

    test "a Native hire with a typed model shows an Unknown cost and saves the model", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      doc =
        view
        |> validate(%{"h" => %{"model" => "claude-sonnet-5-5", "context_window" => "200000"}})
        |> main_doc()

      assert ink_rows(doc)["Cost"] == "Unknown"
      assert text(doc, ".ink .su-mem") =~ "≈8 MB"
      assert Floki.find(doc, @gate) == []

      submit(view, %{"name" => "Typed Native", "role" => "engineer"})

      agent = agent_named(company, "Typed Native")
      assert agent.adapter == :native
      assert agent.config["provider"] == "anthropic"
      assert agent.config["model"] == "claude-sonnet-5-5"
      assert agent.config["context_window"] == 200_000
      refute Map.has_key?(agent.config, "pricing")
      refute Map.has_key?(agent.runtime_config, "pricing")
    end

    test "a Native context window outside 50,000-2,000,000 holds the hire (R10)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")

      for window <- ["", "1000", "3000000"] do
        html =
          submit(view, %{
            "name" => "Bad Window",
            "role" => "engineer",
            "h" => %{"model" => "claude-sonnet-5-5", "context_window" => window}
          })

        # The readiness gate holds Hire with the field's own message.
        doc = main_doc(html)
        assert text(doc, @gate) =~ "Context window: "
        assert Floki.find(doc, @hire <> "[disabled]") != []
        assert text(doc, "#agent-native-context-window-m") != ""
      end

      assert agent_named(company, "Bad Window") == nil
    end

    test "Agrenting is hired from the marketplace (R28)", %{conn: conn, current_company: company} do
      put_secret(company, "AGRENTING_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("agrenting") |> main_doc()

      assert attr(doc, @hire, "disabled") != []
      assert text(doc, @gate) == "Hire Agrenting agents from the marketplace."
      assert attr(doc, ~s(#agent-model a[href="/agents/remote"]), "href") != []

      render_submit(view, "save", %{"agent" => %{"name" => "Remote", "role" => "engineer"}})
      assert agent_named(company, "Remote") == nil
    end

    test "the key gate keeps its note, add-key link and disabled Hire (R29)", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert text(doc, @gate) =~ "Add ANTHROPIC_API_KEY before hiring."
      assert attr(doc, @hire, "disabled") != []
      [href] = attr(doc, @add_key, "href")
      assert href =~ "/settings/secrets?"
      assert URI.decode_www_form(href) =~ "key=ANTHROPIC_API_KEY"
      assert text(doc, ".ink .su-stt") == "Needs a key"

      html =
        render_submit(view, "save", %{"agent" => %{"name" => "Keyless", "role" => "engineer"}})

      assert html =~
               "Add ANTHROPIC_API_KEY before hiring — this agent cannot run without a provider key."

      assert agent_named(company, "Keyless") == nil

      put_secret(company, "ANTHROPIC_API_KEY")
      doc = view |> validate(%{"name" => "Keyed"}) |> main_doc()
      assert Floki.find(doc, @gate) == []
      assert attr(doc, @hire, "disabled") == []
    end

    test "a Hire sent before a harness switch's reply is refused", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "OPENAI_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")

      html =
        render_submit(view, "save", %{
          "agent" => %{"name" => "Stale", "role" => "engineer", "form_rev" => "0"}
        })

      assert html =~ "The form changed while you clicked Hire."
      assert agent_named(company, "Stale") == nil
    end
  end

  describe "API key under the model (spec 03 R9-R13, R17)" do
    test "a pasted key turns readiness ready and is saved as a company secret with the hire", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      validate(view, %{"h" => %{"model" => "claude-sonnet-5-5"}})
      doc = view |> validate(%{"h" => %{"api_key_secret" => "+new"}}) |> main_doc()

      assert attr(doc, ~s(input[name="agent[new_api_key][name]"]), "value") == [
               "ANTHROPIC_API_KEY"
             ]

      assert attr(doc, ~s(input[name="agent[new_api_key][value]"]), "value") == [""]
      assert text(doc, "#agent-model") =~ "when you click Hire"

      # No key typed yet: the gate asks for it here, with no link to Secrets (R12).
      no_key = "Paste the key, or pick a saved one."
      assert text(doc, @gate) == no_key
      assert Floki.find(doc, @add_key) == []
      assert Floki.find(doc, ~s(.ink a[href^="/settings/secrets"])) == []

      html = submit(view, %{"name" => "Unkeyed", "role" => "engineer"})
      assert text(main_doc(html), ".flash-line") =~ no_key
      assert agent_named(company, "Unkeyed") == nil

      html = paste(view, "ANTHROPIC_API_KEY", "  #{@key_value}  ")
      refute html =~ @key_value
      doc = main_doc(html)

      assert text(doc, "#agent-model") =~ "ANTHROPIC_API_KEY · key ready"
      assert attr(doc, ~s(input[name="agent[new_api_key][value]"]), "value") == [""]
      assert Floki.find(doc, @gate) == []
      assert attr(doc, @hire, "disabled") == []
      assert ink_rows(doc)["Key"] == "ANTHROPIC_API_KEY"

      # A later change posts the key field blank and keeps the sealed copy.
      html =
        validate(view, %{"name" => "Keyed", "h" => %{"api_key_secret" => "ANTHROPIC_API_KEY"}})

      refute html =~ @key_value
      assert Floki.find(main_doc(html), @gate) == []

      submit(view, %{"name" => "Keyed Native", "role" => "engineer"})

      agent = agent_named(company, "Keyed Native")
      assert agent.adapter == :native
      assert agent.config["api_key_secret"] == "ANTHROPIC_API_KEY"
      refute inspect({agent.config, agent.runtime_config}) =~ @key_value

      assert [secret] = company_secrets(company, "ANTHROPIC_API_KEY")
      assert secret.scope == "company"
      assert secret.description == "API key for Keyed Native, added from Hire"
      assert Secrets.get_secret_value(secret.id) == {:ok, @key_value}
    end

    test "a name any secret holds is refused: no secret, no agent (R12, A1)", %{
      conn: conn,
      current_company: company
    } do
      other = agent!(company, "Other", "codex", %{})

      {:ok, _} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "agent",
          scope_id: other.id,
          key: "TEAM_API_KEY",
          value: "sk-other"
        })

      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini", "api_key_secret" => "+new"}})

      html =
        render_change(view, "validate", %{
          "agent" => %{
            "h" => %{"api_key_secret" => "OPENAI_API_KEY"},
            "new_api_key" => %{"name" => "team_api_key", "value" => @key_value}
          },
          "_target" => ["agent", "new_api_key", "name"]
        })

      taken = "TEAM_API_KEY already exists. Pick it above, or choose another name."
      assert text(main_doc(html), "#agent-model") =~ taken
      refute html =~ @key_value

      html = submit(view, %{"name" => "Taken", "role" => "engineer"})

      assert text(main_doc(html), ".flash-line") =~ taken
      refute html =~ @key_value
      assert agent_named(company, "Taken") == nil
      assert [%{scope: "agent"}] = company_secrets(company, "TEAM_API_KEY")
    end

    test "a picked name gates Hire until Secrets holds it: no env row, no wrapper pass (R15)", %{
      conn: conn,
      current_company: company
    } do
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=claude-cz")
      assert Floki.find(main_doc(view), @gate) == []

      doc =
        view
        |> validate(%{
          "h" => %{"api_key_secret" => "TEAM_API_KEY"},
          "env_text" => "TEAM_API_KEY=x"
        })
        |> main_doc()

      assert text(doc, @gate) =~ "Add TEAM_API_KEY before hiring."
      assert {"TEAM_API_KEY", "TEAM_API_KEY (missing)", true} in key_chips(doc)

      put_secret(company, "TEAM_API_KEY")
      doc = view |> validate(%{"h" => %{"api_key_secret" => "TEAM_API_KEY"}}) |> main_doc()
      assert Floki.find(doc, @gate) == []
    end

    test "a harness switch drops a pending key; a Hire sent before its fields drew is refused",
         %{conn: conn, current_company: company} do
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini", "api_key_secret" => "+new"}})
      paste(view, "OPENAI_API_KEY", @key_value)

      # Mount drew rev 0, the pick rev 1, and the new key's fields rev 2.
      html =
        render_submit(view, "save", %{
          "agent" => %{"name" => "Early", "role" => "engineer", "form_rev" => "1"}
        })

      assert html =~ "The form changed while you clicked Hire."
      assert agent_named(company, "Early") == nil

      # Picking the selected harness again is no switch: the key stays.
      assert view |> pick("codex") |> main_doc() |> text("#agent-model") =~
               "OPENAI_API_KEY · key ready"

      doc = view |> pick("claude_code") |> main_doc()
      assert Floki.find(doc, @new_key_fields) == []
      assert :sys.get_state(view.pid).socket.assigns.new_key == nil

      # Back on Codex the dropped name is gone too: Default is picked.
      doc = view |> pick("codex") |> main_doc()
      assert Floki.find(doc, @new_key_fields) == []
      assert [{"", _default, true}, {"+new", "+ New key", false}] = key_chips(doc)
      assert company_secrets(company, "OPENAI_API_KEY") == []
    end

    test "a taken or badly formed pending name never counts as present (R12)", %{
      conn: conn,
      current_company: company
    } do
      other = agent!(company, "Other", "codex", %{})

      {:ok, _} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "agent",
          scope_id: other.id,
          key: "TEAM_API_KEY",
          value: "sk-other"
        })

      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      validate(view, %{"h" => %{"model" => "claude-sonnet-5-5", "api_key_secret" => "+new"}})

      # A key typed under a name another secret holds (A1).
      doc =
        view
        |> rename_and_paste("ANTHROPIC_API_KEY", "TEAM_API_KEY")
        |> main_doc()

      assert text(doc, "#agent-model") =~ "TEAM_API_KEY · key ready"
      assert text(doc, @gate) =~ "TEAM_API_KEY already exists."
      assert attr(doc, @hire, "disabled") != []
      assert ink_rows(doc)["Key"] == "TEAM_API_KEY missing"

      # A badly formed name, on a harness whose readiness has no field check of its own.
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini", "api_key_secret" => "+new"}})
      doc = view |> rename_and_paste("OPENAI_API_KEY", "bad-name") |> main_doc()

      assert text(doc, "#agent-model") =~ "BAD-NAME · key ready"
      assert text(doc, @gate) == "Use letters, digits and _ — e.g. LLMOTIONS_API_KEY_2."
      assert attr(doc, @hire, "disabled") != []
      assert ink_rows(doc)["Key"] == "BAD-NAME missing"
    end

    test "a taken name leaves its saved chip pickable; picking it closes the fields", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "TEAM_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini", "api_key_secret" => "+new"}})

      doc =
        view
        |> render_change("validate", %{
          "agent" => %{
            "h" => %{"api_key_secret" => "OPENAI_API_KEY"},
            "new_api_key" => %{"name" => "team_api_key", "value" => ""}
          },
          "_target" => ["agent", "new_api_key", "name"]
        })
        |> main_doc()

      assert text(doc, "#agent-model") =~ "TEAM_API_KEY already exists."
      refute text(doc, "#agent-model") =~ "when you click Hire"
      # The gate matches the field: the existing secret does not open Hire.
      assert text(doc, @gate) =~ "TEAM_API_KEY already exists."
      assert attr(doc, @hire, "disabled") != []
      assert Floki.find(doc, "[data-testid=new-agent-add-key]") == []
      assert {"TEAM_API_KEY", "TEAM_API_KEY", false} in key_chips(doc)
      assert {"+new", "+ New key", true} in key_chips(doc)

      doc =
        view
        |> render_change("validate", %{
          "agent" => %{
            "h" => %{"api_key_secret" => "TEAM_API_KEY"},
            "new_api_key" => %{"name" => "TEAM_API_KEY", "value" => ""}
          },
          "_target" => ["agent", "h", "api_key_secret"]
        })
        |> main_doc()

      assert Floki.find(doc, @new_key_fields) == []
      assert :sys.get_state(view.pid).socket.assigns.new_key == nil
      assert {"TEAM_API_KEY", "TEAM_API_KEY", true} in key_chips(doc)
      assert Floki.find(doc, @gate) == []
      assert attr(doc, @hire, "disabled") == []
    end

    test "a key Secrets cannot store shows under the field and holds the gate (R12)", %{
      conn: conn,
      current_company: company
    } do
      # Well formed and free, but longer than a secret key may be (255).
      long = String.duplicate("K", 256)
      refused = "Could not save the key. Nothing was changed."

      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")
      validate(view, %{"h" => %{"model" => "gpt-5.4-mini", "api_key_secret" => "+new"}})

      assert view |> rename_and_paste("OPENAI_API_KEY", long) |> main_doc() |> Floki.find(@gate) ==
               []

      doc = view |> submit(%{"name" => "Long Key", "role" => "engineer"}) |> main_doc()

      assert text(doc, ".flash-line") =~ refused
      assert text(doc, "#agent-new-api-key-name-m") == refused
      assert text(doc, @gate) == refused
      assert attr(doc, @hire, "disabled") != []
      assert agent_named(company, "Long Key") == nil
      assert company_secrets(company, long) == []
    end

    test "the key row offers secret names only, never env rows (D8)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "TEAM_API_KEY")
      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")

      doc =
        view
        |> validate(%{"env_text" => "FOO_API_KEY=x\nOPENAI_API_KEY=y"})
        |> main_doc()

      values = Enum.map(key_chips(doc), &elem(&1, 0))
      assert "TEAM_API_KEY" in values
      refute "FOO_API_KEY" in values
      # Default still finds an env row, as the run does.
      assert {"", "OPENAI_API_KEY (default)", true} in key_chips(doc)
    end

    test "a hire the board must approve still saves the pasted key (R11)", %{
      conn: conn,
      current_company: company
    } do
      company
      |> Ecto.Changeset.change(governance_config: %{"required_approvals" => ["agent_hire"]})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "native")
      validate(view, %{"h" => %{"model" => "claude-sonnet-5-5", "api_key_secret" => "+new"}})
      paste(view, "ANTHROPIC_API_KEY", @key_value)

      html = submit(view, %{"name" => "Voted Native", "role" => "engineer"})
      refute html =~ @key_value
      doc = main_doc(html)

      assert agent_named(company, "Voted Native") == nil
      approval = Repo.get_by!(BoardApproval, company_id: company.id)
      refute inspect(approval.proposal_data) =~ @key_value

      assert [secret] = company_secrets(company, "ANTHROPIC_API_KEY")
      assert secret.description == "API key for Voted Native, added from Hire"

      # The key is no longer pending; its name is now a saved choice.
      assert :sys.get_state(view.pid).socket.assigns.new_key == nil
      assert Floki.find(doc, @new_key_fields) == []
      assert {"ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY", true} in key_chips(doc)
    end
  end

  describe "Same as (spec 03 R22-R26)" do
    test "picking Native fills the company's connection, pressed, and Hire saves it", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      llmotions_agent!(company)

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert attr(doc, "#agent-native-endpoint", "value") == [@llmotions]
      assert attr(doc, "#agent-native-model", "value") == ["muse-ember-1.1"]
      # A copied window beats the 256k default (D17).
      assert attr(doc, "#agent-native-context-window", "value") == ["400000"]

      assert attr(doc, @same_as, "aria-pressed") == ["true"]

      assert text(doc, @same_as) ==
               "CEO · cli.llmotions.com · muse-ember-1.1 · LLMOTIONS_API_KEY"

      assert Floki.find(doc, @gate) == []

      submit(view, %{"name" => "Filled", "role" => "engineer"})

      agent = agent_named(company, "Filled")
      assert agent.adapter == :native
      assert agent.config["provider"] == "openai_compatible"
      assert agent.config["endpoint"] == @llmotions
      assert agent.config["model"] == "muse-ember-1.1"
      assert agent.config["context_window"] == 400_000
      assert agent.config["api_key_secret"] == "LLMOTIONS_API_KEY"
    end

    test "another agent's own secret name is not copied", %{conn: conn, current_company: company} do
      ceo = llmotions_agent!(company)

      {:ok, _} =
        Secrets.create_secret(%{
          company_id: company.id,
          scope: "agent",
          scope_id: ceo.id,
          key: "LLMOTIONS_API_KEY",
          value: "sk-ceo"
        })

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = view |> pick("native") |> main_doc()

      assert attr(doc, "#agent-native-model", "value") == ["muse-ember-1.1"]
      assert text(doc, @same_as) == "CEO · cli.llmotions.com · muse-ember-1.1"
      assert [{"", _default, true} | _] = key_chips(doc)
    end

    test "a deep link is not filled; a button replaces it and drops a pending key", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      llmotions_agent!(company)

      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=native-claude-sonnet")
      doc = main_doc(view)

      assert attr(doc, "#agent-native-model", "value") == ["claude-sonnet-5-5"]
      assert attr(doc, @same_as, "aria-pressed") == ["false"]
      [id] = attr(doc, @same_as, "phx-value-id")

      validate(view, %{"h" => %{"api_key_secret" => "+new"}})
      paste(view, "ANTHROPIC_API_KEY", @key_value)

      # An unknown id changes nothing.
      doc = view |> render_click("use_connection", %{"id" => "nope"}) |> main_doc()
      assert attr(doc, "#agent-native-model", "value") == ["claude-sonnet-5-5"]
      assert Floki.find(doc, @new_key_fields) != []

      doc = view |> render_click("use_connection", %{"id" => id}) |> main_doc()
      assert attr(doc, "#agent-native-model", "value") == ["muse-ember-1.1"]
      assert attr(doc, "#agent-native-endpoint", "value") == [@llmotions]
      assert attr(doc, @same_as, "aria-pressed") == ["true"]
      assert Floki.find(doc, @new_key_fields) == []
      assert :sys.get_state(view.pid).socket.assigns.new_key == nil
    end

    test "a used connection redraws the form: a Hire sent before it is refused (R26)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      llmotions_agent!(company)

      # Mount drew rev 0; the button, with no key pending, draws rev 1.
      {:ok, view, _html} = live(conn, "/agents/new?runtime_profile_id=native-claude-sonnet")
      [id] = attr(main_doc(view), @same_as, "phx-value-id")
      render_click(view, "use_connection", %{"id" => id})

      html =
        render_submit(view, "save", %{
          "agent" => %{"name" => "Early Copy", "role" => "engineer", "form_rev" => "0"}
        })

      assert html =~ "The form changed while you clicked Hire."
      assert agent_named(company, "Early Copy") == nil
    end

    test "Hire opens with the default harness filled from its connection (R25)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")

      {:ok, _lead} =
        Cympho.Agents.create_agent(%{
          company_id: company.id,
          name: "Lead",
          role: "engineer",
          adapter: "claude_code",
          config: %{"api_key_secret" => "LLMOTIONS_API_KEY"},
          runtime_config: %{
            "env" => %{
              "ANTHROPIC_MODEL" => "claude-sonnet-5-5",
              "ANTHROPIC_BASE_URL" => "https://cli.llmotions.com"
            }
          }
        })

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert pressed(doc) == ["claude_code"]
      assert attr(doc, "#agent-claude-code-model", "value") == ["claude-sonnet-5-5"]
      assert attr(doc, "#agent-claude-code-base-url", "value") == ["https://cli.llmotions.com"]
      assert attr(doc, @same_as, "aria-pressed") == ["true"]
      assert {"LLMOTIONS_API_KEY", "LLMOTIONS_API_KEY", true} in key_chips(doc)
    end

    test "another company's setup never renders", %{conn: conn} do
      unique = System.unique_integer([:positive])

      {:ok, other} =
        Cympho.Companies.create_company(%{name: "Other Co #{unique}", slug: "other-#{unique}"})

      agent!(other, "Spy", "native", %{
        "provider" => "openai_compatible",
        "endpoint" => "https://other-co.example/v1/chat/completions",
        "model" => "spy-model",
        "api_key_secret" => "SPY_API_KEY"
      })

      {:ok, view, _html} = live(conn, "/agents/new")
      html = pick(view, "native")

      assert Floki.find(main_doc(html), @same_as) == []

      for leak <- ["other-co.example", "spy-model", "SPY_API_KEY"] do
        refute html =~ leak
      end
    end
  end

  describe "Effort (spec 03 R27)" do
    test "Claude Code Max and Codex High are stored as each CLI reads them", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "ANTHROPIC_API_KEY")
      put_secret(company, "OPENAI_API_KEY")

      {:ok, view, _html} = live(conn, "/agents/new")
      doc = main_doc(view)

      assert texts(doc, "#agent-claude-code-effort label") ==
               ["CLI default", "Low", "Medium", "High", "Xhigh", "Max"]

      assert attr(doc, ~s(input[name="agent[h][effort]"][checked]), "value") == [""]

      submit(view, %{
        "name" => "Max Claude",
        "role" => "engineer",
        "h" => %{"model" => "claude-sonnet-5-5", "effort" => "max"}
      })

      assert agent_named(company, "Max Claude").runtime_config["env"] == %{
               "ANTHROPIC_MODEL" => "claude-sonnet-5-5",
               "CLAUDE_CODE_EFFORT_LEVEL" => "max"
             }

      {:ok, view, _html} = live(conn, "/agents/new")
      pick(view, "codex")

      submit(view, %{
        "name" => "High Codex",
        "role" => "engineer",
        "h" => %{"model" => "gpt-5.4-mini", "effort" => "high"}
      })

      assert agent_named(company, "High Codex").config == %{
               "model" => "gpt-5.4-mini",
               "reasoning_effort" => "high"
             }
    end
  end
end
