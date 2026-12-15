defmodule CymphoWeb.AgentSetupLiveTest do
  # Spec 02 T7: the Setup tab on the HarnessSetup draft and components.
  use CymphoWeb.LiveCase, async: false

  @moduletag :capture_log
  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest

  alias Cympho.{Agents, Repo, RuntimeProfiles}
  alias Cympho.Agents.HarnessSetup
  alias Cympho.Native.Options

  @form "#agent-setup-form"

  @rates %{
    "input_usd_per_mtok" => "1.00",
    "output_usd_per_mtok" => "8.00",
    "cached_input_usd_per_mtok" => "0.10"
  }

  @blank_rates %{
    "input_usd_per_mtok" => "",
    "output_usd_per_mtok" => "",
    "cached_input_usd_per_mtok" => ""
  }

  defp agent!(attrs) do
    {:ok, agent} =
      attrs
      |> Enum.into(%{
        name: "Setup #{System.unique_integer([:positive])}",
        role: :engineer,
        status: :idle
      })
      |> scoped_attrs()
      |> Agents.create_agent()

    agent
  end

  defp codex!(config \\ %{"model" => "gpt-5.4-mini"}, runtime_config \\ %{}),
    do: agent!(%{adapter: :codex, config: config, runtime_config: runtime_config})

  defp native!(config \\ %{}) do
    agent!(%{
      adapter: :native,
      config:
        Map.merge(
          %{
            "provider" => "anthropic",
            "model" => "claude-sonnet-5-5",
            "context_window" => 1_000_000,
            "native" => %{"tools" => ["files"]}
          },
          config
        )
    })
  end

  defp setup_page(conn, agent), do: live(conn, "/agents/#{agent.id}?tab=configuration")
  defp doc(html) when is_binary(html), do: Floki.parse_document!(html)
  defp doc(view), do: view |> render() |> doc()
  defp text(doc, selector), do: doc |> Floki.find(selector) |> Floki.text()
  defp value(doc, selector), do: doc |> Floki.attribute(selector, "value") |> List.first()

  defp change(view, params), do: view |> form(@form, params) |> render_change()
  defp save(view, params \\ %{}), do: view |> form(@form, params) |> render_submit()

  defp pick(view, harness) do
    card = ~s(#agent-runtime-profile button[data-harness="#{harness}"])

    # The six More harnesses show once the More card is open.
    unless has_element?(view, card) do
      view |> element(~s(#agent-runtime-profile button[data-harness="more"])) |> render_click()
    end

    view
    |> element(~s(#agent-runtime-profile button[data-harness="#{harness}"]))
    |> render_click()
  end

  defp saved(agent), do: Agents.get_agent!(agent.id)

  defp error_flash(view),
    do: Phoenix.Flash.get(:sys.get_state(view.pid).socket.assigns.flash, :error)

  describe "page" do
    test "one ink with the only primary, no select, typed models (R6, R7, R42)", %{conn: conn} do
      {:ok, view, html} = setup_page(conn, codex!())
      d = doc(view)

      # ⌘↵ presses the one `#main-content .next .ink .pw` (app.js nextStepPrimary).
      assert [_] = Floki.find(doc(html), "#main-content .next .ink .pw")
      assert [_] = Floki.find(d, ".next .ink .pw")
      assert [_] = Floki.find(d, "form#{@form}.next.fpair")
      assert Floki.find(d, "#{@form} select") == []
      assert [_] = Floki.find(d, ~s(#agent-codex-model[type="text"]))
      assert Floki.attribute(d, "#agent-codex-model", "list") == []
      assert [_] = Floki.find(d, ~s(#agent-runtime-profile button[aria-pressed="true"]))
      refute text(d, @form) =~ "Runtime profile"
      assert Floki.find(d, "[data-runtime-preset]") == []
      assert text(d, ".ink .su-diff") =~ "Everything is saved."
      assert [_] = Floki.find(d, ~s(.ink button.pd[phx-click="discard_setup"][disabled]))
      assert text(d, ".ink .ink-h") == "Codex"
    end

    test "only the selected harness's cards render", %{conn: conn} do
      {:ok, view, _html} = setup_page(conn, native!())
      d = doc(view)

      assert [_] = Floki.find(d, "#agent-native-context-window")
      assert Floki.find(d, "#agent-codex-model") == []

      d = view |> pick("codex") |> doc()
      assert Floki.find(d, "#agent-native-context-window") == []
      assert [_] = Floki.find(d, "#agent-codex-model")
      assert text(d, ".ink .ink-h") == "Codex"
    end

    test "Save keeps its nub; header and Instructions read well (smoke)", %{conn: conn} do
      {:ok, view, _html} = setup_page(conn, native!())
      d = doc(view)

      # phx-disable-with swaps the button's text and drops the arrow nub.
      assert Floki.attribute(d, ".ink .pw", "phx-disable-with") == []
      assert [_] = Floki.find(d, ".ink .pw .nub svg")

      # The subtitle wraps on phones and a long model name breaks.
      assert Floki.find(d, ".agent-h .sub .nw") == []
      assert text(d, ".agent-h .sub .mono.break-words") == "claude-sonnet-5-5"

      assert Floki.attribute(d, "textarea#agent_instructions", "aria-label") == [
               "Custom instructions"
             ]
    end
  end

  describe "draft" do
    test "the spending-limit item follows the draft, not the saved agent (smoke)", %{
      conn: conn,
      current_company: company
    } do
      {:ok, _policy} =
        Cympho.Finances.create_budget_policy(%{
          company_id: company.id,
          scope: "company",
          period: "monthly",
          budget_limit_usd: Decimal.new("100.00"),
          action_on_exceed: "block"
        })

      {:ok, view, html} = setup_page(conn, native!())
      refute text(doc(html), ".ink .su-ready") =~ "process runtime"

      d = view |> pick("antigravity") |> doc()
      assert text(d, ".ink .su-ready") =~ "but the process runtime does not report a USD cost"

      d = view |> element(~s(.ink button[phx-click="discard_setup"])) |> render_click() |> doc()
      refute text(d, ".ink .su-ready") =~ "process runtime"
    end

    test "switching A→B→A brings A's typed values back (R5)", %{conn: conn} do
      {:ok, view, _html} = setup_page(conn, codex!())

      change(view, %{
        "agent" => %{"h" => %{"model" => "gpt-5.5", "base_url" => "https://gw.example.com/v1"}}
      })

      pick(view, "native")
      d = view |> pick("codex") |> doc()

      assert value(d, "#agent-codex-model") == "gpt-5.5"
      assert value(d, "#agent-codex-base-url") == "https://gw.example.com/v1"
    end

    test "Summarise at follows the context window and saves clamped (R9)", %{conn: conn} do
      agent = native!()
      {:ok, view, _html} = setup_page(conn, agent)

      d = change(view, %{"agent" => %{"h" => %{"context_window" => "200000"}}}) |> doc()

      assert Floki.attribute(d, "#agent-native-summarize-at", "max") ==
               [to_string(Options.summarize_max(%{"context_window" => 200_000}))]

      render_submit(view, "config_save", %{
        "agent" => %{
          "h" => %{"context_window" => "200000"},
          "native" => %{"summarize_at" => "500000"}
        }
      })

      config = saved(agent).config
      assert config["context_window"] == 200_000
      assert config["native"]["summarize_at"] == 200_000
    end
  end

  describe "save" do
    test "a refused Save says why in the ink, next to the button (smoke)", %{conn: conn} do
      agent = native!()
      {:ok, view, _html} = setup_page(conn, agent)

      d = view |> save(%{"agent" => %{"h" => %{"context_window" => ""}}}) |> doc()

      refusal = text(d, ~s(.ink [data-testid="agent-setup-refused"]))
      assert refusal =~ "Not saved:"
      assert refusal =~ "Context window: Type the window in tokens."

      assert Floki.attribute(d, ~s(.ink [data-testid="agent-setup-refused"] a), "href") == [
               "#agent-native-context-window"
             ]

      assert [_] = Floki.find(d, "#agent-native-context-window")
      assert saved(agent).config["context_window"] == 1_000_000

      # The next edit clears it; the field keeps its own message.
      d = view |> change(%{"agent" => %{"h" => %{"context_window" => "200000"}}}) |> doc()
      assert Floki.find(d, ~s([data-testid="agent-setup-refused"])) == []
    end

    test "a harness switch writes only that harness's keys (R15)", %{conn: conn} do
      agent =
        codex!(%{
          "model" => "gpt-5.4-mini",
          "base_url" => "https://gw.example.com/v1",
          "timeout_sec" => 900,
          "max_output_bytes" => 4096
        })

      {:ok, view, _html} = setup_page(conn, agent)
      pick(view, "openai_chat")

      save(view, %{
        "agent" => %{
          "h" => %{"endpoint" => "https://api.example.com/v1", "model" => "qwen3.6-flash"}
        }
      })

      updated = saved(agent)
      assert updated.adapter == :openai_chat
      assert updated.config["endpoint"] == "https://api.example.com/v1"
      assert updated.config["model"] == "qwen3.6-flash"
      assert updated.config["max_output_bytes"] == 4096
      refute Map.has_key?(updated.config, "base_url")
      refute Map.has_key?(updated.config, "timeout_sec")
    end

    test "a field saved blank removes its key (R16)", %{conn: conn} do
      agent = codex!(%{"model" => "gpt-5.4-mini", "base_url" => "https://gw.example.com/v1"})
      {:ok, view, _html} = setup_page(conn, agent)

      save(view, %{"agent" => %{"h" => %{"base_url" => ""}}})

      updated = saved(agent)
      refute Map.has_key?(updated.config, "base_url")
      assert updated.config["model"] == "gpt-5.4-mini"
    end

    test "runtime_config loses the profile id and overrides, keeps the rest (R17)", %{
      conn: conn
    } do
      agent =
        codex!(%{"model" => "gpt-5.4-mini"}, %{
          "profile_id" => "codex-mini",
          "model" => "stale-model",
          "env" => %{"EXTRA" => "1"},
          "billing_mode" => "flat_rate",
          "fallback_profiles" => ["claude-cm", "codex-mini"],
          "unknown" => "kept"
        })

      assert RuntimeProfiles.fallback_profile_ids(agent) == ["claude-cm"]
      {:ok, view, _html} = setup_page(conn, agent)

      # The form shows the value that runs (runtime_config beats config).
      assert value(doc(view), "#agent-codex-model") == "stale-model"
      save(view, %{"agent" => %{"h" => %{"model" => "gpt-5.5"}}})

      rc = saved(agent).runtime_config
      refute Map.has_key?(rc, "profile_id")
      refute Map.has_key?(rc, "model")
      refute Map.has_key?(rc, "fallback_profiles")
      assert rc["fallback_profile_ids"] == ["claude-cm"]
      assert rc["env"] == %{"EXTRA" => "1"}
      assert rc["billing_mode"] == "flat_rate"
      assert rc["unknown"] == "kept"
      assert saved(agent).config["model"] == "gpt-5.5"
      refute Map.has_key?(saved(agent).config, "runtime_profile_id")
    end

    test "Claude Code's model and base URL live in env; a duplicate env row is refused (R18)",
         %{conn: conn} do
      agent = agent!(%{adapter: :claude_code, config: %{}, runtime_config: %{}})
      {:ok, view, _html} = setup_page(conn, agent)

      save(view, %{
        "agent" => %{
          "h" => %{"model" => "claude-sonnet-5-5", "base_url" => "https://gw.example.com"}
        }
      })

      updated = saved(agent)

      assert updated.runtime_config["env"] == %{
               "ANTHROPIC_MODEL" => "claude-sonnet-5-5",
               "ANTHROPIC_BASE_URL" => "https://gw.example.com"
             }

      refute Map.has_key?(updated.config, "model")

      render_click(view, "add_env_row", %{})

      save(view, %{
        "env_keys" => %{"0" => "ANTHROPIC_MODEL"},
        "env_values" => %{"0" => "other"}
      })

      assert error_flash(view) =~ "ANTHROPIC_MODEL comes from the Model card"
      assert saved(agent).runtime_config == updated.runtime_config
    end

    test "timeouts: defaults are not stored, a non-whole-second value is kept (R19)", %{
      conn: conn
    } do
      agent = codex!()
      default = HarnessSetup.from_agent(agent)["h"]["codex"]["timeout_sec"]
      {:ok, view, _html} = setup_page(conn, agent)

      save(view)
      refute Map.has_key?(saved(agent).config, "timeout_sec")

      other = String.to_integer(default) + 60
      save(view, %{"agent" => %{"h" => %{"timeout_sec" => to_string(other)}}})
      assert saved(agent).config["timeout_sec"] == other

      odd = codex!(%{"model" => "gpt-5.4-mini", "timeout_ms" => 1500})
      {:ok, view, _html} = setup_page(conn, odd)
      assert value(doc(view), "#agent-codex-timeout-sec") == "2"

      save(view)
      config = saved(odd).config
      assert config["timeout_ms"] == 1500
      refute Map.has_key?(config, "timeout_sec")
    end

    test "an untouched save keeps a profile agent's route and drops the id (R20)", %{
      conn: conn
    } do
      agent =
        agent!(%{
          adapter: :codex,
          config: RuntimeProfiles.config("codex-mini"),
          runtime_config: %{"profile_id" => "codex-mini"}
        })

      {:ok, view, _html} = setup_page(conn, agent)
      save(view)

      updated = saved(agent)
      assert updated.adapter == :codex
      assert updated.config["model"] == "gpt-5.4-mini"
      refute Map.has_key?(updated.runtime_config, "profile_id")
      assert RuntimeProfiles.from_agent(updated) == "custom"
    end

    test "alias-only routes survive an untouched save (R20)", %{conn: conn} do
      url = "https://gw.example.com/v1"

      for {adapter, config, rc, read} <- [
            {:codex, %{"model" => "gpt-5.4-mini"}, %{"endpoint" => url}, ~w(base_url endpoint)},
            {:codex, %{"model" => "gpt-5.4-mini", "endpoint" => url}, %{}, ~w(base_url endpoint)},
            {:openai_chat, %{"model" => "m", "base_url" => url}, %{}, ~w(endpoint base_url)},
            {:openai_chat, %{"model" => "m"}, %{"base_url" => url}, ~w(endpoint base_url)}
          ] do
        agent = agent!(%{adapter: adapter, config: config, runtime_config: rc})
        {:ok, view, _html} = setup_page(conn, agent)
        save(view)

        updated = saved(agent)
        effective = Map.merge(updated.config, updated.runtime_config)
        assert Enum.find_value(read, &effective[&1]) == url, inspect({adapter, config, rc})
      end
    end

    test "an adapter that is not a harness is left alone (R21)", %{conn: conn} do
      agent = agent!(%{adapter: nil, config: %{"anything" => 1}})
      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)

      assert Floki.find(d, ~s(#agent-runtime-profile button[aria-pressed="true"])) == []

      save(view, %{"agent" => %{"name" => "Renamed"}})

      updated = saved(agent)
      assert updated.name == "Renamed"
      assert updated.adapter == nil
      assert updated.config == %{"anything" => 1}
    end

    test "the ink lists each change and Discard restores the saved agent (R22, R23)", %{
      conn: conn
    } do
      agent = codex!()
      {:ok, view, _html} = setup_page(conn, agent)

      d =
        change(view, %{
          "agent" => %{"name" => "New name", "h" => %{"model" => "gpt-5.5"}},
          "permissions" => %{"can_assign_tasks" => "true"}
        })
        |> doc()

      diff = text(d, ".ink .su-diff")
      assert diff =~ "Unsaved changes"
      assert diff =~ "Name"
      assert diff =~ "New name"
      assert diff =~ "Model"
      assert diff =~ "Assign tasks"
      assert Floki.find(d, ~s(.ink button.pd[phx-click="discard_setup"][disabled])) == []

      d = view |> element(~s(.ink button[phx-click="discard_setup"])) |> render_click() |> doc()

      assert value(d, "#agent-name") == agent.name
      assert value(d, "#agent-codex-model") == "gpt-5.4-mini"
      assert text(d, ".ink .su-diff") =~ "Everything is saved."
      assert [_] = Floki.find(d, ~s(.ink button.pd[phx-click="discard_setup"][disabled]))
    end

    test "a change the board must approve only shows the flash (R24)", %{
      conn: conn,
      current_company: company
    } do
      company
      |> Ecto.Changeset.change(governance_config: %{"required_approvals" => ["agent_promotion"]})
      |> Repo.update!()

      agent = codex!()
      {:ok, view, _html} = setup_page(conn, agent)

      html = save(view, %{"agent" => %{"role" => "cto", "h" => %{"model" => "gpt-5.5"}}})

      assert html =~ "Change requires board approval. Request submitted"
      updated = saved(agent)
      assert updated.role == :engineer
      assert updated.config == agent.config
    end
  end

  describe "Overview readiness (R25)" do
    setup do
      original = Application.get_env(:cympho, :orchestrator, [])
      Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
      on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
      :ok
    end

    test "a ready Codex agent reads as before", %{conn: conn} do
      bin = Path.join(System.tmp_dir!(), "setup-codex-#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "codex"), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(bin, "codex"), 0o755)
      path = System.get_env("PATH")
      System.put_env("PATH", Enum.join([bin | List.wrap(path)], ":"))

      on_exit(fn ->
        File.rm_rf(bin)
        if path, do: System.put_env("PATH", path), else: System.delete_env("PATH")
      end)

      agent = codex!(%{"model" => "gpt-5.4-mini"}, %{"env" => %{"OPENAI_API_KEY" => "k"}})

      {:ok, _view, html} = live(conn, "/agents/#{agent.id}")
      assert html =~ "Codex is set up and ready to run."
      assert html =~ "Change in Setup"
      refute html =~ "Fix in Setup"

      {:ok, _view, html} = setup_page(conn, agent)
      assert html =~ "Codex is set up and ready to run."
    end

    test "an Antigravity agent can reach Ready; every readiness link has a target", %{
      conn: conn
    } do
      bin = Path.join(System.tmp_dir!(), "setup-agy-#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "agy"), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(bin, "agy"), 0o755)
      path = System.get_env("PATH")
      System.put_env("PATH", Enum.join([bin | List.wrap(path)], ":"))

      on_exit(fn ->
        File.rm_rf(bin)
        if path, do: System.put_env("PATH", path), else: System.delete_env("PATH")
      end)

      config =
        Map.put(
          Cympho.Adapters.RuntimeOptions.process_defaults("antigravity"),
          "process_preset",
          "antigravity"
        )

      {:ok, view, html} = setup_page(conn, agent!(%{adapter: :process, config: config}))
      assert html =~ "is set up and ready to run."
      refute html =~ "Forwarded model"

      # A missing command shows a link; it must land on a field on the page.
      html = change(view, %{"agent" => %{"h" => %{"command" => "no-such-agy-cmd"}}})
      hrefs = html |> doc() |> Floki.attribute(".su-ready a", "href")
      assert "#agent-antigravity-command" in hrefs

      for "#" <> id <- hrefs do
        assert has_element?(view, "##{id}"), "readiness links to missing ##{id}"
      end
    end

    test "a harness switch clears the Test adapter result", %{conn: conn} do
      {:ok, view, _html} = setup_page(conn, codex!())
      view |> element(~s(button[phx-click="test_adapter"])) |> render_click()
      assert has_element?(view, ".su-ready [role=status]")

      pick(view, "native")
      refute has_element?(view, ".su-ready [role=status]")
    end

    test "draft-only Setup events are read events" do
      for event <-
            ~w(pick_harness toggle_more_harnesses discard_setup kv_add kv_remove tok_add tok_remove reset_native_options) do
        assert CymphoWeb.Live.CompanyRBAC.event_access(event) == :read, event
      end
    end

    test "a Native agent without a key reads as before", %{conn: conn} do
      agent = native!()

      {:ok, _view, html} = live(conn, "/agents/#{agent.id}")
      assert html =~ "Native agent needs 1 thing fixed before it can run on its own."
      assert html =~ "Fix in Setup"
      assert html =~ "tab=configuration#agent-runtime-profile"
    end
  end

  describe "billing" do
    test "rate fields render only for harnesses that report tokens (R30)", %{conn: conn} do
      {:ok, view, _html} = setup_page(conn, codex!())
      d = doc(view)

      for key <- Map.keys(@rates) do
        assert [_] = Floki.find(d, ~s(#agent-billing input[name="agent[pricing][#{key}]"]))
      end

      d = view |> pick("claude_code") |> doc()
      assert Floki.find(d, ~s(#agent-billing input[name^="agent[pricing]"])) == []
      assert text(d, "#agent-billing") =~ "Claude Code reports its cost itself."

      d = view |> pick("cursor") |> doc()
      assert Floki.find(d, ~s(#agent-billing input[name^="agent[pricing]"])) == []

      assert text(d, "#agent-billing") =~
               "This harness reports no usage. Only Flat rate makes it priceable."
    end

    test "blank rates remove the model's entry; other models keep theirs (R31)", %{conn: conn} do
      other = %{"input_usd_per_mtok" => "0.10", "output_usd_per_mtok" => "0.40"}

      agent =
        codex!(
          %{"model" => "gpt-5.4-mini", "pricing" => %{"gpt-5.4-mini" => @rates}},
          %{"pricing" => %{"gpt-5.4-mini" => @rates, "qwen3.6-flash" => other}}
        )

      {:ok, view, _html} = setup_page(conn, agent)
      html = save(view, %{"agent" => %{"pricing" => @blank_rates}})

      updated = saved(agent)
      assert updated.runtime_config["pricing"] == %{"qwen3.6-flash" => other}
      refute Map.has_key?(updated.config, "pricing")
      assert text(doc(html), ".ink .su-ikv") =~ "Unknown"
    end
  end
end
