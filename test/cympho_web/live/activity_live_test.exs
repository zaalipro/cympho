defmodule CymphoWeb.ActivityLiveTest do
  use CymphoWeb.LiveCase, async: true

  import CymphoWeb.R3PageHelpers

  alias Cympho.Activities.Activity
  alias Cympho.Repo

  # Replace the auto-logged "created" activity with `count` markers whose
  # inserted_at is strictly increasing, so page boundaries are predictable.
  defp seed_markers(company, issue, count, day \\ ~D[2026-01-01]) do
    Repo.delete_all(Activity)

    entries =
      for i <- 1..count do
        n = String.pad_leading(Integer.to_string(i), 3, "0")

        %{
          id: Ecto.UUID.generate(),
          issue_id: issue.id,
          company_id: company.id,
          actor_type: "system",
          action: "marker_#{n}",
          metadata: %{},
          inserted_at: DateTime.add(DateTime.new!(day, ~T[00:00:00]), i, :second)
        }
      end

    Repo.insert_all(Activity, entries)
  end

  defp insert_activity(issue, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    attrs =
      %{
        issue_id: issue.id,
        company_id: issue.company_id,
        actor_type: "system",
        actor_id: nil,
        action: "created",
        metadata: %{},
        inserted_at: now
      }
      |> Map.merge(attrs)

    Repo.insert!(struct(Activity, attrs))
  end

  defp utc_at(date, time), do: DateTime.new!(date, time, "Etc/UTC")

  defp rhythm_count(doc, date) do
    text(doc, ~s(#activity-rhythm a[data-day="#{date}"] .act-rhythm-count)) |> String.to_integer()
  end

  test "filters a selected day by UTC midnight boundaries", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "UTC day probe", company_id: company.id})
    Repo.delete_all(Activity)

    day = Date.add(Date.utc_today(), -1)
    Repo.query!("SET LOCAL TIME ZONE 'America/Los_Angeles'")

    insert_activity(issue, %{
      action: "budget_threshold_exceeded",
      inserted_at: utc_at(Date.add(day, -1), ~T[23:59:59])
    })

    first =
      insert_activity(issue, %{action: "status_changed", inserted_at: utc_at(day, ~T[00:00:00])})

    last =
      insert_activity(issue, %{action: "heartbeat_failed", inserted_at: utc_at(day, ~T[23:59:59])})

    insert_activity(issue, %{
      action: "assigned",
      inserted_at: utc_at(Date.add(day, 1), ~T[00:00:00])
    })

    {:ok, view, html} = live(conn, "/activity?day=#{day}")
    doc = main_doc(html)

    assert Floki.attribute(doc, "#activity-list .lrow", "id") == [
             "activities-#{last.id}",
             "activities-#{first.id}"
           ]

    assert text(doc, "[data-testid=activity-command]") =~ "Open operations"
    assert text(doc, "#activity-lane-issue .mono") == "1"
    assert text(doc, "#activity-lane-cost .mono") == "0"
    assert rhythm_count(doc, day) == 2
    assert rhythm_count(doc, Date.add(day, 1)) == 1
    assert text(doc, "#activity-filter summary .mono") == "1"
    assert text(doc, "#activity-clear-day") =~ "#{day} UTC"
    assert has_element?(view, "#activity-filter button[phx-click=clear_filters]")

    view |> element("#activity-lane-runtime a", "Show heartbeat failed") |> render_click()

    assert assert_patch(view) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() ==
             %{"day" => to_string(day), "filter_action" => "heartbeat_failed"}

    assert has_element?(view, "#activities-#{last.id}")
    refute has_element?(view, "#activities-#{first.id}")
  end

  test "malformed and far-future day values do not crash", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} =
      Cympho.Issues.create_issue(%{title: "Invalid day probe", company_id: company.id})

    Repo.delete_all(Activity)

    older =
      insert_activity(issue, %{
        action: "created",
        inserted_at: utc_at(~D[2026-01-02], ~T[12:00:00])
      })

    newer =
      insert_activity(issue, %{
        action: "status_changed",
        inserted_at: utc_at(~D[2026-01-03], ~T[12:00:00])
      })

    {:ok, view, _html} = live(conn, "/activity?day=9999-12-31")
    assert has_element?(view, "#activity-clear-day", "9999-12-31")
    assert has_element?(view, "[data-testid=activity-command]", "No matching activity")
    refute has_element?(view, "#activity-list .lrow")

    for query <- [
          "day=2026-02-30",
          "day=2026-1-2",
          "day=-2026-01-02",
          "day[]=2026-01-02",
          "day[x]=1"
        ] do
      render_patch(view, "/activity?#{query}")
      assert has_element?(view, "#activities-#{older.id}")
      assert has_element?(view, "#activities-#{newer.id}")
      refute has_element?(view, "#activity-clear-day")
      refute has_element?(view, "#activity-filter summary .mono")
    end
  end

  test "rhythm totals use seven UTC days and preserve action actor scope", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Rhythm probe", company_id: company.id})

    {:ok, other} =
      Cympho.Companies.create_company(%{
        name: "Other",
        slug: "other-#{System.unique_integer([:positive])}"
      })

    {:ok, foreign} = Cympho.Issues.create_issue(%{title: "Private", company_id: other.id})
    Repo.delete_all(Activity)

    today = Date.utc_today()
    selected_day = Date.add(today, -2)

    event = %{
      action: "status_changed",
      actor_type: "user",
      inserted_at: utc_at(today, ~T[00:00:00])
    }

    insert_activity(issue, event)
    insert_activity(issue, %{event | inserted_at: utc_at(today, ~T[10:00:00])})
    selected = %{event | inserted_at: utc_at(selected_day, ~T[11:00:00])}
    insert_activity(issue, selected)
    insert_activity(foreign, selected)
    insert_activity(issue, %{selected | action: "title_changed"})
    insert_activity(issue, %{selected | actor_type: "system"})
    insert_activity(issue, %{event | inserted_at: utc_at(Date.add(today, -6), ~T[00:00:00])})
    insert_activity(issue, %{event | inserted_at: utc_at(Date.add(today, -7), ~T[23:59:59])})
    insert_activity(issue, %{event | inserted_at: utc_at(Date.add(today, 1), ~T[00:00:00])})

    {:ok, _view, html} =
      live(
        conn,
        "/activity?day=#{Date.to_iso8601(selected_day)}&filter_action=status_changed&filter_actor_type=user"
      )

    doc = main_doc(html)

    days = Date.range(Date.add(today, -6), today)
    assert Floki.attribute(doc, "#activity-rhythm a", "data-day") == Enum.map(days, &to_string/1)
    assert Enum.map(days, &rhythm_count(doc, &1)) == [1, 0, 0, 0, 1, 0, 2]

    assert texts(doc, "#activity-rhythm table td") == [
             "1 event",
             "0 events",
             "0 events",
             "0 events",
             "1 event",
             "0 events",
             "2 events"
           ]

    assert length(Floki.find(doc, "#activity-list .lrow")) == 1
    assert length(Floki.find(doc, "#activity-rhythm .act-rhythm-bar")) == 3

    assert length(Floki.find(doc, ".ui-advanced-only #activity-rhythm a[data-phx-link=patch]")) ==
             7

    simple = Floki.filter_out(doc, ".ui-advanced-only")
    assert Floki.find(simple, "#activity-rhythm") == []
    assert Floki.find(simple, "#activity-clear-day") != []
    assert Floki.find(simple, "#activity-list .lrow") != []

    assert Floki.attribute(doc, "#activity-rhythm a[aria-current=date]", "data-day") == [
             to_string(selected_day)
           ]

    assert text(doc, "#activity-rhythm") =~ "UTC"
    assert text(doc, "#activity-rhythm") =~ "0 events"
  end

  @tag membership_role: "viewer"
  test "a viewer can select and clear a day without losing the other filters", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Clear day probe", company_id: company.id})
    Repo.delete_all(Activity)

    day = Date.add(Date.utc_today(), -1)

    selected =
      insert_activity(issue, %{
        action: "status_changed",
        actor_type: "user",
        inserted_at: utc_at(day, ~T[09:00:00])
      })

    retained =
      insert_activity(issue, %{
        action: "status_changed",
        actor_type: "user",
        inserted_at: utc_at(Date.add(day, 1), ~T[09:00:00])
      })

    {:ok, view, _html} = live(conn, "/activity")
    [picker_id] = Floki.attribute(main_doc(view), "#activity-day-form [data-picker]", "id")
    picker_value = fn -> Floki.attribute(main_doc(view), "##{picker_id}", "data-picker-value") end

    view |> form("#activity-day-form", day: to_string(day)) |> render_change()
    assert_patch(view, "/activity?day=#{day}")
    assert picker_value.() == [to_string(day)]

    render_change(view, "filter", %{"filter_action" => "status_changed"})
    assert_patch(view)
    render_change(view, "filter", %{"filter_actor_type" => "user"})
    assert_patch(view)
    assert has_element?(view, "#activities-#{selected.id}")
    refute has_element?(view, "#activities-#{retained.id}")
    assert text(main_doc(view), "#activity-filter summary .mono") == "3"

    view |> element("#activity-clear-day") |> render_click()

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "filter_action" => "status_changed",
             "filter_actor_type" => "user"
           }

    assert has_element?(view, "#activities-#{selected.id}")
    assert has_element?(view, "#activities-#{retained.id}")
    refute has_element?(view, "#activity-clear-day")
    assert picker_value.() == [""]

    view |> element(~s(#activity-rhythm a[data-day="#{day}"])) |> render_click()
    assert picker_value.() == [to_string(day)]
    assert text(main_doc(view), "#activity-filter summary .mono") == "3"
    view |> element("#activity-filter button[phx-click=clear_filters]") |> render_click()
    refute has_element?(view, "#activity-clear-day")
    refute has_element?(view, "#activity-filter summary .mono")
    assert picker_value.() == [""]

    other_day = Date.add(day, 1)
    render_patch(view, "/activity?day=#{other_day}")
    assert picker_value.() == [to_string(other_day)]
  end

  test "a populated audit lane narrows an actor filter and only empty lanes clear it", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Actor scope", company_id: company.id})
    Repo.delete_all(Activity)
    match = insert_activity(issue, %{actor_type: "agent", action: "heartbeat_failed"})
    insert_activity(issue, %{actor_type: "agent", action: "assigned"})
    insert_activity(issue, %{actor_type: "system", action: "heartbeat_failed"})

    {:ok, view, _html} = live(conn, "/activity?filter_actor_type=agent")
    assert has_element?(view, "#activity-lane-runtime a", "Show heartbeat failed")
    view |> element("#activity-lane-runtime a") |> render_click()

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "filter_actor_type" => "agent",
             "filter_action" => "heartbeat_failed"
           }

    assert Floki.attribute(main_doc(view), "#activity-list .lrow", "id") == [
             "activities-#{match.id}"
           ]

    assert has_element?(view, "#activity-lane-runtime a", "Show heartbeat failed")
    view |> element("#activity-lane-issue a", "Clear filters") |> render_click()
    assert_patch(view, "/activity")
    assert length(Floki.find(main_doc(view), "#activity-list .lrow")) == 3
  end

  test "other lane actions are represented and can clear action while retaining day and actor", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Other action", company_id: company.id})
    Repo.delete_all(Activity)
    day = Date.utc_today()

    insert_activity(issue, %{
      action: "agent_action",
      actor_type: "user",
      inserted_at: utc_at(day, ~T[09:00:00])
    })

    {:ok, view, _html} = live(conn, "/activity?day=#{day}&filter_actor_type=user")
    assert has_element?(view, "#activity-lane-other a", "Show agent action")
    view |> element("#activity-lane-other a") |> render_click()

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "day" => to_string(day),
             "filter_actor_type" => "user",
             "filter_action" => "agent_action"
           }

    assert has_element?(view, "#activity-filter-action option[value='agent_action'][selected]")
    assert has_element?(view, "#activity-filter [data-select-display]", "Agent action")
    view |> form("#activity-action-form", filter_action: "") |> render_change()

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "day" => to_string(day),
             "filter_actor_type" => "user"
           }

    assert has_element?(view, "#activity-filter-action option[value=''][selected]")
    assert length(Floki.find(main_doc(view), "#activity-filter-action option[value='']")) == 1
  end

  test "day-filtered pagination still loads the next keyset page", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} =
      Cympho.Issues.create_issue(%{title: "Dated pagination probe", company_id: company.id})

    day = Date.add(Date.utc_today(), -1)
    seed_markers(company, issue, 51, day)
    other = insert_activity(issue, %{inserted_at: utc_at(Date.add(day, -1), ~T[23:59:59])})

    {:ok, view, html} = live(conn, "/activity?day=#{day}")
    assert text(main_doc(html), "#activity-list") =~ "Marker 051"
    refute html =~ "Marker 001"
    assert rhythm_count(main_doc(html), day) == 51

    view |> element("#activity-sentinel") |> render_hook("next-page")
    assert has_element?(view, "#activity-list", "Marker 001")
    refute has_element?(view, "#activities-#{other.id}")
    refute has_element?(view, "#activity-sentinel")

    view |> element(~s(#activity-rhythm a[data-day="#{Date.add(day, -1)}"])) |> render_click()
    assert has_element?(view, "#activities-#{other.id}")
    refute has_element?(view, "#activity-list", "Marker 001")
  end

  test "shows the empty state when there are no activities", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/activity")
    doc = main_doc(html)
    # r3 (v7 G4): a root page under Home; the filters sit behind one Filter chip.
    assert_r3_page(doc, page: "activity", h1: "Activity", kind: :root, primaries: 0)
    assert Floki.find(doc, ~s(details#activity-filter select[name="filter_action"])) != []
    assert Floki.find(doc, ~s(details#activity-filter select[name="filter_actor_type"])) != []
    assert Floki.find(doc, ~s(section#activity-feed #activity-list.rows)) != []
    assert [link] = Floki.find(doc, "#activity-lane-cost a[href='#activity-feed']")
    assert Floki.attribute(link, "data-phx-link") == []
    assert html =~ ~s(data-testid="activity-command")
    assert html =~ "No company activity has been captured yet"
    assert html =~ "Audit lanes"
    assert html =~ "Issue changes"
    assert html =~ "Governance decisions"
    assert html =~ "Spend events"
    assert html =~ "Runtime events"
    assert html =~ "No activity found."
  end

  test "activity command prioritizes budget threshold activity", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Spend spike", company_id: company.id})

    Repo.delete_all(Activity)

    insert_activity(issue, %{action: "created"})

    insert_activity(issue, %{
      actor_type: "user",
      actor_id: Ecto.UUID.generate(),
      action: "approval_created",
      metadata: %{"user_name" => "Nina Owner"}
    })

    insert_activity(issue, %{action: "heartbeat_failed"})

    insert_activity(issue, %{
      action: "budget_threshold_exceeded",
      metadata: %{"threshold_type" => "issue"}
    })

    {:ok, _view, html} = live(conn, "/activity")

    assert html =~ ~s(data-testid="activity-command")
    assert html =~ "Review budget threshold activity before the next run"
    assert html =~ "Open costs"
    assert html =~ "Budget threshold exceeded"
    assert html =~ "Nina Owner"
    # The six-number metric strip is gone; the audit lane cards are the only
    # place the per-family counts render now.
    assert html =~ ~s(data-testid="activity-audit-lanes")
    assert html =~ "Audit lanes"
    assert html =~ "Issue changes"
    assert html =~ "Governance decisions"
    assert html =~ "Spend events"
    assert html =~ "Runtime events"
    assert html =~ "Other events"
    assert html =~ "Show budget threshold exceeded"
    assert html =~ ~s(href="/activity?filter_action=budget_threshold_exceeded")
    assert html =~ "Show approval created"
    assert html =~ ~s(href="/activity?filter_action=approval_created")
  end

  # r3 ground-r1 IMP-1: rows store only the actor id, so the feed printed
  # "User f25863fb" for the owner's own actions.
  test "names user and agent actors from the company, not their id", %{
    conn: conn,
    current_company: company
  } do
    unique = System.unique_integer([:positive])
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Named actors", company_id: company.id})

    {:ok, member} =
      Cympho.Users.create_user(%{
        email: "maya-#{unique}@example.com",
        name: "Maya Chen",
        password: "password1234"
      })

    {:ok, _} =
      Cympho.Companies.create_membership(%{
        user_id: member.id,
        company_id: company.id,
        role: "owner"
      })

    {:ok, outsider} =
      Cympho.Users.create_user(%{
        email: "outsider-#{unique}@example.com",
        name: "Olga Outsider",
        password: "password1234"
      })

    {:ok, agent} =
      Cympho.Agents.create_agent(%{
        company_id: company.id,
        name: "Ravi",
        role: :engineer,
        status: :idle,
        adapter: :claude_code
      })

    Repo.delete_all(Activity)

    by_member =
      insert_activity(issue, %{actor_type: "user", actor_id: member.id, action: "status_changed"})

    by_agent =
      insert_activity(issue, %{actor_type: "agent", actor_id: agent.id, action: "assigned"})

    by_outsider =
      insert_activity(issue, %{actor_type: "user", actor_id: outsider.id, action: "title_changed"})

    {:ok, view, html} = live(conn, "/activity")
    row = fn activity -> view |> element("#activities-#{activity.id}") |> render() end

    # Each event is a row: the sentence, then who · task · when.
    doc = main_doc(html)
    assert text(doc, "#activities-#{by_member.id} .rt") =~ "Status changed"
    assert text(doc, "#activities-#{by_member.id} .rm") =~ "Maya Chen · Named actors"

    assert Floki.attribute(doc, "#activities-#{by_member.id} .rm a.ul", "href") == [
             "/issues/#{issue.id}"
           ]

    assert row.(by_member) =~ "Maya Chen"
    refute html =~ "User #{String.slice(member.id, 0, 8)}"
    assert row.(by_agent) =~ "Ravi"
    refute html =~ "Agent #{String.slice(agent.id, 0, 8)}"
    # Only the company's own members are named.
    refute html =~ "Olga Outsider"
    assert row.(by_outsider) =~ "User #{String.slice(outsider.id, 0, 8)}"
  end

  test "each row reads as a sentence from the event's own detail", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Sentence probe", company_id: company.id})
    Repo.delete_all(Activity)

    status =
      insert_activity(issue, %{
        action: "status_changed",
        metadata: %{"from" => "todo", "to" => "in_progress"}
      })

    cost = insert_activity(issue, %{action: "cost_incurred", metadata: %{"amount" => "1.25"}})

    # A nested value is not a sentence part: the row keeps the action's label.
    nested =
      insert_activity(issue, %{action: "status_changed", metadata: %{"to" => %{"x" => 1}}})

    failed = insert_activity(issue, %{action: "heartbeat_failed"})

    {:ok, _view, html} = live(conn, "/activity")
    doc = main_doc(html)

    assert text(doc, "#activities-#{status.id} .rt") == "Status changed from todo to in progress"
    assert text(doc, "#activities-#{cost.id} .rt") == "Cost incurred: 1.25"
    assert text(doc, "#activities-#{nested.id} .rt") == "Status changed"
    # A failure is a problem row.
    assert Floki.find(doc, "#activities-#{failed.id} .kt.p") != []
    assert Floki.find(doc, "#activities-#{status.id} .kt.p") == []
  end

  test "a title change names the old and the new title, as written", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Title probe", company_id: company.id})
    Repo.delete_all(Activity)

    renamed =
      insert_activity(issue, %{
        action: "title_changed",
        metadata: %{"from" => "fix_login", "to" => "Fix the login"}
      })

    only_to = insert_activity(issue, %{action: "title_changed", metadata: %{"to" => "New name"}})

    work =
      insert_activity(issue, %{
        action: "work_product_created",
        metadata: %{"title" => "release_notes.md"}
      })

    {:ok, _view, html} = live(conn, "/activity")
    doc = main_doc(html)

    assert text(doc, "#activities-#{renamed.id} .rt") ==
             "Title changed from “fix_login” to “Fix the login”"

    assert text(doc, "#activities-#{only_to.id} .rt") == "Title changed to “New name”"
    assert text(doc, "#activities-#{work.id} .rt") == "Work product created: release_notes.md"
  end

  # An audit row keeps its clock after a day, as the Audit log's rows do.
  test "an event's time keeps the day and the clock", %{conn: conn, current_company: company} do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Clock probe", company_id: company.id})
    Repo.delete_all(Activity)

    old = insert_activity(issue, %{inserted_at: ~U[2026-01-02 14:05:00Z]})

    {:ok, _view, html} = live(conn, "/activity")

    assert text(main_doc(html), "#activities-#{old.id} .rm .nw") == "Fri 2 Jan 14:05"
  end

  test "filtered empty command clears back to the activity feed", %{
    conn: conn,
    current_company: company
  } do
    {:ok, _issue} =
      Cympho.Issues.create_issue(%{title: "System-only event", company_id: company.id})

    {:ok, _view, html} = live(conn, "/activity?filter_actor_type=user")

    # The Filter chip counts the filters in use.
    assert text(main_doc(html), "#activity-filter summary .mono") == "1"
    assert html =~ "No matching activity in this view"
    assert html =~ "Clear filters"
    assert html =~ ~s(href="/activity")
    assert html =~ "Audit lanes"
    assert html =~ "Filtered out"
  end

  test "streams the first page and appends the next on next-page", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} =
      Cympho.Issues.create_issue(%{title: "Pagination probe", company_id: company.id})

    seed_markers(company, issue, 51)

    {:ok, view, html} = live(conn, "/activity")

    # Newest (page 1) is shown, oldest (page 2) is not, and the sentinel renders.
    assert html =~ "Marker 051"
    refute html =~ "Marker 001"
    assert html =~ "activity-sentinel"
    assert html =~ ~s(phx-hook="InfiniteScroll")

    # Loading the next page appends the oldest marker.
    view |> element("#activity-sentinel") |> render_hook("next-page")
    assert render(view) =~ "Marker 001"
  end

  test "changing a filter resets the stream to the first page", %{
    conn: conn,
    current_company: company
  } do
    {:ok, issue} = Cympho.Issues.create_issue(%{title: "Filter probe", company_id: company.id})
    seed_markers(company, issue, 51)

    {:ok, view, _html} = live(conn, "/activity")
    view |> element("#activity-sentinel") |> render_hook("next-page")
    assert render(view) =~ "Marker 001"

    # Filtering to a non-matching actor empties the stream (reset, not append).
    html = render_change(view, "filter", %{"filter_action" => "", "filter_actor_type" => "user"})
    refute html =~ "Marker 051"
    assert html =~ "No activity found."
  end
end
