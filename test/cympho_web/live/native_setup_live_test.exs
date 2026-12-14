defmodule CymphoWeb.NativeSetupLiveTest do
  use CymphoWeb.LiveCase, async: false

  @moduletag membership_role: "admin"

  import Phoenix.LiveViewTest
  import Mock

  alias Cympho.{Agents, Finances, Issues, Runtime, RuntimePreflight, RuntimeProfiles, Secrets}
  alias Cympho.Native.Options

  @panel "[data-adapter-panel=native]"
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

  defp doc(view), do: view |> render() |> Floki.parse_document!()

  defp value(doc, selector), do: Floki.attribute(doc, selector, "value")

  defp href?(doc, href), do: Floki.find(doc, ~s(#{@panel} a[href="#{href}"])) != []

  describe "panel and save" do
    test "the Setup panel shows the saved options and saves the draft", %{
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

      assert Floki.find(d, @panel) != []
      assert value(d, ~s(#{@panel} input[name="agent[native][helpers]"])) == ["1"]
      assert Floki.find(d, "#native-runtime-profile") == []
      assert Floki.text(Floki.find(d, @panel)) =~ "Reset to Low cost"
      assert href?(d, "/budgets/#{budget.id}")
      assert href?(d, "/agents/#{agent.id}?tab=instructions")
      assert href?(d, "/agents/#{agent.id}?tab=skills")

      render_submit(view, "config_save", %{
        "agent" => %{
          "adapter" => "native",
          "runtime_profile_id" => "native-claude-sonnet",
          "native" => %{"preset" => "low_cost", "helpers" => "2"}
        }
      })

      assert Agents.get_agent!(agent.id).config["native"]["helpers"] == 2
    end

    test "an unchanged save keeps the compatible endpoint and model", %{
      conn: conn,
      current_company: company
    } do
      agent =
        native_agent(
          company,
          "native-compatible-custom",
          %{"endpoint" => @llmotions, "model" => "my-model"}
        )

      {:ok, view, _html} = setup_page(conn, agent)
      d = doc(view)
      assert value(d, ~s(input[name="agent[native][endpoint]"])) == [@llmotions]
      assert value(d, ~s(input[name="agent[native][model]"])) == ["my-model"]

      view |> form("form[phx-submit='config_save']", %{}) |> render_submit()

      saved = Agents.get_agent!(agent.id)
      assert saved.config["endpoint"] == @llmotions
      assert saved.config["model"] == "my-model"
    end
  end

  describe "compatible profile, billing and the hard stop" do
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
        |> render_hook("select_runtime_profile", %{"profile_id" => "native-compatible-custom"})
        |> Floki.parse_document!()

      assert Floki.find(d, ~s(#{@panel} input[name="agent[native][endpoint]"])) != []
      assert Floki.find(d, ~s(#{@panel} input[name="agent[native][model]"])) != []
      assert Floki.text(Floki.find(d, "#agent-billing")) =~ "Set a model first"

      params = %{
        "adapter" => "native",
        "runtime_profile_id" => "native-compatible-custom",
        "native" => %{"endpoint" => @llmotions, "model" => "my-model", "tools" => ["", "files"]}
      }

      d =
        view
        |> render_change("config_validate", %{"agent" => params})
        |> Floki.parse_document!()

      assert value(d, ~s(#agent-billing input[name="agent[pricing][model]"])) == ["my-model"]

      # Change an option, then Reset: the typed endpoint, model and billing field survive.
      render_change(view, "config_validate", %{
        "agent" => put_in(params, ["native", "helpers"], "3")
      })

      d = view |> render_click("reset_native_options", %{}) |> Floki.parse_document!()
      assert value(d, ~s(input[name="agent[native][endpoint]"])) == [@llmotions]
      assert value(d, ~s(input[name="agent[native][model]"])) == ["my-model"]
      assert value(d, ~s(#agent-billing input[name="agent[pricing][model]"])) == ["my-model"]

      # The first save after switching profiles carries the rates.
      render_submit(view, "config_save", %{
        "agent" =>
          Map.put(params, "pricing", %{
            "model" => "my-model",
            "input_usd_per_mtok" => "1.00",
            "output_usd_per_mtok" => "2.00",
            "cached_input_usd_per_mtok" => ""
          })
      })

      priced = Agents.get_agent!(agent.id)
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

      params = %{
        "adapter" => "native",
        "runtime_profile_id" => "native-claude-sonnet",
        "native" => %{"tools" => ["", "files"]}
      }

      # A host without bubblewrap.
      with_mock Cympho.Adapters.LocalSandbox, [:passthrough],
        missing_prerequisite: fn -> "bubblewrap binary not found" end do
        {:ok, view, html} = setup_page(conn, agent)
        assert html =~ @bubblewrap

        html = render_change(view, "config_validate", %{"agent" => params})
        refute html =~ @bubblewrap
        assert html =~ "Commands run in the issue workspace."

        render_submit(view, "config_save", %{"agent" => params})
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
