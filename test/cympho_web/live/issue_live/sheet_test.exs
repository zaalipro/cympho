defmodule CymphoWeb.IssueLive.SheetTest do
  # Plain ExUnit with no sandbox checkout: any Repo call in Sheet.view/1 would
  # raise DBConnection.OwnershipError, so every test here also proves R-A31.
  use ExUnit.Case, async: true

  alias Cympho.Agents.Agent
  alias Cympho.Comments.Comment
  alias Cympho.Documents.IssueDocument
  alias Cympho.HeartbeatEngine.Run
  alias Cympho.IssueBriefReadiness
  alias Cympho.Issues.{Issue, IssueThreadInteraction}
  alias Cympho.Wakes.AgentWake
  alias Cympho.WorkProducts.IssueWorkProduct
  alias CymphoWeb.IssueLive.Sheet

  @company "c0000000-0000-0000-0000-000000000001"
  @ceo %Agent{id: "a-ceo", name: "CEO", role: :ceo, status: :idle, max_concurrent_jobs: 1}
  @eng %Agent{
    id: "a-eng",
    name: "Engineer 1",
    role: :engineer,
    status: :idle,
    max_concurrent_jobs: 3
  }
  @user %{id: "u-1", name: "Zaali Kavelashvili"}
  @paused_state %{"issue_runtime" => %{"paused" => true}}
  @pinned_state %{"dispatch" => %{"pinned_at" => "2026-12-16T10:00:00Z"}}
  # All six owner brief signals (IssueBriefReadiness :ready).
  @ready_brief """
  Goal: improve onboarding activation.
  Context: setup drops after project creation.
  Constraints / risks: must not slow first project creation.
  Definition of done: CEO creates a plan or handoff with acceptance criteria.
  CEO first output: handoff if execution is needed.
  Evidence to inspect after the run: scoped child issues and verification notes.
  """

  ## ── Fixtures ───────────────────────────────────────────────────

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)

  defp issue(attrs \\ []) do
    struct!(
      %Issue{
        id: "i-1",
        identifier: "LLM-7",
        title: "Lets find best selling cars of 2020s",
        description: nil,
        company_id: @company,
        status: :in_progress,
        priority: :medium,
        work_mode: :standard,
        assignee_id: "a-ceo",
        created_by_user_id: "u-1",
        monitor_state: %{},
        comments: [],
        blocked_by: [],
        project: nil,
        goal: nil,
        inserted_at: ago(86_400),
        updated_at: ago(3_600)
      },
      attrs
    )
  end

  defp assigns(overrides) do
    Map.merge(
      %{
        issue: issue(),
        runs: [],
        run_history: %{total: 0, shown: 0, limit: 50, truncated?: false},
        run_progress: nil,
        interactions: [],
        work_products: [],
        documents: [],
        child_tree: [],
        child_issues: [],
        child_health_cards: [],
        all_agents: [@ceo, @eng],
        agents: [],
        comment_authors: %{"u-1" => "Zaali Kavelashvili"},
        current_user: @user,
        task_item: nil,
        task_cost: Decimal.new(0),
        task_cost_unpriced?: false,
        previous_assignee_id: nil,
        retry_choice: nil,
        review_changes: nil,
        editing: nil,
        description_draft: nil,
        show_work_product_form: false,
        show_pr_form: false,
        show_agent_panel: false,
        orchestrator_enabled?: true,
        pending_wake: nil,
        assignee_search: "",
        reply_n: 0,
        company_writable: true,
        company_admin: false,
        selected_interaction_id: nil,
        gates: %{actions: [], blockers: [], nudges: []},
        close_blockers: [],
        active_counts: %{},
        company_active?: true,
        preflight: nil,
        child_items: %{},
        facts: %{blocker_packet: nil, ceo_launch_copy: nil, ceo_brief_copy: nil},
        stale_confirm_ids: MapSet.new()
      },
      Map.new(overrides)
    )
  end

  defp view(overrides \\ []), do: overrides |> assigns() |> Sheet.view()

  defp run(id, status, attrs \\ []) do
    struct!(
      %Run{
        id: id,
        status: status,
        agent_id: "a-ceo",
        adapter: "native",
        cost_usd: Decimal.new("0.42"),
        run_metadata: %{},
        input_tokens: 0,
        output_tokens: 0,
        inserted_at: ago(7_200),
        started_at: ago(7_200),
        completed_at: if(status in ~w(running pending queued), do: nil, else: ago(6_000))
      },
      attrs
    )
  end

  defp comment(id, author_type, author_id, body, seconds_ago) do
    %Comment{
      id: id,
      author_type: author_type,
      author_id: author_id,
      body: body,
      inserted_at: ago(seconds_ago)
    }
  end

  defp ask(id, payload, attrs \\ []) do
    struct!(
      %IssueThreadInteraction{
        id: id,
        kind: :ask_user_questions,
        status: :pending,
        payload: payload,
        created_by_agent_id: "a-ceo",
        inserted_at: ago(600)
      },
      attrs
    )
  end

  defp question(id, text, seconds_ago \\ 600),
    do:
      ask(id, %{"questions" => [%{"question" => text, "options" => ["Global", "Europe"]}]},
        inserted_at: ago(seconds_ago)
      )

  defp item(kind, attrs \\ []),
    do: Map.merge(%{kind: kind, agent_id: "a-ceo", inserted_at: ago(900)}, Map.new(attrs))

  defp blocker(key, label, prompt \\ nil), do: %{key: key, label: label, prompt: prompt}

  defp nudge(key, blocker_keys, attrs \\ []) do
    Map.merge(
      %{
        key: key,
        blocker_keys: blocker_keys,
        enabled?: true,
        agent_name: "CEO",
        blocker_label: "x"
      },
      Map.new(attrs)
    )
  end

  # The plain text of one Why? line or a seg list.
  defp text(segs) when is_list(segs) do
    Enum.map_join(segs, fn
      {:link, label, _href} -> label
      {_kind, text} -> text
    end)
  end

  defp why(v, mode), do: for(line <- v.plate.why, line.mode == mode, do: text(line.segs))

  defp short_stamp(at), do: Calendar.strftime(at, "%a %H:%M")
  defp clock(at), do: Calendar.strftime(at, "%H:%M")

  ## ── Which card (§A.4.1, R-A15) ────────────────────────────────

  describe "which card" do
    test "rule 1: a cancelled task offers Reopen" do
      v = view(issue: issue(status: :cancelled, cancelled_at: ago(60)))
      assert v.kind == :cancelled
      assert %{kind: :cancelled, primary: :reopen, heading: nil} = v.card
      assert v.card.eyebrow =~ "Cancelled · "
    end

    test "rule 2: a done task has no card" do
      v = view(issue: issue(status: :done), interactions: [question("q1", "Market?")])
      assert v.kind == nil and v.card == nil and v.others == []
    end

    test "rule 3: a failed run on a blocked task outranks a pending question" do
      v =
        view(
          issue: issue(status: :blocked),
          task_item: item(:failed_run),
          interactions: [question("q1", "Which market?")]
        )

      assert v.kind == :retry
      assert [%{id: "q1", word: "Question", summary: "Which market?"}] = v.others
    end

    test "rule 4: the oldest pending request is the card, by its kind" do
      confirm =
        ask("c1", %{"message" => "Approve the plan?"},
          kind: :request_confirmation,
          inserted_at: ago(900)
        )

      tasks =
        ask("t1", %{"tasks" => [%{"title" => "A", "accepted" => true}, %{"title" => "B"}]},
          kind: :suggest_tasks
        )

      assert view(interactions: [question("q1", "Market?")]).kind == :question
      assert view(interactions: [confirm, question("q1", "Market?")]).kind == :confirm

      v = view(interactions: [tasks])
      assert v.kind == :tasks
      assert v.card.eyebrow == "CEO proposes 2 tasks"
      assert v.card.tasks == [%{title: "A", marked?: true}, %{title: "B", marked?: false}]
      assert v.card.primary == :accept_tasks
    end

    test "rule 5: a review-queue item is the review card" do
      assert view(task_item: item(:review_queue)).kind == :review
    end

    test "rule 6: an owner-verification gate is the sign-off card" do
      gates = %{actions: [%{event: "accept_owner_verification"}], blockers: [], nudges: []}
      v = view(gates: gates)
      assert v.kind == :signoff
      assert %{primary: :accept, eyebrow: "CEO sent you an update"} = v.card
      assert v.card.heading == "Accept and close LLM-7?"
    end

    test "rule 7: a stuck blocked task is a retry" do
      assert view(issue: issue(status: :blocked), task_item: item(:stuck_issue)).kind == :retry
    end

    test "rule 8: otherwise no card" do
      assert view().card == nil
      assert view(issue: issue(status: :blocked)).card == nil
    end

    test "S-24: a question with a live run shows the run on the plate and the question card" do
      v = view(runs: [run("r1", "running")], interactions: [question("q1", "Market?")])
      assert v.kind == :question
      assert v.plate.live?
      assert v.plate.lead == "CEO is working"
    end
  end

  ## ── Other requests (R-A56) ────────────────────────────────────

  describe "other requests" do
    test "two pending questions: the oldest is the card, the other opens by selection" do
      first = question("q1", "Which market should the ranking use?", 900)
      second = question("q2", "Count EVs in the same list?", 300)

      v = view(interactions: [first, second])
      assert v.card.interaction_id == "q1"
      assert [%{id: "q2", word: "Question", at: at}] = v.others
      assert at =~ ~r/^\d\d:\d\d$/

      v = view(interactions: [first, second], selected_interaction_id: "q2")
      assert v.card.interaction_id == "q2"
      assert [%{id: "q1"}] = v.others
    end

    test "a selection that hides the retry card lists Retry first" do
      v =
        view(
          issue: issue(status: :blocked),
          task_item: item(:failed_run),
          interactions: [question("q1", "Market?")],
          selected_interaction_id: "q1"
        )

      assert v.kind == :question
      assert [%{id: "", word: "Retry", summary: "Who should retry LLM-7?"}] = v.others
    end

    test "a stale selection falls back to the rules; long summaries are cut to 80" do
      long = String.duplicate("word ", 40)

      v =
        view(
          interactions: [question("q1", "Market?"), question("q2", long)],
          selected_interaction_id: "gone"
        )

      assert v.card.interaction_id == "q1"
      assert [%{summary: summary}] = v.others
      assert String.length(summary) == 80 and String.ends_with?(summary, "…")
    end
  end

  ## ── Cards ──────────────────────────────────────────────────────

  describe "question card (R-A62)" do
    test "options become tiles; a question without options is free text" do
      payload = %{
        "questions" => [
          %{"question" => "Which market?", "options" => ["Global", "United States", "Europe"]},
          %{"question" => "Anything else?"},
          %{"question" => "Bad options?", "options" => ["only one"]}
        ]
      }

      v =
        view(
          interactions: [ask("q1", payload)],
          runs: [run("r1", "completed", completed_at: ago(1_200))],
          run_history: %{total: 1, shown: 1, truncated?: false}
        )

      assert [
               %{
                 q: "Which market?",
                 options: ["Global", "United States", "Europe"],
                 free?: false
               },
               %{q: "Anything else?", options: [], free?: true},
               %{q: "Bad options?", options: [], free?: true}
             ] = v.card.steps

      assert %{eyebrow: "CEO asks", asker: "CEO", primary: :send, heading: "Which market?"} =
               v.card

      assert text(v.card.source) =~ "from run 1 · "
    end

    test "zero usable questions make one free-text step from the message" do
      v = view(interactions: [ask("q1", %{"message" => "Tell me the budget"})])
      assert v.card.steps == [%{q: "Tell me the budget", options: [], free?: true}]

      v = view(interactions: [ask("q1", %{})])
      assert v.card.steps == [%{q: "Your answer", options: [], free?: true}]
      assert v.card.source == nil
    end
  end

  describe "confirm card (R-A63)" do
    setup do
      doc = %IssueDocument{id: "d-1", key: "work-mode-plan", title: "Plan", body: "# Steps"}

      confirm =
        ask(
          "c1",
          %{
            "message" => "Approve my plan?",
            "target_document_id" => "d-1",
            "target_revision_number" => 2
          },
          kind: :request_confirmation
        )

      %{doc: doc, confirm: confirm}
    end

    test "a pinned plan shows its document and Approve plan", %{doc: doc, confirm: confirm} do
      v = view(interactions: [confirm], documents: [doc])
      assert %{primary: :confirm, primary_label: "Approve plan", stale?: false} = v.card
      assert %{title: "Plan", revision: 2} = v.card.doc
      assert Phoenix.HTML.safe_to_string(v.card.doc.html) =~ "Steps"
      assert v.card.eyebrow == "CEO asks you to confirm"
      assert v.card.message == "Approve my plan?"
    end

    test "a stale plan has no primary", %{doc: doc, confirm: confirm} do
      v = view(interactions: [confirm], documents: [doc], stale_confirm_ids: MapSet.new(["c1"]))
      assert v.card.stale? and v.card.primary == nil
    end

    test "the asker is the agent that asked, not the task owner", %{doc: doc, confirm: confirm} do
      confirm = %{confirm | created_by_agent_id: "a-eng"}
      v = view(interactions: [confirm], documents: [doc], stale_confirm_ids: MapSet.new(["c1"]))
      assert v.owner.name == "CEO"
      assert v.card.asker == @eng.name
    end

    test "without a pinned document it is a plain Confirm" do
      v = view(interactions: [ask("c1", %{}, kind: :request_confirmation)])
      assert %{doc: nil, primary_label: "Confirm", message: "Please confirm."} = v.card
    end
  end

  describe "review card (R-A19, R-A20, R-A60, R-A73)" do
    test "review primary: open form, first fix, accept, request changes" do
      review = [task_item: item(:review_queue)]
      gaps = [blocker(:owner_request, "Owner request"), blocker(:work_product, "Work product")]

      v = view(review ++ [close_blockers: gaps])
      assert v.card.heading == "2 fixes before closing"
      assert v.card.left == 2
      assert v.card.primary == {:fix, :owner_request}

      assert [
               %{phrase: "Brief is empty", fix: :brief},
               %{phrase: "No result attached", fix: :result}
             ] = v.card.rows

      v = view(review ++ [close_blockers: gaps, editing: "description"])
      assert v.card.primary == :submit_form
      assert hd(v.card.rows).open?
      assert v.brief.editor == :card

      v =
        view(
          review ++
            [close_blockers: gaps, review_changes: %{reason: "x", error: "Needs a reason"}]
        )

      assert v.card.primary == :submit_form
      assert v.card.changes == %{reason: "x", error: "Needs a reason"}

      v =
        view(review ++ [close_blockers: [blocker(:runtime_verification, "Runtime verification")]])

      assert v.card.primary == :request_changes
      assert hd(v.card.rows).phrase == "Runtime verification"

      # A fix that only exists in one mode (Queue) ahead of a both-mode fix:
      # the primary skips it and points at the first fix available in both.
      v =
        view(
          review ++
            [
              gates: %{
                actions: [%{type: :event, action: "queue_child_dispatch", enabled?: true}],
                blockers: [],
                nudges: []
              },
              child_issues: [issue(id: "k1", status: :todo)],
              close_blockers: [
                blocker(:child_work, "Sub-issue closure"),
                blocker(:work_product, "Work product")
              ]
            ]
        )

      assert [%{fix: :queue}, %{fix: :result}] = v.card.rows
      assert v.card.primary == {:fix, :work_product}

      v = view(review)
      assert v.card.primary == :accept
      assert v.card.heading == "Ready to close"
      assert v.card.left == 0
    end

    test "fix rows by key, with Ask pills from the review nudges" do
      gates = %{
        actions: [%{type: :event, action: "queue_child_dispatch", enabled?: true}],
        blockers: [],
        nudges: [
          nudge("n-wp", [:work_product]),
          nudge("n-rv", [:runtime_verification], agent_name: "CTO")
        ]
      }

      rows =
        view(
          task_item: item(:review_queue),
          gates: gates,
          child_issues: [issue(id: "k1", status: :todo), issue(id: "k2", status: :done)],
          close_blockers: [
            blocker(:work_product, "Work product"),
            blocker(:owner_summary, "Owner-readable summary"),
            blocker(:child_work, "Sub-issue closure"),
            blocker(:runtime_verification, "Runtime verification")
          ]
        ).card.rows

      assert [wp, summary, child, verification] = rows

      assert wp.ask == %{
               key: "n-wp",
               label: "Request result on task",
               event: "queue_review_nudge"
             }

      assert %{phrase: "No update for you yet", fix: :update} = summary
      assert %{phrase: "1 sub-task still open", fix: :queue} = child
      assert verification.ask.label == "Ask CTO on task"
    end

    test "a linked PR that fails quality reads needs fixes, with Check again" do
      pr_issue =
        issue(
          status: :in_review,
          github_pr_url: "https://github.com/o/r/pull/12",
          monitor_state: %{"pr_quality" => %{"status" => "attention"}}
        )

      gates = %{
        actions: [],
        blockers: [],
        nudges: [nudge("n-pr", [:code_reference], contract_key: :pr_quality)]
      }

      [row] =
        view(
          issue: pr_issue,
          task_item: item(:review_queue),
          gates: gates,
          close_blockers: [blocker(:code_reference, "Code reference", String.duplicate("x", 200))]
        ).card.rows

      assert %{phrase: "Pull request needs fixes", fix: :check} = row
      assert String.length(row.prompt) == 160

      assert row.ask == %{
               key: "pr_quality",
               label: "Ask CEO to fix",
               event: "queue_contract_nudge"
             }

      [row] =
        view(
          task_item: item(:review_queue),
          close_blockers: [blocker(:code_reference, "Code reference")]
        ).card.rows

      assert %{phrase: "No pull request linked", fix: :pr, ask: nil} = row
    end

    test "a live dependency is the one row" do
      [row] =
        view(
          task_item: item(:review_queue),
          close_blockers: [blocker(:blocked_by_active_issues, "its blocking tasks finished")]
        ).card.rows

      assert %{phrase: "Blocking tasks still open", fix: nil, ask: nil} = row
    end

    test "the note is the newest agent comment's first line" do
      issue =
        issue(
          comments: [
            comment("m1", "agent", "a-ceo", "Old note", 900),
            comment("m2", "agent", "a-ceo", "Yearly top 10 is ready.\n\nDetails…", 300)
          ]
        )

      v = view(issue: issue, task_item: item(:review_queue))
      assert v.card.note == %{name: "CEO", initials: "CE", text: "Yearly top 10 is ready."}
      assert v.card.at =~ ~r/^\d\d:\d\d$/
    end
  end

  describe "retry card (R-A72)" do
    test "agents of the role and their managers; paused ones disabled" do
      boss = %Agent{id: "a-cto", name: "CTO", role: :cto, status: :idle}
      eng = %{@eng | parent_id: "a-cto"}
      paused = %Agent{id: "a-p", name: "Eng Paused", role: :engineer, status: :paused}

      v =
        view(
          issue: issue(status: :blocked, assigned_role: "engineer", assignee_id: nil),
          task_item: item(:failed_run),
          all_agents: [boss, eng, paused]
        )

      assert %{primary: :assign, none?: false, none_enabled?: false, choice: "a-eng"} = v.card
      assert v.card.heading == "Who should retry LLM-7?"

      assert [
               %{value: "a-eng", sub: "Engineer · Idle", disabled?: false},
               %{value: "a-cto", disabled?: false},
               %{value: "a-p", disabled?: true}
             ] = v.card.options
    end

    test "nobody can take it; all paused points to Team" do
      base = [
        issue: issue(status: :blocked, assigned_role: "designer"),
        task_item: item(:failed_run)
      ]

      v = view(base ++ [all_agents: [@ceo]])
      assert %{none?: true, primary: :team, heading: "Nobody can take it"} = v.card

      paused = %Agent{id: "a-d", name: "Designer", role: :designer, status: :paused}
      v = view(base ++ [all_agents: [paused]])
      assert %{none?: false, none_enabled?: true, primary: :team, choice: nil} = v.card
    end
  end

  ## ── Execution plate (§A.4.2) ──────────────────────────────────

  describe "plate" do
    test "captured plate matches the brief (R-A16, VR 7)" do
      wake = %AgentWake{status: "pending", reason: "issue_commented", inserted_at: ago(4_000)}
      to_close = for key <- ~w(a b c d)a, do: blocker(key, "Gate")

      v =
        view(
          orchestrator_enabled?: false,
          active_counts: %{"a-ceo" => 1},
          pending_wake: wake,
          close_blockers: to_close
        )

      assert v.plate.lead == "CEO hasn't started"
      assert text(v.plate.rest) == "agent runs are off"
      assert %{tile: :agent, initials: "CE", live?: false} = v.plate

      # The slot line reads the same in both modes.
      assert why(v, :both) == ["CEO's one task slot is taken"]

      assert why(v, :simple) == [
               "Your message is waiting since #{short_stamp(wake.inserted_at)}",
               "Agent runs are off here",
               "4 things needed to close"
             ]

      assert why(v, :advanced) == ["Agent runs off on this server"]
    end

    test "VR 7: the slot line names the tasks that hold it" do
      v = view(active_counts: %{"a-ceo" => 1}, active_refs: %{"a-ceo" => ["CYM-7"]})

      assert [%{segs: [{:text, "CEO's one task slot is taken by "}, {:mono, "CYM-7"}]}] =
               Enum.filter(v.plate.why, &(&1.mode == :both))

      v =
        view(
          issue: issue(assignee_id: "a-eng"),
          active_counts: %{"a-eng" => 3},
          active_refs: %{"a-eng" => ["CYM-1", "CYM-2", "CYM-3"]}
        )

      assert why(v, :both) == ["Engineer 1's 3 task slots are taken by CYM-1, CYM-2, CYM-3"]
      assert why(view(active_counts: %{"a-ceo" => 0}), :both) == []
    end

    test "VR 7: what closing needs shows only with a To close row" do
      gates = %{actions: [], nudges: [], blockers: [%{}, %{}, %{}, %{}]}
      to_close = [blocker(:work_product, "Work product"), blocker(:owner_request, "Brief")]

      # A To do task has gates but no close blockers: nothing to close yet.
      refute Enum.any?(
               why(view(issue: issue(status: :todo), gates: gates), :simple),
               &(&1 =~ "close")
             )

      v = view(issue: issue(status: :in_review), gates: gates, close_blockers: to_close)
      assert "2 things needed to close" in why(v, :simple)
      assert length(v.inspector.to_close) == 2
    end

    test "VR 7: the preflight line is dropped when it repeats the slot line" do
      limit = %{
        first_action: %{
          status: :blocked,
          label: "Dispatch eligibility",
          detail:
            "Wait for a run to finish or raise its concurrency limit before dispatching this issue."
        },
        items: []
      }

      at_limit = [preflight: limit, active_counts: %{"a-ceo" => 1}, issue: issue(status: :todo)]
      assert why(view(at_limit), :advanced) == []
      assert why(view(at_limit), :both) == ["CEO's one task slot is taken"]

      # Another blocker is not a repeat, and with a free slot the line is the only reason.
      busy = put_in(limit.first_action.detail, "Wait for CEO to return idle.")

      assert why(view(Keyword.put(at_limit, :preflight, busy)), :advanced) == [
               "Dispatch eligibility: Wait for CEO to return idle."
             ]

      # It says "task", not "issue".
      assert why(view(preflight: limit, issue: issue(status: :todo)), :advanced) == [
               "Dispatch eligibility: Wait for a run to finish or raise its concurrency limit before dispatching this task."
             ]

      issue_words = put_in(limit.first_action.detail, "Issue gate: reassign this issue's owner.")

      assert why(view(preflight: issue_words, issue: issue(status: :todo)), :advanced) == [
               "Dispatch eligibility: Task gate: reassign this task's owner."
             ]
    end

    test "P1 cancelled and P2 done" do
      assert view(issue: issue(status: :cancelled, cancelled_at: ago(60))).plate.lead ==
               "Cancelled"

      v = view(issue: issue(status: :done, completed_at: ago(60)))
      assert v.plate.lead == "Done"
      assert text(v.plate.rest) =~ ~r/^\w{3} \d+ \w{3}$/
    end

    test "P3 a running run breathes; a reviewer reviews the owner's work" do
      v = view(runs: [run("r1", "running", started_at: ago(600))])
      assert %{lead: "CEO is working", live?: true} = v.plate
      assert text(v.plate.rest) == "10 min"

      v = view(issue: issue(status: :in_review), runs: [run("r1", "running", agent_id: "a-eng")])
      assert v.plate.lead == "Engineer 1 is reviewing CEO's work"
      assert v.plate.initials == "E1"
    end

    test "P4 paused" do
      v = view(issue: issue(monitor_state: @paused_state))
      assert %{tile: :pause, lead: "Paused"} = v.plate
      assert text(v.plate.rest) == "no new runs"
    end

    test "P5 the asker waits, after its last run or since it asked" do
      ended = ago(1_200)

      v =
        view(
          interactions: [question("q1", "Market?", 600)],
          runs: [run("r1", "completed", completed_at: ended)],
          run_history: %{total: 1, shown: 1, truncated?: false}
        )

      assert v.plate.lead == "CEO is waiting for you"
      assert text(v.plate.rest) == "run 1 ended #{clock(ended)}"

      v = view(interactions: [question("q1", "Market?", 600)])
      assert text(v.plate.rest) =~ "asked "
    end

    test "P6 review and P7 sign-off" do
      at = ago(900)
      v = view(task_item: item(:review_queue, inserted_at: at))
      assert v.plate.lead == "CEO finished"
      assert v.plate.rest == [{:mono, clock(at)}]

      note = comment("m1", "agent", "a-ceo", "[owner_update] done", 120)
      gates = %{actions: [%{event: "accept_owner_verification"}], blockers: [], nudges: []}
      v = view(issue: issue(status: :blocked, comments: [note]), gates: gates)
      assert v.plate.lead == "CEO sent an update"
      assert v.plate.rest == [{:mono, clock(note.inserted_at)}]
    end

    test "P8 a failed run: the streak and the adapter's words" do
      failed = fn id -> run(id, "failed", error_reason: "boom") end

      v =
        view(
          issue: issue(status: :blocked),
          task_item: item(:failed_run),
          runs: [failed.("r2"), failed.("r1")]
        )

      assert v.plate.lead == "CEO's run failed"
      assert ["2 runs failed in a row", _title | _] = why(v, :both)
      assert why(v, :advanced) != []

      v = view(issue: issue(status: :blocked), task_item: item(:agent_paused, agent_id: "a-eng"))
      assert v.plate.lead == "Engineer 1 is paused"
    end

    test "P9 blocked: what it waits on, then the blocker packet (R-A57)" do
      dep = issue(id: "i-4", identifier: "LLM-4", title: "Pick the data source", status: :todo)
      done = issue(id: "i-5", identifier: "LLM-5", title: "Closed one", status: :done)

      packet = %{
        "kind" => "provider_auth",
        "needs" => "Owner adds a key.",
        "next_decision" => "Relaunch after the key.",
        "cause" => "No credentials."
      }

      v =
        view(
          issue: issue(status: :blocked, blocked_by: [done, dep]),
          facts: %{blocker_packet: packet, ceo_launch_copy: nil, ceo_brief_copy: nil}
        )

      assert v.plate.lead == "Blocked"
      assert v.plate.rest == [{:text, "by "}, {:mono, "LLM-4"}]

      assert why(v, :both) == [
               "Waiting on LLM-4 · Pick the data source",
               "Needs: Owner adds a key.",
               "Next: Relaunch after the key."
             ]

      assert Enum.count(v.plate.why, &(Map.get(&1, :class) == "pk")) == 2
      assert why(v, :advanced) == ["Provider Auth", "Cause: No credentials."]
    end

    test "P10 nobody owns it: was {previous}, Choose owner for members" do
      v = view(issue: issue(assignee_id: nil), previous_assignee_id: "a-ceo")
      assert %{tile: :none, lead: "Nobody owns this task", assign?: true} = v.plate
      assert text(v.plate.rest) == "was CEO"
      refute view(issue: issue(assignee_id: nil), company_writable: false).plate.assign?
    end

    test "P11 a person owns it" do
      v = view(issue: issue(assignee_id: nil, assignee_user_id: "u-1"))
      assert v.plate.lead == "Zaali owns this"
      assert v.owner.type == :user
    end

    test "P12 backlog and P13 a queued run" do
      v = view(issue: issue(status: :backlog))
      assert v.plate.lead == "CEO hasn't started"
      assert text(v.plate.rest) == "it's in Later"

      queued = run("r1", "queued", inserted_at: ago(120))
      v = view(issue: issue(status: :todo), runs: [queued])
      assert v.plate.lead == "CEO starts soon"
      assert text(v.plate.rest) == "queued #{clock(queued.inserted_at)}"
    end

    test "P14 no finished run: why it has not started" do
      assert text(view(issue: issue(status: :todo)).plate.rest) == "starts when free"

      v = view(company_active?: false)
      assert text(v.plate.rest) == "company work is paused"
      assert why(v, :simple) == ["Work is paused for the company"]
      assert why(v, :advanced) == ["Company runtime paused"]

      assert text(view(active_counts: %{"a-ceo" => 1}).plate.rest) == "busy with other tasks"
    end

    test "P14 Advanced: the preflight blocker with its Fix link, and run next" do
      preflight = %{
        first_action: %{
          status: :blocked,
          label: "Adapter",
          detail: "Missing key",
          target_id: "adapter"
        },
        items: []
      }

      v = view(preflight: preflight, issue: issue(monitor_state: @pinned_state))

      assert [%{segs: segs}, %{segs: [{:text, "Pinned to run next"}]}] =
               Enum.filter(v.plate.why, &(&1.mode == :advanced))

      assert [
               {:text, "Adapter: Missing key "},
               {:link, "Fix", "/agents/a-ceo?tab=configuration#adapter"}
             ] =
               segs

      info = %{preflight | first_action: %{status: :info, label: "Mode", detail: "Review"}}
      assert why(view(preflight: info), :advanced) == []
    end

    test "P15 had runs, none live" do
      ended = ago(300)
      v = view(runs: [run("r1", "completed", completed_at: ended)])
      assert v.plate.lead == "CEO is idle"
      assert text(v.plate.rest) == "last run ended #{short_stamp(ended)}"
    end

    test "the plate tail carries the start picker data" do
      v = view()
      assert v.plate.tail == v.start
    end
  end

  ## ── Document ───────────────────────────────────────────────────

  describe "document" do
    test "eyebrow, title, stage and the narrow row" do
      v = view(issue: issue(priority: :high))
      assert [{:text, eyebrow}] = v.eyebrow
      assert eyebrow =~ ~r/^Zaali · \w{3} \d+ \w{3} \d\d:\d\d$/
      assert v.title == "Lets find best selling cars of 2020s"
      assert v.stage == %{kind: :progress, word: "In progress"}
      assert v.prow == "In progress · CEO · High"
      assert view(issue: issue(assignee_id: nil)).prow == "In progress · Nobody · Medium"
    end

    test "brief: editor home, draft and the Use template choice" do
      v = view(issue: issue(description: "Short brief"))
      assert %{text: "Short brief", long?: false, editor: :none, template: nil} = v.brief
      assert view(issue: issue(description: String.duplicate("a", 500))).brief.long?

      v = view(editing: "description", description_draft: "Draft")
      assert %{editor: :brief, draft: "Draft", template: :owner} = v.brief

      eng_task = issue(assignee_id: "a-eng", description: "do it")
      assert view(issue: eng_task, editing: "description").brief.template == :delivery
      assert view(editing: "title").editing_title?
    end

    test "results: items, the PR row, pills and form homes (R-A55)" do
      wp = %IssueWorkProduct{
        id: "w1",
        kind: "document",
        title: "Ranking",
        url: nil,
        description: "Top 10",
        payload: %{},
        created_by_agent_id: "a-ceo",
        inserted_at: ago(100)
      }

      gates = %{
        actions: [
          %{type: :event, action: "code_reference"},
          %{type: :event, action: "work_product", enabled?: true}
        ],
        blockers: [],
        nudges: []
      }

      v =
        view(
          work_products: [wp],
          issue: issue(github_pr_url: "https://github.com/o/r/pull/9"),
          gates: gates
        )

      assert [%{id: "w1", sub: "Document · CEO", body: "Top 10", href: nil}, pr] = v.results.items
      assert %{id: "pr", title: "PR #9", sub: "Pull request"} = pr
      assert Enum.map(v.results.actions, & &1.id) == ["res-attach", "res-pr-b"]
      assert v.results.form == :none
      assert {"Link", "url"} in v.results.kinds

      assert view(gates: gates, show_work_product_form: true).results.form == :attach
      assert view(gates: gates, show_pr_form: true).results.form == :pr

      review = [
        gates: gates,
        task_item: item(:review_queue),
        close_blockers: [blocker(:work_product, "Work product")],
        show_work_product_form: true
      ]

      v = view(review)
      assert v.results.form == :card
      assert Enum.map(v.results.actions, & &1.action) == ["code_reference"]

      assert view(gates: gates, issue: issue(status: :done)).results.actions == []
    end

    test "native to-dos and swarm" do
      todo = %IssueDocument{id: "d1", key: "native-todos", title: "To-dos", body: "- [ ] a"}
      assert view(documents: [todo]).todos == %{title: "To-dos", body: "- [ ] a"}
      assert view().todos == nil
      refute view().swarm?
      assert view(issue: issue(origin_type: "swarm_worker")).swarm?
      assert view(issue: issue(monitor_state: %{"swarm" => %{"enabled" => true}})).swarm?
    end

    test "sub-tasks: references, focus, copy command for direct children (R-A64)" do
      child =
        issue(
          id: "k1",
          identifier: "LLM-8",
          status: :todo,
          priority: :critical,
          monitor_state: @pinned_state
        )

      nested = issue(id: "k2", identifier: "LLM-9", status: :done, monitor_state: @pinned_state)

      v =
        view(
          child_tree: [%{issue: child, depth: 0}, %{issue: nested, depth: 1}],
          child_items: %{"k1" => 2},
          child_health_cards: [%{issue_id: "k1", next: "Attach evidence"}]
        )

      assert [direct, deep] = v.subtasks
      assert %{issue_id: "k1", depth: 0, pinned?: true, direct?: true} = direct
      assert direct.copy_command =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=k1"

      assert direct.ref == %{
               id: "k1",
               identifier: "LLM-8",
               title: child.title,
               status: :todo,
               href: "/issues/k1",
               next: :priority,
               for_you: 2,
               priority: :critical,
               extra: "Attach evidence"
             }

      assert %{direct?: false, pinned?: true, copy_command: nil} = deep
      assert deep.ref.next == nil and deep.ref.extra == nil
    end
  end

  ## ── Thread and composer ────────────────────────────────────────

  describe "thread" do
    test "thread folds to three and pins the newest agent note" do
      comments = [
        comment("m1", "agent", "a-ceo", "Agent note\n```cympho-actions\n{}\n```", 500),
        comment("m2", "user", "u-1", "one", 400),
        comment("m3", "user", "u-1", "two", 300),
        comment("m4", "system", nil, "Auto-nudge satisfied", 200),
        comment("m5", "user", "u-1", "three", 100)
      ]

      v = view(issue: issue(comments: comments), company_admin: true)
      assert Enum.map(v.thread.earlier, & &1.id) == ["m2"]
      assert Enum.map(v.thread.visible, & &1.id) == ["m1", "m3", "m4", "m5"]

      [latest, user, system, _] = v.thread.visible
      assert %{tag: "Latest update", face: :agent, by: "CEO", initials: "CE", type: :msg} = latest
      refute Phoenix.HTML.safe_to_string(latest.html) =~ "cympho-actions"
      assert %{face: :person, by: "Zaali", initials: "ZK", deletable?: true} = user
      assert %{type: :sys, face: :none, by: "Cympho"} = system
      assert user.stamp =~ ~r/^\w+ \d\d:\d\d$/
    end

    test "VR 14: the note the review card quotes is a one-line stub in the thread" do
      note =
        comment("m2", "agent", "a-ceo", "Draft is ready; the hero copy follows your notes.", 300)

      comments = [comment("m1", "user", "u-1", "how it goes?", 600), note]

      v =
        view(issue: issue(status: :in_review, comments: comments), task_item: item(:review_queue))

      assert v.card.note.text == "Draft is ready; the hero copy follows your notes."
      assert [%{id: "m1", type: :msg}, stub] = v.thread.visible
      assert %{id: "m2", type: :sys, face: :none, tag: nil, deletable?: false} = stub
      assert Phoenix.HTML.safe_to_string(stub.html) == "CEO · Quoted in the review card"

      # Without the review card the same note reads in full.
      v = view(issue: issue(status: :in_review, comments: comments))
      assert [_, %{id: "m2", type: :msg}] = v.thread.visible

      # A quoted note that folded stays folded: the card already shows it.
      older = for n <- 3..5, do: comment("m#{n}", "user", "u-1", "#{n}", 300 - n * 10)
      v = view(issue: issue(comments: [note | older]), task_item: item(:review_queue))
      assert Enum.map(v.thread.earlier, & &1.id) == ["m2"]
      assert Enum.map(v.thread.visible, & &1.id) == ["m3", "m4", "m5"]
    end

    test "VR 14: a note longer than the card's one line stays in full in the thread" do
      body = "Draft is ready.\n\nThe hero copy follows your notes; the pricing table is new."

      comments = [
        comment("m1", "user", "u-1", "how it goes?", 600),
        comment("m2", "agent", "a-ceo", body, 300)
      ]

      v =
        view(issue: issue(status: :in_review, comments: comments), task_item: item(:review_queue))

      assert v.card.note.text == "Draft is ready."
      assert [_, %{id: "m2", type: :msg, face: :agent} = full] = v.thread.visible
      assert Phoenix.HTML.safe_to_string(full.html) =~ "the pricing table is new"

      # Only the actions block beside the one line: the card quotes it all.
      body = "Draft is ready.\n\n```cympho-actions\n{\"actions\": []}\n```\n"

      comments = [
        comment("m1", "user", "u-1", "how it goes?", 600),
        comment("m2", "agent", "a-ceo", body, 300)
      ]

      v =
        view(issue: issue(status: :in_review, comments: comments), task_item: item(:review_queue))

      assert [_, %{id: "m2", type: :sys}] = v.thread.visible
    end

    test "resolved requests are one-line system messages; pending ones stay out" do
      answered =
        question("q1", "Which market?", 400)
        |> Map.merge(%{status: :responded, resolved_at: ago(300)})

      v = view(interactions: [answered, question("q2", "Pending?")])
      assert [msg] = v.thread.visible
      assert %{id: "q1", type: :sys, deletable?: false} = msg
      assert Phoenix.HTML.safe_to_string(msg.html) == "CEO asked: “Which market?” · Answered"
    end

    test "composer hint rules 2-6" do
      hint = fn overrides -> view(overrides).composer.hint end
      assert hint.(issue: issue(assignee_id: nil)) == "Shared on LLM-7 · nobody is assigned"
      assert hint.(issue: issue(status: :done)) == "Shared on LLM-7 · saved as a note"
      assert hint.([]) == "Shared on LLM-7 · asks CEO to read it"
      assert hint.(orchestrator_enabled?: false) == "Shared on LLM-7 · waiting while runs are off"
      assert hint.(issue: issue(status: :todo)) == "Shared on LLM-7 · saved as a note"
      assert hint.(company_writable: false) == nil
    end

    test "composer scope, draft key, badge and mentions" do
      c = view().composer
      assert c.scope == "task:i-1"
      assert c.draft_key == "cy-draft:#{@company}:u-1:task:i-1"
      assert c.textarea_id == "task-composer-i"
      assert c.badge == %{kind: :task, text: "LLM-7"}
      assert %{handle: "engineer-1", name: "Engineer 1", initials: "E1"} in c.mentions
    end
  end

  ## ── Inspector ──────────────────────────────────────────────────

  describe "inspector" do
    test "status options are current plus valid moves" do
      options = view().inspector.status.options

      assert hd(options) == %{
               value: "in_progress",
               kind: :progress,
               word: "In progress",
               current?: true
             }

      assert Enum.map(options, & &1.value) ==
               ~w(in_progress backlog todo in_review done blocked cancelled)

      todo = view(issue: issue(status: :todo)).inspector.status
      assert %{kind: :idle, word: "To do"} = todo
      refute "done" in Enum.map(todo.options, & &1.value)
    end

    test "owner options hide terminated and pending approval, mark at-limit" do
      agents = [
        @ceo,
        @eng,
        %Agent{id: "a-t", name: "Gone", status: :terminated},
        %Agent{id: "a-n", name: "New", status: :pending_approval},
        %Agent{id: "a-p", name: "Pat", status: :paused, max_concurrent_jobs: 1}
      ]

      v = view(all_agents: agents, active_counts: %{"a-ceo" => 1, "a-p" => 5})
      options = v.inspector.owner.options
      assert Enum.map(options, & &1.name) == ["CEO", "Engineer 1", "Pat"]
      assert Enum.map(options, & &1.word) == ["At its limit", "Idle", "Paused"]
      assert hd(options).current?

      assert [%{name: "Engineer 1"}] = view(assignee_search: "ENG").inspector.owner.options
      assert view().inspector.chat_href == "/agents/a-ceo?task=i-1"
      assert view(issue: issue(assignee_id: nil)).inspector.chat_href == nil
    end

    test "priority, Begin with, project, goal and due" do
      i =
        view(
          issue:
            issue(
              priority: :critical,
              work_mode: :planning,
              project: %{id: "p1", name: "LLM app"},
              goal: %{id: "g1", title: "Grow"},
              due_on: ~D[2026-12-24]
            )
        ).inspector

      assert i.priority == %{value: "critical", word: "Critical", bars: 4}
      assert %{value: "planning", word: "Plan first"} = i.work_mode

      assert Enum.map(i.work_mode.options, & &1.word) == [
               "Start work",
               "Plan first",
               "Ask me first"
             ]

      assert i.project == %{label: "LLM app", href: "/projects/p1"}
      assert i.goal == %{label: "Grow", href: "/goals/g1"}
      assert i.due == "Thu 24 Dec"
    end

    test "cost unknown vs zero" do
      assert view(task_cost_unpriced?: true).inspector.cost == [
               {:text, "Unknown: no price for this model"}
             ]

      assert view().inspector.cost == [{:mono, "$0"}, {:text, " so far"}]

      assert view(
               issue: issue(status: :done),
               task_cost: Decimal.new("1.37"),
               task_cost_unpriced?: true
             ).inspector.cost ==
               [{:mono, "$1.37"}, {:text, " in total"}, {:text, ", plus runs we couldn't price"}]
    end

    test "runs numbered from the total, last five oldest first" do
      runs = for n <- 7..1//-1, do: run("r#{n}", "completed", completed_at: ago(1_000 - n))
      r = view(runs: runs, run_history: %{total: 7, shown: 7, truncated?: false}).inspector.runs

      assert Enum.map(r.items, & &1.n) == [3, 4, 5, 6, 7]
      assert Enum.map(r.items, & &1.id) == ~w(r3 r4 r5 r6 r7)
      assert Enum.map(r.earlier, & &1.n) == [1, 2]
      assert %{total: 7, truncated?: false, progress: nil} = r
      assert is_integer(r.minutes)

      assert %{label: "Completed", glyph: :done, cost: "$0.42", agent: "CEO", adapter: "native"} =
               List.last(r.items)
    end

    test "with more runs than loaded: Showing n of total and no minutes (R-A65)" do
      runs = for n <- 50..1//-1, do: run("r#{n}", "completed")
      r = view(runs: runs, run_history: %{total: 51, shown: 50, truncated?: true}).inspector.runs
      assert %{total: 51, shown: 50, truncated?: true, minutes: nil} = r
      assert Enum.map(r.items, & &1.n) == [47, 48, 49, 50, 51]
      assert length(r.earlier) == 45 and hd(r.earlier).n == 2
    end

    test "run rows: live, waiting, unpriced, tokens and failure diagnostics" do
      runs = [
        run("r4", "running"),
        run("r3", "queued"),
        run("r2", "completed",
          run_metadata: %{"accounting" => %{"cost_source" => "unknown"}},
          input_tokens: 38_400,
          output_tokens: 412,
          continuation_summary: "Picked sources",
          invocation_source: "on_demand"
        ),
        run("r1", "failed", error_reason: "boom")
      ]

      [r1, r2, r3, r4] = view(runs: runs, run_history: %{total: 4}).inspector.runs.items
      assert %{duration: "working", cost: nil, glyph: :working} = r4
      assert %{duration: "waiting to start", cost: nil} = r3

      assert %{
               cost: nil,
               tokens: "38.4k in · 412 out tokens",
               summary: "Picked sources",
               source: "on demand"
             } = r2

      assert %{glyph: :stopped, diag: %{title: title}} = r1
      assert is_binary(title)
    end

    test "PR row: quality, gaps, repair packet and Ask (R-A60)" do
      quality = %{
        "status" => "attention",
        "status_label" => "Needs fixes",
        "summary" => "Body is thin",
        "checked_source" => "github_api",
        "gaps" => [%{"label" => "Body", "detail" => "missing summary"}]
      }

      pr_issue =
        issue(
          github_pr_url: "https://github.com/o/r/pull/12",
          monitor_state: %{"pr_quality" => quality}
        )

      gates = %{
        actions: [],
        blockers: [],
        nudges: [nudge("n", [:code_reference], contract_key: :pr_quality)]
      }

      pr = view(issue: pr_issue, gates: gates).inspector.pr

      assert %{href: "https://github.com/o/r/pull/12", label: "PR #12", nudge?: true} = pr

      assert pr.quality == %{
               status_label: "Needs fixes",
               checked: "Checked via github api",
               summary: "Body is thin",
               gaps: [%{"label" => "Body", "detail" => "missing summary"}]
             }

      assert %{branch_name: "LLM-7/" <> _, commands: [_ | _]} = pr.repair

      assert view().inspector.pr == nil
      assert view(issue: issue(github_pr_number: 5)).inspector.pr.label == "PR #5"
      refute view(issue: pr_issue, gates: gates, company_writable: false).inspector.pr.nudge?
    end

    test "To close, contract gaps, wake, run next, docs and readiness" do
      gates = %{
        actions: [],
        blockers: [],
        nudges: [
          nudge("n-wp", [:work_product], agent_name: "CEO"),
          nudge("n-dc", [:delivery_contract],
            contract_key: :delivery_contract,
            blocker_label: "Delivery contract"
          )
        ]
      }

      plan = %IssueDocument{id: "d2", key: "plan", title: "Plan", body: "*x*"}
      todo = %IssueDocument{id: "d1", key: "native-todos", title: "To-dos", body: ""}
      wake = %AgentWake{status: "pending", reason: "issue_commented", inserted_at: ago(60)}

      preflight = %{
        label: "1 to fix",
        routed?: false,
        items: [%{status: :attention, label: "Model", detail: "unset", target_path: "/settings"}]
      }

      i =
        view(
          gates: gates,
          close_blockers: [blocker(:work_product, "Work product")],
          pending_wake: wake,
          documents: [todo, plan],
          preflight: preflight,
          issue: issue(monitor_state: @pinned_state)
        ).inspector

      assert i.to_close == [
               %{
                 key: :work_product,
                 label: "Work product",
                 ask: %{key: "n-wp", label: "Ask CEO", event: "queue_review_nudge"}
               }
             ]

      assert [
               %{
                 key: "delivery_contract",
                 label: "Delivery contract",
                 ask: %{event: "queue_contract_nudge"}
               }
             ] = i.gaps

      assert %{word: "Queued since", stamp: stamp} = i.wake
      assert stamp =~ ~r/^\w+ \d\d:\d\d$/
      assert i.pinned?
      assert [%{id: "d2", title: "Plan"}] = i.docs
      assert %{label: "1 to fix", items: [%{text: "Model: unset", href: "/settings"}]} = i.ready

      done =
        view(
          issue: issue(status: :done),
          gates: gates,
          close_blockers: [blocker(:x, "X")],
          pending_wake: wake
        ).inspector

      assert done.to_close == [] and done.gaps == [] and done.wake == nil
    end

    test "the run progress state passes through for the inspector to word" do
      progress = %{
        status: "running",
        started_at: DateTime.utc_now(),
        completed_at: nil,
        sample: %{bytes: 2048, chunks: 7, at: DateTime.utc_now()}
      }

      assert view(run_progress: progress).inspector.runs.progress == progress
      assert view().inspector.runs.progress == nil
    end
  end

  ## ── Start picker (R-A58) ──────────────────────────────────────

  describe "start picker" do
    test "idle agents, the owner as default, and why it cannot start" do
      v = view(agents: [@ceo, @eng])

      assert %{show?: true, default: "a-ceo", disabled_reason: nil, open?: false, pill?: true} =
               v.start

      assert [%{id: "a-ceo", name: "CEO", sub: "CEO"}, %{id: "a-eng", sub: "Engineer"}] =
               v.start.options

      assert view(agents: [@eng]).start.default == nil
      assert view(show_agent_panel: true).start.open?

      assert view(issue: issue(monitor_state: @paused_state)).start.disabled_reason ==
               "This task is paused. Resume it first."

      assert view(orchestrator_enabled?: false).start.disabled_reason ==
               "Agent runs are off on this server."

      refute view(issue: issue(status: :done)).start.show?
    end

    test "VR 5: the plate pill only when a start can work, and not in review" do
      assert view(issue: issue(status: :todo)).start.pill?
      refute view(issue: issue(status: :todo), orchestrator_enabled?: false).start.pill?
      refute view(issue: issue(status: :todo, monitor_state: @paused_state)).start.pill?
      refute view(company_active?: true, preflight: %{label: "Paused", items: []}).start.pill?

      # In review the pill reads like "start again"; the pop stays for the
      # verification gate, which opens it from the server.
      v = view(issue: issue(status: :in_review), show_agent_panel: true)
      assert %{show?: true, open?: true, pill?: false, disabled_reason: nil} = v.start
    end
  end

  ## ── Menu and roles (§A.5.3, R-A64, R-A66, R-A71) ──────────────

  describe "menu" do
    defp ids(v), do: Enum.map(v.menu, & &1.id)

    test "menu by role: viewer, member, admin" do
      todo = issue(status: :todo)
      assert ids(view(issue: todo, company_writable: false)) == ~w(copy-link files steps)
      assert ids(view(issue: todo)) == ~w(copy-link attach run-next start files steps)

      assert ids(view(issue: todo, company_admin: true)) ==
               ~w(copy-link attach run-next start files steps pause release)

      paused =
        view(issue: issue(status: :todo, monitor_state: @paused_state), company_admin: true)

      assert "resume" in ids(paused) and "pause" not in ids(paused)
    end

    test "VR 13: with runs off, Run next stays and Start… goes; the copies come first, together" do
      # Run next pins the task for when runs are back on (its flash says to
      # copy the focused command meanwhile).
      v = view(issue: issue(status: :todo), orchestrator_enabled?: false, company_admin: true)
      assert ids(v) == ~w(copy-link copy-command attach run-next files steps pause release)
      assert %{kind: :event, event: "prioritize_dispatch"} = Enum.at(v.menu, 3)

      kinds = Enum.map(v.menu, &(&1.kind == :copy))
      assert kinds == Enum.sort(kinds, :desc)

      # A pinned task can still clear its pin while runs are off.
      pinned = view(issue: issue(status: :todo, monitor_state: @pinned_state))
      assert "run-next" not in ids(pinned) and "start" in ids(pinned)

      pinned =
        view(
          issue: issue(status: :todo, monitor_state: @pinned_state),
          orchestrator_enabled?: false
        )

      assert "clear-run-next" in ids(pinned)
      refute "run-next" in ids(pinned) or "start" in ids(pinned)
    end

    test "items carry their event, link, copy text or pop" do
      v =
        view(
          issue: issue(status: :blocked, monitor_state: @pinned_state, description: @ready_brief),
          orchestrator_enabled?: false,
          child_tree: [%{issue: issue(id: "k1", status: :todo), depth: 0}],
          facts: %{
            blocker_packet: nil,
            ceo_launch_copy: "CEO launch packet",
            ceo_brief_copy: "CEO launch brief"
          },
          company_admin: true
        )

      menu = Map.new(v.menu, &{&1.id, &1})

      assert ids(v) ==
               ~w(copy-link copy-command copy-packet copy-brief attach clear-run-next relaunch queue files steps pause release)

      assert menu["copy-link"].text =~ ~r{^https?://.+/issues/i-1$}

      assert %{kind: :event, event: "resolve_review_gate", values: %{action: "work_product"}} =
               menu["attach"]

      start = view(issue: issue(status: :todo)).menu |> Enum.find(&(&1.id == "start"))
      assert %{kind: :pop, pop: "pop-start", trigger: "start-b"} = start
      assert menu["copy-command"].text =~ "CYMPHO_DISPATCH_ONLY_ISSUE_ID=i-1"
      assert menu["copy-packet"].text == "CEO launch packet"
      assert menu["copy-brief"].text == "CEO launch brief"
      assert menu["queue"].href == "/operations?parent_issue_id=i-1#delegated-work-queue"
      assert menu["steps"].href == "/tool-call-traces?issue_id=i-1"
      assert menu["files"].href == "/workspace/i-1"

      assert %{kind: :confirm, event: "pause_issue_runtime", question: "Pause this task?"} =
               menu["pause"]
    end

    test "a thin CEO brief holds Run next; a thin or draft one holds Copy run command" do
      ceo_flow = %{blocker_packet: nil, ceo_launch_copy: "CEO launch packet", ceo_brief_copy: nil}

      # Run next shows with runs on or off, Copy run command only while they are off.
      menu = fn issue, facts ->
        ids(view(issue: issue, facts: facts)) ++
          ids(view(issue: issue, orchestrator_enabled?: false, facts: facts))
      end

      seen =
        for description <- [nil, "Do it.", "Goal: x. Context: y. Done when z."] do
          issue = issue(status: :todo, description: description)
          ids = menu.(issue, ceo_flow)
          readiness = IssueBriefReadiness.evaluate(issue).status
          refute "copy-command" in ids
          assert "copy-packet" in ids
          # as the old CEO flow: only a thin brief held "Queue focused CEO run"
          assert "run-next" in ids == (readiness == :draft)
          readiness
        end

      assert :thin in seen and :draft in seen

      ready = menu.(issue(status: :todo, description: @ready_brief), ceo_flow)
      assert "run-next" in ready and "copy-command" in ready

      # Outside the CEO flow (no launch packet) a thin brief holds nothing.
      plain = menu.(issue(status: :todo), %{ceo_launch_copy: nil})
      assert "run-next" in plain and "copy-command" in plain
    end

    test "a viewer gets no form, pop or primary whatever the assigns say (R-A71)" do
      v =
        view(
          company_writable: false,
          editing: "description",
          show_work_product_form: true,
          show_pr_form: true,
          show_agent_panel: true,
          review_changes: %{reason: "x", error: nil},
          task_item: item(:review_queue),
          close_blockers: [
            blocker(:owner_request, "Owner request"),
            blocker(:work_product, "Work product")
          ],
          gates: %{
            actions: [%{type: :event, action: "work_product"}],
            blockers: [],
            nudges: [nudge("n", [:work_product])]
          }
        )

      refute v.writable?
      assert v.card.primary == nil and v.card.changes == nil
      assert Enum.all?(v.card.rows, &(not &1.open? and &1.ask == nil))
      assert v.brief.editor == :none
      assert v.results.form == :none and v.results.actions == []
      refute v.start.open? or v.start.show?
      refute view(company_writable: false, editing: "title").editing_title?
    end
  end

  ## ── R-A31 ──────────────────────────────────────────────────────

  test "view/1 touches no Repo" do
    # This process owns no sandbox connection, so a query here raises.
    assert_raise DBConnection.OwnershipError, fn -> Cympho.Repo.all(Issue) end

    for overrides <- [
          [],
          [
            issue: issue(status: :blocked),
            task_item: item(:failed_run),
            runs: [run("r1", "failed")]
          ],
          [
            task_item: item(:review_queue),
            close_blockers: [blocker(:owner_request, "Owner request")]
          ],
          [interactions: [question("q1", "Market?")]],
          [issue: issue(status: :cancelled, cancelled_at: ago(10))],
          [issue: issue(assignee_id: nil)]
        ] do
      assert %{card: _, inspector: _, menu: _} = view(overrides)
    end
  end
end
