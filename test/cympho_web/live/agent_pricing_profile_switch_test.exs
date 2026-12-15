defmodule CymphoWeb.AgentPricingProfileSwitchTest do
  # T1-fix gate item 1, after the Setup redesign (spec 02, 3.5): a save
  # writes rates for the model that runs and keeps every other model's rates,
  # wherever they are stored.
  use CymphoWeb.LiveCase, async: false

  import Phoenix.LiveViewTest

  alias Cympho.{Agents, Finances, RuntimeProfiles}
  alias Cympho.Adapters.CodexAdapter

  @moduletag :capture_log
  @moduletag membership_role: "admin"

  @owner_rates %{
    "input_usd_per_mtok" => "0.70",
    "output_usd_per_mtok" => "4.00",
    "cached_input_usd_per_mtok" => "0.07"
  }

  @qwen_rates %{
    "input_usd_per_mtok" => "0.10",
    "output_usd_per_mtok" => "0.40",
    "cached_input_usd_per_mtok" => "0.02"
  }

  test "a save keeps other models' rates", %{conn: conn} do
    {:ok, _policy} =
      Finances.create_budget_policy(%{
        company_id: current_company_id(),
        scope: "company",
        period: "monthly",
        budget_limit_usd: Decimal.new("100.00"),
        action_on_exceed: "block"
      })

    # The Qwen rates live in config (the documented Pricing location).
    {:ok, agent} =
      Agents.create_agent(
        scoped_attrs(%{
          name: "T1 Gate Qwen Config Agent",
          role: :engineer,
          status: :idle,
          adapter: :openai_chat,
          config:
            "openai-chat-qwen-dashscope-flash"
            |> RuntimeProfiles.config()
            |> Map.put("pricing", %{"qwen3.6-flash" => @qwen_rates}),
          runtime_config: %{"profile_id" => "openai-chat-qwen-dashscope-flash"}
        })
      )

    {:ok, view, _html} = live(conn, "/agents/#{agent.id}?tab=configuration")

    view |> element(~s(#agent-runtime-profile button[data-harness="codex"])) |> render_click()

    view
    |> form("#agent-setup-form", %{"agent" => %{"h" => %{"model" => "gpt-5.4-mini"}}})
    |> render_change()

    view
    |> form("#agent-setup-form", %{"agent" => %{"pricing" => @owner_rates}})
    |> render_submit()

    {:ok, saved} = Agents.get_agent(agent.id)
    assert saved.adapter == :codex

    # Under the company hard stop, a gpt-5.4-mini run is priced at the owner's rates.
    assert {:ok, %{"basis" => "agent_pricing"} = pricing} =
             Finances.check_runtime_priceable(
               %{company_id: saved.company_id},
               saved,
               CodexAdapter,
               %{"model" => "gpt-5.4-mini"}
             )

    assert Map.take(pricing, Map.keys(@owner_rates)) == @owner_rates

    # The Qwen rates survive in config; the new rates sit in runtime_config.
    assert saved.config["pricing"] == %{"qwen3.6-flash" => @qwen_rates}
    assert saved.runtime_config["pricing"] == %{"gpt-5.4-mini" => @owner_rates}
  end
end
