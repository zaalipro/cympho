defmodule CymphoWeb.GoalRunLiveTest do
  @moduledoc """
  `/goals/:id/run` (spec 8.2-8.4, stage 1): the launch sheet, the control
  room and the report. `async: false`: the start tests register stand-ins for
  the Watchdog and the planner (`GoalRunsFixtures.stand_in_stops!/0`).
  """
  use CymphoWeb.LiveCase, async: false

  import Cympho.GoalRunsFixtures
  import CymphoWeb.R3PageHelpers

  alias Cympho.{Companies, Goals, Repo}

  setup do
    ctx = mission_company!()
    Map.put(ctx, :conn, conn_for(ctx.user, ctx.company))
  end

  describe "the page state" do
    test "with no run the page is the launch sheet", %{conn: conn, goal: goal} do
      {:ok, goal} = Goals.update_goal(goal, %{priority: "high"})

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        doc = main_doc(view)

        assert_r3_page(doc, page: "goal-run", h1: goal.title, kind: :deep, parent: "Goals")
        assert text(doc, ".crumb [aria-current]") == "Start a run"
        assert text(doc, ".head .chips .tag") == "Mission"
        assert text(doc, ".head .chips .prio .pt") == "High"
        assert has_element?(view, ~s(.head .chips a[href="/goals/#{goal.id}/edit"]), "Edit goal")
        refute has_element?(view, ".ctx a.from, .ctx a.ret")
      end
    end

    test "an open run opens the control room, running or paused", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      t = now()
      earlier = DateTime.add(t, -300, :second)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        started_at: earlier,
        idle_since: earlier,
        last_ticked_at: earlier,
        ended_at: DateTime.add(t, -180, :second),
        acknowledged_at: DateTime.add(t, -120, :second)
      })

      run = goal_run!(company, goal, %{started_at: DateTime.add(t, -60, :second)})

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        assert has_element?(view, ~s([data-run-state="room"]))
        assert text(main_doc(view), ".crumb [aria-current]") == "Control room"
      end

      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, ~s([data-run-state="room"]))

      render_patch(view, page_path(goal) <> "?start=1&from=/")
      assert_patch(view, page_path(goal) <> "?from=%2F")
      assert has_element?(view, ~s([data-run-state="room"]))
      assert text(main_doc(view), ~s(.ctx a.ret[href="/"])) == "Back to Home"

      {:ok, goal} = Goals.update_goal(goal, %{status: "active"})
      Repo.delete!(run)
      goal_run!(company, goal, %{status: :paused, paused_at: now()})

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        assert has_element?(view, ~s([data-run-state="room"]))
        assert text(main_doc(view), ".crumb [aria-current]") == "Control room"
      end
    end

    test "an ended run opens the report until it is acknowledged; ?start=1 opens the launch sheet",
         %{conn: conn, company: company, goal: goal} do
      run =
        goal_run!(company, goal, %{status: :ended, stop_reason: :owner_stopped, ended_at: now()})

      for query <- ["", "?start=0"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        assert has_element?(view, ~s([data-run-state="report"]))
        assert text(main_doc(view), ".crumb [aria-current]") == "Control room"
      end

      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"
      assert has_element?(view, ~s(.head .chips a[href="/goals/#{goal.id}/edit"]), "Edit goal")
      assert is_nil(Repo.reload!(run).acknowledged_at)

      run |> Ecto.Changeset.change(acknowledged_at: now()) |> Repo.update!()

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"
        assert has_element?(view, ~s(.head .chips a[href="/goals/#{goal.id}/edit"]), "Edit goal")
      end
    end

    test "a goal of another company goes back to Goals", %{conn: conn} do
      other = mission_company!()

      assert {:error, {:live_redirect, %{to: "/goals", flash: flash}}} =
               live(conn, page_path(other.goal))

      assert Phoenix.Flash.get(flash, :error) == "Goal not found"
    end

    test "a run recorded under another company is not this goal's run", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign #{unique}", slug: "foreign-run-#{unique}"})

      goal_run!(foreign_company, goal)

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"
      refute has_element?(view, "[data-run-state]")

      # The goal's own older report is not hidden by the newer row of the other company.
      older = DateTime.add(now(), -300, :second)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        started_at: older,
        ended_at: DateTime.add(older, 60, :second)
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, ~s([data-run-state="report"]))
    end

    test "a goal that is not an active mission goes to its Goal page, only in the launch state",
         %{conn: conn, company: company, goal: goal} do
      {:ok, child} =
        Goals.create_goal(%{
          company_id: company.id,
          parent_id: goal.id,
          goal_type: :initiative,
          title: "Child"
        })

      assert {:error, {:live_redirect, %{to: child_to}}} = live(conn, page_path(child))
      assert child_to == "/goals/#{child.id}"

      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      result = live(conn, page_path(goal))
      assert {:error, {:live_redirect, %{to: to}}} = result
      assert to == "/goals/#{goal.id}"
      {:ok, _view, html} = follow_redirect(result, conn)
      assert html =~ "Only an active mission can run hands-off."

      goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, ~s([data-run-state="report"]))
      assert text(main_doc(view), ".crumb [aria-current]") == "Control room"

      assert {:error, {:live_redirect, %{to: ^to, flash: flash}}} =
               live(conn, page_path(goal) <> "?start=1")

      assert Phoenix.Flash.get(flash, :error) == "Only an active mission can run hands-off."
    end

    test "opened from Home it offers Back to Home", %{conn: conn, goal: goal} do
      {:ok, view, _html} = live(conn, page_path(goal) <> "?from=/")
      assert text(main_doc(view), ~s(.ctx a.ret[href="/"])) == "Back to Home"
    end
  end

  defp conn_for(user, company) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end

  defp page_path(goal), do: "/goals/#{goal.id}/run"

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
