defmodule CymphoWeb.NativeSetupLiveTest do
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest
  import Mock

  alias Cympho.{Agents, Finances, Issues, Runtime, RuntimePreflight, RuntimeProfiles, Secrets}
  alias Cympho.Native.Options

  @form "#agent-setup-form"
  @llmotions "https://cli.llmotions.com/v1/chat/completions"
  @https "Native agent requires an HTTPS endpoint."
  @bubblewrap "Native agent needs bubblewrap when Commands are enabled."

  defp native_agent(company, profile_id, config_extra, runtime_extra \\ %{}) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      Agents.create_agent(%{
        company_id: company.id,
        name: "Native Setup #{n}",
        role: :product_manager,
        status: :idle,
        adapter: :native,
        config: Map.merge(RuntimeProfiles.config(profile_id), config_extra),
        runtime_config: Map.merge(%{"profile_id" => profile_id}, runtime_extra)
      })

    agent
  end

  defp put_secret(company, key) do
    {:ok, _secret} =
      Secrets.create_secret(%{company_id: company.id, scope: "company", key: key, value: "sk"})
  end

  defp setup_page(conn, agent), do: live(conn, "/agents/#{agent.id}?tab=configuration")

  defp doc(html) when is_binary(html), do: Floki.parse_document!(html)
  defp doc(view), do: view |> render() |> doc()

  defp value(doc, selector), do: Floki.attribute(doc, selector, "value")
  defp text(doc, selector), do: doc |> Floki.find(selector) |> Floki.text()

  defp error_flash(view),
    do: Phoenix.Flash.get(:sys.get_state(view.pid).socket.assigns.flash, :error)

  describe "cards and save" do
    test "the Setup cards show the saved options and save the draft", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(company, "native-claude-sonnet", %{
          "native" => %{"preset" => "low_cost", "helpers" => 1}
        })

      {:ok, budget} =
        Cympho.Budgets.create_budget(
          %{
            company_id: company.id,
            name: "Native agent budget",
            scope_type: "agent",
            scope_id: agent.id,
            agent_id: agent.id,
            limit_amount: Decimal.new("50.00")
          },
          nil,
          skip_governance: true
        )

      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)

      assert value(d, ~s(input[name="agent[native][helpers]"])) == ["1"]
      assert value(d, "#agent-native-model") == ["claude-sonnet-5-5"]
      assert value(d, "#agent-native-context-window") == ["1000000"]
      assert Floki.find(d, "#native-runtime-profile") == []
      assert text(d, "#agent-model") =~ "Reset to Low cost"
      assert [_] = Floki.find(d, ~s(#agent-links a[href="/budgets/#{budget.id}"]))
      assert [_] = Floki.find(d, ~s(#agent-links button[phx-value-tab="instructions"]))
      assert [_] = Floki.find(d, ~s(#agent-links button[phx-value-tab="skills"]))
      assert text(d, ".ink .su-mem") =~ "≈4"

      view |> form(@form, %{"agent" => %{"native" => %{"helpers" => "2"}}}) |> render_submit()

      saved = Agents.get_agent!(agent.id)
      assert saved.config["native"]["helpers"] == 2
      assert saved.config["model"] == "claude-sonnet-5-5"
      refute Map.has_key?(saved.runtime_config, "profile_id")
    end

    test "an unchanged save keeps the compatible endpoint and model", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(
          company,
          "native-compatible-custom",
          %{"endpoint" => @llmotions, "model" => "my-model", "context_window" => 128_000}
        )

      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)
      assert value(d, "#agent-native-endpoint") == [@llmotions]
      assert value(d, "#agent-native-model") == ["my-model"]

      view |> form(@form) |> render_submit()

      saved = Agents.get_agent!(agent.id)
      assert saved.config["endpoint"] == @llmotions
      assert saved.config["model"] == "my-model"
      assert saved.config["context_window"] == 128_000
    end

    test "a context window out of bounds refuses the save (R10)", %{
      conn: conn,
      current_company: company
    } do
      agent = native_agent(company, "native-claude-sonnet", %{})
      {:ok, view, _html} = setup_page(conn, agent)

      for {window, message} <- [
            {"", "Type the window in tokens."},
            {"40000", "At least 50,000 tokens"},
            {"3000000", "At most 2,000,000 tokens."}
          ] do
        html =
          view
          |> form(@form, %{"agent" => %{"h" => %{"context_window" => window}}})
          |> render_submit()

        assert error_flash(view) =~ message
        assert text(doc(html), "#agent-memory") =~ message
      end

      saved = Agents.get_agent!(agent.id)
      assert saved.config == agent.config
      assert saved.runtime_config == agent.runtime_config
    end

    test "every provider gets the thinking seg; a provider change keeps the level (R27, R29)",
         %{conn: conn, current_company: company} do
      agent = native_agent(company, "native-claude-sonnet", %{})
      {:ok, view, _html} = setup_page(conn, agent)

      thinking = ~s(input[name="agent[native][thinking]"])
      assert value(doc(view), thinking) == ~w(auto off low medium high)

      for provider <- ["openai_compatible", "google"] do
        d =
          view
          |> form(@form, %{"agent" => %{"h" => %{"provider" => provider}}})
          |> render_change()
          |> doc()

        # Off is Anthropic's only; the level the agent had stays picked (A7).
        assert value(d, thinking) == ~w(auto low medium high)
        assert value(d, thinking <> "[checked]") == ["medium"]
        assert text(d, "#agent-native-thinking") =~ "Provider default"
        refute text(d, "#agent-model") =~ "This provider controls thinking."
      end
    end

    test "a stored Off on a provider without Off reads Provider default (A7)", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(company, "native-compatible-custom", %{
          "endpoint" => @llmotions,
          "model" => "my-model",
          "native" => %{"thinking" => "off"}
        })

      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)

      assert value(d, ~s(input[name="agent[native][thinking]"][checked])) == ["auto"]
      assert text(d, ".ink .su-diff") =~ "Everything is saved."
    end

    test "a named company key reads as the API key chip, and Default deletes it (R7, R8)", %{
      conn: conn,
      current_company: company
    } do
      put_secret(company, "LLMOTIONS_API_KEY")
      put_secret(company, "MY_OTHER_KEY")

      agent =
        native_agent(company, "native-compatible-custom", %{
          "endpoint" => @llmotions,
          "model" => "my-model",
          "api_key_secret" => "MY_OTHER_KEY"
        })

      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)
      chips = ~s(#agent-native-api-key-secret)

      assert text(d, chips) =~ "LLMOTIONS_API_KEY (default)"
      assert value(d, chips <> " input[checked]") == ["MY_OTHER_KEY"]
      assert text(d, ".ink .su-ready li.is-ok") =~ "MY_OTHER_KEY in Secrets"

      view
      |> form(@form, %{"agent" => %{"h" => %{"api_key_secret" => ""}}})
      |> render_submit()

      refute Map.has_key?(Agents.get_agent!(agent.id).config, "api_key_secret")
    end
  end

  describe "compatible provider, billing and the hard stop" do
    test "rates for the typed model are saved and let a hard stop admit the run", %{
      conn: conn,
      current_company: company
    } do
      {:ok, _policy} =
        Finances.create_budget_policy(%{
          company_id: company.id,
          scope: "company",
          period: "monthly",
          budget_limit_usd: Decimal.new("100.00"),
          action_on_exceed: "block"
        })

      put_secret(company, "LLMOTIONS_API_KEY")

      {:ok, issue} =
        Issues.create_issue(%{
          company_id: company.id,
          title: "Native setup issue",
          status: :todo,
          assigned_role: "product_manager"
        })

      on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(issue.id)) end)

      # Files only, so a host without bubblewrap does not block before pricing.
      files_only = %{"native" => %{"tools" => ["files"]}}

      # A compatible agent saved without rates: the hard stop cannot price it.
      unpriced =
        native_agent(
          company,
          "native-compatible-custom",
          Map.merge(files_only, %{"endpoint" => @llmotions, "model" => "my-model"})
        )

      assert {:error, {:budget_unpriceable_runtime, _}} = Runtime.preflight(issue, unpriced)

      agent = native_agent(company, "native-claude-sonnet", files_only)
      {:ok, view, _html} = setup_page(conn, agent)

      d =
        view
        |> form(@form, %{"agent" => %{"h" => %{"provider" => "openai_compatible"}}})
        |> render_change()
        |> doc()

      assert [_] = Floki.find(d, "#agent-native-endpoint")
      assert [_] = Floki.find(d, "#agent-native-model")

      typed = %{
        "provider" => "openai_compatible",
        "endpoint" => @llmotions,
        "model" => "my-model"
      }

      d =
        view
        |> form(@form, %{"agent" => %{"h" => typed}})
        |> render_change()
        |> doc()

      # The typed model starts unpriced: no rates are carried from Sonnet.
      assert text(d, "#agent-billing") =~ "my-model"
      assert value(d, ~s(#agent-billing input[name="agent[pricing][input_usd_per_mtok]"])) == [""]
      assert text(d, ".ink .su-ikv") =~ "Unknown"

      # Change an option, then Reset: the typed endpoint and model survive.
      view
      |> form(@form, %{"agent" => %{"native" => %{"helpers" => "3"}}})
      |> render_change()

      d = view |> render_click("reset_native_options", %{}) |> doc()
      assert value(d, "#agent-native-endpoint") == [@llmotions]
      assert value(d, "#agent-native-model") == ["my-model"]

      view
      |> form(@form, %{
        "agent" => %{
          "pricing" => %{
            "input_usd_per_mtok" => "1.00",
            "output_usd_per_mtok" => "2.00",
            "cached_input_usd_per_mtok" => ""
          }
        }
      })
      |> render_submit()

      priced = Agents.get_agent!(agent.id)
      assert priced.config["provider"] == "openai_compatible"
      assert priced.config["endpoint"] == @llmotions
      assert priced.config["model"] == "my-model"

      assert priced.runtime_config["pricing"]["my-model"] == %{
               "input_usd_per_mtok" => "1.00",
               "output_usd_per_mtok" => "2.00"
             }

      assert {:ok, _context} = Runtime.preflight(issue, priced)
    end
  end

  describe "stale runtime override and draft tools" do
    test "the sandbox item follows the draft and the save drops the override", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(
          company,
          "native-claude-sonnet",
          %{"native" => %{"tools" => ["files", "commands", "web"]}},
          %{"native" => %{"tools" => ["files", "commands"]}}
        )

      params = %{"agent" => %{"native" => %{"tools" => ["", "files"]}}}

      # A host without bubblewrap.
      with_mock Cympho.Adapters.LocalSandbox, [:passthrough],
        missing_prerequisite: fn -> "bubblewrap binary not found" end do
        {:ok, view, html} = setup_page(conn, agent)
        assert html =~ @bubblewrap

        html = render_change(view, "config_validate", params)
        refute html =~ @bubblewrap
        assert html =~ "Commands run in the issue workspace."

        render_submit(view, "config_save", params)
      end

      saved = Agents.get_agent!(agent.id)
      refute Map.has_key?(saved.runtime_config, "native")
      assert Options.from_config(Map.merge(saved.config, saved.runtime_config)).tools == ["files"]
    end
  end

  describe "readiness" do
    test "a Native agent without a key reads Missing config", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(company, "native-claude-sonnet", %{"native" => %{"tools" => ["files"]}})

      {:ok, _view, html} = setup_page(conn, agent)

      assert html =~ "Missing config"
      refute html =~ "Command not found"
    end

    test "an http endpoint is blocked on Setup and at dispatch", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(company, "native-compatible-custom", %{
          "endpoint" => "http://x",
          "model" => "m"
        })

      {:ok, _view, html} = setup_page(conn, agent)
      assert html =~ @https
      refute html =~ "Command not found"

      preflight = RuntimePreflight.for_agent(agent)

      assert %{status: :blocked, detail: @https} =
               Enum.find(preflight.items, &(&1.label == "Endpoint"))
    end

    test "a valid built-in profile is ok everywhere except the key", %{
      current_company: company
    } do
      agent =
        native_agent(company, "native-claude-sonnet", %{"native" => %{"tools" => ["files"]}})

      items = RuntimePreflight.native_readiness_items(%{agent: agent})

      assert [%{label: "Model API key", status: :attention}] =
               Enum.reject(items, &(&1.status == :ok))

      assert Enum.map(items, & &1.label) == [
               "Provider",
               "Native model",
               "Model API key",
               "Command sandbox"
             ]
    end
  end
end
