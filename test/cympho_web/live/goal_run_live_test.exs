defmodule CymphoWeb.GoalRunLiveTest do
  @moduledoc """
  `/goals/:id/run` (spec 8.2-8.4, stage 1): the launch sheet, the control
  room and the report. `async: false`: the start tests register stand-ins for
  the Watchdog and the planner (`GoalRunsFixtures.stand_in_stops!/0`).
  """
  use CymphoWeb.LiveCase, async: false

  import Cympho.GoalRunsFixtures
  import CymphoWeb.R3PageHelpers

  import Mock

  alias Cympho.{Companies, Goals, GoalRuns, Repo, Users}
  alias Cympho.GoalRuns.GoalRun

  @enabled_start "#goal-run-form .ink button.pw[type=submit]:not([disabled])"

  # The report's note on both ink cards (D135; the owner's sentence, 2026-12-06).
  @report_note "Finish with this report before you start work by hand under this goal. " <>
                 "Until you do, clean-up can take that work back for up to 15 minutes after " <>
                 "the run ended."

  setup do
    enable_goal_run_activation!()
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

  describe "launch sheet: ready" do
    test "the Limits ledger with its defaults, the contract and one primary", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, _permanent} =
        Cympho.Agents.create_agent(%{company_id: company.id, name: "New seat", role: :engineer})

      seats = GoalRuns.seats_filled(company.id)
      assert seats == 5
      stand_in_stops!()
      snapshot = %{Cympho.RuntimeAdmission.snapshot() | max_total_runs: 13, max_local_runs: 3}
      first_day = Date.utc_today()

      {:ok, view, _html} =
        with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
          live(conn, page_path(goal))
        end

      last_day = Date.utc_today()
      doc = main_doc(view)

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 1
      )

      assert has_element?(view, ~s(form#goal-run-form[aria-label="Start a run"]))
      assert texts(doc, ".ledger .lg-hd > span") == ["Limit", "Your number", "What it means"]

      assert texts(doc, ".lgr .fld > label") ==
               ["Most agents", "Spending limit for this goal", "Stop on", "Most runs"]

      assert Enum.map(Floki.find(doc, ".ledger .lgr"), &text(&1, ".lg-u, .lg-pre")) ==
               ["seats", "$", "", "runs"]

      assert has_element?(view, ~s(input[name="run[max_agents]"][value="#{seats + 3}"]))
      assert has_element?(view, ~s(input[name="run[max_runs]"][value="#{50 * (seats + 3)}"]))

      assert text(doc, ~s([data-limit="max_agents"] .lg-srv)) ==
               "This server runs 13 agents at once (3 on the local CLI)."

      [stop] = doc |> Floki.find(~s(input[name="run[stop_on]"])) |> Floki.attribute("value")
      stop = Date.from_iso8601!(stop)
      default_day = Date.add(stop, -14)
      assert default_day in Date.range(first_day, last_day)
      help = text(doc, ~s([data-limit="stop_on"] .fld .help))

      if default_day == last_day do
        assert help == "Today plus 14 days."
      else
        assert Enum.any?(Date.range(default_day, last_day), fn day ->
                 help == "Today plus #{Date.diff(stop, day)} days."
               end)
      end

      [spend] = Floki.attribute(doc, ~s(input[name="run[spend_limit_usd]"]), "value")
      assert Decimal.equal?(Decimal.new(spend), Decimal.new("100"))

      assert text(doc, ".ink .ink-h") == "The contract"
      assert text(doc, ".ink .kh > span") == "to start"
      assert text(doc, ".head .sub") == goal.description
      assert has_element?(view, @enabled_start, "Start run")
      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
      refute "Team" in texts(doc, ".frame h2, .frame h3")

      assert text(doc, ~s(section[aria-labelledby="gr-lim-t"] .card-h .meta)) ==
               "The CEO cannot change them."

      one = %{snapshot | max_total_runs: 1, max_local_runs: 1}

      {:ok, one_view, _html} =
        with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> one end do
          live(conn, page_path(goal))
        end

      assert text(main_doc(one_view), ~s([data-limit="max_agents"] .lg-srv)) ==
               "This server runs 1 agent at once (1 on the local CLI)."
    end

    test "fractional-cent headroom is the exact default and Start accepts it", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      seed_issues: [task | _]
    } do
      spend!(task, ceo, "12.345")
      assert Decimal.equal?(GoalRuns.company_headroom(company.id).left, Decimal.new("87.655"))
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))

      assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value="87.655"]))

      assert text(main_doc(view), ~s([data-limit="spend_limit_usd"] .fld .help)) ==
               "Only work under this goal counts. #{company.name}'s own limit has " <>
                 "$87.655 left for 30 days."

      assert has_element?(view, @enabled_start, "Start run")
      view |> form("#goal-run-form") |> render_submit()
      assert_patch(view, page_path(goal))
      saved = GoalRuns.active_run(company.id).spend_limit_usd
      assert Decimal.equal?(saved, Decimal.new("87.655"))
    end

    test "Most agents: seat marks, filled first, and what each number means", %{
      conn: conn,
      company: company,
      goal: goal,
      cto: cto,
      user: user
    } do
      seats = GoalRuns.seats_filled(company.id)

      cto
      |> Ecto.Changeset.change(
        status: :paused,
        governance_status: "paused",
        governance_reasoning: "Agent paused",
        paused_by_user_id: user.id,
        paused_at: now(),
        pause_reason: "Agent paused"
      )
      |> Repo.update!()

      variants = [
        %{config: %{"temporary" => true}},
        %{runtime_config: %{"temporary" => true}},
        %{runtime_config: %{"one_time" => true}}
      ]

      for {flags, index} <- Enum.with_index(variants, 1) do
        {:ok, _temp} =
          Cympho.Agents.create_agent(
            Map.merge(flags, %{
              name: "Temp seat #{index}",
              role: :engineer,
              status: :idle,
              company_id: company.id
            })
          )
      end

      assert GoalRuns.seats_filled(company.id) == seats
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert_marks = fn doc, total ->
        list = ~s([data-limit="max_agents"] ul.seats)
        [marks] = Floki.find(doc, list)
        filled = Floki.find(doc, list <> " > li.seat.fill")
        free = Floki.find(doc, list <> " > li.seat.free")

        assert Floki.attribute(marks, "aria-label") ==
                 ["#{total} seats: #{seats} filled, #{total - seats} free"]

        assert Floki.find(doc, list <> " > li") == filled ++ free
        assert length(filled) == seats
        assert length(filled) + length(free) == min(total, 50)
        assert Floki.attribute(free, "title") == List.duplicate("Free seat", length(free))
        # A screen reader hears who sits in each seat; the initials are decoration.
        assert texts(doc, list <> " > li.seat > .sr") == Floki.attribute(filled ++ free, "title")
        assert length(Floki.find(doc, list <> " > li.seat.fill > [aria-hidden=true]")) == seats
        assert Floki.find(doc, list <> " > li.seat.free > [aria-hidden]") == []
        titles = Floki.attribute(filled, "title")
        assert "#{cto.name}, CTO" in titles
        for i <- 1..3, do: refute("Temp seat #{i}, Engineer" in titles)

        assert text(doc, ~s([data-limit="max_agents"] .fld .help)) ==
                 "The CEO does not take a seat. #{seats} filled today, " <>
                   "#{total - seats} free to hire into."
      end

      assert_marks.(doc, seats + 3)
      view |> form("#goal-run-form", run: %{"max_agents" => "51"}) |> render_change()
      assert_marks.(main_doc(view), 51)

      assert text(doc, ~s([data-limit="spend_limit_usd"] .fld .help)) ==
               "Only work under this goal counts. #{company.name}'s own limit has " <>
                 "$100 left for 30 days."

      assert text(doc, ~s([data-limit="max_runs"] .fld .help)) ==
               "One agent on one task, once. About 50 per seat."

      assert text(doc, ".cf .help") ==
               "Agents work with full access to their task folder and a shell. " <>
                 "Cympho enforces these limits; the operating system does not."
    end

    test "the contract: five rows drawn from the numbers on the sheet", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      # Keep one real, filled seat so a one-seat limit passes the seat-floor check.
      for agent <- agents, agent.role not in [:ceo, :cto] do
        agent
        |> Ecto.Changeset.change(
          status: :terminated,
          governance_status: "terminated",
          terminated_at: now()
        )
        |> Repo.update!()
      end

      stand_in_stops!()
      seats = GoalRuns.seats_filled(company.id)
      assert seats == 1
      {:ok, view, _html} = live(conn, page_path(goal))

      contract_rows = fn ->
        doc = main_doc(view)
        items = Floki.find(doc, ".ink .conseq li")
        assert length(items) == 5
        assert length(Floki.find(doc, ".ink .conseq li > svg.g")) == 5

        for item <- items do
          assert [_glyph] = Floki.find(item, "svg.g")
          assert Floki.find(item, ".spin") == []
        end

        texts(doc, ".ink .conseq li")
      end

      rows = contract_rows.()

      [stop] =
        view
        |> main_doc()
        |> Floki.find(~s(input[name="run[stop_on]"]))
        |> Floki.attribute("value")

      default = Date.from_iso8601!(stop)
      default_day = Calendar.strftime(default, "%a %-d %b")

      assert Enum.at(rows, 0) ==
               "The CEO plans the work, hires into the 3 free seats and reviews what comes back."

      assert Enum.at(rows, 1) ==
               "Agents decide, or pass it up to the CEO. " <>
                 "Only Ask me first and Plan first tasks still come to you. " <>
                 "Agents paused by a circuit breaker may resume across this company."

      assert Enum.at(rows, 2) ==
               "It stops at the first of: goal met, $100 spent, 200 runs, #{default_day}."

      assert Enum.at(rows, 3) ==
               "When it stops, work under this goal is asked to stop. " <>
                 "Work under other goals is not touched."

      edited = Date.add(default, 3)
      stop_day = Calendar.strftime(edited, "%a %-d %b")

      view
      |> form("#goal-run-form",
        run: %{
          "max_agents" => "#{seats + 5}",
          "spend_limit_usd" => "40",
          "stop_on" => Date.to_iso8601(edited),
          "max_runs" => "120"
        }
      )
      |> render_change()

      rows = contract_rows.()

      assert Enum.at(rows, 0) ==
               "The CEO plans the work, hires into the 5 free seats and reviews what comes back."

      assert Enum.at(rows, 2) ==
               "It stops at the first of: goal met, $40 spent, 120 runs, #{stop_day}."

      view
      |> form("#goal-run-form", run: %{"max_runs" => "1", "stop_on" => Date.to_iso8601(edited)})
      |> render_change()

      assert Enum.at(contract_rows.(), 2) ==
               "It stops at the first of: goal met, $40 spent, 1 run, #{stop_day}."

      assert Floki.attribute(Floki.find(main_doc(view), "ul.seats"), "aria-label") ==
               ["6 seats: 1 filled, 5 free"]

      view
      |> form("#goal-run-form", run: %{"max_agents" => "1", "stop_on" => Date.to_iso8601(edited)})
      |> render_change()

      assert Floki.attribute(Floki.find(main_doc(view), "ul.seats"), "aria-label") ==
               ["1 seat: 1 filled, 0 free"]
    end

    test "the last row names where the end message goes, or asks for a channel", %{
      conn: conn,
      company: company,
      user: user,
      goal: goal
    } do
      {:ok, member} =
        Users.create_user(%{name: "Another member", email: "other-#{company.id}@example.com"})

      {:ok, _membership} =
        Companies.create_membership(%{user_id: member.id, company_id: company.id, role: "member"})

      {:ok, _pref} = Users.upsert_notification_pref(member.id, "email", %{enabled: true})
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      off = "Run alerts are off for you. Turn them on in Settings."
      assert List.last(texts(main_doc(view), ".ink .conseq li")) == off

      for {channel, enabled, config, expected} <- [
            {"email", true, %{}, "Run alerts go to #{user.email}."},
            {"email", true, %{"events" => %{"goal_run_ended" => false}}, off},
            {"telegram", true, %{}, off},
            {"webhook", false, %{}, off},
            {"webhook", true, %{}, "Run alerts are on."},
            {"email", true, %{}, "Run alerts go to #{user.email}."}
          ] do
        {:ok, _pref} =
          Users.upsert_notification_pref(user.id, channel, %{enabled: enabled, config: config})

        {:ok, view, _html} = live(conn, page_path(goal))
        assert List.last(texts(main_doc(view), ".ink .conseq li")) == expected
      end
    end

    test "unreadable alert events count as off without replacing a blocker note", %{
      conn: conn,
      user: user,
      goal: goal
    } do
      {:ok, _pref} =
        Users.upsert_notification_pref(user.id, "email", %{
          enabled: true,
          config: %{"events" => "unreadable"}
        })

      {:ok, blocked, _html} = live(conn, page_path(goal))

      assert text(main_doc(blocked), ".ink .ink-note") ==
               "Agents are switched off on this server."

      refute has_element?(blocked, ".ink .conseq")

      stand_in_stops!()
      {:ok, ready, _html} = live(conn, page_path(goal))
      assert has_element?(ready, @enabled_start, "Start run")

      assert List.last(texts(main_doc(ready), ".ink .conseq li")) ==
               "Run alerts are off for you. Turn them on in Settings."
    end

    test "a number below the team shows its error under the field while typing", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      seats = GoalRuns.seats_filled(company.id)
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")
      view |> form("#goal-run-form", run: %{"max_agents" => "1"}) |> render_change()
      doc = main_doc(view)

      assert text(doc, ~s([data-limit="max_agents"] .err)) ==
               "must be at least #{seats}, the seats filled today"

      assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
               "Enter valid limits to see when it stops."

      assert has_element?(view, @enabled_start, "Start run")

      view
      |> form("#goal-run-form",
        run: %{"max_agents" => "#{seats + 3}", "max_runs" => "2147483647"}
      )
      |> render_change()

      doc = main_doc(view)
      [stop] = Floki.attribute(doc, ~s(input[name="run[stop_on]"]), "value")
      stop_day = stop |> Date.from_iso8601!() |> Calendar.strftime("%a %-d %b")

      assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
               "It stops at the first of: goal met, $100 spent, 2147483647 runs, #{stop_day}."

      view |> form("#goal-run-form", run: %{"max_runs" => "2147483648"}) |> render_change()
      doc = main_doc(view)

      assert text(doc, ~s([data-limit="max_runs"] .err)) ==
               "must be less than or equal to 2147483647"

      refute has_element?(view, ~s([data-limit="max_agents"] .err))

      assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
               "Enter valid limits to see when it stops."

      view |> form("#goal-run-form") |> render_submit()
      assert GoalRuns.active_run(company.id) == nil
    end

    test "nonfinite spending and trailing input show an error without crashing the preview", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))

      for {amount, error} <- [
            {"Infinity", "is invalid"},
            {"-Infinity", "is invalid"},
            {"NaN", "is invalid"},
            {"12junk", "is invalid"},
            {"", "can't be blank"},
            {"150.00",
             "is $150.00, more than the $100.00 left of the company's own limit for 30 days"}
          ] do
        view |> form("#goal-run-form", run: %{"spend_limit_usd" => amount}) |> render_change()
        doc = main_doc(view)
        assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value="#{amount}"]))
        assert text(doc, ~s([data-limit="spend_limit_usd"] .err)) == error

        assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
                 "Enter valid limits to see when it stops."

        assert has_element?(view, @enabled_start, "Start run")

        view |> form("#goal-run-form") |> render_submit()
        assert text(main_doc(view), ~s([data-limit="spend_limit_usd"] .err)) == error
        assert GoalRuns.active_run(company.id) == nil
        assert Process.alive?(view.pid)
      end
    end

    test "the spend ceiling holds while typing and on direct Start without a company limit", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      field_error = ~s([data-limit="spend_limit_usd"] .err)
      ceiling = "must be less than $1,000,000,000"
      incomplete = "Enter valid limits to see when it stops."
      assert has_element?(view, @enabled_start, "Start run")
      view |> form("#goal-run-form", run: %{"spend_limit_usd" => "1e400"}) |> render_change()
      assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value="1e400"]))
      assert text(main_doc(view), field_error) == ceiling
      assert Enum.at(texts(main_doc(view), ".ink .conseq li"), 2) == incomplete

      [policy] = Cympho.Finances.list_budget_policies(company.id, is_active: true)
      {:ok, _policy} = Cympho.Finances.update_budget_policy(policy, %{is_active: false})
      assert GoalRuns.company_headroom(company.id) == nil
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value=""]))

      assert text(doc, ~s([data-limit="spend_limit_usd"] .fld .help)) ==
               "Only work under this goal counts."

      refute has_element?(view, "#goal-run-form .fld .err")
      assert Enum.at(texts(doc, ".ink .conseq li"), 2) == incomplete

      # No validate event first: a quick Enter must not save either amount.
      for amount <- ["1e400", "1000000000"] do
        assert has_element?(view, @enabled_start, "Start run")
        view |> form("#goal-run-form", run: %{"spend_limit_usd" => amount}) |> render_submit()
        assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value="#{amount}"]))
        assert text(main_doc(view), field_error) == ceiling
        assert Enum.at(texts(main_doc(view), ".ink .conseq li"), 2) == incomplete
        assert GoalRuns.active_run(company.id) == nil
      end

      assert has_element?(view, @enabled_start, "Start run")

      view
      |> form("#goal-run-form", run: %{"spend_limit_usd" => "999999999.99"})
      |> render_submit()

      assert_patch(view, page_path(goal))
      assert %GoalRun{status: :running, spend_limit_usd: spend} = GoalRuns.active_run(company.id)
      assert Decimal.equal?(spend, Decimal.new("999999999.99"))
    end

    test "patching the open launch sheet keeps typed values and visible errors", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, other} = Goals.create_goal(%{company_id: company.id, title: "Second mission"})
      seats = GoalRuns.seats_filled(company.id)
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")
      picker = "#goal-run-form-#{goal.id}_stop_on-picker[data-picker]"
      assert has_element?(view, picker)

      view
      |> form("#goal-run-form", run: %{"max_agents" => "1", "max_runs" => "31"})
      |> render_change()

      error = "must be at least #{seats}, the seats filled today"
      assert text(main_doc(view), ~s([data-limit="max_agents"] .err)) == error

      renamed = goal |> Ecto.Changeset.change(title: "Renamed mission") |> Repo.update!()
      assert text(main_doc(view), ".head h1") == goal.title
      render_patch(view, page_path(goal))
      assert text(main_doc(view), ".head h1") == renamed.title
      assert text(main_doc(view), ~s([data-limit="max_agents"] .err)) == error
      assert has_element?(view, ~s(input[name="run[max_agents]"][value="1"]))
      assert has_element?(view, ~s(input[name="run[max_runs]"][value="31"]))
      assert has_element?(view, picker)

      render_patch(view, page_path(other))
      assert text(main_doc(view), ".head h1") == other.title
      assert has_element?(view, ~s(input[name="run[max_agents]"][value="#{seats + 3}"]))
      assert has_element?(view, ~s(input[name="run[max_runs]"][value="#{50 * (seats + 3)}"]))
      assert has_element?(view, "#goal-run-form-#{other.id}_stop_on-picker[data-picker]")
      refute has_element?(view, picker)
      refute has_element?(view, "#goal-run-form .fld .err")

      render_patch(view, "/goals/#{Ecto.UUID.generate()}/run")
      assert_redirect(view, "/goals")
    end

    test "from an ended run the numbers are prefilled and Cancel goes back to the report", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      t = now()

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :spend_limit,
          started_at: DateTime.add(t, -60, :second),
          idle_since: t,
          last_ticked_at: t,
          ended_at: t,
          max_agents: 9,
          max_runs: 300,
          stop_on: DateTime.add(t, 3 * 86_400, :second),
          spend_limit_usd: Decimal.new("70.123")
        })

      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      assert has_element?(view, @enabled_start, "Start run")
      doc = main_doc(view)
      stop = run.stop_on |> DateTime.to_date() |> Date.to_iso8601()

      assert has_element?(view, ~s(input[name="run[max_agents]"][value="9"]))
      assert has_element?(view, ~s(input[name="run[max_runs]"][value="300"]))
      assert has_element?(view, ~s(input[name="run[spend_limit_usd]"][value="70.123"]))
      assert has_element?(view, ~s(input[name="run[stop_on]"][value="#{stop}"]))

      assert text(doc, ~s(section[aria-labelledby="gr-lim-t"] .card-h .meta)) ==
               "A new run counts from zero."

      assert is_nil(Repo.reload!(run).acknowledged_at)
      view |> element(~s(.ink a.pd[href="/goals/#{goal.id}/run"]), "Cancel") |> render_click()
      assert_patch(view, page_path(goal))
      refute has_element?(view, "#goal-run-form")
      assert has_element?(view, ~s([data-run-state="report"]))
      assert is_nil(Repo.reload!(run).acknowledged_at)
    end

    test "an expired prefilled stop date stays unchanged until the owner corrects it", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      t = DateTime.add(now(), -1, :second)
      started = DateTime.add(t, -3 * 86_400, :second)

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: started,
          idle_since: started,
          last_ticked_at: t,
          stop_on: DateTime.add(t, -86_400, :second),
          ended_at: t,
          spend_limit_usd: Decimal.new("50")
        })

      stand_in_stops!()
      stop = run.stop_on |> DateTime.to_date() |> Date.to_iso8601()
      first_day = Date.utc_today()
      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      last_day = Date.utc_today()
      doc = main_doc(view)
      assert has_element?(view, "form#goal-run-form[novalidate]")
      assert text(doc, ~s([data-limit="stop_on"] .err)) == "must be in the future"
      assert has_element?(view, ~s(input[name="run[stop_on]"][value="#{stop}"]))
      native = ~s(input[type="date"][data-picker-native][name="run[stop_on]"])
      [min] = doc |> Floki.find(native) |> Floki.attribute("min")
      assert Date.add(Date.from_iso8601!(min), -1) in Date.range(first_day, last_day)
      [wrapper_min] = Floki.attribute(doc, ~s([data-limit="stop_on"] [data-picker]), "data-min")
      assert Date.add(Date.from_iso8601!(wrapper_min), -1) in Date.range(first_day, last_day)

      assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
               "Enter valid limits to see when it stops."

      assert has_element?(view, @enabled_start, "Start run")
      view |> form("#goal-run-form") |> render_submit()
      assert text(main_doc(view), ~s([data-limit="stop_on"] .err)) == "must be in the future"
      assert GoalRuns.active_run(company.id) == nil
      assert Repo.reload!(run).acknowledged_at == nil

      future = Date.utc_today() |> Date.add(2) |> Date.to_iso8601()
      view |> form("#goal-run-form", run: %{"stop_on" => future}) |> render_change()
      stop_day = future |> Date.from_iso8601!() |> Calendar.strftime("%a %-d %b")

      assert Enum.at(texts(main_doc(view), ".ink .conseq li"), 2) ==
               "It stops at the first of: goal met, $50 spent, #{run.max_runs} runs, #{stop_day}."

      assert has_element?(view, @enabled_start, "Start run")
      view |> form("#goal-run-form", run: %{"stop_on" => future}) |> render_submit()
      assert_patch(view, page_path(goal))
      assert has_element?(view, ~s([data-run-state="room"]))
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
      assert %GoalRun{status: :running} = replacement = GoalRuns.active_run(company.id)
      assert replacement.id != run.id
      assert replacement.goal_id == goal.id
      assert DateTime.to_date(replacement.stop_on) == Date.from_iso8601!(future)
    end

    test "a prefilled number that no longer fits shows its error on arrival", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      seats = GoalRuns.seats_filled(company.id)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        ended_at: now(),
        max_agents: seats - 1
      })

      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      assert has_element?(view, ~s(input[name="run[max_agents]"][value="#{seats - 1}"]))

      assert text(main_doc(view), ~s([data-limit="max_agents"] .err)) ==
               "must be at least #{seats}, the seats filled today"
    end
  end

  describe "launch sheet: cannot start" do
    test "agents switched off: one note, Cancel stays, no primary", %{conn: conn, goal: goal} do
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 0
      )

      assert texts(doc, ".ink .ink-note") == ["Agents are switched off on this server."]
      assert texts(doc, ".ink .conseq li") == []
      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
      assert has_element?(view, ~s(input[name="run[max_agents]"]))
    end

    test "the company is paused", %{conn: conn, company: company, goal: goal} do
      {:ok, _paused} =
        Companies.execute_company_update(company, %{
          status: "paused",
          paused_at: now(),
          paused_reason: "maintenance"
        })

      {:ok, view, _html} = live(conn, page_path(goal))

      assert texts(main_doc(view), ".ink .ink-note") ==
               ["#{company.name} is paused. Resume it first."]

      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
      refute has_element?(view, ".pw, .ink .conseq li")
    end

    test "another goal has a run open, with a link to it", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, other} = Goals.create_goal(%{title: "Second mission", company_id: company.id})
      goal_run!(company, other)

      {:ok, view, _html} = live(conn, page_path(goal))

      doc = main_doc(view)
      assert texts(doc, ".ink .ink-note") == ["Another goal has a run open."]
      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")

      assert has_element?(
               view,
               ~s(.ink a[href="/goals/#{other.id}/run"]),
               "Open its control room"
             )

      refute has_element?(view, ".pw, .ink .conseq li")
    end

    test "the CEO was paused by a person, with a link to the CEO", %{
      conn: conn,
      user: user,
      ceo: ceo,
      goal: goal
    } do
      ceo
      |> Ecto.Changeset.change(
        status: :paused,
        governance_status: "paused",
        paused_by_user_id: user.id,
        paused_at: now(),
        pause_reason:
          "Provider circuit breaker paused this agent after provider rate limiting. " <>
            "Fix credentials, quota, or fallback profiles, then resume the agent."
      )
      |> Repo.update!()

      stand_in_stops!()

      {:ok, view, _html} = live(conn, page_path(goal))

      doc = main_doc(view)
      assert texts(doc, ".ink .ink-note") == ["#{ceo.name} is paused. Resume the CEO first."]
      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")

      assert has_element?(
               view,
               ~s(.ink a[href="/agents/#{ceo.id}?tab=dashboard"]),
               "Open #{ceo.name}"
             )

      refute has_element?(view, ".pw, .ink .conseq li")
    end

    test "either termination field or pending approval makes the CEO unusable", %{
      conn: conn,
      ceo: ceo,
      goal: goal
    } do
      stand_in_stops!()

      for attrs <- [
            [status: :terminated, governance_status: "active"],
            [status: :idle, governance_status: "terminated"],
            [status: :pending_approval, governance_status: "active"],
            [status: :idle, governance_status: "pending_approval"]
          ] do
        Repo.reload!(ceo) |> Ecto.Changeset.change(attrs) |> Repo.update!()
        {:ok, view, _html} = live(conn, page_path(goal))

        doc = main_doc(view)

        assert texts(doc, ".ink .ink-note") ==
                 ["This company has no active CEO. Hire or approve one first."]

        assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
        refute has_element?(view, ".pw, .ink .conseq li")
      end
    end

    test "a member who may not control runtime sees why", %{company: company, goal: goal} do
      {:ok, member} =
        Users.create_user(%{
          email: "member-#{System.unique_integer([:positive])}@example.com",
          name: "Member",
          password: "password1234"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company.id,
          role: "member",
          is_board_member: false
        })

      stand_in_stops!()
      {:ok, view, _html} = live(conn_for(member, company), page_path(goal))
      doc = main_doc(view)

      assert texts(doc, ".ink .ink-note") ==
               ["Only owners, admins, or board members can control runtime."]

      assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
      refute has_element?(view, ".pw, .ink .conseq li")

      view |> form("#goal-run-form") |> render_submit()
      assert GoalRuns.latest_run(goal.id) == nil

      assert texts(main_doc(view), ".ink .ink-note") ==
               ["Only owners, admins, or board members can control runtime."]
    end
  end

  describe "launch sheet: Start run" do
    test "a refused retry keeps every input and the old report unacknowledged", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      t = now()

      %{id: old_id} =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: DateTime.add(t, -60, :second),
          idle_since: t,
          last_ticked_at: t,
          ended_at: t,
          spend_limit_usd: Decimal.new("75")
        })

      stand_in_stops!()

      params = %{
        "max_agents" => "9",
        "max_runs" => "120",
        "spend_limit_usd" => "42.125",
        "stop_on" => Date.utc_today() |> Date.add(4) |> Date.to_iso8601()
      }

      {:error, collision} =
        goal
        |> GoalRuns.change_start(params)
        |> Ecto.Changeset.add_error(:company_id, "has already been taken")
        |> Ecto.Changeset.apply_action(:insert)

      assert Keyword.keys(collision.errors) == [:company_id]
      day = params["stop_on"] |> Date.from_iso8601!() |> Calendar.strftime("%a %-d %b")

      for reason <- [:start_too_soon, :stale_state, collision] do
        with_mock GoalRuns, [:passthrough], start: fn _, _, _ -> {:error, reason} end do
          {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
          refute has_element?(view, ".flash-msg.err")
          view |> form("#goal-run-form", run: params) |> render_submit()
          doc = main_doc(view)

          assert text(doc, ".head h1 ~ .flash-line .flash-msg.err") ==
                   "Please try Start again in a moment."

          assert length(Floki.find(doc, ".flash-msg.err")) == 1
          assert has_element?(view, @enabled_start, "Start run")

          for {field, value} <- Map.delete(params, "stop_on") do
            assert has_element?(view, ~s(input[name="run[#{field}]"][value="#{value}"]))
          end

          assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
                   "It stops at the first of: goal met, $42.13 spent, 120 runs, #{day}."

          assert %GoalRun{id: ^old_id, acknowledged_at: nil} = GoalRuns.latest_run(goal.id)
        end
      end
    end

    test "Start on a mission completed after the sheet opened goes to its Goal page", %{
      conn: conn,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")

      {:ok, _completed} = Goals.update_goal(goal, %{status: "completed"})
      view |> form("#goal-run-form") |> render_submit()
      flash = assert_redirect(view, "/goals/#{goal.id}")
      assert flash["error"] == "Only an active mission can run hands-off."
      assert GoalRuns.latest_run(goal.id) == nil
    end

    test "Start on a goal deleted after the sheet opened goes to Goals", %{conn: conn, goal: goal} do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")

      Repo.delete!(goal)
      view |> form("#goal-run-form") |> render_submit()
      flash = assert_redirect(view, "/goals")
      assert flash["error"] == "Goal not found"
    end

    test "Start opens the room if another tab already started this goal", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")

      %{id: open_id} = goal_run!(company, goal, %{spend_limit_usd: Decimal.new("50")})
      view |> form("#goal-run-form") |> render_submit()

      assert has_element?(view, ~s([data-run-state="room"]))
      refute has_element?(view, ".ink .ink-note", "Another goal has a run open.")
      assert %GoalRun{id: ^open_id, status: :running} = GoalRuns.latest_run(goal.id)
    end

    test "Start run starts the run, kicks the planner and opens the control room", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      company_id = company.id
      seats = GoalRuns.seats_filled(company.id)
      stop = Date.utc_today() |> Date.add(10) |> Date.to_iso8601()
      {:ok, view, _html} = live(conn, page_path(goal))

      view
      |> form("#goal-run-form",
        run: %{
          "max_agents" => "#{seats + 1}",
          "spend_limit_usd" => "50",
          "stop_on" => stop,
          "max_runs" => "60"
        }
      )
      |> render_submit()

      assert_patch(view, page_path(goal))
      run = GoalRuns.active_run(company.id)
      assert %GoalRun{status: :running, max_agents: max_agents, max_runs: 60} = run
      assert max_agents == seats + 1
      assert Decimal.equal?(run.spend_limit_usd, Decimal.new("50"))
      assert DateTime.to_date(run.stop_on) == Date.from_iso8601!(stop)
      assert_receive {:plan_company, ^company_id}
      assert has_element?(view, ~s([data-run-state="room"]))
      assert has_element?(view, ~s(.head [phx-click="pause_run"]), "Pause run")
    end

    test "the retry message does not outlive the next Start", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))

      with_mock GoalRuns, [:passthrough], start: fn _, _, _ -> {:error, :start_too_soon} end do
        view |> form("#goal-run-form") |> render_submit()
        assert has_element?(view, ".flash-msg.err", "Please try Start again in a moment.")
      end

      view |> form("#goal-run-form", run: %{"max_agents" => "1"}) |> render_submit()
      assert has_element?(view, ~s([data-limit="max_agents"] .err))
      refute has_element?(view, ".flash-msg.err")
      assert GoalRuns.active_run(company.id) == nil
    end

    test "a number below the team shows its error and starts nothing", %{
      conn: conn,
      goal: goal
    } do
      stand_in_stops!()
      seats = GoalRuns.seats_filled(goal.company_id)
      {:ok, view, _html} = live(conn, page_path(goal))

      view |> form("#goal-run-form", run: %{"max_agents" => "1"}) |> render_submit()
      doc = main_doc(view)

      field = ~s([data-limit="max_agents"] .err)
      error = "must be at least #{seats}, the seats filled today"
      assert text(doc, field) == error

      assert Enum.at(texts(doc, ".ink .conseq li"), 2) ==
               "Enter valid limits to see when it stops."

      refute has_element?(view, ".flash-msg.err", "Please try Start again in a moment.")
      assert GoalRuns.latest_run(goal.id) == nil
      refute_received {:plan_company, _}

      view |> form("#goal-run-form") |> render_change()
      assert text(main_doc(view), field) == error

      with_mock GoalRuns, [:passthrough], start: fn _, _, _ -> {:error, :agents_off} end do
        view |> form("#goal-run-form") |> render_submit()
      end

      doc = main_doc(view)
      assert texts(doc, ".ink .ink-note") == ["Agents are switched off on this server."]
      assert text(doc, field) == error
    end

    test "submitting a sheet that cannot start starts nothing", %{conn: conn, goal: goal} do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, @enabled_start, "Start run")

      # The stand-in's on_exit restores the original options.
      opts = Application.fetch_env!(:cympho, :orchestrator)
      Application.put_env(:cympho, :orchestrator, Keyword.put(opts, :enabled, false))
      view |> form("#goal-run-form") |> render_submit()

      assert texts(main_doc(view), ".ink .ink-note") ==
               ["Agents are switched off on this server."]

      refute has_element?(view, ".pw")
      view |> form("#goal-run-form") |> render_submit()
      assert GoalRuns.latest_run(goal.id) == nil
    end

    test "an event whose run is not a form does nothing", %{conn: conn, goal: goal} do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))

      for event <- ["validate", "start_run"] do
        render_hook(view, event, %{"run" => "bad"})
        assert has_element?(view, @enabled_start, "Start run")
      end

      assert GoalRuns.latest_run(goal.id) == nil
    end
  end

  describe "control room head" do
    test "running: the status and day line, Pause run then Stop run last with its confirm, no primary",
         %{conn: conn, company: company, goal: goal} do
      started = DateTime.add(now(), -25 * 3_600, :second)

      goal_run!(company, goal, %{
        started_at: started,
        stop_on: DateTime.add(started, 14 * 86_400, :second)
      })

      first_date = Date.utc_today()
      {:ok, view, _html} = live(conn, page_path(goal))
      last_date = Date.utc_today()
      doc = main_doc(view)
      stamp = Calendar.strftime(started, "%a %-d %b, %H:%M")

      day_lines =
        for date <- [first_date, last_date] do
          day = Date.diff(date, DateTime.to_date(started)) + 1
          "Running · day #{day} of 14 · started #{stamp}"
        end

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 0
      )

      assert text(doc, ".head .sub") in day_lines
      assert texts(doc, ".head .chips .pl") == ["Pause run", "Stop run"]

      stop = doc |> Floki.find(".head .chips .pl") |> List.last()
      assert Floki.attribute(stop, "class") == ["pl warn"]

      assert Floki.attribute(stop, "data-confirm") ==
               ["Stop this run? Work under this goal is asked to stop."]
    end

    test "Pause run pauses the run; Resume run resumes it", %{company: company, goal: goal} do
      goal_run!(company, goal)
      company_id = company.id

      {:ok, member} =
        Users.create_user(%{
          email: "board-#{System.unique_integer([:positive])}@example.com",
          name: "Board member"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company_id,
          role: "member",
          is_board_member: true
        })

      {:ok, view, _html} = live(conn_for(member, company), page_path(goal))
      refute has_element?(view, ".head .late")
      view |> element(~s(button[phx-click="pause_run"])) |> render_click()
      assert %GoalRun{status: :paused, paused_at: at} = GoalRuns.active_run(company_id)

      doc = main_doc(view)
      assert text(doc, ".head .sub") =~ "Paused · day "
      assert has_element?(view, ~s(.head .sub .stw svg.g.c-stop use[href="#g-stop"]))
      refute has_element?(view, ".head .sub .stw .spin")

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 0
      )

      assert texts(doc, ".head .chips .pl") == ["Resume run", "Stop run"]

      assert text(doc, ".now.waiting .now-t > span") ==
               "Paused at #{Calendar.strftime(at, "%H:%M")}"

      assert text(doc, ".now.waiting .now-t small") == "The stop date does not move."

      stand_in_stops!()
      view |> element(~s(button[phx-click="resume_run"])) |> render_click()
      assert_receive {:plan_company, ^company_id}
      assert %GoalRun{status: :running} = GoalRuns.active_run(company_id)
      doc = main_doc(view)
      assert text(doc, ".head .sub .stw") == "Running"
      assert texts(doc, ".head .chips .pl") == ["Pause run", "Stop run"]
    end

    test "a paused run with work in flight says it is finishing", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      paused_at = DateTime.add(now(), -5 * 60, :second)
      started = DateTime.add(paused_at, -60, :second)

      goal_run!(company, goal, %{
        status: :paused,
        started_at: started,
        idle_since: started,
        last_ticked_at: started,
        paused_at: paused_at
      })

      engineer = Enum.find(agents, &(&1.role == :engineer))

      agent_run!(engineer, goal_task!(company, goal), %{
        status: "running",
        started_at: started,
        completed_at: nil
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, ".now.waiting .now-t small") == "1 run is finishing."

      assert text(doc, ".now.waiting .now-t > span") ==
               "Paused at #{Calendar.strftime(paused_at, "%H:%M")}"

      view |> element(~s(button[phx-click="stop_run"])) |> render_click()
      assert %GoalRun{status: :ended, stop_reason: :owner_stopped} = GoalRuns.latest_run(goal.id)
      assert has_element?(view, ~s([data-run-state="report"]))
    end

    test "paused finishing counts goal heartbeat rows, not agents or unrelated work", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      goal_run!(company, goal, %{status: :paused, paused_at: now()})
      {:ok, other} = Goals.create_goal(%{company_id: company.id, title: "Other mission"})
      engineer = Enum.find(agents, &(&1.role == :engineer))
      agent_run!(engineer, goal_task!(company, other), %{status: "running", completed_at: nil})

      agent_run!(engineer, goal_task!(company, goal), %{
        status: "pending",
        started_at: nil,
        completed_at: nil
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.waiting .now-t small") == "The stop date does not move."

      for _ <- 1..2 do
        agent_run!(engineer, goal_task!(company, goal), %{status: "running", completed_at: nil})
      end

      # A paused agent can still have several in-flight rows; every running goal row counts.
      engineer |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.waiting .now-t small") == "2 runs are finishing."
    end

    test "Stop run ends the run as stopped by the owner", %{
      conn: conn,
      user: owner,
      company: company,
      goal: goal
    } do
      membership = Companies.get_membership(owner.id, company.id)

      {:ok, %{role: "owner", is_board_member: false}} =
        Companies.update_membership(membership, %{is_board_member: false})

      %{id: run_id} = goal_run!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))
      render_patch(view, page_path(goal) <> "?start=1&from=/")
      assert_patch(view, page_path(goal) <> "?from=%2F")
      assert has_element?(view, ~s([data-run-state="room"]))

      render_click(view, "stop_run", %{"id" => Ecto.UUID.generate()})
      assert %GoalRun{id: ^run_id, status: :running} = GoalRuns.active_run(company.id)

      view |> element(~s(button[phx-click="stop_run"])) |> render_click()

      assert %GoalRun{status: :ended, stop_reason: :owner_stopped} = GoalRuns.latest_run(goal.id)
      assert has_element?(view, ~s([data-run-state="report"]))
      refute has_element?(view, ~s(button[phx-click="pause_run"]))
    end

    test "a member who may not control runtime gets the reason, and the run is unchanged", %{
      user: owner,
      company: company,
      goal: goal
    } do
      run = goal_run!(company, goal)

      {:ok, member} =
        Users.create_user(%{
          email: "member-#{System.unique_integer([:positive])}@example.com",
          name: "Member",
          password: "password1234"
        })

      {:ok, _membership} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company.id,
          role: "member",
          is_board_member: false
        })

      {:ok, view, _html} = live(conn_for(member, company), page_path(goal))
      view |> element(~s(button[phx-click="pause_run"])) |> render_click()

      doc = main_doc(view)

      assert texts(doc, ~s(.head[data-run-state="room"] h1 ~ .flash-line .flash-msg.err)) ==
               ["Only owners, admins, or board members can control runtime."]

      assert length(Floki.find(doc, ".flash-msg.err")) == 1
      assert %GoalRun{status: :running} = GoalRuns.active_run(company.id)

      # A click that arrives after the room became the report says nothing.
      {:ok, _ended} = GoalRuns.stop(run, owner)
      {:ok, view, _html} = live(conn_for(member, company), page_path(goal))
      render_click(view, "pause_run", %{"id" => run.id})
      assert has_element?(view, ~s([data-run-state="report"]))
      refute has_element?(view, ".flash-msg.err")
    end

    test "a refusal reloads the room and does not outlive a click that works", %{
      company: company,
      goal: goal
    } do
      run = goal_run!(company, goal)

      {:ok, member} =
        Users.create_user(%{
          email: "member-#{System.unique_integer([:positive])}@example.com",
          name: "Member",
          password: "password1234"
        })

      {:ok, membership} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company.id,
          role: "member",
          is_board_member: false
        })

      {:ok, view, _html} = live(conn_for(member, company), page_path(goal))
      # The run is paused elsewhere; this page still shows Pause run. Written to the row with
      # no broadcast: a published Pause would also redraw this page a second later.
      run |> Ecto.Changeset.change(status: :paused, paused_at: now()) |> Repo.update!()
      view |> element(~s(button[phx-click="pause_run"])) |> render_click()

      doc = main_doc(view)

      assert texts(doc, ".flash-msg.err") ==
               ["Only owners, admins, or board members can control runtime."]

      assert texts(doc, ".head .chips .pl") == ["Resume run", "Stop run"]

      {:ok, _board} = Companies.update_membership(membership, %{is_board_member: true})
      stand_in_stops!()
      view |> element(~s(button[phx-click="resume_run"])) |> render_click()
      assert %GoalRun{status: :running} = GoalRuns.active_run(company.id)
      refute has_element?(view, ".flash-msg.err")
    end

    test "the Now capsule counts who is working and says what the CEO does", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      agents: agents
    } do
      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      goal_run!(company, goal, %{planning_issue_id: planning.id})
      engineer = Enum.find(agents, &(&1.role == :engineer))
      outside = goal_task!(company, goal, %{goal_id: nil, assignee_id: engineer.id})
      agent_run!(engineer, outside, %{status: "running", completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "1 working"
      refute has_element?(view, ".now.working .now-t small")

      ordinary = goal_task!(company, goal, %{assignee_id: ceo.id})
      ceo |> Ecto.Changeset.change(status: :running) |> Repo.update!()
      turn = agent_run!(ceo, ordinary, %{status: "running", completed_at: nil})
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, ".now.working .now-t > span") == "2 working"

      assert text(doc, ".now.working .now-t small") ==
               "The CEO plans again when this work is done."

      t = now()
      turn |> Ecto.Changeset.change(status: "completed", completed_at: t) |> Repo.update!()

      planning_turn =
        agent_run!(ceo, planning, %{status: "running", started_at: t, completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, ".now.working .now-t > span") == "2 working"
      assert text(doc, ".now.working .now-t small") == "The CEO is planning."

      # The CEO still displays Working, but the planning heartbeat has finished.
      planning_turn
      |> Ecto.Changeset.change(status: "completed", completed_at: now())
      |> Repo.update!()

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "2 working"
      refute has_element?(view, ".now.working .now-t small")
    end

    test "Now uses the displayed Working state and the eligible run CEO", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      cto: cto,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      engineer |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
      agent_run!(engineer, goal_task!(company, goal), %{status: "running", completed_at: nil})
      # This CEO cannot be used by a run, even though its old heartbeat says running.
      ceo |> Ecto.Changeset.change(governance_status: "pending_approval") |> Repo.update!()
      agent_run!(ceo, goal_task!(company, goal), %{status: "running", completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "1 working"
      refute has_element?(view, ".now.working .now-t small")

      cto |> Ecto.Changeset.change(status: :running) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "2 working"
      refute has_element?(view, ".now.working .now-t small")
    end

    test "a paused CEO makes no planning promise about ordinary goal work", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      user: user,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      {:ok, other} = Goals.create_goal(%{company_id: company.id, title: "Other mission"})
      task = goal_task!(company, other, %{assignee_id: engineer.id})
      agent_run!(engineer, task, %{status: "running", completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "1 working"
      refute has_element?(view, ".now.working .now-t small")

      task |> Ecto.Changeset.change(goal_id: goal.id) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))

      assert text(main_doc(view), ".now.working .now-t small") ==
               "The CEO plans again when this work is done."

      {:ok, _paused} = Cympho.Agents.pause_agent(ceo, "Agent paused", paused_by_user_id: user.id)
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "1 working"
      refute has_element?(view, ".now.working .now-t small")
    end

    test "an archived company gets no planning promise", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal, %{assignee_id: engineer.id})
      agent_run!(engineer, task, %{status: "running", completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))

      assert text(main_doc(view), ".now.working .now-t small") ==
               "The CEO plans again when this work is done."

      # The planner skips a company that is not active.
      {:ok, _archived} = Companies.execute_company_update(company, %{status: "archived"})
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".now.working .now-t > span") == "1 working"
      refute has_element?(view, ".now.working .now-t small")
    end

    test "waiting for the model provider names the next try", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      t = now()
      goal_run!(company, goal, %{started_at: DateTime.add(t, -30 * 60, :second)})
      engineer = Enum.find(agents, &(&1.role == :engineer))
      queued = goal_task!(company, goal, %{assignee_id: engineer.id})

      reason =
        "Provider circuit breaker paused this agent after provider rate limiting. " <>
          "The hands-off run resumes this agent automatically; check credentials, quota or fallback " <>
          "profiles if it keeps happening."

      {:ok, paused} = Cympho.Agents.pause_agent(engineer, reason, rehome?: false)
      assert Repo.reload!(queued).assignee_id == engineer.id

      snapshot =
        Map.merge(Cympho.RuntimeAdmission.snapshot(), %{
          last_denial_reason: :host_memory_low,
          last_denial_age_ms: 250
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        paused_at = DateTime.add(t, -5 * 60, :second)
        paused = paused |> Ecto.Changeset.change(paused_at: paused_at) |> Repo.update!()
        clock = paused.paused_at |> DateTime.add(15 * 60, :second) |> Calendar.strftime("%H:%M")
        {:ok, view, _html} = live(conn, page_path(goal))
        doc = main_doc(view)

        assert_r3_page(doc,
          page: "goal-run",
          h1: goal.title,
          kind: :deep,
          parent: "Goals",
          primaries: 0
        )

        assert text(doc, ".now.waiting .now-t > span") ==
                 "Waiting for the model provider. Next try #{clock}."

        # Nothing resumes the agents of an archived company, so no next try is promised.
        {:ok, archived} = Companies.execute_company_update(company, %{status: "archived"})
        {:ok, view, _html} = live(conn, page_path(goal))

        assert text(main_doc(view), ".now.waiting .now-t > span") ==
                 "New runs are waiting for memory."

        {:ok, _active} = Companies.execute_company_update(archived, %{status: "active"})

        paused
        |> Ecto.Changeset.change(paused_at: DateTime.add(t, -20 * 60, :second))
        |> Repo.update!()

        {:ok, view, _html} = live(conn, page_path(goal))

        assert text(main_doc(view), ".now.waiting .now-t > span") ==
                 "New runs are waiting for memory."
      end
    end

    test "a paused company shows in the capsule", %{conn: conn, company: company, goal: goal} do
      goal_run!(company, goal)

      {:ok, paused} =
        Companies.execute_company_update(company, %{
          status: "paused",
          paused_at: now(),
          paused_reason: "maintenance"
        })

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 0
      )

      assert text(doc, ".now.waiting .now-t > span") == "#{company.name} is paused."

      {:ok, _archived} = Companies.execute_company_update(paused, %{status: "archived"})
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, ~s([data-run-state="room"]))
      assert text(main_doc(view), ".now.idle .now-t > span") == "Nobody is working right now."
    end

    test "late limit checks show one Stopped line in the head", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      tick = DateTime.add(now(), -20 * 60, :second)
      started = DateTime.add(tick, -60, :second)

      # No check stamp yet: the page falls back to the start time.
      run =
        goal_run!(company, goal, %{
          started_at: started,
          idle_since: started,
          last_ticked_at: nil
        })

      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(conn, page_path(goal))
      after_render = DateTime.utc_now()

      assert [late] = texts(main_doc(view), ".head .late")
      assert late in late_lines(started, before_mount, after_render)

      run |> Ecto.Changeset.change(last_ticked_at: tick) |> Repo.update!()
      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(conn, page_path(goal))
      after_render = DateTime.utc_now()
      doc = main_doc(view)

      assert_r3_page(doc,
        page: "goal-run",
        h1: goal.title,
        kind: :deep,
        parent: "Goals",
        primaries: 0
      )

      assert [late] = texts(doc, ".head .late")
      assert late in late_lines(tick, before_mount, after_render)

      assert has_element?(view, ~s(.head .late svg.g.c-stop use[href="#g-stop"]))
    end

    test "a recent memory denial shows the waiting capsule", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      goal_run!(company, goal)
      base = Cympho.RuntimeAdmission.snapshot()

      for {age, selector, expected} <- [
            {250, ".now.waiting .now-t > span", "New runs are waiting for memory."},
            {11 * 60 * 1000, ".now.idle .now-t > span", "Nobody is working right now."}
          ] do
        snapshot =
          Map.merge(base, %{last_denial_reason: :host_memory_low, last_denial_age_ms: age})

        with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
          {:ok, view, _html} = live(conn, page_path(goal))
          doc = main_doc(view)

          assert_r3_page(doc,
            page: "goal-run",
            h1: goal.title,
            kind: :deep,
            parent: "Goals",
            primaries: 0
          )

          assert text(doc, selector) == expected
        end
      end
    end

    test "the CEO's latest update is quoted with its author and time", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo
    } do
      t = DateTime.utc_now()
      started = t |> DateTime.add(-10 * 60, :second) |> DateTime.truncate(:second)

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })
        |> Ecto.Changeset.change(inserted_at: started)
        |> Repo.update!()

      goal_run!(company, goal, %{planning_issue_id: planning.id, started_at: started})
      attrs = %{author_type: "agent", author_id: ceo.id, issue_id: planning.id}

      [_older, comment] =
        for {body, age} <- [
              {"Starting the pricing page.", 8},
              {"Pricing page is live. Next: the comparison page.", 4}
            ] do
          {:ok, saved} = Cympho.Comments.create_comment(Map.put(attrs, :body, body))

          saved
          |> Ecto.Changeset.change(inserted_at: DateTime.add(t, -age * 60, :second))
          |> Repo.update!()
        end

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert text(doc, ".upd blockquote") == "“Pricing page is live. Next: the comparison page.”"

      assert text(doc, ".upd figcaption") ==
               "#{ceo.name}, CEO · #{Calendar.strftime(comment.inserted_at, "%H:%M")}"
    end
  end

  describe "control room bands" do
    test "Working counts, row order and phone flags agree with the status word", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      cto: cto,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      engineer |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
      agent_run!(engineer, goal_task!(company, goal), %{status: "running", completed_at: nil})
      agent_run!(ceo, goal_task!(company, goal), %{status: "running", completed_at: nil})
      idle = Enum.find(agents, &(&1.role not in [:ceo, :cto, :engineer]))

      seats = GoalRuns.seats_filled(company.id)

      variants = [
        %{config: %{"temporary" => true}},
        %{runtime_config: %{"temporary" => true}},
        %{runtime_config: %{"one_time" => true}}
      ]

      temps =
        for {flags, index} <- Enum.with_index(variants, 1) do
          {:ok, temp} =
            Cympho.Agents.create_agent(
              Map.merge(flags, %{
                name: "Temp Worker #{index}",
                role: :engineer,
                status: :idle,
                company_id: company.id
              })
            )

          agent_run!(temp, goal_task!(company, goal), %{status: "running", completed_at: nil})
          temp
        end

      assert GoalRuns.seats_filled(company.id) == seats
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, ".rh-r .now-t > span") == "1 working"
      assert text(doc, "#goal-run-seats .card-h .meta") == "8 seats: 4 filled, 0 working"

      cto |> Ecto.Changeset.change(status: :running) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      for {agent, flag, word} <- [
            {ceo, "true", "Working"},
            {cto, "true", "Working"},
            {engineer, "false", "Paused"},
            {idle, "false", "Idle"}
          ] do
        assert text(doc, ~s(#goal-run-agent-#{agent.id}[data-working="#{flag}"] .lr-st)) == word
      end

      assert text(doc, "#goal-run-agent-#{engineer.id} .rm") ==
               "#{engineer.name} · Engineer · Paused"

      assert text(doc, ".rh-r .now-t > span") == "2 working"
      assert text(doc, "#goal-run-seats .card-h .meta") == "8 seats: 4 filled, 1 working"
      assert length(Floki.find(doc, "#goal-run-seats .seat.fill")) == seats
      assert text(doc, "#goal-run-limit-seats .lr-tr") == "#{seats} of 8"

      for temp <- temps do
        refute has_element?(view, "#goal-run-agent-#{temp.id}")
        refute has_element?(view, "#goal-run-seat-#{temp.id}")
      end

      assert Floki.attribute(doc, "#goal-run-ags-all summary", "aria-controls") ==
               ["goal-run-agent-roster"]

      ids = Floki.attribute(doc, "ul#goal-run-agent-roster > li", "id")
      assert Enum.take(ids, 2) == ["goal-run-agent-#{ceo.id}", "goal-run-agent-#{cto.id}"]
    end

    test "an idle agent with a running run row shows Working and the task identifier", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal, %{goal_id: nil})
      started = DateTime.add(now(), -90, :second)
      agent_run!(engineer, task, %{status: "running", started_at: started, completed_at: nil})

      assert Repo.reload!(engineer).status == :idle

      before_mount = DateTime.utc_now()
      {:ok, view, _html} = live(conn, page_path(goal))
      after_render = DateTime.utc_now()
      doc = main_doc(view)
      row = "#goal-run-agent-#{engineer.id}"
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{task.id}"])) == task.title
      assert text(doc, ~s(#{row}[data-working="true"] .lr-st)) == "Working"
      prefix = "#{engineer.name} · Engineer · on #{task.identifier} · "

      # A started minute counts as a whole one: 90 seconds read "2 min".
      [first, last] =
        for at <- [before_mount, after_render], do: div(DateTime.diff(at, started) + 59, 60)

      assert first == 2
      assert text(doc, "#{row} .rm") in Enum.map(first..last, &"#{prefix}#{&1} min")
      assert text(doc, "#goal-run-seat-#{engineer.id} .st-t .s") == "Working"
    end

    test "the CEO is first, working agents next", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      agent_run!(engineer, goal_task!(company, goal), %{status: "running", completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))

      ids =
        view
        |> main_doc()
        |> Floki.find("ul.ags > li")
        |> Enum.flat_map(&Floki.attribute(&1, "id"))

      assert Enum.take(ids, 2) == ["goal-run-agent-#{ceo.id}", "goal-run-agent-#{engineer.id}"]

      ceo |> Ecto.Changeset.change(governance_status: "pending_approval") |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      [first | rest] = Floki.attribute(main_doc(view), "ul.ags > li", "id")
      assert first == "goal-run-agent-#{engineer.id}"
      assert "goal-run-agent-#{ceo.id}" in rest
    end

    test "an agent with no heartbeat history says No runs yet", %{
      conn: conn,
      company: company,
      goal: goal,
      cto: cto
    } do
      cto = cto |> Ecto.Changeset.change(name: "Morgan") |> Repo.update!()
      goal_run!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, "#goal-run-agent-#{cto.id} .rt") == "Morgan"
      assert text(doc, "#goal-run-agent-#{cto.id} .rm") == "CTO · No runs yet"
    end

    test "an unstarted turn links the queued task without a clock", %{
      conn: conn,
      company: company,
      goal: goal,
      cto: cto
    } do
      goal_run!(company, goal)
      task = goal_task!(company, goal, %{assignee_id: cto.id})
      agent_run!(cto, task, %{status: "pending", started_at: nil, completed_at: nil})

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      row = "#goal-run-agent-#{cto.id}"
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{task.id}"])) == task.title
      assert text(doc, "#{row} .rm") == "#{cto.name} · CTO · Queued for #{task.identifier}"
    end

    test "a breaker-paused agent says when auto-resume will try again", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      t = now()
      run = goal_run!(company, goal, %{started_at: DateTime.add(t, -30 * 60, :second)})
      assert run.auto_resumes == %{}
      engineer = Enum.find(agents, &(&1.role == :engineer))
      queued = goal_task!(company, goal, %{assignee_id: engineer.id})

      reason =
        "No-progress circuit breaker paused this agent after 3 consecutive no-progress turns. " <>
          "Fix its instructions, runtime profile, or model choice, then resume the agent."

      {:ok, paused} = Cympho.Agents.pause_agent(engineer, reason, rehome?: false)
      assert Repo.reload!(queued).assignee_id == engineer.id
      meta = "#goal-run-agent-#{engineer.id} .rm"
      plain = "Engineer · Paused"

      paused =
        paused |> Ecto.Changeset.change(paused_at: DateTime.add(t, -20 * 60)) |> Repo.update!()

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), meta) == plain

      paused =
        paused |> Ecto.Changeset.change(paused_at: DateTime.add(t, -5 * 60)) |> Repo.update!()

      expected = paused.paused_at |> DateTime.add(15 * 60, :second) |> Calendar.strftime("%H:%M")
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), meta) == "#{plain} · next try #{expected}"

      # Nothing resumes an agent while its company is paused, so the row promises no next try.
      {:ok, held} =
        Companies.execute_company_update(company, %{
          status: "paused",
          paused_at: now(),
          paused_reason: "maintenance"
        })

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), meta) == plain

      {:ok, _active} = Companies.execute_company_update(held, %{status: "active"})
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), meta) == "#{plain} · next try #{expected}"

      run |> Ecto.Changeset.change(status: :paused, paused_at: now()) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), meta) == plain
    end

    test "Seats: one mark per seat, filled first, then Free; the count line", %{
      conn: conn,
      company: company,
      goal: goal,
      cto: cto,
      agents: agents
    } do
      run = goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      product = Enum.find(agents, &(&1.role == :product_manager))
      designer = Enum.find(agents, &(&1.role == :designer))
      product |> Ecto.Changeset.change(status: :terminated) |> Repo.update!()
      designer |> Ecto.Changeset.change(governance_status: "terminated") |> Repo.update!()
      cto |> Ecto.Changeset.change(status: :pending_approval) |> Repo.update!()
      agent_run!(engineer, goal_task!(company, goal), %{status: "running", completed_at: nil})

      # A hire between the roster and usage/1 would add a seat to this later read only.
      later_usage = %{GoalRuns.usage(run) | seats: 3}

      {:ok, view, _html} =
        with_mock GoalRuns, [:passthrough], usage: fn _run -> later_usage end do
          live(conn, page_path(goal))
        end

      doc = main_doc(view)
      assert text(doc, "#goal-run-seats .card-h .meta") == "8 seats: 2 filled, 1 working"

      assert Floki.attribute(doc, "#goal-run-seats ul.seatrow", "aria-label") ==
               ["8 seats: 2 filled, 1 working"]

      assert text(doc, "#goal-run-limit-seats .lr-tr") == "2 of 8"
      assert has_element?(view, ~s(#goal-run-limit-seats .tk-fill[style^="width:25%;"]))
      [working, pending | free] = Floki.find(doc, "#goal-run-seats ul.seatrow > li")

      for {mark, agent, status} <- [
            {working, engineer, "Working"},
            {pending, cto, "Waiting for your approval"}
          ] do
        assert Floki.attribute(mark, "id") == ["goal-run-seat-#{agent.id}"]
        assert Floki.find(mark, ".seat.fill") != []
        assert text(mark, ".st-t b") == agent.name
        assert text(mark, ".st-t .s") == status
      end

      assert length(free) == 6

      for mark <- free do
        assert Floki.find(mark, ".seat.free") != []
        assert text(mark, ".st-t .s") == "Free"
      end
    end

    test "Limits: spending, time, runs and seats against their limits, then the two quiet lines",
         %{conn: conn, company: company, goal: goal, agents: agents} do
      run = goal_run!(company, goal, %{max_agents: 5})
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal)

      heartbeat =
        agent_run!(engineer, task, %{
          started_at: DateTime.add(now(), -30, :second),
          completed_at: now()
        })

      spend!(task, engineer, "12.50")
      {:ok, other_goal} = Goals.create_goal(%{company_id: company.id, title: "Other mission"})
      spend!(goal_task!(company, other_goal), engineer, "5")

      snapshot = %{
        Cympho.RuntimeAdmission.snapshot()
        | total_running: 3,
          max_total_runs: 7,
          last_denial_reason: nil,
          last_denial_age_ms: nil
      }

      {view, before_days, after_days} =
        with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
          before_days = GoalRun.days(run)
          {:ok, view, _html} = live(conn, page_path(goal))
          {view, before_days, GoalRun.days(run)}
        end

      doc = main_doc(view)
      heading = ~s(#goal-run-limits[aria-labelledby="gr-lims-t"] h2#gr-lims-t)
      assert text(doc, heading) == "Limits"
      assert texts(doc, ".cr .card-h h2") == ["Seats", "Agents", "Limits", "Work", "Details"]

      assert text(doc, "#goal-run-limits .card-h .meta") ==
               "Spending, time and runs end the run. Seats limit hiring."

      assert text(doc, "#goal-run-limit-spend .lr-tr") == "$12.50 of $1,500"
      assert text(doc, "#goal-run-limit-runs .lr-tr") == "1 of 400"
      assert text(doc, "#goal-run-limit-seats .lr-tr") == "4 of 5"
      assert length(Floki.find(doc, "#goal-run-limits .tk")) == 4
      assert has_element?(view, ~s(#goal-run-limit-spend .tk-fill[style^="width:0.83%;"]))
      assert has_element?(view, ~s(#goal-run-limit-runs .tk-fill[style^="width:0.25%;"]))
      assert has_element?(view, ~s(#goal-run-limit-seats .tk-fill[style^="width:80%;"]))

      stops = Calendar.strftime(run.stop_on, "%a %-d %b")
      label = text(doc, "#goal-run-limit-time .lr-tr")
      [style] = Floki.attribute(doc, "#goal-run-limit-time .tk-fill", "style")
      [_, width] = Regex.run(~r/^width:([\d.]+)%;/, style)
      {percent, ""} = Float.parse(width)

      assert Enum.any?([before_days, after_days], fn {day, total} ->
               label == "day #{day} of #{total} · stops #{stops}" and
                 percent == Float.round(day * 100 / total, 2)
             end)

      row = "#goal-run-agent-#{engineer.id}"
      at = Calendar.strftime(heartbeat.completed_at, "%H:%M")
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{task.id}"])) == task.title

      assert text(doc, "#{row} .rm") ==
               "#{engineer.name} · Engineer · Finished #{task.identifier} at #{at}"

      assert text(doc, "#goal-run-limits .lm-q") ==
               "#{company.name}'s own limit: $17.50 of $100 in the last 30 days."

      assert text(doc, "#goal-run-limits .srv") == "Server: 3 of 7 run slots in use · memory OK"
      assert has_element?(view, ~s(#goal-run-limits .srv svg.g.c-done use[href="#g-done"]))
    end

    test "no company limit and no server counts draw neither quiet line", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      goal_run!(company, goal)
      [policy] = Cympho.Finances.list_budget_policies(company.id, is_active: true)
      {:ok, _policy} = Cympho.Finances.update_budget_policy(policy, %{is_active: false})

      snapshot =
        Map.merge(Cympho.RuntimeAdmission.snapshot(), %{
          total_running: nil,
          max_total_runs: nil,
          last_denial_reason: nil,
          last_denial_age_ms: nil
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        {:ok, view, _html} = live(conn, page_path(goal))
        assert length(Floki.find(main_doc(view), "#goal-run-limits .tk")) == 4
        refute has_element?(view, "#goal-run-limits .lm-q")
        refute has_element?(view, "#goal-run-limits .srv")
      end
    end

    test "a tiny spending limit draws a full meter and leaves Stop available", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo
    } do
      goal_run!(company, goal, %{spend_limit_usd: Decimal.new("1E-400")})
      spend!(goal_task!(company, goal), ceo, "0.01")
      {:ok, view, _html} = live(conn, page_path(goal))
      stop = ~s([data-run-state="room"] button[phx-click="stop_run"])
      assert has_element?(view, stop, "Stop run")
      assert has_element?(view, ~s(#goal-run-limit-spend .tk-fill[style^="width:100%;"]))
    end

    test "a share too small for a float draws an empty meter and leaves Stop available", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo
    } do
      # 1e-306 of 999,999,999 dollars is a share of about 1e-313 percent: below the smallest
      # normal float, where Decimal.to_float/1 raises.
      goal_run!(company, goal, %{spend_limit_usd: Decimal.new("999999999")})
      spend!(goal_task!(company, goal), ceo, "1e-306")
      {:ok, view, _html} = live(conn, page_path(goal))
      stop = ~s([data-run-state="room"] button[phx-click="stop_run"])
      assert has_element?(view, stop, "Stop run")
      assert has_element?(view, ~s(#goal-run-limit-spend .tk-fill[style="width:0%"]))
    end

    test "an owner hire past the seat cap keeps the full count and clamps the meter", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      goal_run!(company, goal, %{max_agents: 4})

      {:ok, _hire} =
        Cympho.Agents.create_agent(%{company_id: company.id, name: "New seat", role: :engineer})

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, "#goal-run-seats .card-h .meta") == "4 seats: 5 filled, 0 working"
      assert length(Floki.find(doc, "#goal-run-seats .seat.fill")) == 5
      assert Floki.find(doc, "#goal-run-seats .seat.free") == []
      assert text(doc, "#goal-run-limit-seats .lr-tr") == "5 of 4"
      assert has_element?(view, ~s(#goal-run-limit-seats .tk-fill[style^="width:100%;"]))
    end

    test "more than 50 seats draw 50 marks and keep the full counts", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      goal_run!(company, goal, %{max_agents: 60})
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert length(Floki.find(doc, "#goal-run-seats .seat.fill")) == 4
      assert length(Floki.find(doc, "#goal-run-seats .seat.free")) == 46
      assert text(doc, "#goal-run-seats .card-h .meta") == "60 seats: 4 filled, 0 working"
      assert text(doc, "#goal-run-limit-seats .lr-tr") == "4 of 60"

      for n <- 1..47 do
        {:ok, _hire} =
          Cympho.Agents.create_agent(%{
            company_id: company.id,
            name: "Hire #{n}",
            role: :engineer
          })
      end

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert length(Floki.find(doc, "#goal-run-seats .seat.fill")) == 50
      assert Floki.find(doc, "#goal-run-seats .seat.free") == []
      assert text(doc, "#goal-run-seats .card-h .meta") == "60 seats: 51 filled, 0 working"
      assert text(doc, "#goal-run-limit-seats .lr-tr") == "51 of 60"
    end

    test "a recent memory denial shows the server waiting line", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      goal_run!(company, goal)

      snapshot =
        Map.merge(Cympho.RuntimeAdmission.snapshot(), %{
          last_denial_reason: :host_memory_low,
          last_denial_age_ms: 250
        })

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        {:ok, view, _html} = live(conn, page_path(goal))

        assert text(main_doc(view), "#goal-run-limits .srv") ==
                 "Server: new runs are waiting for memory"

        assert has_element?(view, ~s(#goal-run-limits .srv svg.g.c-wait use[href="#g-wait"]))
      end
    end

    test "Work: the newest initiatives with blocked ones first, the counts and a link to all", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      cto: cto,
      seed_issues: seeds
    } do
      oldest = goal_task!(company, goal, %{status: :blocked})

      blocked =
        goal_task!(company, goal, %{
          title: "Waiting on a vendor account",
          status: :blocked,
          assignee_id: cto.id
        })

      newer = for n <- 1..4, do: goal_task!(company, goal, %{title: "Newer initiative #{n}"})
      [first, second | rest] = newer
      second = second |> Ecto.Changeset.change(status: :blocked) |> Repo.update!()

      # Sub-tasks are not initiatives, but they count: one done, one more open, one cancelled.
      for status <- [:done, :in_progress, :cancelled] do
        goal_task!(company, goal, %{status: status, parent_id: hd(seeds).id})
      end

      newest_first = newer ++ [blocked] ++ seeds ++ [oldest]
      t = now()

      for {issue, seconds} <- Enum.with_index(newest_first, 1) do
        issue |> Ecto.Changeset.change(inserted_at: DateTime.add(t, -seconds)) |> Repo.update!()
      end

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          status: :todo,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      goal_run!(company, goal, %{planning_issue_id: planning.id})
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      rows = "#goal-run-work ul.rows"
      expected = [second, blocked, first] ++ rest ++ seeds

      assert Floki.attribute(doc, "#{rows} > li", "id") ==
               Enum.map(expected, &"goal-run-work-#{&1.id}")

      refute planning.title in texts(doc, "#{rows} .rt2")
      row = "#goal-run-work-#{blocked.id}"
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{blocked.id}"])) == blocked.title
      assert text(doc, "#{row} .lr-st") == "Blocked"
      assert text(doc, "#{row} .rm") == "#{blocked.identifier} · #{cto.name}"
      assert text(doc, "#goal-run-work-#{first.id} .rm") == first.identifier
      assert text(doc, "#goal-run-work .card-h .meta") == "1 done · 9 open · 3 blocked"
      assert text(doc, ~s(#goal-run-work a[href="/goals/#{goal.id}"])) == "Open the goal"
    end

    test "Work excludes foreign-linked tasks before taking ten rows or counting", %{
      conn: conn,
      company: company,
      goal: goal,
      seed_issues: seeds
    } do
      t = now()

      for {seed, seconds} <- Enum.with_index(seeds, 1) do
        seed |> Ecto.Changeset.change(inserted_at: DateTime.add(t, -seconds)) |> Repo.update!()
      end

      other = mission_company!()

      for n <- 1..12 do
        goal_task!(other.company, other.goal, %{title: "Foreign work #{n}", status: :blocked})
        |> Ecto.Changeset.change(goal_id: goal.id)
        |> Repo.update!()
      end

      goal_run!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      refute text(doc, "#goal-run-work") =~ "Foreign work"

      assert Floki.attribute(doc, "#goal-run-work ul.rows > li", "id") ==
               Enum.map(seeds, &"goal-run-work-#{&1.id}")

      assert text(doc, "#goal-run-work .card-h .meta") == "0 done · 5 open · 0 blocked"
    end

    test "Work shows the shared held owner-item count separately from task counts", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      engineer = Enum.find(agents, &(&1.role == :engineer))
      goal_task!(company, goal, %{status: :blocked, assignee_id: engineer.id})
      failed = goal_task!(company, goal, %{assignee_id: engineer.id})
      at = now()
      agent_run!(engineer, failed, %{status: "failed", completed_at: at})
      goal_run!(company, goal)

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, "#goal-run-work .card-h .meta") == "0 done · 6 open · 1 blocked"
      assert text(doc, "#goal-run-work .gr-held") == "2 owner items handled by this run"

      row = "#goal-run-agent-#{engineer.id}"
      clock = Calendar.strftime(at, "%H:%M")
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{failed.id}"])) == failed.title

      assert text(doc, "#{row} .rm") ==
               "#{engineer.name} · Engineer · Last run on #{failed.identifier} at #{clock}"
    end

    test "one seat, one run slot and one owner item read in the singular", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      engineer = Enum.find(agents, &(&1.role == :engineer))
      goal_task!(company, goal, %{status: :blocked, assignee_id: engineer.id})
      goal_run!(company, goal, %{max_agents: 1})

      snapshot = %{
        Cympho.RuntimeAdmission.snapshot()
        | total_running: 0,
          max_total_runs: 1,
          last_denial_reason: nil,
          last_denial_age_ms: nil
      }

      with_mock Cympho.RuntimeAdmission, [:passthrough], snapshot: fn -> snapshot end do
        {:ok, view, _html} = live(conn, page_path(goal))
        doc = main_doc(view)
        assert text(doc, "#goal-run-seats .card-h .meta") == "1 seat: 4 filled, 0 working"
        assert text(doc, "#goal-run-limits .srv") == "Server: 0 of 1 run slot in use · memory OK"
        assert text(doc, "#goal-run-work .gr-held") == "1 owner item handled by this run"
      end
    end

    test "Details: who started it, when, when it stops, and its id", %{
      company: company,
      goal: goal,
      user: starter
    } do
      {:ok, viewer} =
        Users.create_user(%{name: "Room reader", email: "reader-#{company.id}@example.com"})

      {:ok, _membership} =
        Companies.create_membership(%{company_id: company.id, user_id: viewer.id, role: "member"})

      run =
        goal_run!(company, goal, %{
          started_by_user_id: starter.id,
          started_at: DateTime.add(now(), -26 * 3_600, :second)
        })

      {:ok, view, _html} = live(conn_for(viewer, company), page_path(goal))
      doc = main_doc(view)
      terms = texts(doc, "#goal-run-details dl.kv > dt")
      values = texts(doc, "#goal-run-details dl.kv > dd")

      assert Enum.zip(terms, values) == [
               {"Started by", starter.name},
               {"Started", Calendar.strftime(run.started_at, "%a %-d %b, %H:%M")},
               {"Stops on", Calendar.strftime(run.stop_on, "%a %-d %b")},
               {"Run id", run.id}
             ]
    end

    test "no work yet says so; the starter falls back to the email, then to Not recorded", %{
      conn: conn,
      company: company,
      goal: goal,
      user: starter,
      seed_issues: seeds
    } do
      for seed <- seeds, do: seed |> Ecto.Changeset.change(goal_id: nil) |> Repo.update!()
      run = goal_run!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, "#goal-run-work .gl-big") == "Nothing seeded yet"

      assert text(doc, "#goal-run-work .gl-sub") ==
               "The CEO adds work under this goal as it plans."

      assert Floki.find(doc, "#goal-run-work ul.rows") == []
      assert text(doc, "#goal-run-work .card-h .meta") == "0 done · 0 open · 0 blocked"
      assert hd(texts(doc, "#goal-run-details dl.kv > dd")) == "Not recorded"

      starter |> Ecto.Changeset.change(name: "") |> Repo.update!()
      run |> Ecto.Changeset.change(started_by_user_id: starter.id) |> Repo.update!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert hd(texts(main_doc(view), "#goal-run-details dl.kv > dd")) == starter.email
    end

    test "stage 1 draws no Cycles, no retired seat and no live turn counts", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      goal_run!(company, goal, %{cycle_count: 1})
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal, %{assignee_id: engineer.id})
      agent_run!(engineer, task, %{status: "running", completed_at: nil})
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, ~s([data-run-state="room"] .now.working .now-t > span)) == "1 working"
      assert text(doc, "#goal-run-work .card-h .meta") == "cycle 1 · 0 done · 6 open · 0 blocked"
      refute "Cycles" in texts(doc, ".frame h2, .frame h3")
      assert has_element?(view, "#goal-run-seats")
      refute text(doc, "#goal-run-seats") =~ ~r/retired/i
      assert has_element?(view, "#goal-run-agents .card-h")
      refute text(doc, "#goal-run-agents .card-h") =~ ~r/\d{1,2}:\d{2}/
      row = text(doc, "#goal-run-agent-#{engineer.id}")
      assert row != ""
      refute row =~ ~r/turns?\s+\d+|\d+\s+turns?/i
      refute row =~ ~r/tool calls?/i
    end
  end

  describe "report" do
    test "every stop reason: its label in the head, its Next step title, one primary", %{
      conn: conn,
      company: company,
      goal: goal,
      seed_issues: seeds
    } do
      t = now()

      for seed <- seeds do
        seed |> Ecto.Changeset.change(status: :done, completed_at: t) |> Repo.update!()
      end

      cases = [
        {:goal_met, "Goal met", "Review the finished goal"},
        {:spend_limit, "Stopped at the spending limit", "Raise this goal's spending limit"},
        {:run_limit, "Stopped at the run limit", "Raise the run limit"},
        {:deadline, "Stopped on the stop date", "Set a new stop date"},
        {:stalled, "Stopped: no progress", "See why work stalled"},
        {:no_capacity, "Stopped: the server ran out of memory", "Free memory on the server"},
        {:ceo_unrecoverable, "Stopped: the CEO could not recover", "Fix the CEO"},
        {:provider_limit, "Stopped: the model provider refused work for 24 hours",
         "Check the model provider"},
        {:company_spend_limit, "Stopped at the company's spending limit",
         "Raise the company's spending limit"},
        {:owner_stopped, "Stopped by you", "Choose what happens next"}
      ]

      assert MapSet.new(cases, &elem(&1, 0)) == MapSet.new(GoalRun.stop_reasons())

      for {reason, label, title} <- cases do
        status = if reason == :goal_met, do: "completed", else: "active"
        {:ok, goal} = Goals.update_goal(Repo.reload!(goal), %{status: status})

        times =
          if reason == :owner_stopped do
            %{
              started_at: ~U[2026-11-12 23:59:30Z],
              idle_since: ~U[2026-11-12 23:59:30Z],
              last_ticked_at: ~U[2026-11-12 23:59:30Z],
              stop_on: ~U[2026-11-26 23:59:30Z],
              ended_at: ~U[2026-11-13 00:00:30Z]
            }
          else
            %{started_at: DateTime.add(t, -60), last_ticked_at: t, idle_since: t, ended_at: t}
          end

        run = goal_run!(company, goal, Map.merge(times, %{status: :ended, stop_reason: reason}))
        {:ok, view, _html} = live(conn, page_path(goal))
        doc = main_doc(view)

        assert_r3_page(doc,
          page: "goal-run",
          h1: goal.title,
          kind: :deep,
          parent: "Goals",
          primaries: 1
        )

        assert text(doc, ".head .sub .stw") == label
        assert text(doc, ".next .nt") == title
        assert text(doc, ".next .ink .ink-note") == @report_note
        refute "Raise limit and continue" in texts(doc, ".frame a, .frame button")
        # Nothing is open or blocked here: each band draws its heading and no list.
        assert Floki.find(doc, ".cr ul.rows") == []

        if reason == :goal_met do
          assert Floki.attribute(doc, ".next .ink .pd", "phx-click") == ["reopen_goal"]
          assert Floki.attribute(doc, ".next .ink .pw", "phx-click") == ["start_next_goal"]
          assert Floki.attribute(doc, ".next .pf [phx-click]", "phx-click") == ["close_report"]

          assert texts(doc, ".next .ink-f a, .next .ink-f button") ==
                   ["Reopen goal", "Start next goal"]

          assert texts(doc, ".next .pf a, .next .pf button") == ["Open the goal", "Close report"]
          assert texts(doc, ".cr .card-h h2") == ["Result", "Dropped · 0", "Details"]
        else
          assert Floki.attribute(doc, ".next .ink .pd", "phx-click") == ["end_hands_off"]
          assert Floki.attribute(doc, ".next .ink .pw", "href") == [page_path(goal) <> "?start=1"]

          assert texts(doc, ".next .ink-f a, .next .ink-f button") ==
                   ["End hands-off", "Start a new run"]

          assert texts(doc, ".next .pf a, .next .pf button") == ["Open the goal"]
          refute has_element?(view, ~s([phx-click="close_report"]))
          refute "Close report" in texts(doc, ".frame a, .frame button")

          assert texts(doc, ".cr .card-h h2") ==
                   ["Result", "Left open · 0", "Dropped · 0", "Details"]

          # No count row at zero.
          assert texts(doc, ".next .ink .conseq li") == [
                   "A new run starts from these numbers and counts from zero.",
                   "End hands-off: ordinary task dispatch resumes without this run's limits, " <>
                     "and questions come to you. Seeding needs a new run."
                 ]
        end

        if reason == :owner_stopped do
          assert text(doc, ".head .sub") ==
                   "Stopped by you · day 2 of 14 · ended Fri 13 Nov, 00:00"
        end

        Repo.delete!(run)
      end
    end

    test "a stopped run: What happens next, End hands-off, and Start a new run as the primary", %{
      conn: conn,
      company: company,
      goal: goal,
      seed_issues: seeds
    } do
      first = goal_task!(company, goal)
      goal_task!(company, goal)
      goal_run!(company, goal, %{status: :ended, stop_reason: :spend_limit, ended_at: now()})
      open = length(seeds) + 2

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert text(doc, ".next .ink .ink-h") == "What happens next"

      assert texts(doc, ".next .ink .conseq li") == [
               "A new run starts from these numbers and counts from zero.",
               "#{open} tasks under this goal are still open.",
               "End hands-off: ordinary task dispatch resumes without this run's limits, " <>
                 "and questions come to you. Seeding needs a new run."
             ]

      assert has_element?(
               view,
               ~s(.next .ink a.pw[href="/goals/#{goal.id}/run?start=1"]),
               "Start a new run"
             )

      assert has_element?(
               view,
               ~s(.next .ink button.pd[phx-click="end_hands_off"]),
               "End hands-off"
             )

      refute has_element?(view, ~s([phx-click="close_report"]))

      for task <- [first | seeds] do
        task |> Ecto.Changeset.change(status: :done, completed_at: now()) |> Repo.update!()
      end

      {:ok, view, _html} = live(conn, page_path(goal))

      assert Enum.at(texts(main_doc(view), ".next .ink .conseq li"), 1) ==
               "1 task under this goal is still open."
    end

    test "a stopped report quotes the latest CEO update", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo
    } do
      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          origin_type: "backlog_planner",
          origin_id: company.id,
          assignee_id: ceo.id,
          assigned_role: "ceo"
        })

      attrs = %{author_type: "agent", author_id: ceo.id, issue_id: planning.id}

      {:ok, older} =
        Cympho.Comments.create_comment(Map.put(attrs, :body, "The vendor is reviewing access."))

      {:ok, newer} =
        attrs
        |> Map.put(:body, "The vendor account is still blocked.")
        |> Cympho.Comments.create_comment()

      older_at = DateTime.add(newer.inserted_at, -10, :second)
      older |> Ecto.Changeset.change(inserted_at: older_at) |> Repo.update!()
      t = DateTime.truncate(newer.inserted_at, :second)
      started = DateTime.add(t, -3 * 3_600, :second)

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :stalled,
        started_at: started,
        idle_since: started,
        last_ticked_at: t,
        ended_at: t,
        planning_issue_id: planning.id
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      assert texts(main_doc(view), ".next .obj") == ["The vendor account is still blocked."]
    end

    test "goal met: After this run, Reopen goal, Start next goal and Close report", %{
      conn: conn,
      company: company,
      goal: goal,
      seed_issues: [witness | _] = seeds
    } do
      t = now()
      started = DateTime.add(t, -2 * 86_400, :second)

      for seed <- seeds do
        seed |> Ecto.Changeset.change(status: :done, completed_at: t) |> Repo.update!()
      end

      goal_task!(company, goal, %{status: :blocked})
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      summary = "#{witness.identifier}: Win rate is up to 36 percent."

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :goal_met,
        started_at: started,
        idle_since: t,
        last_ticked_at: t,
        ended_at: t,
        stop_on: DateTime.add(started, 14 * 86_400, :second),
        summary: summary
      })

      assert GoalRuns.task_counts(goal.id).blocked == 1

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      first = Calendar.strftime(started, "%a %-d %b, %H:%M")
      last = Calendar.strftime(t, "%a %-d %b, %H:%M")

      assert text(doc, ".head .sub") ==
               "Goal met, 1 task left open on day 3 of 14 · #{first} to #{last}"

      assert text(doc, ".next .ink .ink-h") == "After this run"

      assert texts(doc, ".next .ink .conseq li") == [
               "The goal is marked completed.",
               "1 task was left blocked. It stays as it is."
             ]

      assert has_element?(
               view,
               ~s(.next .ink button.pw[phx-click="start_next_goal"]),
               "Start next goal"
             )

      assert has_element?(view, ~s(.next .ink button.pd[phx-click="reopen_goal"]), "Reopen goal")
      assert has_element?(view, ~s(.next .pf a[phx-click="close_report"]), "Close report")
      assert texts(doc, ".next .obj") == [summary]

      goal_task!(company, goal, %{status: :blocked})
      {:ok, view, _html} = live(conn, page_path(goal))

      assert List.last(texts(main_doc(view), ".next .ink .conseq li")) ==
               "2 tasks were left blocked. They stay as they are."
    end

    test "goal met on a cancelled goal says cancelled and still offers Reopen goal", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, goal} = Goals.update_goal(goal, %{status: "cancelled"})
      goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})

      {:ok, view, _html} = live(conn, page_path(goal))

      assert texts(main_doc(view), ".next .ink .conseq li") == ["The goal is marked cancelled."]
      assert has_element?(view, ~s(.next .ink .conseq li svg.g use[href="#g-idle"]))
      assert has_element?(view, ~s(.next .ink button.pd[phx-click="reopen_goal"]), "Reopen goal")
      assert has_element?(view, ~s(.next .ink button.pw[phx-click="start_next_goal"]))
    end

    test "Result: one strip of spent, days, runs and tasks done, each against its limit", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents,
      ceo: ceo
    } do
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal)
      t = spend!(task, engineer, "12.50").inserted_at
      started = DateTime.add(t, -2 * 86_400, :second)

      agent_run!(engineer, task, %{started_at: DateTime.add(t, -30, :second), completed_at: t})
      goal_task!(company, goal, %{status: :done, completed_at: t})
      # Finished in the run's first second: it counts.
      goal_task!(company, goal, %{status: :done, completed_at: started})
      # Reopened work keeps its old completion time, and is not done.
      goal_task!(company, goal, %{status: :todo, completed_at: t})

      goal_task!(company, goal, %{
        status: :done,
        completed_at: DateTime.add(started, -1, :second)
      })

      goal_task!(company, goal, %{goal_id: nil, status: :done, completed_at: t})

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          status: :done,
          completed_at: t,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      other = mission_company!()

      goal_task!(other.company, other.goal, %{status: :done, completed_at: t})

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :owner_stopped,
        started_at: started,
        idle_since: started,
        last_ticked_at: t,
        stop_on: DateTime.add(started, 14 * 86_400, :second),
        ended_at: t,
        planning_issue_id: planning.id
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert length(Floki.find(doc, ".strip")) == 1
      assert texts(doc, "#goal-run-result .cell .v") == ["$12.50", "3", "1", "2"]

      assert texts(doc, "#goal-run-result .cell .l") ==
               ["Spent of $1,500", "Days of 14", "Runs of 400", "Tasks done"]

      first = Calendar.strftime(started, "%a %-d %b, %H:%M")
      last = Calendar.strftime(t, "%a %-d %b, %H:%M")
      assert text(doc, "#goal-run-result .card-h .meta") == "#{first} → #{last}"
      assert texts(doc, ~s(#goal-run-result .card-h .meta [aria-hidden="true"])) == ["→"]

      # The CEO wrote nothing: the problem card names the reason, and the goal's spend.
      assert texts(doc, ".next .obj") == ["Stopped by you."]
      assert text(doc, ".next .paper > .meta") == "$12.50 of $1,500 spent on this goal"
    end

    test "report lists and totals exclude foreign-linked work", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      seed_issues: seeds
    } do
      local =
        goal_task!(company, goal, %{
          status: :blocked,
          title: "Local blocked work",
          assignee_id: ceo.id
        })

      unlinked = goal_task!(company, goal, %{goal_id: nil, status: :blocked})
      other = mission_company!()

      for status <- [:todo, :blocked] do
        goal_task!(other.company, other.goal, %{status: status, title: "Foreign report work"})
      end

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          status: :blocked,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      added = for n <- 1..7, do: goal_task!(company, goal, %{title: "Later task #{n}"})
      [newest | tied] = Enum.sort_by(seeds ++ added, & &1.id)
      t = now()

      # Make the lowest id newest; the other eleven have exactly the same update second.
      for issue <- [newest | tied] do
        at = DateTime.add(t, if(issue.id == newest.id, do: -1, else: -2), :second)

        issue
        |> Ecto.Changeset.change(status: :backlog, inserted_at: DateTime.add(t, -60, :second))
        |> Ecto.Changeset.force_change(:updated_at, at)
        |> Repo.update!()
      end

      done = goal_task!(company, goal, %{status: :done, completed_at: t})
      started = DateTime.add(t, -60, :second)

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :deadline,
          started_at: started,
          idle_since: started,
          last_ticked_at: t,
          ended_at: t,
          planning_issue_id: planning.id
        })

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      refute text(doc, ".cr") =~ "Foreign report work"
      assert text(doc, "#goal-run-left-open h2") == "Left open · 12"
      expected = Enum.take([newest | Enum.reverse(tied)], 10)

      assert Floki.attribute(doc, "#goal-run-left-open ul.rows > li", "id") ==
               Enum.map(expected, &"goal-run-left-open-#{&1.id}")

      row = "#goal-run-left-open-#{newest.id}"
      assert text(doc, "#{row} .lr-st") == "Later"
      assert text(doc, ~s(#{row} a.rt2[href="/issues/#{newest.id}"])) == newest.title
      assert text(doc, ~s(#goal-run-left-open a[href="/goals/#{goal.id}"])) == "Open the goal"
      assert text(doc, "#goal-run-dropped h2") == "Dropped · 1"

      assert Floki.attribute(doc, "#goal-run-dropped ul.rows > li", "id") ==
               ["goal-run-dropped-#{local.id}"]

      dropped = "#goal-run-dropped-#{local.id}"
      assert has_element?(view, ~s(#{dropped} .kt use[href="#i-stop"]))
      assert text(doc, ~s(#{dropped} a.rt2[href="/issues/#{local.id}"])) == local.title
      assert Floki.find(doc, "#{dropped} .lr-st") == []
      assert text(doc, "#{dropped} .rm") == "#{local.identifier} · #{ceo.name}"

      refute has_element?(view, "#goal-run-dropped-#{unlinked.id}")
      refute planning.title in texts(doc, "#goal-run-dropped .rt2")

      Repo.delete!(run)
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :goal_met,
        started_at: started,
        idle_since: started,
        last_ticked_at: t,
        ended_at: t,
        summary: done.identifier
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".head .sub .stw") == "Goal met, 13 tasks left open"
    end

    test "N4: goal met shows only Dropped; a stopped run shows Left open, then Dropped", %{
      conn: conn,
      company: company,
      goal: goal,
      ceo: ceo,
      seed_issues: [done | _] = seeds
    } do
      t = now()

      for seed <- seeds do
        seed |> Ecto.Changeset.change(status: :done, completed_at: t) |> Repo.update!()
      end

      backlog = goal_task!(company, goal, %{status: :backlog})

      blocked =
        goal_task!(company, goal, %{status: :blocked, title: "Join the partner programme"})

      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :goal_met,
          started_at: DateTime.add(t, -60, :second),
          idle_since: t,
          last_ticked_at: t,
          ended_at: t,
          summary: done.identifier
        })

      {:ok, view, _html} = live(conn, page_path(goal))
      refute has_element?(view, "#goal-run-left-open")
      assert has_element?(view, "#goal-run-dropped-#{blocked.id}", "Join the partner programme")

      assert text(main_doc(view), "#goal-run-dropped .card-h .meta") ==
               "Left blocked, not cancelled"

      Repo.delete!(run)
      {:ok, goal} = Goals.update_goal(goal, %{status: "active"})

      moving =
        for status <- [:todo, :in_progress, :in_review] do
          goal_task!(company, goal, %{status: status})
        end

      planning =
        goal_task!(company, goal, %{
          title: "Mission Planning",
          status: :todo,
          assignee_id: ceo.id,
          assigned_role: "ceo",
          origin_type: "backlog_planner",
          origin_id: company.id
        })

      goal_run!(company, goal, %{
        status: :ended,
        stop_reason: :deadline,
        ended_at: now(),
        planning_issue_id: planning.id
      })

      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)

      assert Floki.attribute(doc, ".cr > .cr-c:first-child > section", "id") ==
               ["goal-run-result"]

      assert Floki.attribute(doc, ".cr > .cr-c:last-child > section", "id") ==
               ["goal-run-left-open", "goal-run-dropped", "goal-run-details"]

      # One in Later and one each To do, Working and In review; the planning task is not counted.
      assert text(doc, "#goal-run-left-open h2") == "Left open · 4"
      ids = Floki.attribute(doc, "#goal-run-left-open ul.rows > li", "id")
      expected = Enum.map([backlog | moving], &"goal-run-left-open-#{&1.id}")
      assert Enum.sort(ids) == Enum.sort(expected)

      assert Floki.attribute(doc, "#goal-run-dropped ul.rows > li", "id") ==
               ["goal-run-dropped-#{blocked.id}"]

      refute planning.title in texts(doc, "#goal-run-left-open .rt2, #goal-run-dropped .rt2")
    end

    test "End hands-off acknowledges the run and opens the Goal page", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :deadline, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))

      result = view |> element(~s(button[phx-click="end_hands_off"])) |> render_click()

      assert {:error, {:live_redirect, %{to: to}}} = result
      assert to == "/goals/#{goal.id}"
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
    end

    test "Start a new run opens the prefilled sheet; its Cancel comes back to the report", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      run =
        goal_run!(company, goal, %{status: :ended, stop_reason: :spend_limit, ended_at: now()})

      for {query, origin} <- [{"?from=/inbox", %{"from" => "/inbox"}}, {"", %{}}] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        goal_link = "/goals/#{goal.id}" <> query
        assert Floki.attribute(main_doc(view), ".next .pf a", "href") == [goal_link]
        view |> element(".next .ink a.pw", "Start a new run") |> render_click()
        launch = URI.parse(assert_patch(view))
        assert launch.path == page_path(goal)
        assert URI.decode_query(launch.query || "") == Map.put(origin, "start", "1")
        assert is_nil(Repo.reload!(run).acknowledged_at)

        assert text(main_doc(view), ~s(section[aria-labelledby="gr-lim-t"] .card-h .meta)) ==
                 "A new run counts from zero."

        view |> element(".ink a.pd", "Cancel") |> render_click()
        report = URI.parse(assert_patch(view))
        assert report.path == page_path(goal)
        assert URI.decode_query(report.query || "") == origin
        assert is_nil(Repo.reload!(run).acknowledged_at)
        assert has_element?(view, ~s([data-run-state="report"]))
        doc = main_doc(view)
        assert text(doc, ".next .nt") == "Raise this goal's spending limit"

        if origin != %{} do
          assert text(doc, ~s(.ctx a.ret[href="/inbox"])) == "Back to Inbox"
        end
      end
    end

    test "Start next goal acknowledges the run and opens New goal", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))

      result = view |> element(~s(button[phx-click="start_next_goal"])) |> render_click()

      assert {:error, {:live_redirect, %{to: "/goals/new"}}} = result
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
      assert Repo.reload!(goal).status == "completed"
    end

    test "Reopen goal makes the goal active again and opens the prefilled sheet", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :goal_met,
          ended_at: now(),
          max_agents: 9,
          max_runs: 123,
          spend_limit_usd: Decimal.new("40.125"),
          stop_on: DateTime.add(now(), 4 * 86_400, :second)
        })

      {:ok, view, _html} = live(conn, page_path(goal))
      reopen = ~s(.next .ink button.pd[phx-click="reopen_goal"])
      restart = ~s(.next .ink a.pd[href="/goals/#{goal.id}/run?start=1"])
      stop = run.stop_on |> DateTime.to_date() |> Date.to_iso8601()

      for {control, label} <- [{reopen, "Reopen goal"}, {restart, "Start a new run"}] do
        view |> element(control, label) |> render_click()
        assert_patch(view, page_path(goal) <> "?start=1")
        assert {:ok, %{status: "active"}} = Goals.get_goal(goal.id)
        assert is_nil(Repo.reload!(run).acknowledged_at)
        assert has_element?(view, @enabled_start, "Start run")

        for {field, value} <- [
              {"max_agents", "9"},
              {"max_runs", "123"},
              {"spend_limit_usd", "40.125"},
              {"stop_on", stop}
            ] do
          assert has_element?(view, ~s(input[name="run[#{field}]"][value="#{value}"]))
        end

        assert text(main_doc(view), ~s(section[aria-labelledby="gr-lim-t"] .card-h .meta)) ==
                 "A new run counts from zero."

        view |> element(".ink a.pd", "Cancel") |> render_click()
        assert_patch(view, page_path(goal))
        assert is_nil(Repo.reload!(run).acknowledged_at)
        assert has_element?(view, ~s([data-run-state="report"]))
        assert texts(main_doc(view), ".next .ink .conseq li") == ["The goal is active again."]
        assert text(main_doc(view), ".next .ink .ink-note") == @report_note
        refute has_element?(view, ~s([phx-click="reopen_goal"]))
        assert has_element?(view, restart, "Start a new run")
      end
    end

    test "Reopen is not blocked by a newer run recorded under another company", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      older = DateTime.add(now(), -300, :second)

      run =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :goal_met,
          started_at: older,
          ended_at: DateTime.add(older, 60, :second)
        })

      unique = System.unique_integer([:positive])

      {:ok, foreign_company} =
        Companies.create_company(%{name: "Foreign #{unique}", slug: "foreign-reopen-#{unique}"})

      foreign = goal_run!(foreign_company, goal)

      {:ok, view, _html} = live(conn, page_path(goal))
      view |> element(~s(button[phx-click="reopen_goal"]), "Reopen goal") |> render_click()

      assert_patch(view, page_path(goal) <> "?start=1")
      assert Repo.reload!(goal).status == "active"
      assert is_nil(Repo.reload!(run).acknowledged_at)
      assert Repo.reload!(foreign).status == :running
    end

    test "Reopen leaves a goal that is no longer a mission as it is", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, parent} = Goals.create_goal(%{company_id: company.id, title: "Parent mission"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))

      # Another tab moves the goal under a parent and completes it.
      {:ok, moved} =
        Goals.update_goal(goal, %{
          parent_id: parent.id,
          goal_type: :initiative,
          status: "completed"
        })

      assert moved.goal_type == :initiative

      assert {:error, {:live_redirect, %{to: to}}} =
               render_click(view, "reopen_goal", %{"id" => run.id})

      assert to == "/goals/#{goal.id}"
      assert Repo.reload!(goal).status == "completed"
      assert is_nil(Repo.reload!(run).acknowledged_at)
    end

    test "Reopen reloads without changing a goal whose report was closed in another tab", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))
      button = element(view, ~s(button[phx-click="reopen_goal"]), "Reopen goal")

      # No broadcast: the mounted report still offers its original action.
      closed_at = now()
      run |> Ecto.Changeset.change(acknowledged_at: closed_at) |> Repo.update!()
      assert {:error, {:live_redirect, %{to: to}}} = render_click(button)
      assert to == "/goals/#{goal.id}"
      assert Repo.reload!(goal).status == "completed"
      assert Repo.reload!(run).acknowledged_at == closed_at
    end

    test "Reopen uses the current goal when another tab has completed it again", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal) <> "?from=/inbox")
      assert has_element?(view, ~s([data-run-state="report"]))
      assert has_element?(view, ".next .ink a.pd", "Start a new run")

      {:ok, closed} = Goals.update_goal(goal, %{status: "completed"})
      assert closed.status == "completed"
      render_click(view, "reopen_goal", %{"id" => run.id})
      # The sheet keeps where the owner came from.
      assert_patch(view, page_path(goal) <> "?start=1&from=%2Finbox")
      assert Repo.reload!(goal).status == "active"
      assert is_nil(Repo.reload!(run).acknowledged_at)

      assert text(main_doc(view), ~s(section[aria-labelledby="gr-lim-t"] .card-h .meta)) ==
               "A new run counts from zero."
    end

    test "completed and cancelled stopped goals reopen before the unchanged launch sheet", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()

      for status <- ["completed", "cancelled"] do
        {:ok, closed} = Goals.update_goal(Repo.reload!(goal), %{status: status})

        run =
          goal_run!(company, closed, %{
            status: :ended,
            stop_reason: :owner_stopped,
            ended_at: now(),
            max_agents: 9,
            max_runs: 123,
            spend_limit_usd: Decimal.new("40.125"),
            stop_on: DateTime.add(now(), 4 * 86_400, :second)
          })

        {:ok, view, _html} = live(conn, page_path(goal))

        assert_r3_page(main_doc(view),
          page: "goal-run",
          h1: goal.title,
          kind: :deep,
          parent: "Goals",
          primaries: 1
        )

        assert has_element?(
                 view,
                 ~s(.next .ink button.pw[phx-click="reopen_goal"]),
                 "Reopen goal and start a new run"
               )

        refute has_element?(view, ".next .ink a.pw")
        view |> element(~s(button[phx-click="reopen_goal"])) |> render_click()

        assert_patch(view, page_path(goal) <> "?start=1")
        assert Repo.reload!(goal).status == "active"
        assert is_nil(Repo.reload!(run).acknowledged_at)
        assert has_element?(view, @enabled_start, "Start run")
        stop = run.stop_on |> DateTime.to_date() |> Date.to_iso8601()

        for {field, value} <- [
              {"max_agents", "9"},
              {"max_runs", "123"},
              {"spend_limit_usd", "40.125"},
              {"stop_on", stop}
            ] do
          assert has_element?(view, ~s(input[name="run[#{field}]"][value="#{value}"]))
        end

        view |> element(".ink a.pd", "Cancel") |> render_click()
        assert_patch(view, page_path(goal))
        assert is_nil(Repo.reload!(run).acknowledged_at)
        assert has_element?(view, ~s([data-run-state="report"]))
        assert text(main_doc(view), ".next .nt") == "Choose what happens next"
        Repo.delete!(run)
      end
    end

    test "a member's direct reopen event cannot change the goal or acknowledge the run", %{
      company: company,
      goal: goal
    } do
      {:ok, member} =
        Users.create_user(%{
          email: "reopen-member-#{System.unique_integer([:positive])}@example.com",
          name: "Member",
          password: "password1234"
        })

      {:ok, _} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company.id,
          role: "member",
          is_board_member: false
        })

      conn = conn_for(member, company)
      denied = "Only owners, admins, or board members can control runtime."

      for {status, reason, events} <- [
            {"completed", :goal_met, ["reopen_goal", "close_report", "start_next_goal"]},
            {"active", :owner_stopped, ["end_hands_off"]}
          ] do
        {:ok, goal} = Goals.update_goal(Repo.reload!(goal), %{status: status})
        run = goal_run!(company, goal, %{status: :ended, stop_reason: reason, ended_at: now()})

        for event <- events do
          {:ok, view, _html} = live(conn, page_path(goal))
          refute has_element?(view, ".flash-msg.err")
          render_click(view, event, %{"id" => run.id})
          doc = main_doc(view)
          assert texts(doc, ".flash-msg.err") == [denied]
          assert text(doc, ~s([data-run-state="report"] .flash-msg.err)) == denied
          assert Repo.reload!(goal).status == status
          assert is_nil(Repo.reload!(run).acknowledged_at)
        end

        Repo.delete!(run)
      end
    end

    test "a refusal on the report does not stay on a later click", %{
      company: company,
      goal: goal
    } do
      {:ok, member} =
        Users.create_user(%{
          email: "report-member-#{System.unique_integer([:positive])}@example.com",
          name: "Member",
          password: "password1234"
        })

      {:ok, membership} =
        Companies.create_membership(%{
          user_id: member.id,
          company_id: company.id,
          role: "member",
          is_board_member: false
        })

      conn = conn_for(member, company)
      denied = "Only owners, admins, or board members can control runtime."
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})

      [reopening, stale, closing] =
        for event <- ["reopen_goal", "reopen_goal", "close_report"] do
          {:ok, view, _html} = live(conn, page_path(goal))
          render_click(view, event, %{"id" => run.id})
          assert texts(main_doc(view), ".flash-msg.err") == [denied]

          # A click for another run only reloads, and the refusal goes.
          render_click(view, event, %{"id" => Ecto.UUID.generate()})
          refute has_element?(view, ".flash-msg.err")
          assert has_element?(view, ~s([data-run-state="report"]))

          render_click(view, event, %{"id" => run.id})
          assert texts(main_doc(view), ".flash-msg.err") == [denied]
          view
        end

      {:ok, _board} = Companies.update_membership(membership, %{is_board_member: true})

      # Reopen works now: the sheet opens without the old refusal.
      render_click(reopening, "reopen_goal", %{"id" => run.id})
      assert_patch(reopening, page_path(goal) <> "?start=1")
      refute has_element?(reopening, ".flash-msg.err")
      assert Repo.reload!(goal).status == "active"

      # The report was closed elsewhere: both clicks only reload, without the old refusal.
      run |> Ecto.Changeset.change(acknowledged_at: now()) |> Repo.update!()

      for {view, event} <- [{stale, "reopen_goal"}, {closing, "close_report"}] do
        render_click(view, event, %{"id" => run.id})
        refute has_element?(view, ~s([data-run-state="report"]))
        refute has_element?(view, ".flash-msg.err")
      end
    end

    test "an acknowledgement for the wrong page, reason or run only reloads", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      for {reason, offered, not_offered} <- [
            {:goal_met, ["close_report", "start_next_goal"], ["end_hands_off"]},
            {:owner_stopped, ["end_hands_off"], ["close_report", "start_next_goal"]}
          ] do
        run = goal_run!(company, goal, %{status: :ended, stop_reason: reason, ended_at: now()})
        wrong_id = Ecto.UUID.generate()
        wrong_reason = Enum.map(not_offered, &{&1, run.id})
        # Reopen for another run, or from the launch sheet, only reloads too.
        wrong_run = Enum.map(["reopen_goal" | offered], &{&1, wrong_id})
        launch = ~s(.head .chips a[href="/goals/#{goal.id}/edit"])

        for {query, marker, events} <- [
              {"?start=1", launch, Enum.map(["reopen_goal" | offered], &{&1, run.id})},
              {"", ~s([data-run-state="report"]), wrong_reason ++ wrong_run}
            ] do
          {:ok, view, _html} = live(conn, page_path(goal) <> query)

          for {event, id} <- events do
            # A plain no-op would leave the previous title on this page.
            title = text(main_doc(view), ".head h1") <> "!"
            {:ok, _} = Goals.update_goal(Repo.reload!(goal), %{title: title})
            render_click(view, event, %{"id" => id})
            assert has_element?(view, marker)
            assert text(main_doc(view), ".head h1") == title
            assert is_nil(Repo.reload!(run).acknowledged_at)
          end
        end

        stale =
          for event <- offered do
            {:ok, view, _html} = live(conn, page_path(goal))
            assert has_element?(view, ~s([data-run-state="report"]))
            {view, event}
          end

        closed_at = now()
        run |> Ecto.Changeset.change(acknowledged_at: closed_at) |> Repo.update!()

        for {view, event} <- stale do
          render_click(view, event, %{"id" => run.id})
          assert has_element?(view, launch, "Edit goal")
          refute has_element?(view, ~s([data-run-state="report"]))
          assert Repo.reload!(run).acknowledged_at == closed_at
        end

        Repo.delete!(run)
      end
    end

    test "a Start that arrives while the report is showing starts nothing", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      # Ended in an earlier second: the domain's same-second refusal must not be what stops it.
      ended = DateTime.add(now(), -30, :second)

      %{id: run_id} =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: DateTime.add(ended, -60, :second),
          ended_at: ended
        })

      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      assert has_element?(view, ~s([data-run-state="report"]))

      render_hook(view, "start_run", %{
        "run" => %{
          "max_agents" => "#{GoalRuns.seats_filled(company.id) + 1}",
          "spend_limit_usd" => "50",
          "stop_on" => Date.utc_today() |> Date.add(10) |> Date.to_iso8601(),
          "max_runs" => "60"
        }
      })

      assert has_element?(view, ~s([data-run-state="report"]))
      assert %GoalRun{id: ^run_id, acknowledged_at: nil} = GoalRuns.latest_run(goal.id)
      assert GoalRuns.active_run(company.id) == nil
    end

    test "Close report acknowledges a goal-met run and opens the Goal page", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, view, _html} = live(conn, page_path(goal))

      result = view |> element(~s(a[phx-click="close_report"])) |> render_click()

      assert {:error, {:live_redirect, %{to: to}}} = result
      assert to == "/goals/#{goal.id}"
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
      assert Repo.reload!(goal).status == "completed"
    end
  end

  describe "hands-off runs switched off on the server" do
    @off_note "Hands-off runs are turned off on this server."

    @tag :goal_activation_gate
    test "a direct launch: the note, Cancel stays, no Start", %{conn: conn, goal: goal} do
      stand_in_stops!()
      Application.put_env(:cympho, :goal_run_activation_enabled?, false)

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        doc = main_doc(view)

        assert texts(doc, ".ink .ink-note") == [@off_note]
        assert has_element?(view, ~s(.ink a.pd[href="/goals/#{goal.id}"]), "Cancel")
        refute has_element?(view, ".pw, .ink .conseq li")
      end
    end

    @tag :goal_activation_gate
    test "a sheet opened before the switch went off: Start writes nothing", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      old =
        goal_run!(company, goal, %{
          status: :ended,
          stop_reason: :owner_stopped,
          started_at: DateTime.add(now(), -60, :second),
          ended_at: DateTime.add(now(), -30, :second),
          spend_limit_usd: Decimal.new("50")
        })

      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      assert has_element?(view, @enabled_start, "Start run")

      Application.put_env(:cympho, :goal_run_activation_enabled?, false)
      view |> form("#goal-run-form", run: %{"max_runs" => "60"}) |> render_submit()

      assert is_nil(GoalRuns.active_run(company.id))
      assert texts(main_doc(view), ".ink .ink-note") == [@off_note]
      refute has_element?(view, @enabled_start)
      assert %GoalRun{acknowledged_at: nil} = Repo.reload!(old)
      assert GoalRuns.latest_run(goal.id).id == old.id
      refute_receive {:plan_company, _}
    end

    @tag :goal_activation_gate
    test "the room: no Resume run, a stale Resume does nothing, Stop run still works", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      run = goal_run!(company, goal, %{status: :paused, paused_at: now()})
      stand_in_stops!()
      {:ok, stale, _html} = live(conn, page_path(goal))
      assert has_element?(stale, ~s([phx-click="resume_run"]))

      Application.put_env(:cympho, :goal_run_activation_enabled?, false)
      render_click(stale, "resume_run", %{"id" => run.id})
      assert %GoalRun{status: :paused} = Repo.reload!(run)
      refute has_element?(stale, ~s([phx-click="resume_run"]))
      assert has_element?(stale, ".flash-msg.err", "turned off")
      refute_receive {:plan_company, _}

      {:ok, view, _html} = live(conn, page_path(goal))
      refute has_element?(view, ~s([phx-click="resume_run"]))
      view |> element(~s(button[phx-click="stop_run"])) |> render_click()
      assert %GoalRun{status: :ended, stop_reason: :owner_stopped} = Repo.reload!(run)
    end

    @tag :goal_activation_gate
    test "a stopped report: no new run, ?start=1 keeps the report, End hands-off is the primary",
         %{conn: conn, company: company, goal: goal} do
      run =
        goal_run!(company, goal, %{status: :ended, stop_reason: :spend_limit, ended_at: now()})

      Application.put_env(:cympho, :goal_run_activation_enabled?, false)

      for query <- ["", "?start=1"] do
        {:ok, view, _html} = live(conn, page_path(goal) <> query)
        doc = main_doc(view)

        assert has_element?(view, ~s([data-run-state="report"]))
        refute has_element?(view, ~s(a[href="/goals/#{goal.id}/run?start=1"]))
        assert text(doc, ".next .paper .nt") == "Review the stopped run"
        assert texts(doc, ".pw") == ["End hands-off"]
        assert has_element?(view, ~s(.next .ink .pw[phx-click="end_hands_off"][data-confirm]))
      end

      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1")
      result = view |> element(~s([phx-click="end_hands_off"])) |> render_click()
      assert {:error, {:live_redirect, %{to: to}}} = result
      assert to == "/goals/#{goal.id}"
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
    end

    @tag :goal_activation_gate
    test "a goal-met report: no Reopen, a stale Reopen leaves the goal, Close and Start next stay",
         %{conn: conn, company: company, goal: goal} do
      {:ok, goal} = Goals.update_goal(goal, %{status: "completed"})
      run = goal_run!(company, goal, %{status: :ended, stop_reason: :goal_met, ended_at: now()})
      {:ok, stale, _html} = live(conn, page_path(goal))
      assert has_element?(stale, ~s([phx-click="reopen_goal"]))

      Application.put_env(:cympho, :goal_run_activation_enabled?, false)
      stale |> element(~s([phx-click="reopen_goal"])) |> render_click()
      assert Repo.reload!(goal).status == "completed"
      assert %GoalRun{acknowledged_at: nil} = Repo.reload!(run)
      assert has_element?(stale, ~s([data-run-state="report"]))
      refute has_element?(stale, ~s([phx-click="reopen_goal"]))

      {:ok, view, _html} = live(conn, page_path(goal))

      refute has_element?(view, ~s([phx-click="reopen_goal"]))
      refute has_element?(view, ~s(a[href="/goals/#{goal.id}/run?start=1"]))
      assert has_element?(view, ~s(.next .pf a[phx-click="close_report"]), "Close report")

      result = view |> element(~s(button[phx-click="start_next_goal"])) |> render_click()
      assert {:error, {:live_redirect, %{to: "/goals/new"}}} = result
      assert %GoalRun{acknowledged_at: %DateTime{}} = Repo.reload!(run)
    end
  end

  describe "live updates" do
    test "launch refresh and minute reread keep typed values and visible errors", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, view, _html} = live(conn, page_path(goal))
      view |> form("#goal-run-form", run: %{"max_agents" => "1"}) |> render_change()

      error = "must be at least 4, the seats filled today"
      assert text(main_doc(view), ~s([data-limit="max_agents"] .err)) == error
      assert :sys.get_state(view.pid).socket.assigns.form.source.action == :validate

      for {title, trigger} <- [{"After broadcast", :broadcast}, {"After reread", :reread}] do
        {:ok, _renamed} = Goals.update_goal(goal, %{title: title})
        refute text(main_doc(view), "#gr-h") == title

        case trigger do
          :broadcast ->
            Cympho.PubSubGuard.company_broadcast(
              company.id,
              "company",
              {:company_updated, company}
            )

          :reread ->
            send(view.pid, :reread)
        end

        wait_until(fn -> assert text(main_doc(view), "#gr-h") == title end, 3_000)
        assert text(main_doc(view), ~s([data-limit="max_agents"] .err)) == error
        assert has_element?(view, ~s(input[name="run[max_agents]"][value="1"]))
        assert :sys.get_state(view.pid).socket.assigns.form.source.action == :validate
      end
    end

    test "a renamed and paused company is named on the open launch sheet", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, view, _html} = live(conn, page_path(goal))
      assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"

      {:ok, _updated} =
        Companies.execute_company_update(company, %{
          name: "North",
          status: "paused",
          paused_at: now(),
          paused_reason: "maintenance"
        })

      wait_until(
        fn ->
          assert texts(main_doc(view), ".ink .ink-note") == ["North is paused. Resume it first."]
        end,
        3_000
      )
    end

    test "a hire made elsewhere shows on the open launch sheet", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, view, _html} = live(conn, page_path(goal))
      help = ~s([data-limit="max_agents"] .fld .help)

      assert text(main_doc(view), help) ==
               "The CEO does not take a seat. 4 filled today, 3 free to hire into."

      {:ok, _hire} =
        Cympho.Agents.create_agent(%{company_id: company.id, name: "New hire", role: :engineer})

      wait_until(
        fn ->
          assert text(main_doc(view), help) ==
                   "The CEO does not take a seat. 5 filled today, 2 free to hire into."
        end,
        3_000
      )
    end

    test "a refused Start's message stays on the sheet and does not follow it into the room", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      stand_in_stops!()
      {:ok, view, _html} = live(conn, page_path(goal))
      retry = "Please try Start again in a moment."

      with_mock GoalRuns, [:passthrough], start: fn _, _, _ -> {:error, :start_too_soon} end do
        view |> form("#goal-run-form") |> render_submit()
        assert has_element?(view, ".flash-msg.err", retry)
      end

      # A refresh that stays on the sheet keeps the message.
      {:ok, _renamed} = Goals.update_goal(goal, %{title: "Renamed"})
      Cympho.PubSubGuard.company_broadcast(company.id, "company", {:company_updated, company})
      wait_until(fn -> assert text(main_doc(view), "#gr-h") == "Renamed" end, 3_000)
      assert has_element?(view, ".flash-msg.err", retry)

      # Somebody else starts the run: the room opens without the sheet's message.
      run = goal_run!(company, goal)
      Cympho.PubSubGuard.company_broadcast(company.id, "goal_runs", {:goal_run_changed, run.id})
      wait_until(fn -> assert has_element?(view, ~s([data-run-state="room"])) end, 3_000)
      refute has_element?(view, ".flash-msg.err")
    end

    test "a run change made elsewhere redraws the page within the debounce", %{
      conn: conn,
      company: company,
      goal: goal,
      user: user
    } do
      run = goal_run!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))

      socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :refresh, nil)
      change = {:goal_run_changed, run.id}
      {:noreply, first} = CymphoWeb.GoalLive.Run.handle_info(change, socket)
      timer = first.assigns.refresh
      assert is_reference(timer)

      {:noreply, second} = CymphoWeb.GoalLive.Run.handle_info(change, first)
      assert second.assigns.refresh == timer
      # One second, read from the timer itself: nothing waits for it.
      assert Process.cancel_timer(timer) in 500..1_000

      {:ok, _paused} = GoalRuns.pause(run, user)

      wait_until(fn -> assert has_element?(view, ~s(button[phx-click="resume_run"])) end, 3_000)
    end

    test "a run status broadcast redraws the Agents band", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      run = goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      task = goal_task!(company, goal)
      {:ok, view, _html} = live(conn, page_path(goal))
      doc = main_doc(view)
      assert text(doc, "#goal-run-agent-#{engineer.id} .lr-st") == "Idle"
      refute text(doc, ".rh-r .now-t > span") == "1 working"
      assert text(doc, "#goal-run-seats .card-h .meta") == "8 seats: 4 filled, 0 working"
      assert text(doc, "#goal-run-limit-runs .lr-tr") == "0 of 400"

      heartbeat =
        agent_run!(engineer, task, %{status: "running", started_at: now(), completed_at: nil})

      assert DateTime.compare(heartbeat.started_at, run.started_at) == :gt
      CymphoWeb.Events.broadcast_run_status(heartbeat, :run_started)

      wait_until(
        fn ->
          doc = main_doc(view)
          assert text(doc, "#goal-run-agent-#{engineer.id} .lr-st") == "Working"
          assert text(doc, ".rh-r .now-t > span") == "1 working"
          assert text(doc, "#goal-run-seats .card-h .meta") == "8 seats: 4 filled, 1 working"
          assert text(doc, "#goal-run-limit-runs .lr-tr") == "1 of 400"
        end,
        3_000
      )
    end

    test "an agent update redraws the engineer's name in the mounted room", %{
      conn: conn,
      company: company,
      goal: goal,
      agents: agents
    } do
      goal_run!(company, goal)
      engineer = Enum.find(agents, &(&1.role == :engineer))
      {:ok, view, _html} = live(conn, page_path(goal))
      name = "#goal-run-agent-#{engineer.id} .rt"
      assert text(main_doc(view), name) == engineer.name

      {:ok, _updated} = Cympho.Agents.update_agent(engineer, %{name: "Renamed engineer"})

      wait_until(fn -> assert text(main_doc(view), name) == "Renamed engineer" end, 3_000)
    end

    test "a published goal-run change switches the launch sheet to the room", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      {:ok, view, _html} = live(conn, page_path(goal) <> "?start=1&from=/")
      assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"
      run = goal_run!(company, goal)
      change = {:goal_run_changed, run.id}
      Cympho.PubSubGuard.company_broadcast(company.id, "goal_runs", change)
      wait_until(fn -> assert has_element?(view, ~s([data-run-state="room"])) end, 3_000)

      # The room drops ?start=1 by itself and keeps where the owner came from.
      assert_patch(view, page_path(goal) <> "?from=%2F")
      assert has_element?(view, ~s([data-run-state="room"]))
      assert text(main_doc(view), ~s(.ctx a.ret[href="/"])) == "Back to Home"

      {:ok, _completed} = Goals.update_goal(goal, %{status: "completed"})

      run
      |> Ecto.Changeset.change(status: :ended, stop_reason: :goal_met, ended_at: now())
      |> Repo.update!()

      Cympho.PubSubGuard.company_broadcast(company.id, "goal_runs", change)
      wait_until(fn -> assert has_element?(view, ~s([data-run-state="report"])) end, 3_000)
      assert text(main_doc(view), ~s(.ctx a.ret[href="/"])) == "Back to Home"
    end

    test "the minute re-read shows late limit checks with no message", %{
      conn: conn,
      company: company,
      goal: goal
    } do
      t = now()
      run = goal_run!(company, goal, %{started_at: DateTime.add(t, -30 * 60, :second)})
      {:ok, view, _html} = live(conn, page_path(goal))
      refute has_element?(view, ".head .late")

      tick = DateTime.add(t, -20 * 60, :second)
      run |> Ecto.Changeset.change(last_ticked_at: tick) |> Repo.update!()

      before_reread = DateTime.utc_now()
      send(view.pid, :reread)

      # The page counts whole minutes on its own clock: any minute between the two instants.
      wait_until(
        fn ->
          assert [late] = texts(main_doc(view), ".head .late")
          assert late in late_lines(tick, before_reread, DateTime.utc_now())
        end,
        3_000
      )
    end

    test "every message of the page's four topics schedules the refresh", %{company: company} do
      socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, :refresh, nil)

      agent_events = [
        :agent_created,
        :agent_updated,
        :agent_paused,
        :agent_resumed,
        :agent_terminated
      ]

      company_events = [
        :company_paused,
        :company_resumed,
        :company_updated,
        :company_runtime_low_power
      ]

      # Each message as its publisher sends it: a deleted agent is only its id.
      messages =
        [
          {:goal_run_changed, Ecto.UUID.generate()},
          %Phoenix.Socket.Broadcast{event: "run_status"},
          {:agent_deleted, Ecto.UUID.generate()},
          {:company_runtime_stopped, company, %{}}
        ] ++
          Enum.map(agent_events, &{&1, %Cympho.Agents.Agent{}}) ++
          Enum.map(company_events, &{&1, company})

      for message <- messages do
        {:noreply, scheduled} = CymphoWeb.GoalLive.Run.handle_info(message, socket)
        timer = scheduled.assigns.refresh
        assert is_reference(timer), "no refresh for #{inspect(message, limit: 3)}"
        Process.cancel_timer(timer)
      end

      # Run output arrives on the runs topic too; it does not redraw the page.
      for message <- [%Phoenix.Socket.Broadcast{event: "run_progress"}, {:something_else, 1}] do
        {:noreply, ignored} = CymphoWeb.GoalLive.Run.handle_info(message, socket)
        assert is_nil(ignored.assigns.refresh)
      end
    end

    test "an unknown message is ignored", %{conn: conn, company: company, goal: goal} do
      {:ok, view, _html} = live(conn, page_path(goal))
      goal_run!(company, goal)
      send(view.pid, {:something_else, 1})

      assert is_nil(:sys.get_state(view.pid).socket.assigns[:refresh])
      assert text(main_doc(view), ".crumb [aria-current]") == "Start a run"
      assert has_element?(view, ~s(.head .chips a[href="/goals/#{goal.id}/edit"]), "Edit goal")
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

  # The page counts whole minutes on its own clock: every minute it could have
  # read between the two instants around the mount.
  defp late_lines(from, before_mount, after_render) do
    for min <-
          DateTime.diff(before_mount, from, :minute)..DateTime.diff(after_render, from, :minute),
        do: "Limit checks have not run for #{min} min. Nothing new starts past a limit."
  end
end
