defmodule CymphoWeb.TeamRailTest do
  use Cympho.DataCase, async: true

  alias Cympho.Agents
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Repo
  alias CymphoWeb.TeamRail

  setup do
    {:ok, company} =
      Cympho.Companies.create_company(%{
        name: "Rail Co",
        slug: "rail-co-#{System.unique_integer([:positive])}"
      })

    {:ok, theo} =
      Agents.create_agent(%{name: "Theo", role: :cto, status: :running, company_id: company.id})

    {:ok, issue} =
      Cympho.Issues.create_issue(%{
        title: "Design empty states",
        status: :in_review,
        company_id: company.id
      })

    Repo.insert!(%Run{
      company_id: company.id,
      agent_id: theo.id,
      issue_id: issue.id,
      status: "running",
      started_at: DateTime.utc_now() |> DateTime.add(-28 * 60) |> DateTime.truncate(:second)
    })

    %{company: company, issue: issue}
  end

  test "the rail rows leave out what a Working agent is doing", %{company: company} do
    assert [%{name: "Theo", kind: :working, word: "Working", detail: nil}] =
             TeamRail.rows(company.id, nil)
  end

  test "on request, a Working row says what the agent is doing and for how long", %{
    company: company,
    issue: issue
  } do
    assert [%{detail: detail}] = TeamRail.rows(company.id, nil, detail: true)
    assert detail == "reviewing #{issue.identifier} · 28 min"
  end

  test "a review waiting on a task counts for the task's assignee, not the reviewer", %{
    company: company
  } do
    {:ok, ada} =
      Agents.create_agent(%{name: "Ada", role: :ceo, status: :idle, company_id: company.id})

    {:ok, ravi} =
      Agents.create_agent(%{name: "Ravi", role: :engineer, status: :idle, company_id: company.id})

    {:ok, task} =
      Cympho.Issues.create_issue(%{
        title: "First core feature",
        status: :in_review,
        assignee_id: ravi.id,
        company_id: company.id
      })

    # The review wake belongs to the CEO (an unassigned root task's reviewer).
    Repo.insert!(%Cympho.Wakes.AgentWake{
      agent_id: ada.id,
      issue_id: task.id,
      reason: "final_review_required",
      status: "pending",
      triggered_by_type: "system"
    })

    chips = Map.new(TeamRail.rows(company.id, nil), &{&1.name, &1.for_you})

    assert chips["Ravi"] == 1
    assert chips["Ada"] == 0
  end

  test "the chips add up to the Inbox badge when tasks assigned to agents are blocked" do
    nw = Cympho.R3Fixtures.northwind!()

    # NW-7's question answered puts it back to To do; the owner then blocks it and NW-5.
    {:ok, _} =
      Cympho.IssueThreadInteractions.resolve_interaction(nw.questions["Q2"], %{
        "status" => :responded,
        "resolved_by_user_id" => nw.user.id,
        "response" => "Two tiers"
      })

    for id <- ["NW-7", "NW-5"] do
      issue = Cympho.Issues.get_issue!(nw.issues[id].id)
      {:ok, _} = Cympho.Issues.transition_issue(issue, :blocked)
    end

    chips = Map.new(TeamRail.rows(nw.company.id, nw.user), &{&1.name, &1.for_you})
    badge = Cympho.OwnerAttention.unresolved_count(nw.company.id, nw.user)

    assert badge == 6
    assert chips["Priya"] == 1
    assert chips["Ada"] == 1
    assert chips |> Map.values() |> Enum.sum() == badge
  end

  describe "the unread-reply dot" do
    setup %{company: company} do
      unique = System.unique_integer([:positive])

      users =
        for name <- ["Maya", "Bo"] do
          {:ok, user} =
            Cympho.Users.create_user(%{email: "rail-#{name}-#{unique}@example.com", name: name})

          {:ok, _} =
            Cympho.Companies.create_membership(%{
              user_id: user.id,
              company_id: company.id,
              role: "member"
            })

          user
        end

      theo = Repo.get_by!(Agents.Agent, company_id: company.id, name: "Theo")
      %{users: users, theo: theo}
    end

    test "a row is unread only for the user with an unopened reply", %{
      company: company,
      users: [maya, bo],
      theo: theo
    } do
      assert [%{unread: false}] = TeamRail.rows(company.id, maya)

      chat_reply!(company, theo, maya)

      assert [%{name: "Theo", unread: true}] = TeamRail.rows(company.id, maya)
      assert [%{unread: false}] = TeamRail.rows(company.id, bo)
      assert [%{unread: false}] = TeamRail.rows(company.id, nil)

      :ok = Cympho.Chat.mark_read(company.id, theo.id, maya.id)
      assert [%{unread: false}] = TeamRail.rows(company.id, maya)
    end
  end

  # One private chat question from `user` to `agent`, answered.
  defp chat_reply!(company, agent, user) do
    {:ok, question} = Cympho.Chat.send_message(company.id, agent, user, "How is it going?")
    turn_id = Ecto.UUID.generate()
    [_] = Cympho.Chat.claim([question.id], turn_id)
    {:ok, reply} = Cympho.Chat.complete_turn(turn_id, %{body: "On track."})
    reply
  end

  describe "spending/1, the one spend read of the rail slot and Home" do
    test "the spend of the limit's window against the limit", %{company: company} do
      spend!(company, "300", "186.50")

      assert %{
               spent: spent,
               limit: limit,
               days: 30,
               percent: percent,
               used_percent: 62,
               warn_percent: 80,
               status: :on_track
             } = TeamRail.spending(company.id)

      assert Decimal.equal?(spent, Decimal.new("186.50"))
      assert Decimal.equal?(limit, Decimal.new("300"))
      assert_in_delta percent, 62.17, 0.01
      assert TeamRail.spend(company.id) == nil
    end

    test "without a limit there is no limit and no slot", %{company: company} do
      assert %{limit: nil, percent: nil, used_percent: nil} = TeamRail.spending(company.id)
      assert TeamRail.spend(company.id) == nil
    end
  end

  defp spend!(company, limit, spent) do
    %Cympho.Finances.BudgetPolicy{}
    |> Cympho.Finances.BudgetPolicy.changeset(%{
      company_id: company.id,
      scope: "company",
      period: "monthly",
      budget_limit_usd: Decimal.new(limit),
      warning_threshold_pct: Decimal.new("80.0")
    })
    |> Repo.insert!()

    Repo.insert!(%Cympho.Finances.TokenUsage{
      company_id: company.id,
      provider: "test",
      model: "test",
      input_tokens: 100,
      output_tokens: 50,
      total_tokens: 150,
      cost_usd: Decimal.new(spent)
    })
  end

  describe "N1 status and D28 working scope" do
    test "status reads Working from running runs, Paused first, Terminated for legacy rows", %{
      company: company,
      issue: issue
    } do
      theo = Repo.get_by!(Agents.Agent, company_id: company.id, name: "Theo")
      setup_run = Repo.get_by!(Run, agent_id: theo.id, issue_id: issue.id, status: "running")
      Repo.delete!(setup_run)

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, nora} =
        Agents.create_agent(%{
          name: "Nora",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      {:ok, mira} =
        Agents.create_agent(%{
          name: "Mira",
          role: :engineer,
          status: :paused,
          company_id: company.id
        })

      {:ok, gone} =
        Agents.create_agent(%{
          name: "Gone",
          role: :engineer,
          status: :terminated,
          company_id: company.id
        })

      {:ok, error_agent} =
        Agents.create_agent(%{
          name: "Error",
          role: :engineer,
          status: :error,
          company_id: company.id
        })

      running! = fn agent ->
        Repo.insert!(%Run{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: issue.id,
          status: "running",
          adapter: "claude_code",
          started_at: now
        })
      end

      Enum.each([nora, mira, error_agent], running!)
      by_name = Map.new(TeamRail.rows(company.id, nil), &{&1.name, &1})

      assert %{kind: :working, word: "Working"} = by_name[nora.name]
      assert %{kind: :stopped, word: "Paused"} = by_name[mira.name]
      assert %{kind: :stopped, word: "Stopped"} = by_name[error_agent.name]
      assert %{kind: :idle, word: "Terminated"} = by_name[gone.name]
      assert %{kind: :working, word: "Working"} = by_name["Theo"]

      running!.(gone)
      rows = TeamRail.rows(company.id, nil)
      assert %{kind: :idle, word: "Terminated"} = Enum.find(rows, &(&1.id == gone.id))
      assert Enum.count(rows, &(&1.kind == :working)) == 2
    end

    test "excludes temporary workers and counts working CEO beside a paused agent", %{
      company: company,
      issue: issue
    } do
      {:ok, ceo} =
        Agents.create_agent(%{name: "CEO", role: :ceo, status: :idle, company_id: company.id})

      {:ok, idle_engineer} =
        Agents.create_agent(%{
          name: "IdleEng",
          role: :engineer,
          status: :idle,
          company_id: company.id
        })

      variants = [
        %{config: %{"temporary" => true}},
        %{runtime_config: %{"temporary" => true}},
        %{runtime_config: %{"one_time" => true}}
      ]

      temps =
        for {flags, index} <- Enum.with_index(variants, 1) do
          {:ok, temp} =
            Agents.create_agent(
              Map.merge(flags, %{
                name: "TempBot #{index}",
                role: :engineer,
                status: :idle,
                company_id: company.id
              })
            )

          temp
        end

      {:ok, paused} =
        Agents.create_agent(%{
          name: "PausedEng",
          role: :engineer,
          status: :paused,
          company_id: company.id
        })

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      for agent <- [ceo, paused] ++ temps do
        Repo.insert!(%Run{
          company_id: company.id,
          agent_id: agent.id,
          issue_id: issue.id,
          status: "running",
          adapter: "claude_code",
          started_at: now
        })
      end

      rows = TeamRail.rows(company.id, nil)
      by_name = Map.new(rows, &{&1.name, &1})

      for temp <- temps, do: refute(Map.has_key?(by_name, temp.name))
      assert %{kind: :working, word: "Working"} = by_name[ceo.name]
      assert %{kind: :stopped, word: "Paused"} = by_name[paused.name]
      assert %{kind: :idle, word: "Idle"} = by_name[idle_engineer.name]
      assert Enum.count(rows, &(&1.kind == :working)) == 2
      assert Cympho.GoalRuns.seats_filled(company.id) == 3
    end
  end
end
