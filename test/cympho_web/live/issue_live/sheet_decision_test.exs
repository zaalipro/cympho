defmodule CymphoWeb.IssueLive.Sheet.DecisionTest do
  # The decision card as a function component (A7): `v` maps are built by
  # hand in the shape of spec 04 §A.5.3 + R-A74; no database.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CymphoWeb.IssueLive.Sheet.Decision

  @issue %{id: "11111111-1111-1111-1111-111111111111", identifier: "LLM-7"}
  @iid "22222222-2222-2222-2222-222222222222"
  @ceo "33333333-3333-3333-3333-333333333333"
  @eng "44444444-4444-4444-4444-444444444444"

  ## ── Fixtures ─────────────────────────────────────────────────

  defp v(card, overrides \\ %{}) do
    Map.merge(
      %{
        id: @issue.id,
        writable?: true,
        admin?: false,
        kind: card && card.kind,
        owner: %{type: :agent, agent: nil, name: "CEO", initials: "CE", previous: nil},
        card: card,
        others: [],
        brief: %{text: nil, long?: false, editor: :card, draft: "Draft brief", template: nil},
        results: %{
          items: [],
          form: :card,
          actions: [],
          kinds: [{"Document", "document"}, {"Link", "url"}, {"Code change", "code_change"}]
        },
        composer: %{textarea_id: "task-composer-i"}
      },
      overrides
    )
  end

  defp question(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :question,
        primary: :send,
        eyebrow: "CEO asks",
        heading: nil,
        interaction_id: @iid,
        asker: "CEO",
        steps: [
          %{q: "Which market should the ranking use?", options: ["Global", "Europe"]},
          %{q: "Count EVs in the same list?", options: ["Same list", "Separate EV list"]}
        ],
        source: [{:text, "from run 1 · 19 min"}]
      },
      overrides
    )
  end

  defp confirm(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :confirm,
        primary: :confirm,
        eyebrow: "CEO asks you to confirm",
        heading: nil,
        interaction_id: @iid,
        message: "Approve the plan?",
        details: "Three steps, two days.",
        doc: %{title: "Plan", html: {:safe, "<p>Step one</p>"}, revision: 3},
        primary_label: "Approve plan",
        stale?: false
      },
      overrides
    )
  end

  defp tasks do
    %{
      kind: :tasks,
      primary: :accept_tasks,
      eyebrow: "CEO proposes 2 tasks",
      heading: nil,
      interaction_id: @iid,
      tasks: [
        %{title: "Collect sales data", marked?: true},
        %{title: "Rank cars", marked?: false}
      ]
    }
  end

  defp row(key, phrase, fix, overrides \\ []) do
    Map.merge(
      %{key: key, phrase: phrase, fix: fix, ask: nil, open?: false, prompt: nil},
      Map.new(overrides)
    )
  end

  defp review(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :review,
        primary: {:fix, :owner_request},
        eyebrow: "Ready for your review",
        at: "11:40",
        heading: "2 fixes before closing",
        note: %{initials: "CE", text: "Yearly top 10 is ready."},
        rows: [
          row(:owner_request, "Brief is empty", :brief),
          row(:work_product, "No result attached", :result,
            ask: %{key: "work_product", label: "Request result on task"}
          )
        ],
        left: 2,
        changes: nil
      },
      overrides
    )
  end

  defp signoff do
    %{
      kind: :signoff,
      primary: :accept,
      eyebrow: "CEO sent you an update",
      heading: "Accept and close LLM-7?",
      note: %{initials: "CE", text: "All five deliverables are in."}
    }
  end

  defp retry(overrides \\ %{}) do
    Map.merge(
      %{
        kind: :retry,
        primary: :assign,
        eyebrow: "CEO's run failed",
        heading: "Who should retry LLM-7?",
        options: [
          %{value: @ceo, name: "CEO", initials: "CE", sub: "CEO · Idle", disabled?: false},
          %{
            value: @eng,
            name: "Engineer 1",
            initials: "E1",
            sub: "Engineer · Paused",
            disabled?: true
          }
        ],
        choice: @ceo,
        none?: false,
        none_enabled?: false
      },
      overrides
    )
  end

  defp cancelled do
    %{
      kind: :cancelled,
      primary: :reopen,
      eyebrow: "Cancelled · Tue 15 Dec",
      heading: nil,
      last_note: %{initials: "ZK", text: "Not needed any more."}
    }
  end

  defp blank_form, do: Phoenix.Component.to_form(%{}, as: :work_product)

  defp render_v(v, form \\ blank_form()) do
    Decision
    |> Function.capture(:decision, 1)
    |> render_component(v: v, work_product_form: form, issue: @issue)
    |> Floki.parse_fragment!()
  end

  defp find(html, selector), do: Floki.find(html, selector)
  defp one(html, selector), do: assert([node] = find(html, selector)) && node
  defp attr_of(node, name), do: node |> Floki.attribute(name) |> List.first()
  defp text_of(node), do: node |> Floki.text() |> String.replace(~r/\s+/, " ") |> String.trim()
  defp pw_count(html), do: length(find(html, ".pw"))

  # A %JS{} attribute renders as its JSON op list: [["kind", %{args}], …].
  defp ops(node, attr), do: node |> attr_of(attr) |> Jason.decode!()

  defp pushes(node, attr) do
    for ["push", args] <- ops(node, attr), do: {args["event"], args["value"]}
  end

  defp all_cards(writable?) do
    [
      {"#ns-answer", question()},
      {"#ns-confirm", confirm()},
      {"#ns-tasks", tasks()},
      {"#dc-r", review()},
      {"#dc-r", review(%{primary: :accept, rows: [], left: 0, heading: "Ready to close"})},
      {"#dc-r",
       review(%{
         primary: :request_changes,
         rows: [row(:agent_note, "No agent note", nil)],
         left: 1
       })},
      {"#dc-signoff", signoff()},
      {"#ns-retry", retry()},
      {"#ns-retry", retry(%{primary: :team, none_enabled?: true, choice: nil})},
      {"#ns-retry-none",
       retry(%{
         primary: :team,
         options: [],
         choice: nil,
         none?: true,
         heading: "Nobody can take it"
       })},
      {"#dc-cancel", cancelled()}
    ]
    |> Enum.map(fn {id, card} -> {id, render_v(v(card, %{writable?: writable?}))} end)
  end

  ## ── Every card ───────────────────────────────────────────────

  describe "every card" do
    test "each card kind renders its id and exactly one .pw" do
      for {id, html} <- all_cards(true) do
        assert [card] = find(html, id), "#{id} missing"

        assert "ink" in String.split(attr_of(card, "class")) and
                 "dc" in String.split(attr_of(card, "class"))

        assert pw_count(html) == 1, "#{id}: #{pw_count(html)} .pw"
        assert find(html, ".pw[disabled]") == []
      end
    end

    test "a viewer reads every card with no control and no .pw" do
      for {id, html} <- all_cards(false) do
        assert [_card] = find(html, id)
        assert pw_count(html) == 0
        assert find(html, "button") == []
        assert find(html, "form") == []
        assert find(html, "input") == []
        assert find(html, "textarea") == []
        assert text_of(one(html, ".ro-line")) == "Only members can decide"
      end

      html = render_v(v(question(), %{writable?: false}))
      assert text_of(html) =~ "Which market should the ranking use?"
      assert text_of(html) =~ "Count EVs in the same list?"
      assert text_of(html) =~ "Separate EV list"
      # Every step shows at once for a viewer, so there is no step counter.
      assert find(html, "#q-n") == []
    end

    test "a viewer gets no form even when a fix row or Request changes is open (R-A71)" do
      card =
        review(%{
          primary: :submit_form,
          rows: [row(:owner_request, "Brief is empty", :brief, open?: true)],
          changes: %{reason: "x", error: nil}
        })

      html = render_v(v(card, %{writable?: false}))

      assert find(html, "form") == []
      assert find(html, "textarea") == []
      assert pw_count(html) == 0
      assert text_of(one(html, "li.fxr[data-k=owner_request] .fx-t")) == "Brief is empty"
      assert text_of(one(html, ".ro-line")) == "Only members can decide"
    end

    test "no card renders nothing" do
      assert render_v(v(nil)) == []
    end

    test "no data-confirm anywhere" do
      for writable? <- [true, false], {_id, html} <- all_cards(writable?) do
        assert find(html, "[data-confirm]") == []
      end
    end
  end

  ## ── Question ─────────────────────────────────────────────────

  describe "question" do
    test "question steps hidden after the first, one per question, keyed by interaction" do
      html = render_v(v(question()))
      form = one(html, "form#ns-answer")

      assert attr_of(form, "phx-submit") == "respond_questions"
      assert attr_of(form, "phx-hook") == "QuestionPicker"
      assert attr_of(form, "data-iid") == @iid
      assert attr_of(form, "data-last") == nil
      assert ops(form, "phx-mounted") == [["ignore_attrs", %{"attrs" => ["data-last"]}]]
      assert attr_of(one(html, "input[name=_id]"), "value") == @iid

      assert [first, second] = find(html, "fieldset.qstep")
      assert attr_of(first, "id") == "q-#{@iid}-0"
      assert attr_of(second, "id") == "q-#{@iid}-1"
      assert attr_of(first, "hidden") == nil
      assert attr_of(second, "hidden") != nil
      assert ops(second, "phx-mounted") == [["ignore_attrs", %{"attrs" => ["hidden"]}]]
      assert text_of(one(first, "legend.qq")) == "Which market should the ranking use?"
      assert attr_of(one(first, "input[name='answers[0][q]']"), "value") =~ "Which market"

      assert text_of(one(html, "#q-n")) == "1 of 2"
      assert attr_of(one(html, "#q-n"), "phx-update") == "ignore"
      assert text_of(one(html, ".dc-h b")) == "CEO asks"
      assert one(html, ".dc-src.ui-advanced-only") |> text_of() == "from run 1 · 19 min"
      assert attr_of(one(html, "p.q-err"), "hidden") != nil
    end

    test "the hint has a word for a missing pick and for an empty own answer" do
      html = render_v(v(question()))
      err = one(html, "p.q-err")

      # task.css shows .q-type instead of .q-pick when the open step's own
      # answer is picked or the step is free text.
      assert text_of(one(err, ".q-pick")) == "Pick one to continue"
      assert text_of(one(err, ".q-type")) == "Write your answer first"

      # The hint is not the field's placeholder (F3).
      assert html |> find("input.own-i") |> hd() |> attr_of("placeholder") == "Type your answer"
    end

    test "options are numbered tiles plus the own answer in the same row" do
      html = render_v(v(question()))
      step = html |> find("fieldset.qstep") |> hd()

      assert [g, e, own] = find(step, ".tiles .tw")
      assert attr_of(one(g, "input.tin"), "name") == "answers[0][response]"
      assert attr_of(one(g, "input.tin"), "value") == "Global"
      assert attr_of(one(g, "label.tile"), "for") == attr_of(one(g, "input.tin"), "id")
      assert text_of(one(e, ".n")) == "2"
      assert attr_of(one(own, "input.tin"), "value") == "own"
      assert text_of(one(own, ".n")) == "3"
      assert attr_of(one(own, "label.tile input.own-i"), "name") == "answers[0][own_response]"

      for step <- find(html, "fieldset.qstep"), do: assert(length(find(step, ".own-i")) == 1)
    end

    test "one question: no count, data-last, Next and Send answer on the one .pw, Back hidden, no Decline" do
      html = render_v(v(question(%{steps: [%{q: "Global or US?", options: ["Global", "US"]}]})))

      assert attr_of(one(html, "form#ns-answer"), "data-last") != nil
      assert find(html, "#q-n") == []
      pw = one(html, "button.pw")
      assert attr_of(pw, "type") == "submit"
      assert text_of(one(pw, ".lb-next")) == "Next"
      assert text_of(one(pw, ".lb-send")) == "Send answer"
      back = one(html, "button#q-back.pd")
      assert attr_of(back, "hidden") != nil
      assert attr_of(back, "type") == "button"
      refute text_of(html) =~ "Decline"
    end

    test "a question without options is one free-text step (R-A62)" do
      card =
        question(%{
          steps: [
            %{q: "What budget?", options: [], free?: true},
            %{q: "Which market?", options: ["Global"]}
          ]
        })

      html = render_v(v(card))
      [free, picked] = find(html, "fieldset.qstep")

      assert find(free, "input[type=radio]") == []
      textarea = one(free, ".fe textarea")
      assert attr_of(textarea, "name") == "answers[0][own_response]"
      assert attr_of(one(free, "input[name='answers[0][q]']"), "value") == "What budget?"
      assert length(find(picked, "input[type=radio]")) == 2
    end
  end

  ## ── Confirm and tasks ────────────────────────────────────────

  describe "confirm and proposed tasks" do
    test "a pinned plan shows its revision and body; Approve plan accepts" do
      html = render_v(v(confirm()))

      assert text_of(one(html, "#ns-confirm h2.rvh")) == "Approve the plan?"
      assert text_of(one(html, ".dc-doc > .mono")) == "Plan · Revision 3"
      assert text_of(one(html, ".dc-doc p")) == "Step one"
      assert text_of(html) =~ "Three steps, two days."

      pw = one(html, ".pw")
      assert text_of(pw) == "Approve plan"
      assert attr_of(pw, "phx-click") == "resolve_interaction"
      assert attr_of(pw, "phx-value-id") == @iid
      assert attr_of(pw, "phx-value-status") == "accepted"
    end

    test "S10 on Decline: nothing reaches the server before Yes" do
      html = render_v(v(confirm()))

      trigger = one(html, "#dc-decline-t")
      assert text_of(trigger) == "Decline"
      assert pushes(trigger, "phx-click") == []
      assert attr_of(one(html, "#dc-decline-c"), "aria-label") == "Decline?"

      assert pushes(one(html, "#dc-decline .ic-y"), "phx-click") == [
               {"resolve_interaction", %{"id" => @iid, "status" => "rejected"}}
             ]
    end

    test "a stale plan shows the note, no approve control, and keeps Decline (R-A63)" do
      html = render_v(v(confirm(%{stale?: true})))

      assert text_of(one(html, "p.stale")) ==
               "This plan changed after CEO asked. Ask CEO to send it again."

      assert pw_count(html) == 0
      refute text_of(html) =~ "Approve plan"
      assert [_] = find(html, "#dc-decline")
    end

    test "a confirmation without a document reads Confirm" do
      html = render_v(v(confirm(%{doc: nil, primary_label: "Confirm"})))
      assert find(html, ".dc-doc") == []
      assert text_of(one(html, ".pw")) == "Confirm"
    end

    test "proposed tasks list their titles, check the marked one, Reject is S10" do
      html = render_v(v(tasks()))

      assert [marked, open] = find(html, "ol.tk-l li")
      assert text_of(marked) == "Collect sales data"
      assert [_] = find(marked, "svg")
      assert find(open, "svg") == []

      assert text_of(one(html, ".pw")) == "Accept tasks"
      assert attr_of(one(html, ".pw"), "phx-value-status") == "accepted"
      assert pushes(one(html, "#dc-reject-t"), "phx-click") == []

      assert pushes(one(html, "#dc-reject .ic-y"), "phx-click") == [
               {"resolve_interaction", %{"id" => @iid, "status" => "rejected"}}
             ]
    end
  end

  ## ── Review ───────────────────────────────────────────────────

  describe "review" do
    test "fix rows per key with the right event" do
      card =
        review(%{
          rows: [
            row(:owner_request, "Brief is empty", :brief),
            row(:work_product, "No result attached", :result,
              ask: %{key: "work_product", label: "Request result on task"}
            ),
            row(:code_reference, "No pull request linked", :pr),
            row(:owner_summary, "No update for you yet", :update),
            row(:child_work, "2 sub-tasks still open", :queue),
            row(:agent_note, "Agent note", nil,
              ask: %{key: "agent_note", label: "Ask CEO on task"}
            ),
            row(:blocked_by_active_issues, "Blocking tasks still open", nil)
          ],
          left: 7
        })

      html = render_v(v(card))

      fix = fn key -> one(html, "li.fxr[data-k=#{key}]") end

      for li <- find(html, "li.fxr"), do: assert(attr_of(li, "data-s") == "miss")

      brief = fix.(:owner_request)
      assert text_of(one(brief, ".fx-t")) == "Brief is empty"
      assert brief |> one(".fb .pw") |> attr_of("phx-click") == "start_editing"
      assert brief |> one(".fb .pw") |> attr_of("phx-value-field") == "description"
      assert text_of(one(brief, ".fb .pw")) == "Add context"

      result = fix.(:work_product)
      [ask, attach] = find(result, ".fb button")
      assert text_of(ask) == "Request result on task"
      assert attr_of(ask, "class") == "pd ui-advanced-only"
      assert attr_of(ask, "phx-click") == "queue_review_nudge"
      assert attr_of(ask, "phx-value-key") == "work_product"
      assert text_of(attach) == "Attach result"
      assert attr_of(attach, "class") == "pd"
      assert attr_of(attach, "phx-click") == "resolve_review_gate"
      assert attr_of(attach, "phx-value-action") == "work_product"

      pr = one(fix.(:code_reference), ".fb .pd")
      assert text_of(pr) == "Set PR link"
      assert attr_of(pr, "phx-click") == "resolve_review_gate"
      assert attr_of(pr, "phx-value-action") == "code_reference"

      update = one(fix.(:owner_summary), ".fb .pd")
      assert text_of(update) == "Write update"

      assert ops(update, "phx-click") == [
               [
                 "push",
                 %{"event" => "resolve_review_gate", "value" => %{"action" => "owner_update"}}
               ],
               ["focus", %{"to" => "#task-composer-i"}]
             ]

      queue = one(fix.(:child_work), ".fb button")
      assert text_of(queue) == "Queue runnable"
      assert attr_of(queue, "class") == "pd ui-advanced-only"
      assert attr_of(queue, "phx-click") == "resolve_review_gate"
      assert attr_of(queue, "phx-value-action") == "queue_child_dispatch"

      # A row with no owner fix keeps its ask in both modes.
      other = one(fix.(:agent_note), ".fb button")
      assert text_of(other) == "Ask CEO on task"
      assert String.split(attr_of(other, "class")) == ["pd"]
      assert attr_of(other, "phx-click") == "queue_review_nudge"
      assert attr_of(other, "phx-value-key") == "agent_note"

      assert find(fix.(:blocked_by_active_issues), ".fb button") == []
      assert pw_count(html) == 1
    end

    test "internal gate labels read as owner words in Simple; Advanced keeps the label" do
      gates = [
        {:runtime_verification, "Runtime verification", "Needs a run check"},
        {:review_decision, "CTO/CEO review decision", "Needs a reviewer's decision"},
        {:agent_note, "Agent completion note", "Needs a closing note"},
        {:last_action_receipt, "Last action receipt", "Last note needs more detail"},
        {:delivery_comment, "Delivery comment", "Needs a delivery note"},
        {:child_work, "Sub-issue closure", "Sub-tasks still open"}
      ]

      rows =
        for {key, label, _words} <- gates,
            do: row(key, label, nil, ask: %{key: to_string(key), label: "Ask CEO on task"})

      html =
        render_v(v(review(%{primary: :request_changes, rows: rows, left: length(rows)})))

      for {key, label, words} <- gates do
        li = one(html, "li.fxr[data-k=#{key}]")
        raw = one(li, ".fx-t")
        assert text_of(raw) == label
        assert "ui-advanced-only" in String.split(attr_of(raw, "class"))
        assert text_of(one(li, ".fx-o.ui-simple-only")) == words
        # Its one action shows in both modes.
        assert String.split(attr_of(one(li, ".fb button"), "class")) == ["pd"]
      end

      # An owner phrase shows as is in both modes.
      html = render_v(v(review()))
      brief = one(html, "li.fxr[data-k=owner_request]")
      assert String.split(attr_of(one(brief, ".fx-t"), "class")) == ["fx-t"]
      assert find(brief, ".fx-o") == []
    end

    test "Accept is a disabled dashed .pd.acc with n left while fixes remain" do
      html = render_v(v(review()))

      assert text_of(one(html, ".dc-h b")) == "Ready for your review"
      assert text_of(one(html, ".dc-h .mono")) == "11:40"
      assert text_of(one(html, "h2.rvh#dc-r-h")) == "2 fixes before closing"
      assert attr_of(one(html, "blockquote.note .tav"), "data-i") == "CE"

      acc = one(html, ".dc-f .dc-r button.pd.acc")
      assert attr_of(acc, "disabled") != nil
      assert text_of(one(acc, ".left.mono")) == "2 left"

      changes = one(html, ".dc-f > .pd")
      assert text_of(changes) == "Request changes"
      assert attr_of(changes, "phx-click") == "request_changes"
      assert attr_of(changes, "phx-value-id") == @issue.id
    end

    test "no blockers: Accept & close is the .pw" do
      html =
        render_v(v(review(%{primary: :accept, rows: [], left: 0, heading: "Ready to close"})))

      pw = one(html, ".pw")
      assert text_of(pw) == "Accept & close"
      assert attr_of(pw, "phx-click") == "approve_review"
      assert attr_of(pw, "phx-value-id") == @issue.id
      assert find(html, ".fx") == []
      assert find(html, ".acc") == []
    end

    test "only agent-fixable blockers: Request changes is the .pw" do
      card =
        review(%{primary: :request_changes, rows: [row(:agent_note, "Agent note", nil)], left: 1})

      html = render_v(v(card))

      pw = one(html, ".pw")
      assert text_of(pw) == "Request changes"
      assert attr_of(pw, "phx-click") == "request_changes"
      assert attr_of(one(html, ".acc"), "disabled") != nil
    end

    test "an open brief fix: its Save is the only .pw and the row keeps no fix button" do
      card =
        review(%{
          primary: :submit_form,
          rows: [row(:owner_request, "Brief is empty", :brief, open?: true)],
          left: 1
        })

      html = render_v(v(card))
      form = one(html, "li.fxr[data-k=owner_request] form.fe#fx-brief")

      assert attr_of(form, "phx-submit") == "save_description"
      textarea = one(form, "textarea[name=description]")
      assert text_of(textarea) == "Draft brief"
      assert find(html, "li.fxr .fb button") == []
      assert text_of(one(html, ".pw")) == "Save"
      assert attr_of(one(html, ".pw"), "type") == "submit"
      assert attr_of(one(form, ".fe-f .pd"), "phx-click") == "cancel_editing"
      assert pw_count(html) == 1
    end

    test "an open attach fix: the result form, Advanced kind chips and the legacy anchor" do
      card =
        review(%{
          primary: :submit_form,
          rows: [row(:work_product, "No result attached", :result, open?: true)],
          left: 1
        })

      form = Phoenix.Component.to_form(%{"title" => "Top 10", "kind" => "url"}, as: :work_product)
      html = render_v(v(card), form)
      li = one(html, "li.fxr[data-k=work_product]")

      assert attr_of(one(li, "span.anc"), "id") == "issue-work-product-form"
      result = one(li, "form.fe#fx-result")
      assert attr_of(result, "phx-submit") == "attach_work_product"
      assert attr_of(one(result, "input[name='work_product[title]']"), "value") == "Top 10"
      assert attr_of(one(result, "input[name='work_product[title]']"), "required") != nil
      assert [_] = find(result, "input[name='work_product[url]']")
      assert [_] = find(result, "textarea[name='work_product[description]']")

      chips = one(result, "fieldset.kc.ui-advanced-only")
      assert length(find(chips, "input[name='work_product[kind]']")) == 3
      assert attr_of(one(chips, "input[checked]"), "value") == "url"

      assert attr_of(one(result, ".fe-f .pd"), "phx-click") == "cancel_work_product"
      assert text_of(one(html, ".pw")) == "Attach"
      assert pw_count(html) == 1
    end

    test "an open PR fix: the PR form takes a link or a number, with the legacy anchor" do
      card =
        review(%{
          primary: :submit_form,
          rows: [row(:code_reference, "No pull request linked", :pr, open?: true)],
          left: 1
        })

      html = render_v(v(card))
      li = one(html, "li.fxr[data-k=code_reference]")

      assert attr_of(one(li, "span.anc"), "id") == "issue-github-pr"
      pr = one(li, "form.fe#fx-pr")
      assert attr_of(pr, "phx-submit") == "set_github_pr_url"
      assert attr_of(one(pr, "input[name=url]"), "type") == "text"
      assert attr_of(one(pr, ".fe-f .pd"), "phx-click") == "cancel_pr_form"
      assert pw_count(html) == 1
    end

    test "only one alias anchor per id, and none without its row" do
      html =
        render_v(v(review(%{rows: [row(:owner_request, "Brief is empty", :brief)], left: 1})))

      assert find(html, "#issue-work-product-form") == []
      assert find(html, "#issue-github-pr") == []
    end

    test "a pull request that needs fixes: prompt, Check again, Advanced Ask through the contract (R-A60)" do
      prompt = String.duplicate("Missing linked issue and test plan. ", 10)

      card =
        review(%{
          primary: {:fix, :code_reference},
          rows: [
            row(:code_reference, "Pull request needs fixes", :check,
              prompt: prompt,
              ask: %{key: "pr_quality", label: "Ask CEO to fix"}
            )
          ],
          left: 1
        })

      html = render_v(v(card))
      li = one(html, "li.fxr[data-k=code_reference]")

      assert text_of(one(li, ".fx-t")) == "Pull request needs fixes"
      shown = text_of(one(li, "p.fx-p"))
      assert String.length(shown) == 160
      assert String.ends_with?(shown, "…")

      check = one(li, ".fb .pw")
      assert text_of(check) == "Check again"
      assert attr_of(check, "phx-click") == "check_github_pr_quality"

      ask = one(li, ".fb .pd.ui-advanced-only")
      assert text_of(ask) == "Ask CEO to fix"
      assert attr_of(ask, "phx-click") == "queue_contract_nudge"
      assert attr_of(ask, "phx-value-contract") == "pr_quality"

      refute text_of(html) =~ "No pull request linked"
      assert find(html, "#fx-pr") == []
    end

    test "only the needs-fixes PR row shows its prompt; other rows keep theirs out (R-A60)" do
      card =
        review(%{
          rows: [
            row(:work_product, "No result attached", :result,
              prompt: "Attach a work product with `attach_work_product` before asking for review."
            ),
            row(:code_reference, "Pull request needs fixes", :check, prompt: "Missing test plan.")
          ]
        })

      html = render_v(v(card))

      assert find(html, "li.fxr[data-k=work_product] .fx-p") == []
      refute text_of(html) =~ "attach_work_product"
      assert text_of(one(html, "li.fxr[data-k=code_reference] p.fx-p")) == "Missing test plan."
    end

    test "Request changes opens its form in place of the footer, with the refusal in ink" do
      card =
        review(%{
          primary: :submit_form,
          changes: %{reason: "Add EVs", error: "Say what should change."}
        })

      html = render_v(v(card))
      form = one(html, "#dc-r > form.fe#ns-changes")

      assert attr_of(form, "phx-submit") == "submit_review_changes"
      assert text_of(one(form, "textarea[name='review[reason]']")) == "Add EVs"
      assert text_of(one(form, "p.ink-err")) == "Say what should change."
      assert attr_of(one(form, ".fe-f .pd"), "phx-click") == "cancel_review_changes"
      assert text_of(one(html, ".pw")) == "Send back"
      assert find(html, ".dc-f") == []
      assert pw_count(html) == 1
    end
  end

  ## ── Sign-off, retry, cancelled ───────────────────────────────

  describe "sign-off, retry and cancelled" do
    test "sign-off: Accept and close, Request revision is S10" do
      html = render_v(v(signoff()))

      assert text_of(one(html, "#dc-signoff h2.rvh")) == "Accept and close LLM-7?"
      assert text_of(one(html, "#dc-signoff .note p")) == "All five deliverables are in."
      assert attr_of(one(html, ".pw"), "phx-click") == "accept_owner_verification"
      assert text_of(one(html, "#dc-revise-t")) == "Request revision"
      assert pushes(one(html, "#dc-revise-t"), "phx-click") == []
      assert attr_of(one(html, "#dc-revise-c"), "aria-label") == "Send back to CEO?"

      assert pushes(one(html, "#dc-revise .ic-y"), "phx-click") == [
               {"request_owner_revision", nil}
             ]
    end

    test "retry: agent tiles with the choice checked and paused agents disabled" do
      html = render_v(v(retry()))
      form = one(html, "form#ns-retry")

      assert attr_of(form, "phx-submit") == "assign_and_retry"
      assert attr_of(form, "phx-change") == "pick_retry_agent"
      assert text_of(one(form, "legend.qq")) == "Who should retry LLM-7?"

      [ceo, eng] = find(form, ".tiles .tw")
      assert attr_of(one(ceo, "input"), "name") == "agent_id"
      assert attr_of(one(ceo, "input"), "value") == @ceo
      assert attr_of(one(ceo, "input"), "checked") != nil
      assert attr_of(one(ceo, ".tav"), "data-i") == "CE"
      assert text_of(one(ceo, "label")) == "CEO CEO · Idle"
      assert attr_of(one(eng, "input"), "disabled") != nil

      pw = one(html, ".pw")
      assert text_of(pw) == "Assign and retry"
      assert attr_of(pw, "type") == "submit"
    end

    test "retry with nobody enabled: tiles disabled, Open Team is the .pw, no Assign (R-A72)" do
      html = render_v(v(retry(%{primary: :team, none_enabled?: true, choice: nil})))

      for input <- find(html, "form#ns-retry input[type=radio]"),
          do: assert(attr_of(input, "disabled") != nil)

      pw = one(html, "a.pw")
      assert text_of(pw) == "Open Team"
      assert attr_of(pw, "href") == "/agents"
      refute text_of(html) =~ "Assign and retry"
    end

    test "nobody can take it: Open Team" do
      card =
        retry(%{
          primary: :team,
          options: [],
          choice: nil,
          none?: true,
          heading: "Nobody can take it"
        })

      html = render_v(v(card))

      assert text_of(one(html, "#ns-retry-none h2.rvh")) == "Nobody can take it"
      assert text_of(html) =~ "No agent with this task's role is available."
      assert attr_of(one(html, "a.pw"), "href") == "/agents"
    end

    test "cancelled: the last note and Reopen" do
      html = render_v(v(cancelled()))

      assert text_of(one(html, "#dc-cancel .dc-h b")) == "Cancelled · Tue 15 Dec"
      assert text_of(one(html, "#dc-cancel .note p")) == "Not needed any more."
      pw = one(html, ".pw")
      assert text_of(pw) == "Reopen"
      assert attr_of(pw, "phx-click") == "update_status"
      assert attr_of(pw, "phx-value-status") == "todo"
    end
  end

  ## ── Other requests (R-A56) ───────────────────────────────────

  describe "other requests" do
    @others [
      %{id: "", word: "Retry", summary: "Who should retry LLM-7?"},
      %{id: @iid, word: "Question", summary: "Count EVs in the same list?", at: "09:20"}
    ]

    test "listed under the card, each with Open (select_request)" do
      html = render_v(v(question(), %{others: @others}))

      assert [list] = find(html, "ul.others")
      assert attr_of(list, "aria-label") == "Other requests"
      assert [retry_row, question_row] = find(list, "li.oth-r")

      assert text_of(one(question_row, "b")) == "Question"
      assert text_of(one(question_row, ".mono")) == "09:20"
      assert text_of(question_row) =~ "Question · Count EVs in the same list? · 09:20"
      assert text_of(retry_row) =~ "Retry · Who should retry LLM-7?"
      refute text_of(retry_row) =~ "LLM-7? ·"
      open = one(question_row, "button.lnk")
      assert text_of(open) == "Open"
      assert attr_of(open, "phx-click") == "select_request"
      assert attr_of(open, "phx-value-id") == @iid

      assert find(retry_row, ".mono") == []
      assert attr_of(one(retry_row, "button.lnk"), "phx-value-id") == ""

      # The list sits after the card, outside it.
      assert find(html, ".dc ul.others") == []
      assert pw_count(html) == 1
    end

    test "viewers read the rows as text" do
      html = render_v(v(question(), %{writable?: false, others: @others}))

      assert length(find(html, "ul.others li.oth-r")) == 2
      assert find(html, "button") == []
    end
  end
end
