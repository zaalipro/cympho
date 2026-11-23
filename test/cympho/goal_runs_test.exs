defmodule Cympho.GoalRunsTest do
  use Cympho.DataCase, async: false

  import Cympho.GoalRunsFixtures

  alias Cympho.Agents
  alias Cympho.Agents.Agent
  alias Cympho.Comments.Comment
  alias Cympho.Companies
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.Goals
  alias Cympho.Goals.Goal
  alias Cympho.HeartbeatEngine
  alias Cympho.Issues.Issue

  setup do
    mission_company!()
  end

  describe "lookups" do
    test "HeartbeatEngine.count_goal_runs_since/2 counts started agent runs on the goal's tasks",
         %{company: company, project: project, goal: goal, cto: cto} do
      since = DateTime.add(now(), -600, :second)
      task = goal_task!(company, goal)
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      foreign_agent =
        Repo.insert!(%Cympho.Agents.Agent{
          company_id: foreign_company.id,
          name: "Foreign Eng",
          role: :engineer,
          adapter: :claude_code
        })

      # Historical cross-company link bypassing Issue.changeset/2 company check
      foreign_task =
        Repo.insert!(%Cympho.Issues.Issue{
          company_id: foreign_company.id,
          goal_id: goal.id,
          status: :todo,
          title: "Foreign"
        })

      assert HeartbeatEngine.count_goal_runs_since(goal.id, since) == 0

      agent_run!(cto, task, %{started_at: since})
      agent_run!(cto, task, %{started_at: DateTime.add(since, 60, :second)})
      agent_run!(cto, task, %{status: "failed", started_at: DateTime.add(since, 120, :second)})
      agent_run!(cto, planning, %{started_at: DateTime.add(since, 180, :second)})

      agent_run!(cto, task, %{
        status: "running",
        started_at: DateTime.add(since, 240, :second),
        completed_at: nil
      })

      agent_run!(cto, task, %{status: "pending", started_at: nil, completed_at: nil})
      agent_run!(cto, task, %{started_at: DateTime.add(since, -60, :second)})
      agent_run!(cto, other_task, %{started_at: DateTime.add(since, 60, :second)})
      agent_run!(foreign_agent, foreign_task, %{started_at: DateTime.add(since, 60, :second)})

      agent_run!(foreign_agent, task, %{
        company_id: foreign_company.id,
        started_at: DateTime.add(since, 60, :second)
      })

      agent_run!(cto, foreign_task, %{
        company_id: company.id,
        started_at: DateTime.add(since, 60, :second)
      })

      assert HeartbeatEngine.count_goal_runs_since(goal.id, since) == 5
    end

    test "active_run/2 and running_run/1 find the company's open run",
         %{company: company, goal: goal} do
      assert GoalRuns.active_run(company.id) == nil
      assert GoalRuns.active_run(nil) == nil

      _ended =
        goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})

      assert GoalRuns.active_run(company.id) == nil

      paused = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      id = paused.id

      assert %GoalRun{id: ^id, goal: %Goal{}} =
               GoalRuns.active_run(company.id, preload: [:goal])

      assert GoalRuns.running_run(company.id) == nil

      {1, _} = Repo.update_all(from(r in GoalRun, where: r.id == ^id), set: [status: :running])
      assert %GoalRun{id: ^id} = GoalRuns.running_run(company.id)
    end

    test "company-scoped lookups do not return another company's runs or CEO",
         %{company: company, goal: goal} do
      unique = System.unique_integer([:positive])

      {:ok, other_company} =
        Companies.create_company(%{name: "Empty Co #{unique}", slug: "empty-co-#{unique}"})

      run = goal_run!(company, goal)

      assert GoalRuns.active_run(other_company.id) == nil
      assert GoalRuns.running_run(other_company.id) == nil
      assert GoalRuns.seat_cap(other_company.id) == nil
      assert GoalRuns.ceo(other_company.id) == {:error, :not_found}

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :ended, stop_reason: :deadline, ended_at: now()]
        )

      assert GoalRuns.ended_unacknowledged(other_company.id) == []
    end

    test "latest_run/2 picks the newest start even when it ended and was inserted earlier",
         %{company: company, goal: goal} do
      t = now()

      _older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -30, :second)
        })

      _acknowledged =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :stalled,
          started_at: DateTime.add(t, -9_000, :second),
          ended_at: DateTime.add(t, -8_000, :second),
          acknowledged_at: DateTime.add(t, -7_000, :second),
          inserted_at: DateTime.add(t, -45, :second)
        })

      newer =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -60, :second),
          ended_at: DateTime.add(t, -30, :second),
          inserted_at: DateTime.add(t, -60, :second)
        })

      assert GoalRuns.latest_run(goal.id).id == newer.id
      assert %GoalRun{goal: %Goal{}} = GoalRuns.latest_run(goal.id, preload: [:goal])
      assert GoalRuns.latest_run(Ecto.UUID.generate()) == nil
    end

    test "latest_run/2 breaks equal start times by newest inserted_at",
         %{company: company, goal: goal} do
      t = now()

      _older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -3_600, :second)
        })

      newer =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -1_800, :second)
        })

      assert GoalRuns.latest_run(goal.id).id == newer.id
    end

    test "ended_unacknowledged/1 lists all matching goals by newest end, with goals preloaded",
         %{company: company, goal: goal} do
      t = now()

      older =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -7_200, :second)
        })

      {:ok, other_goal} = Goals.create_goal(%{title: "Other mission", company_id: company.id})

      later_ended =
        goal_run!(company, other_goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: DateTime.add(t, -10_800, :second),
          ended_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -10_800, :second)
        })

      _acknowledged =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :stalled,
          started_at: DateTime.add(t, -9_000, :second),
          ended_at: DateTime.add(t, -8_000, :second),
          acknowledged_at: DateTime.add(t, -7_000, :second)
        })

      _running = goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})

      assert [%GoalRun{goal: %Goal{}} = first, %GoalRun{goal: %Goal{}} = second] =
               GoalRuns.ended_unacknowledged(company.id)

      assert [first.id, second.id] == [later_ended.id, older.id]
      assert [first.goal.id, second.goal.id] == [other_goal.id, goal.id]
    end

    test "seat_cap/1 follows the newest run until it is acknowledged; running_max_agents/0 lists running runs",
         %{company: company, goal: goal} do
      assert GoalRuns.seat_cap(company.id) == nil
      t = now()

      {:ok, older_goal} = Goals.create_goal(%{title: "Older mission", company_id: company.id})

      _older =
        goal_run!(company, older_goal, %{
          status: :ended,
          stop_reason: :deadline,
          max_agents: 9,
          started_at: DateTime.add(t, -7_200, :second),
          ended_at: DateTime.add(t, -3_600, :second),
          inserted_at: DateTime.add(t, -30, :second)
        })

      run =
        goal_run!(company, goal, %{
          max_agents: 5,
          started_at: DateTime.add(t, -60, :second),
          inserted_at: DateTime.add(t, -60, :second)
        })

      assert GoalRuns.seat_cap(company.id) == 5
      assert GoalRuns.running_max_agents()[company.id] == 5

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :paused, paused_at: now()]
        )

      assert GoalRuns.seat_cap(company.id) == 5
      refute Map.has_key?(GoalRuns.running_max_agents(), company.id)

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id),
          set: [status: :ended, stop_reason: :deadline, ended_at: now()]
        )

      assert GoalRuns.seat_cap(company.id) == 5

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: [acknowledged_at: now()])

      assert GoalRuns.seat_cap(company.id) == nil
    end

    test "checks_late?/2 is true for an open run whose last check is over 15 minutes old" do
      at = ~U[2026-11-13 12:00:00Z]

      run = %GoalRun{
        status: :running,
        started_at: ~U[2026-11-13 09:00:00Z],
        last_ticked_at: ~U[2026-11-13 11:50:00Z]
      }

      refute GoalRuns.checks_late?(run, at)
      assert GoalRuns.checks_late?(%{run | last_ticked_at: ~U[2026-11-13 11:44:00Z]}, at)
      assert GoalRuns.checks_late?(%{run | last_ticked_at: nil}, at)

      refute GoalRuns.checks_late?(
               %{run | last_ticked_at: nil, started_at: DateTime.add(at, -60, :second)},
               at
             )

      refute GoalRuns.checks_late?(%{run | last_ticked_at: DateTime.add(at, -900, :second)}, at)

      assert GoalRuns.checks_late?(
               %{run | status: :paused, last_ticked_at: ~U[2026-11-13 11:00:00Z]},
               at
             )

      refute GoalRuns.checks_late?(
               %{run | status: :ended, last_ticked_at: ~U[2026-11-13 11:00:00Z]},
               at
             )
    end

    test "memory_denied?/1 is true only for a memory denial under 10 minutes old" do
      assert GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_low,
               last_denial_age_ms: 30_000
             })

      assert GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_unknown,
               last_denial_age_ms: 600_000
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :host_memory_low,
               last_denial_age_ms: 600_001
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :local_slots_exhausted,
               last_denial_age_ms: 1_000
             })

      refute GoalRuns.memory_denied?(%{
               last_denial_reason: :admission_unavailable,
               last_denial_age_ms: nil
             })
    end

    test "subscribe/1 receives the company's goal run messages", %{company: company} do
      assert :ok = GoalRuns.subscribe(company.id)
      Cympho.PubSubGuard.company_broadcast(company.id, "goal_runs", {:goal_run_changed, "x"})
      assert_receive {:goal_run_changed, "x"}
    end

    test "ceo/1 picks the oldest live CEO and ignores terminated or pending-approval CEOs",
         %{company: company, ceo: ceo} do
      assert GoalRuns.ceo(nil) == {:error, :not_found}
      assert {:ok, %Agent{id: found_id}} = GoalRuns.ceo(company.id)
      assert found_id == ceo.id

      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert GoalRuns.ceo(company.id) == {:error, :not_found}

      _pending_gov =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Pending CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :paused,
          governance_status: "pending_approval"
        })

      _pending_status =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Pending Status CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :pending_approval,
          governance_status: "active"
        })

      _gov_terminated =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Gov Term CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "terminated"
        })

      assert GoalRuns.ceo(company.id) == {:error, :not_found}

      {1, _} = Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :paused])

      _backup =
        Repo.insert!(%Agent{
          company_id: company.id,
          name: "Backup CEO",
          role: :ceo,
          adapter: :claude_code,
          status: :idle,
          governance_status: "active",
          inserted_at: DateTime.add(ceo.inserted_at, 10, :second)
        })

      assert {:ok, %Agent{id: live_id}} = GoalRuns.ceo(company.id)
      assert live_id == ceo.id
    end

    test "usage/1 counts goal spend and goal agent runs since the start, and seats",
         %{company: company, project: project, goal: goal, cto: cto} do
      t = now()
      run = goal_run!(company, goal, %{started_at: DateTime.add(t, -600, :second)})
      task = goal_task!(company, goal)

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)

      spend!(task, cto, "12.50")
      spend!(task, cto, "0.75")
      spend!(other_task, cto, "40")
      before = spend!(task, cto, "99")

      {1, _} =
        Repo.update_all(from(u in TokenUsage, where: u.id == ^before.id),
          set: [inserted_at: DateTime.add(t, -3_600, :second)]
        )

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical usage belonging to another company but linked to this goal.
      Repo.insert!(%TokenUsage{
        company_id: foreign_company.id,
        goal_id: goal.id,
        provider: "claude_code",
        model: "unknown",
        cost_usd: Decimal.new("99"),
        inserted_at: DateTime.add(run.started_at, 1, :second)
      })

      agent_run!(cto, task, %{started_at: DateTime.add(t, -300, :second)})
      agent_run!(cto, task, %{started_at: DateTime.add(t, -3_600, :second)})

      usage = GoalRuns.usage(run)
      assert Decimal.eq?(usage.spent, Decimal.new("13.25"))
      assert usage.runs == 1
      assert usage.seats == 4
    end

    test "usage/1 is zero for a run with nothing recorded", %{company: company, goal: goal} do
      usage = GoalRuns.usage(goal_run!(company, goal))
      assert Decimal.eq?(usage.spent, Decimal.new("0"))
      assert usage.runs == 0
    end

    test "seats_filled/1 leaves out the CEO, terminated agents and temporary agents",
         %{company: company} do
      assert GoalRuns.seats_filled(company.id) == 4

      for attrs <- [
            %{name: "Gone", status: :terminated},
            %{name: "Voted out", governance_status: "terminated"},
            %{name: "Swarm worker", config: %{"temporary" => true}},
            %{name: "Temporary worker", runtime_config: %{"temporary" => true}},
            %{name: "One-time worker", runtime_config: %{"one_time" => true}},
            %{name: "Second CEO", role: :ceo},
            %{name: "New hire"}
          ] do
        {:ok, _agent} =
          Agents.create_agent(Map.merge(%{role: :engineer, company_id: company.id}, attrs))
      end

      assert GoalRuns.seats_filled(company.id) == 5
    end

    test "task_counts/1 counts goal work by status and leaves out planning tasks",
         %{company: company, project: project} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Counted", company_id: company.id, project_id: project.id})

      goal_task!(company, goal, %{status: :todo, origin_type: "agent_action"})

      for status <- [:todo, :in_progress, :blocked, :done, :in_review, :backlog, :cancelled] do
        goal_task!(company, goal, %{status: status})
      end

      goal_task!(company, goal, %{status: :todo, origin_type: "backlog_planner"})

      assert GoalRuns.task_counts(goal.id) == %{
               backlog: 1,
               todo: 2,
               in_progress: 1,
               in_review: 1,
               blocked: 1,
               done: 1,
               cancelled: 1,
               open: 6
             }
    end

    test "recent_initiatives/2 lists goal work with no parent, newest first",
         %{company: company, project: project, cto: cto} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Initiatives", company_id: company.id, project_id: project.id})

      first =
        company
        |> goal_task!(goal, %{assignee_id: cto.id, origin_type: "onboarding"})
        |> backdate!(300)

      second = company |> goal_task!(goal) |> backdate!(200)
      third = company |> goal_task!(goal) |> backdate!(100)
      _child = goal_task!(company, goal, %{parent_id: first.id})
      _planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      assert Enum.map(GoalRuns.recent_initiatives(goal.id, 2), & &1.id) == [third.id, second.id]

      assert [_, _, %Issue{id: first_id, assignee: %Agent{id: assignee_id}}] =
               GoalRuns.recent_initiatives(goal.id, 10)

      assert first_id == first.id
      assert assignee_id == cto.id
    end

    test "task_counts/1 and recent_initiatives/2 ignore historical issues from another company",
         %{company: company, project: project} do
      {:ok, goal} =
        Goals.create_goal(%{title: "Isolated", company_id: company.id, project_id: project.id})

      own_task = goal_task!(company, goal, %{status: :todo})
      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical cross-company link bypassing Issue.changeset/2 company check
      Repo.insert!(%Issue{
        company_id: foreign_company.id,
        goal_id: goal.id,
        status: :in_progress,
        title: "Foreign initiative"
      })

      assert GoalRuns.task_counts(goal.id).open == 1
      assert GoalRuns.task_counts(goal.id).in_progress == 0
      assert Enum.map(GoalRuns.recent_initiatives(goal.id, 10), & &1.id) == [own_task.id]
    end

    test "company_headroom/1 reads the company's own limit and never goes below zero",
         %{company: company, goal: goal, cto: cto} do
      assert %{limit: limit, spent: spent, left: left, days: 30} =
               GoalRuns.company_headroom(company.id)

      assert Decimal.eq?(limit, Decimal.new("100"))
      assert Decimal.eq?(spent, Decimal.new("0"))
      assert Decimal.eq?(left, Decimal.new("100"))

      task = goal_task!(company, goal)
      spend!(task, cto, "30")
      assert Decimal.eq?(GoalRuns.company_headroom(company.id).left, Decimal.new("70"))

      spend!(task, cto, "120")
      assert Decimal.eq?(GoalRuns.company_headroom(company.id).left, Decimal.new("0"))
    end

    test "company_headroom/1 is nil when the company has no limit" do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Companies.create_company(%{name: "No limit #{unique}", slug: "no-limit-#{unique}"})

      assert GoalRuns.company_headroom(company.id) == nil
    end

    test "breaker_pause_kind/1 names the three breaker pauses and nothing else" do
      paused = %Agent{
        status: :paused,
        governance_status: "paused",
        paused_by_user_id: nil,
        runtime_config: %{}
      }

      kind = fn reason -> GoalRuns.breaker_pause_kind(%{paused | pause_reason: reason}) end

      assert kind.("Provider circuit breaker paused this agent after a rate limit.") == :provider

      assert kind.(
               "No-progress circuit breaker paused this agent after 3 consecutive action-contract failures."
             ) == :breaker

      assert kind.(
               "Adapter circuit breaker paused this agent after 3 consecutive adapter resolution failures."
             ) == :breaker

      assert kind.("Budget hard stop abc: company spend 100 USD reached 100 USD.") == nil
      assert kind.("3 failed attempts in a row on NW-10") == nil
      assert kind.(nil) == nil

      for bad_gov <- ["active", "terminated", "pending_approval"] do
        assert GoalRuns.breaker_pause_kind(%{
                 paused
                 | governance_status: bad_gov,
                   pause_reason: "Provider circuit breaker paused this agent."
               }) == nil
      end

      assert GoalRuns.breaker_pause_kind(%{
               paused
               | pause_reason: "Provider circuit breaker paused this agent.",
                 paused_by_user_id: Ecto.UUID.generate()
             }) == nil

      assert GoalRuns.breaker_pause_kind(%{
               paused
               | pause_reason: "Provider circuit breaker paused this agent.",
                 runtime_config: %{
                   "company_runtime_pause" => %{"source" => "global_runtime_control"}
                 }
             }) == nil

      assert GoalRuns.breaker_pause_kind(%Agent{
               status: :idle,
               governance_status: "paused",
               pause_reason: "Provider circuit breaker paused this agent."
             }) == nil
    end

    test "latest_ceo_update/1 is the CEO's newest plain comment on the planning task, cut to 280 characters",
         %{company: company, goal: goal, ceo: ceo, cto: cto} do
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner", assignee_id: ceo.id})
      run = goal_run!(company, goal, %{planning_issue_id: planning.id})
      assert GoalRuns.latest_ceo_update(run) == nil

      t = DateTime.utc_now()
      comment!(planning, ceo, "Older update", DateTime.add(t, -400, :second))

      newest =
        comment!(planning, ceo, String.duplicate("a", 300), DateTime.add(t, -300, :second))

      comment!(
        planning,
        ceo,
        "Seeded.\n```cympho-actions\n{\"actions\": []}\n```",
        DateTime.add(t, -200, :second)
      )

      comment!(planning, cto, "CTO note", DateTime.add(t, -100, :second))

      assert %{body: body, at: at, author: %Agent{id: author_id}} =
               GoalRuns.latest_ceo_update(run)

      assert body == String.duplicate("a", 280)
      assert at == newest.inserted_at
      assert author_id == ceo.id
      assert GoalRuns.latest_ceo_update(%{run | planning_issue_id: nil}) == nil

      {1, _} =
        Repo.update_all(from(a in Agent, where: a.id == ^ceo.id), set: [status: :terminated])

      assert GoalRuns.latest_ceo_update(run) == nil
    end

    test "closed_goal_ids/0 leaves out goals with no run and goals under their limits",
         %{company: company, project: project, goal: goal} do
      {:ok, no_run} =
        Goals.create_goal(%{title: "No run", company_id: company.id, project_id: project.id})

      goal_run!(company, goal, %{max_runs: 5, spend_limit_usd: Decimal.new("10")})

      closed = GoalRuns.closed_goal_ids()
      refute goal.id in closed
      refute no_run.id in closed
    end

    test "closed_goal_ids/0 closes the goal of a paused run", %{company: company, goal: goal} do
      goal_run!(company, goal, %{status: :paused, paused_at: now()})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of an ended run until it is acknowledged",
         %{company: company, goal: goal} do
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      assert goal.id in GoalRuns.closed_goal_ids()

      {1, _} =
        Repo.update_all(from(r in GoalRun, where: r.id == ^run.id), set: [acknowledged_at: now()])

      refute goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run past its stop date",
         %{company: company, goal: goal} do
      goal_run!(company, goal, %{stop_on: DateTime.add(now(), -60, :second)})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run at its run total",
         %{company: company, project: project, goal: goal, cto: cto} do
      t = now()
      goal_run!(company, goal, %{max_runs: 2, started_at: DateTime.add(t, -600, :second)})
      task = goal_task!(company, goal)

      agent_run!(cto, task, %{started_at: DateTime.add(t, -300, :second)})
      agent_run!(cto, task, %{started_at: DateTime.add(t, -3_600, :second)})
      refute goal.id in GoalRuns.closed_goal_ids()

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)
      agent_run!(cto, other_task, %{started_at: DateTime.add(t, -300, :second)})
      refute goal.id in GoalRuns.closed_goal_ids()

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Only the run's company differs; the issue still belongs to this company and goal.
      agent_run!(cto, task, %{
        company_id: foreign_company.id,
        started_at: DateTime.add(t, -300, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      # Historical cross-company link bypassing Issue.changeset/2 company check.
      foreign_task =
        Repo.insert!(%Issue{
          company_id: foreign_company.id,
          goal_id: goal.id,
          status: :todo,
          title: "Foreign initiative"
        })

      # Only the issue's company differs; this run still belongs to the target company.
      agent_run!(cto, foreign_task, %{
        company_id: company.id,
        started_at: DateTime.add(t, -300, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      agent_run!(cto, task, %{status: "failed", started_at: DateTime.add(t, -200, :second)})
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 closes the goal of a running run at its spend",
         %{company: company, project: project, goal: goal, cto: cto} do
      run = goal_run!(company, goal, %{spend_limit_usd: Decimal.new("10")})
      task = goal_task!(company, goal)
      before = spend!(task, cto, "99")

      {1, _} =
        Repo.update_all(from(u in TokenUsage, where: u.id == ^before.id),
          set: [inserted_at: DateTime.add(run.started_at, -1, :second)]
        )

      refute goal.id in GoalRuns.closed_goal_ids()

      {:ok, other_goal} =
        Goals.create_goal(%{
          title: "Other mission",
          company_id: company.id,
          project_id: project.id
        })

      other_task = goal_task!(company, other_goal)
      spend!(other_task, cto, "99")
      refute goal.id in GoalRuns.closed_goal_ids()

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign Co #{unique}", slug: "foreign-co-#{unique}"})

      # Historical usage belonging to another company but linked to this goal.
      Repo.insert!(%TokenUsage{
        company_id: foreign_company.id,
        goal_id: goal.id,
        provider: "claude_code",
        model: "unknown",
        cost_usd: Decimal.new("99"),
        inserted_at: DateTime.add(run.started_at, 1, :second)
      })

      refute goal.id in GoalRuns.closed_goal_ids()

      spend!(task, cto, "9.99")
      refute goal.id in GoalRuns.closed_goal_ids()

      spend!(task, cto, "0.01")
      assert goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids/0 reads only the newest run of a goal", %{company: company, goal: goal} do
      t = now()

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        started_at: DateTime.add(t, -7_200, :second),
        ended_at: DateTime.add(t, -3_600, :second)
      })

      goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})

      refute goal.id in GoalRuns.closed_goal_ids()
    end

    test "closed_goal_ids_query/0 works as a subquery of an issue query",
         %{company: company, goal: goal} do
      goal_run!(company, goal, %{status: :paused, paused_at: now()})
      inside = goal_task!(company, goal)
      outside = goal_task!(company, goal, %{goal_id: nil})

      ids =
        from(i in Issue,
          where: i.company_id == ^company.id,
          where: is_nil(i.goal_id) or i.goal_id not in subquery(GoalRuns.closed_goal_ids_query()),
          select: i.id
        )
        |> Repo.all()

      assert outside.id in ids
      refute inside.id in ids
    end
  end

  describe "GoalRun" do
    test "stop_reasons/0 lists the ten reasons in spec order" do
      assert GoalRun.stop_reasons() == [
               :goal_met,
               :spend_limit,
               :run_limit,
               :deadline,
               :stalled,
               :no_capacity,
               :ceo_unrecoverable,
               :provider_limit,
               :company_spend_limit,
               :owner_stopped
             ]
    end

    test "reason_label/2 gives the owner label of every reason" do
      expected = %{
        goal_met: "Goal met",
        spend_limit: "Stopped at the spending limit",
        run_limit: "Stopped at the run limit",
        deadline: "Stopped on the stop date",
        stalled: "Stopped: no progress for 3 hours",
        no_capacity: "Stopped: the server ran out of memory",
        ceo_unrecoverable: "Stopped: the CEO could not recover",
        provider_limit: "Stopped: the model provider refused work for 24 hours",
        company_spend_limit: "Stopped at the company's spending limit",
        owner_stopped: "Stopped by you"
      }

      for reason <- GoalRun.stop_reasons() do
        assert GoalRun.reason_label(reason) == Map.fetch!(expected, reason)
      end

      assert GoalRun.reason_label(:goal_met, 0) == "Goal met"
      assert GoalRun.reason_label(:goal_met, 1) == "Goal met, 1 task left open"
      assert GoalRun.reason_label(:goal_met, 3) == "Goal met, 3 tasks left open"
      assert GoalRun.reason_label(:deadline, 3) == "Stopped on the stop date"
    end

    test "days/2 counts from day 1, stops at the end date and never passes the total" do
      run = %GoalRun{started_at: ~U[2026-11-13 09:12:00Z], stop_on: ~U[2026-11-27 09:12:00Z]}

      assert GoalRun.days(run, ~U[2026-11-13 18:00:00Z]) == {1, 14}
      assert GoalRun.days(run, ~U[2026-11-14 00:00:00Z]) == {2, 14}
      assert GoalRun.days(run, ~U[2026-11-15 10:00:00Z]) == {3, 14}
      assert GoalRun.days(run, ~U[2026-12-30 10:00:00Z]) == {14, 14}

      assert GoalRun.days(%{run | stop_on: ~U[2026-11-27 09:12:01Z]}, ~U[2026-11-13 18:00:00Z]) ==
               {1, 15}

      assert GoalRun.days(%{run | ended_at: ~U[2026-11-24 16:40:00Z]}, ~U[2026-12-01 00:00:00Z]) ==
               {12, 14}

      assert GoalRun.days(%{run | stop_on: ~U[2026-11-13 21:00:00Z]}, ~U[2026-11-13 22:00:00Z]) ==
               {1, 1}
    end

    test "the database allows one open run per company; ended runs do not count",
         %{company: other_company, goal: other_company_goal} do
      now = now()

      for existing <- [:running, :paused], incoming <- [:running, :paused] do
        %{company: company, goal: goal} = mission_company!()
        {:ok, other_goal} = Goals.create_goal(%{title: "Another goal", company_id: company.id})

        _ended =
          goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now})

        _open = goal_run!(company, goal, %{status: existing})

        assert {:error, changeset} =
                 %GoalRun{
                   company_id: company.id,
                   goal_id: other_goal.id,
                   status: incoming,
                   started_at: now
                 }
                 |> GoalRun.limits_changeset(%{
                   "max_agents" => 4,
                   "spend_limit_usd" => "5",
                   "stop_on" => DateTime.add(now, 86_400, :second),
                   "max_runs" => 10
                 })
                 |> Repo.insert()

        assert {"has already been taken", opts} = changeset.errors[:company_id]
        assert opts[:constraint] == :unique
      end

      assert %GoalRun{status: :running} = goal_run!(other_company, other_company_goal)
    end

    test "limits_changeset/2 rejects non-finite or trailing-junk spend limits without crashing",
         %{company: company, goal: goal} do
      now = now()
      stop_on = DateTime.add(now, 86_400, :second)
      run = %GoalRun{company_id: company.id, goal_id: goal.id, status: :running, started_at: now}

      base = %{
        max_agents: "4",
        spend_limit_usd: "5",
        stop_on: DateTime.to_iso8601(stop_on),
        max_runs: "10"
      }

      string_base = Map.new(base, fn {key, value} -> {Atom.to_string(key), value} end)

      for attrs <- [base, string_base] do
        changeset = GoalRun.limits_changeset(run, attrs)

        assert changeset.valid?
        assert get_field(changeset, :max_agents) == 4
        assert get_field(changeset, :max_runs) == 10
        assert Decimal.equal?(get_field(changeset, :spend_limit_usd), Decimal.new("5"))
        assert get_field(changeset, :stop_on) == stop_on
      end

      for {field, bad_values} <- [
            max_agents: [0, -1, 1.5, "1.5"],
            max_runs: [0, -1, 1.5, "1.5"],
            spend_limit_usd: ["0", "-1"]
          ],
          bad <- bad_values do
        changeset = GoalRun.limits_changeset(run, Map.put(base, field, bad))

        refute changeset.valid?
        assert Map.has_key?(errors_on(changeset), field)
      end

      for field <- [:max_agents, :max_runs, :spend_limit_usd, :stop_on] do
        changeset = GoalRun.limits_changeset(run, Map.delete(base, field))

        refute changeset.valid?
        assert Map.has_key?(errors_on(changeset), field)
      end

      for bad <- [
            "Inf",
            "-Inf",
            "Infinity",
            "NaN",
            "10abc",
            Decimal.new("Inf"),
            Decimal.new("-Inf"),
            Decimal.new("NaN")
          ],
          attrs <- [
            Map.put(base, :spend_limit_usd, bad),
            Map.put(string_base, "spend_limit_usd", bad)
          ] do
        changeset = GoalRun.limits_changeset(run, attrs)

        refute changeset.valid?
        assert errors_on(changeset).spend_limit_usd != []
      end

      for bad <- ["1000000000", "1e400"] do
        changeset = GoalRun.limits_changeset(run, Map.put(base, :spend_limit_usd, bad))

        assert errors_on(changeset).spend_limit_usd == ["must be less than $1,000,000,000"]
      end

      assert GoalRun.limits_changeset(run, Map.put(base, :spend_limit_usd, "999999999.99")).valid?

      for field <- [:max_agents, :max_runs] do
        for attrs <- [
              Map.put(base, field, 2_147_483_647),
              Map.put(string_base, Atom.to_string(field), "2147483647")
            ] do
          changeset = GoalRun.limits_changeset(run, attrs)

          assert changeset.valid?
          assert get_field(changeset, field) == 2_147_483_647
        end

        for attrs <- [
              Map.put(base, field, 2_147_483_648),
              Map.put(string_base, Atom.to_string(field), "2147483648")
            ] do
          changeset = GoalRun.limits_changeset(run, attrs)

          refute changeset.valid?
          assert Map.has_key?(errors_on(changeset), field)
        end
      end
    end
  end

  describe "deletion" do
    setup do
      unique = System.unique_integer([:positive])

      {:ok, company} =
        Companies.create_company(%{name: "Deletion Co #{unique}", slug: "deletion-co-#{unique}"})

      {:ok, goal} = Goals.create_goal(%{title: "Delete me", company_id: company.id})
      planning = goal_task!(company, goal, %{origin_type: "backlog_planner"})

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          ended_at: now(),
          planning_issue_id: planning.id
        })

      %{plain_company: company, plain_goal: goal, ended_run: run}
    end

    test "Goals.delete_goal/1 succeeds and removes the goal's ended run",
         %{plain_goal: goal, ended_run: run} do
      assert {:ok, _deleted} = Goals.delete_goal(goal)
      assert Repo.get(GoalRun, run.id) == nil
    end

    test "Companies.delete_company/1 succeeds for a synthetic company without audit rows when an ended run exists",
         %{plain_company: company, ended_run: run} do
      assert {:ok, _deleted} = Companies.delete_company(company)
      assert Repo.get(GoalRun, run.id) == nil
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp backdate!(%Issue{id: id} = issue, seconds) do
    at = DateTime.add(now(), -seconds, :second)
    {1, _} = Repo.update_all(from(i in Issue, where: i.id == ^id), set: [inserted_at: at])
    %{issue | inserted_at: at}
  end

  defp comment!(issue, agent, body, at) do
    Repo.insert!(%Comment{
      issue_id: issue.id,
      author_type: "agent",
      author_id: agent.id,
      body: body,
      inserted_at: at,
      updated_at: at
    })
  end
end
