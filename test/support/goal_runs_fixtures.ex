defmodule Cympho.GoalRunsFixtures do
  @moduledoc """
  Shared builders for hands-off goal run tests (stage 1 contract F.2).

  `goal_run!/3`, `agent_run!/3` and `spend!/3` insert rows directly: no audit
  row, no broadcast, no planner kick. Only tests of `GoalRuns.start/3` (and the
  launch sheet's Start run) call `start/3`, together with `stand_in_stops!/0`.
  """

  alias Cympho.Companies
  alias Cympho.Finances.TokenUsage
  alias Cympho.GoalRuns.GoalRun
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues
  alias Cympho.Repo
  alias Cympho.Users

  def enable_goal_run_activation! do
    key = :goal_run_activation_enabled?
    previous = Application.fetch_env(:cympho, key)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:cympho, key, value)
        :error -> Application.delete_env(:cympho, key)
      end
    end)

    Application.put_env(:cympho, key, true)
  end

  @doc """
  An owner (board member) and an autonomous software company with an active
  mission goal. Seats = `engineer_count` + 3 (CTO, Product Lead, Design Lead).
  The company has a $100 monthly block policy by default.
  """
  def mission_company!(opts \\ []) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Users.create_user(%{email: "run-owner-#{unique}@example.com", name: "Run Owner"})

    {:ok,
     %{
       company: company,
       project: project,
       goal: goal,
       agents: [ceo, cto | _] = agents,
       seed_issues: seed_issues
     }} =
      Companies.create_autonomous_company(%{
        name: "Run Co #{unique}",
        issue_prefix: "RUN",
        engineer_count: Keyword.get(opts, :engineer_count, 1),
        budget_monthly_cents: Keyword.get(opts, :budget_monthly_cents, 10_000),
        owner_user_id: user.id
      })

    %{
      company: company,
      user: user,
      project: project,
      goal: goal,
      ceo: ceo,
      cto: cto,
      agents: agents,
      seed_issues: seed_issues
    }
  end

  @doc "Inserts a run row directly. `attrs` override any field."
  def goal_run!(company, goal, attrs \\ %{}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    defaults = %{
      company_id: company.id,
      goal_id: goal.id,
      status: :running,
      started_at: DateTime.add(now, -60, :second),
      stop_on: DateTime.add(now, 14 * 86_400, :second),
      max_agents: 8,
      max_runs: 400,
      spend_limit_usd: Decimal.new("1500"),
      idle_since: now,
      last_ticked_at: now
    }

    GoalRun
    |> struct!(Map.merge(defaults, Map.new(attrs)))
    |> Repo.insert!()
  end

  @doc "A task under `goal` (pass `%{goal_id: nil}` for a task outside it)."
  def goal_task!(company, goal, attrs \\ %{}) do
    {:ok, issue} =
      %{
        company_id: company.id,
        goal_id: goal.id,
        status: :todo,
        title: "Goal task #{System.unique_integer([:positive])}"
      }
      |> Map.merge(Map.new(attrs))
      |> Issues.create_issue()

    issue
  end

  @doc "Inserts an agent run (`heartbeat_runs` row). `attrs` override any field."
  def agent_run!(agent, issue, attrs \\ %{}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    defaults = %{
      company_id: issue.company_id,
      agent_id: agent.id,
      issue_id: issue.id,
      status: "completed",
      adapter: "claude_code",
      started_at: DateTime.add(now, -120, :second),
      completed_at: DateTime.add(now, -60, :second),
      cost_usd: Decimal.new("0")
    }

    Run
    |> struct!(Map.merge(defaults, Map.new(attrs)))
    |> Repo.insert!()
  end

  @doc "Inserts a usage row with the issue's company, project and goal."
  def spend!(issue, agent, usd) do
    Repo.insert!(%TokenUsage{
      company_id: issue.company_id,
      agent_id: agent.id,
      issue_id: issue.id,
      project_id: issue.project_id,
      goal_id: issue.goal_id,
      provider: "claude_code",
      model: "unknown",
      cost_usd: Decimal.new(usd)
    })
  end

  @doc """
  Makes `GoalRuns.start/3` see live stops in a test (`async: false` only):
  registers the calling test process as `Cympho.Orchestrator.BacklogPlanner`
  (so `assert_receive {:plan_company, id}` checks the kick; raises if the name
  is taken), registers a sleeping process as `Cympho.HeartbeatEngine.Watchdog`
  when no Watchdog runs (killed on exit), and turns the orchestrator flag on
  until the test exits.
  """
  def stand_in_stops! do
    Process.register(self(), Cympho.Orchestrator.BacklogPlanner)

    if is_nil(Process.whereis(Cympho.HeartbeatEngine.Watchdog)) do
      pid = spawn(fn -> Process.sleep(:infinity) end)

      ExUnit.Callbacks.on_exit(fn ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        after
          1_000 -> raise "Watchdog stand-in did not stop"
        end
      end)

      Process.register(pid, Cympho.HeartbeatEngine.Watchdog)
    end

    previous = Application.get_env(:cympho, :orchestrator, [])
    Application.put_env(:cympho, :orchestrator, Keyword.put(previous, :enabled, true))
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:cympho, :orchestrator, previous) end)

    :ok
  end
end
