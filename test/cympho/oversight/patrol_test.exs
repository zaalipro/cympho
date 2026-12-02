defmodule Cympho.Oversight.PatrolTest do
  use Cympho.DataCase, async: false

  alias Cympho.{Agents, Companies, Issues}
  alias Cympho.Oversight.Patrol
  alias Cympho.Repo
  alias Cympho.Wakes.AgentWake
  import Ecto.Query

  setup do
    {:ok,
     %{
       company: company,
       agents: [ceo, cto, engineer | _],
       seed_issues: [issue | _]
     }} =
      Companies.create_autonomous_company(%{
        name: "Patrol Co #{System.unique_integer([:positive])}",
        issue_prefix: "PAT",
        engineer_count: 1
      })

    # Engineer's parent must be the CTO so the routing logic finds them.
    {:ok, engineer} = Agents.update_agent(engineer, %{parent_id: cto.id})

    %{company: company, ceo: ceo, cto: cto, engineer: engineer, issue: issue}
  end

  describe "Issues.list_stuck_issues/2" do
    test "finds in_progress issues older than threshold", %{
      company: company,
      issue: issue,
      engineer: engineer
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _stale} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      stuck = Issues.list_stuck_issues(company.id, in_progress_minutes: 60)
      assert Enum.any?(stuck, &(&1.id == issue.id))
    end

    test "ignores fresh in_progress issues", %{
      company: company,
      issue: issue,
      engineer: engineer
    } do
      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      stuck = Issues.list_stuck_issues(company.id, in_progress_minutes: 60)
      refute Enum.any?(stuck, &(&1.id == issue.id))
    end

    test "skips long checkout with a non-terminal live run", %{
      company: company,
      issue: issue,
      engineer: engineer
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      Repo.insert!(%Cympho.HeartbeatEngine.Run{
        company_id: company.id,
        agent_id: engineer.id,
        issue_id: issue.id,
        status: "running",
        adapter: "process",
        started_at: now,
        last_heartbeat_at: now
      })

      stuck = Issues.list_stuck_issues(company.id, in_progress_minutes: 60)
      refute Enum.any?(stuck, &(&1.id == issue.id))
    end

    test "skips long checkout with fresh terminal-run progress", %{
      company: company,
      issue: issue,
      engineer: engineer
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      fresh_at = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      # Terminal run, but recent heartbeat = still productive (no thrash).
      Repo.insert!(%Cympho.HeartbeatEngine.Run{
        company_id: company.id,
        agent_id: engineer.id,
        issue_id: issue.id,
        status: "completed",
        adapter: "process",
        started_at: stale_at,
        completed_at: fresh_at,
        last_heartbeat_at: fresh_at
      })

      stuck = Issues.list_stuck_issues(company.id, in_progress_minutes: 60)
      refute Enum.any?(stuck, &(&1.id == issue.id))
    end

    test "excludes synthetic backlog_planner issues", %{company: company} do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, planning} =
        Issues.create_issue(%{
          title: "Mission Planning",
          status: :in_progress,
          company_id: company.id,
          origin_type: "backlog_planner",
          checked_out_at: stale_at
        })

      stuck = Issues.list_stuck_issues(company.id, in_progress_minutes: 60)
      refute Enum.any?(stuck, &(&1.id == planning.id))
    end

    test "excludes intentionally long-running issues from stale-work patrol", %{
      company: company,
      issue: issue,
      engineer: engineer
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, stale} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      assert Enum.any?(
               Issues.list_stuck_issues(company.id, in_progress_minutes: 60),
               &(&1.id == stale.id)
             )

      {:ok, excluded} =
        Issues.exclude_from_stale_patrol(stale,
          reason: "Long-running migration is expected",
          actor: "operator-1"
        )

      assert Issues.stale_patrol_excluded?(excluded)

      assert Issues.stale_patrol_state(excluded)["excluded_reason"] ==
               "Long-running migration is expected"

      refute Enum.any?(
               Issues.list_stuck_issues(company.id, in_progress_minutes: 60),
               &(&1.id == stale.id)
             )

      {:ok, included} = Issues.include_in_stale_patrol(excluded, actor: "operator-1")

      refute Issues.stale_patrol_excluded?(included)

      assert Enum.any?(
               Issues.list_stuck_issues(company.id, in_progress_minutes: 60),
               &(&1.id == stale.id)
             )
    end
  end

  describe "patrol_company/2" do
    test "previews stuck work and supervisor route without enqueueing wakes", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      assert [
               %{
                 issue: %{id: issue_id},
                 supervisor: %{id: supervisor_id},
                 stale_minutes: stale_minutes
               }
             ] =
               Patrol.preview_company(company.id, in_progress_minutes: 60)

      assert issue_id == issue.id
      assert supervisor_id == cto.id
      assert stale_minutes >= 180
      assert pending_wakes(cto.id, "issue_stalled_in_progress") == []
    end

    test "wakes the engineer's parent (CTO) for stalled in_progress work", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      assert %{stuck_found: 1, waked: 1} =
               Patrol.patrol_company(company.id,
                 in_progress_minutes: 60,
                 cooldown_seconds: 0
               )

      [wake] = pending_wakes(cto.id, "issue_stalled_in_progress")
      assert wake.issue_id == issue.id
      assert wake.metadata["stuck_status"] == "in_progress"
    end

    test "respects cooldown — second sweep no-ops", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      assert %{waked: 1} =
               Patrol.patrol_company(company.id,
                 in_progress_minutes: 60,
                 cooldown_seconds: 600
               )

      counters =
        Patrol.patrol_company(company.id, in_progress_minutes: 60, cooldown_seconds: 600)

      assert counters[:skipped_cooldown] == 1
      # `waked` key is only set when at least one wake fired this sweep.
      # Cooldown-only sweeps simply don't include it.
      assert Map.get(counters, :waked, 0) == 0

      # Only one wake total across both sweeps.
      assert pending_wakes(cto.id, "issue_stalled_in_progress") |> length() == 1
    end

    test "in_review stalled issue wakes the reviewer (current assignee)", %{
      company: company,
      cto: cto,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      # Two-step: change status/assignee through the normal path, then bump
      # updated_at directly via Repo.update_all so the changeset's timestamp
      # auto-bump can't reset it.
      {:ok, _} =
        Issues.update_issue(issue, %{status: :in_review, assignee_id: cto.id})

      from(i in Cympho.Issues.Issue, where: i.id == ^issue.id)
      |> Repo.update_all(set: [updated_at: stale_at])

      assert %{waked: 1} =
               Patrol.patrol_company(company.id, in_review_minutes: 30, cooldown_seconds: 0)

      [wake] = pending_wakes(cto.id, "issue_stalled_in_progress")
      assert wake.issue_id == issue.id
    end

    test "no supervisor → counts as skipped_no_supervisor", %{
      company: company,
      ceo: ceo,
      issue: issue
    } do
      # Mark the CEO terminated so `get_company_ceo` can't find one.
      # (We can't simply delete the CEO because other agents reference her
      # via created_by_agent_id; agents.get_company_ceo filters terminated.)
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: nil,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      # governance_status is managed by the governance flow (Ecto.Changeset.change),
      # not request-driven updates — Agents.update_agent no longer mass-assigns it.
      {:ok, _} = ceo |> Ecto.Changeset.change(%{governance_status: "terminated"}) |> Repo.update()

      counters = Patrol.patrol_company(company.id, in_progress_minutes: 60, cooldown_seconds: 0)
      assert Map.get(counters, :skipped_no_supervisor, 0) >= 1
    end

    test "skips paused supervisor and escalates to CEO", %{
      company: company,
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      # Pause CTO without rehoming so the supervisor chain still points at them.
      {:ok, _} =
        cto
        |> Ecto.Changeset.change(%{
          status: :paused,
          governance_status: "paused",
          pause_reason: "manual"
        })
        |> Repo.update()

      counters =
        Patrol.patrol_company(company.id,
          in_progress_minutes: 60,
          cooldown_seconds: 0
        )

      assert Map.get(counters, :waked, 0) >= 1
      assert pending_wakes(cto.id, "issue_stalled_in_progress") == []

      assert Enum.any?(
               pending_wakes(ceo.id, "issue_stalled_in_progress"),
               &(&1.issue_id == issue.id)
             )
    end

    test "skips terminated supervisor entirely when CEO is also dead", %{
      company: company,
      ceo: ceo,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: stale_at,
          updated_at: stale_at
        })

      {:ok, _} =
        cto
        |> Ecto.Changeset.change(%{governance_status: "terminated", status: :terminated})
        |> Repo.update()

      {:ok, _} =
        ceo
        |> Ecto.Changeset.change(%{governance_status: "terminated", status: :terminated})
        |> Repo.update()

      counters =
        Patrol.patrol_company(company.id, in_progress_minutes: 60, cooldown_seconds: 0)

      assert Map.get(counters, :skipped_no_supervisor, 0) >= 1
      assert Map.get(counters, :waked, 0) == 0
      assert pending_wakes(cto.id, "issue_stalled_in_progress") == []
      assert pending_wakes(ceo.id, "issue_stalled_in_progress") == []
    end

    test "paused assignee is immediately stuck without staleness wait", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      # Fresh checkout — would NOT be stuck under the normal 60m threshold.
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :in_progress,
          assignee_id: engineer.id,
          checked_out_at: now,
          updated_at: now
        })

      # Pause engineer without rehoming (direct status flip) so patrol sees a
      # dead assignee still holding the issue.
      {:ok, _} =
        engineer
        |> Ecto.Changeset.change(%{
          status: :paused,
          governance_status: "paused",
          pause_reason: "stuck residual"
        })
        |> Repo.update()

      refute Enum.any?(
               Issues.list_stuck_issues(company.id, in_progress_minutes: 60),
               &(&1.id == issue.id)
             )

      preview =
        Patrol.preview_company(company.id, in_progress_minutes: 60)

      assert Enum.any?(preview, &(&1.issue.id == issue.id))

      counters =
        Patrol.patrol_company(company.id,
          in_progress_minutes: 60,
          cooldown_seconds: 0
        )

      assert Map.get(counters, :stuck_found, 0) >= 1
      assert Map.get(counters, :waked, 0) >= 1

      wake =
        pending_wakes(cto.id, "issue_stalled_in_progress")
        |> Enum.find(&(&1.issue_id == issue.id))

      assert wake
      assert wake.metadata["dead_assignee"] == true
    end

    test "terminated assignee is immediately stuck", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{
          status: :todo,
          assignee_id: engineer.id,
          updated_at: now
        })

      {:ok, _} =
        engineer
        |> Ecto.Changeset.change(%{governance_status: "terminated", status: :terminated})
        |> Repo.update()

      counters =
        Patrol.patrol_company(company.id,
          in_progress_minutes: 120,
          in_review_minutes: 60,
          blocked_minutes: 30,
          cooldown_seconds: 0
        )

      assert Map.get(counters, :stuck_found, 0) >= 1
      assert Map.get(counters, :waked, 0) >= 1

      assert Enum.any?(
               pending_wakes(cto.id, "issue_stalled_in_progress"),
               &(&1.issue_id == issue.id)
             )
    end

    test "in_review with paused reviewer escalates to parent instead of waking reviewer", %{
      company: company,
      cto: cto,
      engineer: engineer,
      issue: issue
    } do
      stale_at =
        DateTime.utc_now() |> DateTime.add(-3 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, _} =
        Issues.update_issue(issue, %{status: :in_review, assignee_id: engineer.id})

      from(i in Cympho.Issues.Issue, where: i.id == ^issue.id)
      |> Repo.update_all(set: [updated_at: stale_at])

      {:ok, _} =
        engineer
        |> Ecto.Changeset.change(%{
          status: :paused,
          governance_status: "paused",
          pause_reason: "reviewer offline"
        })
        |> Repo.update()

      counters =
        Patrol.patrol_company(company.id, in_review_minutes: 30, cooldown_seconds: 0)

      assert Map.get(counters, :waked, 0) >= 1
      assert pending_wakes(engineer.id, "issue_stalled_in_progress") == []

      assert Enum.any?(
               pending_wakes(cto.id, "issue_stalled_in_progress"),
               &(&1.issue_id == issue.id)
             )
    end
  end

  describe "patrol discovery during a hands-off run" do
    setup %{issue: issue, engineer: engineer} do
      goal = Repo.get!(Cympho.Goals.Goal, issue.goal_id)
      {:ok, issue} = Issues.update_issue(issue, %{status: :todo, assignee_id: engineer.id})
      %{goal: goal, issue: issue}
    end

    test "skips both dead-assignee and timed todo hits when auto-resume will lift the assignee",
         %{
           company: company,
           goal: goal,
           issue: issue,
           engineer: engineer,
           cto: cto
         } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      three_hours_ago = DateTime.add(now, -3 * 3600, :second)

      stamp1 = now |> DateTime.add(-8 * 3600, :second) |> DateTime.to_iso8601()
      stamp2 = now |> DateTime.add(-5 * 3600, :second) |> DateTime.to_iso8601()

      _run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: DateTime.add(now, -9 * 3600, :second),
          auto_resumes: %{engineer.id => %{"provider" => [stamp1, stamp2]}}
        })

      {:ok, paused} = Agents.pause_agent(engineer, provider_breaker_reason(), rehome?: false)

      Repo.update_all(
        from(a in Cympho.Agents.Agent, where: a.id == ^paused.id),
        set: [paused_at: three_hours_ago, updated_at: three_hours_ago]
      )

      control = Repo.get_by!(Cympho.Issues.Issue, company_id: company.id, issue_number: 2)
      assert control.assignee_id == cto.id
      ids = [issue.id, control.id]

      Repo.update_all(
        from(i in Cympho.Issues.Issue, where: i.id in ^ids),
        set: [updated_at: three_hours_ago]
      )

      opts = [todo_minutes: 60, in_progress_minutes: 60]
      preview = Patrol.preview_company(company.id, opts)
      assert Enum.map(preview, & &1.issue.id) == [control.id]

      stall_wakes =
        from w in AgentWake,
          where: w.issue_id in ^ids and w.reason == "issue_stalled_in_progress",
          select: w.issue_id

      assert Repo.all(stall_wakes) == []

      assert %{stuck_found: 1, waked: 1} =
               Patrol.patrol_company(company.id, Keyword.put(opts, :cooldown_seconds, 0))

      assert Repo.all(stall_wakes) == [control.id]
    end

    test "skips a fresh dead-assignee todo whose no-progress resume is already due", %{
      company: company,
      goal: goal,
      issue: issue,
      engineer: engineer
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      _run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: DateTime.add(now, -3600, :second)
        })

      reason =
        "No-progress circuit breaker paused this agent after 3 consecutive no-progress turns. " <>
          "Fix its instructions, runtime profile, or model choice, then resume the agent."

      {:ok, paused} = Agents.pause_agent(engineer, reason, rehome?: false)

      Repo.update_all(
        from(a in Cympho.Agents.Agent, where: a.id == ^paused.id),
        set: [paused_at: DateTime.add(now, -20 * 60, :second)]
      )

      assert Repo.get!(Cympho.Issues.Issue, issue.id).assignee_id == engineer.id

      refute Enum.any?(
               Patrol.preview_company(company.id, todo_minutes: 0),
               &(&1.issue.id == issue.id)
             )
    end

    test "still treats a person's pause and an exhausted breaker as stuck during a run", %{
      company: company,
      goal: goal,
      issue: issue,
      engineer: engineer
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      stamp = fn m -> now |> DateTime.add(-m * 60, :second) |> DateTime.to_iso8601() end

      run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: DateTime.add(now, -9 * 3600, :second),
          auto_resumes: %{engineer.id => %{"breaker" => [stamp.(65), stamp.(45), stamp.(25)]}}
        })

      {:ok, paused} =
        Agents.pause_agent(engineer, provider_breaker_reason(),
          paused_by_user_id: Ecto.UUID.generate(),
          rehome?: false
        )

      assert Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )

      # Task 5.1 preserves a person's marker on a second pause until the person resumes.
      {:ok, resumed} = Agents.resume_agent(paused)

      reason =
        "No-progress circuit breaker paused this agent after 3 consecutive no-progress turns. " <>
          "Fix its instructions, runtime profile, or model choice, then resume the agent."

      {:ok, %{paused_by_user_id: nil}} = Agents.pause_agent(resumed, reason, rehome?: false)

      assert Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )

      Repo.update_all(
        from(r in Cympho.GoalRuns.GoalRun, where: r.id == ^run.id),
        set: [auto_resumes: %{engineer.id => %{"breaker" => [stamp.(65), stamp.(45)]}}]
      )

      refute Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )
    end

    test "treats a breaker-paused assignee as stuck when the goal run is paused or absent", %{
      company: company,
      goal: goal,
      issue: issue,
      engineer: engineer
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      reason =
        "Provider circuit breaker paused this agent after provider rate limiting. " <>
          "Fix credentials, quota, or fallback profiles, then resume the agent."

      {:ok, _} = Agents.pause_agent(engineer, reason, rehome?: false)

      assert Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )

      paused =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{status: :paused, paused_at: now})

      assert Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )

      Repo.update_all(
        from(r in Cympho.GoalRuns.GoalRun, where: r.id == ^paused.id),
        set: [status: :running, paused_at: nil]
      )

      refute Enum.any?(
               Patrol.preview_company(company.id, in_progress_minutes: 60),
               &(&1.issue.id == issue.id)
             )
    end

    test "keeps unassigned and other rows in their order while it skips a resumable assignee", %{
      company: company,
      goal: goal,
      issue: issue,
      engineer: engineer,
      cto: cto
    } do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      _run =
        Cympho.GoalRunsFixtures.goal_run!(company, goal, %{
          started_at: DateTime.add(now, -3600, :second)
        })

      {:ok, _paused} = Agents.pause_agent(engineer, provider_breaker_reason(), rehome?: false)

      control = Repo.get_by!(Cympho.Issues.Issue, company_id: company.id, issue_number: 2)
      unassigned = Repo.get_by!(Cympho.Issues.Issue, company_id: company.id, issue_number: 3)
      assert control.assignee_id == cto.id

      Repo.update_all(
        from(i in Cympho.Issues.Issue, where: i.id == ^unassigned.id),
        set: [assignee_id: nil, updated_at: DateTime.add(now, -4 * 3600, :second)]
      )

      Repo.update_all(
        from(i in Cympho.Issues.Issue, where: i.id in ^[control.id, issue.id]),
        set: [updated_at: DateTime.add(now, -3 * 3600, :second)]
      )

      preview = Patrol.preview_company(company.id, todo_minutes: 60, in_progress_minutes: 60)
      assert Enum.map(preview, & &1.issue.id) == [unassigned.id, control.id]
    end
  end

  ## helpers

  defp pending_wakes(agent_id, reason) do
    Repo.all(
      from w in AgentWake,
        where: w.agent_id == ^agent_id and w.reason == ^reason and w.status == "pending"
    )
  end

  defp provider_breaker_reason do
    "Provider circuit breaker paused this agent after provider rate limiting. " <>
      "The hands-off run resumes this agent automatically; check credentials, quota or " <>
      "fallback profiles if it keeps happening."
  end
end
