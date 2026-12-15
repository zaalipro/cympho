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
end
