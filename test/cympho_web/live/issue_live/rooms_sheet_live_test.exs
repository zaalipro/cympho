defmodule CymphoWeb.IssueLive.RoomsSheetLiveTest do
  @moduledoc """
  The task sheet `/issues/:id` end to end (Rooms spec 04, package A12), through
  the full LiveView on the Northwind dataset and ad hoc tasks: every state of
  §A.4.5 (the plate's lead, the decision card, the page's primary count and the
  composer hint, plus the inspector differences), the owner's flows on the card,
  the inspector and the "…" menu, the three roles, the legacy `?gate=` links and
  the Simple/Advanced markers, and the LiveView tests the amendments R-A56–R-A73
  name. LiveViewTest only: no browser, no sleeps.

  Not async: some states switch agent runs on for the app.
  """
  use CymphoWeb.LiveCase, async: false

  import Mock

  alias Cympho.{Companies, Documents, IssueThreadInteractions, Issues, Projects}
  alias Cympho.{R3Fixtures, Repo, Users}
  alias Cympho.Comments
  alias Cympho.Comments.Comment
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.Issues.{Issue, IssueThreadInteraction, StateMachine}
  alias Cympho.Wakes.AgentWake
  alias Cympho.WorkProducts.IssueWorkProduct
  alias CymphoWeb.Components.Rooms
  alias CymphoWeb.IssueLive.Sheet.Inspector
  alias CymphoWeb.IssueLive.Show.Helpers

  setup do
    nw = R3Fixtures.northwind!()
    %{nw: nw, conn: session_conn(nw.user, nw.company)}
  end

  ## ── Every state (§A.4.5) ─────────────────────────────────────────

  describe "every state (§A.4.5)" do
    test "S-1 Later: the owner hasn't started, it's in Later", %{conn: conn, nw: nw} do
      issue = task!(nw, %{status: :backlog, assignee_id: nw.agents["Ravi"].id})
      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi hasn't started", nil, saved(issue))
      assert rest(doc) == "it's in Later"
      assert text(doc, "#pv-status") == "Later"
      assert attr(doc, "#pv-status .pv-v use", "href") == ["#g-idle"]
    end

    test "S-2 To do, no run: hasn't started while runs are off; no Wake row", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-5"]) |> doc()

      assert_state(doc, "Ada hasn't started", nil, "Shared on NW-5 · saved as a note")
      assert rest(doc) == "agent runs are off"
      assert "Agent runs are off here" in texts(doc, "#why-t li.ui-simple-only")
      assert "Agent runs off on this server" in texts(doc, "#why-t li.ui-advanced-only")
      assert Floki.find(doc, "#pr-wake") == []
      # Honesty (R-A17): nothing breathes when nothing runs.
      assert attr(doc, "#plate > .tav", "data-live") == []
    end

    test "S-3 Wake queued: the waiting message, then the Wake row while it runs", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      comment!(issue, {:user, nw.user}, "Please also export the tax column.")
      wake = wake!(issue, ravi, "issue_commented")

      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi hasn't started", nil, waiting(issue))
      assert [waiting_line | _] = texts(doc, "#why-t li.ui-simple-only")
      assert waiting_line =~ "Your message is waiting since "
      assert words(doc, "#pr-wake.ui-advanced-only dd") =~ ~r/^Queued since \w+ \d\d:\d\d$/

      wake |> Ecto.Changeset.change(status: "running") |> Repo.update!()

      assert conn |> open(issue) |> doc() |> text("#pr-wake dd") == "Running"
    end

    test "S-4 Live run: the reviewer is working, the ring breathes, the status stays", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-9"]) |> doc()
      live_run = nw.runs[14]

      assert_state(
        doc,
        "Theo is reviewing Jun's work",
        nil,
        "Shared on NW-9 · waiting while runs are off"
      )

      assert rest(doc) =~ ~r/^\d+ min$/
      assert attr(doc, "#plate > .tav", "data-live") != []
      assert text(doc, "#pv-status") == "In review"
      assert [_] = Floki.find(doc, ".ui-advanced-only p#issue-run-progress")
      assert text(doc, "#run-#{live_run.id} .rdu") == "working"
      assert text(doc, "#run-#{live_run.id} .rc") == ""
    end

    test "S-5 Run queued: starts soon, and the run row waits to start", %{conn: conn, nw: nw} do
      runs_on!()
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :todo, assignee_id: ravi.id})
      queued = run!(nw, issue, ravi, "queued")

      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi starts soon", nil, saved(issue))
      assert rest(doc) == "queued #{Calendar.strftime(queued.inserted_at, "%H:%M")}"
      assert text(doc, "#run-#{queued.id} .rdu") == "waiting to start"
      assert text(doc, "#run-#{queued.id} .rc") == ""

      # While it is in progress with runs on, a task update asks Ravi to read it (hint 4).
      working = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      run!(nw, working, ravi, "pending")
      doc = conn |> open(working) |> doc()

      assert_state(
        doc,
        "Ravi starts soon",
        nil,
        "Shared on #{working.identifier} · asks Ravi to read it"
      )
    end

    test "S-6 Question: the asker waits for you; the answer card holds the primary", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-6"]) |> doc()

      assert_state(
        doc,
        "Ravi is waiting for you",
        "ns-answer",
        "Shared on NW-6 · saved as a note"
      )

      assert rest(doc) =~ ~r/^run \d+ ended \d\d:\d\d$/
      assert [pw] = Floki.find(doc, "form#ns-answer .pw")
      assert Floki.attribute(pw, "type") == ["submit"]
      assert text(doc, "#ns-answer .pw .lb-send") == "Send answer"
      assert attr(doc, "form#ns-answer", "data-iid") == [nw.questions["Q1"].id]
    end

    test "S-7 Plan approval: the plan well, Approve plan, Begin with Plan first", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id, work_mode: :planning})
      %{confirm: confirm} = plan!(issue, ravi)

      view = open(conn, issue)
      doc = doc(view)

      assert_state(doc, "Ravi is waiting for you", "ns-confirm", waiting(issue))
      assert text(doc, "#ns-confirm .dc-doc") =~ "Ship the CSV export first."
      assert primary_text(doc) == "Approve plan"
      assert text(doc, "#pv-work_mode") == "Plan first"
      assert [_] = Floki.find(doc, "#ns-confirm #dc-decline-c[hidden]")

      view |> element("#ns-confirm .pw") |> render_click()

      assert IssueThreadInteractions.get_interaction!(confirm.id).status == :accepted
      assert card_ids(doc(view)) == []
    end

    test "S-8 Ask me first: the question card, Begin with Ask me first", %{conn: conn, nw: nw} do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id, work_mode: :ask})
      ask!(issue, ravi, [{"Which export format first?", ["CSV", "Excel"]}])

      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi is waiting for you", "ns-answer", waiting(issue))
      assert text(doc, "#pv-work_mode") == "Ask me first"
    end

    test "S-9 Review with blockers: the review card, its first fix, To close", %{
      conn: conn,
      nw: nw
    } do
      # NW-4 misses only what Ravi can fix, so Request changes is the primary.
      doc = conn |> open(nw.issues["NW-4"]) |> doc()

      assert_state(doc, "Ravi finished", "dc-r", "Shared on NW-4 · waiting while runs are off")
      assert text(doc, "#dc-r-h") == "3 fixes before closing"
      assert primary_text(doc) == "Request changes"
      assert attr(doc, "#dc-r .pd.acc", "disabled") != []
      assert text(doc, "#dc-r .pd.acc .left") == "3 left"
      assert text(doc, "#pv-close") == "3 left"
      to_close = text(doc, "#tc-l")
      for phrase <- texts(doc, "#dc-r li.fxr .fx-t"), do: assert(to_close =~ phrase)

      # An owner fix in both modes comes first when there is one.
      doc = conn |> open(review!(nw, description: nil)) |> doc()
      assert primary_text(doc) == "Add context"
      assert [_] = Floki.find(doc, "#dc-r li.fxr[data-k='owner_request'] .pw")

      # In review without a review item: no card, the idle plate (P15).
      ravi = nw.agents["Ravi"]
      plain = task!(nw, %{status: :in_review, assignee_id: ravi.id})
      run!(nw, plain, ravi, "completed")
      doc = conn |> open(plain) |> doc()
      assert_state(doc, "Ravi is idle", nil, waiting(plain))
      assert rest(doc) =~ "last run ended "
    end

    test "S-10 CEO sign-off: Ada sent an update; Accept and close", %{conn: conn, nw: nw} do
      issue = signoff!(nw)
      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ada sent an update", "dc-signoff", saved(issue))
      assert primary_text(doc) == "Accept and close"
      assert text(doc, "#dc-signoff .rvh") == "Accept and close #{issue.identifier}?"
      assert text(doc, "#dc-revise-c") =~ "Send back to Ada?"
    end

    test "S-11 Failed run: the retry card, the error on the plate and the run row", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :blocked, assignee_id: ravi.id})
      failed = run!(nw, issue, ravi, "failed", %{error_reason: "Test database not reachable"})
      error = Cympho.Adapters.Error.from_run(failed)

      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi's run failed", "ns-retry", saved(issue))
      assert primary_text(doc) == "Assign and retry"
      assert "1 run failed" in texts(doc, "#why-t li")
      assert error.title in texts(doc, "#why-t li")
      expansion = text(doc, "#run-#{failed.id} .rd")
      assert expansion =~ error.title
      assert expansion =~ error.message

      # A failed run on a task that is not blocked gets no card (unchanged).
      working = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      run!(nw, working, ravi, "failed", %{error_reason: "Test database not reachable"})
      doc = conn |> open(working) |> doc()
      assert card_ids(doc) == []
      assert primaries(doc) == []
    end

    # Every blocked task of the company is a human-action owner item
    # (`Issues.human_action_query/3`), so §A.4.1 rule 7 gives it the retry card
    # and S-12's "no item" (plate P9, no card) occurs only when the task falls
    # past `OwnerAttention.list_items/3`'s 200-item cap (TaskState reads the
    # company's items, not this task's); Sheet's unit test covers P9. What the
    # page shows instead: the retry card, Status Blocked, and what it waits on
    # in Why?.
    test "S-12 Blocked: Status Blocked, what it waits on, the retry card", %{
      conn: conn,
      nw: nw
    } do
      blocker = task!(nw, %{status: :in_progress, title: "Migrate the invoices table"})
      issue = task!(nw, %{status: :blocked, assignee_id: nw.agents["Ravi"].id})
      {:ok, _} = Issues.add_blocker(issue, blocker)

      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi is stuck", "ns-retry", saved(issue))
      assert text(doc, "#pv-status") == "Blocked"
      assert attr(doc, "#pv-status .pv-v use", "href") == ["#g-stop"]

      assert "Waiting on #{blocker.identifier} · Migrate the invoices table" in texts(
               doc,
               "#why-t li"
             )
    end

    test "S-13 Working: idle after a run (P15), working while one runs (P3)", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      run!(nw, issue, ravi, "completed")

      doc = conn |> open(issue) |> doc()
      assert_state(doc, "Ravi is idle", nil, waiting(issue))
      assert rest(doc) =~ ~r/^last run ended \w+ \d\d:\d\d$/

      run!(nw, issue, ravi, "running")
      doc = conn |> open(issue) |> doc()
      assert_state(doc, "Ravi is working", nil, waiting(issue))
      assert attr(doc, "#plate > .tav", "data-live") != []
    end

    test "S-14 Done: the day it closed, Cost in total, no To close or Wake", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-1"]) |> doc()

      assert_state(doc, "Done", nil, "Shared on NW-1 · saved as a note")
      assert rest(doc) =~ ~r/^\w{3} \d{1,2} \w{3}$/
      assert text(doc, "#pr-cost dd") =~ ~r/ in total$/
      assert Floki.find(doc, "#pr-close") == []
      assert Floki.find(doc, "#pr-wake") == []
      assert Floki.find(doc, "#start-w") == []
    end

    test "S-15 Cancelled: the cancel card with Reopen", %{conn: conn, nw: nw} do
      doc = conn |> open(nw.issues["NW-11"]) |> doc()

      assert_state(doc, "Cancelled", "dc-cancel", "Shared on NW-11 · saved as a note")
      assert primary_text(doc) == "Reopen"
      assert text(doc, "#dc-cancel .note") =~ "Not before the first 10 customers"
    end

    test "S-16 Task paused: the pause tile, the question still answerable, Resume", %{
      conn: conn,
      nw: nw
    } do
      {:ok, _} = Issues.pause_issue_runtime(nw.issues["NW-6"], reason: "Hold payments work")
      view = open(conn, nw.issues["NW-6"])
      doc = doc(view)

      assert_state(doc, "Paused", "ns-answer", "Shared on NW-6 · saved as a note")
      assert rest(doc) == "no new runs"
      assert [_] = Floki.find(doc, "#plate > .tav use[href='#i-pause']")
      assert [_] = Floki.find(doc, "#tm-resume")
      assert Floki.find(doc, "#tm-pause") == []

      view
      |> form("#ns-answer", %{"answers" => %{"0" => %{"response" => "Email the customer first"}}})
      |> render_submit()

      assert IssueThreadInteractions.get_interaction!(nw.questions["Q1"].id).status == :responded
    end

    test "S-17 Agent paused by the breaker: Mira is paused; her tile is disabled", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-10"]) |> doc()

      assert_state(doc, "Mira is paused", "ns-retry", "Shared on NW-10 · nobody is assigned")
      assert attr(doc, "#retry-#{nw.agents["Mira"].id}", "disabled") != []
      assert attr(doc, "#retry-#{nw.agents["Ravi"].id}", "disabled") == []
      assert primary_text(doc) == "Assign and retry"
    end

    test "S-18 Unassigned: nobody owns it, Choose owner, no Private chat", %{
      conn: conn,
      nw: nw
    } do
      issue = task!(nw, %{status: :todo})
      doc = conn |> open(issue) |> doc()

      assert_state(
        doc,
        "Nobody owns this task",
        nil,
        "Shared on #{issue.identifier} · nobody is assigned"
      )

      assert text(doc, "#plate button[aria-controls='pop-owner']") == "Choose owner"
      assert text(doc, "#pv-owner") == "Nobody"
      assert Floki.find(doc, "#ow-chat") == []
      assert Floki.find(doc, "[data-room-shortcut]") == []
    end

    test "S-19 Viewer: content only, static rows, the read menu, View only", %{nw: nw} do
      viewer = role_conn(nw, "viewer")
      doc = viewer |> open(nw.issues["NW-6"]) |> doc()

      assert lead(doc) == "Ravi is waiting for you"
      assert card_ids(doc) == ["ns-answer"]
      assert Floki.find(doc, "form#ns-answer") == []
      assert primaries(doc) == []
      assert text(doc, "#ns-answer .ro-line") == "Only members can decide"
      assert text(doc, "#ns-answer") =~ "When a customer's card payment fails"

      for row <- ~w(status owner priority work_mode),
          do: assert([_] = Floki.find(doc, "span#pv-#{row}.pv.ro"))

      assert Floki.find(doc, "#insp .pop") == []
      assert attr(doc, "#task-menu .po", "id") == ["tm-copy-link", "tm-files", "tm-steps"]
      assert Floki.find(doc, "#task-composer") == []
      assert text(doc, "#thread .ro-line") == "View only"
    end

    test "S-20 Company paused: the plate says company work is paused", %{conn: conn, nw: nw} do
      runs_on!()
      nw.company |> Ecto.Changeset.change(status: "paused") |> Repo.update!()

      doc = conn |> open(nw.issues["NW-5"]) |> doc()

      assert_state(doc, "Ada hasn't started", nil, "Shared on NW-5 · saved as a note")
      assert rest(doc) == "company work is paused"
      assert "Work is paused for the company" in texts(doc, "#why-t li.ui-simple-only")
      assert "Company runtime paused" in texts(doc, "#why-t li.ui-advanced-only")
    end

    test "S-21 Review mode (runs off): runs are off; Copy run command in the menu", %{
      conn: conn,
      nw: nw
    } do
      issue = task!(nw, %{status: :in_review, assignee_id: nw.agents["Ravi"].id})
      doc = conn |> open(issue) |> doc()

      assert_state(doc, "Ravi hasn't started", nil, waiting(issue))
      assert rest(doc) == "agent runs are off"
      assert [command] = attr(doc, "#tm-copy-command", "data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{issue.id}"
      assert command =~ "CYMPHO_ORCHESTRATOR_ENABLED=1"
    end

    test "S-22 Dispatch pinned: Pinned to run next, Clear run next, the child's Clear", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      parent = task!(nw, %{status: :todo, assignee_id: ravi.id})
      child = task!(nw, %{status: :todo, parent_id: parent.id, title: "Add the CSV header row"})
      {:ok, _} = Issues.prioritize_for_dispatch(parent)
      {:ok, _} = Issues.prioritize_for_dispatch(child)

      view = open(conn, parent)
      doc = doc(view)

      assert_state(doc, "Ravi hasn't started", nil, saved(parent))
      assert "Pinned to run next" in texts(doc, "#why-t li.ui-advanced-only")
      assert text(doc, "#pr-next.ui-advanced-only dd") == "Pinned"
      assert [_] = Floki.find(doc, "#tm-clear-run-next")
      assert Floki.find(doc, "#tm-run-next") == []
      assert text(doc, "#subtasks li[data-depth='0'] .tg.ui-advanced-only") == "Focus queued"

      view
      |> element("#subtasks button[phx-value-issue-id='#{child.id}']", "Clear")
      |> render_click()

      refute Issues.dispatch_pinned?(Issues.get_issue!(child.id))
      assert Floki.find(doc(view), "#subtasks .tg") == []
    end

    test "S-23 Swarm: the Advanced swarm monitor, only for swarm tasks", %{conn: conn, nw: nw} do
      # The context builds the swarm (workers and the CTO review) like the app does.
      {:ok, swarm} =
        Issues.create_issue(%{
          company_id: nw.company.id,
          title: "Design a launch swarm",
          description: "Goal: compare two launch paths.",
          status: :todo,
          priority: :medium,
          assignee_id: nw.agents["Ada"].id,
          assigned_role: "ceo",
          swarm: %{
            enabled: true,
            agent_count: 2,
            mix: [%{adapter: :claude_code, model: "sonnet"}]
          }
        })

      doc = conn |> open(swarm) |> doc()

      # §A.4.5 gives a swarm no plate or card of its own. Launching blocks the
      # parent on its CTO review (`Issues.Swarm.block_for_swarm/2`), so it
      # reads as any blocked task with an owner item: stuck, the retry card.
      assert_state(doc, "Ada is stuck", "ns-retry", saved(swarm))

      assert [_] =
               Floki.find(
                 doc,
                 "details#swarm.adv-x.ui-advanced-only [data-testid='issue-swarm-panel']"
               )

      assert conn |> open(nw.issues["NW-5"]) |> doc() |> Floki.find("#swarm") == []
    end

    test "S-24 Question and a live run: the plate shows the run, the card the question", %{
      conn: conn,
      nw: nw
    } do
      run!(nw, nw.issues["NW-6"], nw.agents["Ravi"], "running")
      doc = conn |> open(nw.issues["NW-6"]) |> doc()

      assert_state(doc, "Ravi is working", "ns-answer", "Shared on NW-6 · saved as a note")
    end

    test "S-25 Deleted or another company's task: back to Tasks", %{conn: conn} do
      {:ok, other} =
        Companies.create_company(%{name: "Contoso", slug: "contoso-#{unique()}"})

      foreign =
        Repo.insert!(%Issue{
          company_id: other.id,
          issue_number: 1,
          identifier: "CO-1",
          title: "Contoso secret",
          status: :todo,
          priority: :medium
        })

      assert {:error, {:live_redirect, %{to: "/issues"}}} = live(conn, "/issues/#{foreign.id}")

      assert {:error, {:live_redirect, %{to: "/issues"}}} =
               live(conn, "/issues/#{Ecto.UUID.generate()}")
    end
  end

  ## ── Flows ─────────────────────────────────────────────────────────

  describe "flows" do
    test "answering two questions posts one comment and the card goes", %{conn: conn, nw: nw} do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})

      question =
        ask!(issue, ravi, [
          {"Which columns first?", ["Totals", "Line items"]},
          {"Where should the export live?", []}
        ])

      view = open(conn, issue)
      doc = doc(view)
      iid = question.id

      assert [_] = Floki.find(doc, "form#ns-answer[data-iid='#{iid}'] fieldset#q-#{iid}-0")
      assert attr(doc, "#q-#{iid}-1", "hidden") != []
      assert [_] = Floki.find(doc, "#q-#{iid}-1 textarea[name='answers[1][own_response]']")
      assert text(doc, "#q-n") == "1 of 2"

      html =
        view
        |> form("#ns-answer", %{
          "answers" => %{
            "0" => %{"response" => "Totals"},
            "1" => %{"own_response" => "On the invoice list"}
          }
        })
        |> render_submit()

      assert html =~ "Answer sent."
      assert IssueThreadInteractions.get_interaction!(iid).status == :responded
      assert [comment] = Comments.list_comments(issue.id)
      assert comment.body =~ "Which columns first? — Totals"
      assert comment.body =~ "Where should the export live? — On the invoice list"

      doc = doc(view)
      assert card_ids(doc) == []
      assert primaries(doc) == []
      assert text(doc, "#thread li.tm.sys") =~ "Ravi asked: “Which columns first?” · Answered"
    end

    test "review fixes: Add context, Attach result, then Accept & close", %{conn: conn, nw: nw} do
      issue = review!(nw, description: nil, result: nil)
      view = open(conn, issue)
      doc = doc(view)

      assert keys(doc) == ["owner_request", "work_product"]
      assert text(doc, "#dc-r-h") == "2 fixes before closing"
      assert primary_text(doc) == "Add context"
      assert text(doc, "#dc-r .pd.acc .left") == "2 left"

      view |> element("#dc-r li.fxr[data-k='owner_request'] .pw") |> render_click()
      doc = doc(view)
      assert [_] = Floki.find(doc, "form#fx-brief .pw[type='submit']")
      assert length(primaries(doc)) == 1

      view
      |> form("#fx-brief", %{"description" => "Add a CSV export of invoices."})
      |> render_submit()

      doc = doc(view)
      assert keys(doc) == ["work_product"]
      assert text(doc, "#dc-r-h") == "1 fix before closing"
      assert primary_text(doc) == "Attach result"

      view |> element("#dc-r li.fxr[data-k='work_product'] .pw") |> render_click()
      assert [_] = Floki.find(doc(view), "form#fx-result .pw[type='submit']")

      view
      |> form("#fx-result", %{"work_product" => %{"title" => "CSV sample"}})
      |> render_submit()

      doc = doc(view)
      assert keys(doc) == []
      assert text(doc, "#dc-r-h") == "Ready to close"
      assert [accept] = primaries(doc)
      assert squish(Floki.text(accept)) == "Accept & close"
      assert Floki.attribute(accept, "phx-click") == ["approve_review"]
      assert text(doc, "#deliverables") =~ "CSV sample"

      html = view |> element("#dc-r .pw") |> render_click()

      assert html =~ "#{issue.identifier} is marked Done."
      assert Issues.get_issue!(issue.id).status == :done
      doc = doc(view)
      assert lead(doc) == "Done"
      assert card_ids(doc) == []
    end

    test "review fix: Set PR link links the pull request and clears the row", %{
      conn: conn,
      nw: nw
    } do
      project = project!(nw)
      issue = review!(nw, project_id: project.id, result: :code)
      view = open(conn, issue)
      doc = doc(view)

      assert keys(doc) == ["code_reference"]
      assert text(doc, "#dc-r li.fxr[data-k='code_reference'] .fx-t") == "No pull request linked"
      assert primary_text(doc) == "Set PR link"

      view |> element("#dc-r li.fxr[data-k='code_reference'] .pw") |> render_click()
      doc = doc(view)
      assert [_] = Floki.find(doc, "#dc-r li.fxr[data-k='code_reference'] form#fx-pr")
      assert [_] = Floki.find(doc, "#dc-r #issue-github-pr")

      url = project.repo_url <> "/pull/7"
      view |> form("#fx-pr", %{"url" => url}) |> render_submit()

      assert Issues.get_issue!(issue.id).github_pr_url == url
      doc = doc(view)
      assert keys(doc) == []
      assert text(doc, "#dc-r-h") == "Ready to close"
      assert primary_text(doc) == "Accept & close"
    end

    test "Request changes needs a reason, then sends the task back to To do", %{
      conn: conn,
      nw: nw
    } do
      issue = nw.issues["NW-4"]
      view = open(conn, issue)

      view |> element("#dc-r .dc-f button", "Request changes") |> render_click()
      doc = doc(view)
      assert [_] = Floki.find(doc, "form#ns-changes textarea[name='review[reason]']")
      assert primary_text(doc) == "Send back"

      html = view |> form("#ns-changes", %{"review" => %{"reason" => " "}}) |> render_submit()

      assert text(Floki.parse_fragment!(html), "#ns-changes .ink-err") ==
               "Enter a reason for requesting changes."

      assert Issues.get_issue!(issue.id).status == :in_review

      html =
        view
        |> form("#ns-changes", %{"review" => %{"reason" => "Add the tax line to the PDF."}})
        |> render_submit()

      assert html =~ "NW-4 went back to To do with your note."
      assert Issues.get_issue!(issue.id).status == :todo
      assert card_ids(doc(view)) == []
    end

    test "sign-off: Accept and close closes the task", %{conn: conn, nw: nw} do
      issue = signoff!(nw)
      view = open(conn, issue)

      html = view |> element("#dc-signoff .pw") |> render_click()

      assert html =~ "Owner verification accepted and issue closed."
      assert Issues.get_issue!(issue.id).status == :done
      assert lead(doc(view)) == "Done"
    end

    test "sign-off: Request revision asks first, then sends it back to Ada", %{
      conn: conn,
      nw: nw
    } do
      issue = signoff!(nw)
      view = open(conn, issue)
      doc = doc(view)

      assert text(doc, "#dc-revise-t") == "Request revision"
      assert attr(doc, "#dc-revise-c", "hidden") != []
      assert Floki.find(doc, "[data-confirm]") == []

      html = view |> element("#dc-revise-c .ic-y") |> render_click()

      assert html =~ "Owner revision requested"
      reopened = Issues.get_issue!(issue.id)
      assert reopened.status == :todo
      assert reopened.assignee_id == nw.agents["Ada"].id
      assert Issues.dispatch_pinned?(reopened)
    end

    test "retry: Assign and retry hands NW-10 to the chosen agent", %{conn: conn, nw: nw} do
      issue = nw.issues["NW-10"]
      ravi = nw.agents["Ravi"]
      view = open(conn, issue)

      view |> form("#ns-retry", %{"agent_id" => ravi.id}) |> render_change()
      assert attr(doc(view), "#retry-#{ravi.id}", "checked") != []

      html = view |> form("#ns-retry", %{"agent_id" => ravi.id}) |> render_submit()

      assert html =~ "NW-10 goes to Ravi."
      retried = Issues.get_issue!(issue.id)
      assert retried.assignee_id == ravi.id
      assert retried.status == :todo
      assert Issues.dispatch_pinned?(retried)
      assert Floki.find(doc(view), "#ns-retry") == []
    end

    test "reopen: Reopen moves a cancelled task back to To do", %{conn: conn, nw: nw} do
      issue = nw.issues["NW-11"]
      view = open(conn, issue)

      html = view |> element("#dc-cancel .pw") |> render_click()

      assert_push_event(view, "toast", %{type: "success", message: "Moved to To do."})
      refute html =~ "Status updated to todo"
      assert Issues.get_issue!(issue.id).status == :todo
      doc = doc(view)
      assert card_ids(doc) == []
      assert lead(doc) == "Ada hasn't started"
    end

    test "inspector popovers push status, owner (and Nobody), priority and Begin with", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :todo, assignee_id: ravi.id})
      view = open(conn, issue)
      doc = doc(view)

      moves = Enum.filter(Issue.status_options(), &StateMachine.valid_transition?(:todo, &1))
      words = Enum.map([:todo | moves], &Rooms.stage(&1).word)
      assert texts(doc, "#pop-status .po") == words
      assert attr(doc, "#pop-status", "hidden") != []

      view |> element("#pop-status .po", "In progress") |> render_click()
      assert_push_event(view, "toast", %{type: "success", message: "Moved to In progress."})
      assert Issues.get_issue!(issue.id).status == :in_progress
      assert text(doc(view), "#pv-status") == "In progress"

      view |> element("#pop-priority .po", "High") |> render_click()
      assert_push_event(view, "toast", %{type: "success", message: "Priority saved."})
      assert Issues.get_issue!(issue.id).priority == :high
      assert text(doc(view), "#pv-priority") == "High"

      html = view |> element("#pop-work_mode .po", "Plan first") |> render_click()
      assert_push_event(view, "toast", %{type: "success", message: "Work mode saved."})
      refute html =~ "Work mode updated"
      assert Issues.get_issue!(issue.id).work_mode == :planning

      view |> form("#pop-owner form.pop-s", %{"q" => "pri"}) |> render_change()

      assert doc(view) |> Floki.find("#pop-owner .po") |> Enum.map(&words/1) ==
               ["Priya Idle", "Nobody"]

      view |> element("#pop-owner .po", "Priya") |> render_click()
      assert Issues.get_issue!(issue.id).assignee_id == nw.agents["Priya"].id
      assert text(doc(view), "#pv-owner") == "Priya"

      view |> element("#pop-owner .po", "Nobody") |> render_click()
      assert Issues.get_issue!(issue.id).assignee_id == nil
      doc = doc(view)
      assert lead(doc) == "Nobody owns this task"
      assert text(doc, "#pv-owner") == "Nobody"
    end

    test "menu: Pause and Resume are admin-only; a member is refused", %{conn: conn, nw: nw} do
      # Unassigned, so resuming queues no agent wake.
      issue = task!(nw, %{status: :todo})
      view = open(conn, issue)
      assert [_] = Floki.find(doc(view), "#task-menu #tm-pause")

      html = view |> element("#tm-pause-c .ic-y") |> render_click()

      assert html =~ "Issue paused"
      assert Issues.issue_runtime_paused?(Issues.get_issue!(issue.id))
      doc = doc(view)
      assert lead(doc) == "Paused"
      assert [_] = Floki.find(doc, "#tm-resume")
      assert Floki.find(doc, "#tm-pause") == []

      html = view |> element("#tm-resume") |> render_click()

      assert html =~ "Issue resumed"
      refute Issues.issue_runtime_paused?(Issues.get_issue!(issue.id))
      assert lead(doc(view)) == "Nobody owns this task"

      member = nw |> role_conn("member") |> open(issue)
      doc = doc(member)
      assert [_] = Floki.find(doc, "#tm-copy-link")
      for id <- ~w(tm-pause tm-resume tm-release), do: assert(Floki.find(doc, "##{id}") == [])

      html = render_click(member, "pause_issue_runtime", %{})

      assert html =~ "Your company role does not allow that action."
      refute Issues.issue_runtime_paused?(Issues.get_issue!(issue.id))
    end

    test "viewer: no write control anywhere, and a forged add_comment is refused", %{nw: nw} do
      issue = nw.issues["NW-4"]
      view = nw |> role_conn("viewer") |> open(issue)
      doc = doc(view)

      assert primaries(doc) == []
      assert Floki.find(doc, ".sheet form") == []
      assert Floki.find(doc, "button.ttl-b") == []
      assert Floki.find(doc, "#addc") == []
      assert Floki.find(doc, "#dc-r .fb") == []
      assert Floki.find(doc, "#dc-r .dc-f") == []
      assert Floki.find(doc, "#start-w") == []
      assert Floki.find(doc, "#res-attach") == []
      assert Floki.find(doc, "#insp .pop") == []
      assert Floki.find(doc, "#task-composer") == []
      assert text(doc, "#thread .ro-line") == "View only"
      # The details still read.
      assert text(doc, "#dc-r-h") == "3 fixes before closing"
      assert text(doc, "#deliverables") =~ "Invoice creation and PDF export"

      html = render_submit(view, "add_comment", %{"comment" => %{"body" => "Ship it"}})

      assert html =~ "Your company role does not allow that action."
      refute Enum.any?(Comments.list_comments(issue.id), &(&1.body == "Ship it"))
    end

    test "the m key's target: the owner's Private chat, only for an agent owner", %{
      conn: conn,
      nw: nw
    } do
      issue = nw.issues["NW-6"]
      ravi = nw.agents["Ravi"]
      doc = conn |> open(issue) |> doc()

      assert [target] = Floki.find(doc, "[data-room-shortcut]")
      assert Floki.attribute(target, "id") == ["ow-chat"]
      assert Floki.attribute(target, "href") == ["/agents/#{ravi.id}?task=#{issue.id}"]
      assert Floki.attribute(target, "aria-keyshortcuts") == ["m"]
      assert Floki.attribute(target, "phx-hook") == ["PrivateChatReturn"]
      assert [_] = Floki.find(doc, "#insp #pr-owner #ow-chat")
    end

    test "Simple and Advanced are one DOM; the operator parts are marked Advanced", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(nw.issues["NW-6"]) |> doc()

      assert [_] = Floki.find(doc, ".frame[data-page='task'][data-ui-complex-page]")
      assert [_] = Floki.find(doc, "#task-menu-w.ui-advanced-only #task-menu")
      assert [_] = Floki.find(doc, "#pr-work_mode.ui-advanced-only")
      assert [_] = Floki.find(doc, "#pr-runs.ui-advanced-only ul.rl")
      assert text(doc, "#pr-runs-s.ui-simple-only dd") =~ ~r/^3 runs · \d+ min$/
      # NW-6 is Blocked and runs are off in tests: no Start… pill, but the
      # picker stays for the server to open.
      assert Floki.find(doc, "#start-b") == []
      assert [_] = Floki.find(doc, "#start-w #pop-start")

      for id <- ~w(plate ns-answer thread task-composer insp pr-status pr-owner pr-priority),
          do: assert(Floki.find(doc, ".ui-advanced-only ##{id}") == [])
    end
  end

  ## ── Amendments (R-A56 – R-A73) ───────────────────────────────────

  describe "amendments" do
    test "R-A56 a question pending beside the retry card is listed and answerable", %{
      conn: conn,
      nw: nw
    } do
      issue = nw.issues["NW-10"]

      question =
        ask!(issue, nw.agents["Theo"], [{"Cover refunds in the totals test?", ["Yes", "No"]}])

      view = open(conn, issue)
      doc = doc(view)

      assert card_ids(doc) == ["ns-retry"]
      assert text(doc, "ul.others li.oth-r") =~ "Question · Cover refunds in the totals test?"

      view |> element("ul.others button[phx-value-id='#{question.id}']", "Open") |> render_click()

      doc = doc(view)
      assert card_ids(doc) == ["ns-answer"]
      assert attr(doc, "form#ns-answer", "data-iid") == [question.id]
      assert [_] = Floki.find(doc, "fieldset#q-#{question.id}-0")
      assert text(doc, "ul.others li.oth-r") =~ "Retry · Who should retry NW-10?"
      assert attr(doc, "ul.others button", "phx-value-id") == [""]

      view
      |> form("#ns-answer", %{"answers" => %{"0" => %{"response" => "Yes"}}})
      |> render_submit()

      assert IssueThreadInteractions.get_interaction!(question.id).status == :responded
      doc = doc(view)
      assert card_ids(doc) == ["ns-retry"]
      assert Floki.find(doc, "ul.others") == []
    end

    # The Orchestrator is mocked: the page's part ends at handing it the run.
    test "R-A58 an unassigned task starts with an alternate idle agent", %{conn: conn, nw: nw} do
      runs_on!()
      priya = nw.agents["Priya"]
      issue = task!(nw, %{status: :todo})
      view = open(conn, issue)

      with_mock Cympho.Orchestrator, [:passthrough],
        start_and_run: fn _issue, _agent_id -> {:ok, self()} end do
        html = view |> form("#start-f", %{"agent_id" => priya.id}) |> render_submit()

        assert html =~ "Agent started successfully"
        assert_called(Cympho.Orchestrator.start_and_run(:_, priya.id))
      end

      assert Issues.get_issue!(issue.id).assignee_id == priya.id
      assert attr(doc(view), "#pop-start", "hidden") != []
    end

    test "R-A58 the Start picker offers idle agents, and a paused task only its reason", %{
      conn: conn,
      nw: nw
    } do
      runs_on!()
      issue = task!(nw, %{status: :todo})
      doc = conn |> open(issue) |> doc()

      idle = for name <- ~w(Ada Priya Jun Ravi Sol), do: nw.agents[name].id
      assert Enum.sort(attr(doc, "#start-f input[name='agent_id']", "value")) == Enum.sort(idle)
      # Nobody owns it, so no agent is picked for the owner.
      assert attr(doc, "#start-f input[checked]", "value") == []
      assert attr(doc, "#pop-start", "hidden") != []
      assert [_] = Floki.find(doc, "#tm-start")

      {:ok, _} = Issues.pause_issue_runtime(issue, reason: "Hold")
      doc = conn |> open(issue) |> doc()

      assert text(doc, "#pop-start .pop-err") == "This task is paused. Resume it first."
      assert Floki.find(doc, "#start-f") == []
    end

    test "R-A60 a linked PR that fails quality: Check again re-runs it", %{conn: conn, nw: nw} do
      project = project!(nw)

      issue =
        review!(nw,
          project_id: project.id,
          result: :code,
          github_pr_number: 7,
          monitor_state: %{
            "pr_quality" => %{
              "status" => "attention",
              "status_label" => "Needs fixes",
              "summary" => "The PR misses its issue link.",
              "gaps" => [%{"key" => "issue_link", "label" => "Issue link", "detail" => "Add it."}]
            }
          }
        )

      view = open(conn, issue)
      doc = doc(view)

      assert text(doc, "#dc-r li.fxr[data-k='code_reference'] .fx-t") ==
               "Pull request needs fixes"

      assert text(doc, "#dc-r li.fxr[data-k='code_reference'] .fx-p") =~ "Issue link"
      refute render(view) =~ "No pull request linked"
      assert primary_text(doc) == "Check again"

      view |> element("#dc-r li.fxr[data-k='code_reference'] .pw") |> render_click()

      assert Issues.get_issue!(issue.id).monitor_state["pr_quality"]["status"] == "unchecked"
      assert keys(doc(view)) == []
    end

    test "R-A61 closing the last open child elsewhere clears its row and moves the primary", %{
      conn: conn,
      nw: nw
    } do
      parent = review!(nw)
      child = task!(nw, %{status: :in_progress, parent_id: parent.id, title: "CSV header row"})
      # A parent with delegated work also needs its tagged owner update to close.
      comment!(
        parent,
        {:agent, nw.agents["Ravi"]},
        "[owner_update] What happened: the export shipped. Business status: ready for owner signoff. Evidence inspected: CSV and process run. Verification: process passed. Remaining risk: none. Current state: in review. Next decision: owner closes. Owner decision needed: accept. Restart packet: inspect the CSV."
      )

      view = open(conn, parent)
      doc = doc(view)

      assert keys(doc) == ["child_work"]
      assert text(doc, "#dc-r li.fxr[data-k='child_work'] .fx-t") == "1 sub-task still open"
      assert primary_text(doc) == "Request changes"

      {:ok, _} = Issues.update_issue(child, %{status: :done})

      wait_until(fn -> assert keys(doc(view)) == [] end)
      doc = doc(view)
      assert text(doc, "#dc-r-h") == "Ready to close"
      assert primary_text(doc) == "Accept & close"
    end

    test "R-A64 operator copies: the child's command, the queue, the packet and the brief", %{
      conn: conn,
      nw: nw
    } do
      parent = nw.issues["NW-5"]
      child = task!(nw, %{status: :todo, parent_id: parent.id, title: "Record the demo"})
      grandchild = task!(nw, %{status: :todo, parent_id: child.id, title: "Cut the demo video"})
      {:ok, _} = Issues.prioritize_for_dispatch(child)
      {:ok, _} = Issues.prioritize_for_dispatch(grandchild)

      doc = conn |> open(parent) |> doc()

      assert attr(doc, "#subtasks", "phx-hook") == ["CopyToClipboard"]
      assert [command] = attr(doc, "#subtasks li[data-depth='0'] button.lnk", "data-copy-text")
      assert command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=#{child.id}"
      # A nested pinned child shows the tag only (R-A71).
      assert text(doc, "#subtasks li[data-depth='1'] .tg") == "Focus queued"
      assert Floki.find(doc, "#subtasks li[data-depth='1'] button") == []

      assert attr(doc, "#task-menu-w", "phx-hook") == ["CopyToClipboard"]

      assert attr(doc, "#tm-queue", "href") == [
               "/operations?parent_issue_id=#{parent.id}#delegated-work-queue"
             ]

      assert [packet] = attr(doc, "#tm-copy-packet", "data-copy-text")
      assert packet =~ "CEO launch packet"
      assert packet =~ "NW-5"
      assert [brief] = attr(doc, "#tm-copy-brief", "data-copy-text")
      assert brief =~ "CEO launch brief"
      assert brief =~ "Ship a working demo for stakeholder review"
    end

    test "R-A65 earlier runs fold with their diagnostics; a long history says so", %{
      conn: conn,
      nw: nw
    } do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})

      failed =
        run!(nw, issue, ravi, "failed", %{
          error_reason: "Test database not reachable",
          log_excerpt: "psql: connection refused on port 5432",
          inserted_at: ago(600)
        })

      for m <- 5..1//-1, do: run!(nw, issue, ravi, "completed", %{inserted_at: ago(m * 60)})

      doc = conn |> open(issue) |> doc()

      assert length(Floki.find(doc, "#pr-runs dd > ul.rl > li")) == 5
      assert text(doc, "#runs-more > summary") == "1 earlier run"

      error = Cympho.Adapters.Error.from_run(failed)
      expansion = text(doc, "#runs-more #run-#{failed.id} .rd")
      assert expansion =~ Helpers.adapter_error_category_label(error.category)
      assert expansion =~ error.title
      assert expansion =~ error.message
      if error.hint, do: assert(expansion =~ error.hint)

      assert text(doc, "#runs-more #run-#{failed.id} details.rd-x > summary") ==
               "Adapter details"

      assert text(doc, "#runs-more #run-#{failed.id} details.rd-x pre") =~
               "psql: connection refused on port 5432"

      long = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      for m <- 51..1//-1, do: run!(nw, long, ravi, "completed", %{inserted_at: ago(m * 60)})

      doc = conn |> open(long) |> doc()

      assert text(doc, "#pr-runs dd > p.mono:not(.rp)") == "Showing 50 of 51"
      assert text(doc, "#pr-runs-s dd") == "51 runs"
    end

    test "R-A67 every legacy ?gate= link opens its form or pop in both modes", %{
      conn: conn,
      nw: nw
    } do
      issue = task!(nw, %{status: :in_progress, assignee_id: nw.agents["Ravi"].id})

      for {gate, anchor, target} <- [
            {"work_product", "issue-work-product-form", "form#attach-result"},
            {"code_reference", "issue-github-pr", "form#res-pr"},
            {"verification", "issue-agent-panel", "#pop-start"}
          ] do
        view = open(conn, issue, "?gate=#{gate}")
        url = "/issues/#{issue.id}##{anchor}"
        assert_push_event(view, "issue:replace_url", %{url: ^url})

        doc = doc(view)
        assert [node] = Floki.find(doc, target), gate
        assert Floki.attribute(node, "hidden") == [], gate
        assert Floki.find(doc, ".ui-advanced-only " <> target) == [], gate
        assert Floki.find(doc, "#insp " <> target) == [], gate
        assert [_] = Floki.find(doc, "##{anchor}"), gate
      end

      scope = "task:#{issue.id}"
      templates = Map.new(Helpers.comment_templates(), &{&1.key, &1.body})

      for {gate, key} <- [
            {"delivery_note", "delivery"},
            {"review_comment", "review"},
            {"owner_update", "owner_update"}
          ] do
        view = open(conn, issue, "?gate=#{gate}")
        text = templates[key]
        assert_push_event(view, "composer:fill", %{scope: ^scope, text: ^text})
        url = "/issues/#{issue.id}#issue-comments"
        assert_push_event(view, "issue:replace_url", %{url: ^url})

        doc = doc(view)
        assert [_] = Floki.find(doc, "#issue-comments")
        assert [_] = Floki.find(doc, "form#task-composer")
        assert Floki.find(doc, ".ui-advanced-only #task-composer") == []
      end

      # In review the work_product link opens the review row's form, with the anchor there.
      review = review!(nw, result: nil)
      doc = conn |> open(review, "?gate=work_product") |> doc()
      assert [_] = Floki.find(doc, "#dc-r li.fxr[data-k='work_product'] form#fx-result")
      assert [_] = Floki.find(doc, "#issue-work-product-form")
      assert [_] = Floki.find(doc, "#dc-r #issue-work-product-form")
      assert Floki.find(doc, "form#attach-result") == []
    end

    test "R-A68 Choose owner opens the narrow sheet and the owner pop; scrim and Escape close", %{
      conn: conn,
      nw: nw
    } do
      doc = conn |> open(task!(nw, %{status: :todo})) |> doc()

      [choose] = attr(doc, "#plate button[aria-controls='pop-owner']", "phx-click")
      ops = Jason.decode!(choose)

      assert Enum.any?(
               ops,
               &match?(["add_class", %{"names" => ["is-sheet"], "to" => "#insp"}], &1)
             )

      assert Enum.any?(
               ops,
               &match?(["remove_attr", %{"attr" => "hidden", "to" => "#pop-owner"}], &1)
             )

      assert decoded(attr(doc, "#sh-scrim", "phx-click")) == ops(Inspector.close_sheet())

      assert decoded(attr(doc, "#insp .sh-h button.ib", "phx-click")) ==
               ops(Inspector.close_sheet())

      assert decoded(attr(doc, "#insp", "phx-window-keydown")) == ops(Inspector.escape_sheet())
      assert attr(doc, "#insp", "phx-key") == ["Escape"]
      assert attr(doc, "#insp", "phx-click-away") == []

      prow = decoded(attr(doc, "#prow", "phx-click"))
      assert Enum.any?(prow, &match?(["add_class", %{"to" => "#insp"}], &1))
    end

    # #pop-owner is a dialog (search field plus options; inspector.ex:104); a
    # trigger's aria-haspopup must name its popup's role, as #pv-owner does.
    test "R-A68 Choose owner announces the owner pop's role", %{conn: conn, nw: nw} do
      doc = conn |> open(task!(nw, %{status: :todo})) |> doc()

      assert attr(doc, "#pop-owner", "role") == ["dialog"]
      assert attr(doc, "#pv-owner", "aria-haspopup") == ["dialog"]
      assert attr(doc, "#plate button[aria-controls='pop-owner']", "aria-haspopup") == ["dialog"]
    end

    test "R-A71 a viewer's deep links open nothing, and every detail still reads", %{nw: nw} do
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      result!(issue, ravi, "document", "Export notes")
      child = task!(nw, %{status: :todo, parent_id: issue.id, title: "CSV header row"})
      {:ok, _} = Issues.prioritize_for_dispatch(child)
      viewer = role_conn(nw, "viewer")

      for query <-
            ~w(?edit=description ?repair=owner_brief ?gate=work_product ?gate=code_reference ?gate=verification) do
        doc = viewer |> open(issue, query) |> doc()

        assert Floki.find(doc, ".sheet form") == [], query
        assert Floki.find(doc, ".sheet textarea") == [], query
        assert Floki.find(doc, "#pop-start") == [], query
        assert Floki.find(doc, "#subtasks button") == [], query
        assert text(doc, "#subtasks li .tg") == "Focus queued", query
        assert text(doc, "#brief .brf-t") == "Add a CSV export of invoices.", query
        assert text(doc, "#deliverables") =~ "Export notes", query
        assert text(doc, "#subtasks") =~ "CSV header row", query
      end

      # Other pending requests read as text: "Open" changes the card, so members only.
      ask!(nw.issues["NW-10"], nw.agents["Theo"], [{"Cover refunds?", ["Yes", "No"]}])
      doc = viewer |> open(nw.issues["NW-10"]) |> doc()

      assert text(doc, "ul.others li.oth-r") =~ "Question · Cover refunds?"
      assert Floki.find(doc, "ul.others button") == []
    end

    test "R-A72 one primary with a card, none for no card, the viewer or a stale plan", %{
      conn: conn,
      nw: nw
    } do
      assert conn |> open(nw.issues["NW-5"]) |> doc() |> primaries() == []
      assert nw |> role_conn("viewer") |> open(nw.issues["NW-6"]) |> doc() |> primaries() == []

      # A plan edited after the ask: Decline stays, nothing to approve, the server refuses.
      ravi = nw.agents["Ravi"]
      issue = task!(nw, %{status: :in_progress, assignee_id: ravi.id})
      %{document: document, confirm: confirm} = plan!(issue, ravi)
      {:ok, _} = Documents.update_document(document, %{body: "# Plan\n\nVersion two"})

      view = open(conn, issue)
      doc = doc(view)
      assert card_ids(doc) == ["ns-confirm"]
      assert primaries(doc) == []
      assert text(doc, "#ns-confirm p.stale") =~ "This plan changed after Ravi asked."
      assert [_] = Floki.find(doc, "#dc-decline")

      html =
        render_click(view, "resolve_interaction", %{"id" => confirm.id, "status" => "accepted"})

      assert html =~ "This plan changed after the confirmation was requested."
      assert IssueThreadInteractions.get_interaction!(confirm.id).status == :pending
    end

    test "R-A72 a retry with every option paused offers Open Team as the primary", %{
      conn: conn,
      nw: nw
    } do
      for name <- ~w(Ravi Theo), do: pause_agent!(nw.agents[name])

      doc = conn |> open(nw.issues["NW-10"]) |> doc()

      assert card_ids(doc) == ["ns-retry"]
      assert [team] = primaries(doc)
      assert squish(Floki.text(team)) == "Open Team"
      assert Floki.attribute(team, "href") == ["/agents"]
      assert Floki.find(doc, "#ns-retry button[type='submit']") == []

      assert doc |> Floki.find("#ns-retry input[name='agent_id']") |> length() > 0

      assert Enum.all?(
               Floki.find(doc, "#ns-retry input[name='agent_id']"),
               &(Floki.attribute(&1, "disabled") != [])
             )
    end

    test "R-A73 a live dependency is the only close row until it finishes", %{
      conn: conn,
      nw: nw
    } do
      blocker = task!(nw, %{status: :in_progress, title: "Migrate the invoices table"})
      issue = review!(nw, description: nil)
      {:ok, _} = Issues.add_blocker(issue, blocker)

      view = open(conn, issue)
      doc = doc(view)
      assert keys(doc) == ["blocked_by_active_issues"]
      assert texts(doc, "#dc-r li.fxr .fx-t") == ["Blocking tasks still open"]

      {:ok, _} = Issues.update_issue(blocker, %{status: :done})

      wait_until(fn -> assert keys(doc(view)) == ["owner_request"] end)
      assert texts(doc(view), "#dc-r li.fxr .fx-t") == ["Brief is empty"]
    end
  end

  ## ── Reading the page ─────────────────────────────────────────────

  defp open(conn, issue, query \\ "") do
    {:ok, view, _html} = live(conn, "/issues/#{issue.id}#{query}")
    view
  end

  defp doc(view), do: view |> render() |> Floki.parse_fragment!()
  defp text(node, selector), do: node |> Floki.find(selector) |> Floki.text() |> squish()

  defp texts(node, selector),
    do: node |> Floki.find(selector) |> Enum.map(&squish(Floki.text(&1)))

  defp attr(node, selector, name), do: node |> Floki.find(selector) |> Floki.attribute(name)
  defp squish(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  # Text with a space between its text nodes (a whitespace-only node between
  # two tags does not survive parsing).
  defp words(node, selector), do: node |> Floki.find(selector) |> words()
  defp words(nodes), do: nodes |> Floki.text(sep: " ") |> squish()

  defp lead(doc), do: text(doc, "#plate .pt b")
  defp rest(doc), do: text(doc, "#plate .pt .p2")
  defp primaries(doc), do: Floki.find(doc, ".pw")
  defp hint(doc), do: text(doc, "#task-composer .cmp-h > span")
  defp card_ids(doc), do: doc |> Floki.find(".dc") |> Enum.flat_map(&Floki.attribute(&1, "id"))
  defp keys(doc), do: attr(doc, "#dc-r li.fxr", "data-k")

  defp primary_text(doc) do
    assert [pw] = primaries(doc)
    squish(Floki.text(pw))
  end

  # What every §A.4.5 row pins: the plate's lead, the decision card, one
  # primary with a card and none without, and the composer hint.
  defp assert_state(doc, lead, card, hint) do
    assert lead(doc) == lead
    assert card_ids(doc) == List.wrap(card)
    assert length(primaries(doc)) == if(card, do: 1, else: 0)
    assert length(Floki.find(doc, ".ink .pw")) == length(primaries(doc))
    assert hint(doc) == hint
  end

  defp saved(issue), do: "Shared on #{issue.identifier} · saved as a note"
  defp waiting(issue), do: "Shared on #{issue.identifier} · waiting while runs are off"

  defp decoded([json]), do: Jason.decode!(json)
  defp ops(%Phoenix.LiveView.JS{ops: ops}), do: ops |> Jason.encode!() |> Jason.decode!()

  ## ── Sessions and fixtures ────────────────────────────────────────

  defp session_conn(user, company) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("user_id", user.id)
    |> Plug.Conn.put_session("company_id", company.id)
  end

  # A second person in Northwind with `role` (member or viewer).
  defp role_conn(nw, role) do
    {:ok, user} =
      Users.create_user(%{email: "#{role}-#{unique()}@northwind.example", name: "Sam Lee"})

    {:ok, _} =
      Companies.create_membership(%{user_id: user.id, company_id: nw.company.id, role: role})

    session_conn(user, nw.company)
  end

  defp runs_on! do
    original = Application.get_env(:cympho, :orchestrator, [])
    Application.put_env(:cympho, :orchestrator, Keyword.put(original, :enabled, true))
    on_exit(fn -> Application.put_env(:cympho, :orchestrator, original) end)
  end

  defp unique, do: System.unique_integer([:positive])

  defp ago(minutes),
    do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-minutes * 60)

  # Ad hoc rows go in with `Repo.insert!` like the dataset: no wakes, broadcasts
  # or automatic assignment before the page mounts.
  defp task!(nw, attrs) do
    n = 1000 + unique()
    owner = Enum.find_value(nw.agents, fn {_name, a} -> a.id == attrs[:assignee_id] && a end)

    Repo.insert!(
      struct!(
        %Issue{
          company_id: nw.company.id,
          project_id: nw.project.id,
          issue_number: n,
          identifier: "NW-#{n}",
          title: "Export invoices as CSV",
          description: "Add a CSV export of invoices.",
          status: :todo,
          priority: :medium,
          assigned_role: owner && to_string(owner.role)
        },
        attrs
      )
    )
  end

  defp run!(nw, issue, agent, status, attrs \\ %{}) do
    started = if status in ~w(pending queued), do: nil, else: ago(10)
    ended = if status in ~w(pending queued running), do: nil, else: ago(1)

    Repo.insert!(
      struct!(
        %Run{
          company_id: nw.company.id,
          issue_id: issue.id,
          agent_id: agent.id,
          status: status,
          adapter: to_string(agent.adapter),
          invocation_source: "heartbeat",
          started_at: started,
          completed_at: ended,
          cost_usd: Decimal.new("0.50")
        },
        attrs
      )
    )
  end

  defp comment!(issue, author, body) do
    {type, id} =
      case author do
        {:user, user} -> {"user", user.id}
        {:agent, agent} -> {"agent", agent.id}
      end

    Repo.insert!(%Comment{issue_id: issue.id, author_type: type, author_id: id, body: body})
  end

  defp result!(issue, agent, kind, title) do
    Repo.insert!(%IssueWorkProduct{
      issue_id: issue.id,
      created_by_agent_id: agent.id,
      kind: kind,
      title: title,
      description: "Exported invoices"
    })
  end

  defp wake!(issue, agent, reason) do
    Repo.insert!(%AgentWake{
      agent_id: agent.id,
      issue_id: issue.id,
      reason: reason,
      status: "pending",
      triggered_by_type: "system",
      triggered_by_id: issue.id
    })
  end

  defp ask!(issue, agent, questions) do
    Repo.insert!(%IssueThreadInteraction{
      issue_id: issue.id,
      created_by_agent_id: agent.id,
      kind: :ask_user_questions,
      status: :pending,
      payload: %{
        "questions" =>
          for({q, options} <- questions, do: %{"question" => q, "options" => options})
      }
    })
  end

  # A plan document and a confirmation pinned to its current revision.
  defp plan!(issue, agent) do
    {:ok, document} =
      Documents.create_document(%{
        issue_id: issue.id,
        key: "plan",
        title: "Plan",
        format: "markdown",
        body: "# Plan\n\nShip the CSV export first."
      })

    {:ok, confirm} =
      IssueThreadInteractions.create_interaction(%{
        issue_id: issue.id,
        kind: :request_confirmation,
        created_by_agent_id: agent.id,
        payload: %{"message" => "Approve this plan?", "target_document_id" => document.id}
      })

    %{document: document, confirm: confirm}
  end

  # An in-review task of Ravi's waiting on the owner (a final-review wake) with
  # the evidence closing needs: a tagged delivery and review note, a finished
  # run and a result. `description: nil` and `result: nil` leave those out;
  # `result: :code` attaches a code change without a link instead. Other keys
  # go on the task.
  defp review!(nw, opts \\ []) do
    ravi = nw.agents["Ravi"]
    {result, opts} = Keyword.pop(opts, :result, :document)

    issue =
      task!(nw, Map.merge(%{status: :in_review, assignee_id: ravi.id}, Map.new(opts)))

    for body <- [
          "[delivery] What happened: completed work. Files changed: export. Evidence produced: CSV and process run. Verification: process passed. Risks: none. Current state: ready. Next decision: review. Restart packet: inspect the CSV.",
          "[review] Verdict: accepted. What happened: inspected work. Evidence inspected: CSV and process run. Verification: process passed. Gaps: none. Follow-up issues: none. Next decision: close. Restart packet: inspect accepted evidence."
        ],
        do: comment!(issue, {:agent, ravi}, body)

    run!(nw, issue, ravi, "completed", %{adapter: "process"})

    case result do
      :document -> result!(issue, ravi, "document", "CSV sample")
      :code -> result!(issue, ravi, "code_change", "CSV export change")
      nil -> nil
    end

    wake!(issue, ravi, "final_review_required")
    issue
  end

  # Ada's first turn waiting on the owner's verification (the CEO sign-off).
  defp signoff!(nw) do
    ada = nw.agents["Ada"]

    issue =
      task!(nw, %{
        title: "Close owner verification",
        description: "Owner should verify the CEO first turn.",
        status: :blocked,
        priority: :high,
        assignee_id: ada.id
      })

    run!(nw, issue, ada, "completed", %{adapter: "openai_chat"})

    comment!(
      issue,
      {:agent, ada},
      "[owner_update] What happened: CEO produced the first turn. Business status: not shipped. Current state: waiting on owner verification. Next decision: owner accepts and closes. Owner decision needed: verify."
    )

    comment!(
      issue,
      {:agent, ada},
      "[blocked] Cause: Waiting for owner to verify the smoke test output. Current state: blocked on owner verification. Next decision: owner closes after verification."
    )

    issue
  end

  defp project!(nw) do
    letters = unique() |> Integer.digits(26) |> Enum.map_join(&<<?A + &1>>)

    {:ok, project} =
      Projects.create_project(%{
        company_id: nw.company.id,
        name: "CSV export #{letters}",
        prefix: String.slice("X" <> letters, 0, 8),
        repo_url: "https://github.com/northwind-demo/csv-#{String.downcase(letters)}"
      })

    project
  end

  defp pause_agent!(agent),
    do: agent |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
end
