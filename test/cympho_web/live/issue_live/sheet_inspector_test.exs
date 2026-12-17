defmodule CymphoWeb.IssueLive.Sheet.InspectorTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CymphoWeb.Components.Rooms
  alias CymphoWeb.IssueLive.Sheet.Inspector
  alias Phoenix.LiveView.JS

  ## ── Fixtures: `v` in the shape of Sheet.view/1 (§A.5.3, R-A74) ──

  @issue %{id: "i-7"}
  @ceo %{id: "a-ceo", name: "CEO"}

  defp inspector_v(overrides \\ %{}) do
    Map.merge(
      %{
        status: %{
          kind: :progress,
          word: "In progress",
          options: [
            %{value: :in_progress, kind: :progress, word: "In progress", current?: true},
            %{value: :in_review, kind: :waiting, word: "In review", current?: false},
            %{value: :blocked, kind: :stopped, word: "Blocked", current?: false}
          ]
        },
        owner: %{
          options: [
            %{id: "a-ceo", name: "CEO", initials: "CE", word: "Idle", current?: true},
            %{
              id: "a-e1",
              name: "Engineer 1",
              initials: "E1",
              word: "At its limit",
              current?: false
            }
          ],
          search: ""
        },
        chat_href: "/agents/a-ceo?task=i-7",
        priority: %{value: :medium, word: "Medium", bars: 2},
        work_mode: %{
          value: :planning,
          word: "Plan first",
          options: [
            %{value: :standard, word: "Start work"},
            %{value: :planning, word: "Plan first"},
            %{value: :ask, word: "Ask me first"}
          ]
        },
        project: %{label: "LLM app", href: "/projects/p1"},
        goal: %{label: "Run the business", href: "/goals/g1"},
        due: nil,
        cost: [{:mono, "$1.37"}, {:text, " so far"}],
        runs: runs(),
        ready: nil,
        pr: nil,
        to_close: [],
        gaps: [],
        wake: nil,
        pinned?: false,
        docs: []
      },
      overrides
    )
  end

  defp runs(overrides \\ %{}) do
    Map.merge(
      %{
        total: 0,
        shown: 0,
        truncated?: false,
        minutes: nil,
        items: [],
        earlier: [],
        progress: nil
      },
      overrides
    )
  end

  defp run(n, overrides \\ %{}) do
    Map.merge(
      %{
        id: "r#{n}",
        n: n,
        glyph: :done,
        label: "finished",
        duration: "#{n} min",
        cost: "$0.4#{n}",
        agent: "CEO",
        adapter: "native",
        tokens: nil,
        diag: nil,
        summary: nil,
        source: nil
      },
      overrides
    )
  end

  defp v(overrides \\ %{}) do
    Map.merge(
      %{
        id: "LLM-7",
        writable?: true,
        admin?: false,
        kind: nil,
        owner: %{type: :agent, agent: @ceo, name: "CEO", initials: "CE", previous: nil},
        stage: %{kind: :progress, word: "In progress"},
        eyebrow: [],
        title: "Lets find best selling cars of 2020s",
        editing_title?: false,
        plate: %{
          tile: :agent,
          initials: "CE",
          live?: false,
          lead: "CEO is idle",
          rest: [],
          why: [],
          assign?: false
        },
        card: nil,
        others: [],
        start: %{show?: false, options: [], default: nil, disabled_reason: nil, open?: false},
        brief: %{text: nil, long?: false, editor: :none, draft: nil, template: nil},
        results: %{items: [], actions: [], form: :none, kinds: []},
        todos: nil,
        subtasks: [],
        swarm?: false,
        thread: %{earlier: [], visible: []},
        composer: %{
          scope: "task:i-7",
          hint: "Shared on LLM-7 · asks CEO to read it",
          mentions: [],
          textarea_id: "task-composer-i",
          draft_key: "cy-draft:c:u:task:i-7",
          badge: %{kind: :task, text: "LLM-7"}
        },
        inspector: inspector_v(),
        menu: [],
        prow: "In progress · CEO · Medium"
      },
      overrides
    )
  end

  defp with_insp(overrides, top \\ %{}), do: v(Map.put(top, :inspector, inspector_v(overrides)))

  ## ── Helpers ──────────────────────────────────────────────────

  defp render_insp(v), do: render_component(&Inspector.inspector/1, v: v, issue: @issue)
  defp doc(html), do: Floki.parse_fragment!(html)
  defp find(html, sel), do: html |> doc() |> Floki.find(sel)
  defp one(html, sel), do: hd(find(html, sel))
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  # Floki drops whitespace-only text nodes between tags; join every text node with a space.
  defp text(node),
    do: node |> Floki.text(sep: " ") |> String.replace(~r/\s+/, " ") |> String.trim()

  defp classes(node), do: node |> attr_of("class") |> to_string() |> String.split()

  # A %JS{} attribute renders as its JSON op list: [["kind", %{args}], …].
  defp ops(node, attr), do: node |> attr_of(attr) |> Jason.decode!()
  defp encoded(%JS{ops: ops}), do: ops |> Jason.encode!() |> Jason.decode!()

  defp pushes(node) do
    for ["push", args] <- ops(node, "phx-click"), do: {args["event"], args["value"]}
  end

  defp advanced?(html, sel), do: "ui-advanced-only" in classes(one(html, sel))

  ## ── Rows and modes (R-A5, §A.3.4) ────────────────────────────

  describe "rows" do
    test "rows per mode: Simple rows are plain, operator rows are Advanced-only" do
      v =
        with_insp(%{
          due: "Fri 19 Dec",
          runs: runs(%{total: 2, shown: 2, minutes: 41, items: [run(1), run(2)]}),
          pr: %{
            href: "https://github.com/o/r/pull/12",
            label: "#12",
            quality: nil,
            repair: nil,
            nudge?: false
          },
          to_close: [%{key: "work_product", label: "No result attached", ask: nil}],
          ready: %{label: "Ready", routes_to: nil, items: []},
          wake: %{word: "Queued since", stamp: "Tue 17:54"},
          pinned?: true,
          docs: [%{id: "d1", title: "Plan", html: {:safe, "<p>Step one</p>"}}]
        })

      html = render_insp(v)

      assert one(html, "aside#insp.insp") |> attr_of("aria-label") == "Task details"
      assert length(find(html, "aside#insp dl.pg")) == 3

      for row <- ~w(#pr-status #pr-owner #pr-priority #pr-project #pr-goal #pr-cost) do
        refute advanced?(html, row), "#{row} must show in Simple"
        assert find(html, ".ui-advanced-only " <> row) == []
      end

      for row <-
            ~w(#pr-work_mode #pr-due #pr-runs #pr-pr #pr-close #pr-ready #pr-wake #pr-next #pr-docs) do
        assert advanced?(html, row), "#{row} is Advanced-only"
      end

      assert "ui-simple-only" in classes(one(html, "#pr-runs-s"))
      assert text(one(html, "#pr-runs-s")) == "Runs 2 runs · 41 min"
      assert text(one(html, "#pr-cost dd")) == "$1.37 so far"
      assert text(one(html, "#pr-wake dd")) == "Queued since Tue 17:54"
      assert text(one(html, "#pr-next dd")) == "Pinned"
      assert text(one(html, "#pr-status #pv-status")) == "In progress"
      assert one(html, "#pv-status use") |> attr_of("href") == "#g-half"
      assert text(one(html, "#pv-owner")) == "CEO"
      assert one(html, "#pv-owner .tav.sm") |> attr_of("data-i") == "CE"
      assert length(find(html, "#pv-priority .pri i.on")) == 2
      assert text(one(html, "#pv-work_mode")) == "Plan first"
      assert one(html, "#pr-project a.pv.lk") |> attr_of("href") == "/projects/p1"
      assert one(html, "#doc-d1.dd") |> text() =~ "Step one"
      assert one(html, "#doc-d1 summary") |> text() == "Plan"
    end

    test "group 2 is omitted when empty and is Advanced-only when it holds only Due" do
      html = render_insp(with_insp(%{project: nil, goal: nil}))
      assert length(find(html, "dl.pg")) == 2
      assert find(html, "#pr-project, #pr-goal, #pr-due") == []

      html = render_insp(with_insp(%{project: nil, goal: nil, due: "Fri 19 Dec"}))
      [_, due_group, _] = find(html, "dl.pg")
      assert "ui-advanced-only" in classes(due_group)
    end

    test "unknown values are left out: no cost row, no Simple runs row, no operator rows" do
      html = render_insp(with_insp(%{cost: []}))

      assert find(html, "#pr-cost") == []
      assert find(html, "#pr-runs-s") == []
      assert find(html, "#pr-close, #pr-ready, #pr-wake, #pr-next, #pr-docs") == []
      # the PR row still offers "Set" to members
      assert text(one(html, "#pv-pr")) == "Set"
      assert "dim" in classes(one(html, "#pr-l"))
    end
  end

  ## ── Popovers (S9) ─────────────────────────────────────────────

  describe "popovers" do
    test "popovers start hidden and their triggers open them" do
      html = render_insp(v())

      for row <- ~w(status owner priority work_mode pr) do
        pop = one(html, "#pop-" <> row)
        assert "pop" in classes(pop)
        assert attr_of(pop, "hidden")
        trigger = one(html, "button#pv-" <> row)
        assert attr_of(trigger, "aria-controls") == "pop-" <> row
        assert attr_of(trigger, "aria-expanded") == "false"
        assert ops(trigger, "phx-click") == encoded(Rooms.open_pop("pop-" <> row, "pv-" <> row))
      end

      # a trigger names its pop's real role
      for {row, role} <- [
            {"status", "listbox"},
            {"owner", "dialog"},
            {"priority", "listbox"},
            {"work_mode", "listbox"},
            {"pr", "dialog"}
          ] do
        assert attr_of(one(html, "#pop-" <> row), "role") == role
        assert attr_of(one(html, "#pv-" <> row), "aria-haspopup") == role
      end
    end

    test "options push the right events and close their pop; the current option only closes" do
      html = render_insp(v())

      [current | moves] = find(html, "#pop-status button.po[role=option]")
      assert attr_of(current, "aria-selected") == "true"
      assert pushes(current) == []
      assert ops(current, "phx-click") == encoded(Rooms.close_pop("pop-status"))

      assert Enum.map(moves, &pushes/1) == [
               [{"update_status", %{"status" => "in_review"}}],
               [{"update_status", %{"status" => "blocked"}}]
             ]

      assert List.last(ops(hd(moves), "phx-click")) ==
               List.last(encoded(Rooms.close_pop("pop-status")))

      assert [ceo, e1, nobody] = find(html, "#pop-owner button.po[role=option]")
      assert pushes(ceo) == []
      assert text(e1) =~ "Engineer 1"
      assert text(one_in(e1, "small")) == "At its limit"
      assert pushes(e1) == [{"assign_issue", %{"agent_id" => "a-e1"}}]
      assert text(nobody) == "Nobody"
      assert pushes(nobody) == [{"unassign_issue", %{}}]
      assert Floki.find(nobody, ".tav.none") != []

      search = one(html, "#pop-owner form.pop-s")
      assert attr_of(search, "phx-change") == "search_assignee"
      assert attr_of(one(html, "#pop-owner form.pop-s input"), "name") == "q"

      prio = find(html, "#pop-priority button.po")
      assert Enum.map(prio, &text/1) == ~w(Low Medium High Critical)
      assert Enum.map(prio, &length(Floki.find(&1, ".pri i.on"))) == [1, 2, 3, 4]
      assert pushes(Enum.at(prio, 3)) == [{"update_priority", %{"priority" => "critical"}}]
      assert pushes(Enum.at(prio, 1)) == []

      modes = find(html, "#pop-work_mode button.po")
      assert Enum.map(modes, &text/1) == ["Start work", "Plan first", "Ask me first"]
      assert pushes(hd(modes)) == [{"update_work_mode", %{"work_mode" => "standard"}}]
      assert attr_of(Enum.at(modes, 1), "aria-selected") == "true"
    end

    test "an owner search with no match says so" do
      html =
        render_insp(with_insp(%{owner: %{options: [], search: "zed"}}))

      assert text(one(html, "#pop-owner .pop-err")) == "Nobody matches"
      assert attr_of(one(html, "#pop-owner input[name=q]"), "value") == "zed"
    end

    test "Private chat href and data-room-shortcut only for an agent owner" do
      html = render_insp(v())
      pill = one(html, "#pr-owner dd.ow a#ow-chat.msgb")
      assert attr_of(pill, "href") == "/agents/a-ceo?task=i-7"
      assert attr_of(pill, "data-room-shortcut")
      assert attr_of(pill, "phx-hook") == "PrivateChatReturn"

      user =
        with_insp(%{chat_href: nil}, %{
          owner: %{type: :user, agent: nil, name: "Zaali K", initials: "ZK", previous: nil}
        })

      html = render_insp(user)
      assert find(html, "#ow-chat, [data-room-shortcut]") == []
      assert one(html, "#pv-owner .av2") |> attr_of("data-i") == "ZK"

      nobody =
        with_insp(%{chat_href: nil}, %{
          owner: %{type: :none, agent: nil, name: nil, initials: nil, previous: "CEO"}
        })

      html = render_insp(nobody)
      assert find(html, "#ow-chat") == []
      assert text(one(html, "#pv-owner")) == "Nobody"
      assert find(html, "#pv-owner .tav.none") != []
    end
  end

  ## ── PR (R-A60) ────────────────────────────────────────────────

  describe "PR popover" do
    test "the link-or-number form saves and closes; Cancel only closes" do
      html = render_insp(v())

      form = one(html, "#pop-pr form#pr-form.pp")
      assert [["push", %{"event" => "set_github_pr_url"}] | close] = ops(form, "phx-submit")
      assert close == encoded(Rooms.close_pop("pop-pr"))

      input = one(html, "#pr-form input[name=url]")
      assert attr_of(input, "aria-label") == "Pull request link or number"
      assert attr_of(input, "inputmode") == "url"

      [cancel] = Enum.filter(find(html, "#pr-form .pp-f button"), &(text(&1) == "Cancel"))
      assert pushes(cancel) == []
      assert attr_of(one(html, "#pr-form .pp-f button.pl.fill"), "type") == "submit"
      # nothing to check, clear or ask before a PR exists
      assert find(html, "#pr-open, #pr-check, #pr-clear, #pr-ask, #pr-repair, .pr-q") == []
    end

    test "a linked PR shows Open, its quality, gaps, repair packet, Check, Clear and Ask" do
      pr = %{
        href: "https://github.com/o/r/pull/12",
        label: "#12",
        quality: %{
          status_label: "Needs fixes",
          checked: "Checked via github api",
          summary: "Two sections are missing.",
          gaps: [
            %{"label" => "Validation", "detail" => "no test plan"},
            %{"label" => "Risks", "detail" => "none listed"}
          ]
        },
        repair: %{
          branch_name: "llm-7-cars",
          title: "LLM-7: best selling cars",
          missing_fields: ["Validation"],
          commands: ["git fetch", "gh pr edit 12"],
          body_template: "## Summary"
        },
        nudge?: true
      }

      html = render_insp(with_insp(%{pr: pr}))

      assert text(one(html, "#pv-pr")) == "#12"
      open = one(html, "#pop-pr a#pr-open.lnk")
      assert attr_of(open, "href") == pr.href
      assert attr_of(open, "target") == "_blank"
      assert attr_of(open, "rel") == "noopener"
      assert text(one(html, ".pr-q")) =~ "Needs fixes · Checked via github api"
      assert text(one(html, ".pr-q")) =~ "Two sections are missing."

      assert Enum.map(find(html, "ul.pr-g li"), &text/1) == [
               "Validation: no test plan",
               "Risks: none listed"
             ]

      repair = one(html, "details#pr-repair.pr-rp")
      assert text(repair) =~ "llm-7-cars"
      assert text(repair) =~ "Missing: Validation"

      assert Enum.map(Floki.find(repair, "pre"), &Floki.text/1) == [
               "git fetch\ngh pr edit 12",
               "## Summary"
             ]

      assert attr_of(one(html, "#pr-check"), "phx-click") == "check_github_pr_quality"
      assert attr_of(one(html, "#pr-ask"), "phx-click") == "queue_contract_nudge"
      assert attr_of(one(html, "#pr-ask"), "phx-value-contract") == "pr_quality"
      assert text(one(html, "#pr-ask")) == "Ask CEO to fix"

      # Clear asks first (S10): the server event goes out only from Yes
      assert pushes(one(html, "#pr-clear-t")) == []
      assert pushes(one(html, "#pr-clear .ic-y")) == [{"clear_github_pr_number", nil}]
      refute html =~ "data-confirm"

      html = render_insp(with_insp(%{pr: %{pr | nudge?: false, quality: nil, repair: nil}}))
      assert find(html, "#pr-ask, #pr-repair, ul.pr-g") == []
      assert find(html, "#pr-check") != []
    end
  end

  ## ── To close and Ready (R-A59) ────────────────────────────────

  describe "To close and Ready" do
    test "To close lists the gates with Ask pills for nudges and contract gaps" do
      html =
        render_insp(
          with_insp(%{
            to_close: [
              %{
                key: "work_product",
                label: "No result attached",
                ask: %{key: "proof", label: "Request result on task"}
              },
              %{key: "owner_request", label: "Brief is empty", ask: nil},
              %{
                key: "agent_note",
                label: "No update for you yet",
                ask: %{key: "agent_note", label: "Ask CEO"}
              }
            ],
            gaps: [
              %{
                key: "pr_quality",
                label: "PR contract gap",
                ask: %{key: "pr_quality", label: "Ask CEO to fix"}
              }
            ]
          })
        )

      toggle = one(html, "button#pv-close")
      assert text(toggle) == "3 left"
      assert attr_of(toggle, "aria-controls") == "tc-l"
      assert [["toggle_attr", %{"to" => "#tc-l"}], ["toggle_attr", _]] = ops(toggle, "phx-click")
      assert attr_of(one(html, "ul.tcl#tc-l"), "hidden")

      [proof, brief, note, gap] = find(html, "#tc-l li")
      assert attr_of(one_in(proof, "button.lnk"), "phx-click") == "queue_review_nudge"
      assert attr_of(one_in(proof, "button.lnk"), "phx-value-key") == "proof"
      assert text(one_in(proof, "button.lnk")) == "Request result on task"
      assert Floki.find(brief, "button") == []
      assert attr_of(one_in(note, "button.lnk"), "phx-value-key") == "agent_note"
      assert text(one_in(note, "button.lnk")) == "Ask CEO"
      assert attr_of(one_in(gap, "button.lnk"), "phx-click") == "queue_contract_nudge"
      assert attr_of(one_in(gap, "button.lnk"), "phx-value-contract") == "pr_quality"
      assert text(one_in(gap, "button.lnk")) == "Ask CEO to fix"

      html =
        render_insp(
          with_insp(%{
            gaps: [%{key: "c1", label: "Gap", ask: nil}, %{key: "c2", label: "Gap 2", ask: nil}]
          })
        )

      assert text(one(html, "#pv-close")) == "2 gaps"
    end

    test "the Ready row toggles its list of preflight items with Fix links" do
      ready = %{
        label: "2 to fix",
        routes_to: "Routes to CEO",
        items: [
          %{
            text: "Adapter: not configured",
            href: "/agents/a-ceo?tab=configuration#adapter",
            href_label: "Fix"
          },
          %{text: "Budget: low", href: nil, href_label: nil}
        ]
      }

      html = render_insp(with_insp(%{ready: ready}))

      toggle = one(html, "#pr-ready button#pv-ready.pv")
      assert text(toggle) == "2 to fix"
      assert [["toggle_attr", %{"to" => "#rdy-l"}], _] = ops(toggle, "phx-click")
      list = one(html, "ul.rdy#rdy-l")
      assert attr_of(list, "hidden")

      assert Enum.map(Floki.find(list, "li"), &text/1) == [
               "Routes to CEO",
               "Adapter: not configured Fix",
               "Budget: low"
             ]

      assert attr_of(one(html, "#rdy-l a.lnk"), "href") ==
               "/agents/a-ceo?tab=configuration#adapter"

      html = render_insp(with_insp(%{ready: %{label: "Ready", routes_to: nil, items: []}}))
      assert text(one(html, "#pr-ready span#pv-ready.pv.ro")) == "Ready"
      assert find(html, "#rdy-l") == []
    end

    test "a done or cancelled task has no Ready or Begin with row" do
      v = with_insp(%{ready: %{label: "No agent", routes_to: nil, items: []}})

      for status <- [:done, :cancelled] do
        html = render_component(&Inspector.inspector/1, v: v, issue: %{id: "i-7", status: status})
        assert find(html, "#pr-ready") == []
        assert find(html, "#pr-work_mode") == []
      end

      html = render_component(&Inspector.inspector/1, v: v, issue: %{id: "i-7", status: :todo})
      assert text(one(html, "#pv-ready")) == "No agent"
      assert text(one(html, "#pv-work_mode")) == "Plan first"
    end

    test "at its limit the Ready row reads the slot line; the slot holder has no row" do
      ready = %{
        label: "At its limit",
        routes_to: nil,
        items: [
          %{
            text:
              "Dispatch eligibility: Wait for a run to finish or raise its concurrency limit before dispatching this task.",
            href: nil,
            href_label: nil
          }
        ]
      }

      v = with_insp(%{ready: ready})

      html = render_component(&Inspector.inspector/1, v: v, issue: %{id: "i-7", status: :todo})
      assert text(one(html, "#pv-ready")) == "At its limit"
      assert Enum.map(find(html, "#rdy-l li"), &text/1) == ["CEO's one task slot is taken"]

      html =
        render_component(&Inspector.inspector/1, v: v, issue: %{id: "i-7", status: :in_progress})

      assert find(html, "#pr-ready") == []
    end

    test "a value's chevron sits at the row's right edge (the .popw lets its trigger grow)" do
      css = File.read!("assets/css/r3-pages/task.css")
      assert css =~ ~s|.cy-r3 [data-page="task"] .pr>dd>.popw{display:flex;|
    end
  end

  ## ── Runs (R-A25, R-A65) ───────────────────────────────────────

  describe "runs" do
    test "#issue-run-progress reads No run yet without a run" do
      html = render_insp(v())

      progress = one(html, "#pr-runs p#issue-run-progress.rp.mono")
      assert text(progress) == "No run yet"
      assert find(html, "#pr-runs ul.rl, #runs-more") == []
    end

    test "the progress line carries label, detail, elapsed and the output sample" do
      now = DateTime.utc_now()

      running = %{
        run_id: "r1",
        status: "running",
        started_at: DateTime.add(now, -12),
        completed_at: nil,
        sample: %{bytes: 2048, chunks: 7, at: now}
      }

      html = render_insp(with_insp(%{runs: runs(%{progress: running})}))

      assert text(one(html, "#issue-run-progress")) =~
               ~r/^Running · Output activity · Elapsed \d+s · 2048 bytes · 7 chunks$/

      state = %{
        run_id: "r1",
        status: "completed",
        started_at: ~U[2026-12-16 10:00:00Z],
        completed_at: ~U[2026-12-16 10:00:30Z],
        sample: nil
      }

      html = render_insp(with_insp(%{runs: runs(%{progress: state})}))
      assert text(one(html, "#issue-run-progress")) == "Completed · Run finished · Elapsed 30s"
    end

    test "the newest five show oldest first; earlier runs fold with their diagnostics" do
      failed =
        run(1, %{
          glyph: :stopped,
          label: "failed",
          cost: nil,
          tokens: "1.2k in · 300 out tokens",
          diag: %Cympho.Adapters.Error{
            category: :auth_failed,
            title: "Provider rejected the key",
            message: "The API key was refused.",
            hint: "Check the agent's key.",
            detail: "401 unauthorized"
          },
          summary: "Stopped while reading the brief",
          source: "wake comment"
        })

      runs =
        runs(%{
          total: 7,
          shown: 7,
          minutes: 30,
          items: Enum.map(3..7, &run/1),
          earlier: [failed, run(2)]
        })

      html = render_insp(with_insp(%{runs: runs}))

      shown = find(html, "#pr-runs > dd > ul.rl > li > details.run2")
      assert Enum.map(shown, &attr_of(&1, "id")) == ~w(run-r3 run-r4 run-r5 run-r6 run-r7)
      assert text(one(html, "#run-r3 summary")) == "Run 3 3 min $0.43"
      assert text(one(html, "#run-r3 .rd")) == "CEO · native"

      more = one(html, "details#runs-more.rl-more")
      assert text(one_in(more, "summary")) == "2 earlier runs"
      diag = one_in(more, "#run-r1 .rd")
      assert text(one_in(more, "#run-r1 summary")) == "Run 1 1 min"
      assert text(diag) =~ "1.2k in · 300 out tokens"
      assert text(diag) =~ "Auth failed · Provider rejected the key"
      assert text(diag) =~ "The API key was refused."
      assert text(diag) =~ "Check the agent's key."
      assert text(diag) =~ "Stopped while reading the brief"
      assert text(diag) =~ "wake comment"
      adapter = one_in(diag, "details.rd-x")
      assert text(one_in(adapter, "summary")) == "Adapter details"
      assert text(one_in(adapter, "pre")) == "401 unauthorized"

      assert find(html, "#pr-runs > dd > p.mono:not(#issue-run-progress)") == []
      assert text(one(html, "#pr-runs-s")) == "Runs 7 runs · 30 min"
    end

    test "a live run reads its word, not a duration or a cost" do
      live = run(1, %{glyph: :working, label: "working", duration: nil, cost: nil})
      html = render_insp(with_insp(%{runs: runs(%{total: 1, shown: 1, items: [live]})}))

      assert text(one(html, "#run-r1 summary")) == "Run 1 working"
      assert one(html, "#run-r1 summary svg") |> classes() |> Enum.member?("spin")
      assert text(one(html, "#pr-runs-s")) == "Runs 1 run"
    end

    test "with 51 runs the list says Showing 50 of 51 and Simple shows no minutes" do
      runs =
        runs(%{
          total: 51,
          shown: 50,
          truncated?: true,
          minutes: 90,
          items: Enum.map(47..51, &run/1),
          earlier: Enum.map(2..46, &run/1)
        })

      html = render_insp(with_insp(%{runs: runs}))

      assert text(one(html, "#runs-more summary")) == "45 earlier runs"

      assert text(one(html, "#pr-runs > dd > p.mono:not(#issue-run-progress)")) ==
               "Showing 50 of 51"

      assert text(one(html, "#pr-runs-s")) == "Runs 51 runs"
    end
  end

  ## ── Viewers (R-A71, S-19) ─────────────────────────────────────

  describe "viewer" do
    test "a viewer reads every value but gets no popover, Ask, Check, Clear or Fix" do
      v =
        with_insp(
          %{
            pr: %{
              href: "https://github.com/o/r/pull/12",
              label: "#12",
              quality: %{
                status_label: "Needs fixes",
                checked: "Checked via github api",
                summary: "1 PR contract gap needs fixes.",
                gaps: [%{"label" => "Validation", "detail" => "no test plan"}]
              },
              repair: %{
                branch_name: "llm-7-cars",
                title: "LLM-7: best selling cars",
                missing_fields: ["Validation"],
                commands: ["git fetch"],
                body_template: "## Summary"
              },
              nudge?: true
            },
            to_close: [
              %{
                key: "work_product",
                label: "No result attached",
                ask: %{key: "proof", label: "Ask CEO"}
              }
            ],
            gaps: [
              %{
                key: "pr_quality",
                label: "PR contract gap",
                ask: %{key: "pr_quality", label: "Ask CEO to fix"}
              }
            ],
            ready: %{
              label: "1 to fix",
              routes_to: nil,
              items: [
                %{text: "Adapter: off", href: "/agents/a?tab=configuration", href_label: "Fix"}
              ]
            }
          },
          %{writable?: false}
        )

      html = render_insp(v)

      assert find(html, ".pop, .popw, form, input") == []

      for row <- ~w(status owner priority work_mode) do
        assert [node] = find(html, "span#pv-#{row}.pv.ro")
        assert text(node) != ""
      end

      assert text(one(html, "#pv-status")) == "In progress"
      pr = one(html, "a#pv-pr.pv")
      assert attr_of(pr, "href") == "https://github.com/o/r/pull/12"

      # every PR detail, read-only (R-A71)
      assert text(one(html, "#pr-pr .pr-q")) ==
               "Needs fixes · Checked via github api 1 PR contract gap needs fixes."

      assert text(one(html, "#pr-pr ul.pr-g li")) == "Validation: no test plan"
      repair = one(html, "#pr-pr details#pr-repair.pr-rp")
      assert text(repair) =~ "llm-7-cars"
      assert Enum.map(Floki.find(repair, "pre"), &Floki.text/1) == ["git fetch", "## Summary"]

      assert find(html, "#tc-l button, #rdy-l a, #pr-check, #pr-ask, #pr-clear, #pr-open") ==
               []

      assert Enum.map(find(html, "#tc-l li"), &text/1) == [
               "No result attached",
               "PR contract gap"
             ]

      assert text(one(html, "#rdy-l li")) == "Adapter: off"

      # the only pushes left are none: every remaining control is client-only
      pushes = for node <- find(html, "[phx-click]"), push <- safe_pushes(node), do: push
      assert pushes == []

      # the room is navigation, not a write
      assert find(html, "#ow-chat") != []
    end

    test "a viewer without a PR has no PR row" do
      html = render_insp(v(%{writable?: false}))
      assert find(html, "#pr-pr") == []
    end
  end

  ## ── The narrow sheet (R-A68) ──────────────────────────────────

  describe "narrow sheet" do
    test "open_sheet and close_sheet drive #insp and #prow" do
      assert [
               ["add_class", %{"names" => ["is-sheet"], "to" => "#insp"}],
               ["set_attr", %{"attr" => ["aria-expanded", "true"], "to" => "#prow"}]
             ] = encoded(Inspector.open_sheet())

      assert [
               ["remove_class", %{"names" => ["is-sheet"], "to" => "#insp"}],
               ["set_attr", %{"attr" => ["aria-expanded", "false"], "to" => "#prow"}],
               ["focus", %{"to" => "#prow"}]
             ] = encoded(Inspector.close_sheet())
    end

    test "Escape closes an open sheet only when no popover inside it is open" do
      guard = "body:has(#insp.is-sheet):not(:has(#insp .pop:not([hidden])))"

      # the class goes last: the earlier selectors read it
      assert [
               ["focus", %{"to" => focus}],
               ["set_attr", %{"attr" => ["aria-expanded", "false"], "to" => prow}],
               ["remove_class", %{"names" => ["is-sheet"], "to" => insp}]
             ] = encoded(Inspector.escape_sheet())

      assert focus == guard <> " #prow"
      assert prow == guard <> " #prow"
      assert insp == guard <> " #insp"

      # `:has()` is never nested inside `:has()` (an invalid selector)
      for sel <- [focus, prow, insp] do
        refute sel =~ ~r/:has\([^)]*:has\(/
      end
    end

    test "the scrim and the close button carry close_sheet, Escape escape_sheet; no click-away" do
      html = render_insp(v())
      close = encoded(Inspector.close_sheet())

      insp = one(html, "aside#insp")
      assert ops(insp, "phx-window-keydown") == encoded(Inspector.escape_sheet())
      assert attr_of(insp, "phx-key") == "Escape"
      refute attr_of(insp, "phx-click-away")

      header = one(html, "#insp .sh-h")
      assert find(Floki.raw_html(header), ".grab") != []
      assert text(one_in(header, "b")) == "Details"
      assert ops(one_in(header, "button.ib"), "phx-click") == close
      assert attr_of(one_in(header, "button.ib"), "aria-label") == "Close details"

      [_aside, scrim] = doc(html) |> Enum.filter(&is_tuple/1)
      assert attr_of(scrim, "id") == "sh-scrim"
      assert "sh-scrim" in classes(scrim)
      assert ops(scrim, "phx-click") == close
    end
  end

  ## ── The "…" task menu (§A.5.3, R-A58, R-A64, R-A66) ──────────

  describe "task menu" do
    @menu [
      %{
        id: "copy-link",
        label: "Copy link",
        icon: "i-ext",
        kind: :copy,
        text: "https://x/issues/i-7"
      },
      %{
        id: "attach",
        label: "Attach result",
        icon: "i-plus",
        kind: :event,
        event: "resolve_review_gate",
        values: %{action: "work_product"}
      },
      %{
        id: "start",
        label: "Start…",
        icon: "i-play",
        kind: :pop,
        pop: "pop-start",
        trigger: "start-b"
      },
      %{id: "files", label: "Work files", icon: "i-file", kind: :nav, href: "/workspace/i-7"},
      %{
        id: "steps",
        label: "Step log",
        icon: "i-term",
        kind: :nav,
        href: "/tool-call-traces?issue_id=i-7"
      },
      %{
        id: "pause",
        label: "Pause task",
        icon: "i-pause",
        kind: :confirm,
        event: "pause_issue_runtime",
        question: "Pause this task?"
      }
    ]

    test "menu items render by kind inside an Advanced-only hook host" do
      html = render_component(&Inspector.task_menu/1, v: v(%{menu: @menu}))

      host = one(html, "div.popw#task-menu-w")
      assert "ui-advanced-only" in classes(host)
      assert attr_of(host, "phx-hook") == "CopyToClipboard"

      kebab = one(html, "button#task-menu-b.ib.kebab")
      assert attr_of(kebab, "aria-label") == "Task actions"
      assert attr_of(kebab, "aria-haspopup") == "menu"
      assert attr_of(kebab, "aria-controls") == "task-menu"
      assert ops(kebab, "phx-click") == encoded(Rooms.open_pop("task-menu", "task-menu-b"))

      menu = one(html, "#task-menu.pop")
      assert attr_of(menu, "role") == "menu"
      assert attr_of(menu, "data-align") == "end"
      assert attr_of(menu, "hidden")

      copy = one(html, "#tm-copy-link")
      assert attr_of(copy, "data-copy-text") == "https://x/issues/i-7"
      refute attr_of(copy, "phx-click")

      attach = one(html, "#tm-attach")
      assert pushes(attach) == [{"resolve_review_gate", %{"action" => "work_product"}}]

      assert List.last(ops(attach, "phx-click")) ==
               List.last(encoded(Rooms.close_pop("task-menu")))

      start = one(html, "#tm-start")
      assert pushes(start) == []

      assert ops(start, "phx-click") ==
               encoded(Rooms.close_pop("task-menu") |> Rooms.open_pop("pop-start", "start-b"))

      assert attr_of(one(html, "a#tm-steps.po"), "href") == "/tool-call-traces?issue_id=i-7"
      assert attr_of(one(html, "a#tm-files.po"), "href") == "/workspace/i-7"

      pause = one(html, "#tm-pause.icw")
      assert pushes(one_in(pause, "#tm-pause-t")) == []
      assert pushes(one_in(pause, ".ic-y")) == [{"pause_issue_runtime", %{}}]
      assert attr_of(one_in(pause, ".ic"), "aria-label") == "Pause this task?"
      assert attr_of(one_in(pause, "#tm-pause-t svg use"), "href") == "#i-pause"

      assert Enum.map(find(html, "#task-menu .pg > *"), &attr_of(&1, "id")) ==
               ~w(tm-copy-link tm-attach tm-start tm-files tm-steps tm-pause)

      # the copy items, then a hairline, then the actions (VR 13)
      assert [copies, actions] = find(html, "#task-menu > .pg[role='group']")

      assert Enum.map(Floki.children(copies, include_text: false), &attr_of(&1, "id")) ==
               ~w(tm-copy-link)

      assert Enum.map(Floki.children(actions, include_text: false), &attr_of(&1, "id")) ==
               ~w(tm-attach tm-start tm-files tm-steps tm-pause)

      refute html =~ "data-confirm"
    end

    test "every menu item carries its sprite icon, confirm items included" do
      menu = [
        %{
          id: "pause",
          label: "Pause task",
          icon: "i-pause",
          kind: :confirm,
          event: "pause_issue_runtime",
          question: "Pause this task?"
        },
        %{
          id: "release",
          label: "Release checkout",
          icon: "i-stop",
          kind: :event,
          event: "release_issue"
        },
        %{
          id: "release-c",
          label: "Release checkout",
          icon: "i-stop",
          kind: :confirm,
          event: "release_issue",
          question: "Release the checkout?"
        },
        %{id: "plain", label: "Plain", kind: :confirm, event: "x", question: "Sure?"}
      ]

      html = render_component(&Inspector.task_menu/1, v: v(%{menu: menu}))

      assert attr_of(one(html, "#tm-pause-t svg use"), "href") == "#i-pause"
      assert attr_of(one(html, "#tm-release svg use"), "href") == "#i-stop"
      assert attr_of(one(html, "#tm-release-c-t svg use"), "href") == "#i-stop"
      assert find(html, "#tm-plain-t svg") == []
    end

    test "no menu items, no menu" do
      html = render_component(&Inspector.task_menu/1, v: v())
      assert find(html, "#task-menu-w, #task-menu-b") == []
    end
  end

  test "no inline handlers and no native confirm anywhere" do
    html =
      render_insp(
        with_insp(%{pr: %{href: "h", label: "#1", quality: nil, repair: nil, nudge?: false}})
      )

    refute html =~ ~r/\son[a-z]+=/
    refute html =~ "data-confirm"
  end

  defp one_in(node, sel), do: hd(Floki.find(node, sel))

  defp safe_pushes(node) do
    case attr_of(node, "phx-click") do
      "[" <> _ = json -> for ["push", args] <- Jason.decode!(json), do: args["event"]
      event -> [event]
    end
  end
end
