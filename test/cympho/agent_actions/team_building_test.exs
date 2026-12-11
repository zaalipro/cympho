defmodule Cympho.AgentActions.TeamBuildingTest do
  use Cympho.DataCase, async: false

  alias Cympho.{AgentActions, Agents, Comments, Companies, Issues, Wakes}
  alias Cympho.HeartbeatEngine.WakeupQueue
  alias Cympho.Orchestrator.Dispatcher
  alias Cympho.Wakes.AgentWake
  alias Cympho.GoalRuns
  alias Cympho.Adapters.MockAdapter
  import Ecto.Query
  import Cympho.GoalRunsFixtures
  import Mock

  setup do
    {:ok,
     %{
       company: company,
       agents: [ceo, cto, engineer | _],
       seed_issues: seed_issues
     }} =
      Companies.create_autonomous_company(%{
        name: "Team Build Co #{System.unique_integer([:positive])}",
        issue_prefix: "TBC",
        engineer_count: 1
      })

    issue = List.first(seed_issues)
    {:ok, issue} = Issues.checkout_issue(issue, ceo, :ceo)

    %{
      company: company,
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      issue: issue
    }
  end

  describe "spawn_agent" do
    setup [:start_heartbeat_supervisor]

    test "CEO must use an eligible idle engineer before hiring a duplicate", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Duplicate Engineer",
          "role" => "engineer"
        }
      ]

      assert {:error, {:spawn_agent_existing_capacity, :engineer, candidates}} =
               AgentActions.execute(issue, ceo, actions)

      assert candidates =~ engineer.name

      comments = Comments.list_comments(issue.id)
      assert Enum.any?(comments, &(&1.body =~ "spawn_agent rejected"))
      assert Enum.any?(comments, &(&1.body =~ "Use delegate, create_issue, or handoff"))
      assert Enum.any?(comments, &(&1.body =~ engineer.name))

      refute Enum.any?(
               Agents.list_agents_by_role(:engineer, ceo.company_id),
               &(&1.name == "Duplicate Engineer")
             )
    end

    test "CEO can hire a new engineer when existing engineers are at capacity", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      {:ok, _active} = saturate_agent(engineer)

      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Engineer Two",
          "role" => "engineer"
        }
      ]

      assert {:ok, %{results: [%{type: "spawn_agent", agent_id: new_id, role: "engineer"}]}} =
               AgentActions.execute(issue, ceo, actions)

      {:ok, hired} = Agents.get_agent(new_id)
      assert hired.role == :engineer
      assert hired.parent_id == ceo.id
      assert hired.company_id == ceo.company_id

      Cympho.AgentHeartbeat.stop_for_agent(new_id)
    end

    test "repo-delivery hires from a chat-only parent default to a repo-capable runtime profile",
         %{
           ceo: ceo,
           engineer: engineer,
           issue: issue
         } do
      {:ok, _active} = saturate_agent(engineer)

      original_default = Application.get_env(:cympho, :default_adapter)
      Application.put_env(:cympho, :default_adapter, :openai_chat)

      on_exit(fn ->
        if is_nil(original_default) do
          Application.delete_env(:cympho, :default_adapter)
        else
          Application.put_env(:cympho, :default_adapter, original_default)
        end
      end)

      {:ok, chat_ceo} = Agents.update_agent(ceo, %{adapter: :openai_chat})

      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Repo Engineer",
          "role" => "engineer"
        }
      ]

      assert {:ok, %{results: [%{type: "spawn_agent", agent_id: new_id, role: "engineer"}]}} =
               AgentActions.execute(issue, chat_ceo, actions)

      {:ok, hired} = Agents.get_agent(new_id)
      assert hired.adapter == :process
      assert hired.config["process_preset"] == "codex"
      assert hired.config["command"] == "codex"
      assert hired.runtime_config["profile_id"] == "process-codex"
      assert Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(hired)

      Cympho.AgentHeartbeat.stop_for_agent(new_id)
    end

    test "repo-delivery hire ignores text-only engineers and wakes waiting repo work",
         %{
           company: company,
           ceo: ceo,
           engineer: engineer,
           issue: issue
         } do
      {:ok, _chat_engineer} = Agents.update_agent(engineer, %{adapter: :openai_chat})

      {:ok, queued_issue} =
        Issues.create_issue(%{
          title: "Implement queued repo work",
          description: """
          Acceptance criteria: scoped repository change is implemented.
          Evidence required: PR or work product plus delivery note.
          Verification required: run a focused test.
          Definition of done: ready for CTO review.
          """,
          status: :todo,
          priority: :high,
          assigned_role: "engineer",
          company_id: company.id
        })

      assert is_nil(queued_issue.assignee_id)

      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Repo Lane Engineer",
          "role" => "engineer"
        }
      ]

      assert {:ok,
              %{
                results: [
                  %{
                    type: "spawn_agent",
                    agent_id: new_id,
                    role: "engineer",
                    assigned_count: 1,
                    wake_count: 1,
                    assigned_issue_ids: [assigned_issue_id]
                  }
                ]
              }} = AgentActions.execute(issue, ceo, actions)

      assert assigned_issue_id == queued_issue.id

      {:ok, hired} = Agents.get_agent(new_id)
      assert Cympho.AgentRuntimeCapabilities.repo_delivery_capable?(hired)

      reloaded_issue = Issues.get_issue!(queued_issue.id)
      assert reloaded_issue.assignee_id == new_id
      assert reloaded_issue.assigned_role == "engineer"
      assert reloaded_issue.status == :todo

      [wake] = Wakes.list_issue_wakes(queued_issue.id)
      assert wake.agent_id == new_id
      assert wake.reason == "manual_dispatch"
      assert wake.status == "pending"
      assert wake.metadata["source"] == "demand_backed_hire"
      assert wake.metadata["role"] == "engineer"
      assert wake.metadata["agent_id"] == new_id

      comments = Comments.list_comments(issue.id)
      assert Enum.any?(comments, &(&1.body =~ "Assigned 1 waiting issue"))
      assert Enum.any?(comments, &(&1.body =~ "queued 1 wake"))

      child_comments = Comments.list_comments(queued_issue.id)
      assert Enum.any?(child_comments, &(&1.body =~ "[handoff] Demand-backed hire assigned"))
      assert Enum.any?(child_comments, &(&1.body =~ "Repo Lane Engineer"))

      assert Enum.any?(
               child_comments,
               &(&1.body =~ "queued engineer work had no eligible repo-capable owner")
             )

      Cympho.AgentHeartbeat.stop_for_agent(new_id)
    end

    test "repo-delivery hires reject explicit text-only adapters", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      {:ok, _active} = saturate_agent(engineer)

      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Chat Engineer",
          "role" => "engineer",
          "adapter" => "openai_chat"
        }
      ]

      assert {:error, {:spawn_agent_repo_runtime_required, :engineer, "openai_chat"}} =
               AgentActions.execute(issue, ceo, actions)

      comments = Comments.list_comments(issue.id)
      assert Enum.any?(comments, &(&1.body =~ "must use a repo-capable runtime"))
      assert Enum.any?(comments, &(&1.body =~ "OpenAI Chat cannot edit files"))

      refute Enum.any?(
               Agents.list_agents_by_role(:engineer, ceo.company_id),
               &(&1.name == "Chat Engineer")
             )
    end

    test "CEO can hire a marketer for business-function work", %{ceo: ceo, issue: issue} do
      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Growth Marketer",
          "role" => "marketing"
        }
      ]

      assert {:ok, %{results: [%{type: "spawn_agent", agent_id: new_id, role: "marketer"}]}} =
               AgentActions.execute(issue, ceo, actions)

      {:ok, hired} = Agents.get_agent(new_id)
      assert hired.role == :marketer
      assert hired.title == "Marketer"
      assert hired.parent_id == ceo.id

      Cympho.AgentHeartbeat.stop_for_agent(new_id)
    end

    test "business-function hires can inherit a chat adapter from the parent", %{
      ceo: ceo,
      issue: issue
    } do
      {:ok, chat_ceo} = Agents.update_agent(ceo, %{adapter: :openai_chat})

      actions = [
        %{
          "type" => "spawn_agent",
          "name" => "Gateway Researcher",
          "role" => "researcher"
        }
      ]

      assert {:ok, %{results: [%{type: "spawn_agent", agent_id: new_id, role: "researcher"}]}} =
               AgentActions.execute(issue, chat_ceo, actions)

      {:ok, hired} = Agents.get_agent(new_id)
      assert hired.adapter == :openai_chat

      Cympho.AgentHeartbeat.stop_for_agent(new_id)
    end

    test "engineer cannot spawn an agent", %{engineer: engineer, issue: issue} do
      # Re-checkout the issue to the engineer to satisfy unresolved_current_issue?
      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, eng_issue} = Issues.checkout_issue(issue, engineer, :engineer)

      actions = [
        %{"type" => "spawn_agent", "name" => "Sneak", "role" => "engineer"}
      ]

      assert {:error, :unauthorized_action} =
               AgentActions.execute(eng_issue, engineer, actions)
    end

    test "CTO cannot spawn a CEO (rank violation)", %{cto: cto, issue: issue} do
      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, cto_issue} = Issues.checkout_issue(issue, cto, :cto)

      actions = [
        %{"type" => "spawn_agent", "name" => "Coup", "role" => "ceo"}
      ]

      assert {:error, :unauthorized_spawn} =
               AgentActions.execute(cto_issue, cto, actions)
    end
  end

  describe "seat cap during a hands-off run" do
    setup [:start_heartbeat_supervisor, :seat_run_goal]

    test "a hire below the cap succeeds and the next hire at the cap is refused as a value", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      cap = seats + 1
      _run = goal_run!(company, goal, %{max_agents: cap})

      assert {:ok, hired} =
               Agents.spawn_agent(
                 %{name: "Seat Marketer", role: :marketer, company_id: company.id},
                 ceo.id
               )

      assert GoalRuns.seats_filled(company.id) == cap

      assert {:ok, {:error, {:agent_limit_reached, ^cap, ^cap}}} =
               Repo.transaction(fn ->
                 Agents.spawn_agent(
                   %{name: "Seat Researcher", role: :researcher, company_id: company.id},
                   ceo.id
                 )
               end)

      refute Enum.any?(Agents.list_agents_by_company(company.id), &(&1.name == "Seat Researcher"))

      Cympho.AgentHeartbeat.stop_for_agent(hired.id)
    end

    test "a CEO hire is refused under a cap", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats + 3})

      assert {:ok, {:error, :ceo_hire_refused}} =
               Repo.transaction(fn ->
                 Agents.spawn_agent(
                   %{name: "Second CEO", role: :ceo, company_id: company.id},
                   ceo.id
                 )
               end)

      # An approved JSON hire names its role as a string; it is refused the same way.
      approval =
        seat_agent_hire_approval!(company, ceo, %{
          "attrs" => %{"name" => "Approved CEO", "role" => "ceo", "company_id" => company.id},
          "parent_agent_id" => ceo.id
        })

      assert {:error, :ceo_hire_refused} =
               Agents.execute_approved_hire(approval.id, approval.proposal_data)

      assert [_only_ceo] =
               Enum.filter(Agents.list_agents_by_company(company.id), &(&1.role == :ceo))
    end

    test "an approved hire at the cap is refused and creates no agent", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats})

      approval =
        seat_agent_hire_approval!(company, ceo, %{
          "attrs" => %{
            "name" => "Approved Marketer",
            "role" => "marketer",
            "company_id" => company.id
          },
          "parent_agent_id" => ceo.id
        })

      # Both persisted requester and proposal parent establish agent origin.
      assert approval.requested_by_agent_id == ceo.id
      assert approval.proposal_data["parent_agent_id"] == ceo.id

      assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
               Agents.execute_approved_hire(approval.id, approval.proposal_data)

      refute Enum.any?(
               Agents.list_agents_by_company(company.id),
               &(&1.name == "Approved Marketer")
             )

      # The proposal's parent alone keeps it an agent-requested hire.
      parent_only =
        approval |> Ecto.Changeset.change(requested_by_agent_id: nil) |> Repo.update!()

      assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
               Agents.execute_approved_hire(parent_only.id, parent_only.proposal_data)

      # The third proposal shape is read too.
      assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
               Agents.execute_approved_hire(approval.id, %{
                 "agent_params" => approval.proposal_data["attrs"],
                 "parent_agent_id" => ceo.id
               })
    end

    test "an approved hire with no parent but an agent requester stays capped", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats})

      approval =
        seat_agent_hire_approval!(company, ceo, %{
          "attrs" => %{
            "name" => "Requester Only Marketer",
            "role" => "marketer",
            "company_id" => company.id
          },
          "parent_agent_id" => nil
        })

      # The persisted requester alone makes this an agent-requested hire.
      assert approval.requested_by_agent_id == ceo.id
      assert is_nil(approval.proposal_data["parent_agent_id"])

      assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
               Agents.execute_approved_hire(approval.id, approval.proposal_data)

      refute Repo.exists?(
               from a in Cympho.Agents.Agent, where: a.board_approval_id == ^approval.id
             )

      # An id that names no approval row is not exempt either.
      assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
               Agents.execute_approved_hire(Ecto.UUID.generate(), approval.proposal_data)
    end

    test "a missing company preserves the spawn changeset error", %{
      company: company,
      ceo: ceo
    } do
      refute Cympho.BoardApprovals.governance_required?(company.id, "agent_hire")
      missing_company_id = Ecto.UUID.generate()
      refute Repo.get(Cympho.Companies.Company, missing_company_id)

      assert {:error, %Ecto.Changeset{} = changeset} =
               Agents.spawn_agent(
                 %{
                   name: "Missing Company Marketer",
                   role: :marketer,
                   company_id: missing_company_id
                 },
                 ceo.id
               )

      assert "must belong to the same company" in errors_on(changeset).created_by_agent_id
    end

    test "the cap holds after the run ends until it is acknowledged", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now,
          max_agents: seats
        })

      attrs = %{name: "Late Marketer", role: :marketer, company_id: company.id}

      assert {:error, {:agent_limit_reached, ^seats, ^seats}} = Agents.spawn_agent(attrs, ceo.id)

      run |> Ecto.Changeset.change(acknowledged_at: now) |> Repo.update!()

      assert {:ok, hired} = Agents.spawn_agent(attrs, ceo.id)

      # No cap any more: a CEO hire is allowed again, as before the run.
      assert {:ok, _second_ceo} =
               Agents.spawn_agent(
                 %{name: "Second CEO", role: :ceo, company_id: company.id},
                 ceo.id
               )

      Cympho.AgentHeartbeat.stop_for_agent(hired.id)
    end

    test "a hire during an open run works one task at a time; without a run it keeps 3", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      assert {:ok, before_run} =
               Agents.spawn_agent(
                 %{name: "Pre-run Marketer", role: :marketer, company_id: company.id},
                 ceo.id
               )

      assert before_run.max_concurrent_jobs == 3

      run = goal_run!(company, goal, %{max_agents: seats + 3})

      for status <- [:running, :paused] do
        run |> Ecto.Changeset.change(status: status) |> Repo.update!()

        assert {:ok, during_run} =
                 Agents.spawn_agent(
                   %{
                     name: "Run Researcher #{status}",
                     role: :researcher,
                     company_id: company.id,
                     max_concurrent_jobs: 8
                   },
                   ceo.id
                 )

        assert during_run.max_concurrent_jobs == 1
      end

      seat_stop_company_heartbeats(company.id)
    end

    test "an approved hire during an open run works one task at a time", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      run = goal_run!(company, goal, %{max_agents: seats + 2})

      for status <- [:running, :paused] do
        run |> Ecto.Changeset.change(status: status) |> Repo.update!()

        approval =
          seat_agent_hire_approval!(company, ceo, %{
            "attrs" => %{
              "name" => "Approved Open Run Marketer #{status}",
              "role" => "marketer",
              "company_id" => company.id,
              "max_concurrent_jobs" => 8
            },
            "parent_agent_id" => ceo.id
          })

        # Both fields make this agent-requested, never an exempt owner hire.
        assert approval.requested_by_agent_id == ceo.id
        assert approval.proposal_data["parent_agent_id"] == ceo.id
        assert {:ok, hired} = Agents.execute_approved_hire(approval.id, approval.proposal_data)
        assert hired.max_concurrent_jobs == 1
      end

      seat_stop_company_heartbeats(company.id)
    end

    test "a hire below an ended unacknowledged cap keeps its explicit job limit", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      cap = seats + 1

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now,
          max_agents: cap
        })

      assert is_nil(run.acknowledged_at)
      assert GoalRuns.seat_cap(company.id) == cap
      assert is_nil(GoalRuns.active_run(company.id))

      assert {:ok, hired} =
               Agents.spawn_agent(
                 %{
                   name: "Ended Run Marketer",
                   role: :marketer,
                   company_id: company.id,
                   max_concurrent_jobs: 7
                 },
                 ceo.id
               )

      assert hired.max_concurrent_jobs == 7
      assert GoalRuns.seats_filled(company.id) == cap
    end

    test "seat_cap/1 uses the newest run by start time, never bypassed by UUID order", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      _older_unacknowledged =
        goal_run!(company, goal, %{
          id: "ffffffff-ffff-4fff-8fff-ffffffffffff",
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now, -3600, :second),
          ended_at: DateTime.add(now, -3500, :second),
          max_agents: seats
        })

      _newer_acknowledged =
        goal_run!(company, goal, %{
          id: "00000000-0000-4000-8000-000000000001",
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now, -1800, :second),
          ended_at: DateTime.add(now, -1700, :second),
          acknowledged_at: DateTime.add(now, -1600, :second),
          max_agents: seats
        })

      assert {:ok, uncapped_hire} =
               Agents.spawn_agent(
                 %{name: "UUID Order Uncapped", role: :marketer, company_id: company.id},
                 ceo.id
               )

      Cympho.AgentHeartbeat.stop_for_agent(uncapped_hire.id)

      new_seats = seats + 1

      _newer_still_unacknowledged =
        goal_run!(company, goal, %{
          id: "00000000-0000-4000-8000-000000000002",
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(now, -60, :second),
          ended_at: DateTime.add(now, -30, :second),
          max_agents: new_seats
        })

      assert {:error, {:agent_limit_reached, ^new_seats, ^new_seats}} =
               Agents.spawn_agent(
                 %{name: "UUID Order Refused", role: :researcher, company_id: company.id},
                 ceo.id
               )
    end

    test "the owner's own new agent is counted but never refused", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats})

      assert {:ok, _owner_hire} =
               Agents.create_agent(%{name: "Owner Hire", role: :engineer, company_id: company.id})

      assert GoalRuns.seats_filled(company.id) == seats + 1

      # Above the cap an automated hire is refused with the real count, then the cap.
      filled = seats + 1

      assert {:error, {:agent_limit_reached, ^filled, ^seats}} =
               Agents.spawn_agent(
                 %{name: "Over Cap Marketer", role: :marketer, company_id: company.id},
                 ceo.id
               )
    end

    test "no hire vote opens while a run is open; after the run the vote is back", %{
      company: company,
      ceo: ceo,
      cto: cto,
      goal: goal,
      seats: seats
    } do
      {:ok, company} =
        Companies.execute_company_update(company, %{
          governance_config:
            Map.put(company.governance_config || %{}, "required_approvals", ["agent_hire"])
        })

      run = goal_run!(company, goal, %{max_agents: seats + 3})

      assert {:ok, _hired} =
               Agents.spawn_agent(
                 %{name: "Unvoted Marketer", role: :marketer, company_id: company.id},
                 ceo.id
               )

      refute Repo.exists?(
               from a in Cympho.BoardApprovals.BoardApproval,
                 where: a.company_id == ^company.id and a.category == "agent_hire"
             )

      run = run |> Ecto.Changeset.change(status: :paused) |> Repo.update!()

      assert {:ok, _paused_hire} =
               Agents.spawn_agent(
                 %{name: "Paused Researcher", role: :researcher, company_id: company.id},
                 cto.id
               )

      refute Repo.exists?(
               from a in Cympho.BoardApprovals.BoardApproval,
                 where: a.company_id == ^company.id and a.category == "agent_hire"
             )

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      ended_run =
        run
        |> Ecto.Changeset.change(
          status: :ended,
          stop_reason: :owner_stopped,
          ended_at: now
        )
        |> Repo.update!()

      assert is_nil(ended_run.acknowledged_at)
      assert GoalRuns.seat_cap(company.id) == seats + 3
      assert GoalRuns.seats_filled(company.id) == seats + 2

      # A run that is open in another company does not skip this company's vote.
      other = mission_company!()
      _other_run = goal_run!(other.company, other.goal)

      assert {:error, :pending_board_approval, approval_id} =
               Agents.spawn_agent(
                 %{name: "Voted Researcher", role: :researcher, company_id: company.id},
                 ceo.id
               )

      approval = Repo.get!(Cympho.BoardApprovals.BoardApproval, approval_id)

      assert {approval.status, approval.category, approval.company_id,
              approval.requested_by_agent_id} == {"pending", "agent_hire", company.id, ceo.id}
    end

    test "with two free seats the third spawn_agent is refused as a value and the batch still commits its seed",
         %{company: company, ceo: ceo, goal: goal, issue: issue, seats: seats} do
      cap = seats + 2
      _run = goal_run!(company, goal, %{max_agents: cap})

      actions = [
        %{"type" => "spawn_agent", "name" => "Batch Marketer", "role" => "marketer"},
        %{"type" => "spawn_agent", "name" => "Batch Researcher", "role" => "researcher"},
        %{"type" => "spawn_agent", "name" => "Batch Sales", "role" => "sales_development"},
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => [seat_initiative("Seat cap batch initiative")]
        }
      ]

      with_mock Cympho.AgentHeartbeat, [:passthrough],
        start_for_agent: fn _agent_id -> {:ok, self()} end do
        assert {:ok, %{results: [first, second, refused, seed]}} =
                 AgentActions.execute(issue, ceo, actions)

        assert %{type: "spawn_agent", agent_id: _first_id} = first
        assert %{type: "spawn_agent", agent_id: _second_id} = second

        assert refused == %{
                 type: "spawn_agent",
                 refused: "agent_limit_reached",
                 count: cap,
                 cap: cap
               }

        assert %{type: "seed_mission_issues", created: [%{issue_id: seeded_id}]} = seed
        assert Issues.get_issue!(seeded_id).goal_id == goal.id

        refute Enum.any?(Agents.list_agents_by_company(company.id), &(&1.name == "Batch Sales"))
        assert GoalRuns.seats_filled(company.id) == cap

        assert Enum.any?(
                 Comments.list_comments(issue.id),
                 &(&1.body == "Hire refused: #{cap} of #{cap} seats are filled. Reuse an agent.")
               )
      end
    end

    test "a refused hire in a planning turn is no strike: the seed commits and the CEO's count stays 0",
         %{company: company, ceo: ceo, goal: goal, issue: issue, seats: seats} do
      MockAdapter.clear()
      on_exit(fn -> MockAdapter.clear() end)

      unless Process.whereis(Cympho.OrchestratorRegistry) do
        start_supervised!({Registry, keys: :unique, name: Cympho.OrchestratorRegistry})
      end

      # Seed new work under this running run's own goal from its planning task.
      # It remains in_progress and assigned to the CEO after the action loop,
      # so part 2 must park it or roll back with :seed_planning_issue_not_parked.
      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          priority: "high",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      cap = seats + 2
      _run = goal_run!(company, goal, %{max_agents: cap, planning_issue_id: planning.id})

      # Module setup checked out `issue` to `ceo` (max_concurrent_jobs: 1);
      # release it so `ceo` can check out `planning` without hitting :agent_at_capacity.
      {:ok, _released} = Issues.force_release_issue(issue, :todo)
      {:ok, planning} = Issues.checkout_issue(planning, ceo, :ceo)
      on_exit(fn -> File.rm_rf(Cympho.Workspace.workspace_path(planning.id)) end)

      actions = [
        %{"type" => "spawn_agent", "name" => "Turn Marketer", "role" => "marketer"},
        %{"type" => "spawn_agent", "name" => "Turn Researcher", "role" => "researcher"},
        %{"type" => "spawn_agent", "name" => "Turn Sales", "role" => "sales_development"},
        %{
          "type" => "seed_mission_issues",
          "goal_id" => goal.id,
          "initiatives" => [seat_initiative("Seat cap turn initiative")]
        }
      ]

      MockAdapter.script(ceo.id, planning.id, [
        %{result: %{"content" => [%{"type" => "text", "text" => seat_actions_text(actions)}]}}
      ])

      with_mocks([
        {Cympho.Adapters, [:passthrough],
         [resolve: fn %{config: config} -> {:ok, MockAdapter, config} end]},
        {Cympho.AgentHeartbeat, [:passthrough],
         [start_for_agent: fn _agent_id -> {:ok, self()} end]}
      ]) do
        {:ok, pid} = Cympho.Orchestrator.start_and_run(planning, ceo.id)
        ref = Process.monitor(pid)

        try do
          assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
          assert reason in [:normal, :noproc]
        after
          cleanup_ref = Process.monitor(pid)
          if Process.alive?(pid), do: Process.exit(pid, :kill)
          assert_receive {:DOWN, ^cleanup_ref, :process, ^pid, _reason}, 5_000
        end
      end

      # A rolled-back batch would count one strike here (orchestrator.ex:1834-1892).
      assert Repo.get!(Cympho.Agents.Agent, ceo.id).no_progress_failure_count == 0

      latest_run =
        Repo.one!(
          from r in Cympho.HeartbeatEngine.Run,
            where: r.issue_id == ^planning.id,
            order_by: [desc: r.inserted_at],
            limit: 1
        )

      assert latest_run.status == "completed"

      reloaded_planning = Issues.get_issue!(planning.id)
      assert reloaded_planning.status == :blocked
      assert is_nil(reloaded_planning.assignee_id)
      assert reloaded_planning.monitor_state["decomposition_parked"] == true

      assert Enum.any?(
               Comments.list_comments(planning.id),
               &(&1.body == "Hire refused: #{cap} of #{cap} seats are filled. Reuse an agent.")
             )

      assert GoalRuns.seats_filled(company.id) == cap

      assert Repo.exists?(
               from i in Cympho.Issues.Issue,
                 where: i.goal_id == ^goal.id and i.title == "Seat cap turn initiative"
             )
    end

    test "a CEO hire under a cap stays a contract error and rolls the batch back", %{
      company: company,
      ceo: ceo,
      goal: goal,
      issue: issue,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats + 3})

      body = "Earlier write before refused CEO hire #{System.unique_integer([:positive])}"

      assert {:error, {:spawn_agent_failed, :ceo_hire_refused}} =
               AgentActions.execute(issue, ceo, [
                 %{"type" => "comment", "body" => body},
                 %{"type" => "spawn_agent", "name" => "Shadow CEO", "role" => "ceo"}
               ])

      refute Enum.any?(Comments.list_comments(issue.id), &(&1.body == body))
      refute Enum.any?(Agents.list_agents_by_company(company.id), &(&1.name == "Shadow CEO"))
    end

    test "a refusal above the cap names the filled seats first, then the cap, in one system comment",
         %{company: company, ceo: ceo, goal: goal, issue: issue, seats: seats} do
      _run = goal_run!(company, goal, %{max_agents: seats})

      # The owner's own hire is never refused, so the seats can exceed the cap.
      {:ok, _owner_hire} =
        Agents.create_agent(%{
          name: "Owner Analyst",
          role: :researcher,
          company_id: company.id,
          adapter: :claude_code
        })

      assert {:ok, %{results: [refused]}} =
               AgentActions.execute(issue, ceo, [
                 %{"type" => "spawn_agent", "name" => "Over Cap Marketer", "role" => "marketer"}
               ])

      assert refused == %{
               type: "spawn_agent",
               refused: "agent_limit_reached",
               count: seats + 1,
               cap: seats
             }

      assert [%{author_type: "system"}] =
               Enum.filter(
                 Comments.list_comments(issue.id),
                 &(&1.body ==
                     "Hire refused: #{seats + 1} of #{seats} seats are filled. Reuse an agent.")
               )
    end
  end

  describe "approved hire through BoardApprovals" do
    setup [:start_heartbeat_supervisor, :seat_run_goal]

    test "with no run it hires through execute_approved_hire, with a heartbeat", %{
      company: company,
      ceo: ceo
    } do
      approval = seat_hire_approval!(company, ceo, "Approved Designer")

      try do
        assert {:ok, hired} = Cympho.BoardApprovals.execute_approved_action(approval)

        assert hired.board_approval_id == approval.id
        assert hired.created_by_agent_id == ceo.id
        assert {:ok, _pid} = Cympho.AgentHeartbeat.whereis(hired.id)

        assert Repo.exists?(
                 from e in Cympho.BoardApprovals.BoardApprovalEffect,
                   where: e.board_approval_id == ^approval.id
               )
      after
        seat_stop_company_heartbeats(company.id)
      end
    end

    test "at the seat cap it is refused and the approval stays unexecuted", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats})
      approval = seat_hire_approval!(company, ceo, "Capped Approved Marketer")

      try do
        assert {:error, {:agent_limit_reached, ^seats, ^seats}} =
                 Cympho.BoardApprovals.execute_approved_action(approval)

        refute Enum.any?(
                 Agents.list_agents_by_company(company.id),
                 &(&1.name == "Capped Approved Marketer")
               )

        refute Repo.exists?(
                 from e in Cympho.BoardApprovals.BoardApprovalEffect,
                   where: e.board_approval_id == ^approval.id
               )
      after
        seat_stop_company_heartbeats(company.id)
      end
    end

    test "below the seat cap it hires with one job and a heartbeat", %{
      company: company,
      ceo: ceo,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats + 1})

      approval =
        seat_agent_hire_approval!(company, ceo, %{
          "attrs" => %{
            "name" => "Under-cap Approved Marketer",
            "role" => "marketer",
            "company_id" => company.id,
            "max_concurrent_jobs" => 7
          },
          "parent_agent_id" => ceo.id
        })

      assert approval.requested_by_agent_id == ceo.id

      try do
        assert {:ok, hired} = Cympho.BoardApprovals.execute_approved_action(approval)

        assert hired.max_concurrent_jobs == 1
        assert hired.board_approval_id == approval.id
        assert hired.created_by_agent_id == ceo.id
        assert {:ok, _pid} = Cympho.AgentHeartbeat.whereis(hired.id)
        assert GoalRuns.seats_filled(company.id) == seats + 1

        assert Repo.exists?(
                 from e in Cympho.BoardApprovals.BoardApprovalEffect,
                   where: e.board_approval_id == ^approval.id
               )
      after
        seat_stop_company_heartbeats(company.id)
      end
    end

    test "when the agent already exists without a durable effect it returns :ok without failing or auditing",
         %{company: company, ceo: ceo} do
      approval = seat_hire_approval!(company, ceo, "Already Hired Marketer")

      try do
        assert {:ok, existing} = Cympho.BoardApprovals.execute_approved_action(approval)
        assert existing.board_approval_id == approval.id
        assert {:ok, heartbeat_pid} = Cympho.AgentHeartbeat.whereis(existing.id)

        assert {1, _} =
                 Repo.delete_all(
                   from e in Cympho.BoardApprovals.BoardApprovalEffect,
                     where: e.board_approval_id == ^approval.id
                 )

        require Mock
        parent = self()

        Mock.with_mock Cympho.GovernanceAuditLogs, [:passthrough],
          log_action: fn action_type, actor, decision, opts ->
            send(parent, {:audit_action, action_type})
            :meck.passthrough([action_type, actor, decision, opts])
          end do
          assert :ok == Cympho.BoardApprovals.execute_approved_action(approval)
        end

        refute_received {:audit_action, "agent_hire_failed"}
        refute_received {:audit_action, "agent_hire_executed"}

        assert [only_agent] =
                 Enum.filter(
                   Agents.list_agents_by_company(company.id),
                   &(&1.name == "Already Hired Marketer")
                 )

        assert only_agent.id == existing.id
        assert only_agent.board_approval_id == approval.id
        assert {:ok, ^heartbeat_pid} = Cympho.AgentHeartbeat.whereis(existing.id)

        assert Repo.exists?(
                 from e in Cympho.BoardApprovals.BoardApprovalEffect,
                   where: e.board_approval_id == ^approval.id
               )
      after
        seat_stop_company_heartbeats(company.id)
      end
    end

    test "the owners governed hire executes through BoardApprovals at a full cap", %{
      company: company,
      goal: goal,
      seats: seats
    } do
      _run = goal_run!(company, goal, %{max_agents: seats})

      {:ok, company} =
        Companies.execute_company_update(company, %{
          governance_config: %{"required_approvals" => ["agent_hire"]}
        })

      assert Cympho.BoardApprovals.governance_required?(company.id, "agent_hire")

      try do
        assert {:error, :pending_board_approval, approval_id} =
                 Agents.create_agent(%{
                   name: "Governed Owner Marketer",
                   role: :marketer,
                   company_id: company.id,
                   max_concurrent_jobs: 7
                 })

        approval = Repo.get!(Cympho.BoardApprovals.BoardApproval, approval_id)
        assert approval.status == "pending"
        assert is_nil(approval.proposal_data["parent_agent_id"])
        assert is_nil(approval.requested_by_agent_id)
        approval = approval |> Ecto.Changeset.change(status: "approved") |> Repo.update!()

        assert {:ok, hired} = Cympho.BoardApprovals.execute_approved_action(approval)
        assert hired.board_approval_id == approval.id
        assert hired.max_concurrent_jobs == 7
        assert {:ok, _pid} = Cympho.AgentHeartbeat.whereis(hired.id)
        assert GoalRuns.seats_filled(company.id) == seats + 1

        assert Repo.exists?(
                 from e in Cympho.BoardApprovals.BoardApprovalEffect,
                   where: e.board_approval_id == ^approval.id
               )
      after
        seat_stop_company_heartbeats(company.id)
      end
    end
  end

  describe "delegate" do
    test "CEO can delegate an issue to an engineer", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      actions = [
        %{
          "type" => "delegate",
          "to_agent_id" => engineer.id,
          "reason" =>
            "Acceptance criteria: implement the scoped module change without expanding the parent issue. Evidence required: code diff or work product plus delivery note. Verification required: focused module test or named blocker. Definition of done: ready for CTO review with evidence and risk named."
        }
      ]

      assert {:ok, %{results: [%{type: "delegate", to_agent_id: target}]}} =
               AgentActions.execute(issue, ceo, actions)

      assert target == engineer.id

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.assignee_id == engineer.id
      assert reloaded.assigned_role == "engineer"
      assert reloaded.status == :todo
      original_description = String.trim(issue.description || "")
      assert original_description != ""
      assert reloaded.description =~ original_description
      assert reloaded.description =~ "## Manager delegation brief"
      assert reloaded.description =~ "From: #{ceo.name} (ceo)"
      assert reloaded.description =~ "To: #{engineer.name} (engineer)"
      assert reloaded.description =~ "Directive:"
      assert reloaded.description =~ "Acceptance criteria: implement the scoped module change"

      [wake] = pending_wakes(engineer.id, "manager_directive")
      assert wake.metadata["reason"] =~ "Acceptance criteria"
      assert wake.metadata["from_agent_id"] == ceo.id
    end

    test "CEO cannot delegate a thin issue directly to an engineer", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      actions = [
        %{
          "type" => "delegate",
          "to_agent_id" => engineer.id,
          "reason" => "You know this part; please take it."
        }
      ]

      assert {:error,
              {:delegate_delivery_brief_too_thin, :engineer, next_prompt, missing, scaffold}} =
               AgentActions.execute(issue, ceo, actions)

      assert next_prompt =~ "Acceptance criteria"
      assert "Acceptance criteria" in missing
      assert scaffold =~ "Delivery goal:"

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.assignee_id == ceo.id
      assert reloaded.assigned_role == "ceo"

      comments = Comments.list_comments(issue.id)

      assert Enum.any?(comments, fn comment ->
               comment.author_type == "system" and
                 String.contains?(comment.body, "delegate rejected") and
                 String.contains?(comment.body, "directive is too thin") and
                 String.contains?(comment.body, "Repair scaffold")
             end)

      assert pending_wakes(engineer.id, "manager_directive") == []
    end

    test "short target ids are rejected without crashing", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      short_id = String.slice(engineer.id, 0, 8)

      actions = [
        %{
          "type" => "delegate",
          "to_agent_id" => short_id,
          "reason" =>
            "Acceptance criteria: implement the scoped module change without expanding the parent issue. Evidence required: code diff or work product plus delivery note. Verification required: focused module test or named blocker. Definition of done: ready for CTO review with evidence and risk named."
        }
      ]

      assert {:error, {:invalid_agent_target_id, "delegate", ^short_id}} =
               AgentActions.execute(issue, ceo, actions)

      reloaded = Issues.get_issue!(issue.id)
      assert reloaded.assignee_id == ceo.id
      assert reloaded.assigned_role == "ceo"

      comments = Comments.list_comments(issue.id)

      assert Enum.any?(comments, fn comment ->
               comment.author_type == "system" and
                 String.contains?(comment.body, "delegate rejected") and
                 String.contains?(comment.body, "full agent UUID")
             end)

      assert pending_wakes(engineer.id, "manager_directive") == []
    end

    test "engineer cannot delegate (governance role required)", %{
      engineer: engineer,
      cto: cto,
      issue: issue
    } do
      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, eng_issue} = Issues.checkout_issue(issue, engineer, :engineer)

      actions = [
        %{"type" => "delegate", "to_agent_id" => cto.id, "reason" => "you do it"}
      ]

      assert {:error, :unauthorized_action} =
               AgentActions.execute(eng_issue, engineer, actions)
    end

    test "rejects equal-rank delegation", %{ceo: ceo, issue: issue} do
      # Create a peer CEO (rank 5 = rank 5, not strictly outranked).
      {:ok, peer_ceo} =
        Agents.create_agent(%{
          name: "Peer CEO",
          role: :ceo,
          status: :idle,
          company_id: ceo.company_id
        })

      actions = [
        %{"type" => "delegate", "to_agent_id" => peer_ceo.id, "reason" => "share work"}
      ]

      assert {:error, :delegate_rank_violation} =
               AgentActions.execute(issue, ceo, actions)
    end
  end

  describe "escalate" do
    test "engineer escalation blocks issue and wakes parent", %{
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      # Set CTO as engineer's parent so the escalation has a target.
      {:ok, engineer} = Agents.update_agent(engineer, %{parent_id: cto.id})

      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, eng_issue} = Issues.checkout_issue(issue, engineer, :engineer)

      actions = [
        %{
          "type" => "escalate",
          "reason" => escalation_reason(),
          "to_role" => "cto"
        }
      ]

      assert {:ok, %{results: [%{type: "escalate", to_agent_id: target}]}} =
               AgentActions.execute(eng_issue, engineer, actions)

      assert target == cto.id

      reloaded = Issues.get_issue!(eng_issue.id)
      assert reloaded.status == :blocked
      assert reloaded.assigned_role == "cto"
      assert reloaded.assignee_id == cto.id

      [wake] = pending_wakes(cto.id, "escalation_from_subordinate")
      assert wake.metadata["from_agent_id"] == engineer.id
      assert wake.metadata["reason"] =~ "Cause:"
      assert Dispatcher.runnable_candidate?(reloaded)

      :ok = WakeupQueue.consume_for(cto.id, reloaded.id)
      refute Dispatcher.runnable_candidate?(Issues.get_issue!(reloaded.id))

      # CEO is unaffected.
      assert pending_wakes(ceo.id, "escalation_from_subordinate") == []
    end

    test "thin escalation is rejected before blocking the issue", %{
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      {:ok, engineer} = Agents.update_agent(engineer, %{parent_id: cto.id})

      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, eng_issue} = Issues.checkout_issue(issue, engineer, :engineer)

      actions = [
        %{
          "type" => "escalate",
          "reason" => "Spec conflicts.",
          "to_role" => "cto"
        }
      ]

      assert {:error, {:escalation_reason_too_thin, missing, scaffold}} =
               AgentActions.execute(eng_issue, engineer, actions)

      assert "Needs" in missing
      assert "Current state" in missing
      assert "Next decision" in missing
      assert scaffold =~ "Current escalation: Spec conflicts."
      assert scaffold =~ "Restart packet:"

      reloaded = Issues.get_issue!(eng_issue.id)
      assert reloaded.status == :in_progress
      assert reloaded.assignee_id == engineer.id
      assert reloaded.assigned_role == "engineer"

      comments = Comments.list_comments(eng_issue.id)

      assert Enum.any?(comments, fn comment ->
               comment.author_type == "system" and
                 String.contains?(comment.body, "escalate rejected") and
                 String.contains?(comment.body, "escalation reason is too thin") and
                 String.contains?(comment.body, "Repair scaffold")
             end)

      assert pending_wakes(cto.id, "escalation_from_subordinate") == []
    end

    test "CEO cannot escalate (no supervisor)", %{ceo: ceo, issue: issue} do
      actions = [%{"type" => "escalate", "reason" => "give up"}]

      assert {:error, :no_supervisor_to_escalate} =
               AgentActions.execute(issue, ceo, actions)
    end

    test "engineer with no parent escalates to company CEO", %{
      ceo: ceo,
      engineer: engineer,
      issue: issue
    } do
      {:ok, engineer} = Agents.update_agent(engineer, %{parent_id: nil})

      {:ok, _} = Issues.force_release_issue(issue, :todo)
      {:ok, eng_issue} = Issues.checkout_issue(issue, engineer, :engineer)

      actions = [%{"type" => "escalate", "reason" => escalation_reason()}]

      assert {:ok, %{results: [%{type: "escalate", to_agent_id: target}]}} =
               AgentActions.execute(eng_issue, engineer, actions)

      assert target == ceo.id
    end
  end

  describe "Wakes helpers" do
    test "wake_for_escalation persists with the right reason", %{cto: cto, issue: issue} do
      assert {:ok, wake} =
               Wakes.wake_for_escalation(cto.id, issue.id, %{
                 "from_agent_id" => "abc",
                 "reason" => "test"
               })

      assert wake.reason == "escalation_from_subordinate"
      assert wake.metadata["reason"] == "test"
    end

    test "wake_for_manager_directive persists with the right reason", %{
      engineer: engineer,
      issue: issue
    } do
      assert {:ok, wake} =
               Wakes.wake_for_manager_directive(engineer.id, issue.id, %{
                 "from_agent_id" => "abc"
               })

      assert wake.reason == "manager_directive"
    end

    test "wake_for_no_agent_for_role persists with the right reason", %{ceo: ceo, issue: issue} do
      assert {:ok, wake} =
               Wakes.wake_for_no_agent_for_role(ceo.id, issue.id, %{
                 "missing_role" => "engineer"
               })

      assert wake.reason == "no_agent_for_role"
      assert wake.metadata["missing_role"] == "engineer"
    end
  end

  ## helpers

  defp saturate_agent(agent) do
    Issues.create_issue(%{
      title: "Saturate #{agent.name}",
      description: "Consumes the existing agent slot for capacity-sensitive hire tests.",
      status: :in_progress,
      priority: :medium,
      company_id: agent.company_id,
      assignee_id: agent.id,
      assigned_role: to_string(agent.role)
    })
  end

  defp pending_wakes(agent_id, reason) do
    Repo.all(
      from w in AgentWake,
        where: w.agent_id == ^agent_id and w.reason == ^reason and w.status == "pending"
    )
  end

  defp start_heartbeat_supervisor(_context) do
    case start_supervised({Cympho.AgentHeartbeat.Supervisor, []}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    case start_supervised({Registry, keys: :unique, name: Cympho.AgentHeartbeat.Registry}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    :ok
  end

  defp escalation_reason do
    """
    Cause: spec conflicts with itself and cannot be resolved at engineer authority.
    Attempted fix: reviewed the issue description and checked the implementation constraints.
    Needs: CTO chooses the correct interpretation or cuts scope.
    Current state: implementation is paused before code changes.
    Next decision: CTO decides which requirement wins.
    Restart packet: resume from the conflicting spec lines and either update scope or delegate a clarified implementation.
    """
    |> String.trim()
  end

  defp seat_run_goal(%{company: company}) do
    on_exit(fn -> seat_stop_company_heartbeats(company.id) end)
    goal = Repo.get_by!(Cympho.Goals.Goal, company_id: company.id, goal_type: :mission)

    %{goal: goal, seats: GoalRuns.seats_filled(company.id)}
  end

  defp seat_stop_company_heartbeats(company_id) do
    agents = Repo.all(from a in Cympho.Agents.Agent, where: a.company_id == ^company_id)

    Enum.each(agents, fn agent ->
      case Cympho.AgentHeartbeat.whereis(agent.id) do
        {:ok, pid} ->
          ref = Process.monitor(pid)
          Cympho.AgentHeartbeat.stop_for_agent(agent.id)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

        :error ->
          :ok
      end
    end)
  end

  defp seat_agent_hire_approval!(company, requester, proposal_data) do
    %Cympho.BoardApprovals.BoardApproval{}
    |> Cympho.BoardApprovals.BoardApproval.changeset(%{
      title: "Agent-requested seat hire",
      category: "agent_hire",
      status: "approved",
      company_id: company.id,
      requested_by_agent_id: requester.id,
      proposal_data: proposal_data,
      review_deadline: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    })
    |> Repo.insert!()
  end

  defp seat_initiative(title) do
    %{
      "title" => title,
      "description" =>
        "Context: activation drops before the aha moment.\nDefinition of done: onboarding path is ready for CTO spec review.\nEvidence to inspect: activation baseline, proposed funnel, and owner-facing success signal.",
      "role" => "product_manager",
      "priority" => "high"
    }
  end

  defp seat_actions_text(actions) do
    """
    Two specialists join and the next initiative is seeded.

    ```cympho-actions
    #{Jason.encode!(%{"actions" => actions})}
    ```
    """
  end

  defp seat_hire_approval!(company, parent, name) do
    seat_agent_hire_approval!(company, parent, %{
      "attrs" => %{"name" => name, "role" => "marketer", "company_id" => company.id},
      "parent_agent_id" => parent.id
    })
  end
end
