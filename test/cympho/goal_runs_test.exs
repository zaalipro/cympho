defmodule Cympho.GoalRunsTest do
  use Cympho.DataCase, async: false

  import Cympho.GoalRunsFixtures

  alias Cympho.Companies
  alias Cympho.Goals
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.HeartbeatEngine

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
end
