defmodule CymphoWeb.IssueLive.Sheet.FactsTest do
  use ExUnit.Case, async: true

  alias Cympho.Agents.Agent
  alias Cympho.Issues.Issue
  alias CymphoWeb.IssueLive.Sheet.Facts

  @now ~U[2026-12-16 10:00:00Z]

  defp comment(body, offset, author_type \\ "agent") do
    %{body: body, author_type: author_type, inserted_at: DateTime.add(@now, offset)}
  end

  describe "blocker_packet/1 and blocker_lines/1" do
    @packet %{
      "kind" => "provider_auth",
      "cause" => "Provider credentials are missing.",
      "attempted_fix" => "Checked the runtime profile and company secrets.",
      "needs" => "Owner adds OPENAI_API_KEY or selects a configured provider.",
      "current_state" => "Runtime is paused before spending retries.",
      "next_decision" => "Owner configures credentials, then relaunches the issue.",
      "restart_packet" => "Open Operations, confirm provider health, and relaunch."
    }

    test "the structured packet wins and splits into needs, next, kind and fields" do
      issue = %{
        status: :blocked,
        monitor_state: %{"blocker_packet" => @packet},
        comments: [comment("[blocked] a competing note", 0)]
      }

      assert Facts.blocker_packet(issue) == @packet

      assert Facts.blocker_lines(@packet) == %{
               needs: "Owner adds OPENAI_API_KEY or selects a configured provider.",
               next: "Owner configures credentials, then relaunches the issue.",
               kind: "Provider Auth",
               fields: [
                 {"Cause", "Provider credentials are missing."},
                 {"Attempted fix", "Checked the runtime profile and company secrets."},
                 {"Current state", "Runtime is paused before spending retries."},
                 {"Restart packet", "Open Operations, confirm provider health, and relaunch."}
               ]
             }
    end

    test "a packet with only a kind falls back to the [blocked] note" do
      issue = %{
        status: :blocked,
        monitor_state: %{"blocker_packet" => %{"kind" => "provider_auth"}},
        comments: [comment("[blocked] Needs a key.", 0)]
      }

      assert Facts.blocker_packet(issue) == %{
               "kind" => "other",
               "needs" => "[blocked] Needs a key."
             }
    end

    test "next falls back to the restart packet, which then is not repeated as a field" do
      lines = Facts.blocker_lines(%{needs: "  A token  ", restart_packet: "Relaunch it."})

      assert lines == %{needs: "A token", next: "Relaunch it.", kind: "Other", fields: []}
    end

    test "a blocked issue without a packet uses the newest [blocked] note" do
      issue = %{
        status: :blocked,
        monitor_state: %{},
        comments: [
          comment("Run rejected: {:review_gates_blocked, [:x]}", 30, "system"),
          comment("[blocked] old note", 0),
          comment("[blocked] Cause: needs the launch date.\n\nMore {:raw, term}", 10)
        ]
      }

      packet = Facts.blocker_packet(issue)

      assert packet == %{
               "kind" => "other",
               "needs" => "[blocked] Cause: needs the launch date. More"
             }

      assert %{needs: "[blocked] Cause" <> _, next: nil, kind: "Other"} =
               Facts.blocker_lines(packet)
    end

    test "nothing for an unblocked issue or a nil packet" do
      assert Facts.blocker_packet(%{status: :todo, monitor_state: nil, comments: []}) == nil
      assert Facts.blocker_packet(%{status: :blocked, monitor_state: %{}, comments: []}) == nil
      assert Facts.blocker_lines(nil) == nil
    end
  end

  describe "readiness/2" do
    test "lists items that are not ok with their links" do
      preflight = %{
        label: "2 config checks",
        routed?: false,
        agent_name: "Engineer",
        items: [
          %{status: :ok, label: "Command", detail: "Found"},
          %{status: :attention, label: "Model", detail: "No model set", target_id: "model"},
          %{
            status: :info,
            label: "Execution mode",
            detail: "Review mode only.",
            target_path: "/operations#runtime-services",
            target_label: "Open service gates"
          },
          %{status: :blocked, label: "Secret", detail: "Missing key"}
        ]
      }

      assert Facts.readiness(preflight, "a1") == %{
               label: "2 config checks",
               routes_to: nil,
               items: [
                 %{
                   text: "Model: No model set",
                   href: "/agents/a1?tab=configuration#model",
                   href_label: "Fix"
                 },
                 %{
                   text: "Execution mode: Review mode only.",
                   href: "/operations#runtime-services",
                   href_label: "Open service gates"
                 },
                 %{text: "Secret: Missing key", href: nil, href_label: nil}
               ]
             }
    end

    test "an unassigned task names the previewed agent and links to it" do
      preflight = %{
        label: "1 config check",
        routed?: true,
        agent_id: "ceo1",
        agent_name: "CEO",
        items: [%{status: :attention, label: "Model", detail: "Pick one", target_id: "model"}]
      }

      assert %{
               routes_to: "Routes to CEO",
               items: [%{href: "/agents/ceo1?tab=configuration#model"}]
             } =
               Facts.readiness(preflight, nil)
    end

    test "nil preflight gives nil" do
      assert Facts.readiness(nil, "a1") == nil
    end

    test "a done or cancelled task has no Ready row; an open one uses its owner" do
      preflight = %{label: "Ready", routed?: false, items: []}

      assert Facts.readiness(preflight, %Issue{status: :done, assignee_id: "a1"}) == nil
      assert Facts.readiness(preflight, %Issue{status: :cancelled}) == nil

      assert Facts.readiness(preflight, %Issue{status: :todo, assignee_id: "a1"}) ==
               Facts.readiness(preflight, "a1")
    end

    test "an owner at its concurrency limit reads At its limit, not No agent" do
      preflight = %{
        label: "No agent",
        summary: "CEO is at its configured concurrency limit.",
        routed?: false,
        agent_id: nil,
        items: [
          %{
            status: :blocked,
            label: "Dispatch eligibility",
            detail: "Wait for a run to finish or raise its concurrency limit."
          }
        ]
      }

      assert %{label: "At its limit", items: [_]} = Facts.readiness(preflight, "ceo1")
      assert %{label: "No agent"} = Facts.readiness(preflight, nil)

      paused = %{preflight | summary: "CEO is paused, so it cannot pick up CEO dispatch."}
      assert %{label: "No agent"} = Facts.readiness(paused, "ceo1")
    end

    test "every item says task, never issue" do
      preflight = %{
        label: "1 config check",
        routed?: false,
        items: [
          %{
            status: :attention,
            label: "Delivery brief",
            detail: "This issue's brief is thin. Issue owners add criteria.",
            target_path: "/issues/i1#issue-description",
            target_label: "Edit issue brief"
          }
        ]
      }

      assert Facts.readiness(preflight, "a1").items == [
               %{
                 text: "Delivery brief: This task's brief is thin. Task owners add criteria.",
                 href: "/issues/i1#issue-description",
                 href_label: "Edit task brief"
               }
             ]
    end

    @at_limit %{
      label: "No agent",
      summary: "CEO is at its configured concurrency limit.",
      routed?: false,
      agent_id: nil,
      items: [
        %{
          status: :blocked,
          label: "Dispatch eligibility",
          detail:
            "Wait for a run to finish or raise its concurrency limit before dispatching this issue."
        }
      ]
    }
    @ceo %Agent{id: "ceo1", name: "CEO", max_concurrent_jobs: 1}

    test "at its limit, the item reads like the plate's slot line" do
      todo = %Issue{status: :todo, assignee_id: "ceo1", assignee: @ceo}

      assert Facts.readiness(@at_limit, todo) == %{
               label: "At its limit",
               routes_to: nil,
               items: [%{text: "CEO's one task slot is taken", href: nil, href_label: nil}]
             }

      by_id = Facts.readiness(@at_limit, "ceo1")
      three = %{@ceo | max_concurrent_jobs: 3}

      assert %{items: [%{text: "CEO's 3 task slots are taken"}]} =
               Facts.task_readiness(by_id, %{status: :in_review}, three)

      # Without the owner agent the item keeps the preflight's words, in task words.
      assert [%{text: raw}] = Facts.readiness(@at_limit, %{todo | assignee: nil}).items

      assert raw ==
               "Dispatch eligibility: Wait for a run to finish or raise its concurrency limit before dispatching this task."
    end

    test "the owner's own In progress task holds a slot, so it is not At its limit" do
      in_progress = %Issue{status: :in_progress, assignee_id: "ceo1", assignee: @ceo}

      assert Facts.readiness(@at_limit, in_progress) == nil

      # Anything else stays, under the preflight's status.
      ready = Facts.readiness(@at_limit, "ceo1")
      other = %{text: "Secret: Missing key", href: nil, href_label: nil}

      assert Facts.task_readiness(%{ready | items: ready.items ++ [other]}, in_progress, @ceo) ==
               %{label: "Blocked", routes_to: nil, items: [other]}

      # Another label passes through, and a closed task has no row.
      plain = %{label: "1 config check", routes_to: nil, items: [other]}
      assert Facts.task_readiness(plain, in_progress, @ceo) == plain
      assert Facts.task_readiness(plain, %{status: :done}, @ceo) == nil
    end
  end

  describe "start_disabled_reason/3" do
    test "paused task, paused company, runs off, else nil" do
      paused = %Issue{monitor_state: %{"issue_runtime" => %{"paused" => true}}}
      open = %Issue{monitor_state: %{}}

      assert Facts.start_disabled_reason(true, paused, %{}) ==
               "This task is paused. Resume it first."

      assert Facts.start_disabled_reason(true, open, %{label: "Paused"}) ==
               "Work is paused for the company."

      assert Facts.start_disabled_reason(true, open, %{items: [%{label: "Runtime paused"}]}) ==
               "Work is paused for the company."

      assert Facts.start_disabled_reason(false, open, nil) == "Agent runs are off on this server."
      assert Facts.start_disabled_reason(true, open, %{label: "Ready", items: []}) == nil
    end
  end

  describe "ceo_launch_copy/3" do
    @ready_brief """
    Goal: ship the launch plan.
    Context: the customer wants a beta next month.
    Constraint: do not exceed the budget.
    Done when the owner accepts the plan.
    Handoff to engineering after the plan.
    Evidence: a linked pull request.
    """

    defp ceo_issue(attrs) do
      struct!(
        %Issue{
          id: "11111111-1111-1111-1111-111111111111",
          identifier: "LLM-7",
          title: "Plan the launch",
          description: @ready_brief,
          status: :todo,
          assigned_role: "ceo",
          monitor_state: %{},
          comments: [],
          assignee: nil
        },
        attrs
      )
    end

    test "a CEO task with a ready brief copies the launch packet with the focused command" do
      issue = ceo_issue([])
      text = Facts.ceo_launch_copy(issue, [], [])

      assert text =~ "CEO launch packet"
      assert text =~ "Issue: LLM-7 - Plan the launch"
      assert text =~ "Owner brief readiness: Ready for CEO launch (6/6 signals)"
      assert text =~ "Observe after launch:"
      assert text =~ "Checklist:"
      assert text =~ "- CEO assigned: CEO lane (Active)"

      assert text =~
               "Focused command: " <>
                 Cympho.RuntimeOperations.focused_runtime_launch_command(issue.id)

      refute text =~ "Brief repair scaffold:"
    end

    test "a thin brief hides the focused command and adds the repair scaffold" do
      text = Facts.ceo_launch_copy(ceo_issue(description: ""), [], [])

      assert text =~ "Focused command: hidden until the owner brief is decision-grade."
      assert text =~ "Brief repair scaffold:"
    end

    test "a non-CEO task with an [owner_update] comment is in the CEO flow" do
      issue =
        ceo_issue(
          assigned_role: "engineer",
          comments: [comment("[owner_update] Plan is ready for review.", 0)]
        )

      text = Facts.ceo_launch_copy(issue, [], [])

      assert text =~ "CEO launch packet"
      assert text =~ "- CEO outcome: Owner signal (Done)"
    end

    test "a non-CEO task copies nothing" do
      issue = %Issue{id: "x", title: "t", status: :todo, assigned_role: "engineer", comments: []}
      assert Facts.ceo_launch_copy(issue, [], []) == nil
    end
  end

  describe "ceo_brief_copy/3" do
    @preflight %{
      agent_role: :ceo,
      agent_name: "CEO Preview",
      adapter: :process,
      label: "Review mode only",
      summary: "Process is configured.",
      first_action: %{label: "Execution mode", detail: "Review mode only."}
    }

    test "a dispatchable task routed to a CEO copies the brief" do
      issue = %Issue{
        id: "22222222-2222-2222-2222-222222222222",
        identifier: "LLM-8",
        title: "Preview CEO handoff",
        description: nil,
        status: :todo,
        priority: :high,
        monitor_state: %{}
      }

      brief = Facts.ceo_brief_copy(issue, false, @preflight)

      assert brief =~ "CEO launch brief"
      assert brief =~ "Target: CEO Preview · Process"
      assert brief =~ "Review mode is active; copy the focused command"
      assert brief =~ "First action: Execution mode · Review mode only."
      assert brief =~ "Focused command:"
      assert brief =~ issue.id
      assert brief =~ "No description supplied."
    end

    test "nothing for a non-CEO agent, a done or paused task, or no preflight" do
      issue = %Issue{id: "x", title: "t", status: :todo, monitor_state: %{}}

      assert Facts.ceo_brief_copy(issue, false, %{@preflight | agent_role: :engineer}) == nil
      assert Facts.ceo_brief_copy(%{issue | status: :done}, false, @preflight) == nil
      assert Facts.ceo_brief_copy(issue, false, nil) == nil

      paused = %{issue | monitor_state: %{"issue_runtime" => %{"paused" => true}}}
      assert Facts.ceo_brief_copy(paused, false, @preflight) == nil
    end
  end
end
